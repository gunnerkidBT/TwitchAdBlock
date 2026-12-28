#import "TWABPerf.h"
#import <Foundation/Foundation.h>
#import <os/log.h>
#import <stdatomic.h>
#import "SettingsKeys.h"
#import "TWABProxyPool.h"
#import "TWABProxyAuthDelegate.h"
#import "NSURLSession+TwitchAdBlock.h"

// Twitch data requests (gql.twitch.tv) that never pass the __NSURLSessionLocal
// hooks: Twitch's native client (TwitchKit) sends some through paths those
// hooks don't see, among them the Home feed's first page, whose previews come
// with ready-made stream tokens. Fetched direct, those tokens carry the real
// country, and the proxied playlists then have ads. The hooks mark every gql
// request they see (twab_markHookedGql); this protocol, present in every
// session, takes the unmarked ones and sends the token-bearing ones through
// the proxy (the rest go direct).

extern BOOL twab_isExternalPlayback(void);  // Tweak.x
extern NSUserDefaults *tweakDefaults;

NSString *const kTWABHookedGql = @"twab-hooked-gql";
static NSString *const kTWABGqlMine = @"twab-gql-proxied";

NSURLRequest *twab_markHookedGql(NSURLRequest *request) {
    if (![request.URL.host isEqualToString:@"gql.twitch.tv"]) return request;
    if ([NSURLProtocol propertyForKey:kTWABHookedGql inRequest:request]) return request;
    NSMutableURLRequest *m = request.mutableCopy;
    if (!m) return request;
    [NSURLProtocol setProperty:@YES forKey:kTWABHookedGql inRequest:m];
    return m;
}

@interface TWABGqlProtocol : NSURLProtocol <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSURLSession *twabSession;
@property (nonatomic, strong) NSURLSessionDataTask *twabTask;
@property (nonatomic, copy) NSString *twabAddress;
@end

static NSData *twab_readBody(NSURLRequest *request) {
    if (request.HTTPBody) return request.HTTPBody;
    NSInputStream *in = request.HTTPBodyStream;
    if (!in) return nil;
    NSMutableData *out = [NSMutableData data];
    uint8_t buf[16384];
    [in open];
    NSInteger n;
    while ((n = [in read:buf maxLength:sizeof buf]) > 0) [out appendBytes:buf length:(NSUInteger)n];
    [in close];
    return out;
}

static NSString *twab_operationNames(NSData *body) {
    NSString *text = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding];
    if (!text) return @"(not text)";
    static NSRegularExpression *re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        re = [NSRegularExpression regularExpressionWithPattern:@"\"operationName\"\\s*:\\s*\"([A-Za-z0-9_]+)\""
                                                       options:0 error:nil];
    });
    NSMutableArray *names = [NSMutableArray array];
    for (NSTextCheckingResult *r in [re matchesInString:text options:0 range:NSMakeRange(0, text.length)])
        [names addObject:[text substringWithRange:[r rangeAtIndex:1]]];
    return names.count ? [names componentsJoinedByString:@","] : @"(no operationName)";
}

// Whether a gql body has to go through the proxy so its stream tokens carry
// the proxy's country: the player's own token queries, and Home feed queries
// (operation name with "Feed" plus "playerType"), whose previews come with
// tokens. Lists of channels (a category's live streams, search, Following)
// stay direct: Twitch filters those by country, so through the proxy a
// Slots category came back empty (gambling hidden there, 2026-12-15).
BOOL twab_gqlNeedsProxyForTokens(NSData *body) {
    if (!body.length) return NO;
    NSRange all = NSMakeRange(0, body.length);
    for (NSString *name in @[@"PlaybackAccessToken", @"StreamAccessToken", @"VodAccessToken"])
        if ([body rangeOfData:[name dataUsingEncoding:NSUTF8StringEncoding] options:0 range:all].location != NSNotFound)
            return YES;
    if ([body rangeOfData:[@"\"playerType\"" dataUsingEncoding:NSUTF8StringEncoding] options:0 range:all].location == NSNotFound)
        return NO;
    for (NSString *op in [twab_operationNames(body) componentsSeparatedByString:@","])
        if ([op containsString:@"Feed"]) return YES;
    return NO;
}

@implementation TWABGqlProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    TWAB_PERF("gql canInit");
    if (![request.URL.host isEqualToString:@"gql.twitch.tv"]) return NO;
    if (![request.HTTPMethod isEqualToString:@"POST"]) return NO;
    if ([NSURLProtocol propertyForKey:kTWABHookedGql inRequest:request] ||
        [NSURLProtocol propertyForKey:kTWABGqlMine inRequest:request])
        return NO;
    if (![tweakDefaults boolForKey:TWABKeyAdBlockEnabled] ||
        ![tweakDefaults boolForKey:TWABKeyAdBlockProxyEnabled] || twab_isExternalPlayback())
        return NO;
    return twab_effectiveProxyAddresses().count > 0;
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }

- (void)startLoading {
    NSMutableURLRequest *m = self.request.mutableCopy;
    NSData *body = twab_readBody(self.request);
    m.HTTPBodyStream = nil;
    m.HTTPBody = body;
    [NSURLProtocol setProperty:@YES forKey:kTWABGqlMine inRequest:m];

    BOOL tokens = twab_gqlNeedsProxyForTokens(body);
    NSString *addr = tokens ? twab_proxyPoolPick(twab_effectiveProxyAddresses()) : nil;
    NSDictionary *info = addr ? TWABParseProxyAddress(addr) : nil;
    NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    if (info[@"host"] && info[@"port"]) {
        cfg.connectionProxyDictionary = @{
            @"HTTPEnable" : @YES, @"HTTPProxy" : info[@"host"], @"HTTPPort" : info[@"port"],
            @"HTTPSEnable" : @YES, @"HTTPSProxy" : info[@"host"], @"HTTPSPort" : info[@"port"],
        };
    }
    TWABProxyAuthDelegate *auth = [TWABProxyAuthDelegate new];
    auth.inner = self;
    auth.proxyUser = info[@"user"];
    auth.proxyPass = info[@"pass"];
    if (info) auth.proxyAddress = addr;
    self.twabAddress = info ? addr : nil;

    static _Atomic int logs;
    if (atomic_fetch_add(&logs, 1) < 30) {
        NSString *enc = [m valueForHTTPHeaderField:@"Content-Encoding"];
        os_log(OS_LOG_DEFAULT,
               "[TWAB-Proxy] unhooked gql %{public}@ (%lu bytes%{public}s%{public}@%{public}s): %{public}s",
               twab_operationNames(body), (unsigned long)body.length,
               enc.length ? ", encoding " : "", enc ?: @"", tokens ? ", asks for stream tokens" : "",
               info ? "via proxy" : tokens ? "direct (no proxy up)" : "direct");
    }

    // Our own session hook would otherwise route this request again.
    NSMutableDictionary *td = [NSThread currentThread].threadDictionary;
    td[@"twab_inProxyDispatch"] = @YES;
    self.twabSession = [NSURLSession sessionWithConfiguration:cfg delegate:auth delegateQueue:nil];
    self.twabTask = [self.twabSession dataTaskWithRequest:m];
    [td removeObjectForKey:@"twab_inProxyDispatch"];
    [self.twabTask resume];
}

- (void)stopLoading {
    [self.twabTask cancel];
    [self.twabSession invalidateAndCancel];
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))ch {
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    ch(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    [self.client URLProtocol:self didLoadData:data];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (error) [self.client URLProtocol:self didFailWithError:error];
    else [self.client URLProtocolDidFinishLoading:self];
    [session finishTasksAndInvalidate];
}

@end

__attribute__((constructor)) static void twab_gqlProtocolInit(void) {
    [NSURLProtocol registerClass:TWABGqlProtocol.class];  // the shared session
}
