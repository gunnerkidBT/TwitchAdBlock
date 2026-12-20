#import "TWABPerf.h"
#import "TWABCompat.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <unistd.h>
#import "SettingsKeys.h"

// ─── Unmute VODs ─────────────────────────────────────────────────────────────
// Twitch mutes copyrighted music in VODs by pointing the playlist at a silent
// copy of those segments. For a day or two after the stream the original
// segment (with sound) is still on the CDN. This puts the original back.
//
// The IVS player fetches VOD playlists past every request/delegate hook we
// have, so this works one level lower: an NSURLProtocol added to every
// NSURLSession as it's created. The protocol only claims CloudFront VOD media
// playlists, fetches them itself, rewrites the muted segment lines and hands
// the result to the player. Everything else passes through untouched.
//
//  .ts VODs:   "N-unmuted.ts" is refused, "N-muted.ts" is silent, "N.ts" is the
//              original while the CDN still has it.
//  fMP4 VODs:  only logged for now (Twitch serves them differently).

extern NSUserDefaults *tweakDefaults;

// Sub-only VODs ride the same seam: the engine's usher /vod/ fetch (which 403s
// for sub-only VODs) reaches this protocol, where a CDN-rebuilt master is
// swapped in. Reconstruction lives in SubVOD.x.
extern BOOL twab_subVodWantsUsher(NSURLRequest *request);
extern NSData *twab_subVodMasterData(NSURLRequest *request);
extern NSData *twab_subVodRewriteMediaPlaylist(NSData *data, NSURLRequest *request);
extern NSData *twab_subVodCachedPlaylist(NSString *urlString);
extern void twab_subVodStorePlaylist(NSString *urlString, NSData *data);

// A VOD rebuilt from the CDN: sub-only or recovered (unlisted/deleted). Both use
// the usher-swap + single-rendition manifest path here.
static BOOL twab_vodRebuildOn(void) {
    return [tweakDefaults boolForKey:TWABKeySubOnlyVODs] || [tweakDefaults boolForKey:TWABKeyRecoverVODs];
}

static NSString *const kTWABUnmuteMark = @"twab-unmute";

@interface TWABUnmuteProtocol : NSURLProtocol
@property (nonatomic, strong) NSURLSessionDataTask *twabTask;
@property (atomic) BOOL twabStopped;
@end

static NSURLSession *twab_unmuteSession(void) {
    static NSURLSession *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        cfg.timeoutIntervalForRequest = 6;
        cfg.timeoutIntervalForResource = 10;
        cfg.HTTPShouldSetCookies = NO;
        cfg.HTTPCookieStorage = nil;
        cfg.URLCache = nil;
        cfg.HTTPMaximumConnectionsPerHost = 6;  // a wider burst gets the player itself 403d
        // The source ("chunked") CDN path 403s a header-less request; the web
        // player's Referer/Origin get it served.
        cfg.HTTPAdditionalHeaders = @{ @"Referer": @"https://www.twitch.tv/", @"Origin": @"https://www.twitch.tv" };
        s = [NSURLSession sessionWithConfiguration:cfg];
    });
    return s;
}

// ─── What was restored, for the seek bar ─────────────────────────────────────
// Per VOD quality ("<vod folder>/<quality>"): playlist length and each muted
// segment's time span and whether its sound came back.
static NSMutableDictionary<NSString *, NSDictionary *> *twab_unmuteResults(void) {
    static NSMutableDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
static NSString *twab_activeQuality;  // the quality the player is loading segments from

static NSString *twab_qualityKey(NSURL *url) {
    NSArray<NSString *> *c = url.pathComponents;
    if (c.count < 3) return nil;
    return [NSString stringWithFormat:@"%@/%@", c[c.count - 3], c[c.count - 2]];
}

static void twab_refreshScrubBars(void);

// ─── Active quality ──────────────────────────────────────────────────────────
static void twab_unmuteObserve(NSURL *url) {
    NSString *host = url.host.lowercaseString, *path = url.path ?: @"";
    NSString *ext = path.pathExtension.lowercaseString;
    // A VOD segment: note which quality is playing, so the seek bar shows that one.
    // The player samples other qualities while it adapts, so only switch after
    // a few segments in a row come from the new one.
    if ([host hasSuffix:@"cloudfront.net"] && ([ext isEqualToString:@"ts"] || [ext isEqualToString:@"mp4"])) {
        NSString *key = twab_qualityKey(url);
        static NSString *candidate;
        static NSUInteger streak;
        BOOL changed = NO;
        @synchronized (twab_unmuteResults()) {
            if (key && ![key isEqualToString:twab_activeQuality]) {
                if ([key isEqualToString:candidate]) streak++;
                else { candidate = key; streak = 1; }
                if (!twab_activeQuality || streak >= 4) { twab_activeQuality = key; changed = YES; streak = 0; }
            } else {
                streak = 0;
            }
        }
        if (changed) twab_refreshScrubBars();
    }
}

// ─── Checking for originals ──────────────────────────────────────────────────
static NSMutableDictionary<NSString *, NSNumber *> *twab_probeCache(void) {
    static NSMutableDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}

// HEADs for each URL, all in flight at once without tying up threads; waits
// (on the caller's background thread only) until they're done or `deadline`
// passes. Results per URL: @YES served, @NO refused, NSNull not answered in time.
static NSArray *twab_originalsExist(NSArray<NSURL *> *urls, NSTimeInterval deadline) {
    NSMutableArray *results = [NSMutableArray arrayWithCapacity:urls.count];
    dispatch_group_t group = dispatch_group_create();
    for (NSUInteger k = 0; k < urls.count; k++) {
        NSString *key = urls[k].absoluteString;
        NSNumber *known;
        @synchronized (twab_probeCache()) { known = twab_probeCache()[key]; }
        // Originals get removed over time; a stale "served" answer 403s mid-playback.
        if (known && known.doubleValue > 0 && NSDate.timeIntervalSinceReferenceDate - known.doubleValue > 120) known = nil;
        if (known) known = @(known.doubleValue > 0);
        [results addObject:known ?: (id)NSNull.null];
        if (known) continue;
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:urls[k]];
        req.HTTPMethod = @"HEAD";
        req.timeoutInterval = deadline;
        [req setValue:@"https://www.twitch.tv/" forHTTPHeaderField:@"Referer"];
        [NSURLProtocol setProperty:@YES forKey:kTWABUnmuteMark inRequest:req];
        dispatch_group_enter(group);
        [[twab_unmuteSession() dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            NSInteger status = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
            if (status) {  // a network error isn't an answer; don't cache it
                BOOL ok = status == 200;
                @synchronized (twab_probeCache()) { twab_probeCache()[key] = ok ? @(NSDate.timeIntervalSinceReferenceDate) : @0.0; }
                @synchronized (results) { results[k] = @(ok); }
            }
            dispatch_group_leave(group);
        }] resume];
    }
    dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(deadline * NSEC_PER_SEC)));
    @synchronized (results) { return [results copy]; }
}

// ─── VODs Twitch served normally ─────────────────────────────────────────────
// Playlists listed in a master usher really returned. They go to the player
// over its normal path.
static NSMutableSet<NSString *> *twab_servedPlaylists(void) {
    static NSMutableSet *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableSet set]; });
    return d;
}
static NSString *twab_playlistKey(NSURL *url) {
    return [NSString stringWithFormat:@"%@%@", url.host.lowercaseString, url.path];
}
static void twab_noteServedMaster(NSData *data, NSURL *masterURL) {
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    for (NSString *raw in [text componentsSeparatedByString:@"\n"]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!line.length || [line hasPrefix:@"#"]) continue;
        NSURL *u = [NSURL URLWithString:line relativeToURL:masterURL].absoluteURL;
        if (u.host) @synchronized (twab_servedPlaylists()) { [twab_servedPlaylists() addObject:twab_playlistKey(u)]; }
    }
}
static BOOL twab_wasServed(NSURL *url) {
    @synchronized (twab_servedPlaylists()) { return [twab_servedPlaylists() containsObject:twab_playlistKey(url)]; }
}

// ─── The rewrite ─────────────────────────────────────────────────────────────
static NSData *twab_unmutePlaylist(NSData *data, NSURL *playlistURL) {
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (![text hasPrefix:@"#EXTM3U"]) return data;
    NSMutableArray<NSString *> *lines = [[text componentsSeparatedByString:@"\n"] mutableCopy];

    // Muted .ts lines: index -> base ("…/123" for "…/123-muted.ts"), with
    // each one's time span (from the #EXTINF durations) for the seek bar.
    NSMutableArray<NSNumber *> *indexes = [NSMutableArray array];
    NSMutableArray<NSString *> *bases = [NSMutableArray array];
    NSMutableArray<NSNumber *> *wasUnmuted = [NSMutableArray array];
    NSMutableArray<NSNumber *> *starts = [NSMutableArray array], *ends = [NSMutableArray array];
    // fMP4 is inverted: "-unmuted.mp4" is the original (served), "-muted.mp4" is
    // the silent one. Track them for restore + seek-bar recolour.
    NSMutableArray<NSNumber *> *fmp4Idx = [NSMutableArray array], *fmp4Un = [NSMutableArray array];
    NSMutableArray<NSString *> *fmp4Base = [NSMutableArray array];
    NSMutableArray<NSNumber *> *fmp4Start = [NSMutableArray array], *fmp4End = [NSMutableArray array];
    NSUInteger fmp4Muted = 0, fmp4Unmuted = 0;
    double clock = 0, nextDuration = 0;
    for (NSUInteger i = 0; i < lines.count; i++) {
        NSString *line = [lines[i] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if ([line hasPrefix:@"#EXTINF:"]) { nextDuration = [line substringFromIndex:8].doubleValue; continue; }
        if (!line.length || [line hasPrefix:@"#"]) continue;
        double start = clock;
        clock += nextDuration;
        nextDuration = 0;
        BOOL unmutedTS = [line hasSuffix:@"-unmuted.ts"], mutedTS = !unmutedTS && [line hasSuffix:@"-muted.ts"];
        if (unmutedTS || mutedTS) {
            [indexes addObject:@(i)];
            [bases addObject:[line substringToIndex:line.length - (unmutedTS ? 11 : 9)]];
            [wasUnmuted addObject:@(unmutedTS)];
            [starts addObject:@(start)]; [ends addObject:@(clock)];
        } else if ([line hasSuffix:@"-muted.mp4"] || [line hasSuffix:@"-unmuted.mp4"]) {
            BOOL un = [line hasSuffix:@"-unmuted.mp4"];
            un ? fmp4Unmuted++ : fmp4Muted++;
            [fmp4Idx addObject:@(i)];
            [fmp4Base addObject:[line substringToIndex:line.length - (un ? 12 : 10)]];
            [fmp4Un addObject:@(un)];
            [fmp4Start addObject:@(start)]; [fmp4End addObject:@(clock)];
        }
    }

    static NSMutableSet *reported;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ reported = [NSMutableSet set]; });
    NSString *where = [NSString stringWithFormat:@"%@ …/%@", playlistURL.host,
                       [[playlistURL.pathComponents subarrayWithRange:NSMakeRange(MAX((NSInteger)playlistURL.pathComponents.count - 2, 0),
                         MIN((NSUInteger)2, playlistURL.pathComponents.count))] componentsJoinedByString:@"/"]];

    if (!indexes.count) {
        if (!fmp4Idx.count) return data;
        // fMP4 VOD: the "-unmuted.mp4" segments are the originals and already
        // play; restore any silent "-muted.mp4" to "-unmuted.mp4" the CDN keeps,
        // then record every section's state so the seek-bar marks recolour.
        NSMutableArray<NSURL *> *check = [NSMutableArray array];
        NSMutableArray<NSNumber *> *checkK = [NSMutableArray array];
        for (NSUInteger k = 0; k < fmp4Idx.count; k++)
            if (![fmp4Un[k] boolValue]) {
                [check addObject:[NSURL URLWithString:[fmp4Base[k] stringByAppendingString:@"-unmuted.mp4"] relativeToURL:playlistURL].absoluteURL];
                [checkK addObject:@(k)];
            }
        NSArray *ok = check.count ? twab_originalsExist(check, 10) : @[];
        NSMutableDictionary<NSNumber *, NSNumber *> *restoredK = [NSMutableDictionary dictionary];
        for (NSUInteger j = 0; j < checkK.count; j++) restoredK[checkK[j]] = @(j < ok.count && [ok[j] isEqual:@YES]);
        NSMutableArray *ranges = [NSMutableArray arrayWithCapacity:fmp4Idx.count];
        NSUInteger restored = 0;
        for (NSUInteger k = 0; k < fmp4Idx.count; k++) {
            BOOL un = [fmp4Un[k] boolValue];
            BOOL back = un || [restoredK[@(k)] boolValue];
            if (back && !un) {
                NSUInteger i = fmp4Idx[k].unsignedIntegerValue;
                BOOL cr = [lines[i] hasSuffix:@"\r"];
                NSString *l = [fmp4Base[k] stringByAppendingString:@"-unmuted.mp4"];
                lines[i] = cr ? [l stringByAppendingString:@"\r"] : l;
            }
            if (back) restored++;
            if (back && !un) twab_featureWorked(@"unmute-vods");
            [ranges addObject:@[fmp4Start[k], fmp4End[k], @(back)]];
        }
        NSString *qkey = twab_qualityKey(playlistURL);
        if (qkey && clock > 0) {
            @synchronized (twab_unmuteResults()) { twab_unmuteResults()[qkey] = @{ @"total": @(clock), @"ranges": ranges }; }
            twab_refreshScrubBars();
        }
        BOOL first;
        NSString *summary = [NSString stringWithFormat:@"%@|mp4|%lu", where, (unsigned long)restored];
        @synchronized (reported) { first = ![reported containsObject:summary]; if (first) [reported addObject:summary]; }
        if (first)
            os_log(OS_LOG_DEFAULT, "[TWAB-Unmute] %{public}@: %lu fMP4 muted segments, sound on %lu",
                   where, (unsigned long)fmp4Idx.count, (unsigned long)restored);
        return [[lines componentsJoinedByString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding] ?: data;
    }

    // Originals are removed for the whole VOD at once, so check one first.
    NSURL *(^originalURL)(NSUInteger) = ^NSURL *(NSUInteger k) {
        return [NSURL URLWithString:[bases[k] stringByAppendingString:@".ts"] relativeToURL:playlistURL].absoluteURL;
    };
    // Twitch removes originals in scattered patches, not in order, so a few
    // samples can all miss while hundreds remain: check every one.
    NSMutableArray<NSURL *> *urls = [NSMutableArray arrayWithCapacity:indexes.count];
    for (NSUInteger k = 0; k < indexes.count; k++) [urls addObject:originalURL(k)];
    // Anything not answered in time stays muted rather than risk a 403.
    NSArray *ok = twab_originalsExist(urls, 3);
    BOOL originals = [ok containsObject:@YES];

    NSUInteger restored = 0, keptMuted = 0, unanswered = 0;
    NSMutableArray *ranges = [NSMutableArray arrayWithCapacity:indexes.count];
    for (NSUInteger k = 0; k < indexes.count; k++) {
        NSUInteger i = indexes[k].unsignedIntegerValue;
        BOOL cr = [lines[i] hasSuffix:@"\r"];
        id result = k < ok.count ? ok[k] : nil;
        BOOL back = [result isEqual:@YES];
        NSString *line;
        if (back) { line = [bases[k] stringByAppendingString:@".ts"]; restored++; }
        else {
            line = [bases[k] stringByAppendingString:@"-muted.ts"]; keptMuted++;
            if (originals && ![result isKindOfClass:NSNumber.class]) unanswered++;
        }
        lines[i] = cr ? [line stringByAppendingString:@"\r"] : line;
        [ranges addObject:@[starts[k], ends[k], @(back)]];
    }
    NSString *qualityKey = twab_qualityKey(playlistURL);
    if (qualityKey && clock > 0) {
        @synchronized (twab_unmuteResults()) {
            twab_unmuteResults()[qualityKey] = @{ @"total": @(clock), @"ranges": ranges };
        }
        twab_refreshScrubBars();
    }
    BOOL first;
    NSString *summary = [NSString stringWithFormat:@"%@|%lu|%lu", where, (unsigned long)restored, (unsigned long)keptMuted];
    @synchronized (reported) { first = ![reported containsObject:summary]; if (first) [reported addObject:summary]; }
    if (restored) twab_featureWorked(@"unmute-vods");
    if (first)
        os_log(OS_LOG_DEFAULT, "[TWAB-Unmute] %{public}@: %lu muted segments, sound restored on %lu, %lu stay muted (%lu not answered in time)%{public}s",
               where, (unsigned long)indexes.count, (unsigned long)restored, (unsigned long)keptMuted,
               (unsigned long)unanswered, originals ? "" : " (Twitch no longer has the originals)");
    NSData *out = [[lines componentsJoinedByString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    return out ?: data;
}

// ─── The protocol ────────────────────────────────────────────────────────────
@implementation TWABUnmuteProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    TWAB_PERF("unmute canInit");
    if ([NSURLProtocol propertyForKey:kTWABUnmuteMark inRequest:request]) return NO;
    BOOL unmuteOn = [tweakDefaults boolForKey:TWABKeyUnmuteVODs];
    BOOL subOn = twab_vodRebuildOn();
    if (!unmuteOn && !subOn) return NO;
    NSURL *url = request.URL;
    if (![url.scheme.lowercaseString hasPrefix:@"http"]) return NO;
    if (![request.HTTPMethod isEqualToString:@"GET"] && request.HTTPMethod.length) return NO;
    if (unmuteOn) twab_unmuteObserve(url);
    // Sub-only: answer the engine's usher VOD master request ourselves.
    if (subOn && twab_subVodWantsUsher(request)) return YES;
    NSString *host = url.host.lowercaseString, *path = url.path ?: @"";
    BOOL vodHost = [host hasSuffix:@"cloudfront.net"] || [host hasPrefix:@"vod-"];
    BOOL mediaPlaylist = [path hasSuffix:@".m3u8"] &&
        ([path containsString:@"index-dvr"] || [path containsString:@"index-muted"] ||
         [path.lastPathComponent hasPrefix:@"highlight-"]);
    // Unmute rewrites to the originals; sub-only forces -muted so the rebuilt
    // VOD plays. Either reason claims the same CDN media playlists.
    return vodHost && mediaPlaylist;
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

- (void)twab_run:(void (^)(void))block {
    if (!self.twabStopped) block();
}

- (void)startLoading {
    NSMutableURLRequest *req = [self.request mutableCopy];
    [NSURLProtocol setProperty:@YES forKey:kTWABUnmuteMark inRequest:req];
    NSThread *clientThread = NSThread.currentThread;
    __weak TWABUnmuteProtocol *weakSelf = self;
    void (^onClient)(void (^)(void)) = ^(void (^block)(void)) {
        TWABUnmuteProtocol *s = weakSelf;
        if (!s) return;
        [s performSelector:@selector(twab_run:) onThread:clientThread withObject:[block copy]
             waitUntilDone:NO modes:@[NSRunLoopCommonModes]];
    };
    [self twab_fetch:req attempt:0 onClient:onClient];
}

- (void)twab_fetch:(NSMutableURLRequest *)req attempt:(NSInteger)attempt onClient:(void (^)(void (^)(void)))onClient {
    __weak TWABUnmuteProtocol *weakSelf = self;
    // Already have this immutable sub-only manifest: serve it without asking the
    // CDN again. The master is single-rendition, so the player fetches just one
    // manifest — a live fetch of one doesn't trip the throttle; a burst would.
    if (![self.request.URL.host isEqualToString:@"usher.ttvnw.net"] &&
        twab_vodRebuildOn() && !twab_wasServed(self.request.URL)) {
        NSData *cached = twab_subVodCachedPlaylist(self.request.URL.absoluteString);
        if (cached.length) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                TWABUnmuteProtocol *s = weakSelf;
                if (!s || s.twabStopped) return;
                NSData *body = [tweakDefaults boolForKey:TWABKeyUnmuteVODs]
                    ? twab_unmutePlaylist(cached, s.request.URL)
                    : twab_subVodRewriteMediaPlaylist(cached, s.request);
                NSURLResponse *out = [[NSHTTPURLResponse alloc] initWithURL:s.request.URL statusCode:200 HTTPVersion:@"HTTP/1.1"
                    headerFields:@{ @"Content-Type": @"application/vnd.apple.mpegurl",
                                    @"Content-Length": [NSString stringWithFormat:@"%lu", (unsigned long)body.length] }];
                onClient(^{
                    [s.client URLProtocol:s didReceiveResponse:out cacheStoragePolicy:NSURLCacheStorageNotAllowed];
                    [s.client URLProtocol:s didLoadData:body];
                    [s.client URLProtocolDidFinishLoading:s];
                });
            });
            return;
        }
    }
    self.twabTask = [twab_unmuteSession() dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            TWABUnmuteProtocol *s = weakSelf;
            if (!s || s.twabStopped) return;
            NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
            NSData *body = data ?: [NSData data];
            NSInteger status = http ? http.statusCode : 200;
            BOOL usherReq = [s.request.URL.host isEqualToString:@"usher.ttvnw.net"];
            if (error) {
                os_log(OS_LOG_DEFAULT, "[TWAB-VOD] %{public}@%{public}@ failed: %{public}@ %ld",
                       s.request.URL.host, s.request.URL.path, error.domain, (long)error.code);
                onClient(^{ [s.client URLProtocol:s didFailWithError:error]; });
                return;
            }
            BOOL subPlaylist = !usherReq && !twab_wasServed(s.request.URL) && twab_vodRebuildOn();
            // The CDN refuses this manifest for 10–15s at a time, then serves it.
            // Retry until it clears; we only pay this once, since the good copy is
            // cached below and every later request is served from it.
            if (subPlaylist && status != 200 && attempt < 20) {
                if (attempt == 0 || attempt == 10)
                    os_log(OS_LOG_DEFAULT, "[TWAB-VOD] %{public}@ refused (%ld), retrying (try %ld of 20)",
                           s.request.URL.path, (long)status, (long)attempt + 1);
                usleep(700000);  // ~0.7s between tries, ~14s total
                if (s.twabStopped) return;
                [s twab_fetch:req attempt:attempt + 1 onClient:onClient];
                return;
            }
            // Still refused: fall back to the copy saved during the rebuild.
            if (subPlaylist && status != 200) {
                NSData *cached = twab_subVodCachedPlaylist(s.request.URL.absoluteString);
                os_log(OS_LOG_DEFAULT, "[TWAB-VOD] %{public}@ still refused (%ld) after 20 tries, %{public}s",
                       s.request.URL.path, (long)status, cached.length ? "using saved copy" : "no saved copy");
                if (cached.length) { body = cached; status = 200; http = nil; }
            }
            // Keep the good copy so later requests skip the CDN (and its 403s).
            if (subPlaylist && status == 200 && body.length)
                twab_subVodStorePlaylist(s.request.URL.absoluteString, body);
            BOOL usherVod = twab_vodRebuildOn() && twab_subVodWantsUsher(s.request);
            if (usherVod) {
                // A real master (normal VOD) passes through; a refusal (sub-only
                // VOD) is replaced with the CDN-rebuilt master, sent as a 200.
                BOOL realMaster = status == 200 && body.length >= 7 &&
                    [[body subdataWithRange:NSMakeRange(0, 7)] isEqualToData:[@"#EXTM3U" dataUsingEncoding:NSASCIIStringEncoding]];
                if (realMaster) {
                    twab_noteServedMaster(body, s.request.URL);
                } else {
                    NSData *master = twab_subVodMasterData(s.request);  // blocking, usually cached
                    os_log(OS_LOG_DEFAULT, "[TWAB-VOD] usher %{public}@ refused (%ld): %{public}s",
                           s.request.URL.path.lastPathComponent, (long)status,
                           master.length ? "served the rebuilt playlist" : "rebuild failed, passing the refusal on");
                    if (master.length) { body = master; status = 200; http = nil; }
                }
            } else if (status != 200) {
                os_log(OS_LOG_DEFAULT, "[TWAB-VOD] %{public}@%{public}@ answered %ld",
                       s.request.URL.host, s.request.URL.path, (long)status);
            } else if (status == 200 && body.length) {
                // Unmute (restore originals) when it's on — on reconstructed
                // sub-only/recovered VODs too, now that they're single-rendition
                // and the probe session is capped. Otherwise just force -muted.
                body = [tweakDefaults boolForKey:TWABKeyUnmuteVODs]
                    ? twab_unmutePlaylist(body, s.request.URL)
                    : twab_subVodRewriteMediaPlaylist(body, s.request);
            }
            NSURLResponse *out = response;
            if (http) {
                NSMutableDictionary *headers = [http.allHeaderFields mutableCopy];
                [headers removeObjectForKey:@"Content-Encoding"];  // the body is already decoded
                headers[@"Content-Length"] = [NSString stringWithFormat:@"%lu", (unsigned long)body.length];
                out = [[NSHTTPURLResponse alloc] initWithURL:s.request.URL statusCode:status
                                                 HTTPVersion:@"HTTP/1.1" headerFields:headers] ?: response;
            } else if (status == 200) {   // synthesised 200: usher master swap or cached-playlist fallback
                out = [[NSHTTPURLResponse alloc] initWithURL:s.request.URL statusCode:200 HTTPVersion:@"HTTP/1.1"
                                    headerFields:@{ @"Content-Type": @"application/vnd.apple.mpegurl",
                                                    @"Content-Length": [NSString stringWithFormat:@"%lu", (unsigned long)body.length] }] ?: response;
            }
            onClient(^{
                [s.client URLProtocol:s didReceiveResponse:out cacheStoragePolicy:NSURLCacheStorageNotAllowed];
                [s.client URLProtocol:s didLoadData:body];
                [s.client URLProtocolDidFinishLoading:s];
            });
        });
    }];
    [self.twabTask resume];
}

- (void)stopLoading {
    self.twabStopped = YES;
    [self.twabTask cancel];
}

@end

// ─── Adding the protocol to each session ─────────────────────────────────────
// Only while the setting is on when the session is made (Twitch makes its
// player sessions at launch, so turning it on takes a restart).
static NSURLSessionConfiguration *twab_unmuteConfig(NSURLSessionConfiguration *configuration) {
    if (!configuration || configuration.identifier.length) return configuration;  // background sessions can't
    // TWABGqlProtocol (TWABGqlProtocol.m): Twitch data requests that skip our
    // session hooks (the Home feed's first page) get their stream tokens via
    // the proxy. It checks the proxy settings itself on every request.
    BOOL vodOn = [tweakDefaults boolForKey:TWABKeyUnmuteVODs] || twab_vodRebuildOn();
    Class gql = [tweakDefaults boolForKey:TWABKeyAdBlockEnabled] ? NSClassFromString(@"TWABGqlProtocol") : nil;
    NSMutableArray *ours = [NSMutableArray array];
    if (vodOn) [ours addObject:TWABUnmuteProtocol.class];
    if (gql) [ours addObject:gql];
    NSArray *classes = configuration.protocolClasses ?: @[];
    [ours removeObjectsInArray:classes];
    if (!ours.count) return configuration;
    NSURLSessionConfiguration *copy = [configuration copy];
    copy.protocolClasses = [ours arrayByAddingObjectsFromArray:classes];
    return copy;
}

// ─── Seek bar: restored sections in green ────────────────────────────────────
// The player's VideoScrubbingBarView draws one MutedRegionView per muted
// section. After it lays them out, those whose whole span had its sound
// restored (for the quality that's playing) are recoloured.
@interface UISlider (TWABUnmute)
@end

static NSHashTable<UIView *> *twab_scrubBars(void) {
    static NSHashTable *t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [NSHashTable weakObjectsHashTable]; });
    return t;
}

static char twab_mutedColorKey;   // Twitch's own colour for the mark
static char twab_wantColorKey;    // ours, while its sound is restored
static BOOL twab_settingRegionColor;

static void twab_collectRegions(UIView *view, Class cls, int depth, NSMutableArray *out) {
    for (UIView *sub in view.subviews) {
        if ([sub isKindOfClass:cls]) [out addObject:sub];
        else if (depth > 0) twab_collectRegions(sub, cls, depth - 1, out);
    }
}

static void twab_recolorMutedRegions(UIView *bar) {
    [twab_scrubBars() addObject:bar];
    static Class regionCls;
    if (!regionCls) regionCls = objc_getClass("_TtCC6Twitch21VideoScrubbingBarViewP33_2ACD704514FAC978B3BA8BB4960F347715MutedRegionView");
    if (!regionCls) return;
    NSMutableArray<UIView *> *regions = [NSMutableArray array];
    twab_collectRegions(bar, regionCls, 3, regions);
    if (!regions.count) return;

    NSDictionary *result = nil;
    @synchronized (twab_unmuteResults()) {
        result = twab_activeQuality ? twab_unmuteResults()[twab_activeQuality] : nil;
        // Before playback starts: the quality with the most sound restored.
        if (!result) {
            NSUInteger best = 0;
            for (NSDictionary *r in twab_unmuteResults().allValues) {
                NSUInteger n = 0;
                for (NSArray *range in r[@"ranges"]) n += [range[2] boolValue];
                if (n >= best) { best = n; result = r; }
            }
        }
    }
    double total = [result[@"total"] doubleValue];
    NSArray *ranges = result[@"ranges"];

    CGRect track = [bar respondsToSelector:@selector(trackRectForBounds:)]
        ? [(UISlider *)bar trackRectForBounds:bar.bounds] : bar.bounds;
    if (track.size.width <= 0) return;
    UIColor *restoredColor = [UIColor colorWithRed:0x00/255.0 green:0xDB/255.0 blue:0x84/255.0 alpha:1];
    for (UIView *region in regions) {
        if (!objc_getAssociatedObject(region, &twab_mutedColorKey))
            objc_setAssociatedObject(region, &twab_mutedColorKey, region.backgroundColor ?: UIColor.clearColor,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UIColor *original = objc_getAssociatedObject(region, &twab_mutedColorKey);
        BOOL allBack = NO;
        if (total > 0 && ranges.count && [tweakDefaults boolForKey:TWABKeyUnmuteVODs]) {
            CGRect f = [region convertRect:region.bounds toView:bar];
            double t0 = (CGRectGetMinX(f) - CGRectGetMinX(track)) / track.size.width * total;
            double t1 = (CGRectGetMaxX(f) - CGRectGetMinX(track)) / track.size.width * total;
            // A pixel is a few seconds on a long VOD; ignore overlaps under 1s.
            NSUInteger overlapping = 0, back = 0;
            for (NSArray *r in ranges) {
                double s = [r[0] doubleValue], e = [r[1] doubleValue];
                if (e <= t0 + 1 || s >= t1 - 1) continue;
                overlapping++;
                back += [r[2] boolValue];
            }
            allBack = overlapping > 0 && back == overlapping;
        }
        objc_setAssociatedObject(region, &twab_wantColorKey, allBack ? restoredColor : nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UIColor *want = allBack ? restoredColor : original;
        if (![region.backgroundColor isEqual:want]) {
            twab_settingRegionColor = YES;
            region.backgroundColor = want;
            twab_settingRegionColor = NO;
        }
    }
}

static void twab_refreshScrubBars(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        for (UIView *bar in twab_scrubBars().allObjects) twab_recolorMutedRegions(bar);
    });
}

%hook _TtC6Twitch21VideoScrubbingBarView
- (void)layoutSubviews {
    %orig;
    twab_recolorMutedRegions((UIView *)self);
}
%end

// Twitch re-sets the mark's colour outside layout; keep ours while it's
// restored, and remember Twitch's as the one to go back to.
%hook _TtCC6Twitch21VideoScrubbingBarViewP33_2ACD704514FAC978B3BA8BB4960F347715MutedRegionView
- (void)setBackgroundColor:(UIColor *)color {
    if (twab_settingRegionColor) { %orig; return; }
    if (color) objc_setAssociatedObject(self, &twab_mutedColorKey, color, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIColor *want = objc_getAssociatedObject(self, &twab_wantColorKey);
    %orig(want ?: color);
}
%end

%hook NSURLSession
+ (NSURLSession *)sessionWithConfiguration:(NSURLSessionConfiguration *)configuration
                                  delegate:(id)delegate
                             delegateQueue:(NSOperationQueue *)queue {
    NSURLSessionConfiguration *c = twab_unmuteConfig(configuration);
    return %orig(c, delegate, queue);
}
+ (NSURLSession *)sessionWithConfiguration:(NSURLSessionConfiguration *)configuration {
    NSURLSessionConfiguration *c = twab_unmuteConfig(configuration);
    return %orig(c);
}
%end
