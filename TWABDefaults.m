#import "TWABDefaults.h"
#import <os/lock.h>

static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, NSNumber *> *bools;
static NSUInteger generation;       // a value read before a change isn't kept after it
static CFTimeInterval emptiedAt;

static void twab_forgetSettings(void) {
    os_unfair_lock_lock(&lock);
    [bools removeAllObjects];
    generation++;
    os_unfair_lock_unlock(&lock);
}

@implementation TWABDefaults

- (instancetype)initWithSuiteName:(NSString *)name {
    if ((self = [super initWithSuiteName:name])) {
        bools = [NSMutableDictionary dictionary];
        // Any change in the app, also through another NSUserDefaults object.
        [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification object:nil queue:nil
                                                    usingBlock:^(NSNotification *n) { twab_forgetSettings(); }];
    }
    return self;
}

- (BOOL)boolForKey:(NSString *)key {
    if (!key) return NO;
    CFTimeInterval now = CFAbsoluteTimeGetCurrent();
    os_unfair_lock_lock(&lock);
    if (fabs(now - emptiedAt) > 5) {  // in case a change went unannounced
        [bools removeAllObjects];
        emptiedAt = now;
    }
    NSNumber *known = bools[key];
    NSUInteger before = generation;
    os_unfair_lock_unlock(&lock);
    if (known) return known.boolValue;
    BOOL value = [super boolForKey:key];
    os_unfair_lock_lock(&lock);
    if (generation == before) bools[key] = @(value);
    os_unfair_lock_unlock(&lock);
    return value;
}

- (void)setObject:(id)value forKey:(NSString *)key {
    [super setObject:value forKey:key];
    twab_forgetSettings();
}
- (void)setBool:(BOOL)value forKey:(NSString *)key {
    [super setBool:value forKey:key];
    twab_forgetSettings();
}
- (void)removeObjectForKey:(NSString *)key {
    [super removeObjectForKey:key];
    twab_forgetSettings();
}

@end
