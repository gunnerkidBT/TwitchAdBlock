#import <UIKit/UIKit.h>
#import <os/log.h>
#import <mach/mach.h>
#import <sys/resource.h>
#import "TWABLogTools.h"

extern NSUserDefaults *tweakDefaults;

// ─── Stream requests ─────────────────────────────────────────────────────────
// A playing stream fetches its playlist every couple of seconds; logging each
// one made up 84% of a Send Logs file and pushed everything useful out of the
// line limit. Now: master playlists in full (they mark a stream opening), the
// first request of each kind per stream, and a once-a-minute count of the rest.

static NSString *twab_reqPathKind(NSURL *url) {
    NSString *path = url.path ?: @"";
    // Also /api/v2/channel/hls/, which some channels use (32.5).
    if ([url.host hasPrefix:@"usher."] && [path containsString:@"/channel/hls/"]) return @"live master playlist";
    if ([url.host hasPrefix:@"usher."] && [path containsString:@"/vod/"]) return @"VOD master playlist";
    if ([path hasPrefix:@"/v1/playlist/"]) return @"playlist";
    if ([path hasPrefix:@"/v1/segment/"]) return @"segment";
    if ([path isEqualToString:@"/probe"]) return @"probe";
    if ([path hasSuffix:@".m3u8"]) return @"m3u8";
    if ([path hasSuffix:@".ts"] || [path hasSuffix:@".mp4"]) return @"media";
    NSArray *comps = path.pathComponents;
    return comps.count > 1 ? comps[1] : @"/";
}

// "528dec080f32.j.cloudfront.hls.ttvnw.net" -> "*.j.cloudfront.hls.ttvnw.net"
static NSString *twab_reqHostKind(NSString *host) {
    if (!host.length) return @"?";
    NSRange dot = [host rangeOfString:@"."];
    if (dot.location == NSNotFound) return host;
    NSString *first = [host substringToIndex:dot.location];
    BOOL hexy = first.length >= 8 &&
        [first rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet]].location == NSNotFound;
    BOOL numbered = [first rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet].location != NSNotFound &&
                    [host hasSuffix:@".playlist.ttvnw.net"];
    return hexy || numbered ? [@"*" stringByAppendingString:[host substringFromIndex:dot.location]] : host;
}

static NSMutableDictionary<NSString *, NSNumber *> *twab_reqCounts;   // since the last summary
static NSMutableSet<NSString *> *twab_reqSeen;                        // kinds logged this stream
static CFAbsoluteTime twab_reqLastSummary;
static NSString *twab_streamName;                                     // "live xqc" / "VOD 123"
static CFAbsoluteTime twab_streamStart;
static double twab_streamCPUStart;

// CPU time the whole app has used since launch (Twitch plus TwitchMods), in
// seconds. The kernel keeps this count anyway; reading it costs nothing.
static double twab_cpuSeconds(void) {
    struct rusage ru;
    if (getrusage(RUSAGE_SELF, &ru) != 0) return 0;
    return ru.ru_utime.tv_sec + ru.ru_stime.tv_sec + (ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) / 1e6;
}

// "CPU 41 s (13.2 s per minute)": per minute of wall time, so streams of
// different lengths compare. 60 s per minute = one core busy the whole time.
static NSString *twab_cpuSummary(double cpu, double wall) {
    return [NSString stringWithFormat:@"CPU %.0f s (%.1f s per minute)", cpu, wall > 1 ? cpu / wall * 60 : 0];
}
static NSUInteger twab_streamProxied, twab_streamNotRouted, twab_streamAdPlaylists;
static NSUInteger twab_streamPlaylists, twab_streamChecked;  // requested, and read for ads
static NSUInteger twab_streamStalls, twab_streamBehind;
static double twab_streamStallSeconds;

// "stalls 2 (3.4 s), fell behind 1"
static NSString *twab_playSummaryLocked(void) {
    return [NSString stringWithFormat:@"stalls %lu (%.1f s), fell behind %lu",
            (unsigned long)twab_streamStalls, twab_streamStallSeconds, (unsigned long)twab_streamBehind];
}

// "with ad markers 0 (61 of 61 playlists checked)", or that nothing was checked:
// a plain 0 looked ad-free with the proxy off, when no playlist had been read.
static NSString *twab_adSummaryLocked(void) {
    if (!twab_streamChecked) return @"ads not checked (no playlist went through a proxy)";
    return [NSString stringWithFormat:@"with ad markers %lu (%lu of %lu playlists checked)",
            (unsigned long)twab_streamAdPlaylists, (unsigned long)twab_streamChecked,
            (unsigned long)MAX(twab_streamPlaylists, twab_streamChecked)];
}

static NSObject *twab_reqLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [NSObject new];
        twab_reqCounts = [NSMutableDictionary dictionary];
        twab_reqSeen = [NSMutableSet set];
        twab_reqLastSummary = CFAbsoluteTimeGetCurrent();
    });
    return lock;
}

// Caller holds the lock.
static void twab_flushRequestSummaryLocked(void) {
    if (twab_reqCounts.count) {
        NSMutableArray *parts = [NSMutableArray array];
        for (NSString *k in [twab_reqCounts keysSortedByValueUsingSelector:@selector(compare:)].reverseObjectEnumerator)
            [parts addObject:[NSString stringWithFormat:@"%@ %@", twab_reqCounts[k], k]];
        os_log(OS_LOG_DEFAULT, "[TWAB-URL] last %.0f s, more of the same: %{public}@",
               CFAbsoluteTimeGetCurrent() - twab_reqLastSummary, [parts componentsJoinedByString:@"; "]);
        [twab_reqCounts removeAllObjects];
    }
    twab_reqLastSummary = CFAbsoluteTimeGetCurrent();
}

static void twab_endStreamLocked(NSString *why) {
    twab_flushRequestSummaryLocked();
    if (!twab_streamName) return;
    double wall = CFAbsoluteTimeGetCurrent() - twab_streamStart;
    os_log(OS_LOG_DEFAULT, "[TWAB-Stream] left %{public}@ after %.0f s (%{public}s): requests via proxy %lu, not routed %lu, %{public}@, %{public}@, %{public}@",
           twab_streamName, wall, why.UTF8String,
           (unsigned long)twab_streamProxied, (unsigned long)twab_streamNotRouted, twab_adSummaryLocked(), twab_playSummaryLocked(),
           twab_cpuSummary(twab_cpuSeconds() - twab_streamCPUStart, wall));
    twab_streamName = nil;
    // The emote image counts are header-only (not logged as they change), so
    // a report sent after a relaunch lost them; keep one copy per stream.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (NSString *line in twab_statusLines())
            if ([line hasPrefix:@"Emote images:"])
                os_log(OS_LOG_DEFAULT, "[TWAB-Status] at stream end, %{public}@", line);
    });
}

void twab_logRequest(NSString *via, NSURL *url) {
    if (!url.host) return;
    NSString *pathKind = twab_reqPathKind(url);
    BOOL master = [pathKind hasSuffix:@"master playlist"];
    @synchronized (twab_reqLock()) {
        BOOL proxied = [via hasPrefix:@"routed"], notRouted = [via hasPrefix:@"NOT"];
        if (master) {
            NSString *name = [pathKind hasPrefix:@"live"]
                ? [@"live " stringByAppendingString:url.lastPathComponent.stringByDeletingPathExtension]
                : [@"VOD " stringByAppendingString:url.lastPathComponent.stringByDeletingPathExtension];
            // Several hooks see the same master request; one stream per name.
            if (![name isEqualToString:twab_streamName]) {
                twab_endStreamLocked(@"opened another");
                twab_streamName = name;
                twab_streamStart = CFAbsoluteTimeGetCurrent();
                twab_streamCPUStart = twab_cpuSeconds();
                twab_streamProxied = twab_streamNotRouted = twab_streamAdPlaylists = 0;
                twab_streamPlaylists = twab_streamChecked = 0;
                twab_streamStalls = twab_streamBehind = 0;
                twab_streamStallSeconds = 0;
                [twab_reqSeen removeAllObjects];
                os_log(OS_LOG_DEFAULT, "[TWAB-Stream] opened %{public}@", name);
            }
        }
        if (proxied) twab_streamProxied++;
        if (notRouted) twab_streamNotRouted++;
        // Every playlist passes this hook first, whether it is then routed or not.
        if ([via isEqualToString:@"__NSURLSessionLocal"] && [pathKind isEqualToString:@"playlist"]) twab_streamPlaylists++;
        NSString *kind = [NSString stringWithFormat:@"%@ %@ %@", via, pathKind, twab_reqHostKind(url.host)];
        if (master || notRouted || ![twab_reqSeen containsObject:kind]) {
            [twab_reqSeen addObject:kind];
            os_log(OS_LOG_DEFAULT, "[TWAB-URL] %{public}@ %{public}@ host=%{public}@%{public}s",
                   via, pathKind, url.host, master || notRouted ? "" : " (first this stream; more are counted)");
        } else {
            twab_reqCounts[kind] = @(twab_reqCounts[kind].unsignedIntegerValue + 1);
        }
        if (CFAbsoluteTimeGetCurrent() - twab_reqLastSummary >= 60) twab_flushRequestSummaryLocked();
    }
}

void twab_notePlaylistChecked(BOOL hasAds) {
    @synchronized (twab_reqLock()) {
        twab_streamChecked++;
        if (hasAds) twab_streamAdPlaylists++;
    }
}

void twab_notePlayerStall(double seconds) {
    @synchronized (twab_reqLock()) {
        twab_streamStalls++;
        twab_streamStallSeconds += seconds;
    }
}

void twab_notePlayerBehind(void) {
    @synchronized (twab_reqLock()) { twab_streamBehind++; }
}

// ─── Session events ──────────────────────────────────────────────────────────

static NSString *const TWABCleanExitKey = @"twab.log.cleanExit";

static unsigned long twab_memoryMB(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return (unsigned long)(info.phys_footprint / (1024 * 1024));
}

// Switch values (NSNumber, TW… keys) as last seen, to log what changed.
// Plus the text settings that are plain picks (server country, launch
// tab, quality); never the custom proxy address or channel lists.
static NSDictionary<NSString *, id> *twab_settingsSnapshot(void) {
    static NSSet *textKeys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        textKeys = [NSSet setWithObjects:@"TWPreferredProxy", @"TWLaunchTab", @"TWLaunchSubTab",
                    @"TWDefaultQuality", @"TWDefaultQualityCellular", nil];
    });
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [tweakDefaults.dictionaryRepresentation enumerateKeysAndObjectsUsingBlock:^(NSString *k, id v, BOOL *stop) {
        if (![k hasPrefix:@"TW"]) return;
        if ([v isKindOfClass:NSNumber.class] || ([v isKindOfClass:NSString.class] && [textKeys containsObject:k]))
            d[k] = v;
    }];
    return d;
}

__attribute__((constructor)) static void twab_logToolsInit(void) {
    NSUserDefaults *std = NSUserDefaults.standardUserDefaults;
    // Crash hint: set NO while the app is in front, YES once it goes to the
    // background. Still NO at the next launch = it ended while in front
    // (a crash, or iOS killing it), which logs can't show otherwise.
    id clean = [std objectForKey:TWABCleanExitKey];
    if (clean && ![clean boolValue])
        os_log(OS_LOG_DEFAULT, "[TWAB-Launch] the previous session ended while the app was open (likely a crash or out of memory)");
    [std setBool:NO forKey:TWABCleanExitKey];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    NSOperationQueue *main = NSOperationQueue.mainQueue;
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:main usingBlock:^(NSNotification *n) {
        [std setBool:YES forKey:TWABCleanExitKey];
        @synchronized (twab_reqLock()) { twab_endStreamLocked(@"app went to the background"); }
    }];
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:main usingBlock:^(NSNotification *n) {
        [std setBool:NO forKey:TWABCleanExitKey];
    }];
    [nc addObserverForName:UIApplicationWillTerminateNotification object:nil queue:main usingBlock:^(NSNotification *n) {
        [std setBool:YES forKey:TWABCleanExitKey];
    }];
    [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification object:nil queue:main usingBlock:^(NSNotification *n) {
        os_log(OS_LOG_DEFAULT, "[TWAB-Memory] iOS low-memory warning, app using %lu MB", twab_memoryMB());
    }];

    // Settings changed during the session: the report's header shows the
    // values at the end, which can mislead if something was flipped midway.
    dispatch_async(dispatch_get_main_queue(), ^{
        __block NSDictionary *last = twab_settingsSnapshot();
        [nc addObserverForName:NSUserDefaultsDidChangeNotification object:tweakDefaults queue:main usingBlock:^(NSNotification *n) {
            NSDictionary *now = twab_settingsSnapshot();
            NSMutableArray *changes = [NSMutableArray array];
            NSMutableSet *keys = [NSMutableSet setWithArray:last.allKeys];
            [keys addObjectsFromArray:now.allKeys];
            for (NSString *k in [keys.allObjects sortedArrayUsingSelector:@selector(compare:)])
                if (![last[k] isEqual:now[k]])
                    [changes addObject:[NSString stringWithFormat:@"%@ %@ -> %@", k, last[k] ?: @"unset", now[k] ?: @"unset"]];
            last = now;
            if (changes.count && changes.count <= 12)
                os_log(OS_LOG_DEFAULT, "[TWAB-Settings] changed: %{public}@", [changes componentsJoinedByString:@", "]);
        }];
    });
}

// ─── Status snapshot ─────────────────────────────────────────────────────────

static NSMutableArray<NSArray *> *twab_statusProviders(void) {  // @[name, block]
    static NSMutableArray *a;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ a = [NSMutableArray array]; });
    return a;
}

static void twab_statusAdd(NSString *name, NSString *(^provider)(void), BOOL logChanges) {
    if (!name || !provider) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [twab_statusProviders() addObject:@[name, [provider copy], @(logChanges)]];
    });
}

void twab_statusRegister(NSString *name, NSString *(^provider)(void)) { twab_statusAdd(name, provider, YES); }
void twab_statusRegisterHeaderOnly(NSString *name, NSString *(^provider)(void)) { twab_statusAdd(name, provider, NO); }

NSArray<NSString *> *twab_statusLines(void) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSArray *p in twab_statusProviders()) {
        NSString *(^block)(void) = p[1];
        NSString *text = nil;
        @try { text = block(); } @catch (NSException *e) { text = [@"(error) " stringByAppendingString:e.reason ?: @"?"]; }
        if (text.length) [out addObject:[NSString stringWithFormat:@"%@: %@", p[0], text]];
    }
    return out;
}

void twab_logStatusChanges(void) {
    static NSMutableDictionary<NSString *, NSString *> *last;
    if (!last) last = [NSMutableDictionary dictionary];
    for (NSArray *p in twab_statusProviders()) {
        if (![p[2] boolValue]) continue;  // header only
        NSString *(^block)(void) = p[1];
        NSString *text = nil;
        @try { text = block(); } @catch (NSException *e) { text = nil; }
        if (!text.length || [last[p[0]] isEqualToString:text]) continue;
        last[p[0]] = text;
        os_log(OS_LOG_DEFAULT, "[TWAB-Status] %{public}@: %{public}@", p[0], text);
    }
}

// The screen the viewer is on: class names of the visible view controllers.
static UIViewController *twab_topVC(UIViewController *vc, NSUInteger depth) {
    if (!vc || depth > 12) return vc;
    if (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed)
        return twab_topVC(vc.presentedViewController, depth + 1);
    if ([vc isKindOfClass:UITabBarController.class])
        return twab_topVC(((UITabBarController *)vc).selectedViewController, depth + 1);
    if ([vc isKindOfClass:UINavigationController.class])
        return twab_topVC(((UINavigationController *)vc).topViewController, depth + 1);
    return vc;
}

static NSString *twab_screenName(void) {
    UIWindow *key = nil;
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
        if (![sc isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)sc).windows) if (w.isKeyWindow) key = w;
    }
    UIViewController *top = twab_topVC(key.rootViewController, 0);
    if (!top) return @"?";
    NSString *name = NSStringFromClass(top.class);
    // Swift names: "Twitch.ChannelViewController" reads better than the mangled form.
    NSRange dot = [name rangeOfString:@"." options:NSBackwardsSearch];
    return dot.location != NSNotFound ? [name substringFromIndex:dot.location + 1] : name;
}

// Set as the tweak loads, which is within a few ms of the app starting.
static CFAbsoluteTime twab_loadTime;

__attribute__((constructor)) static void twab_statusInit(void) {
    twab_loadTime = CFAbsoluteTimeGetCurrent();
    twab_statusRegisterHeaderOnly(@"App", ^NSString *{
        NSString *thermal = @[@"normal", @"fair", @"serious", @"critical"][MIN((NSUInteger)NSProcessInfo.processInfo.thermalState, 3u)];
        return [NSString stringWithFormat:@"%lu MB, heat %@, %@ since launch, on screen %@", twab_memoryMB(), thermal,
                twab_cpuSummary(twab_cpuSeconds(), CFAbsoluteTimeGetCurrent() - twab_loadTime), twab_screenName()];
    });
    twab_statusRegisterHeaderOnly(@"Stream", ^NSString *{
        @synchronized (twab_reqLock()) {
            if (!twab_streamName) return @"none open";
            double wall = CFAbsoluteTimeGetCurrent() - twab_streamStart;
            return [NSString stringWithFormat:@"%@ for %.0f s, requests via proxy %lu, not routed %lu, %@, %@, %@",
                    twab_streamName, wall,
                    (unsigned long)twab_streamProxied, (unsigned long)twab_streamNotRouted,
                    twab_adSummaryLocked(), twab_playSummaryLocked(), twab_cpuSummary(twab_cpuSeconds() - twab_streamCPUStart, wall)];
        }
    });
    // Screen changes as they happen (cheap: checked once a second, logged on change).
    static NSString *lastScreen;
    static dispatch_source_t timer;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), 1 * NSEC_PER_SEC, NSEC_PER_SEC / 2);
    dispatch_source_set_event_handler(timer, ^{
        if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
        NSString *now = twab_screenName();
        if ([now isEqualToString:lastScreen]) return;
        lastScreen = now;
        os_log(OS_LOG_DEFAULT, "[TWAB-Screen] now on %{public}@", now);
    });
    dispatch_resume(timer);
}
