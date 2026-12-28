#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <sys/sysctl.h>
#import "SettingsKeys.h"
#import "TWABLogTools.h"

// ─── Send Logs ───────────────────────────────────────────────────────────────
// One button in settings: read this launch's [TWAB…] lines back from the
// system log (OSLogStore, iOS 15+, current process needs no entitlement), put
// a header on top (versions, device, screen, switches), strip anything private
// and hand the file to the share sheet. Nothing is sent anywhere by us.

extern NSUserDefaults *tweakDefaults;

// OSLogEntryLog's getters (OSLog.framework is loaded at runtime, not linked).
@protocol TWABLogEntry <NSObject>
@property (nonatomic, readonly) NSString *composedMessage;
@property (nonatomic, readonly) NSDate *date;
@end

static UIWindow *twab_anyWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows)
            if (w.isKeyWindow) return w;
        UIWindow *first = ((UIWindowScene *)scene).windows.firstObject;
        if (first) return first;
    }
    return nil;
}

// "screen 393x852 @3x, window 393x852, phone, portrait". Also logged by
// Tweak.x at launch and on every window size change (folding / unfolding,
// iPad multitasking, rotation).
NSString *twab_screenSummary(void) {
    UIScreen *screen = UIScreen.mainScreen;
    UIWindow *window = twab_anyWindow();
    CGSize s = screen.bounds.size, w = window.bounds.size;
    NSString *idiom = @"other";
    switch (UIDevice.currentDevice.userInterfaceIdiom) {
        case UIUserInterfaceIdiomPhone: idiom = @"phone"; break;
        case UIUserInterfaceIdiomPad: idiom = @"pad"; break;
        default: break;
    }
    UIInterfaceOrientation o = UIInterfaceOrientationUnknown;
    if ([window.windowScene respondsToSelector:@selector(interfaceOrientation)])
        o = window.windowScene.interfaceOrientation;
    NSString *orient = UIInterfaceOrientationIsLandscape(o) ? @"landscape"
                     : UIInterfaceOrientationIsPortrait(o) ? @"portrait" : @"unknown";
    UITraitCollection *t = window.traitCollection;
    return [NSString stringWithFormat:@"screen %.0fx%.0f @%.0fx, window %.0fx%.0f, %@, %@, size class w%@ h%@",
            s.width, s.height, screen.scale, w.width, w.height, idiom, orient,
            t.horizontalSizeClass == UIUserInterfaceSizeClassRegular ? @"R" : @"C",
            t.verticalSizeClass == UIUserInterfaceSizeClassRegular ? @"R" : @"C"];
}

static NSString *twab_deviceModel(void) {
    size_t size = 0;
    sysctlbyname("hw.machine", NULL, &size, NULL, 0);
    if (!size) return @"?";
    char *buf = malloc(size);
    sysctlbyname("hw.machine", buf, &size, NULL, 0);
    NSString *model = [NSString stringWithUTF8String:buf] ?: @"?";
    free(buf);
    return model;
}

// Proxy logins, tokens and other people's chat messages don't belong in a
// file someone posts on GitHub.
static NSString *twab_redact(NSString *line) {
    static NSArray<NSArray *> *rules;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *raw = @[
            @[@"([A-Za-z][A-Za-z0-9+.-]*://)[^/\\s:@]+:[^/\\s@]+@", @"$1***@"],
            @[@"[^\\s:/@|,\"']+:[^\\s:/@|,\"']+@([A-Za-z0-9.-]+:\\d+)", @"***@$1"],
            @[@"(?i)\\b(token|sig|signature|auth|oauth|password|passwd|secret|key|client-integrity|device_id|device-id|play_session_id|session_id)=[^&\\s\"]+", @"$1=***"],
            @[@"(?i)\\b(OAuth|Bearer) [A-Za-z0-9._-]+", @"$1 ***"],
            @[@"(?i)\\b(Authorization|Client-Integrity|X-Device-Id)\"?\\s*[:=]\\s*\"?[^\\s\",}]+", @"$1: ***"],
            @[@"msg=\"[^\"]*\"", @"msg=\"…\""],
            // Chat lines and the people in them (IRC tags), as a backstop.
            @[@"(PRIVMSG #[^ ]+ :).*", @"$1…"],
            @[@"(?i)\\b(login|display-name|user-id|user-login|target-user-id|target-msg-id)=[^; \\s]+", @"$1=***"],
            // Email addresses and IPv4 addresses (your own proxy, our server list).
            @[@"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}", @"***@***"],
            @[@"\\b(?!127\\.0\\.0\\.1\\b)(?:\\d{1,3}\\.){3}\\d{1,3}\\b", @"x.x.x.x"],
        ];
        NSMutableArray *built = [NSMutableArray array];
        for (NSArray *r in raw) {
            NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:r[0] options:0 error:nil];
            if (re) [built addObject:@[re, r[1]]];
        }
        rules = built;
    });
    NSString *out = line;
    for (NSArray *r in rules)
        out = [r[0] stringByReplacingMatchesInString:out options:0 range:NSMakeRange(0, out.length)
                                        withTemplate:r[1]];
    return out;
}

// When the last read found no [TWAB] lines: how many entries the system log
// held for this process at all (tells "log empty" apart from "nothing of ours").
static NSUInteger twab_lastStoreTotal;

// This launch's [TWAB…] lines, oldest first, at most maxLines (the newest).
// since: only entries from then on (cheap: the system log seeks to it).
static NSArray<NSString *> *twab_collectLogLines(NSUInteger maxLines, NSDate *since, NSString **problem) {
    dlopen("/System/Library/Frameworks/OSLog.framework/OSLog", RTLD_LAZY);
    Class storeCls = NSClassFromString(@"OSLogStore");
    SEL storeSel = sel_registerName("storeWithScope:error:");
    if (!storeCls || ![storeCls respondsToSelector:storeSel]) {
        if (problem) *problem = @"Reading logs needs iOS 15 or later.";
        return nil;
    }
    NSError *err = nil;
    id store = ((id (*)(id, SEL, NSInteger, NSError **))objc_msgSend)(storeCls, storeSel, 1 /* current process */, &err);
    if (!store) {
        if (problem) *problem = err.localizedDescription ?: @"Couldn't open the log.";
        return nil;
    }
    SEL enumSel = sel_registerName("entriesEnumeratorWithOptions:position:predicate:error:");
    NSPredicate *pred = [NSPredicate predicateWithFormat:@"composedMessage CONTAINS %@", @"[TWAB"];
    id position = nil;
    SEL posSel = sel_registerName("positionWithDate:");
    if (since && [store respondsToSelector:posSel])
        position = ((id (*)(id, SEL, NSDate *))objc_msgSend)(store, posSel, since);
    id entries = ((id (*)(id, SEL, NSUInteger, id, id, NSError **))objc_msgSend)(store, enumSel, 0, position, pred, &err);
    if (!entries) {
        if (problem) *problem = err.localizedDescription ?: @"Couldn't read the log.";
        return nil;
    }
    NSDateFormatter *fmt = [NSDateFormatter new];
    fmt.dateFormat = @"HH:mm:ss.SSS";
    NSMutableArray *lines = [NSMutableArray array];
    for (id<TWABLogEntry> entry in entries) {
        NSString *msg = [entry respondsToSelector:@selector(composedMessage)] ? [entry composedMessage] : nil;
        if (![msg containsString:@"[TWAB"]) continue;
        NSDate *date = [entry respondsToSelector:@selector(date)] ? [entry date] : nil;
        if (since && date && [date compare:since] == NSOrderedAscending) continue;
        NSString *line = [NSString stringWithFormat:@"%@ %@", date ? [fmt stringFromDate:date] : @"--", twab_redact(msg)];
        // The system log sometimes hands back the same entries twice, alone
        // or as a block (the four status lines). Lines carry millisecond
        // times, so a repeat among the last few is the same entry.
        if ([(lines.count > 16 ? [lines subarrayWithRange:NSMakeRange(lines.count - 16, 16)] : lines) containsObject:line]) continue;
        [lines addObject:line];
        if (lines.count > maxLines * 2) [lines removeObjectsInRange:NSMakeRange(0, lines.count - maxLines)];
    }
    if (lines.count > maxLines) [lines removeObjectsInRange:NSMakeRange(0, lines.count - maxLines)];
    // Nothing of ours: count what the log does hold for this process, so the
    // report shows whether the system log gave back anything at all.
    NSUInteger total = lines.count;
    if (since) return lines;
    if (!lines.count) {
        id all = ((id (*)(id, SEL, NSUInteger, id, id, NSError **))objc_msgSend)(store, enumSel, 0, nil, nil, NULL);
        for (id e in all) { (void)e; if (++total >= 100000) break; }
    }
    twab_lastStoreTotal = total;
    return lines;
}

// ─── Previous launch ─────────────────────────────────────────────────────────
// The system log only gives back this launch. People often notice a problem,
// close the app and only send logs later (issue #34: a 700-byte file with no
// lines), so each time the app goes to the background its lines are saved, and
// the next report includes the last launch's copy.
static NSString *twab_launchId;

static NSURL *twab_savedLogURL(void) {
    NSURL *caches = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    return [caches URLByAppendingPathComponent:@"TwitchMods-saved-log.txt"];
}

// The last launch's copy, moved aside at launch so this launch's saves don't
// replace it.
static NSURL *twab_previousLogURL(void) {
    NSURL *caches = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    return [caches URLByAppendingPathComponent:@"TwitchMods-previous-log.txt"];
}

static void twab_saveLogLines(void (^done)(void));

static void twab_saveLogForLater(void) {
    UIApplication *app = UIApplication.sharedApplication;
    __block UIBackgroundTaskIdentifier task = [app beginBackgroundTaskWithExpirationHandler:^{
        [app endBackgroundTask:task];
        task = UIBackgroundTaskInvalid;
    }];
    twab_saveLogLines(^{
        dispatch_async(dispatch_get_main_queue(), ^{
            if (task != UIBackgroundTaskInvalid) { [app endBackgroundTask:task]; task = UIBackgroundTaskInvalid; }
        });
    });
}

#ifdef TWAB_FREEZELOG
void twab_saveLogNow(void) { twab_saveLogLines(nil); }  // any thread, main one stuck or not
#endif

static void twab_saveLogLines(void (^done)(void)) {
    // Each save reads only what was logged since the last one and adds it to
    // the kept copy, so saving stays cheap however long the session runs
    // (reading the whole session takes ~30 s; issue #34, battery).
    static dispatch_queue_t q;
    static NSMutableArray<NSString *> *kept;
    static NSDate *lastRead;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("twab.logsave", DISPATCH_QUEUE_SERIAL);
        kept = [NSMutableArray array];
    });
    dispatch_async(q, ^{
        NSDate *now = [NSDate date];
        NSArray *lines = twab_collectLogLines(3000, lastRead, NULL);
        if (lines) lastRead = now;
        if (lines.count) {
            // Saves can overlap by a few entries at the boundary.
            NSArray *tail = kept.count > 64 ? [kept subarrayWithRange:NSMakeRange(kept.count - 64, 64)] : [kept copy];
            for (NSString *line in lines)
                if (![tail containsObject:line]) [kept addObject:line];
            if (kept.count > 3000) [kept removeObjectsInRange:NSMakeRange(0, kept.count - 3000)];
            NSString *body = [NSString stringWithFormat:@"launch %@\nsaved %@\n%@\n", twab_launchId, now,
                              [kept componentsJoinedByString:@"\n"]];
            [body writeToURL:twab_savedLogURL() atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
        if (done) done();
    });
}

__attribute__((constructor)) static void twab_logExportInit(void) {
    twab_launchId = [NSUUID UUID].UUIDString;
    NSFileManager *fm = NSFileManager.defaultManager;
    if ([fm fileExistsAtPath:twab_savedLogURL().path]) {
        [fm removeItemAtURL:twab_previousLogURL() error:nil];
        [fm moveItemAtURL:twab_savedLogURL() toURL:twab_previousLogURL() error:nil];
    }
    // Issue #34: after a long session the system log gave back nothing at all
    // ("entries checked: 0"), so a background save then had nothing either.
    // Save every 2 minutes too; an empty read never replaces a saved copy,
    // and a report with no live lines falls back to this launch's copy.
    static dispatch_source_t timer;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0));
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_SEC), 120 * NSEC_PER_SEC, 30 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
            twab_logStatusChanges();
            twab_saveLogForLater();
        });
    });
    dispatch_resume(timer);
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil
                                                     queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        twab_logStatusChanges();
        twab_saveLogForLater();
    }];
}

// A saved copy: @[saved-at, lines], or nil. thisLaunch picks this launch's
// own copy, otherwise the last launch's.
static NSArray *twab_savedLog(BOOL thisLaunch) {
    NSURL *url = thisLaunch ? twab_savedLogURL() : twab_previousLogURL();
    NSString *text = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:nil];
    NSArray *parts = [text componentsSeparatedByString:@"\n"];
    if (parts.count < 3 || ![parts[0] hasPrefix:@"launch "]) return nil;
    if ([[parts[0] substringFromIndex:7] isEqualToString:twab_launchId] != thisLaunch) return nil;
    NSString *saved = [parts[1] hasPrefix:@"saved "] ? [parts[1] substringFromIndex:6] : @"?";
    NSArray *lines = [parts subarrayWithRange:NSMakeRange(2, parts.count - 2)];
    return @[saved, [lines componentsJoinedByString:@"\n"]];
}

// Writes the report and returns its file URL, or nil with *problem set.
// Slow (reads the system log): call off the main thread.
NSURL *twab_writeLogReport(NSArray<NSString *> *settingKeys, NSString *screen, NSString **problem) {
    NSArray *lines = twab_collectLogLines(6000, nil, problem);
    if (!lines) return nil;

    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"TwitchMods %@ on Twitch %@ (%@)\n", PACKAGE_VERSION,
        info[@"CFBundleShortVersionString"] ?: @"?", info[@"CFBundleVersion"] ?: @"?"];
    [out appendFormat:@"Device %@, iOS %@\n", twab_deviceModel(), UIDevice.currentDevice.systemVersion];
    [out appendFormat:@"%@\n", screen ?: @"screen ?"];
    [out appendFormat:@"Written %@\n", [NSDate date]];
    // Switches only: string settings hold proxy addresses and logins.
    NSMutableArray *on = [NSMutableArray array];
    for (NSString *key in settingKeys) {
        id v = [tweakDefaults objectForKey:key];
        if ([v isKindOfClass:NSNumber.class]) [on addObject:[NSString stringWithFormat:@"%@=%@", key, v]];
    }
    [out appendFormat:@"Settings %@\n", [on componentsJoinedByString:@" "]];
    // Counts only, never addresses.
    [out appendFormat:@"Proxies: %@ list, %lu servers; Low Power Mode %@; language %@\n",
        [tweakDefaults boolForKey:TWABKeyAdBlockCustomProxyEnabled] ? @"custom" : @"built-in",
        (unsigned long)twab_effectiveProxyAddresses().count,
        NSProcessInfo.processInfo.lowPowerModeEnabled ? @"on" : @"off",
        NSLocale.preferredLanguages.firstObject ?: @"?"];
    __block NSArray<NSString *> *status;
    if (NSThread.isMainThread) status = twab_statusLines();
    else dispatch_sync(dispatch_get_main_queue(), ^{ status = twab_statusLines(); });
    if (status.count) [out appendFormat:@"Status now:\n  %@\n", [status componentsJoinedByString:@"\n  "]];
    [out appendFormat:@"%lu log lines since this launch (system log entries checked: %lu)\n",
        (unsigned long)lines.count, (unsigned long)twab_lastStoreTotal];
    NSArray *mine = lines.count ? nil : twab_savedLog(YES);
    if (mine) {
        [out appendFormat:@"The system log gave back nothing; this launch's lines as saved at %@:\n", mine[0]];
    } else if (!lines.count) {
        [out appendString:@"No lines from this launch: use the app until the problem happens, then send logs without closing the app.\n"];
    }
    [out appendString:@"\n"];
    [out appendString:mine ? mine[1] : [lines componentsJoinedByString:@"\n"]];
    [out appendString:@"\n"];
#ifdef TWAB_FREEZELOG
    extern NSString *twab_freezeLogText(void);
    [out appendFormat:@"\n──── Freeze log (this and earlier launches) ────\n%@\n", twab_redact(twab_freezeLogText() ?: @"(empty)")];
#endif
    NSArray *prev = twab_savedLog(NO);
    if (prev) {
        [out appendFormat:@"\n──── Previous launch (last saved %@) ────\n", prev[0]];
        [out appendString:prev[1]];
        [out appendString:@"\n"];
    }

    NSDateFormatter *fmt = [NSDateFormatter new];
    fmt.dateFormat = @"yyyy-MM-dd-HHmmss";
    NSURL *url = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:
        [NSString stringWithFormat:@"TwitchMods-logs-%@.txt", [fmt stringFromDate:[NSDate date]]]];
    NSError *err = nil;
    if (![out writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:&err]) {
        if (problem) *problem = err.localizedDescription ?: @"Couldn't write the file.";
        return nil;
    }
    return url;
}
