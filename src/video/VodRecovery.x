#import "TWABCompat.h"
#import "TWABLogTools.h"
#import "JSONDig.h"
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <os/log.h>
#import "SettingsKeys.h"

// ─── Recover VODs ────────────────────────────────────────────────────────────
// A channel's unlisted and deleted broadcasts aren't in Twitch's own video list,
// but the video files often survive on the CDN for a while. A public third-party
// index (vodvod.top) keeps the stream id + start time for past broadcasts; from
// those the CDN storage folder is derived and the VOD is rebuilt the same way a
// sub-only VOD is. This file does discovery + folder resolution; the rebuild and
// playback swap reuse SubVOD.x (it asks twab_recoveryCdnBase for a known folder
// before falling back to the usual GQL lookup).

extern NSUserDefaults *tweakDefaults;

void twab_recoveryNoteRealVideo(NSString *login, NSString *videoId);  // defined below
static void twab_recoveryLearnMuteShape(NSDictionary *video);          // defined below

static NSString *const kVodVodAPI = @"https://api.vodvod.top/channels/@";

// Where Twitch keeps VOD storage, most common first, then the older vod-* hosts.
static NSArray<NSString *> *twab_recoveryHosts(void) {
    static NSArray *h; static dispatch_once_t o;
    dispatch_once(&o, ^{ h = @[
        @"d3vd9lfkzbru3h.cloudfront.net", @"d2nvs31859zcd8.cloudfront.net", @"d3stzm2eumvgb4.cloudfront.net",
        @"d1m7jfoe9zdc1j.cloudfront.net", @"d2vi6trrdongqn.cloudfront.net", @"d3fi1amfgojobc.cloudfront.net",
        @"dgeft87wbj63p.cloudfront.net", @"ddacn6pr5v0tl.cloudfront.net", @"d2e2de1etea730.cloudfront.net",
        @"dqrpb9wgowsf5.cloudfront.net", @"ds0h3roq6wcgc.cloudfront.net", @"d2aba1wr3818hz.cloudfront.net",
        @"d3c27h4odz752x.cloudfront.net", @"d1ymi26ma8va5x.cloudfront.net", @"d1mhjrowxxagfy.cloudfront.net",
        @"d36nr0u3xmc4mm.cloudfront.net", @"d1oca24q5dwo6d.cloudfront.net", @"d2um2qdswy1tb0.cloudfront.net",
        @"vod-secure.twitch.tv", @"vod-metro.twitch.tv", @"vod-pop-secure.twitch.tv" ]; });
    return h;
}

static NSURLSession *twab_recoverySession(void) {
    static NSURLSession *s; static dispatch_once_t o;
    dispatch_once(&o, ^{
        NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        cfg.timeoutIntervalForRequest = 8;
        cfg.timeoutIntervalForResource = 8;
        cfg.HTTPShouldSetCookies = NO;
        cfg.HTTPAdditionalHeaders = @{ @"Referer": @"https://www.twitch.tv/", @"Origin": @"https://www.twitch.tv",
                                       @"User-Agent": @"Mozilla/5.0" };
        s = [NSURLSession sessionWithConfiguration:cfg];
    });
    return s;
}

// ─── State ───────────────────────────────────────────────────────────────────
static NSObject *twab_recoveryLock(void) {
    static NSObject *l; static dispatch_once_t o; dispatch_once(&o, ^{ l = [NSObject new]; });
    return l;
}
// login(lowercased) -> NSArray of stream dicts {id,start,title,game,duration,login}; cached 10 min.
static NSMutableDictionary *twab_recoveryChannels(void) {
    static NSMutableDictionary *d; static dispatch_once_t o; dispatch_once(&o, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
// streamID -> @{login,epoch}: enough to derive the folder at playback.
static NSMutableDictionary *twab_recoveryMeta(void) {
    static NSMutableDictionary *d; static dispatch_once_t o; dispatch_once(&o, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
// streamID -> cdnBase ("https://host/folder") once a probe found it; "" = not found.
static NSMutableDictionary *twab_recoveryResolved(void) {
    static NSMutableDictionary *d; static dispatch_once_t o; dispatch_once(&o, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
static NSMutableSet *twab_recoveryInFlight(void) {
    static NSMutableSet *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [NSMutableSet set]; });
    return s;
}

// ─── Folder name ─────────────────────────────────────────────────────────────
// sha1("login_streamID_epoch")[:20] + "_" + "login_streamID_epoch".
static NSString *twab_recoveryFolder(NSString *login, NSString *streamID, long long epoch) {
    NSString *key = [NSString stringWithFormat:@"%@_%@_%lld", login, streamID, epoch];
    NSData *kd = [key dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char dig[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(kd.bytes, (CC_LONG)kd.length, dig);
    NSMutableString *hex = [NSMutableString stringWithCapacity:40];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", dig[i]];
    return [NSString stringWithFormat:@"%@_%@", [hex substringToIndex:20], key];
}

// HEAD one folder's source playlist; YES on 200. Blocking (off-main callers).
static BOOL twab_recoveryHostHasFolder(NSString *host, NSString *folder) {
    NSURL *u = [NSURL URLWithString:[NSString stringWithFormat:@"https://%@/%@/chunked/index-dvr.m3u8", host, folder]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u];
    req.HTTPMethod = @"HEAD";
    __block NSInteger code = 0;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[twab_recoverySession() dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        code = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
        dispatch_semaphore_signal(done);
    }] resume];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)8 * NSEC_PER_SEC));
    return code == 200;
}

// Try every host for a given epoch; returns "https://host/folder" or nil.
static NSString *twab_recoveryProbeEpoch(NSString *login, NSString *streamID, long long epoch) {
    NSString *folder = twab_recoveryFolder(login, streamID, epoch);
    dispatch_semaphore_t gate = dispatch_semaphore_create(6);
    dispatch_group_t group = dispatch_group_create();
    __block NSString *found = nil;
    for (NSString *host in twab_recoveryHosts()) {
        dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER);
        @synchronized (group) { if (found) { dispatch_semaphore_signal(gate); break; } }
        dispatch_group_enter(group);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            if (twab_recoveryHostHasFolder(host, folder))
                @synchronized (group) { if (!found) found = [NSString stringWithFormat:@"https://%@/%@", host, folder]; }
            dispatch_semaphore_signal(gate);
            dispatch_group_leave(group);
        });
    }
    dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, (int64_t)12 * NSEC_PER_SEC));
    @synchronized (group) { return found; }
}

// ─── Public: the folder for a recovered VOD id, or nil. Blocking, cached. ─────
// SubVOD.x calls this before its GQL lookup. The start time from the index can be
// a second or two off the storage timestamp, so a few offsets are tried.
NSString *twab_recoveryCdnBase(NSString *streamID) {
    if (!streamID.length || ![tweakDefaults boolForKey:TWABKeyRecoverVODs]) return nil;
    NSDictionary *meta;
    @synchronized (twab_recoveryLock()) {
        NSString *hit = twab_recoveryResolved()[streamID];
        if (hit) return hit.length ? hit : nil;
        meta = twab_recoveryMeta()[streamID];
    }
    if (![meta isKindOfClass:NSDictionary.class]) return nil;  // not a recovered id
    NSString *login = meta[@"login"];
    long long base = [meta[@"epoch"] longLongValue];
    NSString *found = nil;
    for (NSNumber *off in @[@0, @(-1), @1, @(-2), @2]) {
        found = twab_recoveryProbeEpoch(login, streamID, base + off.longLongValue);
        if (found) break;
    }
    @synchronized (twab_recoveryLock()) { twab_recoveryResolved()[streamID] = found ?: @""; }
    os_log(OS_LOG_DEFAULT, "[TWAB-Recover] %{public}@ %{public}@ -> %{public}@", login, streamID,
           found ?: @"not on CDN");
    return found;
}

// ─── Discovery: fetch the channel's past streams from the index ──────────────
static long long twab_recoveryEpoch(NSString *iso) {
    if (![iso isKindOfClass:NSString.class]) return 0;
    static NSISO8601DateFormatter *f; static dispatch_once_t o;
    dispatch_once(&o, ^{ f = [NSISO8601DateFormatter new]; });
    NSDate *d = [f dateFromString:iso];
    return d ? (long long)d.timeIntervalSince1970 : 0;
}

static NSArray *twab_recoveryParse(NSData *data, NSString *login) {
    id j = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![j isKindOfClass:NSArray.class]) return nil;
    NSMutableArray *out = [NSMutableArray array];
    for (id item in (NSArray *)j) {
        id m = [item isKindOfClass:NSDictionary.class] ? item[@"Metadata"] : nil;
        if (![m isKindOfClass:NSDictionary.class]) continue;
        id sid = m[@"StreamID"];
        NSString *streamID = [sid isKindOfClass:NSString.class] ? sid :
                             [sid isKindOfClass:NSNumber.class] ? [sid stringValue] : nil;
        long long epoch = twab_recoveryEpoch(m[@"StartTime"]);
        if (!streamID.length || epoch <= 0) continue;
        id dur = [m[@"HlsDurationSeconds"] isKindOfClass:NSDictionary.class] ? m[@"HlsDurationSeconds"] : nil;
        BOOL valid = twab_digNumber(dur, @[@"Valid"]) != 0;
        if (!valid) continue;  // still live; no finished VOD yet
        NSString *who = [m[@"StreamerLoginAtStart"] isKindOfClass:NSString.class] ? m[@"StreamerLoginAtStart"] : login;
        id pub = [m[@"Public"] isKindOfClass:NSDictionary.class] ? m[@"Public"] : nil;
        id bf = [m[@"BytesFound"] isKindOfClass:NSDictionary.class] ? m[@"BytesFound"] : nil;
        [out addObject:@{ @"id": streamID, @"epoch": @(epoch), @"login": who ?: login,
                          @"title": twab_digString(m, @[@"TitleAtStart"]) ?: @"",
                          @"game": twab_digString(m, @[@"GameNameAtStart"]) ?: @"",
                          @"views": @((NSInteger)twab_digNumber(m, @[@"MaxViews"])),
                          // Public false = hidden (unlisted/deleted); that's what we surface.
                          @"public": @(twab_digNumber(pub, @[@"Bool"]) != 0),
                          @"bytes": @(!bf || twab_digNumber(bf, @[@"Bool"]) != 0),
                          @"duration": @(twab_digNumber(dur, @[@"Float64"])) }];
        @synchronized (twab_recoveryLock()) {
            twab_recoveryMeta()[streamID] = @{ @"login": who ?: login, @"epoch": @(epoch),
                                               @"duration": @(twab_digNumber(dur, @[@"Float64"])),
                                               @"views": @((NSInteger)twab_digNumber(m, @[@"MaxViews"])),
                                               @"title": twab_digString(m, @[@"TitleAtStart"]) ?: @"" };
        }
    }
    return out;
}

// Returns the channel's recovered streams, blocking on first use (off-main),
// cached 10 min. nil if the index is unreachable or empty.
NSArray *twab_recoveryForChannel(NSString *login) {
    if (!login.length || ![tweakDefaults boolForKey:TWABKeyRecoverVODs]) return nil;
    login = login.lowercaseString;
    // A lookup may already be running (opening a channel by name starts one).
    // Wait for it: taking "still loading" as "none" left the list without them
    // whenever the page's own request won the race.
    for (int i = 0; ; i++) {
        @synchronized (twab_recoveryLock()) {
            NSDictionary *e = twab_recoveryChannels()[login];
            if (e && [(NSDate *)e[@"at"] timeIntervalSinceNow] > -600) return e[@"list"];
            if (![twab_recoveryInFlight() containsObject:login]) {
                [twab_recoveryInFlight() addObject:login];
                break;
            }
            if (e || i >= 180) return e[@"list"];  // stale while refetching, or 9 s
        }
        usleep(50000);
    }
    __block NSData *body = nil;
    __block NSInteger status = 0;
    __block NSError *failure = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSURL *u = [NSURL URLWithString:[kVodVodAPI stringByAppendingString:login]];
    [[twab_recoverySession() dataTaskWithRequest:[NSURLRequest requestWithURL:u] completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSInteger code = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
        if (code == 200) body = d;
        status = code;
        failure = e;
        dispatch_semaphore_signal(done);
    }] resume];
    BOOL late = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)9 * NSEC_PER_SEC)) != 0;
    if (late || !body)
        os_log(OS_LOG_DEFAULT, "[TWAB-Recover] channel %{public}@: VOD index not reached (%{public}s, status %ld, %{public}@)",
               login, late ? "no answer in 9 s" : "answered", (long)status, late ? @"" : failure.localizedDescription ?: @"");
    NSArray *list = body ? twab_recoveryParse(body, login) : nil;
    @synchronized (twab_recoveryLock()) {
        if (list) twab_recoveryChannels()[login] = @{ @"list": list, @"at": [NSDate date] };
        [twab_recoveryInFlight() removeObject:login];
    }
    twab_featureWorked(@"recover-vods-index");
    os_log(OS_LOG_DEFAULT, "[TWAB-Recover] channel %{public}@: %lu past broadcasts in index", login,
           (unsigned long)list.count);
    return list;
}

// ─── Trigger: warm discovery early when a request carries the channel login.
// (Most channel pages identify the channel by id; the list injection then
// fetches the index itself, from the login on the rows.) ─────────────────────
void twab_recoveryObserveRequest(NSURLRequest *request) {
    if (!request.HTTPBody.length) return;
    id body = [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:0 error:nil];
    NSArray *ops = [body isKindOfClass:NSArray.class] ? body : (body ? @[body] : @[]);
    NSString *login = nil;
    if (![tweakDefaults boolForKey:TWABKeyRecoverVODs]) return;
    for (NSDictionary *op in ops) {
        if (![op isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *vars = op[@"variables"];
        if (![vars isKindOfClass:NSDictionary.class]) continue;
        id l = [vars[@"login"] isKindOfClass:NSString.class] ? vars[@"login"]
             : [vars[@"channelLogin"] isKindOfClass:NSString.class] ? vars[@"channelLogin"]
             : [vars[@"channelName"] isKindOfClass:NSString.class] ? vars[@"channelName"] : nil;
        if (l) login = [l lowercaseString];
    }
    if (![tweakDefaults boolForKey:TWABKeyRecoverVODs] || !login.length) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ twab_recoveryForChannel(login); });
}

// ─── List injection ──────────────────────────────────────────────────────────
// Add a channel's hidden broadcasts to its video-list response. Each new row is
// a deep copy of a real row from the same response (so the Relay shape and the
// owner are exactly right), with only id/title/length/date/views changed.
static id twab_recoveryDeepMutable(id v) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:v options:0 error:nil];
    return d ? [NSJSONSerialization JSONObjectWithData:d options:NSJSONReadingMutableContainers error:nil] : nil;
}
static NSString *twab_recoveryISO(long long epoch) {
    static NSISO8601DateFormatter *f; static dispatch_once_t o; dispatch_once(&o, ^{ f = [NSISO8601DateFormatter new]; });
    return [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:epoch]];
}
// Marks a hidden broadcast in the list and the player. The index can't tell
// unlisted from deleted, so both get the same label.
static NSString *twab_recoveryLabel(NSString *title) {
    return [@"[Unlisted] " stringByAppendingString:title.length ? title : @"VOD"];
}
// The videos edges array to add to, plus the channel login from a row's owner.
// GQL responses here are batched, so the root may be an array of operations.
static NSMutableArray *twab_recoveryEdges(id root, NSString **loginOut, NSDictionary **connOut) {
    NSArray *ops = [root isKindOfClass:NSArray.class] ? root : (root ? @[root] : @[]);
    for (id op in ops) {
        NSDictionary *data = [op isKindOfClass:NSDictionary.class] && [op[@"data"] isKindOfClass:NSDictionary.class] ? op[@"data"] : nil;
        if (!data) continue;
        for (NSString *owner in @[@"user", @"channel"]) {
            NSDictionary *u = [data[owner] isKindOfClass:NSDictionary.class] ? data[owner] : nil;
            if (!u) continue;
            for (NSString *conn in @[@"archives", @"listVideos", @"videos", @"uploads", @"highlights"]) {
                NSDictionary *c = [u[conn] isKindOfClass:NSDictionary.class] ? u[conn] : nil;
                id edges = c[@"edges"];
                if (![edges isKindOfClass:NSMutableArray.class] || ![edges count]) continue;
                NSString *login = twab_digString(edges[0], @[@"node", @"owner", @"login"]) ?:
                                  twab_digString(edges[0], @[@"node", @"owner", @"name"]);  // native
                if (login.length) {
                    if (loginOut) *loginOut = login.lowercaseString;
                    if (connOut) *connOut = c;
                    return edges;
                }
            }
        }
    }
    return nil;
}

// Build a recovered row's thumbnail by swapping the CDN host+folder into a real
// row's thumbnail URL (keeps whatever size template the app expects).
static NSString *twab_recoveryThumb(NSString *templateThumb, NSString *cdnBase) {
    if (!templateThumb.length || !cdnBase.length) return nil;
    NSURL *u = [NSURL URLWithString:cdnBase];
    NSString *host = u.host ?: @"";
    NSString *cf = [host hasSuffix:@".cloudfront.net"] ? [host substringToIndex:host.length - 15] : host;
    NSString *folder = u.path.length > 1 ? [u.path substringFromIndex:1] : @"";
    if (!cf.length || !folder.length) return nil;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"cf_vods/[^/]+/[^/]+" options:0 error:nil];
    NSString *repl = [[[NSString stringWithFormat:@"cf_vods/%@/%@", cf, folder]
                       stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                      stringByReplacingOccurrencesOfString:@"$" withString:@"\\$"];
    NSString *out = re ? [re stringByReplacingMatchesInString:templateThumb options:0 range:NSMakeRange(0, templateThumb.length) withTemplate:repl] : templateThumb;
    return [out isEqualToString:templateThumb] ? nil : out;
}

// Which list this is: NO if it can't hold past broadcasts (highlights or
// uploads only). *firstPage: no cursor yet. *byViews: sorted by views, not date.
static BOOL twab_recoveryListKind(NSURLRequest *request, BOOL *firstPage, BOOL *byViews) {
    *firstPage = YES; *byViews = NO;
    id body = request.HTTPBody.length ? [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:0 error:nil] : nil;
    for (id op in ([body isKindOfClass:NSArray.class] ? body : (body ? @[body] : @[]))) {
        NSString *name = twab_digString(op, @[@"operationName"]);
        if (![name isEqual:@"UserVideos"] && ![name isEqual:@"VideosListVideos"]) continue;
        if (twab_dig(op, @[@"variables", @"cursor"])) *firstPage = NO;
        if ([twab_dig(op, @[@"variables", @"sort"]) isEqual:@"VIEWS"]) *byViews = YES;
        id types = twab_dig(op, @[@"variables", @"types"]);
        if ([types isKindOfClass:NSString.class]) types = @[types];
        if ([types isKindOfClass:NSArray.class] && [types count] && ![types containsObject:@"ARCHIVE"]) return NO;
    }
    return YES;
}

// What a list is ordered by, for one row (date as an ISO string, or views).
static id twab_recoverySortKey(NSDictionary *edge, BOOL byViews) {
    NSDictionary *n = [edge isKindOfClass:NSDictionary.class] ? edge[@"node"] : nil;
    if (byViews) return @(twab_digNumber(n, @[@"videoViewCount"]) ?: twab_digNumber(n, @[@"viewCount"]));
    return twab_digString(n, @[@"publishedAt"]) ?: twab_digString(n, @[@"recordedAt"]) ?: @"";
}

// Hidden VODs already placed on an earlier page of a channel's list (so each
// shows once, on the page its date falls in). Reset with the list's first page.
static NSMutableDictionary<NSString *, NSMutableSet *> *twab_recoveryPlaced(void) {
    static NSMutableDictionary *d; static dispatch_once_t o; dispatch_once(&o, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}

// Twitch's native lists (ProfileVideos, UserVideos) name the fields differently,
// and native Apollo needs every field present and non-null ones kept.
static void twab_recoveryFillNative(NSMutableDictionary *node, NSDictionary *v, NSString *cdnBase) {
    NSString *iso = twab_recoveryISO([v[@"epoch"] longLongValue]);
    if (node[@"title"]) node[@"title"] = twab_recoveryLabel(v[@"title"]);
    if (node[@"viewCount"]) node[@"viewCount"] = v[@"views"];
    if (iso && node[@"recordedAt"]) node[@"recordedAt"] = iso;
    for (NSString *k in @[@"tinyVideoThumbnail", @"smallVideoThumbnail", @"mediumVideoThumbnail", @"largeVideoThumbnail"])
        if ([node[k] isKindOfClass:NSString.class]) node[k] = twab_recoveryThumb(node[k], cdnBase) ?: @"";
    id mute = node[@"muteInfo"];  // another VOD's marks
    if ([mute isKindOfClass:NSMutableDictionary.class] && mute[@"mutedSegmentConnection"])
        mute[@"mutedSegmentConnection"] = NSNull.null;
    if ([node[@"contentTags"] isKindOfClass:NSMutableArray.class]) node[@"contentTags"] = [NSMutableArray array];
}

static NSString *twab_lastVideoList;
__attribute__((constructor)) static void twab_videoListStatusInit(void) {
    twab_statusRegister(@"Video lists", ^NSString *{ @synchronized (NSNull.null) { return twab_lastVideoList ?: @"none opened"; } });
}

// Diagnostic: what a channel videos list asked for and got back.
void twab_logVideoList(NSData *data, NSURLRequest *request) {
    static int logs;
    static NSUInteger total;
    if (logs >= 200) return;
    id body = request.HTTPBody.length ? [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:0 error:nil] : nil;
    id reply = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    NSArray *ops = [body isKindOfClass:NSArray.class] ? body : (body ? @[body] : @[]);
    NSArray *replies = [reply isKindOfClass:NSArray.class] ? reply : (reply ? @[reply] : @[]);
    for (NSUInteger i = 0; i < ops.count; i++) {
        NSString *name = twab_digString(ops[i], @[@"operationName"]);
        if (![name isEqual:@"ChannelProfileVideos"] && ![name isEqual:@"VideosListVideos"]) continue;
        logs++;
        id vars = twab_dig(ops[i], @[@"variables"]);
        NSMutableString *got = [NSMutableString string];
        id d = i < replies.count ? twab_dig(replies[i], @[@"data"]) : nil;
        for (NSString *top in @[@"user", @"channel", @"game"]) {
            id u = [d isKindOfClass:NSDictionary.class] ? d[top] : nil;
            if (![u isKindOfClass:NSDictionary.class]) continue;
            for (NSString *k in @[@"archives", @"uploads", @"highlights", @"listVideos", @"videos"]) {
                id c = u[k];
                if (![c isKindOfClass:NSDictionary.class]) continue;
                id edges = c[@"edges"];
                id more = twab_dig(c, @[@"pageInfo", @"hasNextPage"]);
                [got appendFormat:@" %@=%lu%@", k, (unsigned long)([edges isKindOfClass:NSArray.class] ? [edges count] : 0),
                    [more isKindOfClass:NSNumber.class] ? ([more boolValue] ? @" (more)" : @" (end)") : @""];
            }
        }
        BOOL paged = [name isEqual:@"VideosListVideos"];
        id cursor = twab_dig(vars, @[@"cursor"]);
        if (paged && !cursor) total = 0;
        NSString *oldest = nil;
        for (NSString *top in @[@"user", @"channel", @"game"]) {
            id edges = twab_dig(d, @[top, @"listVideos", @"edges"]);
            if (![edges isKindOfClass:NSArray.class]) edges = twab_dig(d, @[top, @"videos", @"edges"]);
            if (![edges isKindOfClass:NSArray.class] || ![edges count]) continue;
            if (paged) total += [edges count];
            oldest = twab_digString([edges lastObject], @[@"node", @"createdAt"]) ?: twab_digString([edges lastObject], @[@"node", @"publishedAt"]);
        }
        id errors = i < replies.count ? twab_dig(replies[i], @[@"errors"]) : nil;
        NSMutableString *errText = [NSMutableString string];
        if ([errors isKindOfClass:NSArray.class])
            for (id e in errors) {
                NSString *m = twab_digString(e, @[@"message"]);
                id path = twab_dig(e, @[@"path"]);
                [errText appendFormat:@" [error: %@%@]", m ?: @"?", [path isKindOfClass:NSArray.class] ? [@" at " stringByAppendingString:[path componentsJoinedByString:@"."]] : @""];
            }
        id typesV = twab_dig(vars, @[@"types"]);
        NSString *types = [typesV isKindOfClass:NSArray.class] ? [typesV componentsJoinedByString:@","] : ([typesV description] ?: @"-");
        os_log(OS_LOG_DEFAULT, "[TWAB-Videos] %{public}@ limit=%{public}@ types=%{public}@ sort=%{public}@ cursor=%{public}s ->%{public}@%{public}@%{public}@%{public}@",
               name, twab_dig(vars, @[@"limit"]) ?: @"-", types,
               twab_dig(vars, @[@"sort"]) ?: @"-", cursor ? "yes" : "no",
               got.length ? got : @" nothing",
               paged ? [NSString stringWithFormat:@" total=%lu", (unsigned long)total] : @"",
               oldest ? [@" oldest=" stringByAppendingString:oldest] : @"", errText);
        NSString *summary = [NSString stringWithFormat:@"last %@ ->%@%@%@", name, got.length ? got : @" nothing",
                              paged ? [NSString stringWithFormat:@" total=%lu", (unsigned long)total] : @"", errText];
        @synchronized (NSNull.null) { twab_lastVideoList = summary; }
    }
}

void twab_recoveryInjectVideos(NSData *data, NSURLRequest *request, void (^done)(NSData *out)) {
    if (![tweakDefaults boolForKey:TWABKeyRecoverVODs] || !data.length) { done(data); return; }
    BOOL firstPage, byViews;
    if (!twab_recoveryListKind(request, &firstPage, &byViews)) { done(data); return; }
    id root = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
    NSString *login = nil;
    NSDictionary *conn = nil;
    NSMutableArray *edges = twab_recoveryEdges(root, &login, &conn);
    id pageInfo = twab_dig(conn, @[@"pageInfo", @"hasNextPage"]);
    BOOL lastPage = pageInfo && ![pageInfo boolValue];  // no pageInfo: a shelf, not a list
    if (!edges || !login.length) {
        os_log(OS_LOG_DEFAULT, "[TWAB-Recover] inject: no videos edges/login in response (%lu bytes)", (unsigned long)data.length);
        done(data); return;
    }
    id template = edges[0];
    BOOL native = twab_dig(template, @[@"node", @"videoTitle"]) == nil;
    NSString *templateThumb = twab_digString(template, @[@"node", native ? @"mediumVideoThumbnail" : @"previewThumbnailURL"]);
    // Remember a real video id for this channel, to seed playback templates.
    NSString *realVid = twab_digString(template, @[@"node", @"id"]);
    twab_recoveryNoteRealVideo(login, realVid);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *list = twab_recoveryForChannel(login);
        NSMutableSet *have = [NSMutableSet set];
        for (id e in edges) { id bid = twab_dig(e, @[@"node", @"broadcastIdentifier", @"id"]); if (bid) [have addObject:bid]; }
        // This page covers rows from its oldest (or least viewed) one up; a hidden
        // VOD goes on the first page that reaches it, so the order stays right
        // across pages. The last page takes whatever is left.
        id oldest = nil;
        for (id e in edges) {
            id k = twab_recoverySortKey(e, byViews);
            if (!oldest || [k compare:oldest] == NSOrderedAscending) oldest = k;
        }
        NSString *listKey = [NSString stringWithFormat:@"%@|%d", login, byViews];
        NSMutableSet *placed;
        @synchronized (twab_recoveryLock()) {
            if (firstPage || !twab_recoveryPlaced()[listKey]) twab_recoveryPlaced()[listKey] = [NSMutableSet set];
            placed = twab_recoveryPlaced()[listKey];
        }
        NSMutableArray *add = [NSMutableArray array];
        for (NSDictionary *v in list) {
            if ([v[@"public"] boolValue] || ![v[@"bytes"] boolValue]) continue;  // only hidden + still on CDN
            NSString *sid = v[@"id"];
            if ([have containsObject:sid]) continue;
            @synchronized (twab_recoveryLock()) { if ([placed containsObject:sid]) continue; }
            id key = byViews ? (id)v[@"views"] : (id)(twab_recoveryISO([v[@"epoch"] longLongValue]) ?: @"");
            if (!lastPage && oldest && [key compare:oldest] == NSOrderedAscending) continue;  // belongs further down
            @synchronized (twab_recoveryLock()) { [placed addObject:sid]; }
            NSMutableDictionary *edge = twab_recoveryDeepMutable(template);
            NSMutableDictionary *node = [edge[@"node"] isKindOfClass:NSMutableDictionary.class] ? edge[@"node"] : nil;
            if (!node) continue;
            node[@"id"] = sid;
            if (!native) node[@"videoTitle"] = twab_recoveryLabel(v[@"title"]);
            node[@"lengthSeconds"] = @((long long)[v[@"duration"] doubleValue]);
            if (!native) node[@"videoViewCount"] = v[@"views"];
            node[@"publishedAt"] = twab_recoveryISO([v[@"epoch"] longLongValue]) ?: node[@"publishedAt"];
            if (node[@"previewThumbnailURL"]) node[@"previewThumbnailURL"] = @"";
            if ([node[@"broadcastIdentifier"] isKindOfClass:NSMutableDictionary.class]) node[@"broadcastIdentifier"][@"id"] = sid;
            if ([node objectForKey:@"game"]) node[@"game"] = [NSNull null];
            if (!native) {
                if ([node objectForKey:@"self"]) node[@"self"] = [NSNull null];
                if ([edge objectForKey:@"cursor"]) edge[@"cursor"] = [NSNull null];
            }
            [add addObject:edge];
        }
        // Resolve each hidden VOD's CDN folder (bounded) to fill its thumbnail —
        // this also caches the folder so tapping it plays without a probe.
        if (add.count && templateThumb.length) {
            dispatch_group_t tg = dispatch_group_create();
            dispatch_semaphore_t gate = dispatch_semaphore_create(4);
            NSMutableDictionary *thumbs = [NSMutableDictionary dictionary];  // sid -> url
            NSUInteger cap = 0;
            for (NSMutableDictionary *edge in add) {
                if (cap++ >= 20) break;
                NSString *sid = edge[@"node"][@"id"];
                dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER);
                dispatch_group_enter(tg);
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    NSString *base = twab_recoveryCdnBase(sid);
                    NSString *thumb = twab_recoveryThumb(templateThumb, base);
                    if (thumb) @synchronized (thumbs) { thumbs[sid] = thumb; }
                    dispatch_semaphore_signal(gate);
                    dispatch_group_leave(tg);
                });
            }
            dispatch_group_wait(tg, dispatch_time(DISPATCH_TIME_NOW, (int64_t)7 * NSEC_PER_SEC));
            // A slow lookup can outlive that wait; applying the results here keeps
            // it from changing the tree while it's being written out below.
            NSDictionary *ready;
            @synchronized (thumbs) { ready = [thumbs copy]; }
            for (NSMutableDictionary *edge in add) {
                NSString *thumb = ready[edge[@"node"][@"id"]];
                if (thumb && !native) edge[@"node"][@"previewThumbnailURL"] = thumb;
            }
        }
        // The index can say a VOD is still stored after Twitch deleted its files
        // (every server then answers 403). One we've checked and found gone
        // wouldn't play, so it's left out; one still being checked stays.
        NSMutableArray *purged = [NSMutableArray array];
        for (NSMutableDictionary *edge in add) {
            NSString *sid = edge[@"node"][@"id"], *base;
            @synchronized (twab_recoveryLock()) { base = twab_recoveryResolved()[sid]; }
            if ([base isEqual:@""]) [purged addObject:edge];
        }
        if (purged.count) {
            [add removeObjectsInArray:purged];
            os_log(OS_LOG_DEFAULT, "[TWAB-Recover] %{public}@: left out %lu whose files are gone", login, (unsigned long)purged.count);
        }
        if (native) {
            NSMutableDictionary *bySid = [NSMutableDictionary dictionary];
            for (NSDictionary *v in list) bySid[v[@"id"]] = v;
            for (NSMutableDictionary *edge in add) {
                NSString *sid = edge[@"node"][@"id"], *base;
                @synchronized (twab_recoveryLock()) { base = twab_recoveryResolved()[sid]; }
                twab_recoveryFillNative(edge[@"node"], bySid[sid], base);
            }
        }
        NSUInteger added = add.count;
        if (added) {
            // In the list's own order; ties keep Twitch's order (stable sort).
            [add addObjectsFromArray:edges];
            NSArray *sorted = [add sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(id a, id b) {
                return [twab_recoverySortKey(b, byViews) compare:twab_recoverySortKey(a, byViews)];
            }];
            [edges setArray:sorted];
        }
        NSData *out = added ? ([NSJSONSerialization dataWithJSONObject:root options:0 error:nil] ?: data) : data;
        NSUInteger hidden = 0, gone = 0;
        for (NSDictionary *v in list) if (![v[@"public"] boolValue]) { hidden++; if (![v[@"bytes"] boolValue]) gone++; }
        os_log(OS_LOG_DEFAULT, "[TWAB-Recover] %{public}@ (%{public}s page): added %lu hidden VODs; index has %lu, %lu hidden, %lu of those gone",
               login, native ? "native" : "React Native", (unsigned long)added, (unsigned long)list.count,
               (unsigned long)hidden, (unsigned long)gone);
        done(out);
    });
}

// ─── Playback: forge metadata + token for a recovered id ─────────────────────
// The native player asks VideoByIdentifier then VodAccessToken; Twitch answers
// null for a recovered id, so playback stops before usher. We answer both from a
// real VOD of the same channel. The template is taken from a real response, or —
// so the first tap works with nothing opened yet — fetched by replaying the same
// request with a real video id (cached from the channel's list rows).

static NSMutableDictionary *twab_recoveryTemplates(void) {  // login -> a real `video` dict
    static NSMutableDictionary *d; static dispatch_once_t o; dispatch_once(&o, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
static NSString *twab_vodTokenKey;          // e.g. "videoPlaybackAccessToken"
static NSDictionary *twab_vodTokenTemplate; // a real {value,signature,__typename}
static NSMutableDictionary *twab_recoveryRealVideoMap(void) {  // login -> a real video id
    static NSMutableDictionary *d; static dispatch_once_t o; dispatch_once(&o, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
void twab_recoveryNoteRealVideo(NSString *login, NSString *videoId) {
    if (login.length && videoId.length) @synchronized (twab_recoveryLock()) {
        if (!twab_recoveryRealVideoMap()[login.lowercaseString]) twab_recoveryRealVideoMap()[login.lowercaseString] = videoId;
    }
}

// The requested recovered id in a request's variables, trying the given keys
// (nil keys = any string value).
static NSString *twab_recoveryReqId(NSURLRequest *request, NSArray *keys) {
    if (!request.HTTPBody.length) return nil;
    id body = [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:0 error:nil];
    NSArray *ops = [body isKindOfClass:NSArray.class] ? body : (body ? @[body] : @[]);
    for (NSDictionary *op in ops) {
        NSDictionary *vars = [op isKindOfClass:NSDictionary.class] && [op[@"variables"] isKindOfClass:NSDictionary.class] ? op[@"variables"] : nil;
        NSArray *vals = keys ? ({ NSMutableArray *a = [NSMutableArray array]; for (id k in keys) if (vars[k]) [a addObject:vars[k]]; a; }) : vars.allValues;
        for (id val in vals)
            if ([val isKindOfClass:NSString.class]) { @synchronized (twab_recoveryLock()) { if (twab_recoveryMeta()[val]) return val; } }
    }
    return nil;
}

// Replay a GQL request with `recoveredId` swapped for `realId`, keeping the auth
// headers. Blocking (bg caller). Returns the response body or nil.
static NSData *twab_recoveryReplay(NSURLRequest *request, NSString *recoveredId, NSString *realId) {
    NSString *body = [[NSString alloc] initWithData:request.HTTPBody ?: [NSData data] encoding:NSUTF8StringEncoding];
    if (!body.length || !realId.length) return nil;
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:request.URL];
    r.HTTPMethod = @"POST";
    r.HTTPBody = [[body stringByReplacingOccurrencesOfString:recoveredId withString:realId] dataUsingEncoding:NSUTF8StringEncoding];
    for (NSString *h in @[@"Client-Id", @"Client-ID", @"Authorization", @"X-Device-Id", @"Device-ID", @"Accept-Language", @"Content-Type"]) {
        NSString *v = [request valueForHTTPHeaderField:h];
        if (v) [r setValue:v forHTTPHeaderField:h];
    }
    if (![r valueForHTTPHeaderField:@"Content-Type"]) [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    __block NSData *out = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[twab_recoverySession() dataTaskWithRequest:r completionHandler:^(NSData *d, NSURLResponse *resp, NSError *e) {
        if ([resp isKindOfClass:NSHTTPURLResponse.class] && ((NSHTTPURLResponse *)resp).statusCode == 200) out = d;
        dispatch_semaphore_signal(done);
    }] resume];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)6 * NSEC_PER_SEC));
    return out;
}

// Pull a real `video` dict out of a VideoByIdentifier response and cache it.
static void twab_recoveryCacheVideoTemplate(NSData *data) {
    id root = [NSJSONSerialization JSONObjectWithData:data ?: [NSData data] options:0 error:nil];
    NSArray *ops = [root isKindOfClass:NSArray.class] ? root : ([root isKindOfClass:NSDictionary.class] ? @[root] : nil);
    for (id op in ops) {
        id video = twab_dig(op, @[@"data", @"video"]);
        if ([video isKindOfClass:NSDictionary.class]) {
            NSString *owner = twab_digString(video, @[@"owner", @"name"]).lowercaseString;
            if (owner) @synchronized (twab_recoveryLock()) { twab_recoveryTemplates()[owner] = video; }
            twab_recoveryLearnMuteShape(video);
        }
    }
}
// Pull a real token out of a VodAccessToken response and cache its shape.
static void twab_recoveryCacheTokenTemplate(NSData *data) {
    id root = [NSJSONSerialization JSONObjectWithData:data ?: [NSData data] options:0 error:nil];
    NSArray *ops = [root isKindOfClass:NSArray.class] ? root : ([root isKindOfClass:NSDictionary.class] ? @[root] : nil);
    for (id op in ops) {
        NSDictionary *d = [op isKindOfClass:NSDictionary.class] && [op[@"data"] isKindOfClass:NSDictionary.class] ? op[@"data"] : nil;
        for (NSString *k in d.allKeys) {
            id v = d[k];
            if ([v isKindOfClass:NSDictionary.class] && v[@"signature"] && v[@"value"])
                @synchronized (twab_recoveryLock()) { twab_vodTokenKey = k; twab_vodTokenTemplate = v; }
        }
    }
}

// ─── This VOD's muted spans (for the seek-bar marks) ─────────────────────────
// The template's mute data belongs to another VOD, so its red marks land in the
// wrong places. Read the recovered VOD's own source playlist: segments named
// "-muted"/"-unmuted" are the muted ones; merge neighbours into spans.
extern void twab_subVodStorePlaylist(NSString *urlString, NSData *data);
static NSMutableDictionary *twab_recoveryMuteCache(void) {  // sid -> @[@[offset, duration], …]
    static NSMutableDictionary *d; static dispatch_once_t o; dispatch_once(&o, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
static NSArray *twab_recoveryMutedSpans(NSString *sid) {
    @synchronized (twab_recoveryLock()) { NSArray *c = twab_recoveryMuteCache()[sid]; if (c) return c; }
    NSString *base = twab_recoveryCdnBase(sid);
    if (!base) return nil;
    NSURL *u = [NSURL URLWithString:[base stringByAppendingString:@"/chunked/index-dvr.m3u8"]];
    __block NSData *body = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[twab_recoverySession() dataTaskWithURL:u completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        if ([r isKindOfClass:NSHTTPURLResponse.class] && ((NSHTTPURLResponse *)r).statusCode == 200) body = d;
        dispatch_semaphore_signal(done);
    }] resume];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)8 * NSEC_PER_SEC));
    if (!body) return nil;
    twab_subVodStorePlaylist(u.absoluteString, body);  // the player's later fetch is served from this
    NSString *text = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding] ?: @"";
    NSMutableArray *spans = [NSMutableArray array];
    double clock = 0, next = 0, sStart = -1, sEnd = -1;
    for (NSString *raw in [text componentsSeparatedByString:@"\n"]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if ([line hasPrefix:@"#EXTINF:"]) { next = [line substringFromIndex:8].doubleValue; continue; }
        if (!line.length || [line hasPrefix:@"#"]) continue;
        double start = clock; clock += next; next = 0;
        BOOL muted = [line containsString:@"-muted."] || [line containsString:@"-unmuted."];
        if (!muted) continue;
        if (sStart >= 0 && fabs(start - sEnd) < 0.5) { sEnd = clock; continue; }
        if (sStart >= 0) [spans addObject:@[@(sStart), @(sEnd - sStart)]];
        sStart = start; sEnd = clock;
    }
    if (sStart >= 0) [spans addObject:@[@(sStart), @(sEnd - sStart)]];
    @synchronized (twab_recoveryLock()) { twab_recoveryMuteCache()[sid] = spans; }
    return spans;
}

// A real muted-segment entry (node or edge, whichever the list holds), learnt
// from any normal VOD's metadata. Used when the template VOD had no muted parts,
// so built entries still carry the real shape and __typename.
static id twab_muteEntryShape;
static NSArray *twab_recoveryFindMuteList(id obj) {
    if (![obj isKindOfClass:NSDictionary.class]) return nil;
    for (NSString *key in [obj allKeys]) {
        id val = obj[key];
        if ([key.lowercaseString containsString:@"mute"]) {
            if ([val isKindOfClass:NSArray.class]) return val;
            if ([val isKindOfClass:NSDictionary.class]) {
                if ([val[@"nodes"] isKindOfClass:NSArray.class]) return val[@"nodes"];
                if ([val[@"edges"] isKindOfClass:NSArray.class]) return val[@"edges"];
            }
        }
        NSArray *inner = twab_recoveryFindMuteList(val);
        if (inner) return inner;
    }
    return nil;
}
static void twab_recoveryLearnMuteShape(NSDictionary *video) {
    NSArray *list = twab_recoveryFindMuteList(video);
    if (!list.count) return;
    @synchronized (twab_recoveryLock()) { twab_muteEntryShape = list.firstObject; }
}

// Find the mute field in a (mutable) video object and rebuild its nodes from
// `spans`, cloning the template's first node so the shape and __typename hold.
static BOOL twab_recoveryPatchMute(id obj, NSArray *spans, NSString *path, NSString **hitPath) {
    if (![obj isKindOfClass:NSMutableDictionary.class]) return NO;
    NSMutableDictionary *dict = obj;
    for (NSString *key in dict.allKeys) {
        id val = dict[key];
        NSString *here = [NSString stringWithFormat:@"%@.%@", path, key];
        if ([key.lowercaseString containsString:@"mute"]) {
            NSMutableArray *list = nil; BOOL edges = NO;
            if ([val isKindOfClass:NSMutableArray.class]) list = val;
            else if ([val isKindOfClass:NSMutableDictionary.class]) {
                if ([val[@"nodes"] isKindOfClass:NSMutableArray.class]) list = val[@"nodes"];
                else if ([val[@"edges"] isKindOfClass:NSMutableArray.class]) { list = val[@"edges"]; edges = YES; }
                else if (twab_recoveryPatchMute(val, spans, here, hitPath)) return YES;
            }
            if (list) {
                id first = list.firstObject;
                if (!first) @synchronized (twab_recoveryLock()) { first = twab_muteEntryShape; }
                NSDictionary *tNode = edges ? ([first isKindOfClass:NSDictionary.class] ? first[@"node"] : nil) : first;
                if (![tNode isKindOfClass:NSDictionary.class]) {  // template VOD had none: plain nodes
                    tNode = @{ @"offset": @0, @"duration": @0, @"__typename": @"VideoMutedSegment" };
                }
                NSString *offKey = nil, *durKey = nil;
                for (NSString *k in @[@"offset", @"startOffset", @"start", @"position"]) if (tNode[k]) { offKey = k; break; }
                for (NSString *k in @[@"duration", @"length"]) if (tNode[k]) { durKey = k; break; }
                if (!offKey || !durKey) continue;
                NSMutableArray *rebuilt = [NSMutableArray arrayWithCapacity:spans.count];
                for (NSArray *s in spans) {
                    NSMutableDictionary *n = twab_recoveryDeepMutable(tNode);
                    n[offKey] = @((long long)[s[0] doubleValue]);
                    n[durKey] = @((long long)ceil([s[1] doubleValue]));
                    if (edges) {
                        NSMutableDictionary *e = [first isKindOfClass:NSDictionary.class] ? twab_recoveryDeepMutable(first) : [NSMutableDictionary dictionary];
                        e[@"node"] = n; [rebuilt addObject:e];
                    } else [rebuilt addObject:n];
                }
                [list setArray:rebuilt];
                if ([val isKindOfClass:NSMutableDictionary.class] && val[@"totalCount"]) val[@"totalCount"] = @(spans.count);
                if (hitPath) *hitPath = here;
                return YES;
            }
        } else if ([val isKindOfClass:NSMutableDictionary.class] && twab_recoveryPatchMute(val, spans, here, hitPath)) {
            return YES;
        }
    }
    return NO;
}

// Build the synthetic VideoByIdentifier from a template + the recovered meta.
static NSData *twab_recoverySynthVideo(NSData *data, NSString *sid, NSDictionary *meta, NSDictionary *tmpl) {
    id root = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
    NSArray *ops = [root isKindOfClass:NSArray.class] ? root : ([root isKindOfClass:NSDictionary.class] ? @[root] : nil);
    for (id op in ops) {
        NSMutableDictionary *d = [op isKindOfClass:NSDictionary.class] && [op[@"data"] isKindOfClass:NSMutableDictionary.class] ? op[@"data"] : nil;
        if (!d || ![[d allKeys] containsObject:@"video"]) continue;
        NSMutableDictionary *v = twab_recoveryDeepMutable(tmpl);
        NSString *iso = twab_recoveryISO([meta[@"epoch"] longLongValue]);
        v[@"id"] = sid;
        if (v[@"title"]) v[@"title"] = twab_recoveryLabel(meta[@"title"]);
        v[@"lengthSeconds"] = @((long long)[meta[@"duration"] doubleValue]);
        if (v[@"viewCount"]) v[@"viewCount"] = meta[@"views"];
        if (v[@"recordedAt"] && iso) v[@"recordedAt"] = iso;
        if (v[@"publishedAt"] && iso) v[@"publishedAt"] = iso;
        // This VOD's own muted spans; if its playlist can't be read, clear the
        // template's marks rather than show another VOD's positions.
        NSArray *spans = twab_recoveryMutedSpans(sid);
        NSString *hit = nil;
        BOOL patched = twab_recoveryPatchMute(v, spans ?: @[], @"video", &hit);
        os_log(OS_LOG_DEFAULT, "[TWAB-Recover] %{public}@ muted spans: %{public}@ -> %{public}@", sid,
               spans ? [NSString stringWithFormat:@"%lu", (unsigned long)spans.count] : @"read failed, cleared",
               patched ? hit : [@"no mute field; keys: " stringByAppendingString:[v.allKeys componentsJoinedByString:@","]]);
        d[@"video"] = v;
        return [NSJSONSerialization dataWithJSONObject:root options:0 error:nil] ?: data;
    }
    return data;
}

void twab_recoveryVideoByIdentifier(NSData *data, NSURLRequest *request, void (^done)(NSData *out)) {
    if (![tweakDefaults boolForKey:TWABKeyRecoverVODs] || !data.length) { done(data); return; }
    twab_recoveryCacheVideoTemplate(data);  // real response -> template
    NSString *sid = twab_recoveryReqId(request, nil);
    NSDictionary *meta; id tmpl; NSString *realId;
    @synchronized (twab_recoveryLock()) {
        meta = sid ? twab_recoveryMeta()[sid] : nil;
        tmpl = meta ? twab_recoveryTemplates()[[meta[@"login"] lowercaseString]] : nil;
        realId = meta ? twab_recoveryRealVideoMap()[[meta[@"login"] lowercaseString]] : nil;
    }
    if (!meta) { done(data); return; }
    if (tmpl) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSData *out = twab_recoverySynthVideo(data, sid, meta, tmpl);
            os_log(OS_LOG_DEFAULT, "[TWAB-Recover] VideoByIdentifier %{public}@: answered from template", sid);
            done(out);
        });
        return;
    }
    if (!realId) { os_log(OS_LOG_DEFAULT, "[TWAB-Recover] VideoByIdentifier %{public}@: no template/seed", sid); done(data); return; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *real = twab_recoveryReplay(request, sid, realId);
        if (real) twab_recoveryCacheVideoTemplate(real);
        id t; @synchronized (twab_recoveryLock()) { t = twab_recoveryTemplates()[[meta[@"login"] lowercaseString]]; }
        if (t) {
            os_log(OS_LOG_DEFAULT, "[TWAB-Recover] VideoByIdentifier %{public}@: seeded + answered", sid);
            done(twab_recoverySynthVideo(data, sid, meta, t));
        } else done(data);
    });
}

void twab_recoveryVodToken(NSData *data, NSURLRequest *request, void (^done)(NSData *out)) {
    if (![tweakDefaults boolForKey:TWABKeyRecoverVODs] || !data.length) { done(data); return; }
    twab_recoveryCacheTokenTemplate(data);  // real response -> template
    NSString *sid = twab_recoveryReqId(request, @[@"vodId", @"id", @"vodID"]);
    if (!sid) { done(data); return; }
    NSData *(^make)(void) = ^NSData *{
        NSString *key; NSDictionary *tmpl;
        @synchronized (twab_recoveryLock()) { key = twab_vodTokenKey; tmpl = twab_vodTokenTemplate; }
        if (!key || !tmpl) return nil;
        NSMutableDictionary *tok = twab_recoveryDeepMutable(tmpl);
        // The player builds the usher URL from the token value's vod_id, so set it
        // to the recovered id (the stale signature just makes usher 403, where the
        // rebuild takes over).
        NSString *value = [tok[@"value"] isKindOfClass:NSString.class] ? tok[@"value"] : nil;
        id vj = value ? [NSJSONSerialization JSONObjectWithData:[value dataUsingEncoding:NSUTF8StringEncoding] options:NSJSONReadingMutableContainers error:nil] : nil;
        if ([vj isKindOfClass:NSMutableDictionary.class] && vj[@"vod_id"]) {
            vj[@"vod_id"] = @([sid longLongValue]);
            // The template is whichever real VOD token came last. A sub-only VOD's
            // lists every quality in chansub.restricted_bitrates, and the player
            // then refuses the recovered VOD ("not available in your region")
            // before it ever asks usher (2026-12-16). Carry no restrictions over.
            if ([vj[@"chansub"] isKindOfClass:NSMutableDictionary.class])
                vj[@"chansub"][@"restricted_bitrates"] = @[];
            vj[@"authorization"] = @{ @"forbidden": @NO, @"reason": @"" };
            vj[@"expires"] = @((long long)NSDate.date.timeIntervalSince1970 + 20 * 3600);
            NSData *nv = [NSJSONSerialization dataWithJSONObject:vj options:0 error:nil];
            if (nv) tok[@"value"] = [[NSString alloc] initWithData:nv encoding:NSUTF8StringEncoding];
        }
        if ([tok[@"authorization"] isKindOfClass:NSMutableDictionary.class]) {
            NSMutableDictionary *auth = tok[@"authorization"];
            if (auth[@"isForbidden"]) auth[@"isForbidden"] = @NO;
            if (auth[@"forbiddenReasonCode"]) auth[@"forbiddenReasonCode"] = @"NONE";
        }
        id root = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
        NSArray *ops = [root isKindOfClass:NSArray.class] ? root : ([root isKindOfClass:NSDictionary.class] ? @[root] : nil);
        for (id op in ops) {
            NSMutableDictionary *d = [op isKindOfClass:NSDictionary.class] && [op[@"data"] isKindOfClass:NSMutableDictionary.class] ? op[@"data"] : nil;
            if (d && [[d allKeys] containsObject:key]) { d[key] = tok;
                return [NSJSONSerialization dataWithJSONObject:root options:0 error:nil]; }
        }
        return nil;
    };
    NSData *out = make();
    if (out) { os_log(OS_LOG_DEFAULT, "[TWAB-Recover] VodAccessToken %{public}@: answered from template", sid); done(out); return; }
    NSString *realId; NSDictionary *meta;
    @synchronized (twab_recoveryLock()) { meta = twab_recoveryMeta()[sid]; realId = meta ? twab_recoveryRealVideoMap()[[meta[@"login"] lowercaseString]] : nil; }
    if (!realId) { done(data); return; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *real = twab_recoveryReplay(request, sid, realId);
        if (real) twab_recoveryCacheTokenTemplate(real);
        NSData *o2 = make();
        if (o2) os_log(OS_LOG_DEFAULT, "[TWAB-Recover] VodAccessToken %{public}@: seeded + answered", sid);
        done(o2 ?: data);
    });
}
