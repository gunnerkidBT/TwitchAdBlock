#import <UIKit/UIKit.h>
#import <os/log.h>
#import <stdatomic.h>
#import "TWABCacheTrim.h"
#import "TWABLogTools.h"
#import "SettingsKeys.h"

extern NSUserDefaults *tweakDefaults;

// Chat images are 2x files, padded for chat; picker thumbnails are 1x (a
// 1000-emote channel is ~33-45 MB of them). Without limits both grew until
// iOS cleared Caches on its own.
// Emote Storage setting (Chat page): 100 MB / 250 MB / 500 MB / 1 GB, split
// 60% chat, 40% picker. 500 is the old fixed 300 + 200; one very big channel
// fully loaded is ~45 MB picker + ~9 MB chat (issue #34 log, extraemily).
NSArray<NSNumber *> *twab_emoteStorageOptions(void) { return @[@100, @250, @500, @1000]; }

NSInteger twab_emoteStorageMB(void) {
    NSInteger mb = [tweakDefaults integerForKey:TWABKeyEmoteStorageMB];
    return [twab_emoteStorageOptions() containsObject:@(mb)] ? mb : 500;
}

static unsigned long long twab_chatImageLimit(void) { return (unsigned long long)twab_emoteStorageMB() * 1048576ULL / 10 * 6; }
static unsigned long long twab_pickerImageLimit(void) { return (unsigned long long)twab_emoteStorageMB() * 1048576ULL / 10 * 4; }
static const NSTimeInterval TWAB_PICKER_MAX_AGE = 30 * 24 * 3600;

static _Atomic unsigned long long twab_chatBytes, twab_pickerBytes;
// Set once the folders have been measured. Before that the totals only hold
// what was written since launch (the first check, at low priority, took over
// 2 minutes while the picker was busy and the status read "0.0 MB").
static _Atomic BOOL twab_cacheMeasured;

static NSString *twab_cacheSubdir(NSString *name) {
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [caches stringByAppendingPathComponent:[@"TwitchAdBlock" stringByAppendingPathComponent:name]];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

NSString *twab_chatEmoteImageDir(void) {
    static NSString *dir;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dir = twab_cacheSubdir(@"emote_fit"); });
    return dir;
}

NSString *twab_pickerThumbDir(void) {
    static NSString *dir;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dir = twab_cacheSubdir(@"picker_thumb_files"); });
    return dir;
}

// Deletes files older than maxAge (0 = no age limit), then the least recently
// used until the folder is under 90% of maxBytes. Returns the bytes left.
static unsigned long long twab_trimDir(NSString *dir, unsigned long long maxBytes, NSTimeInterval maxAge, const char *label) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *dirURL = [NSURL fileURLWithPath:dir];
    NSArray<NSURL *> *files = [fm contentsOfDirectoryAtURL:dirURL
                                includingPropertiesForKeys:@[NSURLFileSizeKey, NSURLContentModificationDateKey]
                                                   options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    NSMutableArray *entries = [NSMutableArray arrayWithCapacity:files.count];  // @[date, size, url]
    unsigned long long total = 0, freed = 0;
    NSUInteger removed = 0;
    NSDate *cutoff = maxAge > 0 ? [NSDate dateWithTimeIntervalSinceNow:-maxAge] : nil;
    for (NSURL *f in files) {
        NSDictionary *v = [f resourceValuesForKeys:@[NSURLFileSizeKey, NSURLContentModificationDateKey] error:nil];
        unsigned long long size = [v[NSURLFileSizeKey] unsignedLongLongValue];
        NSDate *mod = v[NSURLContentModificationDateKey] ?: NSDate.distantPast;
        if (cutoff && [mod compare:cutoff] == NSOrderedAscending) {
            if ([fm removeItemAtURL:f error:nil]) { freed += size; removed++; }
            continue;
        }
        total += size;
        [entries addObject:@[mod, @(size), f]];
    }
    if (total > maxBytes) {
        [entries sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) { return [a[0] compare:b[0]]; }];
        unsigned long long target = maxBytes / 10 * 9;
        for (NSArray *e in entries) {
            if (total <= target) break;
            if ([fm removeItemAtURL:e[2] error:nil]) {
                total -= [e[1] unsignedLongLongValue];
                freed += [e[1] unsignedLongLongValue];
                removed++;
            }
        }
    }
    if (removed)
        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] %{public}s image cache: removed %lu old files (%.1f MB), %.1f MB left (limit %.0f MB)",
               label, (unsigned long)removed, freed / 1048576.0, total / 1048576.0, maxBytes / 1048576.0);
    return total;
}

static void twab_trimEmoteImageCaches(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("twab.cachetrim", DISPATCH_QUEUE_SERIAL); });
    dispatch_async(q, ^{
        // Measure both, then store both, so a status read never sees one new
        // and one old figure.
        unsigned long long chat = twab_trimDir(twab_chatEmoteImageDir(), twab_chatImageLimit(), 0, "chat");
        unsigned long long picker = twab_trimDir(twab_pickerThumbDir(), twab_pickerImageLimit(), TWAB_PICKER_MAX_AGE, "picker");
        atomic_store(&twab_chatBytes, chat);
        atomic_store(&twab_pickerBytes, picker);
        atomic_store(&twab_cacheMeasured, YES);
    });
}

void twab_emoteStorageChanged(void) { twab_trimEmoteImageCaches(); }

void twab_emoteImageCacheNoteWrite(BOOL picker, unsigned long long bytes) {
    atomic_fetch_add(picker ? &twab_pickerBytes : &twab_chatBytes, bytes);
}

unsigned long long twab_emoteImageCacheBytes(void) {
    return atomic_load(&twab_chatBytes) + atomic_load(&twab_pickerBytes);
}

extern void twab_pickerClearMemory(void);
extern void twab_rnEmoteCacheClear(void);

void twab_clearEmoteImageCaches(void) {
    twab_pickerClearMemory();
    twab_rnEmoteCacheClear();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        for (NSString *dir in @[twab_chatEmoteImageDir(), twab_pickerThumbDir()])
            for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil])
                [fm removeItemAtPath:[dir stringByAppendingPathComponent:name] error:nil];
        atomic_store(&twab_chatBytes, 0);
        atomic_store(&twab_pickerBytes, 0);
        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] emote image caches cleared by user reload");
    });
}

__attribute__((constructor)) static void twab_cacheTrimInit(void) {
    // Shortly after launch (not during it), and each time the app goes to the
    // background, so a long session can't run far past the limits.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC),
                   dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{ twab_trimEmoteImageCaches(); });
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil
                                                     queue:nil usingBlock:^(NSNotification *n) {
        twab_trimEmoteImageCaches();
    }];
    twab_statusRegister(@"Emote storage", ^NSString *{
        if (!atomic_load(&twab_cacheMeasured)) return @"measuring…";
        return [NSString stringWithFormat:@"chat images %.1f MB (limit %.0f), picker %.1f MB (limit %.0f)",
                atomic_load(&twab_chatBytes) / 1048576.0, twab_chatImageLimit() / 1048576.0,
                atomic_load(&twab_pickerBytes) / 1048576.0, twab_pickerImageLimit() / 1048576.0];
    });
}
