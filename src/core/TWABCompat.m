#import "TWABPerf.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/log.h>
#import "TWABCompat.h"
#import "TWABLogTools.h"
#import "TWABHookList.h"

// State kept between launches (standard defaults: it's diagnostics, not a
// setting, so it isn't exported with the settings).
static NSString *const TWABCompatVersionsKey = @"twab.compat.versions";   // [version], oldest first
static NSString *const TWABCompatFeaturesKey = @"twab.compat.features";   // feature -> [versions it worked on]
static NSString *const TWABCompatGQLKey = @"twab.compat.gql";             // version -> [operation names]
static const NSUInteger TWABCompatKeepVersions = 4;

static NSString *twab_twitchVersion(void) {
    static NSString *v;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        v = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"?";
    });
    return v;
}

static dispatch_queue_t twab_compatQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("twab.compat", DISPATCH_QUEUE_SERIAL); });
    return q;
}

// The Twitch version before this one (nil on the first version seen).
static NSString *twab_previousVersion(void) {
    NSArray *versions = [NSUserDefaults.standardUserDefaults arrayForKey:TWABCompatVersionsKey];
    NSUInteger i = [versions indexOfObject:twab_twitchVersion()];
    if (i == NSNotFound) return versions.lastObject;
    return i > 0 ? versions[i - 1] : nil;
}

// ─── 1. Hooks ────────────────────────────────────────────────────────────────

static NSString *twab_hookSummary = @"not checked yet";

static void twab_checkHooks(void) {
    NSMutableArray *missing = [NSMutableArray array];         // required
    NSMutableArray *optionalMissing = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *anyFound = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableArray *> *anyMissing = [NSMutableDictionary dictionary];
    unsigned found = 0;
    for (unsigned i = 0; i < twab_hookCount; i++) {
        TWABHookEntry e = twab_hookList[i];
        Class c = objc_getClass(e.cls);
        SEL sel = sel_registerName(e.sel);
        BOOL ok = c && (e.kind == '+' ? class_getClassMethod(c, sel) : class_getInstanceMethod(c, sel)) != NULL;
        NSString *mode = @(e.mode);
        NSString *what = c ? [NSString stringWithFormat:@"%s %c%s", e.cls, e.kind, e.sel]
                           : [NSString stringWithFormat:@"%s (class gone)", e.cls];
        if (ok) found++;
        if ([mode isEqualToString:@"any"]) {
            NSString *k = @(e.cls);
            if (ok) anyFound[k] = @YES;
            else [(anyMissing[k] ?: (anyMissing[k] = [NSMutableArray array])) addObject:what];
        } else if (!ok) {
            [([mode isEqualToString:@"optional"] ? optionalMissing : missing) addObject:what];
        }
    }
    for (NSString *cls in anyMissing)
        if (!anyFound[cls]) [missing addObject:[NSString stringWithFormat:@"%@ (none of its %lu versions)", cls,
                                                (unsigned long)anyMissing[cls].count]];
    // A whole missing class is one line, not one per method.
    NSArray *(^collapse)(NSArray *) = ^NSArray *(NSArray *list) {
        NSMutableOrderedSet *set = [NSMutableOrderedSet orderedSet];
        for (NSString *s in list) [set addObject:s];
        return set.array;
    };
    missing = [collapse(missing) mutableCopy];
    optionalMissing = [collapse(optionalMissing) mutableCopy];
    twab_hookSummary = missing.count
        ? [NSString stringWithFormat:@"%u of %u hooked methods found; MISSING: %@", found, twab_hookCount,
           [missing componentsJoinedByString:@", "]]
        : [NSString stringWithFormat:@"all needed hooks found (%u of %u methods; %lu optional ones absent)",
           found, twab_hookCount, (unsigned long)optionalMissing.count];
    // Logged only when something is wrong; otherwise it's just the status
    // line in the Send Logs header.
    if (missing.count)
        os_log(OS_LOG_DEFAULT, "[TWAB-Compat] Twitch %{public}@ hooks: %{public}@", twab_twitchVersion(), twab_hookSummary);
}

// ─── 2. Features ─────────────────────────────────────────────────────────────

static NSMutableSet<NSString *> *twab_featuresThisLaunch;

void twab_featureWorked(NSString *key) {
    if (!key.length) return;
    @synchronized (TWABCompatFeaturesKey) {
        if (!twab_featuresThisLaunch) twab_featuresThisLaunch = [NSMutableSet set];
        if ([twab_featuresThisLaunch containsObject:key]) return;
        [twab_featuresThisLaunch addObject:key];
    }
    // Once per launch: lets a log (or tools/apptest) show what actually ran.
    os_log(OS_LOG_DEFAULT, "[TWAB-Works] %{public}@", key);
    dispatch_async(twab_compatQueue(), ^{
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        NSMutableDictionary *all = [[d dictionaryForKey:TWABCompatFeaturesKey] mutableCopy] ?: [NSMutableDictionary dictionary];
        NSMutableArray *versions = [all[key] mutableCopy] ?: [NSMutableArray array];
        if ([versions containsObject:twab_twitchVersion()]) return;
        [versions addObject:twab_twitchVersion()];
        while (versions.count > TWABCompatKeepVersions) [versions removeObjectAtIndex:0];
        all[key] = versions;
        [d setObject:all forKey:TWABCompatFeaturesKey];  // shown in the Send Logs header, not logged
    });
}

static NSString *twab_featureSummary(void) {
    NSDictionary *all = [NSUserDefaults.standardUserDefaults dictionaryForKey:TWABCompatFeaturesKey];
    NSString *now = twab_twitchVersion(), *prev = twab_previousVersion();
    NSMutableArray *working = [NSMutableArray array], *notYet = [NSMutableArray array];
    for (NSString *key in [all.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSArray *versions = all[key];
        if ([versions containsObject:now]) [working addObject:key];
        else if (prev && [versions containsObject:prev]) [notYet addObject:key];
    }
    NSMutableString *s = [NSMutableString stringWithFormat:@"%lu working on %@", (unsigned long)working.count, now];
    if (notYet.count)
        [s appendFormat:@"; not seen yet on %@ (worked on %@): %@", now, prev, [notYet componentsJoinedByString:@", "]];
    return s;
}

// ─── 3. GQL operations ───────────────────────────────────────────────────────

static NSMutableSet<NSString *> *twab_gqlThisVersion;   // compat queue
static NSSet<NSString *> *twab_gqlPrevious;             // compat queue
static BOOL twab_gqlDirty;

static void twab_gqlLoad(void) {
    if (twab_gqlThisVersion) return;
    NSDictionary *all = [NSUserDefaults.standardUserDefaults dictionaryForKey:TWABCompatGQLKey];
    twab_gqlThisVersion = [NSMutableSet setWithArray:all[twab_twitchVersion()] ?: @[]];
    NSString *prev = twab_previousVersion();
    twab_gqlPrevious = prev ? [NSSet setWithArray:all[prev] ?: @[]] : nil;
}

static void twab_gqlSave(void) {
    dispatch_async(twab_compatQueue(), ^{
        if (!twab_gqlDirty) return;
        twab_gqlDirty = NO;
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        NSMutableDictionary *all = [[d dictionaryForKey:TWABCompatGQLKey] mutableCopy] ?: [NSMutableDictionary dictionary];
        all[twab_twitchVersion()] = twab_gqlThisVersion.allObjects;
        NSArray *keep = [d arrayForKey:TWABCompatVersionsKey];
        for (NSString *v in all.allKeys) if (![keep containsObject:v]) [all removeObjectForKey:v];
        [d setObject:all forKey:TWABCompatGQLKey];
    });
}

void twab_compatNoteRequest(NSURLRequest *request) {
    TWAB_PERF("compatNoteRequest");
    if (![request.URL.host isEqualToString:@"gql.twitch.tv"]) return;
    NSData *body = request.HTTPBody;
    if (body.length < 20) return;
    // "operationName":"Name" (all of a batch), without parsing the JSON.
    static NSData *needle;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ needle = [@"\"operationName\":\"" dataUsingEncoding:NSUTF8StringEncoding]; });
    NSMutableArray *names = [NSMutableArray array];
    NSRange search = NSMakeRange(0, body.length);
    const char *bytes = body.bytes;
    while (names.count < 40) {
        NSRange r = [body rangeOfData:needle options:0 range:search];
        if (r.location == NSNotFound) break;
        NSUInteger start = NSMaxRange(r), end = start;
        while (end < body.length && end - start < 80 && bytes[end] != '"') end++;
        if (end > start && end < body.length)
            [names addObject:[[NSString alloc] initWithBytes:bytes + start length:end - start encoding:NSUTF8StringEncoding] ?: @""];
        search = NSMakeRange(end, body.length - end);
    }
    if (!names.count) return;
    dispatch_async(twab_compatQueue(), ^{
        twab_gqlLoad();
        for (NSString *name in names) {
            if (!name.length || [twab_gqlThisVersion containsObject:name]) continue;
            [twab_gqlThisVersion addObject:name];
            twab_gqlDirty = YES;  // new ones are listed in the Send Logs header, not logged
        }
    });
}

static NSString *twab_gqlSummary(void) {
    __block NSString *out;
    dispatch_sync(twab_compatQueue(), ^{
        twab_gqlLoad();
        NSMutableArray *depsNotSeen = [NSMutableArray array];
        for (unsigned i = 0; i < twab_gqlDepCount; i++) {
            NSString *name = @(twab_gqlDeps[i]);
            // Only ones the app used on the last version: the rest may simply
            // belong to screens not opened yet.
            if (![twab_gqlThisVersion containsObject:name] && [twab_gqlPrevious containsObject:name])
                [depsNotSeen addObject:name];
        }
        NSMutableArray *newOnes = [NSMutableArray array];
        for (NSString *n in twab_gqlThisVersion) if (twab_gqlPrevious.count && ![twab_gqlPrevious containsObject:n]) [newOnes addObject:n];
        [newOnes sortUsingSelector:@selector(compare:)];
        NSMutableString *s = [NSMutableString stringWithFormat:@"%lu operations seen on %@", (unsigned long)twab_gqlThisVersion.count,
                              twab_twitchVersion()];
        if (newOnes.count)
            [s appendFormat:@", new since %@: %@%@", twab_previousVersion(),
                            [[newOnes subarrayWithRange:NSMakeRange(0, MIN(newOnes.count, 15u))] componentsJoinedByString:@", "],
                            newOnes.count > 15 ? [NSString stringWithFormat:@" and %lu more", (unsigned long)newOnes.count - 15] : @""];
        if (depsNotSeen.count)
            [s appendFormat:@"; ones TwitchMods uses not seen yet on %@: %@", twab_twitchVersion(),
                            [depsNotSeen componentsJoinedByString:@", "]];
        out = s;
    });
    return out;
}

// ─── Setup ───────────────────────────────────────────────────────────────────

__attribute__((constructor)) static void twab_compatInit(void) {
    // Record this Twitch version.
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSMutableArray *versions = [[d arrayForKey:TWABCompatVersionsKey] mutableCopy] ?: [NSMutableArray array];
    NSString *now = twab_twitchVersion();
    if (![versions containsObject:now]) {
        NSString *prev = versions.lastObject;
        [versions addObject:now];
        while (versions.count > TWABCompatKeepVersions) [versions removeObjectAtIndex:0];
        [d setObject:versions forKey:TWABCompatVersionsKey];
        if (prev) os_log(OS_LOG_DEFAULT, "[TWAB-Compat] Twitch updated: %{public}@ -> %{public}@", prev, now);
    }
    // Hooks once everything has loaded.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ twab_checkHooks(); });
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil
                                                     queue:nil usingBlock:^(NSNotification *n) { twab_gqlSave(); }];
    static dispatch_source_t timer;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, twab_compatQueue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC), 120 * NSEC_PER_SEC, 10 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{ twab_gqlSave(); });
    dispatch_resume(timer);

    twab_statusRegisterHeaderOnly(@"Hooks", ^NSString *{ return twab_hookSummary; });
    twab_statusRegisterHeaderOnly(@"Features", ^NSString *{ return twab_featureSummary(); });
    twab_statusRegisterHeaderOnly(@"GQL", ^NSString *{ return twab_gqlSummary(); });
}
