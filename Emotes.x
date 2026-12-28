// TwitchAdBlock — third-party emote injection (7TV / BTTV / FFZ).
//
// Architecture:
//   1. Hook NSURLSessionWebSocketTask.receiveMessageWithCompletionHandler:
//      For each incoming IRC frame, parse the message body for words in our
//      emote map and inject synthetic numeric emote IDs into the `emotes=`
//      tag. Twitch's KMP parser sees these as native emote ranges and
//      produces EmoteTokens.
//
//   2. Hook __NSURLSessionLocal.dataTaskWithRequest:
//      When Twitch fetches https://static-cdn.jtvnw.net/emoticons/v2/{N}/...
//      where {N} is one of our synthetic IDs, rewrite the URL to the real
//      7TV/BTTV/FFZ CDN.
//
//   3. Hook KMPMCChatMessageTokenizer.tokenizeMessage…
//      Post-process the token array: scan TextTokens for emote names and
//      split them into EmoteTokens with our synthetic IDs. This makes the
//      local echo (user's own messages) render third-party emotes
//      immediately without waiting for the IRC server echo.
//
//   4. Per-channel emote loading: when we first see a ROOMSTATE or PRIVMSG
//      with a new `room-id=`, kick off async fetches against the 7TV, BTTV,
//      and FFZ public APIs. Globals are loaded once at startup. Per-channel
//      sets are tracked in an LRU (capped at TWAB_MAX_ROOMS); when a room
//      is evicted, its first-write-wins emote entries are removed too.
//      Globals (TWAB_GLOBAL_ROOM) are never evicted.
//
// Known limitations:
//   • Animated emotes render as a static first frame. Animation in this
//     Twitch build is server-gated for the account; no client-side hook
//     reaches the decision (verified via extensive ObjC swizzle attempts).
//   • Sending works by typing the emote's name (it's plain chat text). The
//     picker button in EmotePicker.x inserts names for you.

#import "TWABPerf.h"
#import "TWABCompat.h"
#import "TWABLogTools.h"
#import "JSONDig.h"
#import "TWABProxyAuthDelegate.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <ImageIO/ImageIO.h>
#import <os/log.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <unistd.h>
#import <stdatomic.h>
#import "SettingsKeys.h"
#import "NSURL+TwitchAdBlock.h"
#import "NSData+TwitchAdBlock.h"
#import "NSURLSession+TwitchAdBlock.h"
#import "TWABProxyPool.h"
#import "ChannelPoints.h"

// Forward declarations for host matchers defined in Tweak.x — needed by
// the consolidated __NSURLSessionLocal hook below.
extern BOOL twab_isAdHost(NSString *host);
extern NSString *twab_adRequestKind(NSURL *url);
extern NSURLRequest *twab_trackingBlockedRequest(NSURLRequest *request);
extern NSURLRequest *twab_markHookedGql(NSURLRequest *request);  // TWABGqlProtocol.m
extern void twab_streamRewindPrefetch(NSURLRequest *request);
extern void twab_recoveryObserveRequest(NSURLRequest *request);
extern void twab_emoteCardOpening(NSURLRequest *request);
extern void twab_subVodPrefetch(NSURLRequest *request);
extern NSURLRequest *twab_subVodRewriteRequest(NSURLRequest *request);
extern BOOL twab_isPlaylistHost(NSString *host);
extern BOOL twab_isMasterPlaylistHost(NSString *host);
extern BOOL twab_isExternalPlayback(void);
extern NSURL *twab_emoteLocalFileURL(NSURL *url);  // Tweak.x
extern void twab_emoteWatch(NSURLSessionDataTask *task, NSURL *real);  // Tweak.x
extern _Atomic unsigned long twab_emoteDiskServes, twab_emoteDiskUnique, twab_emoteDiskMaxReads;  // Tweak.x
extern void twab_emoteNetStart(NSURL *url);  // Tweak.x diagnostics  // Cast/AirPlay — skip proxy rewrite

extern NSUserDefaults *tweakDefaults;

// ─── Emote registry ─────────────────────────────────────────────────────────
//
// Synthetic numeric IDs in [9_000_000_000, 9_999_999_999]. Real Twitch IDs are
// always < 10 digits (~hundreds of millions) so no collision risk.

static NSString *const TWAB_GLOBAL_ROOM = @"__global__";
static NSString *twab_currentRoom;  // room-id of the latest ROOMSTATE
static const NSUInteger TWAB_MAX_ROOMS = 50;

static dispatch_queue_t twab_emoteQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.level3tjg.twitchadblock.emotes",
                                  DISPATCH_QUEUE_CONCURRENT);
    });
    return q;
}

static NSMutableDictionary<NSString *, NSDictionary *> *twab_byWord(void) {
    static NSMutableDictionary *m;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ m = [NSMutableDictionary dictionary]; });
    return m;
}

// Words are per room: different channels can use the same name for
// different emotes.
static NSString *twab_wordKey(NSString *roomKey, NSString *word) {
    return [NSString stringWithFormat:@"%@%@", roomKey, word];
}

// Same-name emotes in one scope (channel or global), like the 7TV extension:
// 7TV over FFZ over BTTV. Channel always beats global (the lookup tries the
// channel first). Before, whichever provider's download finished first won.
static int twab_providerRank(NSString *provider) {
    if ([provider isEqualToString:@"7tv"]) return 3;
    if ([provider isEqualToString:@"ffz"]) return 2;
    if ([provider isEqualToString:@"bttv"]) return 1;
    return 0;
}

static NSMutableDictionary<NSString *, NSDictionary *> *twab_byFakeId(void) {
    static NSMutableDictionary *m;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ m = [NSMutableDictionary dictionary]; });
    return m;
}

static NSMutableSet<NSString *> *twab_loadedRooms(void) {
    static NSMutableSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [NSMutableSet set]; });
    return s;
}

// LRU order of room IDs (oldest at index 0). Mutated only under the emote
// queue's barrier.
static NSMutableArray<NSString *> *twab_lruRooms(void) {
    static NSMutableArray *a;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ a = [NSMutableArray array]; });
    return a;
}

// room -> set of fakeIds registered against that room. Used by eviction to
// reverse-look up which entries to drop.
static NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *twab_roomFakeIds(void) {
    static NSMutableDictionary *m;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ m = [NSMutableDictionary dictionary]; });
    return m;
}

// Synthetic ID for an emote, derived from provider + real id so it's the
// same every launch: Twitch caches emote images by URL, so a stable ID lets
// that cache work across restarts (and never shows a stale image for a
// reused ID). Range [9_000_000_000, 9_999_999_998] stays clear of real Twitch
// emote IDs. Caller holds the emote queue's barrier.
static NSString *twab_stableFakeIdLocked(NSString *provider, NSString *realId) {
    NSString *key = [NSString stringWithFormat:@"%@/%@", provider, realId];
    uint64_t h = 1469598103934665603ULL;
    for (const char *c = key.UTF8String; *c; c++) { h ^= (uint8_t)*c; h *= 1099511628211ULL; }
    uint64_t n = 9000000000ULL + h % 999999999ULL;
    for (;;) {
        NSString *fakeId = [NSString stringWithFormat:@"%llu", n];
        NSDictionary *e = twab_byFakeId()[fakeId];
        if (!e || ([e[@"provider"] isEqualToString:provider] && [e[@"id"] isEqualToString:realId]))
            return fakeId;
        n = n >= 9999999998ULL ? 9000000000ULL : n + 1;
    }
}

static NSURL *twab_computeThumbCDNURL(NSString *provider, NSString *realId, BOOL animated);
static void twab_setupTokenizerHook(void);
static NSDictionary *twab_entryForFakeId(NSString *fakeId);
static void twab_loadChannelEmotes(NSString *roomId);
static void twab_noteSentChatRequest(NSURLRequest *request);

// What the stream's access token was issued for (feed previews got ads
// through a proxy that full streams didn't, 2026-12-13): player type,
// platform and the ad flag only, never the rest of the token.
static void twab_logPlaylistToken(NSURL *url) {
    static int logged;
    if (logged >= 40) return;
    NSString *tokenText = nil;
    for (NSURLQueryItem *q in [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO].queryItems)
        if ([q.name isEqualToString:@"token"]) tokenText = q.value;
    NSDictionary *t = tokenText ? [NSJSONSerialization JSONObjectWithData:[tokenText dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil] : nil;
    if (![t isKindOfClass:NSDictionary.class]) {
        logged++;
        os_log(OS_LOG_DEFAULT, "[TWAB-Token] playlist token %{public}s", tokenText ? "not JSON" : "missing");
        return;
    }
    logged++;
    id (^f)(NSString *) = ^id(NSString *k) { id v = t[k]; return v && v != (id)kCFNull ? v : @"-"; };
    NSString *path = url.path.lastPathComponent.stringByDeletingPathExtension;
    os_log(OS_LOG_DEFAULT, "[TWAB-Token] %{public}@: player_type=%{public}@ platform=%{public}@ show_ads=%{public}@ (%{public}s)",
           path.length ? path : @"?", f(@"player_type"), f(@"platform"), f(@"show_ads"),
           [url.path containsString:@"/vod/"] ? "VOD" : "live");
}

BOOL twab_gqlNeedsProxyForTokens(NSData *body);  // TWABGqlProtocol.m
static BOOL twab_isAccessTokenRequest(NSURLRequest *request) {
    return twab_gqlNeedsProxyForTokens(request.HTTPBody);
}
static void twab_registerEmote(NSString *word, NSString *provider,
                               NSString *realId, NSString *room,
                               BOOL animated, CGFloat ratio);
static void twab_registerEmoteLocked(NSString *word, NSString *provider,
                                     NSString *realId, NSString *roomKey,
                                     BOOL animated, CGFloat ratio);
static void twab_noteZeroWidth(NSString *provider, NSString *realId);


static NSURLSession *twab_prefetchSession(void) {
    static NSURLSession *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.networkServiceType = NSURLNetworkServiceTypeBackground;
        cfg.HTTPMaximumConnectionsPerHost = 4;
        s = [NSURLSession sessionWithConfiguration:cfg];
    });
    return s;
}

// Retries an emote list download that failed: 3 more tries, 2, 6 and 18 s
// apart. Returns NO once out of tries.
static BOOL twab_retryEmoteList(int attempt, NSString *what, dispatch_block_t again) {
    if (attempt >= 3) return NO;
    int64_t delay = 2LL * (attempt == 0 ? 1 : attempt == 1 ? 3 : 9);
    os_log(OS_LOG_DEFAULT, "[TWAB-Emote] %{public}@: trying again in %lld s (try %d of 4)", what, delay, attempt + 2);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay * NSEC_PER_SEC),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), again);
    return YES;
}

static NSURLSession *twab_emoteAPISession(void) {
    static NSURLSession *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        // A big channel's 7TV set is 2.3 MB (270 KB compressed) and 7TV took
        // 4.6 s to send it on a fast connection; the old 5 s limit lost it
        // on slow ones, leaving only global emotes (2026-12-12, 2 Mbps test).
        cfg.timeoutIntervalForResource = 60;
        cfg.timeoutIntervalForRequest = 15;
        s = [NSURLSession sessionWithConfiguration:cfg];
    });
    return s;
}

// ─── Disk cache ────────────────────────────────────────────────────────────
//
// Emote sets are cached to Library/Caches/TwitchAdBlock/emotes/ as plist
// files keyed by room ID (or "__global__"). Each file contains an array of
// dicts: {word, provider, id, animated}. On channel join the cache is loaded
// synchronously (< 10ms for typical sets) so emotes are available before the
// first PRIVMSG arrives. API fetches update the cache in the background.

static NSString *twab_emoteCacheDir(void) {
    static NSString *dir;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *caches = NSSearchPathForDirectoriesInDomains(
            NSCachesDirectory, NSUserDomainMask, YES).firstObject;
        dir = [caches stringByAppendingPathComponent:@"TwitchAdBlock/emotes"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES
                                                   attributes:nil error:nil];
    });
    return dir;
}

static NSString *twab_emoteCachePath(NSString *roomKey) {
    NSString *safe = [roomKey stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [twab_emoteCacheDir() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"%@.plist", safe]];
}

static void twab_saveEmotesToDisk(NSString *roomKey, NSArray<NSDictionary *> *emotes) {
    if (!emotes.count) return;
    NSString *path = twab_emoteCachePath(roomKey);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [emotes writeToFile:path atomically:YES];
    });
}

static NSArray<NSDictionary *> *twab_loadEmotesFromDisk(NSString *roomKey) {
    NSString *path = twab_emoteCachePath(roomKey);
    NSArray *arr = [NSArray arrayWithContentsOfFile:path];
    if (![arr isKindOfClass:NSArray.class]) return nil;
    return arr;
}

// Register a provider's cached emotes for `roomKey` (a room id or
// TWAB_GLOBAL_ROOM). Caller holds the emote queue's barrier, so the emotes
// are in place before any later chat message is matched.
static NSMutableSet<NSString *> *twab_7tvRooms(void);
static void twab_registerCachedEmotesLocked(NSString *roomKey, NSString *provider) {
    NSString *fileKey = [NSString stringWithFormat:@"%@_%@", roomKey, provider];
    NSArray<NSDictionary *> *cached = twab_loadEmotesFromDisk(fileKey);
    if (!cached.count) return;
    NSUInteger n = 0;
    for (NSDictionary *e in cached) {
        if (![e isKindOfClass:NSDictionary.class]) continue;
        NSString *word = e[@"word"];
        NSString *prov = e[@"provider"];
        NSString *realId = e[@"id"];
        if (word.length && prov.length && realId.length) {
            if ([e[@"zw"] boolValue]) twab_noteZeroWidth(prov, realId);
            twab_registerEmoteLocked(word, prov, realId, roomKey,
                                     [e[@"animated"] boolValue], [e[@"ratio"] doubleValue]);
            n++;
        }
    }
    os_log(OS_LOG_DEFAULT, "[TWAB-Emote] cache loaded +%lu %{public}@",
           (unsigned long)n, fileKey);
}

// ─── Emote aspect ratios ───────────────────────────────────────────────────
//
// Width/height of each third-party emote, keyed "provider/id", learned from
// the prefetched thumbnail and persisted so it's known before the first
// message arrives. Wide emotes get a wider slot in the chat line.

extern CGFloat twab_emoteAspectForURL(NSURL *url);

static NSString *twab_ratioPath(void) {
    return [[twab_emoteCacheDir() stringByDeletingLastPathComponent]
            stringByAppendingPathComponent:@"emote_ratios.plist"];
}

static NSMutableDictionary<NSString *, NSNumber *> *twab_ratioStore(void) {
    static NSMutableDictionary *m;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:twab_ratioPath()];
        m = [disk isKindOfClass:NSDictionary.class] ? [disk mutableCopy] : [NSMutableDictionary dictionary];
    });
    return m;
}

static void twab_setRatio(NSString *key, CGFloat ratio) {
    static BOOL saveScheduled;
    NSMutableDictionary *store = twab_ratioStore();
    @synchronized (store) {
        NSNumber *old = store[key];
        if (old && fabs(old.doubleValue - ratio) < 0.01) return;
        store[key] = @(ratio);
        if (saveScheduled) return;
        saveScheduled = YES;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *snapshot;
        @synchronized (store) { snapshot = [store copy]; saveScheduled = NO; }
        [snapshot writeToFile:twab_ratioPath() atomically:YES];
    });
}

static BOOL twab_hasRatio(NSString *key) {
    NSMutableDictionary *store = twab_ratioStore();
    @synchronized (store) { return store[key] != nil; }
}

// Width/height from API-provided dimensions, or 0 if missing.
static CGFloat twab_ratioFromDims(id w, id h) {
    if (![w isKindOfClass:NSNumber.class] || ![h isKindOfClass:NSNumber.class]) return 0;
    double hv = [h doubleValue];
    return hv > 0 ? [w doubleValue] / hv : 0;
}

static CGFloat twab_imageDataAspect(NSData *data) {
    if (!data.length) return 0;
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return 0;
    NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
    CFRelease(src);
    double w = [props[(id)kCGImagePropertyPixelWidth] doubleValue];
    double h = [props[(id)kCGImagePropertyPixelHeight] doubleValue];
    return (w > 0 && h > 0) ? w / h : 0;
}

// Zero-width ("combined") emotes: drawn on top of the emote before them.
// Keyed "provider/id". 7TV marks them per emote; BTTV has a fixed set of
// global overlays.
static NSMutableSet<NSString *> *twab_zeroWidthKeys(void) {
    static NSMutableSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [NSMutableSet set]; });
    return s;
}

static void twab_noteZeroWidth(NSString *provider, NSString *realId) {
    NSMutableSet *s = twab_zeroWidthKeys();
    @synchronized (s) { [s addObject:[NSString stringWithFormat:@"%@/%@", provider, realId]]; }
}

static BOOL twab_isZeroWidthKey(NSString *provider, NSString *realId) {
    NSMutableSet *s = twab_zeroWidthKeys();
    @synchronized (s) { return [s containsObject:[NSString stringWithFormat:@"%@/%@", provider, realId]]; }
}

static BOOL twab_isBTTVOverlayCode(NSString *code) {
    static NSSet *codes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        codes = [NSSet setWithArray:@[@"SoSnowy", @"IceCold", @"SantaHat", @"TopHat",
                                      @"ReinDeer", @"CandyCane", @"cvMask", @"cvHazmat"]];
    });
    return [codes containsObject:code];
}

BOOL twab_isZeroWidthEmoteId(NSString *fakeId) {
    if (!fakeId.length) return NO;
    NSDictionary *entry = twab_entryForFakeId(fakeId);
    return entry && twab_isZeroWidthKey(entry[@"provider"], entry[@"id"]);
}

// Ratio rounded to quarters (what the chat slot uses), or 0 if the emote
// isn't one of ours, isn't known yet, or isn't wide.
CGFloat twab_wideRatioForEmoteId(NSString *fakeId) {
    if (!fakeId.length) return 0;
    NSDictionary *entry = twab_entryForFakeId(fakeId);
    if (!entry) return 0;
    NSString *key = [NSString stringWithFormat:@"%@/%@", entry[@"provider"], entry[@"id"]];
    NSMutableDictionary *store = twab_ratioStore();
    double r;
    @synchronized (store) { r = [store[key] doubleValue]; }
    double q = round(fmin(r, 6.0) * 4.0) / 4.0;
    return q >= 1.25 ? q : 0;
}

static void twab_prefetchThumb(NSString *provider, NSString *realId, BOOL animated) {
    NSURL *url = twab_computeThumbCDNURL(provider, realId, animated);
    if (!url) return;
    [[twab_prefetchSession() dataTaskWithURL:url
                           completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        CGFloat ratio = twab_emoteAspectForURL(url);
        if (ratio <= 0) ratio = twab_imageDataAspect(d);
        if (ratio > 0)
            twab_setRatio([NSString stringWithFormat:@"%@/%@", provider, realId], ratio);
    }] resume];
}

// Issue #37: why one of your own emotes is drawn square. Fetches the width
// when it isn't known, so the next layout of the line can use it.
NSString *twab_emoteSquareReason(NSString *fakeId) {
    NSDictionary *entry = fakeId.length ? twab_entryForFakeId(fakeId) : nil;
    if (!entry) return @"not one of ours";
    NSString *key = [NSString stringWithFormat:@"%@/%@", entry[@"provider"], entry[@"id"]];
    NSMutableDictionary *store = twab_ratioStore();
    NSNumber *r;
    @synchronized (store) { r = store[key]; }
    if (!r) {
        twab_prefetchThumb(entry[@"provider"], entry[@"id"], [entry[@"animated"] boolValue]);
        return [NSString stringWithFormat:@"%@ (%@) width not known yet, fetching it", entry[@"word"], entry[@"provider"]];
    }
    return [NSString stringWithFormat:@"%@ (%@) is %.2f wide, square by design", entry[@"word"], entry[@"provider"], r.doubleValue];
}

// Register an emote word -> (provider, realId, animated, room). Allocates a
// synthetic id and updates all indexes atomically. Per room, a name already
// held by a higher-ranked provider (twab_providerRank) keeps it; the same
// provider replaces it (newer data). `room` of nil means "global" — never evicted. The
// `animated` flag drives format selection in twab_rewriteEmoteURL —
// animated emotes need .gif on 7TV (only GIF carries animation in the
// renderer); static emotes need .webp (some 7TV emotes lack a GIF
// variant entirely and .gif would 404).
// Caller holds the emote queue's barrier.
static void twab_registerEmoteLocked(NSString *word, NSString *provider,
                                     NSString *realId, NSString *roomKey,
                                     BOOL animated, CGFloat ratio) {
        NSString *wordKey = twab_wordKey(roomKey, word);
        NSDictionary *held = twab_byWord()[wordKey];
        // Same provider replaces: the fresh download comes after the disk cache,
        // and a channel can swap an emote under the same name (a "TIME" turned
        // into a Christmas version showed the old one until the cache expired).
        if (held && twab_providerRank(held[@"provider"]) > twab_providerRank(provider)) return;
        NSString *fakeId = twab_stableFakeIdLocked(provider, realId);
        twab_byWord()[wordKey] = @{@"provider": provider,
                                @"id": realId,
                                @"fake": fakeId,
                                @"animated": @(animated)};
        twab_byFakeId()[fakeId] = @{@"provider": provider,
                                    @"id": realId,
                                    @"word": word,
                                    @"room": roomKey,
                                    @"animated": @(animated)};
        NSMutableSet *set = twab_roomFakeIds()[roomKey];
        if (!set) {
            set = [NSMutableSet set];
            twab_roomFakeIds()[roomKey] = set;
        }
        [set addObject:fakeId];
        NSString *ratioKey = [NSString stringWithFormat:@"%@/%@", provider, realId];
        if (ratio > 0) twab_setRatio(ratioKey, ratio);
        else if (!twab_hasRatio(ratioKey)) twab_prefetchThumb(provider, realId, animated);
}

static void twab_registerEmote(NSString *word, NSString *provider,
                               NSString *realId, NSString *room,
                               BOOL animated, CGFloat ratio) {
    if (!word.length || !provider.length || !realId.length) return;
    NSString *roomKey = room.length ? room : TWAB_GLOBAL_ROOM;
    dispatch_barrier_async(twab_emoteQueue(), ^{
        twab_registerEmoteLocked(word, provider, realId, roomKey, animated, ratio);
    });
}

// A set finished registering: tell an open emote picker (it adds them in
// place). Queued behind the set's registrations. Without it, a picker opened
// before a big 7TV list arrived (2.3 MB, 21 s on a slow connection after
// Reload Emotes) showed only BTTV/FFZ until it was reopened.
NSString *const TWABEmoteSetsChangedNotification = @"TWABEmoteSetsChanged";
static void twab_grantLateEmotesTry(int tries);
static void twab_emoteSetsChanged(void) {
    dispatch_barrier_async(twab_emoteQueue(), ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:TWABEmoteSetsChangedNotification object:nil];
            twab_grantLateEmotesTry(5);
        });
    });
}

// Drop the oldest room beyond TWAB_MAX_ROOMS. Caller must already hold the
// emote queue's barrier. Globals (TWAB_GLOBAL_ROOM) are not in the LRU
// array, so they're never considered for eviction.
static void twab_evictOldestRoomsLocked(void) {
    NSMutableArray *lru = twab_lruRooms();
    while (lru.count > TWAB_MAX_ROOMS) {
        NSString *evicted = lru.firstObject;
        [lru removeObjectAtIndex:0];
        [twab_loadedRooms() removeObject:evicted];
        [twab_7tvRooms() removeObject:evicted];
        NSSet *fakeIds = [twab_roomFakeIds()[evicted] copy];
        [twab_roomFakeIds() removeObjectForKey:evicted];
        NSString *prefix = twab_wordKey(evicted, @"");
        for (NSString *k in twab_byWord().allKeys)
            if ([k hasPrefix:prefix]) [twab_byWord() removeObjectForKey:k];
        // IDs are shared between rooms that use the same emote.
        NSMutableSet *stillUsed = [NSMutableSet set];
        for (NSSet *set in twab_roomFakeIds().allValues) [stillUsed unionSet:set];
        for (NSString *fakeId in fakeIds)
            if (![stillUsed containsObject:fakeId]) [twab_byFakeId() removeObjectForKey:fakeId];
        os_log(OS_LOG_DEFAULT,
               "[TWAB-Emote] evicted room=%{public}@ emotes=%lu",
               evicted, (unsigned long)fakeIds.count);
    }
}

// Chatterino, the 7TV extension and others glue an invisible character onto a
// repeated message so Twitch doesn't drop it as a duplicate ("KEKW" +
// U+E0000 / U+034F), which made the second "KEKW" in a row stay text
// (issue #29). Returns the word without them, or nil when there are none.
static NSString *twab_stripInvisible(NSString *word) {
    static NSCharacterSet *junk;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *set = [NSMutableCharacterSet characterSetWithCharactersInString:
            @"\u034F\u180E\u200B\u200C\u200D\u2060\uFEFF"];
        [set addCharactersInRange:NSMakeRange(0xE0000, 0x80)];  // tag characters
        junk = set;
    });
    NSString *core = [word stringByTrimmingCharactersInSet:junk];
    return core.length && core.length != word.length ? core : nil;
}

// The channel's own emote wins over a global one with the same name.
static NSString *twab_fakeIdForWord_inRoom(NSString *word, NSString *roomId) {
    if (!word.length) return nil;
    NSString *core = twab_stripInvisible(word);
    __block NSString *result = nil;
    dispatch_sync(twab_emoteQueue(), ^{
        for (NSString *w in core ? @[word, core] : @[word]) {
            NSDictionary *e = roomId.length ? twab_byWord()[twab_wordKey(roomId, w)] : nil;
            if (!e) e = twab_byWord()[twab_wordKey(TWAB_GLOBAL_ROOM, w)];
            result = e[@"fake"];
            if (result) break;
        }
    });
    return result;
}

static NSString *twab_fakeIdForWord(NSString *word) {
    return twab_fakeIdForWord_inRoom(word, twab_currentRoom);
}

// VOD replay uses "emotesv2_r<id>" for our emotes: a URL Twitch's native
// image cache hasn't stored yet (it kept raw WebP from older builds, which its
// GIF player showed as one frame with swapped colours).
static NSString *const TWAB_REPLAY_ID_PREFIX = @"emotesv2_r";

static NSDictionary *twab_entryForFakeId(NSString *fakeId) {
    if ([fakeId hasPrefix:TWAB_REPLAY_ID_PREFIX]) fakeId = [fakeId substringFromIndex:TWAB_REPLAY_ID_PREFIX.length];
    __block NSDictionary *result = nil;
    dispatch_sync(twab_emoteQueue(), ^{
        result = twab_byFakeId()[fakeId];
    });
    return result;
}

// For EmoteCard.m.
NSDictionary *twab_emoteEntry(NSString *fakeId) {
    return twab_entryForFakeId(fakeId);
}

// ─── Picker support ─────────────────────────────────────────────────────────
//
// The chat emote picker (EmotePicker.x) lists the emotes usable in the
// channel you're watching. "Current room" is the room-id of the most recent
// ROOMSTATE — Twitch sends one on every JOIN, so it tracks channel switches.
// Mutated only under the emote queue's barrier.


// Snapshot of the emotes for the current channel + globals, for the picker.
// Each entry: word, provider, id, animated, channel (BOOL — NO for globals).
// Channel emotes first, then globals; each group sorted case-insensitively.
// [TWAB-Status] Emotes: what's loaded for the current channel and globally.
__attribute__((constructor)) static void twab_emoteStatusInit(void) {
    twab_statusRegister(@"Emotes", ^NSString *{
        if (![tweakDefaults boolForKey:TWABKeyEmotesEnabled]) return @"off";
        __block NSString *out;
        dispatch_sync(twab_emoteQueue(), ^{
            NSString *(^count)(NSString *) = ^NSString *(NSString *roomKey) {
                NSMutableDictionary<NSString *, NSNumber *> *by = [NSMutableDictionary dictionary];
                NSUInteger zw = 0, animated = 0;
                for (NSString *fakeId in twab_roomFakeIds()[roomKey]) {
                    NSDictionary *e = twab_byFakeId()[fakeId];
                    NSString *prov = e[@"provider"] ?: @"?";
                    by[prov] = @(by[prov].unsignedIntegerValue + 1);
                    if ([e[@"animated"] boolValue]) animated++;
                    if (twab_isZeroWidthKey(prov, e[@"id"])) zw++;
                }
                if (!by.count) return @"none";
                return [NSString stringWithFormat:@"7TV %lu, BTTV %lu, FFZ %lu (%lu animated, %lu zero-width)",
                        by[@"7tv"].unsignedLongValue, by[@"bttv"].unsignedLongValue, by[@"ffz"].unsignedLongValue,
                        (unsigned long)animated, (unsigned long)zw];
            };
            out = [NSString stringWithFormat:@"channel %@: %@; global: %@; %lu channels held",
                   twab_currentRoom ?: @"none", twab_currentRoom ? count(twab_currentRoom) : @"-",
                   count(TWAB_GLOBAL_ROOM), (unsigned long)twab_roomFakeIds().count];
        });
        return out;
    });
}

NSArray<NSDictionary *> *twab_pickerEmotes(void) {
    NSMutableArray *channel = [NSMutableArray array];
    NSMutableArray *global = [NSMutableArray array];
    dispatch_sync(twab_emoteQueue(), ^{
        NSString *room = twab_currentRoom;
        NSMutableSet *ids = [NSMutableSet set];
        if (room) [ids unionSet:twab_roomFakeIds()[room] ?: [NSSet set]];
        [ids unionSet:twab_roomFakeIds()[TWAB_GLOBAL_ROOM] ?: [NSSet set]];
        for (NSString *fakeId in ids) {
            NSDictionary *e = twab_byFakeId()[fakeId];
            if (!e) continue;
            BOOL isChannel = room && [twab_roomFakeIds()[room] containsObject:fakeId];
            NSDictionary *out = @{@"word": e[@"word"],
                                  @"provider": e[@"provider"],
                                  @"id": e[@"id"],
                                  @"animated": e[@"animated"] ?: @NO,
                                  @"channel": @(isChannel)};
            [(isChannel ? channel : global) addObject:out];
        }
    });
    NSSortDescriptor *byWord = [NSSortDescriptor sortDescriptorWithKey:@"word"
        ascending:YES selector:@selector(caseInsensitiveCompare:)];
    NSSet *channelWords = [NSSet setWithArray:[channel valueForKey:@"word"]];
    [global filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *e, id b) {
        return ![channelWords containsObject:e[@"word"]];
    }]];
    [channel sortUsingDescriptors:@[byWord]];
    [global sortUsingDescriptors:@[byWord]];
    return [channel arrayByAddingObjectsFromArray:global];
}

// ─── Twitch emote list ──────────────────────────────────────────────────────
//
// Twitch's chat builds the copy of your own sent message, and its emote
// picker, from the ChatEmoteSets GQL response (your available Twitch emote
// sets). Appending our emotes there as two extra sets (this channel's, and
// globals) makes sent messages show them and lists them in Twitch's picker.
// Our synthetic IDs go through the usual URL rewrite for images.

static NSString *twab_gqlChannelIDForOperation(NSURLRequest *request, NSString *operation, NSInteger *index) {
    if (!request.HTTPBody) return nil;
    id body = [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:0 error:nil];
    NSArray *ops = [body isKindOfClass:NSArray.class] ? body : (body ? @[body] : @[]);
    for (NSInteger i = 0; i < (NSInteger)ops.count; i++) {
        NSDictionary *op = ops[i];
        if (![op isKindOfClass:NSDictionary.class] || ![op[@"operationName"] isEqual:operation]) continue;
        NSDictionary *vars = op[@"variables"];
        if (![vars isKindOfClass:NSDictionary.class]) return nil;
        id cid = vars[@"channelID"];
        if ([cid isKindOfClass:NSNumber.class]) cid = [cid stringValue];
        if (![cid isKindOfClass:NSString.class]) return nil;
        if (index) *index = [body isKindOfClass:NSArray.class] ? i : -1;
        return cid;
    }
    return nil;
}

// Words for `roomKey`: [{word, fake, animated}], sorted case-insensitively.
static NSArray<NSDictionary *> *twab_emotesForRoomLocked(NSString *roomKey) {
    NSString *prefix = twab_wordKey(roomKey, @"");
    NSMutableArray *out = [NSMutableArray array];
    [twab_byWord() enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSDictionary *e, BOOL *stop) {
        if (![k hasPrefix:prefix]) return;
        [out addObject:@{@"word": [k substringFromIndex:prefix.length],
                         @"fake": e[@"fake"], @"animated": e[@"animated"] ?: @NO}];
    }];
    [out sortUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"word" ascending:YES
                                    selector:@selector(caseInsensitiveCompare:)]]];
    return out;
}

static NSMutableDictionary *twab_emoteSetFor(NSArray<NSDictionary *> *emotes, NSString *setID,
                                             NSDictionary *emoteTemplate, NSDictionary *setTemplate,
                                             NSDictionary *owner) {
    NSMutableArray *list = [NSMutableArray arrayWithCapacity:emotes.count];
    for (NSDictionary *e in emotes) {
        NSMutableDictionary *em = emoteTemplate ? [emoteTemplate mutableCopy] : [NSMutableDictionary dictionary];
        em[@"id"] = e[@"fake"];
        em[@"setID"] = setID;
        em[@"token"] = e[@"word"];
        em[@"type"] = @"GLOBALS";
        em[@"assetType"] = [e[@"animated"] boolValue] ? @"ANIMATED" : @"STATIC";
        em[@"modifiers"] = @[];
        [list addObject:em];
    }
    NSMutableDictionary *set = setTemplate ? [setTemplate mutableCopy] : [NSMutableDictionary dictionary];
    set[@"id"] = setID;
    set[@"emotes"] = list;
    set[@"owner"] = owner ?: (id)[NSNull null];
    return set;
}

// Twitch asks for that list once, when chat opens. On a first visit 7TV answers
// later (1.4 s typically, up to 7 s), and your own messages with the channel's
// emotes stayed text. The same response starts the rest of chat, so it can't
// wait. Twitch's chat also takes new emotes while open: the PubSub topic
// user-emote-entitlements-v1 (a GRANT when you get a sub's emotes) adds them to
// the list. Late emotes are handed to the app as such a message; nothing is sent.
// Only the live player listens: in an offline channel's Chat tab the emotes
// come with the next time that chat is opened.
static NSString *twab_listRoom;                                 // these five: main thread only
static NSMutableDictionary<NSString *, NSString *> *twab_listGiven;  // word -> our id
static NSSet<NSString *> *twab_listTwitchWords;
static NSString *twab_grantSubId, *twab_grantUserId;
static __weak id twab_grantSocket;

static void twab_noteEmoteList(NSString *room, NSArray *emotes, NSSet *twitchWords) {
    NSMutableDictionary *given = [NSMutableDictionary dictionary];
    for (NSDictionary *e in emotes) given[e[@"word"]] = e[@"fake"];
    dispatch_async(dispatch_get_main_queue(), ^{
        twab_listRoom = room;
        twab_listGiven = given;
        twab_listTwitchWords = twitchWords;
    });
}

// The app subscribing: the message must carry this subscription's id.
static void twab_noteGrantSubscription(id socket, NSString *frame) {
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:[frame dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSDictionary *sub = [j isKindOfClass:NSDictionary.class] ? j[@"subscribe"] : nil;
    NSDictionary *pubsub = [sub isKindOfClass:NSDictionary.class] ? sub[@"pubsub"] : nil;
    NSString *topic = [pubsub isKindOfClass:NSDictionary.class] ? pubsub[@"topic"] : nil, *sid = sub[@"id"];
    if (![topic isKindOfClass:NSString.class] || ![sid isKindOfClass:NSString.class] ||
        ![topic hasPrefix:@"user-emote-entitlements-v1."]) return;
    NSString *user = [topic substringFromIndex:@"user-emote-entitlements-v1.".length];
    dispatch_async(dispatch_get_main_queue(), ^{
        twab_grantSubId = sid;
        twab_grantUserId = user;
        twab_grantSocket = socket;
    });
}

// Left the live player: that subscription no longer hears anything.
static void twab_noteUnsubscribed(NSString *frame) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (twab_grantSubId.length && [frame containsString:twab_grantSubId]) twab_grantSubId = nil;
    });
}

static BOOL twab_deliverToApp(id socket, NSString *frame) {
    SEL str = @selector(webSocket:didReceiveMessageWithString:), any = @selector(webSocket:didReceiveMessage:);
    SEL getDelegate = @selector(delegate), getQueue = NSSelectorFromString(@"delegateDispatchQueue");
    if (![socket respondsToSelector:getDelegate] || ![socket respondsToSelector:getQueue]) return NO;
    id target = ((id (*)(id, SEL))objc_msgSend)(socket, getDelegate);
    dispatch_queue_t q = ((dispatch_queue_t (*)(id, SEL))objc_msgSend)(socket, getQueue);
    SEL sel = [target respondsToSelector:str] ? str : [target respondsToSelector:any] ? any : NULL;
    if (!sel || !q) return NO;
    dispatch_async(q, ^{ ((void (*)(id, SEL, id, id))objc_msgSend)(target, sel, socket, frame); });
    return YES;
}

static void twab_grantLateEmotesTry(int tries) {
    NSString *room = twab_listRoom;
    if (!room.length || ![tweakDefaults boolForKey:TWABKeyEmotesEnabled]) return;
    __block NSArray *channel, *global;
    dispatch_sync(twab_emoteQueue(), ^{
        channel = twab_emotesForRoomLocked(room);
        global = twab_emotesForRoomLocked(TWAB_GLOBAL_ROOM);
    });
    NSSet *channelWords = [NSSet setWithArray:[channel valueForKey:@"word"]];
    NSMutableDictionary *fresh = [NSMutableDictionary dictionary];
    NSMutableArray *sets = [NSMutableArray array];
    for (NSArray *list in @[channel, global]) {
        BOOL ch = list == channel;
        NSString *setID = ch ? [@"twab-channel-" stringByAppendingString:room] : @"twab-global";
        NSMutableArray *add = [NSMutableArray array];
        for (NSDictionary *e in list) {
            NSString *word = e[@"word"];
            if (!ch && [channelWords containsObject:word]) continue;
            // The app drops an older emote of the same name: never Twitch's own.
            if ([twab_listGiven[word] isEqual:e[@"fake"]] || [twab_listTwitchWords containsObject:word]) continue;
            fresh[word] = e[@"fake"];
            [add addObject:@{@"id": e[@"fake"], @"token": word, @"set_id": setID, @"type": @"GLOBALS",
                             @"asset_type": [e[@"animated"] boolValue] ? @"ANIMATED" : @"STATIC"}];
        }
        if (add.count)
            [sets addObject:@{@"id": setID, @"emotes": add,
                              @"owner": @{@"id": ch ? @"9000000000" : @"9000000001",
                                          @"login": ch ? @"twab_channel" : @"twab_global",
                                          @"display_name": ch ? @"7TV / BTTV / FFZ Channel" : @"7TV / BTTV / FFZ Global",
                                          @"profile_image_url": @""}}];
    }
    if (!sets.count) return;
    // The app adds them to the chat that's open, so it must be this one.
    id socket = twab_grantSocket;
    if (!socket || !twab_grantSubId.length || !twab_grantUserId.length || ![twab_currentRoom isEqualToString:room]) {
        if (tries > 0)
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ twab_grantLateEmotesTry(tries - 1); });
        else
            os_log(OS_LOG_DEFAULT, "[TWAB-Sent] %lu late emotes not added: %{public}s", (unsigned long)fresh.count,
                   !socket || !twab_grantSubId.length ? "no subscription seen" : "another chat is open");
        return;
    }
    NSString *(^json)(id) = ^NSString *(id o) {
        NSData *d = [NSJSONSerialization dataWithJSONObject:o options:0 error:nil];
        return d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
    };
    NSString *payload = json(@{@"action": @"GRANT", @"user_id": twab_grantUserId, @"emote_sets": sets});
    NSString *frame = payload ? json(@{
        @"id": [@"twab-grant-" stringByAppendingString:NSUUID.UUID.UUIDString], @"type": @"notification",
        @"timestamp": [[NSISO8601DateFormatter new] stringFromDate:NSDate.date],
        @"notification": @{@"subscription": @{@"id": twab_grantSubId}, @"type": @"pubsub", @"pubsub": payload}}) : nil;
    BOOL ok = frame && twab_deliverToApp(socket, frame);
    if (ok) [twab_listGiven addEntriesFromDictionary:fresh];
    os_log(OS_LOG_DEFAULT, "[TWAB-Sent] %lu late emotes %{public}s the open chat's emote list room=%{public}@",
           (unsigned long)fresh.count, ok ? "added to" : "could not be added to", room);
}

NSData *twab_injectChatEmoteSets(NSData *data, NSURLRequest *request) {
    if (!data.length || ![tweakDefaults boolForKey:TWABKeyEmotesEnabled]) return data;
    NSInteger index = -1;
    NSString *room = twab_gqlChannelIDForOperation(request, @"ChatEmoteSets", &index);
    if (!room.length) return data;
    id json = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
    NSMutableDictionary *resp = nil;
    if ([json isKindOfClass:NSArray.class]) {
        if (index >= 0 && index < (NSInteger)[json count]) resp = json[index];
    } else {
        resp = json;
    }
    if (![resp isKindOfClass:NSMutableDictionary.class]) {
        os_log(OS_LOG_DEFAULT, "[TWAB-Sent] emote list not edited: response isn't JSON (index %ld)", (long)index);
        return data;
    }
    id dataObj = resp[@"data"];
    id channelObj = [dataObj isKindOfClass:NSDictionary.class] ? dataObj[@"channel"] : nil;
    NSMutableDictionary *selfObj = [channelObj isKindOfClass:NSDictionary.class] ? channelObj[@"self"] : nil;
    if (![selfObj isKindOfClass:NSMutableDictionary.class]) {
        os_log(OS_LOG_DEFAULT, "[TWAB-Sent] emote list not edited: no channel.self in response");
        return data;
    }
    NSMutableArray *sets = selfObj[@"availableEmoteSets"];
    if (![sets isKindOfClass:NSMutableArray.class]) {
        sets = [NSMutableArray array];
        selfObj[@"availableEmoteSets"] = sets;
    }

    // Make sure the channel's cached emotes are registered before reading.
    twab_loadChannelEmotes(room);
    __block NSArray *channel, *global;
    dispatch_sync(twab_emoteQueue(), ^{
        channel = twab_emotesForRoomLocked(room);
        global = twab_emotesForRoomLocked(TWAB_GLOBAL_ROOM);
    });
    NSMutableSet *twitchWords = [NSMutableSet set];
    for (NSDictionary *set in sets) {
        NSArray *ems = [set isKindOfClass:NSDictionary.class] ? set[@"emotes"] : nil;
        if (![ems isKindOfClass:NSArray.class]) continue;
        for (NSDictionary *e in ems)
            if ([e isKindOfClass:NSDictionary.class] && [e[@"token"] isKindOfClass:NSString.class]) [twitchWords addObject:e[@"token"]];
    }
    // Channel last: its emote wins over a global one of the same name.
    twab_noteEmoteList(room, [global arrayByAddingObjectsFromArray:channel], twitchWords);
    if (!channel.count && !global.count) {
        os_log(OS_LOG_DEFAULT, "[TWAB-Sent] emote list not edited: no 3rd-party emotes registered yet");
        return data;
    }
    NSSet *channelWords = [NSSet setWithArray:[channel valueForKey:@"word"]];
    global = [global filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *e, id b) {
        return ![channelWords containsObject:e[@"word"]];
    }]];

    // Copy the shape (including __typename) of Twitch's own entries.
    NSDictionary *setTemplate = nil, *emoteTemplate = nil, *ownerTemplate = nil;
    NSString *avatar = nil;
    for (NSDictionary *set in sets) {
        if (![set isKindOfClass:NSDictionary.class]) continue;
        if (!setTemplate) setTemplate = set;
        NSArray *ems = set[@"emotes"];
        if (!emoteTemplate && [ems isKindOfClass:NSArray.class] && [ems.firstObject isKindOfClass:NSDictionary.class])
            emoteTemplate = ems.firstObject;
        NSDictionary *own = set[@"owner"];
        if ([own isKindOfClass:NSDictionary.class]) {
            if (!ownerTemplate) ownerTemplate = own;
            if ([own[@"id"] isEqual:room] && [own[@"profileImageURL"] isKindOfClass:NSString.class])
                avatar = own[@"profileImageURL"];
        }
    }
    if (!avatar) avatar = [ownerTemplate[@"profileImageURL"] isKindOfClass:NSString.class] ? ownerTemplate[@"profileImageURL"] : @"";
    NSMutableDictionary *(^makeOwner)(NSString *, NSString *, NSString *) = ^NSMutableDictionary *(NSString *oid, NSString *login, NSString *name) {
        NSMutableDictionary *o = ownerTemplate ? [ownerTemplate mutableCopy] : [NSMutableDictionary dictionary];
        o[@"id"] = oid;
        o[@"login"] = login;
        o[@"displayName"] = name;
        o[@"profileImageURL"] = avatar;
        return o;
    };
    if (channel.count)
        [sets addObject:twab_emoteSetFor(channel, [NSString stringWithFormat:@"twab-channel-%@", room],
                                         emoteTemplate, setTemplate,
                                         makeOwner(@"9000000000", @"twab_channel", @"7TV / BTTV / FFZ Channel"))];
    if (global.count)
        [sets addObject:twab_emoteSetFor(global, @"twab-global", emoteTemplate, setTemplate,
                                         makeOwner(@"9000000001", @"twab_global", @"7TV / BTTV / FFZ Global"))];
    NSData *out = [NSJSONSerialization dataWithJSONObject:json options:0 error:nil];
    if (!out) {
        os_log(OS_LOG_DEFAULT, "[TWAB-Sent] emote list not edited: couldn't re-encode");
        return data;
    }
    twab_featureWorked(@"emotes-in-twitch-list");
    os_log(OS_LOG_DEFAULT, "[TWAB-Sent] added %lu channel + %lu global emotes to Twitch's emote list room=%{public}@",
           (unsigned long)channel.count, (unsigned long)global.count, room);
    return out;
}

// ─── Emote loaders ──────────────────────────────────────────────────────────

// Loader helpers are deliberately defensive — third-party JSON shapes can
// drift without notice. Every container access is type-guarded so a
// surprise null/array/string at any level fails the request rather than
// crashing the chat thread.

// Rooms whose 7TV emotes are in: from the disk cache, or 7TV has answered (also
// when the channel has none). Under the emote queue.
static NSMutableSet<NSString *> *twab_7tvRooms(void) {
    static NSMutableSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [NSMutableSet set]; });
    return s;
}

static BOOL twab_7tvIsIn(NSString *room) {
    __block BOOL in = NO;
    dispatch_sync(twab_emoteQueue(), ^{ in = [twab_7tvRooms() containsObject:room]; });
    return in;
}

static void twab_note7TVAnswered(NSString *room) {
    if (room.length) dispatch_barrier_async(twab_emoteQueue(), ^{ [twab_7tvRooms() addObject:room]; });
}

static void twab_load7TVSetTry(NSString *url, NSString *room, int attempt) {
#ifdef TWAB_TEST_SERVER
    // tools/apptest: a 7TV that answers late.
    if (attempt == 0 && room.length && [tweakDefaults boolForKey:@"TWTestSlow7TV"]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
                       ^{ twab_load7TVSetTry(url, room, 1); });
        return;
    }
#endif
    [[twab_emoteAPISession() dataTaskWithURL:[NSURL URLWithString:url]
                              completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSInteger status = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
        if (e || !d || status >= 500 || status == 429) {
            os_log_error(OS_LOG_DEFAULT, "[TWAB-Emote] 7TV fetch failed url=%{public}@ err=%{public}@ HTTP %ld",
                         url, e.localizedDescription, (long)status);
            twab_retryEmoteList(attempt, @"7TV set", ^{ twab_load7TVSetTry(url, room, attempt + 1); });
            return;
        }
        id j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if (![j isKindOfClass:NSDictionary.class]) { twab_note7TVAnswered(room); return; }
        id set = j[@"emote_set"];  // /users/twitch wraps in emote_set
        if (![set isKindOfClass:NSDictionary.class]) set = j;
        id emotes = set[@"emotes"];
        if (![emotes isKindOfClass:NSArray.class]) { twab_note7TVAnswered(room); return; }
        NSString *roomKey = room.length ? room : TWAB_GLOBAL_ROOM;
        NSMutableArray *cacheEntries = [NSMutableArray array];
        NSUInteger n = 0, zw = 0;
        for (id em in emotes) {
            if (![em isKindOfClass:NSDictionary.class]) continue;
            NSString *name = em[@"name"];
            NSString *eid = em[@"id"];
            BOOL animated = NO;
            CGFloat ratio = 0;
            // Zero width: the set entry's flags bit 0, or the emote's own
            // flags bit 8.
            id setFlags = em[@"flags"];
            BOOL zeroWidth = [setFlags isKindOfClass:NSNumber.class] && ([setFlags integerValue] & 1);
            id data = em[@"data"];
            if ([data isKindOfClass:NSDictionary.class]) {
                id a = ((NSDictionary *)data)[@"animated"];
                if ([a isKindOfClass:NSNumber.class]) animated = [a boolValue];
                id df = ((NSDictionary *)data)[@"flags"];
                if ([df isKindOfClass:NSNumber.class] && ([df integerValue] & 256)) zeroWidth = YES;
                id host = ((NSDictionary *)data)[@"host"];
                id files = [host isKindOfClass:NSDictionary.class] ? ((NSDictionary *)host)[@"files"] : nil;
                id f0 = [files isKindOfClass:NSArray.class] ? [(NSArray *)files firstObject] : nil;
                if ([f0 isKindOfClass:NSDictionary.class])
                    ratio = twab_ratioFromDims(f0[@"width"], f0[@"height"]);
            }
            if ([name isKindOfClass:NSString.class] && name.length &&
                [eid isKindOfClass:NSString.class] && eid.length) {
                if (zeroWidth) { twab_noteZeroWidth(@"7tv", eid); zw++; }
                twab_registerEmote(name, @"7tv", eid, room, animated, ratio);
                [cacheEntries addObject:@{@"word": name, @"provider": @"7tv",
                                          @"id": eid, @"animated": @(animated),
                                          @"ratio": @(ratio), @"zw": @(zeroWidth)}];
                n++;
            }
        }
        if (cacheEntries.count)
            twab_saveEmotesToDisk([NSString stringWithFormat:@"%@_7tv", roomKey], cacheEntries);
        twab_note7TVAnswered(room);
        twab_featureWorked(@"emotes-7tv-loaded");
        twab_emoteSetsChanged();
        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] 7TV +%lu (%lu zero-width) %{public}@",
               (unsigned long)n, (unsigned long)zw, url);
    }] resume];
}

static void twab_load7TVSet(NSString *url, NSString *room) { twab_load7TVSetTry(url, room, 0); }

static void twab_loadBTTVChannelTry(NSString *roomId, int attempt) {
    if (!roomId.length) return;
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:
        @"https://api.betterttv.net/3/cached/users/twitch/%@", roomId]];
    [[twab_emoteAPISession() dataTaskWithURL:url
                              completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSInteger status = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
        if (e || !d || status >= 500 || status == 429) {
            os_log_error(OS_LOG_DEFAULT, "[TWAB-Emote] BTTV channel fetch failed room=%{public}@ err=%{public}@ HTTP %ld",
                         roomId, e.localizedDescription, (long)status);
            twab_retryEmoteList(attempt, @"BTTV channel", ^{ twab_loadBTTVChannelTry(roomId, attempt + 1); });
            return;
        }
        id j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if (![j isKindOfClass:NSDictionary.class]) return;
        NSMutableArray *cacheEntries = [NSMutableArray array];
        NSUInteger n = 0;
        for (NSString *key in @[ @"channelEmotes", @"sharedEmotes" ]) {
            id arr = j[key];
            if (![arr isKindOfClass:NSArray.class]) continue;
            for (id em in arr) {
                if (![em isKindOfClass:NSDictionary.class]) continue;
                NSString *code = em[@"code"];
                NSString *eid = em[@"id"];
                NSString *imgType = em[@"imageType"];
                BOOL animated = [imgType isKindOfClass:NSString.class] &&
                                [imgType isEqualToString:@"gif"];
                if ([code isKindOfClass:NSString.class] && code.length &&
                    [eid isKindOfClass:NSString.class] && eid.length) {
                    CGFloat ratio = twab_ratioFromDims(em[@"width"], em[@"height"]);
                    twab_registerEmote(code, @"bttv", eid, roomId, animated, ratio);
                    [cacheEntries addObject:@{@"word": code, @"provider": @"bttv",
                                              @"id": eid, @"animated": @(animated),
                                              @"ratio": @(ratio)}];
                    n++;
                }
            }
        }
        if (cacheEntries.count)
            twab_saveEmotesToDisk([NSString stringWithFormat:@"%@_bttv", roomId], cacheEntries);
        twab_emoteSetsChanged();
        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] BTTV channel +%lu room=%{public}@",
               (unsigned long)n, roomId);
    }] resume];
}

static void twab_loadBTTVGlobal(void) {
    NSURL *url = [NSURL URLWithString:@"https://api.betterttv.net/3/cached/emotes/global"];
    [[twab_emoteAPISession() dataTaskWithURL:url
                              completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        if (e || !d) {
            os_log_error(OS_LOG_DEFAULT, "[TWAB-Emote] BTTV global fetch failed err=%{public}@",
                         e.localizedDescription);
            return;
        }
        id list = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if (![list isKindOfClass:NSArray.class]) return;
        NSMutableArray *cacheEntries = [NSMutableArray array];
        NSUInteger n = 0;
        for (id em in list) {
            if (![em isKindOfClass:NSDictionary.class]) continue;
            NSString *code = em[@"code"];
            NSString *eid = em[@"id"];
            NSString *imgType = em[@"imageType"];
            BOOL animated = [imgType isKindOfClass:NSString.class] &&
                            [imgType isEqualToString:@"gif"];
            if ([code isKindOfClass:NSString.class] && code.length &&
                [eid isKindOfClass:NSString.class] && eid.length) {
                CGFloat ratio = twab_ratioFromDims(em[@"width"], em[@"height"]);
                BOOL zeroWidth = twab_isBTTVOverlayCode(code);
                if (zeroWidth) twab_noteZeroWidth(@"bttv", eid);
                twab_registerEmote(code, @"bttv", eid, nil, animated, ratio);
                [cacheEntries addObject:@{@"word": code, @"provider": @"bttv",
                                          @"id": eid, @"animated": @(animated),
                                          @"ratio": @(ratio), @"zw": @(zeroWidth)}];
                n++;
            }
        }
        if (cacheEntries.count)
            twab_saveEmotesToDisk(@"__global___bttv", cacheEntries);
        twab_emoteSetsChanged();
        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] BTTV global +%lu", (unsigned long)n);
    }] resume];
}

static void twab_loadBTTVChannel(NSString *roomId) { twab_loadBTTVChannelTry(roomId, 0); }

static void twab_loadFFZSetTry(NSString *url, NSString *room, int attempt) {
    [[twab_emoteAPISession() dataTaskWithURL:[NSURL URLWithString:url]
                              completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSInteger status = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
        if (e || !d || status >= 500 || status == 429) {
            os_log_error(OS_LOG_DEFAULT, "[TWAB-Emote] FFZ fetch failed url=%{public}@ err=%{public}@ HTTP %ld",
                         url, e.localizedDescription, (long)status);
            twab_retryEmoteList(attempt, @"FFZ set", ^{ twab_loadFFZSetTry(url, room, attempt + 1); });
            return;
        }
        id j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if (![j isKindOfClass:NSDictionary.class]) return;
        id sets = j[@"sets"];
        if (![sets isKindOfClass:NSDictionary.class]) return;
        NSString *roomKey = room.length ? room : TWAB_GLOBAL_ROOM;
        NSMutableArray *cacheEntries = [NSMutableArray array];
        NSUInteger n = 0;
        for (NSString *setKey in sets) {
            id setVal = sets[setKey];
            if (![setVal isKindOfClass:NSDictionary.class]) continue;
            id arr = setVal[@"emoticons"];
            if (![arr isKindOfClass:NSArray.class]) continue;
            for (id em in arr) {
                if (![em isKindOfClass:NSDictionary.class]) continue;
                NSString *name = em[@"name"];
                NSNumber *idNum = em[@"id"];
                id animatedDict = em[@"animated"];
                BOOL animated = [animatedDict isKindOfClass:NSDictionary.class] &&
                                ((NSDictionary *)animatedDict).count > 0;
                if ([name isKindOfClass:NSString.class] && name.length &&
                    [idNum isKindOfClass:NSNumber.class]) {
                    CGFloat ratio = twab_ratioFromDims(em[@"width"], em[@"height"]);
                    twab_registerEmote(name, @"ffz", idNum.stringValue, room, animated, ratio);
                    [cacheEntries addObject:@{@"word": name, @"provider": @"ffz",
                                              @"id": idNum.stringValue, @"animated": @(animated),
                                              @"ratio": @(ratio)}];
                    n++;
                }
            }
        }
        if (cacheEntries.count)
            twab_saveEmotesToDisk([NSString stringWithFormat:@"%@_ffz", roomKey], cacheEntries);
        twab_emoteSetsChanged();
        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] FFZ +%lu %{public}@", (unsigned long)n, url);
    }] resume];
}

static void twab_loadFFZSet(NSString *url, NSString *room) { twab_loadFFZSetTry(url, room, 0); }

// Fetch global emote sets — called once at startup. Loads from disk cache
// first for instant availability, then refreshes from APIs in background.
static void twab_loadGlobalEmotes(void) {
    dispatch_barrier_async(twab_emoteQueue(), ^{
        for (NSString *prov in @[@"7tv", @"bttv", @"ffz"])
            twab_registerCachedEmotesLocked(TWAB_GLOBAL_ROOM, prov);
    });
    twab_load7TVSet(@"https://7tv.io/v3/emote-sets/global", nil);
    twab_loadBTTVGlobal();
    twab_loadFFZSet(@"https://api.frankerfacez.com/v1/set/global", nil);
}

// Fetch channel-specific emote sets for a given Twitch room id. Fully async —
// never blocks the WebSocket thread, even on the seen-room check. Touches
// the LRU and may evict the oldest channel(s) past the cap.
static void twab_loadChannelEmotes(NSString *roomId) {
    if (!roomId.length) return;
    NSString *room = [roomId copy];
    dispatch_barrier_async(twab_emoteQueue(), ^{
        NSMutableArray *lru = twab_lruRooms();
        if ([twab_loadedRooms() containsObject:room]) {
            [lru removeObject:room];
            [lru addObject:room];
            return;
        }
        [twab_loadedRooms() addObject:room];
        [lru addObject:room];
        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] loading channel room=%{public}@", room);
        for (NSString *prov in @[@"7tv", @"bttv", @"ffz"])
            twab_registerCachedEmotesLocked(room, prov);
        for (NSString *fake in twab_roomFakeIds()[room])
            if ([twab_byFakeId()[fake][@"provider"] isEqual:@"7tv"]) { [twab_7tvRooms() addObject:room]; break; }
        twab_load7TVSet([NSString stringWithFormat:@"https://7tv.io/v3/users/twitch/%@", room], room);
        twab_loadBTTVChannel(room);
        twab_loadFFZSet([NSString stringWithFormat:@"https://api.frankerfacez.com/v1/room/id/%@", room], room);
        twab_evictOldestRoomsLocked();
    });
}

// Clear every emote registry and re-fetch the global sets. Channel sets
// re-load lazily on the next ROOMSTATE/PRIVMSG for each room (twab_injectIRCEmotes
// calls twab_loadChannelEmotes on every PRIVMSG, and loadedRooms is now empty,
// so the current channel repopulates within a message or two). Non-static so
// the settings "Reload Emotes" action can call it. Safe from any thread —
// all mutation happens under the emote queue's barrier.
void twab_reloadEmotes(void) {
    dispatch_barrier_async(twab_emoteQueue(), ^{
        [twab_byWord() removeAllObjects];
        [twab_byFakeId() removeAllObjects];
        [twab_loadedRooms() removeAllObjects];
        [twab_7tvRooms() removeAllObjects];
        [twab_lruRooms() removeAllObjects];
        [twab_roomFakeIds() removeAllObjects];
        NSString *cacheDir = twab_emoteCacheDir();
        NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:cacheDir error:nil];
        for (NSString *f in files)
            [[NSFileManager defaultManager] removeItemAtPath:
                [cacheDir stringByAppendingPathComponent:f] error:nil];
        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] registry + cache cleared by user reload");
    });
    // Re-fetch globals off the barrier — twab_loadGlobalEmotes only kicks off
    // async URL tasks, and each registration takes its own barrier.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        twab_loadGlobalEmotes();
    });
}

// ─── URL redirect ───────────────────────────────────────────────────────────

// Single source of truth for the CDN URL format used by a given emote.
// Both the hot-path URL rewrite (twab_rewriteEmoteURL) and the background
// prefetcher (twab_prefetchEmoteImage) call into this so the two paths
// can't drift.
//
// Format selection: Twitch's renderer animates emotes by decoding the
// response bytes — native animated emotes are served as image/gif from
// static-cdn.jtvnw.net (verified empirically). iOS UIImage natively
// decodes animated GIF but NOT animated WebP, so animated emotes have
// to be served as GIF.
//
// 7TV: animated emotes have a .gif variant on their CDN; static emotes
// often DON'T (only .webp / .avif / .png), so blindly requesting .gif
// 404s for those. The animated flag from the API drives the extension.
//
// BTTV: /2x serves GIF for animated emotes, PNG for static. Single URL
// works for both, no need to branch.
//
// FFZ: animated emotes live at /animated/<scale>.gif; static at /<scale>
// (no extension). The flag drives the path.
static NSURL *twab_computeEmoteCDNURL(NSString *provider, NSString *realId, BOOL animated) {
    // WebP throughout: an animated emote's GIF is often 300-600 KB, its WebP
    // a fraction of that. Tweak.x converts animated WebP to GIF on arrival.
    // 2x is enough for chat (~28 pt): wide stills looked soft because RN had
    // decoded them at the square slot's size, not because of the file
    // (see the RCTImageLoader hook in Tweak.x, issue #29; 3x was tried and
    // didn't help).
    if ([provider isEqualToString:@"7tv"])
        return [NSURL URLWithString:[NSString stringWithFormat:
            @"https://cdn.7tv.app/emote/%@/2x.webp", realId]];
    if ([provider isEqualToString:@"bttv"])
        return [NSURL URLWithString:[NSString stringWithFormat:
            @"https://cdn.betterttv.net/emote/%@/2x.webp", realId]];
    if ([provider isEqualToString:@"ffz"]) {
        if (animated)
            return [NSURL URLWithString:[NSString stringWithFormat:
                @"https://cdn.frankerfacez.com/emote/%@/animated/2.webp", realId]];
        return [NSURL URLWithString:[NSString stringWithFormat:
            @"https://cdn.frankerfacez.com/emote/%@/2", realId]];
    }
    return nil;
}

// Thumbnail CDN URL — 1x for the picker (cells are 36pt; 1x is sharp enough
// and loads ~4× faster on congested CDNs like 7TV during big game launches).
static NSURL *twab_computeThumbCDNURL(NSString *provider, NSString *realId, BOOL animated) {
    // WebP even when animated: 7TV's CDN has it cached far more often (68 of
    // 120 animated emotes vs 6 of 120 for 1x.gif); a GIF miss goes back to
    // 7TV's storage, and a picker full of them stalled for up to 19 s each.
    // These thumbnails are decoded with ImageIO, which plays animated WebP.
    // Not AVIF (about half the bytes): tried 2026-12-12 on iOS 27, 5 of the
    // first 6 animated AVIFs failed to decode and the rest took ~40x longer
    // to decode than WebP; slower overall on a 2 Mbps connection.
    if ([provider isEqualToString:@"7tv"])
        return [NSURL URLWithString:[NSString stringWithFormat:
            @"https://cdn.7tv.app/emote/%@/1x.webp", realId]];
    if ([provider isEqualToString:@"bttv"])
        return [NSURL URLWithString:[NSString stringWithFormat:
            @"https://cdn.betterttv.net/emote/%@/1x", realId]];
    if ([provider isEqualToString:@"ffz"]) {
        if (animated)
            return [NSURL URLWithString:[NSString stringWithFormat:
                @"https://cdn.frankerfacez.com/emote/%@/animated/1.gif", realId]];
        return [NSURL URLWithString:[NSString stringWithFormat:
            @"https://cdn.frankerfacez.com/emote/%@/1", realId]];
    }
    return nil;
}

NSURL *twab_pickerImageURL(NSDictionary *emote) {
    NSNumber *animBox = emote[@"animated"];
    BOOL animated = [animBox isKindOfClass:NSNumber.class] && [animBox boolValue];
    return twab_computeThumbCDNURL(emote[@"provider"], emote[@"id"], animated);
}

// 7TV keeps a still frame of every animated emote, 2-3 KB against the 60-270 KB
// animated file at picker size. BTTV and FFZ have no such file: nil for them,
// and for emotes that don't move anyway.
NSURL *twab_pickerStillImageURL(NSDictionary *emote) {
    NSNumber *animBox = emote[@"animated"];
    if (!([animBox isKindOfClass:NSNumber.class] && [animBox boolValue])) return nil;
    if (![emote[@"provider"] isEqualToString:@"7tv"]) return nil;
    NSString *realId = emote[@"id"];
    if (![realId isKindOfClass:NSString.class] || !realId.length) return nil;
    return [NSURL URLWithString:[NSString stringWithFormat:
        @"https://cdn.7tv.app/emote/%@/1x_static.webp", realId]];
}

// Native screens (VOD chat replay) load emotes through sessions whose bytes
// we don't convert, and play animation with FLAnimatedImage, which only
// takes GIF: raw animated WebP showed one frame with wrong colours. They get
// the CDN's own GIF for animated emotes.
static NSURL *twab_computeNativeEmoteURL(NSString *provider, NSString *realId, BOOL animated) {
    if (!animated) return twab_computeEmoteCDNURL(provider, realId, animated);
    if ([provider isEqualToString:@"7tv"])
        return [NSURL URLWithString:[NSString stringWithFormat:@"https://cdn.7tv.app/emote/%@/2x.gif", realId]];
    if ([provider isEqualToString:@"bttv"])
        return [NSURL URLWithString:[NSString stringWithFormat:@"https://cdn.betterttv.net/emote/%@/2x", realId]];
    if ([provider isEqualToString:@"ffz"])
        return [NSURL URLWithString:[NSString stringWithFormat:@"https://cdn.frankerfacez.com/emote/%@/animated/2.gif", realId]];
    return nil;
}

// Sessions whose delegate turns animated WebP into GIF (Tweak.x hooks).
static BOOL twab_sessionConvertsEmotes(NSURLSession *session) {
    static Class rn, tk, apollo;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        rn = objc_getClass("RCTHTTPRequestHandler");
        tk = objc_getClass("_TtC9TwitchKit18TKURLSessionClient");
        apollo = objc_getClass("_TtC6Apollo16URLSessionClient");
    });
    id d = session.delegate;
    return (rn && [d isKindOfClass:rn]) || (tk && [d isKindOfClass:tk]) || (apollo && [d isKindOfClass:apollo]);
}

static NSURL *twab_rewriteEmoteURLForSession(NSURL *url, NSURLSession *session) {
    NSString *s = url.absoluteString;
    if (!s || ![s containsString:@"emoticons/v2/"]) return nil;
    NSArray<NSString *> *parts = url.pathComponents;
    if (parts.count < 4) return nil;
    NSDictionary *entry = twab_entryForFakeId(parts[3]);
    if (!entry) return nil;
    BOOL animated = [entry[@"animated"] isKindOfClass:NSNumber.class] && [entry[@"animated"] boolValue];
    BOOL converts = twab_sessionConvertsEmotes(session);
    static NSMutableSet *seen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ seen = [NSMutableSet set]; });
    NSString *cls = NSStringFromClass([session.delegate class]) ?: @"(no delegate)";
    BOOL first;
    @synchronized (seen) { first = ![seen containsObject:cls]; [seen addObject:cls]; }
    if (first)
        os_log(OS_LOG_DEFAULT, "[TWAB-EmoteNet] emotes for session delegate %{public}@: %{public}s",
               cls, converts ? "WebP (converted here)" : "provider GIF for animated");
    return converts ? twab_computeEmoteCDNURL(entry[@"provider"], entry[@"id"], animated)
                    : twab_computeNativeEmoteURL(entry[@"provider"], entry[@"id"], animated);
}

// For Tweak.x's completion-handler hook (used by native views such as the
// chat box's emote preview).
NSURL *twab_realEmoteURL(NSURL *url) {
    TWAB_PERF("realEmoteURL");
    if (![tweakDefaults boolForKey:TWABKeyEmotesEnabled]) return nil;
    // Completion-handler requests come from native screens (VOD chat
    // replay, the chat box preview): provider GIF for animated emotes.
    NSURL *real = nil;
    NSArray<NSString *> *parts = url.pathComponents;
    if ([url.absoluteString containsString:@"emoticons/v2/"] && parts.count >= 4) {
        NSDictionary *entry = twab_entryForFakeId(parts[3]);
        BOOL animated = [entry[@"animated"] isKindOfClass:NSNumber.class] && [entry[@"animated"] boolValue];
        if (entry) real = twab_computeNativeEmoteURL(entry[@"provider"], entry[@"id"], animated);
        static int logs;
        if (real && logs < 4) {
            logs++;
            twab_featureWorked(@"replay-emote-images");
            os_log(OS_LOG_DEFAULT, "[TWAB-EmoteNet] native emote request -> %{public}@", real.lastPathComponent);
        }
    }
    if (real) twab_emoteNetStart(real);
    return real;
}

// The leaf NSURLSession implementation in iOS is __NSURLSessionLocal,
// which overrides dataTaskWithRequest:. Twitch's video stack ends up
// calling this concrete class directly, so any %hook on the parent
// NSURLSession is shadowed for video traffic. Consolidating all our
// dataTaskWithRequest: logic here:
//   1. Diagnostic log (TWAB-URL, first 200 calls)
//   2. Ad-host hard block (TWAdBlockEnabled)
//   3. GQL platform spoof on request body (TWAdBlockEnabled)
//   4. 7TV/BTTV/FFZ emote URL redirect (TWEmotesEnabled)
//   5. Playlist host proxy URL rewrite (TWAdBlockEnabled + TWAdBlockProxyEnabled)
//
// Order matters: ad host block → body spoof → emote redirect → proxy route.
// The proxy route only rewrites the URL (Luminous-style); the
// session-switch fallback was removed because it crashes Twitch's video
// stack when the substituted session is foreign to __NSURLSessionLocal.
NSURLRequest *twab_fixTimeoutRequest(NSURLRequest *request);
NSURLRequest *twab_widenVideoListRequest(NSURLRequest *request);

%hook __NSURLSessionLocal
- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request {
    request = twab_markHookedGql(request);  // TWABGqlProtocol leaves it to us
    // Recursion guard: when the proxy-routing fallback below creates a
    // task on a foreign proxy-configured session, that session's
    // dataTaskWithRequest: call re-enters this hook. The guard makes the
    // recursive call return %orig immediately so the proxy session sets
    // up its task naturally and we don't re-route forever.
    NSMutableDictionary *_td = [NSThread currentThread].threadDictionary;
    if ([_td[@"twab_inProxyDispatch"] boolValue]) {
        return %orig(request);
    }

    // Block Tracking (analytics, crash reports, ad measurement).
    NSURLRequest *untracked = twab_trackingBlockedRequest(request);
    if (untracked) return %orig(untracked);
    twab_streamRewindPrefetch(request);
    twab_emoteCardOpening(request);
    twab_recoveryObserveRequest(request);  // warm VOD-recovery discovery on channel open
    twab_subVodPrefetch(request);  // kick off reconstruction early; the master
    // swap happens in Unmute.x's NSURLProtocol, which sees the engine's usher
    // fetch. Redirecting the request here instead handed the engine a media
    // playlist where it wanted a master (crash), so it was removed.

    // Targeted diagnostic only. Logging every URL through this hook
    // floods the system log past what Console.app / idevicesyslog can
    // keep up with under Twitch's request rate; the relevant
    // [TWAB-Proxy] and rewrite lines get dropped. Only log playlist /
    // segment hosts (and our own proxy host) so the signal is preserved.
    NSString *_host = request.URL.host;
    if (_host && (twab_isPlaylistHost(_host) ||
                  [_host hasSuffix:@"ttvnw.net"])) {
        twab_logRequest(@"__NSURLSessionLocal", request.URL);
    }

    BOOL adBlockOn = [tweakDefaults boolForKey:TWABKeyAdBlockEnabled];
    BOOL emotesOn = [tweakDefaults boolForKey:TWABKeyEmotesEnabled];
    request = twab_fixTimeoutRequest(request);  // Tweak.x, issue #33
    request = twab_widenVideoListRequest(request);  // Tweak.x: whole past broadcasts list
    twab_compatNoteRequest(request);  // TWABCompat.m: GQL operations per Twitch version

    if (adBlockOn && twab_isAdHost(request.URL.host)) {
        twab_featureWorked(@"ad-hosts-blocked");
        os_log(OS_LOG_DEFAULT, "[TWAB-Rewind-Ads] blocked ad host %{public}@", twab_adRequestKind(request.URL));
        return nil;
    }

    // GQL platform spoof — twab_requestDataForRequest: no-ops for non-gql hosts.
    if (adBlockOn) {
        NSData *body = request.HTTPBody;
        NSData *xformed = [body twab_requestDataForRequest:request];
        if (xformed != body) {
            if (![request isKindOfClass:NSMutableURLRequest.class]) request = request.mutableCopy;
            ((NSMutableURLRequest *)request).HTTPBody = xformed;
        }
    }

    // Your sent message (emote widths; Keep Deleted Messages).
    twab_noteSentChatRequest(request);
    // Emote URL rewrite (jtvnw.net emoticons -> 7TV/BTTV/FFZ CDNs).
    if (emotesOn) {
        NSURL *real = twab_rewriteEmoteURLForSession(request.URL, (NSURLSession *)self);
        NSURL *local = real ? twab_emoteLocalFileURL(real) : nil;
        if (local) {
            static _Atomic int localLogs;
            atomic_fetch_add(&twab_emoteDiskServes, 1);
            // Different files vs total reads shows whether RN keeps the
            // decoded image (reads ≈ files) or reads it again each time.
            static NSCountedSet *seen;
            static dispatch_once_t seenOnce;
            dispatch_once(&seenOnce, ^{ seen = [NSCountedSet new]; });
            @synchronized (seen) {
                [seen addObject:local.path];
                NSUInteger n = [seen countForObject:local.path];
                if (n == 1) atomic_fetch_add(&twab_emoteDiskUnique, 1);
                if (n > atomic_load(&twab_emoteDiskMaxReads)) atomic_store(&twab_emoteDiskMaxReads, n);
            }
            if (atomic_fetch_add(&localLogs, 1) == 0)  // once; the count is in the status header
                os_log(OS_LOG_DEFAULT, "[TWAB-EmoteNet] served from disk: %{public}@", real.path);
            if (![request isKindOfClass:NSMutableURLRequest.class]) request = request.mutableCopy;
            ((NSMutableURLRequest *)request).URL = local;
            return %orig(request);
        }
        if (real) {
            twab_emoteNetStart(real);
            if (![request isKindOfClass:NSMutableURLRequest.class]) request = request.mutableCopy;
            ((NSMutableURLRequest *)request).URL = real;
            NSURLSessionDataTask *task = %orig(request);
            twab_emoteWatch(task, real);  // Tweak.x: a stalled CDN download can't block chat
            return task;
        }
    }

    BOOL proxyEnabled = adBlockOn && [tweakDefaults boolForKey:TWABKeyAdBlockProxyEnabled];
    NSArray<NSString *> *proxyAddrs = proxyEnabled ? twab_effectiveProxyAddresses() : @[];
    BOOL isMasterPlaylist = twab_isMasterPlaylistHost(request.URL.host);
    // Through the proxy: stream tokens (and any query that hands them out),
    // Twitch's integrity check (gql.twitch.tv/integrity) and passport.twitch.tv,
    // which can tell Twitch the real country. Other API requests go direct, so
    // content settings follow the viewer.
    BOOL isGql = NO;
    NSString *apiHost = request.URL.host;
    BOOL isTwitchApi = [apiHost isEqualToString:@"gql.twitch.tv"] || [apiHost isEqualToString:@"passport.twitch.tv"];
    if (adBlockOn && isTwitchApi) {
        BOOL isIntegrity = [apiHost isEqualToString:@"passport.twitch.tv"] ||
                           [request.URL.path hasPrefix:@"/integrity"];
        BOOL isToken = [apiHost isEqualToString:@"gql.twitch.tv"] && twab_isAccessTokenRequest(request);
        // Opening a stream (the player's own token, not a feed preview): the
        // moment to leave a proxy that has become clearly slower.
        if (isToken && proxyEnabled) {
            NSData *b = request.HTTPBody;
            NSRange all = NSMakeRange(0, b.length);
            if ([b rangeOfData:[@"PlaybackAccessToken" dataUsingEncoding:NSUTF8StringEncoding] options:0 range:all].location != NSNotFound ||
                [b rangeOfData:[@"StreamAccessToken" dataUsingEncoding:NSUTF8StringEncoding] options:0 range:all].location != NSNotFound)
                twab_proxyPoolStreamOpening(twab_effectiveProxyAddresses());
        }
        isGql = isToken || isIntegrity;
        if (isIntegrity) {
            static int integrityLogs;
            if (integrityLogs++ < 10)
                os_log(OS_LOG_DEFAULT, "[TWAB-Proxy] integrity request %{public}@%{public}@: %{public}s",
                       apiHost, request.URL.path ?: @"", isGql && proxyEnabled ? "via proxy" : "direct");
        }
    }
    if ([request.URL.host isEqualToString:@"gql.twitch.tv"] && request.HTTPBody.length) {
        NSData *b = request.HTTPBody;
        BOOL mentionsToken = [b rangeOfData:[@"ccessToken" dataUsingEncoding:NSUTF8StringEncoding] options:0
                                      range:NSMakeRange(0, b.length)].location != NSNotFound;
        if (mentionsToken) {
            id j = [NSJSONSerialization JSONObjectWithData:b options:0 error:nil];
            NSMutableArray *names = [NSMutableArray array];
            for (id op in [j isKindOfClass:NSArray.class] ? j : (j ? @[j] : @[]))
                if ([op isKindOfClass:NSDictionary.class] && [op[@"operationName"] isKindOfClass:NSString.class])
                    [names addObject:op[@"operationName"]];
            static int logged;
            if (logged++ < 40)
                os_log(OS_LOG_DEFAULT, "[TWAB-Token] token request %{public}@: %{public}s",
                       names.count ? [names componentsJoinedByString:@","] : @"(no name)",
                       isGql ? (proxyEnabled ? "recognized, via proxy" : "recognized, proxy off") : "NOT recognized, sent direct");
        }
    }
    // Proxy variant playlists (.m3u8) and video-weaver hosts but NOT
    // raw .ts segment fetches — those are bulk video data that would
    // kill throughput if tunnelled through the proxy.
    BOOL isPlaylistOrWeaver = NO;
    if (!isMasterPlaylist && !isGql && twab_isPlaylistHost(request.URL.host)) {
        NSString *lastComp = request.URL.lastPathComponent;
        isPlaylistOrWeaver = [lastComp hasSuffix:@".m3u8"] ||
            [request.URL.host containsString:@"video-weaver"];
    }

    // The video player's own calls home: its stats report and the service it
    // contacts right before playback. Both reach Twitch from the real address
    // otherwise (t7 host log, 2026-12-14).
    BOOL isPlayerMeta = NO;
    if (adBlockOn) {
        NSString *h = request.URL.host.lowercaseString;
        isPlayerMeta = [h isEqualToString:@"player.stats.live-video.net"] ||
                       [h isEqualToString:@"global.poe.live-video.net"];
        if (isPlayerMeta && proxyEnabled) {
            static int metaLogs;
            if (metaLogs++ < 6)
                os_log(OS_LOG_DEFAULT, "[TWAB-Proxy] player request %{public}@ %{public}@: via proxy", h,
                       request.HTTPMethod ?: @"GET");
        }
    }
    isGql = isGql || isPlayerMeta;
    // Route ad-related requests through the proxy.
    if (isMasterPlaylist && adBlockOn && !(proxyAddrs.count && !twab_isExternalPlayback())) {
        NSString *what = request.URL.lastPathComponent;
        const char *why = !proxyEnabled ? "proxy off" : !proxyAddrs.count ? "no server up" : "external playback";
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            os_log(OS_LOG_DEFAULT, "[TWAB-Pool] %{public}@ master went direct: %{public}s", what, why);
        });
    }
    if ((isMasterPlaylist || isGql || isPlaylistOrWeaver) && proxyAddrs.count && !twab_isExternalPlayback()) {
        if (isMasterPlaylist) {
            os_log(OS_LOG_DEFAULT,
                "[TWAB-URL] master playlist seen host=%{public}@ proxyEnabled=%d proxies=%lu",
                request.URL.host, proxyEnabled, (unsigned long)proxyAddrs.count);
            twab_logPlaylistToken(request.URL);
        }

        if (isMasterPlaylist && twab_userIsAdExempt(request.URL.query)) {
            os_log(OS_LOG_DEFAULT,
                "[TWAB-URL] subscriber/turbo detected — skipping proxy host=%{public}@",
                request.URL.host);
            NSString *what = request.URL.lastPathComponent;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                os_log(OS_LOG_DEFAULT, "[TWAB-Pool] %{public}@ master went direct: subscriber or Turbo", what);
            });
        } else if (isMasterPlaylist && twab_channelIsWhitelisted(request.URL)) {
            os_log(OS_LOG_DEFAULT,
                "[TWAB-URL] whitelisted channel — skipping proxy path=%{public}@",
                request.URL.path);
            NSString *what = request.URL.lastPathComponent;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                os_log(OS_LOG_DEFAULT, "[TWAB-Pool] %{public}@ master went direct: channel on the skip list", what);
            });
        } else {
            // Try Luminous URL rewrite (master playlist only).
            BOOL rewrote = NO;
            if (isMasterPlaylist) {
                for (NSString *proxyAddr in proxyAddrs) {
                    NSURL *proxyURL = twab_normalizedProxyURL(proxyAddr);
                    if (!proxyURL) continue;
                    NSURL *rewritten = [request.URL twab_URLWithProxyURL:proxyURL];
                    if (![rewritten isEqual:request.URL]) {
                        os_log(OS_LOG_DEFAULT,
                            "[TWAB-URL] V2-rewrote master playlist via proxy (%{public}@:%{public}@)",
                            @"host hidden", proxyURL.port ?: @0);
                        if (![request isKindOfClass:NSMutableURLRequest.class]) request = request.mutableCopy;
                        ((NSMutableURLRequest *)request).URL = rewritten;
                        NSString *auth = twab_basicAuthHeader(proxyURL);
                        if (auth) [(NSMutableURLRequest *)request setValue:auth forHTTPHeaderField:@"Authorization"];
                        rewrote = YES;
                        break;
                    }
                }
            }

            if (!rewrote) {
                // HTTP CONNECT proxy fallback — used for both master
                // playlist (when not Luminous) and GQL requests.
                // The pool picks among the configured proxies (spread by
                // speed, sticky, steps around ones that fail).
                NSMutableArray<NSString *> *validAddrs = [NSMutableArray array];
                for (NSString *a in proxyAddrs) {
                    if (twab_normalizedProxyURL(a)) [validAddrs addObject:a];
                }
                NSString *connectAddr = twab_proxyPoolPick(validAddrs);
                if (connectAddr) {
                    static char sharedProxySessionKey, sharedProxyAddressKey;
                    NSURLSession *proxySession = nil;
                    @synchronized (self) {
                        NSString *sessionAddress = objc_getAssociatedObject(self, &sharedProxyAddressKey);
                        proxySession = [sessionAddress isEqualToString:connectAddr]
                            ? objc_getAssociatedObject(self, &sharedProxySessionKey) : nil;
                        if (!proxySession) {
                            // Switching proxy: let the old session finish its
                            // tasks, then free it.
                            [(NSURLSession *)objc_getAssociatedObject(self, &sharedProxySessionKey)
                                finishTasksAndInvalidate];
                            proxySession = [(NSURLSession *)self twab_proxySessionWithAddress:connectAddr];
                            objc_setAssociatedObject(self, &sharedProxySessionKey, proxySession,
                                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                            objc_setAssociatedObject(self, &sharedProxyAddressKey, connectAddr,
                                                     OBJC_ASSOCIATION_COPY_NONATOMIC);
                        }
                    }
                    if (proxySession) {
                        if (isMasterPlaylist && request.URL.query.length) {
                            NSURLComponents *uc = [NSURLComponents componentsWithURL:request.URL resolvingAgainstBaseURL:NO];
                            NSMutableArray *qi = [uc.queryItems mutableCopy];
                            NSUInteger before = qi.count;
                            [qi filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSURLQueryItem *item, NSDictionary *b) {
                                return ![item.name isEqualToString:@"play_session_id"];
                            }]];
                            if (qi.count < before) {
                                uc.queryItems = qi.count ? qi : nil;
                                if (![request isKindOfClass:NSMutableURLRequest.class]) request = request.mutableCopy;
                                ((NSMutableURLRequest *)request).URL = uc.URL;
                                os_log(OS_LOG_DEFAULT, "[TWAB-URL] stripped play_session_id from CONNECT path");
                            }
                        }
                        _td[@"twab_inProxyDispatch"] = @YES;
                        NSURLSessionDataTask *task = [proxySession dataTaskWithRequest:request];
                        _td[@"twab_inProxyDispatch"] = nil;
                        if (task) {
                            static char proxySessionKey;
                            objc_setAssociatedObject(task, &proxySessionKey, proxySession,
                                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                            twab_featureWorked(@"ad-proxy");
                            twab_logRequest(isGql ? @"routed GQL via proxy" : @"routed via proxy", request.URL);
                            if (isMasterPlaylist) {
                                // Which server this stream went through (the pick only
                                // logs when it changes).
                                NSUInteger i = [twab_effectiveProxyAddresses() indexOfObject:connectAddr];
                                NSArray<NSString *> *names = [tweakDefaults boolForKey:TWABKeyAdBlockCustomProxyEnabled] ? nil : twab_defaultProxyNames();
                                NSString *via = i < names.count ? names[i] : (i != NSNotFound ? [NSString stringWithFormat:@"custom #%lu", (unsigned long)i + 1] : @"?");
                                os_log(OS_LOG_DEFAULT, "[TWAB-Pool] master playlist via %{public}@", via);
                                // Opening a stream is the log's busiest moment and lines
                                // get dropped; say it again once things settle.
                                NSString *what = request.URL.lastPathComponent;
                                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                                    os_log(OS_LOG_DEFAULT, "[TWAB-Pool] %{public}@ master went via %{public}@", what, via);
                                });
                            }
                            // The player's own stats/poe calls need the stand-in too:
                            // handed the proxy task, the player can't find it when the
                            // data arrives and crashes (sub-only VOD, 32.5 t2, 2026-12-16).
                            if ((isMasterPlaylist || isPlaylistOrWeaver || isPlayerMeta) &&
                                [NSStringFromClass([((NSURLSession *)self).delegate class]) isEqualToString:@"IVSPlayerURLSessionDelegate"])
                                return twab_playerTaskForProxiedTask(task);
                            return task;
                        }
                    }
                }
                twab_logRequest(isGql ? @"NOT routed (GQL)" : @"NOT routed", request.URL);
            }
        }
    }

    return %orig(request);
}
%end

// ─── IRC tag injection ──────────────────────────────────────────────────────
//
// IRC tagged-PRIVMSG format:
//   @badges=...;emotes=305288392:0-7;room-id=12345;... :nick!... PRIVMSG #ch :hi PogChamp
//
// emotes= value format: emoteId:start-end[,start-end][/emoteId:start-end[...]]
// Twitch indexes positions in Unicode code points, not UTF-16 units.

// Extract a tag value from the leading "@key=value;key=value;..." section.
// Returns nil if not found.
static NSString *twab_extractTag(NSString *tagsPart, NSString *key) {
    NSString *needle = [key stringByAppendingString:@"="];
    // Whole tag names only: a reply carries reply-parent-user-id= ahead of
    // user-id=, which gave the person replying the other one's paint.
    NSRange r = [tagsPart rangeOfString:needle options:NSLiteralSearch];
    while (r.location != NSNotFound && r.location > 0) {
        unichar before = [tagsPart characterAtIndex:r.location - 1];
        if (before == ';' || before == '@') break;
        NSUInteger next = NSMaxRange(r);
        r = [tagsPart rangeOfString:needle options:NSLiteralSearch range:NSMakeRange(next, tagsPart.length - next)];
    }
    if (r.location == NSNotFound) return nil;
    NSUInteger start = r.location + r.length;
    NSRange semi = [tagsPart rangeOfString:@";"
                                  options:NSLiteralSearch
                                    range:NSMakeRange(start, tagsPart.length - start)];
    NSUInteger end = (semi.location == NSNotFound) ? tagsPart.length : semi.location;
    return [tagsPart substringWithRange:NSMakeRange(start, end - start)];
}

// Count Unicode code points over a range: Twitch's emote positions (IRC
// emotes= tag, VOD replay fragment offsets) are in code points. NSString is
// UTF-16, so a surrogate pair is one position, while ZWJ, skin-tone and
// variation-selector parts of an emoji each count separately. Counting whole
// visible characters instead put every emote after a compound emoji (family,
// flag, ❤️) a few positions early, so the wrong text was replaced
// (from dragonplus8's fork, 7163da0).
static NSUInteger twab_charCount(NSString *s, NSRange range) {
    NSUInteger end = NSMaxRange(range);
    if (end > s.length || end < range.location) return 0;
    NSUInteger n = 0;
    for (NSUInteger i = range.location; i < end; i++, n++) {
        unichar c = [s characterAtIndex:i];
        if (CFStringIsSurrogateHighCharacter(c) && i + 1 < end &&
            CFStringIsSurrogateLowCharacter([s characterAtIndex:i + 1])) i++;
    }
    return n;
}

// Code-point ranges Twitch already marked as its own emotes in an emotes= tag
// value ("id:0-4,6-10/id2:12-15"). Words inside them are left to Twitch, as
// the 7TV extension does (a message's own Twitch emotes outrank every
// provider). Malformed parts are skipped.
static NSArray<NSValue *> *twab_nativeEmoteRanges(NSString *value) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *emote in [value componentsSeparatedByString:@"/"]) {
        NSRange colon = [emote rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        for (NSString *pos in [[emote substringFromIndex:NSMaxRange(colon)] componentsSeparatedByString:@","]) {
            NSArray *ends = [pos componentsSeparatedByString:@"-"];
            if (ends.count != 2) continue;
            NSInteger a = [ends[0] integerValue], b = [ends[1] integerValue];
            if (a < 0 || b < a) continue;
            [out addObject:[NSValue valueWithRange:NSMakeRange((NSUInteger)a, (NSUInteger)(b - a + 1))]];
        }
    }
    return out;
}

// Observe non-PRIVMSG lines (ROOMSTATE etc.) for room-id so we can preload
// channel emotes before any chat message arrives.
static NSString *twab_myDisplayName;  // from USERSTATE / GLOBALUSERSTATE

static void twab_observeIRCLine(NSString *line) {
    if (![line hasPrefix:@"@"]) return;
    if ([line containsString:@" USERSTATE #"] || [line containsString:@" GLOBALUSERSTATE"]) {
        NSRange te = [line rangeOfString:@" :"];
        NSString *name = te.location != NSNotFound
            ? twab_extractTag([line substringToIndex:te.location], @"display-name") : nil;
        if (name.length) twab_myDisplayName = [name copy];
        return;
    }
    if (![line containsString:@" ROOMSTATE #"]) return;
    NSRange tagsEnd = [line rangeOfString:@" :"];
    if (tagsEnd.location == NSNotFound) return;
    NSString *tagsPart = [line substringToIndex:tagsEnd.location];
    NSString *roomId = twab_extractTag(tagsPart, @"room-id");
    if (!roomId.length) return;
    NSString *room = [roomId copy];
    dispatch_barrier_async(twab_emoteQueue(), ^{ twab_currentRoom = room; });
    twab_loadChannelEmotes(room);
}

// Shift Twitch's own emote ranges ("id:s-e,s-e/id:s-e") to account for
// marker text inserted at the given original code-point positions.
static NSString *twab_shiftEmoteRanges(NSString *value, NSArray<NSArray<NSNumber *> *> *inserts) {
    NSMutableArray *outGroups = [NSMutableArray array];
    for (NSString *group in [value componentsSeparatedByString:@"/"]) {
        NSRange colon = [group rangeOfString:@":"];
        if (colon.location == NSNotFound) { [outGroups addObject:group]; continue; }
        NSString *eid = [group substringToIndex:colon.location];
        NSMutableArray *ranges = [NSMutableArray array];
        for (NSString *r in [[group substringFromIndex:colon.location + 1] componentsSeparatedByString:@","]) {
            NSArray *se = [r componentsSeparatedByString:@"-"];
            if (se.count != 2) { [ranges addObject:r]; continue; }
            NSInteger st = [se[0] integerValue], en = [se[1] integerValue], d = 0;
            for (NSArray<NSNumber *> *ins in inserts)
                if (ins[0].integerValue <= st) d += ins[1].integerValue;
            [ranges addObject:[NSString stringWithFormat:@"%ld-%ld", (long)(st + d), (long)(en + d)]];
        }
        [outGroups addObject:[NSString stringWithFormat:@"%@:%@", eid, [ranges componentsJoinedByString:@","]]];
    }
    return [outGroups componentsJoinedByString:@"/"];
}

extern void twab_cosmeticsNoteChatter(NSString *displayName, NSString *userId);  // TWABCosmetics.m

static NSString *twab_injectIRCEmotes(NSString *line) {
    if (![line hasPrefix:@"@"]) return nil;
    NSRange privmsg = [line rangeOfString:@" PRIVMSG #" options:NSLiteralSearch];
    if (privmsg.location == NSNotFound) return nil;

    NSRange textSep = [line rangeOfString:@" :"
                                  options:NSLiteralSearch
                                    range:NSMakeRange(privmsg.location,
                                                       line.length - privmsg.location)];
    if (textSep.location == NSNotFound) return nil;
    NSUInteger textStart = textSep.location + 2;
    if (textStart >= line.length) return nil;
    NSString *text = [line substringFromIndex:textStart];

    NSRange tagsEnd = [line rangeOfString:@" :" options:NSLiteralSearch];
    if (tagsEnd.location == NSNotFound) return nil;
    NSString *tagsPart = [line substringToIndex:tagsEnd.location];

    twab_cosmeticsNoteChatter(twab_extractTag(tagsPart, @"display-name"), twab_extractTag(tagsPart, @"user-id"));

    // Kick off channel emote load on first sight of a new room-id.
    NSString *roomId = twab_extractTag(tagsPart, @"room-id");
    if (roomId.length) twab_loadChannelEmotes(roomId);
    if (roomId.length) {
        __block NSUInteger roomCount = 0;
        dispatch_sync(twab_emoteQueue(), ^{ roomCount = twab_roomFakeIds()[roomId].count; });
        static CFAbsoluteTime lastWarn;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (!roomCount && now - lastWarn > 2) {
            lastWarn = now;
            os_log(OS_LOG_DEFAULT, "[TWAB-EmoteMsg] message arrived before this channel's emotes were loaded room=%{public}@", roomId);
        }
    }

    // Scan words for matches. Positions are code-point-based, so we track a
    // grapheme-cluster cursor separately from any UTF-16 indexing.
    // Room-aware: channel emotes first, then globals.
    // Wide emotes also get an invisible marker inserted before the word (see
    // twab_markWideEmotes); later emote positions shift by its length.
    NSMutableArray<NSString *> *newEntries = [NSMutableArray array];
    NSMutableArray<NSString *> *outWords = [NSMutableArray array];
    NSMutableArray<NSArray<NSNumber *> *> *inserts = [NSMutableArray array];  // [origPos, len]
    NSArray<NSString *> *words = [text componentsSeparatedByString:@" "];
    NSArray<NSValue *> *native = twab_nativeEmoteRanges(twab_extractTag(tagsPart, @"emotes") ?: @"");
    NSUInteger codePos = 0, shift = 0;
    BOOL prevWasEmote = NO;
    for (NSString *word in words) {
        NSUInteger wordLen = twab_charCount(word, NSMakeRange(0, word.length));
        NSString *fakeId = wordLen ? twab_fakeIdForWord_inRoom(word, roomId) : nil;
        BOOL isNative = NO;
        for (NSValue *r in native)
            if (wordLen && NSIntersectionRange(r.rangeValue, NSMakeRange(codePos, wordLen)).length) isNative = YES;
        if (isNative) fakeId = nil;
        // Zero-width emote right after another emote: the space between
        // them becomes U+2063 U+2062 (one character longer), so the text
        // layout gives it no room and it's drawn over the emote before it.
        if (fakeId && prevWasEmote && outWords.count && twab_isZeroWidthEmoteId(fakeId)) {
            NSString *joined = [NSString stringWithFormat:@"%@%C%C%@", outWords.lastObject,
                                (unichar)0x2063, (unichar)0x2062, word];
            [outWords replaceObjectAtIndex:outWords.count - 1 withObject:joined];
            [inserts addObject:@[@(codePos), @1]];
            shift += 1;
            NSUInteger start = codePos + shift;
            [newEntries addObject:[NSString stringWithFormat:@"%@:%lu-%lu",
                                   fakeId, (unsigned long)start,
                                   (unsigned long)(start + wordLen - 1)]];
            static int zwLogs;
            if (zwLogs < 4) {
                zwLogs++;
                twab_featureWorked(@"combined-emotes-chat");
                os_log(OS_LOG_DEFAULT, "[TWAB-Emote] zero-width %{public}@ joined to the emote before it (chat)", fakeId);
            }
            codePos += wordLen + 1;
            continue;
        }
        prevWasEmote = fakeId != nil || isNative;
        NSString *outWord = word;
        if (fakeId) {
            CGFloat q = twab_wideRatioForEmoteId(fakeId);
            if (q > 0) {
                NSUInteger n = (NSUInteger)lround(q * 4.0);
                NSMutableString *mark = [NSMutableString stringWithString:[NSString stringWithFormat:@"%C", (unichar)0x2063]];
                for (NSUInteger k = 0; k < n; k++) [mark appendString:[NSString stringWithFormat:@"%C", (unichar)0x2064]];
                outWord = [mark stringByAppendingString:word];
                [inserts addObject:@[@(codePos), @(n + 1)]];
                shift += n + 1;
            }
            NSUInteger start = codePos + shift;
            [newEntries addObject:[NSString stringWithFormat:@"%@:%lu-%lu",
                                   fakeId, (unsigned long)start,
                                   (unsigned long)(start + wordLen - 1)]];
        }
        [outWords addObject:outWord];
        codePos += wordLen + 1;  // +1 for the space separator
    }
    if (newEntries.count == 0) return nil;

    // Append our entries to the existing emotes= value (or add the tag if missing).
    NSString *combined = [newEntries componentsJoinedByString:@"/"];
    NSString *newTags;
    NSRange emotesTag = [tagsPart rangeOfString:@"emotes=" options:NSLiteralSearch];
    if (emotesTag.location == NSNotFound) {
        newTags = [tagsPart stringByAppendingFormat:@";emotes=%@", combined];
    } else {
        NSUInteger valStart = emotesTag.location + emotesTag.length;
        NSRange semicolon = [tagsPart rangeOfString:@";"
                                            options:NSLiteralSearch
                                              range:NSMakeRange(valStart,
                                                                 tagsPart.length - valStart)];
        NSUInteger valEnd = (semicolon.location == NSNotFound) ? tagsPart.length
                                                                : semicolon.location;
        NSString *existing = [tagsPart substringWithRange:NSMakeRange(valStart,
                                                                      valEnd - valStart)];
        if (inserts.count && existing.length) existing = twab_shiftEmoteRanges(existing, inserts);
        NSString *newVal = existing.length
            ? [existing stringByAppendingFormat:@"/%@", combined]
            : combined;
        newTags = [NSString stringWithFormat:@"%@emotes=%@%@",
                   [tagsPart substringToIndex:emotesTag.location],
                   newVal,
                   [tagsPart substringFromIndex:valEnd]];
    }

    if (inserts.count) {
        NSString *prefix = [line substringWithRange:NSMakeRange(tagsEnd.location,
                                                                textStart - tagsEnd.location)];
        return [NSString stringWithFormat:@"%@%@%@", newTags, prefix,
                [outWords componentsJoinedByString:@" "]];
    }
    return [newTags stringByAppendingString:[line substringFromIndex:tagsEnd.location]];
}

// Chat history: the messages shown when chat opens come from the ChatHistory
// GraphQL query (recentChatMessages), already split into fragments, not over
// the chat connection, so twab_injectIRCEmotes never sees them and 7TV/BTTV/
// FFZ words stayed text. Split each plain-text fragment around those words
// into Emote fragments, with the same invisible wide/zero-width markers the
// live path puts in the text. Returns YES if anything changed.
static NSMutableDictionary *twab_historyEmoteFragment(NSString *word, NSString *fakeId) {
    return [@{@"text": word,
              @"content": [@{@"__typename": @"Emote", @"emoteID": fakeId, @"setID": @"0", @"token": word} mutableCopy]} mutableCopy];
}

BOOL twab_injectHistoryEmotes(id data) {
    if (![tweakDefaults boolForKey:TWABKeyEmotesEnabled]) return NO;
    NSDictionary *channel = [data isKindOfClass:NSDictionary.class] ? data[@"channel"] : nil;
    NSString *roomId = [channel isKindOfClass:NSDictionary.class] && [channel[@"id"] isKindOfClass:NSString.class] ? channel[@"id"] : nil;
    NSArray *msgs = [channel isKindOfClass:NSDictionary.class] ? channel[@"recentChatMessages"] : nil;
    if (!roomId.length || ![msgs isKindOfClass:NSArray.class] || !msgs.count) return NO;
    // History arrives as chat opens, often before the channel's emotes: start
    // the load and give it up to 2 s (the disk cache answers in milliseconds).
    twab_loadChannelEmotes(roomId);
    __block NSUInteger roomCount = 0;
    for (int k = 0; k < 20; k++) {
        dispatch_sync(twab_emoteQueue(), ^{ roomCount = twab_roomFakeIds()[roomId].count; });
        if (roomCount) break;
        [NSThread sleepForTimeInterval:0.1];
    }
    NSUInteger added = 0, edited = 0;
    for (id m in msgs) {
        if (![m isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *sender = [m[@"sender"] isKindOfClass:NSDictionary.class] ? m[@"sender"] : nil;
        if ([sender[@"displayName"] isKindOfClass:NSString.class] && [sender[@"id"] isKindOfClass:NSString.class])
            twab_cosmeticsNoteChatter(sender[@"displayName"], sender[@"id"]);
        NSMutableDictionary *content = [m[@"content"] isKindOfClass:NSMutableDictionary.class] ? m[@"content"] : nil;
        NSArray *frags = [content[@"fragments"] isKindOfClass:NSArray.class] ? content[@"fragments"] : nil;
        if (!frags.count) continue;
        NSMutableArray *out = [NSMutableArray arrayWithCapacity:frags.count];
        BOOL changed = NO;
        BOOL prevWasEmote = NO;
        for (id f in frags) {
            NSString *text = [f isKindOfClass:NSDictionary.class] && [f[@"text"] isKindOfClass:NSString.class] ? f[@"text"] : nil;
            id c = [f isKindOfClass:NSDictionary.class] ? f[@"content"] : nil;
            BOOL plain = text.length && (!c || [c isKindOfClass:NSNull.class]);
            if (!plain) {
                [out addObject:f];
                prevWasEmote = [c isKindOfClass:NSDictionary.class] && [c[@"__typename"] isEqual:@"Emote"];
                continue;
            }
            NSArray<NSString *> *words = [text componentsSeparatedByString:@" "];
            NSMutableString *pending = [NSMutableString string];  // text not yet flushed
            BOOL any = NO;
            for (NSUInteger i = 0; i < words.count; i++) {
                NSString *w = words[i];
                NSString *fakeId = w.length ? twab_fakeIdForWord_inRoom(w, roomId) : nil;
                if (!fakeId) {
                    if (i) [pending appendString:@" "];
                    [pending appendString:w];
                    if (w.length) prevWasEmote = NO;
                    continue;
                }
                any = YES;
                added++;
                if (i) {
                    // Zero-width right after an emote: the space between them
                    // becomes U+2063 U+2062 (no room in the layout).
                    if (prevWasEmote && !pending.length && twab_isZeroWidthEmoteId(fakeId))
                        [pending appendFormat:@"%C%C", (unichar)0x2063, (unichar)0x2062];
                    else
                        [pending appendString:@" "];
                }
                CGFloat q = twab_wideRatioForEmoteId(fakeId);
                if (q > 0 && !twab_isZeroWidthEmoteId(fakeId)) {
                    [pending appendFormat:@"%C", (unichar)0x2063];
                    for (NSUInteger k = 0, n = (NSUInteger)lround(q * 4.0); k < n; k++) [pending appendFormat:@"%C", (unichar)0x2064];
                }
                if (pending.length) [out addObject:[@{@"text": [pending copy], @"content": NSNull.null} mutableCopy]];
                [pending setString:@""];
                [out addObject:twab_historyEmoteFragment(w, fakeId)];
                prevWasEmote = YES;
            }
            if (!any) { [out addObject:f]; continue; }
            changed = YES;
            if (pending.length) [out addObject:[@{@"text": [pending copy], @"content": NSNull.null} mutableCopy]];
        }
        if (changed) { content[@"fragments"] = out; edited++; }
    }
    if (edited) {
        twab_featureWorked(@"emotes-in-chat-history");
        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] chat history: %lu emotes added to %lu of %lu messages room=%{public}@",
               (unsigned long)added, (unsigned long)edited, (unsigned long)msgs.count, roomId);
    } else {
        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] chat history: no 7TV/BTTV/FFZ words in %lu messages room=%{public}@ (%lu emotes known)",
               (unsigned long)msgs.count, roomId, (unsigned long)roomCount);
    }
    return edited > 0;
}

// Wrap the completion handler to rewrite each received text frame.
//
// The same WebSocket task can have its `receiveMessageWithCompletionHandler:`
// reached through either the public class or the private subclass. Without
// the associated-object marker, we'd double-wrap the handler whenever both
// hook sites fire for the same call, processing the message twice.
typedef void (^twab_recvHandler)(NSURLSessionWebSocketMessage *, NSError *);

static char twab_handlerWrappedKey;

// ─── Keep Deleted Messages ───────────────────────────────────────────────────
// A moderator deleting a message arrives as CLEARMSG (target-msg-id); a
// timeout / ban as CLEARCHAT with a target user (ban-duration present for
// timeouts); a full chat clear as CLEARCHAT with no user. With the setting
// on, these never reach Twitch's chat — so nothing gets removed — and a
// NOTICE system line saying what happened takes their place.
// Returns the NOTICE line replacing a moderation command, @"" if Twitch shows
// it on the messages themselves (moderators, TWABDeleted.m), or nil if `line`
// isn't one.
static NSString *twab_moderationNotice(NSString *line) {
    NSString *tags = @"", *rest = line;
    if ([line hasPrefix:@"@"]) {
        NSRange sp = [line rangeOfString:@" "];
        if (sp.location == NSNotFound) return nil;
        tags = [line substringWithRange:NSMakeRange(1, sp.location - 1)];
        rest = [line substringFromIndex:sp.location + 1];
    }
    BOOL isMsg = [rest rangeOfString:@" CLEARMSG #"].location != NSNotFound;
    BOOL isChat = !isMsg && [rest rangeOfString:@" CLEARCHAT #"].location != NSNotFound;
    if (!isMsg && !isChat) return nil;

    NSString *cmd = isMsg ? @" CLEARMSG #" : @" CLEARCHAT #";
    NSString *afterCmd = [rest substringFromIndex:NSMaxRange([rest rangeOfString:cmd])];
    NSRange colon = [afterCmd rangeOfString:@" :"];
    NSString *channel = colon.location == NSNotFound ? afterCmd : [afterCmd substringToIndex:colon.location];
    NSString *trailing = colon.location == NSNotFound ? nil : [afterCmd substringFromIndex:NSMaxRange(colon)];
    channel = [channel stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (!channel.length) return nil;

    // Worded like Twitch's own chat notices (Twitch 32.2).
    NSString *text;
    if (isMsg) {
        NSString *login = twab_extractTag(tags, @"login") ?: @"someone";
        NSString *msg = trailing ?: @"";
        if (msg.length > 80) msg = [[msg substringToIndex:80] stringByAppendingString:@"…"];
        text = msg.length ? [NSString stringWithFormat:@"%@'s message was deleted by a moderator: \u201C%@\u201D", login, msg]
                          : [NSString stringWithFormat:@"%@'s message was deleted by a moderator.", login];
    } else if (trailing.length) {
        NSString *dur = twab_extractTag(tags, @"ban-duration");
        NSInteger secs = dur.integerValue;
        text = dur.length ? [NSString stringWithFormat:@"%@ has been timed out for %ld second%@.", trailing,
                                (long)secs, secs == 1 ? @"" : @"s"]
                          : [NSString stringWithFormat:@"%@ is now banned from this channel.", trailing];
    } else {
        text = @"Chat was cleared by a moderator.";
    }
    // Red highlight behind what was deleted (TWABDeleted.m).
    extern BOOL twab_deletedNote(NSString *msgId, NSString *login, NSString *text, NSString *room, NSString *channel);
    NSString *room = twab_extractTag(tags, @"room-id");
    BOOL shown = NO;
    if (isMsg) shown = twab_deletedNote(twab_extractTag(tags, @"target-msg-id"), twab_extractTag(tags, @"login"), trailing, room, channel);
    else if (trailing.length) shown = twab_deletedNote(nil, trailing, nil, room, channel);
    // Kind only: the notice holds other people's names and messages.
    twab_featureWorked(@"keep-deleted");
    os_log(OS_LOG_DEFAULT, "[TWAB-Deleted] kept messages: %{public}s%{public}s",
           isMsg ? "one message deleted" : trailing.length ? "user timed out or banned" : "chat cleared",
           shown ? " (no note: Twitch shows it to moderators)" : "");
    if (shown) return @"";
    // A plain system line, like Twitch's own moderation notices.
    return [NSString stringWithFormat:@"@msg-id=twab_moderation :tmi.twitch.tv NOTICE #%@ :%@", channel, text];
}

// Bonus Round's live updates (promo-train-events-v1): {"type": progress /
// level_up / campaign_update, "data": {"sequence_id", "progress": {"level",
// "goal", ..}, "opted_out"}}. The topic's name isn't in the frame, so match
// the shape (issue #39).
static BOOL twab_isPromoTrainEvent(NSString *pubsub) {
    if ([pubsub rangeOfString:@"\"progress\""].location == NSNotFound &&
        [pubsub rangeOfString:@"\"level_up\""].location == NSNotFound &&
        [pubsub rangeOfString:@"\"campaign_update\""].location == NSNotFound) return NO;
    NSDictionary *event = [NSJSONSerialization JSONObjectWithData:[pubsub dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if (![event isKindOfClass:NSDictionary.class]) return NO;
    NSString *type = event[@"type"];
    NSDictionary *d = event[@"data"];
    if (![type isKindOfClass:NSString.class] || ![d isKindOfClass:NSDictionary.class]) return NO;
    if (![@[@"progress", @"level_up", @"campaign_update"] containsObject:type]) return NO;
    if (!d[@"sequence_id"] && !d[@"sequenceId"]) return NO;
    NSDictionary *progress = d[@"progress"];
    if ([progress isKindOfClass:NSDictionary.class]) return progress[@"level"] && progress[@"goal"];
    return [type isEqualToString:@"campaign_update"] && (d[@"opted_out"] || d[@"optedOut"]);
}

// Filter Hermes PubSub notification frames that deliver community highlight
// data (predictions, polls, hype trains) via WebSocket. Returns a replacement
// frame to suppress the notification, or nil to pass the original through.
extern BOOL twab_bannedChatModeration(NSString *pubsub);  // BannedChat.x
static NSString *twab_filterHermesNotification(NSString *frame) {
    TWAB_PERF("filterHermesNotification");
    if (!frame.length || [frame characterAtIndex:0] != '{') return nil;
    if ([frame containsString:@"\"twab-grant-"]) return nil;  // ours, not Twitch's
    if ([frame containsString:@"user_moderation_action"]) {
        NSDictionary *j = [NSJSONSerialization JSONObjectWithData:[frame dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        NSDictionary *n = [j isKindOfClass:NSDictionary.class] ? j[@"notification"] : nil;
        NSString *payload = [n isKindOfClass:NSDictionary.class] ? n[@"pubsub"] : nil;
        if ([payload isKindOfClass:NSString.class] && twab_bannedChatModeration(payload)) return @"{\"type\":\"keepalive\"}";
    }
    BOOL highlights = [tweakDefaults boolForKey:TWABKeyHideCommunityHighlights];
    BOOL leaderboard = [tweakDefaults boolForKey:TWABKeyHideLeaderboard];
    if (!highlights && !leaderboard) return nil;

    NSRange notifRange = [frame rangeOfString:@"\"notification\""];
    if (notifRange.location == NSNotFound) return nil;
    NSRange pubsubRange = [frame rangeOfString:@"\"pubsub\""];
    if (pubsubRange.location == NSNotFound) return nil;

    NSData *data = [frame dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return nil;
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![json isKindOfClass:NSDictionary.class]) return nil;

    NSDictionary *notif = json[@"notification"];
    if (![notif isKindOfClass:NSDictionary.class]) return nil;
    if (![@"pubsub" isEqualToString:notif[@"type"]]) return nil;

    NSString *pubsub = notif[@"pubsub"];
    if (![pubsub isKindOfClass:NSString.class] || !pubsub.length) return nil;

    // Hide Leaderboard: live leaderboard updates (leaderboard-events-v1, e.g.
    // after a gift batch) refill the strip we emptied, and its hidden contents
    // leave a blank bar. Payload: {"type":..,"identifier":{"domain":..},"top":..}.
    if (leaderboard &&
        [pubsub rangeOfString:@"\"identifier\""].location != NSNotFound &&
        [pubsub rangeOfString:@"\"domain\""].location != NSNotFound &&
        [pubsub rangeOfString:@"\"top\""].location != NSNotFound) {
        static int logs;
        if (logs++ < 6) os_log(OS_LOG_DEFAULT, "[TWAB-Hide] dropped leaderboard WS update (%lu chars)",
                               (unsigned long)pubsub.length);
        return @"{\"type\":\"keepalive\"}";
    }
    if (!highlights) return nil;

    // Hide Sub Goal: creator-goals-events-v1 (goal_created / _updated /
    // _achieved / _finished). A gift batch moves the sub goal, the update
    // brings CreatorGoalBanner back, and removing its views left a blank bar
    // the banner's size (issue #29).
    if ([tweakDefaults boolForKey:TWABKeyHideSubGoal]) {
        for (NSString *t in @[@"\"goal_created\"", @"\"goal_updated\"", @"\"goal_achieved\"", @"\"goal_finished\""]) {
            if ([pubsub rangeOfString:t].location == NSNotFound) continue;
            static int logs;
            if (logs++ < 6) os_log(OS_LOG_DEFAULT, "[TWAB-Hide] dropped goal WS update %{public}@", t);
            return @"{\"type\":\"keepalive\"}";
        }
    }

    if ([tweakDefaults boolForKey:TWABKeyHidePredictions] &&
        [pubsub rangeOfString:@"\"outcomes\""].location != NSNotFound &&
        [pubsub rangeOfString:@"\"color\""].location != NSNotFound) {
        twab_featureWorked(@"hide-community-highlights");
        os_log(OS_LOG_DEFAULT, "[TWAB-Hide] dropped prediction WS notification");
        return @"{\"type\":\"keepalive\"}";
    }

    if ([tweakDefaults boolForKey:TWABKeyHidePolls] &&
        [pubsub rangeOfString:@"\"poll\"" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        os_log(OS_LOG_DEFAULT, "[TWAB-Hide] dropped poll WS notification");
        return @"{\"type\":\"keepalive\"}";
    }

    // Hype train events are typed hype-train-start / -progression /
    // -level-up / -end / -conductor-update (and HypeTrain… in newer
    // payloads). Matching the quoted word "hype-train" missed the start
    // event, so a train that began while watching still showed (issue #34).
    if ([tweakDefaults boolForKey:TWABKeyHideHypeTrains] &&
        ([pubsub rangeOfString:@"hype-train" options:NSCaseInsensitiveSearch].location != NSNotFound ||
         [pubsub rangeOfString:@"hype_train" options:NSCaseInsensitiveSearch].location != NSNotFound ||
         [pubsub rangeOfString:@"hypetrain" options:NSCaseInsensitiveSearch].location != NSNotFound)) {
        static int logs;
        if (logs++ < 8) {
            NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"\"type\"\\s*:\\s*\"([^\"]{1,60})\"" options:0 error:nil];
            NSTextCheckingResult *m = [re firstMatchInString:pubsub options:0 range:NSMakeRange(0, MIN(pubsub.length, (NSUInteger)400))];
            os_log(OS_LOG_DEFAULT, "[TWAB-Hide] dropped hype train WS notification (%{public}@)",
                   m ? [pubsub substringWithRange:[m rangeAtIndex:1]] : @"no type");
        }
        return @"{\"type\":\"keepalive\"}";
    }

    if ([tweakDefaults boolForKey:TWABKeyHideHypeTrains] && twab_isPromoTrainEvent(pubsub)) {
        static int logs;
        if (logs++ < 8) os_log(OS_LOG_DEFAULT, "[TWAB-Hide] dropped Bonus Round WS update");
        return @"{\"type\":\"keepalive\"}";
    }

    if ([tweakDefaults boolForKey:TWABKeyHideDrops] &&
        [pubsub rangeOfString:@"\"drop\"" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        os_log(OS_LOG_DEFAULT, "[TWAB-Hide] dropped drops WS notification");
        return @"{\"type\":\"keepalive\"}";
    }

    return nil;
}

// Rewrite one received chat text frame (one or more CRLF-separated IRC
// lines). Returns the rewritten frame, or nil to deliver the original.
// Shared by the native chat socket (NSURLSessionWebSocketTask) and the React
// Native chat socket (SocketRocket, Twitch 31.x+). `path` is only for a
// one-time log naming which chat implementation is live.
// How late chat messages reach the phone: now minus the server's
// tmi-sent-ts, averaged per 25 messages. Separates network lag from any
// hold-up inside the app.
static void twab_logChatArrival(NSString *s) {
    if (s.length < 20 || [s characterAtIndex:0] != '@') return;
    if ([s rangeOfString:@" PRIVMSG #" options:NSLiteralSearch].location == NSNotFound) return;
    static double sum, worst;
    static int n, rounds;
    if (rounds >= 12) return;
    double now = [NSDate date].timeIntervalSince1970 * 1000.0;
    for (NSString *line in [s componentsSeparatedByString:@"\r\n"]) {
        if ([line rangeOfString:@" PRIVMSG #" options:NSLiteralSearch].location == NSNotFound) continue;
        NSRange sp = [line rangeOfString:@" " options:NSLiteralSearch];
        if (sp.location == NSNotFound) continue;
        NSString *ts = twab_extractTag([line substringToIndex:sp.location], @"tmi-sent-ts");
        if (!ts.length) continue;
        double lag = now - ts.doubleValue;
        @synchronized ([NSDate class]) {
            sum += lag; if (lag > worst) worst = lag;
            if (++n >= 25) {
                os_log(OS_LOG_DEFAULT, "[TWAB-ChatDelay] messages reach the phone %.0f ms after Twitch sent them (avg of %d, worst %.0f)",
                       sum / n, n, worst);
                sum = 0; worst = 0; n = 0; rounds++;
            }
        }
    }
}

// "PRIVMSG", "CLEARCHAT"…: the word after the tags and the sender. Read from its
// place in the line, so a message that mentions one isn't taken for it.
static NSString *twab_ircCommand(NSString *line) {
    NSUInteger n = line.length, i = 0;
    for (int part = 0; part < 2; part++) {
        if (i >= n || [line characterAtIndex:i] != (part ? ':' : '@')) continue;
        NSRange sp = [line rangeOfString:@" " options:NSLiteralSearch range:NSMakeRange(i, n - i)];
        if (sp.location == NSNotFound) return @"";
        i = NSMaxRange(sp);
    }
    NSRange sp = [line rangeOfString:@" " options:NSLiteralSearch range:NSMakeRange(i, n - i)];
    return [line substringWithRange:NSMakeRange(i, (sp.location == NSNotFound ? n : sp.location) - i)];
}

static NSString *twab_rewriteIRCFrame(NSString *s, const char *path) {
    TWAB_PERF("rewriteIRCFrame");
    twab_pointsCheckFrame(s);
    twab_logChatArrival(s);
    BOOL emotes = [tweakDefaults boolForKey:TWABKeyEmotesEnabled];
    BOOL keepDeleted = [tweakDefaults boolForKey:TWABKeyKeepDeletedMessages];
    static int lastState = -1;
    if (lastState != (int)keepDeleted) {
        lastState = (int)keepDeleted;
        os_log(OS_LOG_DEFAULT, "[TWAB-Deleted] Keep Deleted Messages is %{public}s", keepDeleted ? "ON" : "OFF");
    }
#ifdef TWAB_FREEZELOG
    if ([s rangeOfString:@" CLEARMSG #"].location != NSNotFound) {
        extern void twab_freezeNote(NSString *what);
        twab_freezeNote([NSString stringWithFormat:@"chat says a message was deleted (Keep Deleted Messages %@, %s)", keepDeleted ? @"on" : @"off", path]);
    }
#endif
    BOOL highlight = [tweakDefaults boolForKey:TWABKeyHighlightMentions];
    BOOL hideModes = [tweakDefaults boolForKey:TWABKeyHideChatModeBar];
    BOOL fullReply = [tweakDefaults boolForKey:TWABKeyFullReplyText];  // replies are remembered below
    if ((!emotes && !keepDeleted && !highlight && !hideModes && !fullReply) || !s.length) return nil;
    // Fast bail for non-IRC frames. Twitch IRC lines always start with
    // `@` (tagged), `:` (prefixed), or a command word — for the chat
    // socket that's PING/PONG. Anything else is a different protocol
    // (e.g., a pubsub or graphql subscription frame) and shouldn't be
    // split-by-CRLF or scanned for emote tokens.
    unichar first = [s characterAtIndex:0];
    if (first != '@' && first != ':' && first != 'P') return nil;

    static NSMutableSet *loggedPaths;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ loggedPaths = [NSMutableSet set]; });
    NSString *pathKey = @(path);
    @synchronized (loggedPaths) {
        if (![loggedPaths containsObject:pathKey]) {
            [loggedPaths addObject:pathKey];
            os_log(OS_LOG_DEFAULT, "[TWAB-Chat] IRC frames arriving via %{public}s", path);
            twab_setupTokenizerHook();
        }
    }

    NSArray<NSString *> *lines = [s componentsSeparatedByString:@"\r\n"];
    NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:lines.count];
    BOOL changed = NO;
    for (NSString *line in lines) {
        NSString *command = twab_ircCommand(line);
        BOOL message = [command isEqualToString:@"PRIVMSG"];
        if (!message && [line hasPrefix:@"@"] && [line rangeOfString:@" USERSTATE #"].location != NSNotFound) {
            extern void twab_deletedMyRole(NSString *channel, BOOL moderator, BOOL broadcaster);
            NSRange cmd = [line rangeOfString:@" USERSTATE #"];
            NSString *tags = [line substringToIndex:[line rangeOfString:@" "].location];
            NSString *badges = twab_extractTag(tags, @"badges");
            twab_deletedMyRole([[line substringFromIndex:NSMaxRange(cmd)] componentsSeparatedByString:@" "].firstObject,
                               [twab_extractTag(tags, @"mod") isEqualToString:@"1"], [badges containsString:@"broadcaster/"]);
        }
        // Your login: the server's welcome, or your name in GLOBALUSERSTATE.
        if (!message && (highlight || keepDeleted)) {
            extern void twab_mentionMyLogin(NSString *login);
            NSRange welcome = [line rangeOfString:@" 001 "];
            if ([line hasPrefix:@":tmi.twitch.tv 001 "] && welcome.location != NSNotFound)
                twab_mentionMyLogin([[line substringFromIndex:NSMaxRange(welcome)] componentsSeparatedByString:@" "].firstObject);
            else if ([line hasPrefix:@"@"] && [line rangeOfString:@" GLOBALUSERSTATE"].location != NSNotFound)
                twab_mentionMyLogin(twab_extractTag([line substringToIndex:[line rangeOfString:@" "].location], @"display-name"));
        }
        // All room modes at once: a chat was joined (a change sends only that one).
        if (!message && [line hasPrefix:@"@"] && [line rangeOfString:@" ROOMSTATE #"].location != NSNotFound &&
            [line rangeOfString:@"slow="].location != NSNotFound && [line rangeOfString:@"subs-only="].location != NSNotFound) {
            extern void twab_deletedChatOpened(void);
            twab_deletedChatOpened();
        }
        // Hide Followers-Only and Unique Chat Bar: the app is told those modes
        // are off, so its bar isn't shown. The chat server still enforces them.
        NSString *modesOff = nil;
        if (hideModes && [command isEqualToString:@"ROOMSTATE"] && [line hasPrefix:@"@"]) {
            static NSRegularExpression *followers, *unique;
            static dispatch_once_t onceModes;
            dispatch_once(&onceModes, ^{
                followers = [NSRegularExpression regularExpressionWithPattern:@"(?<=[@;])followers-only=[0-9]+" options:0 error:nil];
                unique = [NSRegularExpression regularExpressionWithPattern:@"(?<=[@;])r9k=1(?=[; ])" options:0 error:nil];
            });
            NSString *tags = [line substringToIndex:[line rangeOfString:@" "].location];
            NSRange all = NSMakeRange(0, tags.length);
            BOOL fol = [followers numberOfMatchesInString:tags options:0 range:all] > 0;
            BOOL uni = [unique numberOfMatchesInString:tags options:0 range:all] > 0;
            if (fol || uni) {
                NSString *off = [followers stringByReplacingMatchesInString:tags options:0 range:all withTemplate:@"followers-only=-1"];
                off = [unique stringByReplacingMatchesInString:off options:0 range:NSMakeRange(0, off.length) withTemplate:@"r9k=0"];
                os_log(OS_LOG_DEFAULT, "[TWAB-Hide] chat modes bar: followers-only %{public}s, unique chat %{public}s",
                       fol && ![tags containsString:@"followers-only=-1"] ? "hidden" : "-", uni ? "hidden" : "-");
                modesOff = [off stringByAppendingString:[line substringFromIndex:tags.length]];
                twab_featureWorked(@"hide-chat-modes");
            }
        }
        NSString *notice = keepDeleted && [command hasPrefix:@"CLEAR"] ? twab_moderationNotice(line) : nil;
        if (notice) {
            // No note: a line the chat ignores, so the frame is never empty.
            [out addObject:notice.length ? notice : @":tmi.twitch.tv PONG tmi.twitch.tv"];
            changed = YES;
            continue;
        }
        NSString *mod = modesOff;
        if (emotes) {
            if (message) mod = twab_injectIRCEmotes(line);
            else twab_observeIRCLine(line);  // ROOMSTATE preload
            if (mod) twab_featureWorked(@"emotes-in-chat");
        }
        // A reply: its line gets the number too, so tapping the reply's name tag
        // (landscape and iPad chat) can show the message it answers.
        BOOL reply = message && [line hasPrefix:@"@"] &&
                     [line rangeOfString:@"reply-parent-msg-body="].location != NSNotFound;
        // For you (Highlight Replies and Mentions): numbered so its line can be found.
        extern BOOL twab_mentionForMe(NSString *line, NSString *parent);
        extern void twab_mentionNote(NSString *line, NSString *msgId, NSString *parent);
        NSString *parent = reply && highlight ? twab_extractTag([line substringToIndex:[line rangeOfString:@" "].location], @"reply-parent-user-login") : nil;
        BOOL forMe = highlight && message && [line hasPrefix:@"@"] && twab_mentionForMe(line, parent);
        if ((keepDeleted || reply || forMe) && message && [line hasPrefix:@"@"]) {
            // An invisible number, so the line can be found if it's deleted.
            extern NSString *twab_deletedNumberLine(NSString *line, NSString *msgId, NSString *room, BOOL bits);
            extern void twab_replyRemember(NSString *msgId, NSString *parentName, NSString *parentBody);
            NSString *tags = [line substringToIndex:[line rangeOfString:@" "].location];
            NSString *msgId = twab_extractTag(tags, @"id");
            mod = twab_deletedNumberLine(mod ?: line, msgId, twab_extractTag(tags, @"room-id"),
                                         twab_extractTag(tags, @"bits").length > 0);
            if (forMe) twab_mentionNote(line, msgId, parent);
            if (reply)
                twab_replyRemember(msgId, twab_extractTag(tags, @"reply-parent-display-name") ?: twab_extractTag(tags, @"reply-parent-user-login"),
                                   twab_extractTag(tags, @"reply-parent-msg-body"));
        }
        if (mod) { [out addObject:mod]; changed = YES; }
        else     { [out addObject:line]; }
    }
    return changed ? [out componentsJoinedByString:@"\r\n"] : nil;
}

static twab_recvHandler twab_wrapHandler(twab_recvHandler h) {
    if (!h) return h;
    if (objc_getAssociatedObject(h, &twab_handlerWrappedKey)) return h;
    twab_recvHandler wrapped = ^(NSURLSessionWebSocketMessage *msg, NSError *err) {
        if (msg.type == NSURLSessionWebSocketMessageTypeString) {
            NSString *filtered = twab_filterHermesNotification(msg.string);
            if (filtered) {
                h([[NSURLSessionWebSocketMessage alloc] initWithString:filtered], err);
                return;
            }
        }
        NSString *rewritten = (msg.type == NSURLSessionWebSocketMessageTypeString)
            ? twab_rewriteIRCFrame(msg.string, "native chat (NSURLSessionWebSocketTask)") : nil;
        h(rewritten ? [[NSURLSessionWebSocketMessage alloc] initWithString:rewritten] : msg, err);
    };
    objc_setAssociatedObject(wrapped, &twab_handlerWrappedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return wrapped;
}

// NSURLSessionWebSocketTask (public) is sometimes the dispatch target; the
// concrete impl is __NSURLSessionWebSocketTask (private). Hook both.

%hook NSURLSessionWebSocketTask  // twab-compat: optional
- (void)receiveMessageWithCompletionHandler:(void (^)(NSURLSessionWebSocketMessage *, NSError *))handler {
    %orig(twab_wrapHandler(handler));
}
%end

%group PrivateWS
%hook __NSURLSessionWebSocketTask
- (void)receiveMessageWithCompletionHandler:(void (^)(NSURLSessionWebSocketMessage *, NSError *))handler {
    %orig(twab_wrapHandler(handler));
}
%end
%end

// Twitch 31.x ships a React Native chat that connects to irc-ws.chat.twitch.tv
// through React Native's WebSocket module, which uses SocketRocket rather than
// NSURLSessionWebSocketTask. SocketRocket hands each text frame to its delegate
// (RCTWebSocketModule) via -webSocket:didReceiveMessageWithString: if the
// delegate implements it, else -webSocket:didReceiveMessage:. Each selector is
// its own group, installed only when RCTWebSocketModule itself implements it —
// adding a method it lacks would change which one SocketRocket calls.
extern NSString *twab_bannedChatIncoming(id socket, NSString *frame);  // BannedChat.x

%group RNWSString
%hook RCTWebSocketModule
- (void)webSocket:(id)webSocket didReceiveMessageWithString:(NSString *)string {
    if ([string isKindOfClass:NSString.class]) string = twab_bannedChatIncoming(webSocket, string);
    if ([string isKindOfClass:NSString.class]) {
        NSString *filtered = twab_filterHermesNotification(string);
        if (filtered) { %orig(webSocket, filtered); return; }
    }
    NSString *rewritten = [string isKindOfClass:NSString.class]
        ? twab_rewriteIRCFrame(string, "React Native chat (SocketRocket)") : nil;
    %orig(webSocket, rewritten ?: string);
}
%end
%end

%group RNWSAny
%hook RCTWebSocketModule
- (void)webSocket:(id)webSocket didReceiveMessage:(id)message {
    if ([message isKindOfClass:NSString.class]) message = twab_bannedChatIncoming(webSocket, message);
    if ([message isKindOfClass:NSString.class]) {
        NSString *filtered = twab_filterHermesNotification(message);
        if (filtered) { %orig(webSocket, filtered); return; }
    }
    NSString *rewritten = [message isKindOfClass:NSString.class]
        ? twab_rewriteIRCFrame(message, "React Native chat (SocketRocket)") : nil;
    %orig(webSocket, rewritten ?: message);
}
%end
%end

// ─── Tokenizer hook (local echo emotes) ─────────────────────────────────────
// The KMP tokenizer creates the message token array for display. For the
// user's own messages (local echo), only Twitch-native emotes appear in the
// sortedEmoteRanges input. By post-processing the output, we split text
// tokens that contain 7TV/BTTV/FFZ emote names into emote tokens with our
// synthetic IDs, so the local echo renders third-party emotes immediately.
// For other users' messages, the IRC-level injection already adds our emote
// IDs to the emotes= tag, so those words are already EmoteTokens and the
// post-processing is a no-op.

static NSArray *twab_injectEmoteTokens(NSArray *tokens) {
    TWAB_PERF("injectEmoteTokens");
    static Class textTokenCls, emoteTokenCls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        textTokenCls  = objc_getClass("KMPMCMessageTokenTextToken");
        emoteTokenCls = objc_getClass("KMPMCMessageTokenEmoteToken");
    });
    if (!textTokenCls || !emoteTokenCls) return tokens;

    NSMutableArray *result = nil;
    NSString *room = twab_currentRoom;

    for (NSUInteger i = 0; i < tokens.count; i++) {
        id token = tokens[i];
        if (![token isKindOfClass:textTokenCls]) {
            if (result) [result addObject:token];
            continue;
        }

        NSString *text = nil;
        @try { text = [token performSelector:@selector(text)]; } @catch (id e) {}
        if (!text.length) {
            if (result) [result addObject:token];
            continue;
        }

        // Quick scan: does any word match a third-party emote?
        NSArray<NSString *> *words = [text componentsSeparatedByString:@" "];
        BOOL hasEmote = NO;
        for (NSString *w in words) {
            if (!w.length) continue;
            NSString *fid = room.length ? twab_fakeIdForWord_inRoom(w, room)
                                        : twab_fakeIdForWord(w);
            if (fid) { hasEmote = YES; break; }
        }
        if (!hasEmote) {
            if (result) [result addObject:token];
            continue;
        }

        // Lazy-init result array with everything before this token
        if (!result) {
            result = [NSMutableArray arrayWithCapacity:tokens.count + 8];
            for (NSUInteger j = 0; j < i; j++)
                [result addObject:tokens[j]];
        }

        // Extract flags from the original text token for new text tokens
        id flags = nil;
        @try { flags = [token valueForKey:@"flags"]; } @catch (id e) {}

        // Build position list of emote matches
        NSMutableArray *ranges = [NSMutableArray array];
        NSUInteger pos = 0;
        for (NSString *w in words) {
            if (w.length) {
                NSString *fid = room.length ? twab_fakeIdForWord_inRoom(w, room)
                                            : twab_fakeIdForWord(w);
                if (fid) {
                    [ranges addObject:@{@"s": @(pos), @"e": @(pos + w.length),
                                        @"fid": fid, @"w": w}];
                }
            }
            pos += w.length + 1;
        }

        // Split the text token around matched emotes.
        // Use objc_msgSend since these are KMP-generated classes without
        // compile-time declarations.
        SEL textInitSel  = @selector(initWithText:flags:);
        SEL emoteInitSel = @selector(initWithText:id:);
        NSUInteger cursor = 0;
        for (NSDictionary *m in ranges) {
            NSUInteger s = [m[@"s"] unsignedIntegerValue];
            NSUInteger e = [m[@"e"] unsignedIntegerValue];
            if (cursor < s) {
                NSString *seg = [text substringWithRange:NSMakeRange(cursor, s - cursor)];
                id t = ((id (*)(id, SEL, NSString *, id))objc_msgSend)(
                    [textTokenCls alloc], textInitSel, seg, flags);
                if (t) [result addObject:t];
            }
            id et = ((id (*)(id, SEL, NSString *, NSString *))objc_msgSend)(
                [emoteTokenCls alloc], emoteInitSel, m[@"w"], m[@"fid"]);
            if (et) [result addObject:et];
            cursor = e;
        }
        if (cursor < text.length) {
            NSString *seg = [text substringFromIndex:cursor];
            id t = ((id (*)(id, SEL, NSString *, id))objc_msgSend)(
                [textTokenCls alloc], textInitSel, seg, flags);
            if (t) [result addObject:t];
        }
    }

    return result ?: tokens;
}

// Wide emotes: put an invisible marker (U+2063 then one U+2064 per quarter of
// width/height) right before the emote so the text layout hook in Tweak.x
// can give that emote a wider slot in the line.
static NSArray *twab_markWideEmotes(NSArray *tokens) {
    static Class textTokenCls, emoteTokenCls;
    static id lastFlags;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        textTokenCls  = objc_getClass("KMPMCMessageTokenTextToken");
        emoteTokenCls = objc_getClass("KMPMCMessageTokenEmoteToken");
    });
    if (!textTokenCls || !emoteTokenCls) return tokens;

    // Flags only style the marker text, which is invisible, so any text
    // token's flags will do (an emote-only message has none of its own).
    for (id t in tokens) {
        if (![t isKindOfClass:textTokenCls]) continue;
        id f = nil;
        @try { f = [t valueForKey:@"flags"]; } @catch (id e) {}
        if (f) { lastFlags = f; break; }
    }
    id flags = lastFlags;
    if (!flags) return tokens;

    NSMutableArray *out = nil;
    for (NSUInteger i = 0; i < tokens.count; i++) {
        id t = tokens[i];
        CGFloat q = 0;
        if ([t isKindOfClass:emoteTokenCls]) {
            id eid = nil;
            @try { eid = [t valueForKey:@"id"]; } @catch (id e) {}
            // Zero-width emote right after another emote: drop the space
            // between them and mark it (U+2063 U+2062) so the text layout
            // gives it no room and the view layout puts it over the emote
            // before it.
            if (i >= 2 && [eid isKindOfClass:NSString.class] && twab_isZeroWidthEmoteId(eid) &&
                [tokens[i - 2] isKindOfClass:emoteTokenCls] &&
                [tokens[i - 1] isKindOfClass:textTokenCls]) {
                NSString *gap = nil;
                @try { gap = [tokens[i - 1] performSelector:@selector(text)]; } @catch (id e) {}
                if ([gap isKindOfClass:NSString.class] && gap.length &&
                    ![gap stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].length) {
                    if (out) [out removeLastObject];
                    else out = [[tokens subarrayWithRange:NSMakeRange(0, i - 1)] mutableCopy];
                    id mt = ((id (*)(id, SEL, NSString *, id))objc_msgSend)(
                        [textTokenCls alloc], @selector(initWithText:flags:),
                        [NSString stringWithFormat:@"%C%C", (unichar)0x2063, (unichar)0x2062], flags);
                    if (mt) [out addObject:mt];
                    [out addObject:t];
                    static int zwLogs;
                    if (zwLogs < 4) {
                        zwLogs++;
                        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] zero-width %{public}@ joined to the emote before it", eid);
                    }
                    continue;
                }
            }
            if ([eid isKindOfClass:NSString.class]) q = twab_wideRatioForEmoteId(eid);
        }
        if (q > 0) {
            if (!out) out = [[tokens subarrayWithRange:NSMakeRange(0, i)] mutableCopy];
            NSUInteger n = (NSUInteger)lround(q * 4.0);
            NSMutableString *mark = [NSMutableString stringWithCapacity:n + 1];
            [mark appendString:[NSString stringWithFormat:@"%C", (unichar)0x2063]];
            for (NSUInteger k = 0; k < n; k++) [mark appendString:[NSString stringWithFormat:@"%C", (unichar)0x2064]];
            id mt = ((id (*)(id, SEL, NSString *, id))objc_msgSend)(
                [textTokenCls alloc], @selector(initWithText:flags:), mark, flags);
            if (mt) [out addObject:mt];
        }
        if (out) [out addObject:t];
    }
    return out ?: tokens;
}

// ─── Your own sent messages: wide emote slots ──────────────────────────────
//
// Twitch's JavaScript shows your sent message straight away from your own
// text, so it never gets the width marker IRC messages get. Instead we note
// each message as it goes out over the chat socket, and the text layout
// hook (Tweak.x) widens the attachments of a message ending with the same
// words, for the words that are wide third-party emotes.

static NSMutableArray<NSDictionary *> *twab_sentMessages(void) {
    static NSMutableArray *a;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ a = [NSMutableArray array]; });
    return a;
}

// {words, ratios, t} for `text`, or nil if it has no wide third-party emote.
static NSDictionary *twab_wideWordsEntry(NSString *text) {
    if (![tweakDefaults boolForKey:TWABKeyEmotesEnabled] || !text.length) return nil;
    NSArray<NSString *> *words = [[text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
                                  componentsSeparatedByString:@" "];
    NSMutableArray<NSNumber *> *ratios = [NSMutableArray arrayWithCapacity:words.count];
    BOOL any = NO;
    NSString *room = twab_currentRoom ?: @"";
    for (NSString *w in words) {
        NSString *fid = w.length ? twab_fakeIdForWord_inRoom(w, room) : nil;
        [ratios addObject:@(twab_wideRatioForEmoteId(fid))];
        if (fid) any = YES;
    }
    if (!any) return nil;
    return @{@"words": words, @"ratios": ratios, @"room": room, @"t": @(CFAbsoluteTimeGetCurrent())};
}

// What's in the chat box. Your message is shown before it's sent anywhere,
// so the draft is the only thing known in time to size its emotes.
static NSDictionary *twab_draftEntry;

static void twab_noteDraftText(NSString *text) {
    NSDictionary *e = twab_wideWordsEntry(text);
    if (!e) return;  // keep the last draft with emotes; the box clears on send
    @synchronized (twab_sentMessages()) { twab_draftEntry = e; }
}

static void twab_noteSentText(NSString *text) {
    extern void twab_deletedOwnSent(NSString *text);
    if (text.length) twab_deletedOwnSent(text);
    if (![tweakDefaults boolForKey:TWABKeyEmotesEnabled] || !text.length) return;
    NSArray<NSString *> *words = [text componentsSeparatedByString:@" "];
    NSMutableArray<NSNumber *> *ratios = [NSMutableArray arrayWithCapacity:words.count];
    BOOL any = NO;
    NSString *room = twab_currentRoom ?: @"";
    for (NSString *w in words) {
        NSString *fid = w.length ? twab_fakeIdForWord_inRoom(w, room) : nil;
        [ratios addObject:@(twab_wideRatioForEmoteId(fid))];
        if (fid) any = YES;
    }
    if (!any) return;
    NSMutableArray *sent = twab_sentMessages();
    @synchronized (sent) {
        [sent addObject:@{@"words": words, @"ratios": ratios, @"room": room, @"t": @(CFAbsoluteTimeGetCurrent())}];
        while (sent.count > 20) [sent removeObjectAtIndex:0];
    }
}

static void twab_noteSentLine(NSString *line) {
    NSRange pm = [line rangeOfString:@"PRIVMSG #"];
    if (pm.location == NSNotFound) return;
    NSRange sep = [line rangeOfString:@" :" options:0
                                range:NSMakeRange(pm.location, line.length - pm.location)];
    if (sep.location == NSNotFound) return;
    twab_noteSentText([[line substringFromIndex:sep.location + 2]
                       stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet]);
}

// Chat is sent with the SendChatMessage GQL mutation (input.message).
static void twab_noteSentChatRequest(NSURLRequest *request) {
    if (![request.URL.host isEqualToString:@"gql.twitch.tv"] || !request.HTTPBody) return;
    NSData *needle = [@"\"SendChatMessage\"" dataUsingEncoding:NSUTF8StringEncoding];
    if ([request.HTTPBody rangeOfData:needle options:0 range:NSMakeRange(0, request.HTTPBody.length)].location == NSNotFound)
        return;
    id body = [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:0 error:nil];
    for (id op in [body isKindOfClass:NSArray.class] ? body : (body ? @[body] : @[])) {
        if (![op isKindOfClass:NSDictionary.class] || ![op[@"operationName"] isEqual:@"SendChatMessage"]) continue;
        id input = [op[@"variables"] isKindOfClass:NSDictionary.class] ? op[@"variables"][@"input"] : nil;
        id msg = [input isKindOfClass:NSDictionary.class] ? input[@"message"] : nil;
        if ([msg isKindOfClass:NSString.class]) twab_noteSentText(msg);
    }
}

// Returns (index in s.string, ratio) pairs to widen, as NSValue ranges
// {location: index, length: quarters}.
NSString *twab_ownDisplayName(void) { return twab_myDisplayName; }

NSArray<NSValue *> *twab_sentEmoteSlots(NSString *str) {
    NSMutableArray *sent = twab_sentMessages();
    NSArray *snapshot;
    // No time limit: React Native lays a message out again whenever its row
    // is reused or the list shifts, long after it was sent (issue #29: your
    // own wide emote came back square). Matching needs your own name and the
    // exact words, so old entries can't widen anyone else's message.
    @synchronized (sent) {
        if (!sent.count && !twab_draftEntry) return nil;
        snapshot = [sent copy];
        if (twab_draftEntry) snapshot = [snapshot arrayByAddingObject:twab_draftEntry];
    }
    // Newest last: a message sent after the draft was noted beats the draft.
    snapshot = [snapshot sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"t"] compare:b[@"t"]];
    }];
    if (!snapshot.count || [str rangeOfString:@"\uFFFC"].location == NSNotFound) return nil;
    // Twitch wraps message text in invisible direction marks (U+2068/U+2069,
    // U+200E) and ends lines with a space; match on the text without them,
    // keeping each kept character's index in the original string.
    NSMutableString *clean = [NSMutableString stringWithCapacity:str.length];
    NSMutableArray<NSNumber *> *origIndex = [NSMutableArray arrayWithCapacity:str.length];
    for (NSUInteger k = 0; k < str.length; k++) {
        unichar c = [str characterAtIndex:k];
        if (c == 0x200E || c == 0x200F || (c >= 0x2066 && c <= 0x2069)) continue;
        [clean appendFormat:@"%C", c];
        [origIndex addObject:@(k)];
    }
    while (clean.length && [clean characterAtIndex:clean.length - 1] == ' ') {
        [clean deleteCharactersInRange:NSMakeRange(clean.length - 1, 1)];
        [origIndex removeLastObject];
    }
    NSArray<NSString *> *rendered = [clean componentsSeparatedByString:@" "];
    // Issue #34 (own wide emote small the first time): say why a line of yours
    // with an emote wasn't widened. Few lines, only for your own name.
    static int ownLogs;
    if (!twab_myDisplayName.length && ownLogs < 3) {
        ownLogs++;
        os_log(OS_LOG_DEFAULT, "[TWAB-Sent] own-line check skipped: your display name isn't known yet (no USERSTATE)");
    }
    BOOL mineSeen = NO;
    for (NSDictionary *m in snapshot.reverseObjectEnumerator) {
        NSArray<NSString *> *words = m[@"words"];
        NSArray<NSNumber *> *ratios = m[@"ratios"];
        if (rendered.count < words.count + 1) continue;
        NSUInteger start = rendered.count - words.count;
        // Must be your own line: "<you>: <message>".
        NSString *me = twab_myDisplayName;
        NSString *who = rendered[start - 1];
        if (!me.length || ![who hasSuffix:@":"] ||
            [[who substringToIndex:who.length - 1] rangeOfString:me
                options:NSCaseInsensitiveSearch | NSBackwardsSearch | NSAnchoredSearch].location == NSNotFound) continue;
        mineSeen = YES;
        BOOL match = YES;
        for (NSUInteger i = 0; i < words.count && match; i++) {
            NSString *r = rendered[start + i];
            match = [r isEqualToString:words[i]] || [r isEqualToString:@"\uFFFC"];
        }
        if (!match) continue;
        NSUInteger offset = 0;
        for (NSUInteger i = 0; i < start; i++) offset += rendered[i].length + 1;
        NSMutableArray *slots = [NSMutableArray array];
        for (NSUInteger i = 0; i < words.count; i++) {
            NSString *r = rendered[start + i];
            // The width as it's known now, like other people's messages get:
            // the value saved while typing can be an earlier, narrower guess
            // (issue #34: own "o" drawn at about 2/3 of everyone else's).
            // The saved one is only a fallback.
            CGFloat q = ratios[i].doubleValue;
            if (r.length == 1 && [r characterAtIndex:0] == 0xFFFC) {
                CGFloat now = twab_wideRatioForEmoteId(twab_fakeIdForWord_inRoom(words[i], m[@"room"] ?: twab_currentRoom));
                if (ownLogs < 12 && fabs(now - q) > 0.01) {
                    ownLogs++;
                    os_log(OS_LOG_DEFAULT, "[TWAB-Sent] own emote %{public}@: width %.2f now, %.2f when typed",
                           words[i], now, q);
                }
                if (now > 0) q = now;
            }
            // Zero-width emote right after another emote: a 0-length slot
            // (Tweak.x gives it no room and closes the space before it).
            if (i > 0 && [r isEqualToString:@"\uFFFC"] && [rendered[start + i - 1] isEqualToString:@"\uFFFC"] &&
                offset < origIndex.count &&
                twab_isZeroWidthEmoteId(twab_fakeIdForWord_inRoom(words[i], m[@"room"] ?: twab_currentRoom))) {
                [slots addObject:[NSValue valueWithRange:NSMakeRange(origIndex[offset].unsignedIntegerValue, 0)]];
                offset += r.length + 1;
                continue;
            }
            if (q > 0 && [r isEqualToString:@"\uFFFC"] && offset < origIndex.count)
                [slots addObject:[NSValue valueWithRange:NSMakeRange(origIndex[offset].unsignedIntegerValue,
                                                                     (NSUInteger)lround(q * 4.0))]];
            else if (q <= 0 && [r isEqualToString:@"\uFFFC"] && ownLogs < 12 &&
                     !twab_fakeIdForWord_inRoom(words[i], m[@"room"] ?: twab_currentRoom)) {
                // Square emotes (KEKW) are meant to stay square: only log a
                // word that isn't a known 3rd-party emote here.
                ownLogs++;
                os_log(OS_LOG_DEFAULT, "[TWAB-Sent] own emote %{public}@ left square: not a known 3rd-party emote here", words[i]);
            }
            offset += r.length + 1;
        }
        static int matchLogs;
        if (matchLogs < 30 && slots.count) {
            matchLogs++;
            NSMutableArray *em = [NSMutableArray array];
            for (NSUInteger i = 0; i < words.count; i++)
                if ([rendered[start + i] isEqualToString:@"\uFFFC"]) [em addObject:words[i]];
            os_log(OS_LOG_DEFAULT, "[TWAB-Sent] own line sized from %{public}@ sent %.0f s ago: %{public}@ (%lu remembered)",
                   m == twab_draftEntry ? @"the draft" : @"a message", CFAbsoluteTimeGetCurrent() - [m[@"t"] doubleValue],
                   [em componentsJoinedByString:@" "], (unsigned long)snapshot.count);
        }
        return slots.count ? slots : nil;
    }
    // A badge before your name is an attachment too: only a line whose
    // message part has one counts (issue #37 logs were full of badge-only lines).
    BOOL emoteInMessage = NO;
    NSUInteger afterName = 0;
    while (afterName < rendered.count && ![rendered[afterName] hasSuffix:@":"]) afterName++;
    for (NSUInteger i = afterName + 1; i < rendered.count && !emoteInMessage; i++)
        emoteInMessage = [rendered[i] rangeOfString:@"\uFFFC"].location != NSNotFound;
    if (mineSeen && emoteInMessage && ownLogs < 12) {
        ownLogs++;
        // Issue #34: a one-emote line didn't match the one-emote draft. Show
        // the shown message words and the newest remembered one as code
        // points, to see what differs (invisible characters, spacing).
        NSString *(^hex)(NSArray<NSString *> *) = ^NSString *(NSArray<NSString *> *ws) {
            NSMutableString *o = [NSMutableString string];
            for (NSString *w in ws) {
                if (o.length) [o appendString:@" |"];
                if (o.length > 160) { [o appendString:@" ..."]; break; }
                // Only emote names and invisible characters are shown: any
                // other word (in any language) is just its length, since
                // people post these logs publicly.
                BOOL emote = twab_fakeIdForWord_inRoom(w, twab_currentRoom ?: @"") != nil;
                NSMutableString *invisible = [NSMutableString string];
                for (NSUInteger k = 0; k < w.length; k++) {
                    unichar c = [w characterAtIndex:k];
                    BOOL inv = c == 0xFFFC || c == 0x034F || c == 0x180E || (c >= 0x200B && c <= 0x200F) ||
                               (c >= 0x2060 && c <= 0x206F) || c == 0xFEFF || (c >= 0xDB40 && c <= 0xDB40) ||
                               (c >= 0xDC00 && c <= 0xDC7F && k > 0 && [w characterAtIndex:k - 1] == 0xDB40);
                    if (inv) [invisible appendFormat:@"<%04X>", c];
                }
                if (!emote) {
                    [o appendFormat:@"(word, %lu letters%@%@)", (unsigned long)w.length,
                                    invisible.length ? @", " : @"", invisible];
                    continue;
                }
                [o appendFormat:@"%@%@", w, invisible];
            }
            return o;
        };
        NSDictionary *last = snapshot.lastObject;
        NSArray *shown = rendered.count > 1 ? [rendered subarrayWithRange:NSMakeRange(1, rendered.count - 1)] : @[];
        os_log(OS_LOG_DEFAULT, "[TWAB-Sent] own line with an emote matched nothing you typed (%lu words shown, %lu remembered messages): shown %{public}@ / typed %{public}@",
               (unsigned long)rendered.count, (unsigned long)snapshot.count, hex(shown), hex(last[@"words"] ?: @[]));
    }
    return nil;
}

// The chat box is Twitch's own native view (twitch_rn_emote_input). It tells
// JavaScript the plain text (emote names, not images) through onChangeText;
// wrapping that callback gives us the draft exactly as it will be sent.
%hook _TtC21twitch_rn_emote_input20TwitchEmoteInputView
- (void)setOnChangeText:(void (^)(NSDictionary *))block {
    if (!block) { %orig; return; }
    void (^wrapped)(NSDictionary *) = ^(NSDictionary *body) {
        id text = [body isKindOfClass:NSDictionary.class] ? body[@"text"] : nil;
        if ([text isKindOfClass:NSString.class]) twab_noteDraftText(text);
        block(body);
    };
    %orig(wrapped);
}
// Text JavaScript puts in the box (the "value" prop) never comes back through
// onChangeText. Emote autocomplete does this: typing ":b" and picking
// Binoculars left the draft at ":b" (or at the emote typed before), so your
// line got that emote's width (issue #34: too small, or far too big).
- (void)setValue:(id)value {
    if ([value isKindOfClass:NSString.class]) twab_noteDraftText(value);
    %orig;
}
%end

%hook SRWebSocket
- (BOOL)sendString:(NSString *)string error:(NSError **)error {
    if ([string isKindOfClass:NSString.class] && [string containsString:@"PRIVMSG #"])
        twab_noteSentLine(string);
    else if ([string isKindOfClass:NSString.class] && [string containsString:@"user-emote-entitlements-v1."])
        twab_noteGrantSubscription(self, string);
    else if ([string isKindOfClass:NSString.class] && [string containsString:@"\"unsubscribe\""])
        twab_noteUnsubscribed(string);
    return %orig;
}
%end

// ─── Deferred tokenizer hook ────────────────────────────────────────────────
//
// KMPMCChatMessageTokenizer is a Kotlin/Native class — its ObjC methods are
// registered by the KMP runtime AFTER our %ctor runs, so class_copyMethodList
// returns 0 at init time. We defer the hook to the first IRC frame, by which
// point KMP is fully initialized.

static IMP twab_origTokenizerChar = NULL;
static IMP twab_origTokenizerUtf  = NULL;

static NSArray *twab_hookTokenizerChar(id self, SEL _cmd, NSString *message,
                                        id emoteRanges, id gifRanges,
                                        id bitsConfig, id options, id currentUser) {
    NSArray *tokens = ((NSArray *(*)(id, SEL, NSString *, id, id, id, id, id))
                       twab_origTokenizerChar)(self, _cmd, message, emoteRanges,
                                               gifRanges, bitsConfig, options, currentUser);
    if (![tweakDefaults boolForKey:TWABKeyEmotesEnabled]) return tokens;
    NSArray *result = twab_markWideEmotes(twab_injectEmoteTokens(tokens));
    static _Atomic int logsChar;  // no chat text in logs: length only
    if (atomic_fetch_add(&logsChar, 1) < 20)
        os_log(OS_LOG_DEFAULT, "[TWAB-Chat] tokenizerChar message of %lu chars: tokens in=%lu out=%lu",
               (unsigned long)message.length, (unsigned long)tokens.count, (unsigned long)result.count);
    return result;
}

static NSArray *twab_hookTokenizerUtf(id self, SEL _cmd, NSString *message,
                                       id emoteRanges, id gifRanges,
                                       id bitsConfig, id options, id currentUser) {
    NSArray *tokens = ((NSArray *(*)(id, SEL, NSString *, id, id, id, id, id))
                       twab_origTokenizerUtf)(self, _cmd, message, emoteRanges,
                                              gifRanges, bitsConfig, options, currentUser);
    if (![tweakDefaults boolForKey:TWABKeyEmotesEnabled]) return tokens;
    NSArray *result = twab_markWideEmotes(twab_injectEmoteTokens(tokens));
    static _Atomic int logsUtf;  // no chat text in logs: length only
    if (atomic_fetch_add(&logsUtf, 1) < 20)
        os_log(OS_LOG_DEFAULT, "[TWAB-Chat] tokenizerUtf message of %lu chars: tokens in=%lu out=%lu",
               (unsigned long)message.length, (unsigned long)tokens.count, (unsigned long)result.count);
    return result;
}

static void twab_setupTokenizerHook(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = objc_getClass("KMPMCChatMessageTokenizer");
        if (!cls) return;
        SEL selC = @selector(tokenizeMessageWithCharacterRangesMessage:sortedEmoteRanges:sortedGifRanges:bitsConfig:options:currentUser:);
        SEL selU = @selector(tokenizeMessageWithUtf8RangesMessage:sortedEmoteRanges:sortedGifRanges:bitsConfig:options:currentUser:);
        Method mC = class_getInstanceMethod(cls, selC);
        Method mU = class_getInstanceMethod(cls, selU);
        if (mC) twab_origTokenizerChar = method_setImplementation(mC, (IMP)twab_hookTokenizerChar);
        if (mU) twab_origTokenizerUtf  = method_setImplementation(mU, (IMP)twab_hookTokenizerUtf);
        os_log(OS_LOG_DEFAULT, "[TWAB-Chat] deferred tokenizer hook char=%d utf=%d",
               mC != NULL, mU != NULL);

    });
}

static BOOL twab_classImplements(Class cls, SEL sel) {
    unsigned int n = 0;
    Method *methods = class_copyMethodList(cls, &n);
    BOOL found = NO;
    for (unsigned int i = 0; i < n && !found; i++) found = method_getName(methods[i]) == sel;
    free(methods);
    return found;
}

// ─── VOD chat replay ─────────────────────────────────────────────────────────
// Replay comments come from the SkylineVodChatReplayComments GQL query, not IRC:
// video.comments.edges[].node.message.fragments[{text, emote{id, emoteID}}].
// Split plain-text fragments at 7TV/BTTV/FFZ words into emote fragments carrying
// the same fake ids live chat uses (their images are already rewritten). A VOD
// has no IRC room, so the owner's channel id is looked up once per video and its
// emote set loaded.

static NSMutableDictionary<NSString *, NSString *> *twab_replayOwners(void) {  // video id -> owner id
    static NSMutableDictionary *d; static dispatch_once_t o; dispatch_once(&o, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}

// The video id from the request (RN: "id"; native: "videoID"/"videoId"). Later
// cursor pages may omit it, so the last one seen is kept as a fallback.
static NSString *twab_replayLastVideoId;
static NSString *twab_replayVideoId(NSURLRequest *request) {
    id body = request.HTTPBody.length ? [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:0 error:nil] : nil;
    for (id op in ([body isKindOfClass:NSArray.class] ? body : (body ? @[body] : @[]))) {
        NSDictionary *vars = [op isKindOfClass:NSDictionary.class] && [op[@"variables"] isKindOfClass:NSDictionary.class] ? op[@"variables"] : nil;
        for (NSString *k in @[@"videoID", @"videoId", @"id"]) {
            id v = vars[k];
            if ([v isKindOfClass:NSNumber.class]) v = [v stringValue];
            if ([v isKindOfClass:NSString.class] && [v length]) { @synchronized (twab_replayOwners()) { twab_replayLastVideoId = v; } return v; }
        }
    }
    @synchronized (twab_replayOwners()) { return twab_replayLastVideoId; }
}

// A comment node's fragment list and its key: native "message.messageFragments",
// RN "message.fragments".
static NSMutableDictionary *twab_replayFragmentsOwner(id node, NSString **keyOut) {
    if (![node isKindOfClass:NSMutableDictionary.class]) return nil;
    id msg = node[@"message"];
    if (![msg isKindOfClass:NSMutableDictionary.class]) return nil;
    for (NSString *k in @[@"messageFragments", @"fragments"])
        if ([msg[k] isKindOfClass:NSArray.class]) { if (keyOut) *keyOut = k; return msg; }
    return nil;
}

// Blocking (bg caller): the VOD owner's channel id, cached per video.
static NSString *twab_replayOwnerId(NSURLRequest *original, NSString *videoId) {
    @synchronized (twab_replayOwners()) { NSString *c = twab_replayOwners()[videoId]; if (c) return c; }
    NSString *safe = [[videoId componentsSeparatedByCharactersInSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet] componentsJoinedByString:@""];
    if (!safe.length) return nil;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://gql.twitch.tv/gql"]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 4;
    for (NSString *h in @[@"Client-Id", @"Authorization", @"X-Device-Id", @"User-Agent"]) {
        NSString *v = [original valueForHTTPHeaderField:h];
        if (v) [req setValue:v forHTTPHeaderField:h];
    }
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{ @"query": [NSString stringWithFormat:@"query{video(id:\"%@\"){owner{id}}}", safe] } options:0 error:nil];
    __block NSString *owner = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[twab_emoteAPISession() dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
        // A deleted or unlisted VOD answers "video": null.
        owner = twab_digString(j, @[@"data", @"video", @"owner", @"id"]);
        dispatch_semaphore_signal(done);
    }] resume];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)5 * NSEC_PER_SEC));
    if (owner) @synchronized (twab_replayOwners()) { twab_replayOwners()[videoId] = owner; }
    return owner;
}

// Rebuild one comment's fragments with emote fragments for custom words. The
// message text stays byte-identical (only split), so Twitch's own emotes keep
// their offsets; ours get from/to (inclusive end, as Twitch's "emoteID;from;to"
// ids) into the same concatenated text, counted in UTF-8 bytes like Twitch's
// replay offsets (unlike IRC's code points): "ку" is 0 to 3, not 0 to 1.
static NSUInteger twab_utf8Length(NSString *s) { return [s lengthOfBytesUsingEncoding:NSUTF8StringEncoding]; }
static NSMutableArray *twab_replaySplitFragments(NSArray *frags, NSString *room, NSDictionary *emoteTemplate, BOOL *changed) {
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:frags.count];
    NSUInteger pos = 0;  // bytes into the whole message
    BOOL prevEmote = NO;  // the last word was an emote (ours or Twitch's)
    NSUInteger removed = 0;  // spaces taken out before zero-width emotes
    // Emote offsets after a removed space move back by `removed`.
    NSDictionary *(^shiftEmote)(NSDictionary *) = ^NSDictionary *(NSDictionary *em) {
        if (!removed) return em;
        NSMutableDictionary *m = [em mutableCopy];
        for (NSString *k in @[@"from", @"to"])
            if ([m[k] isKindOfClass:NSNumber.class]) m[k] = @([m[k] integerValue] - (NSInteger)removed);
        NSArray *parts = [m[@"id"] isKindOfClass:NSString.class] ? [m[@"id"] componentsSeparatedByString:@";"] : nil;
        if (parts.count == 3)
            m[@"id"] = [NSString stringWithFormat:@"%@;%ld;%ld", parts[0],
                        (long)([parts[1] integerValue] - (NSInteger)removed), (long)([parts[2] integerValue] - (NSInteger)removed)];
        return m;
    };
    for (id f in frags) {
        if (![f isKindOfClass:NSDictionary.class]) { [out addObject:f]; continue; }
        NSString *text = [f[@"text"] isKindOfClass:NSString.class] ? f[@"text"] : nil;
        NSUInteger textLen = text ? twab_utf8Length(text) : 0;
        if ([f[@"emote"] isKindOfClass:NSDictionary.class] || !text.length) {
            if ([f[@"emote"] isKindOfClass:NSDictionary.class]) {
                prevEmote = YES;
                if (removed) {
                    NSMutableDictionary *mf = [f mutableCopy];
                    mf[@"emote"] = shiftEmote(f[@"emote"]);
                    [out addObject:mf]; pos += textLen;
                    *changed = YES;
                    continue;
                }
            }
            [out addObject:f]; pos += textLen; continue;
        }
        NSArray<NSString *> *words = [text componentsSeparatedByString:@" "];
        NSMutableString *pending = [NSMutableString string];
        BOOL any = NO;
        NSMutableDictionary *(^textFrag)(NSString *) = ^NSMutableDictionary *(NSString *t) {
            NSMutableDictionary *m = [f mutableCopy];
            m[@"text"] = t;
            m[@"emote"] = [NSNull null];
            return m;
        };
        NSUInteger cursor = pos;  // byte position of the current word
        for (NSUInteger i = 0; i < words.count; i++) {
            NSString *word = words[i];
            NSUInteger wordLen = twab_utf8Length(word);
            NSString *fake = wordLen ? twab_fakeIdForWord_inRoom(word, room) : nil;
            if (!fake) {
                if (wordLen) prevEmote = NO;
                [pending appendString:word];
                if (i + 1 < words.count) [pending appendString:@" "];
            } else {
                any = YES;
                // Zero-width emote right after an emote: the space between
                // is taken out (later emote offsets move back by one);
                // Tweak.x gives it no room and draws it over the emote before.
                // (Not a stand-in character: Twitch counts offsets in a way
                // that made U+2060 shift the emote by two.)
                if (twab_isZeroWidthEmoteId(fake)) {
                    BOOL join = prevEmote && [pending hasSuffix:@" "];
                    if (join) {
                        [pending deleteCharactersInRange:NSMakeRange(pending.length - 1, 1)];
                        removed++;
                    }
                    static int zwLogs;
                    if (zwLogs < 6) {
                        zwLogs++;
                        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] replay zero-width %{public}@: %{public}s (after emote %d, space before %d, word %lu of fragment)",
                               fake, join ? "joined" : "left apart", prevEmote, [pending hasSuffix:@" "] || join,
                               (unsigned long)i);
                    }
                }
                prevEmote = YES;
                if (pending.length) { [out addObject:textFrag([pending copy])]; [pending setString:@""]; }
                NSMutableDictionary *emote = [emoteTemplate mutableCopy] ?: [NSMutableDictionary dictionary];
                NSUInteger from = cursor - removed, to = cursor - removed + wordLen - 1;
                NSString *replayId = [TWAB_REPLAY_ID_PREFIX stringByAppendingString:fake];
                emote[@"id"] = [NSString stringWithFormat:@"%@;%lu;%lu", replayId, (unsigned long)from, (unsigned long)to];
                emote[@"emoteID"] = replayId;
                if (emote[@"from"] || emoteTemplate) emote[@"from"] = @(from);
                if (emote[@"to"] || emoteTemplate) emote[@"to"] = @(to);
                if ([emote objectForKey:@"setID"]) emote[@"setID"] = [NSNull null];
                NSMutableDictionary *ef = [f mutableCopy];
                ef[@"text"] = word;
                ef[@"emote"] = emote;
                [out addObject:ef];
                if (i + 1 < words.count) [pending appendString:@" "];
            }
            cursor += wordLen + 1;  // the space separator
        }
        pos += textLen;
        if (!any) { [out addObject:f]; continue; }
        if (pending.length) [out addObject:textFrag([pending copy])];
        *changed = YES;
    }
    return out;
}

// ─── Replay wide-emote lookup ───────────────────────────────────────────────
// Replay lines are laid out natively ("name: message" with each emote as an
// attachment). Tweak.x asks, per attachment, which emote it is: we key each
// injected comment by name + emote count + its text without emotes/spaces,
// and keep its emote ids in order ("" for Twitch's own emotes).
static NSCache *twab_replayEmoteMap(void) {
    static NSCache *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [NSCache new]; c.countLimit = 3000; });
    return c;
}

static NSString *twab_squeeze(NSString *s) {
    NSMutableString *m = [NSMutableString stringWithCapacity:s.length];
    [s enumerateSubstringsInRange:NSMakeRange(0, s.length) options:NSStringEnumerationByComposedCharacterSequences
                       usingBlock:^(NSString *ch, NSRange r, NSRange er, BOOL *stop) {
        if ([ch rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location == NSNotFound &&
            ![ch isEqualToString:@"￼"] && ![ch isEqualToString:@"﻿"] &&
            ![ch isEqualToString:@"⁠"])  // zero-width join mark (Twitch may drop it)
            [m appendString:ch];
    }];
    return m;
}

NSString *twab_replayLineKey(NSString *name, NSUInteger emoteCount, NSString *text) {
    return [NSString stringWithFormat:@"%@|%lu|%@", name.lowercaseString ?: @"", (unsigned long)emoteCount, twab_squeeze(text ?: @"")];
}

static void twab_recordReplayLine(NSDictionary *node, NSArray *frags) {
    NSMutableArray *ids = [NSMutableArray array];
    NSMutableString *text = [NSMutableString string];
    BOOL ours = NO;
    for (id f in frags) {
        if (![f isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *em = [f[@"emote"] isKindOfClass:NSDictionary.class] ? f[@"emote"] : nil;
        if (em) {
            NSString *eid = [em[@"emoteID"] isKindOfClass:NSString.class] ? em[@"emoteID"] : @"";
            BOOL mine = twab_entryForFakeId(eid) != nil;
            ours |= mine;
            [ids addObject:mine ? eid : @""];
        } else if ([f[@"text"] isKindOfClass:NSString.class]) {
            [text appendString:f[@"text"]];
        }
    }
    if (!ours) return;
    NSDictionary *who = [node[@"commenter"] isKindOfClass:NSDictionary.class] ? node[@"commenter"] : nil;
    for (NSString *k in @[@"displayName", @"login", @"name"]) {
        NSString *name = [who[k] isKindOfClass:NSString.class] ? who[k] : nil;
        if (name.length) [twab_replayEmoteMap() setObject:ids forKey:twab_replayLineKey(name, ids.count, text)];
    }
}

// Emote ids for a laid-out replay line (see above), or nil.
NSArray<NSString *> *twab_replayEmoteIds(NSString *key) {
    return [twab_replayEmoteMap() objectForKey:key];
}

extern void twab_cosmeticsNoteReplay(NSArray<NSDictionary *> *commenters, NSTimeInterval seconds);  // TWABCosmetics.m

void twab_injectReplayEmotes(NSData *data, NSURLRequest *request, void (^done)(NSData *out)) {
    if (![tweakDefaults boolForKey:TWABKeyEmotesEnabled] || !data.length) { done(data); return; }
    NSString *videoId = twab_replayVideoId(request);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *room = videoId ? twab_replayOwnerId(request, videoId) : nil;
        if (room) {
            twab_loadChannelEmotes(room);
            // First page of a VOD can beat the channel set; give it a moment.
            // For 7TV's answer: BTTV and FFZ are often in over a second sooner.
            for (int i = 0; i < 25 && !twab_7tvIsIn(room); i++) usleep(100000);
        }
        id root = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
        NSUInteger touched = 0;
        NSMutableArray<NSDictionary *> *commenters = [NSMutableArray array];
        // Type-checked walk: error pages carry `"comments": null` (NSNull).
        id (^dictAt)(id, NSString *) = ^id(id obj, NSString *key) {
            id v = [obj isKindOfClass:NSDictionary.class] ? obj[key] : nil;
            return [v isKindOfClass:NSDictionary.class] ? v : nil;
        };
        for (id op in ([root isKindOfClass:NSArray.class] ? root : (root ? @[root] : @[]))) {
            id comments = dictAt(dictAt(dictAt(op, @"data"), @"video"), @"comments");
            NSArray *edges = [comments[@"edges"] isKindOfClass:NSArray.class] ? comments[@"edges"] : nil;
            if (!edges) continue;
            // A real Twitch emote on the page gives the exact emote shape.
            static NSDictionary *knownEmote;  // remembered across pages
            NSDictionary *emoteTemplate = nil;
            BOOL typed = NO;
            for (id e in edges) {
                NSString *key = nil;
                NSMutableDictionary *owner = twab_replayFragmentsOwner(dictAt(e, @"node"), &key);
                for (id f in (key ? owner[key] : nil)) {
                    if (![f isKindOfClass:NSDictionary.class]) continue;
                    if (f[@"__typename"]) typed = YES;
                    if (!emoteTemplate && [f[@"emote"] isKindOfClass:NSDictionary.class]) emoteTemplate = f[@"emote"];
                }
                if (emoteTemplate) break;
            }
            if (emoteTemplate && !knownEmote) knownEmote = emoteTemplate;
            if (!emoteTemplate) emoteTemplate = knownEmote;
            // Every field the native query asks for has to be there, even when
            // null: without setID Twitch rejected the whole page and asked
            // again after 2, 4, 8, 16, 32 s, so chat stayed empty meanwhile.
            if (!emoteTemplate && typed) emoteTemplate = @{ @"__typename": @"EmbeddedEmote", @"setID": [NSNull null] };
            for (id e in edges) {
                NSDictionary *who = dictAt(dictAt(e, @"node"), @"commenter");
                if (who) [commenters addObject:who];
                NSString *key = nil;
                NSMutableDictionary *msg = twab_replayFragmentsOwner(dictAt(e, @"node"), &key);
                if (!msg || !key) continue;
                BOOL changed = NO;
                NSMutableArray *rebuilt = twab_replaySplitFragments(msg[key], room, emoteTemplate, &changed);
                if (changed) { msg[key] = rebuilt; touched++; twab_recordReplayLine(dictAt(e, @"node"), rebuilt); }
            }
        }
        if (commenters.count) twab_cosmeticsNoteReplay(commenters, 1.5);
        NSData *out = touched ? ([NSJSONSerialization dataWithJSONObject:root options:0 error:nil] ?: data) : data;
        static int logs = 0;
        if (logs < 20) { logs++;
            os_log(OS_LOG_DEFAULT, "[TWAB-Emote] replay video=%{public}@ room=%{public}@: emotes added to %lu comments",
                   videoId ?: @"?", room ?: @"?", (unsigned long)touched);
        }
        done(out);
    });
}

%ctor {
    %init;
    if (objc_getClass("__NSURLSessionWebSocketTask")) %init(PrivateWS);
    Class rnws = objc_getClass("RCTWebSocketModule");
    if (rnws && twab_classImplements(rnws, @selector(webSocket:didReceiveMessageWithString:)))
        %init(RNWSString);
    if (rnws && twab_classImplements(rnws, @selector(webSocket:didReceiveMessage:)))
        %init(RNWSAny);
    os_log(OS_LOG_DEFAULT, "[TWAB-Chat] React Native WebSocket module %{public}s",
           !rnws ? "not present"
           : twab_classImplements(rnws, @selector(webSocket:didReceiveMessageWithString:)) ? "hooked (string)"
           : twab_classImplements(rnws, @selector(webSocket:didReceiveMessage:)) ? "hooked (any)"
           : "present but no receive method found");
    // Tokenizer hook is deferred — see twab_setupTokenizerHook(), triggered
    // on first IRC frame when KMP runtime has registered its ObjC methods.

    twab_loadGlobalEmotes();
}
