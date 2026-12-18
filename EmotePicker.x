// TwitchAdBlock — chat emote picker for sending 7TV / BTTV / FFZ emotes.
//
// Third-party emotes are plain words in the IRC message — anyone running
// 7TV/BTTV/FFZ (or this tweak) renders them. Twitch's own emote picker only
// knows Twitch emotes, so this adds a "7TV" button next to it in the chat
// input bar. Tapping it opens a searchable grid of the current channel's
// emotes plus globals (from the Emotes.x registry); picking one types its
// name into the chat box.
//
// Hook surface is UIKit-only: we splice our button into the Auto Layout chain
// just before Twitch's ChatInputViewEmoticonButton, and insert text via
// -[UITextView insertText:] so Twitch's textView delegate sees it as normal
// typing (send button / char counter update as usual).

#import "TWABCompat.h"
#import "TWABLogTools.h"
#import "TWABCacheTrim.h"
#import <UIKit/UIKit.h>
#import <stdatomic.h>
#import <os/lock.h>
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>
#import <os/log.h>
#import "SettingsKeys.h"

extern NSUserDefaults *tweakDefaults;
extern NSArray<NSDictionary *> *twab_pickerEmotes(void);
extern NSString *const TWABEmoteSetsChangedNotification;  // Emotes.x
extern NSURL *twab_pickerImageURL(NSDictionary *emote);
extern NSURL *twab_pickerStillImageURL(NSDictionary *emote);

static const NSUInteger TWAB_MAX_RECENT_EMOTES = 24;

// ─── Thumbnail loading ──────────────────────────────────────────────────────

static NSCache<NSURL *, UIImage *> *twab_thumbCache(void) {
    static NSCache *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        c = [NSCache new];
        // Big 7TV sets pass 900, and an animated emote can hold both its still
        // and its animated form; bytes are capped below.
        c.countLimit = 3000;
        // Animated thumbnails hold every frame; cap by decoded bytes too.
        c.totalCostLimit = 48 * 1024 * 1024;
        // Decoded animated thumbnails are the picker's biggest memory use;
        // on a low-memory warning drop them (they reload from disk in ~25 ms).
        // Issue #34: iPhone SE warning at 382 MB with the picker open.
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                                                        object:nil queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *n) { [c removeAllObjects]; }];
    });
    return c;
}

static const CGFloat TWAB_THUMB_MAX_PIXELS = 96;
static UIImage *twab_decodeThumb(NSData *data, NSUInteger *cost);

// Issue #29: reopening the picker on a big 7TV channel left some thumbnails
// blank. Hundreds of loads started at once through the shared session (small
// cache), a reused cell asked for the same URL again, and a failed or timed-out
// load was never retried. Thumbnails now come from their own session with a
// disk cache (reopening is a cache hit even after the memory cache is
// emptied), one load per URL however many cells want it, and one retry.
// Several sessions, used in turn. One session talks to cdn.7tv.app over a
// single HTTP/2 connection, so all 48 downloads shared it and one slow packet
// on Wi-Fi held them all up (2.8 s average, timeouts at 15 s, while the same
// 96 emotes took 0.8 s each over separate connections). Each session keeps
// its own connection.
static const NSUInteger TWAB_THUMB_LANES = 4;

static NSURLSession *twab_thumbSession(void) {
    static NSArray<NSURLSession *> *sessions;
    static _Atomic unsigned int next;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray *m = [NSMutableArray array];
        for (NSUInteger i = 0; i < TWAB_THUMB_LANES; i++) {
            NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
            cfg.URLCache = nil;  // twab_thumbFile keeps them instead
            cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
            cfg.HTTPMaximumConnectionsPerHost = 48 / TWAB_THUMB_LANES;  // 48 = TWAB_THUMB_SLOTS
            // Time out only when no data arrives for 10 s. A 15 s limit on the
            // whole download cut off ones still coming in on a slow connection
            // (2 Mbps, verified: a 54 KB animated thumb shared with a dozen
            // others takes longer than that), and they started over from
            // nothing. Slots never exceed the connections allowed below, so
            // a load doesn't sit waiting for one. A backup request still
            // starts after 4 s while downloads aren't struggling.
            // 30, not 10: on a saturated connection several downloads share
            // one HTTP/2 connection and the server sends them in turn, so a
            // waiting one can see no bytes for 10+ s without being stuck
            // (verified 2 Mbps test: 10 s idle timeouts restarted downloads).
            cfg.timeoutIntervalForRequest = 30;
            cfg.timeoutIntervalForResource = 120;
            [m addObject:[NSURLSession sessionWithConfiguration:cfg]];
        }
        sessions = m;
    });
    return sessions[atomic_fetch_add(&next, 1) % TWAB_THUMB_LANES];
}

// Thumbnails on disk, one file per URL (like TwitchUnblock's emote cache).
// The system URL cache could drop entries or skip storing them (7TV sends
// max-age=10); emote images never change. Kept up to 200 MB / 30 days unused
// (TWABCacheTrim.m); reading one marks it used.
static NSString *twab_thumbDir(void) {
    static NSString *dir;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dir = twab_pickerThumbDir();  // size and age limits: TWABCacheTrim.m
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
            // The old system-cache folder (up to 150 MB) isn't used any more.
            NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
            [NSFileManager.defaultManager removeItemAtPath:[caches stringByAppendingPathComponent:@"TwitchAdBlock/picker_thumbs"] error:nil];
        });
    });
    return dir;
}

static NSString *twab_thumbFile(NSURL *url) {
    uint64_t h = 1469598103934665603ULL;  // FNV-1a
    for (const char *c = url.absoluteString.UTF8String; c && *c; c++) { h ^= (uint8_t)*c; h *= 1099511628211ULL; }
    return [twab_thumbDir() stringByAppendingPathComponent:[NSString stringWithFormat:@"%016llx", h]];
}

// Recently failed URLs (dead or removed emotes): not asked for again for
// 5 minutes, instead of on every scroll past. Main thread.
static NSMutableDictionary<NSURL *, NSDate *> *twab_thumbFailedAt(void);

// Reload Emotes: forget decoded thumbnails and recent failures too, or the
// picker keeps showing what it had in memory until Twitch is closed.
void twab_pickerClearMemory(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [twab_thumbCache() removeAllObjects];
        [twab_thumbFailedAt() removeAllObjects];
    });
}

static NSMutableDictionary<NSURL *, NSDate *> *twab_thumbFailedAt(void) {
    static NSMutableDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}

static BOOL twab_thumbRecentlyFailed(NSURL *url) {
    NSDate *at = twab_thumbFailedAt()[url];
    if (!at) return NO;
    if (-at.timeIntervalSinceNow < 300) return YES;
    [twab_thumbFailedAt() removeObjectForKey:url];
    return NO;
}

// Issue #34: on a channel with ~1000 emotes the picker stopped filling in.
// First every thumbnail scrolled past queued a load that was never dropped,
// so the ones on screen waited behind hundreds; then cancelling loads on
// scroll threw away half-finished downloads (a 7TV thumbnail takes 0.5-3.5 s
// when its CDN hasn't cached it), so while scrolling almost nothing finished.
// Now at most TWAB_THUMB_SLOTS load at once, newest request first; a load
// still waiting is dropped when nothing shows it any more, but one already
// downloading always finishes (it lands in the disk cache for next time).
@interface TWABThumbLoad : NSObject
@property (nonatomic, strong) NSHashTable *owners;     // cells showing this URL
@property (nonatomic, strong) NSMutableArray *callbacks;
@property (nonatomic) BOOL started;
@property (nonatomic) int attempt;
@property (nonatomic) BOOL lastTimedOut;  // last try timed out (retry the same 1x, not 2x)
@property (nonatomic) CFAbsoluteTime startTime;
@property (nonatomic) CFAbsoluteTime netStartTime;  // this download began (not counting time in line)
@property (nonatomic) NSUInteger netBytes;  // bytes this download brought in
// Order asked for (ahead-of-time loads go newest first).
@property (nonatomic) NSUInteger seq;
@property (nonatomic) BOOL fill;  // background fill (after everything else, top down)
@property (nonatomic) BOOL onNetwork;  // holds a download slot (not a disk read)
// Asked for ahead of time (rows just below the screen), not shown yet.
// Doesn't count as shown: the picker itself used to be its owner, and it
// stays open, so loads flicked past were never dropped or stopped and
// filled every slot while the rows on screen waited (2026-12-12).
@property (nonatomic) BOOL prefetched;
// Stops a running download (thread-safe; its completion is then ignored).
// NO if it had already finished (its result is on the way).
@property (atomic, copy) BOOL (^cancelDownload)(void);
@end
@implementation TWABThumbLoad
@end

static const NSUInteger TWAB_THUMB_SLOTS = 48;
// Saved copies are read in their own lane. They used to wait for the same
// slots as downloads, so when 7TV stalled (issue #34, iPhone SE: 210 failed,
// downloads holding slots up to 15 s) thumbnails already on the phone took
// seconds to refill while scrolling.
static const NSUInteger TWAB_THUMB_DISK_SLOTS = 16;
// Download slots start at 8 and double after each round of successes until
// they reach 48 or a download times out; after a timeout they halve and grow
// back one per round. Starting at 48 on a 2 Mbps connection (simulated,
// 2026-12-12) timed out the whole first batch at once before the cut could
// help. Backup requests only at the full 48.
static const NSUInteger TWAB_THUMB_MIN_SLOTS = 4;
static NSUInteger twab_thumbNetLimit = TWAB_THUMB_MIN_SLOTS;  // main thread
static BOOL twab_thumbSlowStart = YES;                          // main thread
static _Atomic BOOL twab_thumbNetStruggling = YES;
static NSUInteger twab_thumbDiskRunning, twab_thumbSlotCuts;

static NSMutableDictionary<NSURL *, TWABThumbLoad *> *twab_thumbLoads(void) {
    static NSMutableDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}

// Waiting URLs, oldest first (taken from the end: newest first).
static NSMutableArray<NSURL *> *twab_thumbQueue(void) {
    static NSMutableArray *a;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ a = [NSMutableArray array]; });
    return a;
}

// Not saved on the phone: waiting for a download slot, newest last.
static NSMutableArray<NSURL *> *twab_thumbNetQueue(void) {
    static NSMutableArray *a;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ a = [NSMutableArray array]; });
    return a;
}

static NSUInteger twab_thumbRunning, twab_thumbLoaded, twab_thumbFailed, twab_thumbDropped, twab_thumbPeakWait, twab_thumbFromDisk;
static double twab_thumbTotalMs, twab_thumbSlowestMs, twab_thumbNetMs, twab_thumbDecodeMs;
static _Atomic unsigned long twab_thumbCancelled;  // downloads stopped after scrolling past (slow connection)
static _Atomic unsigned long twab_thumbBackups, twab_thumbBackupWins;  // backup requests started / that arrived first
static NSUInteger twab_thumbStillsShown;
// Setting: animated emotes stay on their still frame. Read when the picker
// opens, so a change mid-scroll can't leave half the grid switched.
static BOOL twab_pickerStillsOnly;

static double twab_thumbRecentMedian(void);
static double twab_thumbBaseSecs;
static NSUInteger twab_thumbFilled;  // background fill loads started
static void twab_logThumbStats(NSString *when) {
    os_log(OS_LOG_DEFAULT, "[TWAB-Picker] stills %lu shown; %lu filled in the background; %lu downloads at once; downloads take %.1f s (quickest %.1f s)",
           (unsigned long)twab_thumbStillsShown, (unsigned long)twab_thumbFilled, (unsigned long)twab_thumbNetLimit, twab_thumbRecentMedian(), twab_thumbBaseSecs);
    os_log(OS_LOG_DEFAULT, "[TWAB-Picker] thumbnails %{public}@: %lu loaded (%lu from disk; avg %.0f ms: download %.0f, decode %.0f; slowest %.0f ms), %lu failed, %lu dropped (scrolled past before starting), %lu downloading, %lu waiting (peak %lu), %lu stopped after scrolling past, %lu backup requests (%lu came first)",
           when, (unsigned long)twab_thumbLoaded, (unsigned long)twab_thumbFromDisk, twab_thumbLoaded ? twab_thumbTotalMs / twab_thumbLoaded : 0,
           twab_thumbLoaded ? twab_thumbNetMs / twab_thumbLoaded : 0, twab_thumbLoaded ? twab_thumbDecodeMs / twab_thumbLoaded : 0,
           twab_thumbSlowestMs, (unsigned long)twab_thumbFailed, (unsigned long)twab_thumbDropped,
           (unsigned long)twab_thumbRunning, (unsigned long)(twab_thumbQueue().count + twab_thumbNetQueue().count), (unsigned long)twab_thumbPeakWait,
           atomic_load(&twab_thumbCancelled), atomic_load(&twab_thumbBackups), atomic_load(&twab_thumbBackupWins));
}

static void twab_startThumbTask(NSURL *url, TWABThumbLoad *load);
static void twab_startThumbDownload(NSURL *url, TWABThumbLoad *load);
static void twab_cancelUnseenDownload(NSURL *url, TWABThumbLoad *load);

static BOOL twab_shownThumbsPending(void);

// Main thread. Takes the newest URL from `q` that something still shows.
// With `holdAhead`, loads asked for ahead of time stay in line (not taken)
// while a thumbnail on screen is still missing: the screen fills first.
static TWABThumbLoad *twab_nextThumb(NSMutableArray<NSURL *> *q, NSURL **outURL, BOOL holdAhead) {
    BOOL hold = NO, checked = NO;
    TWABThumbLoad *best = nil;
    NSURL *bestURL = nil;
    double bestKey = 0;
    for (NSInteger i = (NSInteger)q.count - 1; i >= 0; i--) {
        NSURL *url = q[i];
        TWABThumbLoad *load = twab_thumbLoads()[url];
        if (!load || load.started) { [q removeObjectAtIndex:i]; continue; }
        BOOL shown = load.owners.allObjects.count > 0;
        if (!shown && !load.prefetched) {  // scrolled past before its turn
            [q removeObjectAtIndex:i];
            [twab_thumbLoads() removeObjectForKey:url];
            twab_thumbDropped++;
            continue;
        }
        if (!shown && holdAhead) {
            if (!checked) { hold = twab_shownThumbsPending(); checked = YES; }
            if (hold) continue;  // stays in line
        }
        // Highest on screen first, left to right. Newest-first (and newest
        // batch first) filled the screen from the bottom up, since scrolling
        // down asks for each lower row after the one above it. Rows scrolled
        // past are already dropped above, so on-screen order is enough.
        // Not shown yet (asked for ahead of time): after everything shown.
        double key = DBL_MAX;
        for (id owner in load.owners.allObjects)
            if ([owner isKindOfClass:UIView.class]) {
                CGRect f = ((UIView *)owner).frame;
                key = MIN(key, f.origin.y * 10000 + f.origin.x);
            }
        if (key == DBL_MAX) key = load.fill ? 2e15 + load.seq   // background fill: top down, last
                                            : 1e15 - load.seq;  // ahead of time: newest first, as before
        if (!best || key < bestKey) { best = load; bestURL = url; bestKey = key; }
    }
    if (!best) return nil;
    [q removeObject:bestURL];
    *outURL = bestURL;
    return best;
}

// Main thread. Starts waiting loads while slots are free, newest first:
// disk reads in their lane, downloads in theirs.
// Background fill: once nothing on screen is waiting, the rest of the
// picker's emotes load from the top, using at most half the download slots,
// so one visit fills the channel (issue #34: a user had to scroll to every
// row). Off while downloads are in trouble (a cut or timeout in the last
// 10 s); a cut also stops running ones (nothing shows them).
static NSURL *(^twab_thumbFillSource)(void);  // set by the open picker

static CFAbsoluteTime twab_thumbTroubleAt;
static void twab_requestThumb(NSURL *url, id owner, void (^done)(UIImage *img), BOOL ahead);

static void twab_pumpThumbs(void) {
    NSURL *url;
    TWABThumbLoad *load;
    while (twab_thumbDiskRunning < TWAB_THUMB_DISK_SLOTS && (load = twab_nextThumb(twab_thumbQueue(), &url, NO)))
        twab_startThumbTask(url, load);
    while (twab_thumbRunning < twab_thumbNetLimit && (load = twab_nextThumb(twab_thumbNetQueue(), &url, YES)))
        twab_startThumbDownload(url, load);
    static BOOL filling;
    if (filling || !twab_thumbFillSource || twab_thumbQueue().count || twab_thumbNetQueue().count) return;
    if (CFAbsoluteTimeGetCurrent() - twab_thumbTroubleAt < 10) return;
    filling = YES;
    NSUInteger cap = MAX(2ul, twab_thumbNetLimit / 2);
    while (twab_thumbRunning + twab_thumbDiskRunning < cap) {
        NSURL *next = twab_thumbFillSource();
        if (!next) break;
        twab_thumbFilled++;
        twab_requestThumb(next, nil, ^(UIImage *img) {}, YES);
        twab_thumbLoads()[next].fill = YES;
    }
    filling = NO;
}

// Main thread. A download finished: timeouts shrink the slots (at most once
// every 3 s, so one burst counts once), successes grow them back.
// `secs`: how long the download took. A slow connection doesn't always time
// out (idle limit 30 s), so slow successes count as congestion too: at a
// verified ~0.5 Mbps, with no timeouts the limit grew to 48, backups started
// (70, 7 of them useful) and a new section waited behind 47 downloads
// (avg 27 s, slowest 74 s). Fast ones (under 2.5 s) grow the limit; slow
// ones (4 s+, when a backup would start) cut it like a timeout.
// How many download at once, from how long downloads take compared with
// the quickest small one since the picker opened (the connection's own
// delay). A full connection makes downloads take many times that; a far
// away or slow-to-answer server doesn't (with many at once each still
// takes about the delay). A fixed "4 s+ is slow" cut issue #34's 300 Mbit
// user (7TV answering after 0.4-0.7 s) to 4 at once: ~1000 emotes took 6-7
// min. Comparing data per second at each limit (t3-t10, 2026-12-13) swung
// 16 <-> 48 on 2 Mbps: flicks cancel downloads mid-way, so readings jumped
// 47-155 KB/s within a minute. The middle of the last 8 download times is
// steadier than any one.
static double twab_thumbBaseSecs;      // quickest small download (main thread)
static double twab_thumbRecent[8];
static NSUInteger twab_thumbRecentN;

static double twab_thumbRecentMedian(void) {
    NSUInteger n = MIN(twab_thumbRecentN, 8ul);
    if (n < 6) return 0;
    double v[8];
    memcpy(v, twab_thumbRecent, sizeof v);
    for (NSUInteger i = 1; i < n; i++)
        for (NSUInteger j = i; j > 0 && v[j - 1] > v[j]; j--) { double t = v[j]; v[j] = v[j - 1]; v[j - 1] = t; }
    return v[n / 2];
}

static void twab_thumbRatesReset(void) {
    twab_thumbBaseSecs = 0;
    twab_thumbRecentN = 0;
}

static void twab_thumbNetResult(BOOL ok, NSError *e, double secs, NSUInteger bytes) {
    // One more slot per full round of quick downloads (as many as the
    // current limit), not per download: +1 each grew 24 back to 48 in 8 s
    // and the next burst timed out again (2026-12-11 log: 48→24 three times).
    static NSUInteger successes;
    static CFAbsoluteTime lastTimeout, lastCut;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL timedOut = e.code == NSURLErrorTimedOut;
    if (timedOut) lastTimeout = now;
    if (ok) {
        if (bytes < 40 * 1024 && (twab_thumbBaseSecs == 0 || secs < twab_thumbBaseSecs)) twab_thumbBaseSecs = secs;
        twab_thumbRecent[twab_thumbRecentN++ % 8] = secs;
    }
    double median = twab_thumbRecentMedian(), base = MAX(twab_thumbBaseSecs, 0.25);
    BOOL full = median > 0 && median >= MAX(4.0, base * 4);
    BOOL quick = median > 0 && median < MAX(2.5, base * 2.5);
    // Not in trouble for 15 s: backups and unseen downloads allowed again.
    if (!full && !timedOut && now - lastTimeout > 15 && now - lastCut > 15 && atomic_load(&twab_thumbNetStruggling))
        atomic_store(&twab_thumbNetStruggling, NO);
    if (ok && quick) {
        if (twab_thumbNetLimit < TWAB_THUMB_SLOTS && ++successes >= twab_thumbNetLimit) {
            successes = 0;
            twab_thumbNetLimit = MIN(TWAB_THUMB_SLOTS, twab_thumbSlowStart ? twab_thumbNetLimit * 2 : twab_thumbNetLimit + 1);
            twab_pumpThumbs();
        }
        return;
    }
    if (!full && !timedOut) return;  // hold
    twab_thumbSlowStart = NO;
    if (now - lastCut < 3 || twab_thumbNetLimit <= TWAB_THUMB_MIN_SLOTS) return;
    lastCut = now;
    twab_thumbTroubleAt = now;
    successes = 0;
    twab_thumbRecentN = 0;  // judge the new limit on its own downloads
    NSUInteger wasLimit = twab_thumbNetLimit;
    twab_thumbNetLimit = MAX(TWAB_THUMB_MIN_SLOTS, twab_thumbNetLimit / 2);
    atomic_store(&twab_thumbNetStruggling, YES);
    // Ahead-of-time downloads already running give way to what's on screen.
    for (NSURL *u in twab_thumbLoads().allKeys) twab_cancelUnseenDownload(u, twab_thumbLoads()[u]);
    if (twab_thumbSlotCuts++ < 8)
        os_log(OS_LOG_DEFAULT, "[TWAB-Picker] downloads %{public}s; %lu -> %lu at once",
               timedOut ? "timing out" : [NSString stringWithFormat:@"slow (middle of last 8: %.1f s, quickest %.1f s)", median, base].UTF8String,
               (unsigned long)wasLimit, (unsigned long)twab_thumbNetLimit);
}

// Main thread. Called with the decoded image (nil on failure).
static void twab_thumbFinished(NSURL *url, TWABThumbLoad *load, UIImage *img, NSInteger status, NSError *e) {
    if (load.onNetwork) {
        twab_thumbRunning--;
        twab_thumbNetResult(img != nil, e, CFAbsoluteTimeGetCurrent() - load.netStartTime, img ? load.netBytes : 0);
    } else {
        twab_thumbDiskRunning--;
    }
    load.onNetwork = NO;
    load.started = NO;
    load.lastTimedOut = e.code == NSURLErrorTimedOut;
    if (img) {
        double ms = (CFAbsoluteTimeGetCurrent() - load.startTime) * 1000;
        twab_thumbTotalMs += ms;
        twab_thumbSlowestMs = MAX(twab_thumbSlowestMs, ms);
        if (twab_thumbLoads()[url] == load) [twab_thumbLoads() removeObjectForKey:url];
        if (++twab_thumbLoaded % 100 == 0) twab_logThumbStats(@"so far");
        for (void (^cb)(UIImage *) in load.callbacks) cb(img);
    } else {
        BOOL retryable = status < 400 || status == 429 || status >= 500;
        static int retryLogs;
        if (retryable && load.owners.count && load.attempt < 3 && retryLogs++ < 10)
            os_log(OS_LOG_DEFAULT, "[TWAB-Picker] thumbnail retry %d%{public}s after %.1f s: HTTP %ld %{public}@ %{public}@",
                   load.attempt + 1, load.attempt % 2 == 0 && e.code != NSURLErrorTimedOut ? " (next try: 2x)" : "",
                   CFAbsoluteTimeGetCurrent() - load.startTime, (long)status,
                   e.localizedDescription ?: @"", url.path);
        if (retryable && !load.owners.count) {
            // Scrolled away while it was downloading: not a failure; it loads
            // again (without a "recently failed" pause) when it's back on screen.
            if (twab_thumbLoads()[url] == load) [twab_thumbLoads() removeObjectForKey:url];
            twab_thumbDropped++;
            for (void (^cb)(UIImage *) in load.callbacks) cb(nil);
        } else if (retryable && load.attempt < 3 && twab_thumbLoads()[url] == load) {
            // Back in line (at the front, it's still on screen) after a pause.
            load.attempt++;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(load.attempt * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (twab_thumbLoads()[url] != load) return;
                [twab_thumbQueue() addObject:url];
                twab_pumpThumbs();
            });
        } else {
            if (twab_thumbLoads()[url] == load) [twab_thumbLoads() removeObjectForKey:url];
            twab_thumbFailedAt()[url] = [NSDate date];
            if (twab_thumbFailed++ < 10)
                os_log(OS_LOG_DEFAULT, "[TWAB-EmoteNet] picker thumb failed: HTTP %ld %{public}@ %{public}@",
                       (long)status, e.localizedDescription ?: @"", url.path);
            // Callbacks hear about the failure: a cell waiting for an animated
            // emote falls back to its still instead of staying blank.
            for (void (^cb)(UIImage *) in load.callbacks) cb(nil);
        }
    }
    twab_pumpThumbs();
}

static void twab_finishThumbData(NSURL *url, TWABThumbLoad *load, NSData *d, NSInteger status, NSError *e,
                                 CFAbsoluteTime got, BOOL fromDisk) {
    NSUInteger cost = 0;
    // ImageIO first (handles animated GIF/WebP); UIImage as a fallback for
    // anything ImageIO can't open.
    UIImage *img = (d.length && !e && status < 400) ? (twab_decodeThumb(d, &cost) ?: [UIImage imageWithData:d]) : nil;
    if (img) {
        [twab_thumbCache() setObject:img forKey:url cost:cost];
        if (!fromDisk && [d writeToFile:twab_thumbFile(url) atomically:YES]) twab_emoteImageCacheNoteWrite(YES, d.length);
    } else if (fromDisk) {
        [NSFileManager.defaultManager removeItemAtPath:twab_thumbFile(url) error:nil];  // unreadable copy
    }
    CFAbsoluteTime decoded = CFAbsoluteTimeGetCurrent();
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!fromDisk) load.netBytes = d.length;
        if (img) {
            twab_thumbNetMs += (got - load.startTime) * 1000;
            twab_thumbDecodeMs += (decoded - got) * 1000;
            if (fromDisk) twab_thumbFromDisk++;
        }
        twab_thumbFinished(url, load, img, status, e);
    });
}

extern NSURL *twab_emoteLocalFileURL(NSURL *url);  // Tweak.x

// The chat's copy of the same emote (Tweak.x saves every emote shown in chat,
// at 2x). The picker asks for 1x; map it to the chat's URL so an emote seen
// in chat opens in the picker without the network.
static NSURL *twab_chatURLForThumb(NSURL *url) {
    NSString *s = url.absoluteString;
    if ([url.host isEqualToString:@"cdn.7tv.app"] && [s hasSuffix:@"/1x.webp"])
        return [NSURL URLWithString:[[s substringToIndex:s.length - 8] stringByAppendingString:@"/2x.webp"]];
    if ([url.host isEqualToString:@"cdn.betterttv.net"] && [s hasSuffix:@"/1x"])
        return [NSURL URLWithString:[[s substringToIndex:s.length - 3] stringByAppendingString:@"/2x.webp"]];
    if ([url.host isEqualToString:@"cdn.frankerfacez.com"]) {
        if ([s hasSuffix:@"/animated/1.gif"])
            return [NSURL URLWithString:[[s substringToIndex:s.length - 15] stringByAppendingString:@"/animated/2.webp"]];
        if ([s hasSuffix:@"/1"])
            return [NSURL URLWithString:[[s substringToIndex:s.length - 2] stringByAppendingString:@"/2"]];
    }
    return nil;
}

// Main thread. Saved copy first, off the main thread; without one the load
// moves to the download line.
static void twab_startThumbTask(NSURL *url, TWABThumbLoad *load) {
    load.started = YES;
    load.onNetwork = NO;
    load.startTime = CFAbsoluteTimeGetCurrent();
    twab_thumbDiskRunning++;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *file = twab_thumbFile(url);
        NSData *saved = [NSData dataWithContentsOfFile:file];
        if (saved.length) {
            NSDate *mod = [NSFileManager.defaultManager attributesOfItemAtPath:file error:nil].fileModificationDate;
            if (-mod.timeIntervalSinceNow > 24 * 3600)  // mark used, at most daily
                [NSFileManager.defaultManager setAttributes:@{NSFileModificationDate: [NSDate date]} ofItemAtPath:file error:nil];
            twab_finishThumbData(url, load, saved, 200, nil, CFAbsoluteTimeGetCurrent(), YES);
            return;
        }
        NSURL *chatFile = twab_emoteLocalFileURL(twab_chatURLForThumb(url));
        NSData *fromChat = chatFile ? [NSData dataWithContentsOfURL:chatFile] : nil;
        if (fromChat.length) {
            twab_finishThumbData(url, load, fromChat, 200, nil, CFAbsoluteTimeGetCurrent(), YES);
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            twab_thumbDiskRunning--;
            load.started = NO;
            // Shown: newest end (taken first). Ahead of time only: oldest end.
            if (twab_thumbLoads()[url] == load) {
                if (load.owners.allObjects.count) [twab_thumbNetQueue() addObject:url];
                else [twab_thumbNetQueue() insertObject:url atIndex:0];
            }
            twab_pumpThumbs();
        });
    });
}

// Main thread. Downloads a thumbnail not saved on the phone.
static void twab_startThumbDownload(NSURL *url, TWABThumbLoad *load) {
    load.started = YES;
    load.onNetwork = YES;
    load.netStartTime = CFAbsoluteTimeGetCurrent();
    twab_thumbRunning++;
    BOOL allowBackup = !atomic_load(&twab_thumbNetStruggling);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        // Retries alternate to the chat's 2x file. The CDN caches each size
        // separately, and a 1x nobody else asks for can crawl while the 2x
        // chat uses is ready (issue #34: docLeave timed out in the picker but
        // showed at once in the chat box).
        NSURL *chat2x = twab_chatURLForThumb(url);
        // Not after a timeout: the 2x file is 2-3x the bytes, so on a slow
        // connection it timed out again and the emote never showed.
        NSURL *fetch = (load.attempt % 2 == 1 && chat2x && !load.lastTimedOut) ? chat2x : url;
        // The other size, on another connection, if the first hasn't arrived
        // in 4 s; whichever lands first is used, the other is cancelled.
        NSURL *backup = !allowBackup ? nil : [fetch isEqual:url] ? chat2x : url;
        NSMutableDictionary *st = [NSMutableDictionary dictionary];  // @synchronized(st)
        NSMutableArray<NSURLSessionDataTask *> *tasks = [NSMutableArray array];
        load.cancelDownload = ^BOOL{
            NSArray *running;
            @synchronized (st) {
                if (st[@"done"]) return NO;
                st[@"done"] = @YES;
                running = [tasks copy];
            }
            for (NSURLSessionDataTask *t in running) [t cancel];
            return YES;
        };
        void (^completed)(NSData *, NSURLResponse *, NSError *, BOOL) = ^(NSData *d, NSURLResponse *r, NSError *e, BOOL isBackup) {
            NSInteger status = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
            BOOL ok = !e && d.length && status >= 200 && status < 300;
            NSArray *others;
            @synchronized (st) {
                if (st[@"done"]) return;
                int fails = [st[@"fails"] intValue] + (ok ? 0 : 1);
                st[@"fails"] = @(fails);
                // A failure only counts once there's nothing else still coming.
                if (!ok && st[@"backupStarted"] && fails < 2) return;
                st[@"done"] = @YES;
                others = [tasks copy];
            }
            for (NSURLSessionDataTask *t in others) [t cancel];
            if (ok && isBackup) atomic_fetch_add(&twab_thumbBackupWins, 1);
            CFAbsoluteTime got = CFAbsoluteTimeGetCurrent();
            // Decode off the session's serial queue so one slow animated emote
            // doesn't hold up every completion behind it.
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                twab_finishThumbData(url, load, d, status, e, got, NO);
            });
        };
        NSURLSessionDataTask *task = [twab_thumbSession() dataTaskWithURL:fetch
                           completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) { completed(d, r, e, NO); }];
        task.priority = NSURLSessionTaskPriorityHigh;
        @synchronized (st) { [tasks addObject:task]; }
        [task resume];
        if (backup) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                @synchronized (st) { if (st[@"done"]) return; }
                NSURLSessionDataTask *b = [twab_thumbSession() dataTaskWithURL:backup
                                   completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) { completed(d, r, e, YES); }];
                b.priority = NSURLSessionTaskPriorityHigh;
                @synchronized (st) {
                    if (st[@"done"]) return;
                    st[@"backupStarted"] = @YES;
                    [tasks addObject:b];
                }
                atomic_fetch_add(&twab_thumbBackups, 1);
                [b resume];
            });
        }
    });
}

// Main thread. Loads `url` once for however many cells show it; `done` runs
// on main, with nil if the load failed or was dropped. `owner` calls
// twab_releaseThumb when it stops showing `url`.
static void twab_requestThumb(NSURL *url, id owner, void (^done)(UIImage *img), BOOL ahead) {
    if (twab_thumbRecentlyFailed(url)) return;
    TWABThumbLoad *load = twab_thumbLoads()[url];
    if (!load) {
        load = [TWABThumbLoad new];
        load.owners = [NSHashTable weakObjectsHashTable];
        load.callbacks = [NSMutableArray array];
        twab_thumbLoads()[url] = load;
    }
    if (ahead) load.prefetched = YES;
    else [load.owners addObject:owner];
    if (!load.started) {
        static NSUInteger seq;
        load.seq = ++seq;
    }
    [load.callbacks addObject:[done copy]];
    if (!load.started) {
        // On screen: (re)join the line at the newest end. Just below the
        // screen (prefetch): behind everything on screen, unless already waiting.
        if (ahead) {
            if (![twab_thumbQueue() containsObject:url]) [twab_thumbQueue() insertObject:url atIndex:0];
        } else {
            [twab_thumbQueue() removeObject:url];
            [twab_thumbQueue() addObject:url];
        }
        twab_thumbPeakWait = MAX(twab_thumbPeakWait, twab_thumbQueue().count);
        twab_pumpThumbs();
    }
}

static void twab_loadThumbAhead(NSURL *url, id owner, void (^done)(UIImage *img), BOOL ahead) {
    twab_requestThumb(url, owner, done, ahead);
}

static void twab_loadThumb(NSURL *url, id owner, void (^done)(UIImage *img)) {
    twab_requestThumb(url, owner, done, NO);
}

// Main thread. While downloads are timing out, a download nothing shows any
// more is stopped instead of finishing: on a slow connection a fast flick
// started dozens that all kept going, using the bandwidth the emotes on
// screen needed (simulated 2 Mbps, 2026-12-12). On a good connection they
// finish as before (cheap, and saved for next time).
static void twab_cancelUnseenDownload(NSURL *url, TWABThumbLoad *load) {
    if (!load || !load.started || !load.onNetwork || load.owners.allObjects.count) return;
    if (!atomic_load(&twab_thumbNetStruggling)) return;
    BOOL (^cancel)(void) = load.cancelDownload;
    if (!cancel || !cancel()) return;
    load.cancelDownload = nil;
    twab_thumbRunning--;
    load.onNetwork = NO;
    load.started = NO;
    if (twab_thumbLoads()[url] == load) [twab_thumbLoads() removeObjectForKey:url];
    atomic_fetch_add(&twab_thumbCancelled, 1);
    twab_pumpThumbs();
}

// Main thread. `owner` no longer shows `url`. A waiting load nobody shows is
// dropped when its turn comes; a running one finishes either way.
static void twab_releaseThumb(NSURL *url, id owner) {
    if (!url) return;
    TWABThumbLoad *load = twab_thumbLoads()[url];
    [load.owners removeObject:owner];
    twab_cancelUnseenDownload(url, load);
}

// Picker closed: forget what's still waiting (running loads finish).
static void twab_dropWaitingThumbs(void) {
    // Nothing is ahead of a closed picker: without this, loads asked for
    // ahead of time kept starting downloads after it closed (2026-12-12).
    [twab_thumbLoads() enumerateKeysAndObjectsUsingBlock:^(NSURL *url, TWABThumbLoad *load, BOOL *stop) {
        load.prefetched = NO;
    }];
    // While struggling, downloads still running stop too (nothing shows them).
    if (atomic_load(&twab_thumbNetStruggling)) {
        [twab_thumbLoads() enumerateKeysAndObjectsUsingBlock:^(NSURL *url, TWABThumbLoad *load, BOOL *stop) {
            if (load.started && load.onNetwork) [load.owners removeAllObjects];
        }];
        for (NSURL *url in twab_thumbLoads().allKeys)
            twab_cancelUnseenDownload(url, twab_thumbLoads()[url]);
    }
    for (NSMutableArray<NSURL *> *q in @[twab_thumbQueue(), twab_thumbNetQueue()]) {
        for (NSURL *url in q) {
            TWABThumbLoad *load = twab_thumbLoads()[url];
            if (load && !load.started) { [twab_thumbLoads() removeObjectForKey:url]; twab_thumbDropped++; }
        }
        [q removeAllObjects];
    }
}

static BOOL twab_pickerOpen;
__attribute__((constructor)) static void twab_pickerStatusInit(void) {
    twab_statusRegister(@"Picker", ^NSString *{
        if (!twab_thumbLoaded && !twab_thumbFailed && !twab_thumbLoads().count) return @"not opened";
        return [NSString stringWithFormat:@"%@, %lu stills shown%@, thumbnails %lu loaded (%lu from disk; avg %.0f ms: download %.0f, decode %.0f; slowest %.0f ms), %lu failed, %lu dropped, %lu downloading, %lu waiting (peak %lu), %lu stopped after scrolling past, %lu backup requests (%lu came first)",
                twab_pickerOpen ? @"open" : @"closed",
                (unsigned long)twab_thumbStillsShown,
                twab_pickerStillsOnly ? @" (stills only)" : @"",
                (unsigned long)twab_thumbLoaded, (unsigned long)twab_thumbFromDisk,
                twab_thumbLoaded ? twab_thumbTotalMs / twab_thumbLoaded : 0,
                twab_thumbLoaded ? twab_thumbNetMs / twab_thumbLoaded : 0, twab_thumbLoaded ? twab_thumbDecodeMs / twab_thumbLoaded : 0,
                twab_thumbSlowestMs,
                (unsigned long)twab_thumbFailed, (unsigned long)twab_thumbDropped,
                (unsigned long)twab_thumbRunning, (unsigned long)(twab_thumbQueue().count + twab_thumbNetQueue().count), (unsigned long)twab_thumbPeakWait,
                atomic_load(&twab_thumbCancelled), atomic_load(&twab_thumbBackups), atomic_load(&twab_thumbBackupWins)];
    });
}

// Decode emote bytes into a thumbnail. Multi-frame images (GIF — what the CDNs
// serve for animated emotes) become an animated UIImage, which UIImage's own
// imageWithData: doesn't do. Frames are downsampled to thumbnail size so a
// grid full of animated emotes stays light. *cost = decoded bytes.
static UIImage *twab_decodeThumb(NSData *data, NSUInteger *cost) {
    *cost = 0;
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return nil;
    size_t count = CGImageSourceGetCount(src);
    NSDictionary *opts = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(TWAB_THUMB_MAX_PIXELS),
    };
    UIImage *result = nil;
    if (count <= 1) {
        CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
        if (cg) {
            *cost = CGImageGetBytesPerRow(cg) * CGImageGetHeight(cg);
            result = [UIImage imageWithCGImage:cg scale:2 orientation:UIImageOrientationUp];
            CGImageRelease(cg);
        }
    } else {
        NSMutableArray<UIImage *> *frames = [NSMutableArray arrayWithCapacity:count];
        NSMutableArray<NSNumber *> *delays = [NSMutableArray arrayWithCapacity:count];  // hundredths
        for (size_t i = 0; i < count; i++) {
            CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, i, (__bridge CFDictionaryRef)opts);
            if (!cg) continue;
            *cost += CGImageGetBytesPerRow(cg) * CGImageGetHeight(cg);
            [frames addObject:[UIImage imageWithCGImage:cg scale:2 orientation:UIImageOrientationUp]];
            CGImageRelease(cg);

            NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, i, NULL));
            NSDictionary *gif = props[(id)kCGImagePropertyGIFDictionary];
            // Animated WebP (iOS 14+); the keys' string values, so older SDK
            // targets still build.
            NSDictionary *webp = props[@"{WebP}"];
            NSNumber *delay = gif[(id)kCGImagePropertyGIFUnclampedDelayTime] ?:
                              gif[(id)kCGImagePropertyGIFDelayTime] ?:
                              webp[@"UnclampedDelayTime"] ?: webp[@"DelayTime"];
            // Browsers treat tiny delays as 0.1s; match them so emotes run at
            // the speed people expect.
            double sec = delay.doubleValue >= 0.02 ? delay.doubleValue : 0.1;
            [delays addObject:@(MAX(1, (NSInteger)lround(sec * 100)))];
        }
        if (frames.count == 1) {
            result = frames.firstObject;
        } else if (frames.count) {
            // UIImage plays every frame for the same time, but emotes often
            // hold one frame then rush through others. Repeat each frame by its
            // delay, in steps of the delays' common divisor (widened to stay
            // under 600 entries; they're references, not copies). From
            // TwitchUnblock's emote decoder.
            NSInteger total = 0, tick = 0;
            for (NSNumber *n in delays) {
                total += n.integerValue;
                NSInteger a = tick, b = n.integerValue;
                while (b) { NSInteger t = a % b; a = b; b = t; }
                tick = a;
            }
            tick = MAX(1, tick);
            while (total / tick > 600) tick *= 2;
            NSMutableArray<UIImage *> *timeline = [NSMutableArray array];
            for (NSUInteger i = 0; i < frames.count; i++) {
                NSInteger reps = MAX(1, lround((double)delays[i].integerValue / tick));
                for (NSInteger r = 0; r < reps; r++) [timeline addObject:frames[i]];
            }
            result = [UIImage animatedImageWithImages:timeline duration:total / 100.0];
        }
    }
    CFRelease(src);
    return result;
}

// ─── Picker cell ────────────────────────────────────────────────────────────

@interface TWABEmoteCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) NSURL *imageURL;
// The emote's still frame, when there is a lighter one to load first.
@property (nonatomic, strong) NSURL *stillURL;
@property (nonatomic) BOOL showingStill;
- (void)startLoading;
- (void)stopLoading;
@end

static __weak UICollectionView *twab_pickerGrid;

// Main thread. A thumbnail on screen still has no image (and isn't one that
// failed recently).
static BOOL twab_shownThumbsPending(void) {
    for (UICollectionViewCell *c in twab_pickerGrid.visibleCells) {
        if (![c isKindOfClass:TWABEmoteCell.class]) continue;
        TWABEmoteCell *cell = (TWABEmoteCell *)c;
        if (cell.imageURL && !cell.imageView.image && !twab_thumbRecentlyFailed(cell.imageURL)) return YES;
    }
    return NO;
}

@implementation TWABEmoteCell

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _imageView = [UIImageView new];
        _imageView.contentMode = UIViewContentModeScaleAspectFit;
        _imageView.translatesAutoresizingMaskIntoConstraints = NO;
        _nameLabel = [UILabel new];
        _nameLabel.font = [UIFont systemFontOfSize:10];
        _nameLabel.textColor = UIColor.secondaryLabelColor;
        _nameLabel.textAlignment = NSTextAlignmentCenter;
        _nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:_imageView];
        [self.contentView addSubview:_nameLabel];
        [NSLayoutConstraint activateConstraints:@[
            [_imageView.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:4],
            [_imageView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:4],
            [_imageView.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-4],
            [_imageView.heightAnchor constraintEqualToConstant:36],
            [_nameLabel.topAnchor constraintEqualToAnchor:_imageView.bottomAnchor constant:2],
            [_nameLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:2],
            [_nameLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-2],
        ]];
        self.contentView.layer.cornerRadius = 8;
    }
    return self;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.contentView.backgroundColor = highlighted ? UIColor.tertiarySystemFillColor : nil;
}

- (void)prepareForReuse {
    [super prepareForReuse];
    twab_releaseThumb(self.imageURL, self);
    twab_releaseThumb(self.stillURL, self);
    self.imageView.image = nil;
    self.imageURL = nil;
    self.stillURL = nil;
    self.showingStill = NO;
}

- (void)configureWithEmote:(NSDictionary *)emote {
    self.nameLabel.text = emote[@"word"];
    self.accessibilityLabel = emote[@"word"];
    self.isAccessibilityElement = YES;
    NSURL *url = twab_pickerImageURL(emote);
    // "Still Emotes in Picker" setting: show the lighter still instead of the
    // animated file, permanently (no upgrade — that looked worse on slow
    // connections than just waiting for the animated file, 2026-12-12).
    NSURL *still = twab_pickerStillsOnly ? twab_pickerStillImageURL(emote) : nil;
    if (self.imageURL && ![self.imageURL isEqual:url]) twab_releaseThumb(self.imageURL, self);
    if (self.stillURL && ![self.stillURL isEqual:still]) twab_releaseThumb(self.stillURL, self);
    self.imageURL = url;
    self.stillURL = still;
    self.showingStill = NO;
    // Only what's in memory now. Loading starts in willDisplayCell: the grid
    // configures cells before they scroll on screen (cell prefetching), and
    // starting here made rows below download as if they were on screen,
    // ahead of the blank ones you were looking at (2026-12-12, 2 Mbps test).
    UIImage *have = still ? [twab_thumbCache() objectForKey:still] : [twab_thumbCache() objectForKey:url];
    self.showingStill = still && have;
    self.imageView.image = have;
}

// Shows the thumbnail, loading it if needed. Also called when a cell comes
// back on screen without being configured again.
- (void)startLoading {
    if (self.imageView.image) return;
    NSURL *still = self.stillURL;
    if (!still) { [self loadFull]; return; }
    UIImage *cached = [twab_thumbCache() objectForKey:still];
    if (cached) { self.imageView.image = cached; self.showingStill = YES; return; }
    if (twab_thumbRecentlyFailed(still)) { [self loadFull]; return; }
    [self loadStill];
}

- (void)loadFull {
    NSURL *url = self.imageURL;
    if (!url) return;
    __weak TWABEmoteCell *weakSelf = self;
    twab_loadThumb(url, self, ^(UIImage *img) {
        TWABEmoteCell *cell = weakSelf;
        // Cell may have been reused for another emote while loading.
        if (img && [cell.imageURL isEqual:url]) { cell.imageView.image = img; cell.showingStill = NO; }
    });
}

- (void)loadStill {
    NSURL *still = self.stillURL;
    __weak TWABEmoteCell *weakSelf = self;
    twab_loadThumb(still, self, ^(UIImage *img) {
        TWABEmoteCell *cell = weakSelf;
        if (![cell.stillURL isEqual:still]) return;
        if (!img) {
            // No still to be had: the animated file is all there is.
            if (!cell.imageView.image && cell.window) [cell loadFull];
            return;
        }
        if (cell.imageView.image) return;
        cell.imageView.image = img;
        cell.showingStill = YES;
        twab_thumbStillsShown++;
    });
}

// Scrolled off screen: stop loading what it no longer shows.
- (void)stopLoading {
    twab_releaseThumb(self.imageURL, self);
    twab_releaseThumb(self.stillURL, self);
}

@end

// ─── Section header ─────────────────────────────────────────────────────────

@interface TWABEmoteHeader : UICollectionReusableView
@property (nonatomic, strong) UILabel *label;
@end

@implementation TWABEmoteHeader

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _label = [UILabel new];
        _label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        _label.textColor = UIColor.secondaryLabelColor;
        _label.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:_label];
        [NSLayoutConstraint activateConstraints:@[
            [_label.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:12],
            [_label.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12],
            [_label.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        ]];
    }
    return self;
}

@end

// ─── Picker view controller ─────────────────────────────────────────────────

@interface TWABEmotePickerVC : UIViewController <UICollectionViewDataSource,
                                                 UICollectionViewDataSourcePrefetching,
                                                 UICollectionViewDelegate,
                                                 UISearchBarDelegate>
@property (nonatomic, copy) void (^onPick)(NSString *word);
@end

@implementation TWABEmotePickerVC {
    NSArray<NSDictionary *> *_all;
    NSString *_pendingWord;   // picked emote, inserted once the sheet is gone
    // Parallel arrays: section titles and their emotes. Rebuilt on search.
    NSArray<NSString *> *_titles;
    NSArray<NSArray<NSDictionary *> *> *_sections;
    UISearchBar *_searchBar;
    NSUInteger _fillSection, _fillItem;  // background fill position
    UICollectionView *_collectionView;
    UILabel *_emptyLabel;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Emotes";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:self action:@selector(close)];

    _searchBar = [UISearchBar new];
    _searchBar.placeholder = @"Search 7TV, BTTV & FFZ emotes";
    _searchBar.searchBarStyle = UISearchBarStyleMinimal;
    _searchBar.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _searchBar.autocorrectionType = UITextAutocorrectionTypeNo;
    _searchBar.delegate = self;
    _searchBar.translatesAutoresizingMaskIntoConstraints = NO;

    UICollectionViewFlowLayout *layout = [UICollectionViewFlowLayout new];
    layout.itemSize = CGSizeMake(68, 58);
    layout.minimumInteritemSpacing = 2;
    layout.minimumLineSpacing = 4;
    layout.sectionInset = UIEdgeInsetsMake(0, 8, 8, 8);
    layout.headerReferenceSize = CGSizeMake(0, 28);
    _collectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:layout];
    _collectionView.backgroundColor = UIColor.clearColor;
    _collectionView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    _collectionView.dataSource = self;
    _collectionView.prefetchDataSource = self;
    twab_pickerGrid = _collectionView;
    _collectionView.delegate = self;
    _collectionView.translatesAutoresizingMaskIntoConstraints = NO;
    [_collectionView registerClass:TWABEmoteCell.class forCellWithReuseIdentifier:@"emote"];
    [_collectionView registerClass:TWABEmoteHeader.class
        forSupplementaryViewOfKind:UICollectionElementKindSectionHeader
               withReuseIdentifier:@"header"];

    _emptyLabel = [UILabel new];
    _emptyLabel.numberOfLines = 0;
    _emptyLabel.textAlignment = NSTextAlignmentCenter;
    _emptyLabel.textColor = UIColor.secondaryLabelColor;
    _emptyLabel.font = [UIFont systemFontOfSize:15];
    _emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;

    [self.view addSubview:_searchBar];
    [self.view addSubview:_collectionView];
    [self.view addSubview:_emptyLabel];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_searchBar.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [_searchBar.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:4],
        [_searchBar.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-4],
        [_collectionView.topAnchor constraintEqualToAnchor:_searchBar.bottomAnchor],
        [_collectionView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [_collectionView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [_collectionView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_emptyLabel.topAnchor constraintEqualToAnchor:_searchBar.bottomAnchor constant:40],
        [_emptyLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],
        [_emptyLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24],
    ]];

    twab_pickerOpen = YES;
    twab_thumbRatesReset();  // the connection may differ from last time
    __weak typeof(self) weakFill = self;
    twab_thumbFillSource = ^NSURL *{ return [weakFill nextFillURL]; };
    twab_pickerStillsOnly = [tweakDefaults boolForKey:TWABKeyPickerStillEmotes];
    _all = twab_pickerEmotes();
    [self rebuildForQuery:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(emoteSetsChanged:)
                                               name:TWABEmoteSetsChangedNotification object:nil];
}

// A channel's emote list arrived while the picker is open (see Emotes.x):
// add them in place, once the burst of set loads settles.
- (void)emoteSetsChanged:(NSNotification *)n {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(reloadEmoteList) object:nil];
    [self performSelector:@selector(reloadEmoteList) withObject:nil afterDelay:0.3];
}

- (void)reloadEmoteList {
    NSArray *now = twab_pickerEmotes();
    if (now.count == _all.count) return;
    os_log(OS_LOG_DEFAULT, "[TWAB-Picker] emote list grew while open: %lu -> %lu", (unsigned long)_all.count, (unsigned long)now.count);
    _all = now;
    [self rebuildForQuery:_searchBar.text];
}

- (void)close {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)rebuildForQuery:(NSString *)query {
    NSMutableArray *titles = [NSMutableArray array];
    NSMutableArray *sections = [NSMutableArray array];
    if (query.length) {
        // Prefix matches first, keeping the channel-then-global order within each.
        NSMutableArray *ordered = [NSMutableArray array];
        NSMutableArray *infix = [NSMutableArray array];
        for (NSDictionary *e in _all) {
            NSRange r = [e[@"word"] rangeOfString:query options:NSCaseInsensitiveSearch];
            if (r.location == 0) [ordered addObject:e];
            else if (r.location != NSNotFound) [infix addObject:e];
        }
        [ordered addObjectsFromArray:infix];
        if (ordered.count) {
            [titles addObject:@"Results"];
            [sections addObject:ordered];
        }
    } else {
        NSMutableDictionary *byWord = [NSMutableDictionary dictionary];
        for (NSDictionary *e in _all) byWord[e[@"word"]] = e;
        NSMutableArray *recent = [NSMutableArray array];
        for (NSString *w in [tweakDefaults arrayForKey:TWABKeyRecentEmotes]) {
            if ([w isKindOfClass:NSString.class] && byWord[w]) [recent addObject:byWord[w]];
        }
        NSArray *channel = [_all filteredArrayUsingPredicate:
            [NSPredicate predicateWithFormat:@"channel == YES"]];
        NSArray *global = [_all filteredArrayUsingPredicate:
            [NSPredicate predicateWithFormat:@"channel == NO"]];
        if (recent.count)  { [titles addObject:@"Recently Used"];  [sections addObject:recent]; }
        if (channel.count) { [titles addObject:@"This Channel"];   [sections addObject:channel]; }
        if (global.count)  { [titles addObject:@"Global"];         [sections addObject:global]; }
        os_log(OS_LOG_DEFAULT, "[TWAB-Picker] sections: recently used %lu, this channel %lu, global %lu",
               (unsigned long)recent.count, (unsigned long)channel.count, (unsigned long)global.count);
    }
    _titles = titles;
    _fillSection = _fillItem = 0;
    _sections = sections;
    [_collectionView reloadData];

    if (!_all.count) {
        _emptyLabel.text = [tweakDefaults boolForKey:TWABKeyEmotesEnabled]
            ? @"No 7TV, BTTV or FFZ emotes loaded yet.\nWait for chat to connect, then try again."
            : @"3rd-Party Emotes are turned off in TwitchAdBlock settings.";
    } else {
        _emptyLabel.text = sections.count ? nil : @"No emotes match your search.";
    }
    _emptyLabel.hidden = _emptyLabel.text == nil;
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    [self rebuildForQuery:[searchText stringByTrimmingCharactersInSet:
                              NSCharacterSet.whitespaceCharacterSet]];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

- (NSInteger)numberOfSectionsInCollectionView:(UICollectionView *)cv {
    return _sections.count;
}

- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)section {
    return _sections[section].count;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)cv
                  cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    TWABEmoteCell *cell = [cv dequeueReusableCellWithReuseIdentifier:@"emote" forIndexPath:indexPath];
    [cell configureWithEmote:_sections[indexPath.section][indexPath.item]];
    return cell;
}

// Rows about to scroll into view start loading behind the ones on screen —
// the still in stills-only mode, otherwise the animated file.
- (NSURL *)thumbURLAt:(NSIndexPath *)ip {
    if (ip.section >= (NSInteger)_sections.count || ip.item >= (NSInteger)_sections[ip.section].count) return nil;
    NSDictionary *emote = _sections[ip.section][ip.item];
    NSURL *still = twab_pickerStillsOnly ? twab_pickerStillImageURL(emote) : nil;
    return still ?: twab_pickerImageURL(emote);
}

- (void)collectionView:(UICollectionView *)cv prefetchItemsAtIndexPaths:(NSArray<NSIndexPath *> *)paths {
    for (NSIndexPath *ip in paths) {
        NSURL *url = [self thumbURLAt:ip];
        if (url && ![twab_thumbCache() objectForKey:url]) twab_loadThumbAhead(url, self, ^(UIImage *img) {}, YES);
    }
}

- (void)collectionView:(UICollectionView *)cv cancelPrefetchingForItemsAtIndexPaths:(NSArray<NSIndexPath *> *)paths {
    for (NSIndexPath *ip in paths) {
        NSURL *url = [self thumbURLAt:ip];
        TWABThumbLoad *load = url ? twab_thumbLoads()[url] : nil;
        load.prefetched = NO;
        twab_cancelUnseenDownload(url, load);
    }
}

- (void)collectionView:(UICollectionView *)cv willDisplayCell:(UICollectionViewCell *)cell
    forItemAtIndexPath:(NSIndexPath *)indexPath {
    if ([cell isKindOfClass:TWABEmoteCell.class]) [(TWABEmoteCell *)cell startLoading];
}

- (void)collectionView:(UICollectionView *)cv didEndDisplayingCell:(UICollectionViewCell *)cell
    forItemAtIndexPath:(NSIndexPath *)indexPath {
    if ([cell isKindOfClass:TWABEmoteCell.class]) [(TWABEmoteCell *)cell stopLoading];
}

- (UICollectionReusableView *)collectionView:(UICollectionView *)cv
           viewForSupplementaryElementOfKind:(NSString *)kind
                                 atIndexPath:(NSIndexPath *)indexPath {
    TWABEmoteHeader *h = [cv dequeueReusableSupplementaryViewOfKind:kind
                                                withReuseIdentifier:@"header"
                                                       forIndexPath:indexPath];
    h.label.text = _titles[indexPath.section];
    return h;
}

- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    NSString *word = _sections[indexPath.section][indexPath.item][@"word"];
    if (!word.length) return;

    NSMutableArray *recent = [[tweakDefaults arrayForKey:TWABKeyRecentEmotes] mutableCopy]
                             ?: [NSMutableArray array];
    [recent removeObject:word];
    [recent insertObject:word atIndex:0];
    while (recent.count > TWAB_MAX_RECENT_EMOTES) [recent removeLastObject];
    [tweakDefaults setObject:recent forKey:TWABKeyRecentEmotes];

    os_log(OS_LOG_DEFAULT, "[TWAB-Picker] picked \"%{public}@\"", word);
    // Inserted from viewDidDisappear: rather than the dismiss completion,
    // which doesn't always run (e.g. the sheet is swiped away mid-dismiss).
    _pendingWord = word;
    [self dismissViewControllerAnimated:YES completion:nil];
}

// Next emote (top down) not in memory, on disk, loading or recently failed.
- (NSURL *)nextFillURL {
    while (_fillSection < _sections.count) {
        NSArray *sec = _sections[_fillSection];
        if (_fillItem >= sec.count) { _fillSection++; _fillItem = 0; continue; }
        NSURL *url = [self thumbURLAt:[NSIndexPath indexPathForItem:_fillItem++ inSection:_fillSection]];
        if (!url || [twab_thumbCache() objectForKey:url] || twab_thumbLoads()[url] || twab_thumbRecentlyFailed(url)) continue;
        if ([NSFileManager.defaultManager fileExistsAtPath:twab_thumbFile(url)]) continue;
        return url;
    }
    return nil;
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    twab_pickerOpen = NO;
    twab_thumbFillSource = nil;
    twab_logThumbStats(@"when the picker closed");
    twab_dropWaitingThumbs();
    NSString *word = _pendingWord;
    _pendingWord = nil;
    if (word && self.onPick) self.onPick(word);
}

@end

// ─── Chat input integration ─────────────────────────────────────────────────

static UIView *twab_findSubview(UIView *root, BOOL (^match)(UIView *), NSUInteger depth) {
    if (!root || depth > 12) return nil;
    for (UIView *v in root.subviews) {
        if (match(v)) return v;
        UIView *found = twab_findSubview(v, match, depth + 1);
        if (found) return found;
    }
    return nil;
}

static void twab_collectTextInputs(UIView *root, NSMutableArray<UIView *> *out, NSUInteger depth) {
    if (!root || depth > 14) return;
    for (UIView *v in root.subviews) {
        if ([v isKindOfClass:UITextView.class] || [v isKindOfClass:UITextField.class]) [out addObject:v];
        twab_collectTextInputs(v, out, depth + 1);
    }
}

static BOOL twab_isUsableTextInput(UIView *v) {
    if (!v.window || v.hidden || v.alpha < 0.01 || CGRectIsEmpty(v.bounds)) return NO;
    for (UIView *p = v.superview; p; p = p.superview)
        if (p.hidden || p.alpha < 0.01) return NO;
    if ([v isKindOfClass:UITextView.class]) return ((UITextView *)v).isEditable;
    return ((UITextField *)v).isEnabled;
}

// The chat box: the focused text input under ChatInputView, else the visible
// editable one with the widest frame. The input bar holds more than one text
// view (hidden / non-editable ones too), so "first UITextView found" can be
// the wrong one.
static UIView<UITextInput> *twab_chatTextInput(UIView *chatInput) {
    NSMutableArray<UIView *> *all = [NSMutableArray array];
    twab_collectTextInputs(chatInput, all, 0);
    UIView *best = nil;
    for (UIView *v in all) {
        if (v.isFirstResponder) return (UIView<UITextInput> *)v;
        if (!twab_isUsableTextInput(v)) continue;
        if (!best || v.bounds.size.width > best.bounds.size.width) best = v;
    }
    return (UIView<UITextInput> *)best;
}

static NSString *twab_textOf(UIView *v) {
    if ([v isKindOfClass:UITextView.class]) return ((UITextView *)v).text ?: @"";
    if ([v isKindOfClass:UITextField.class]) return ((UITextField *)v).text ?: @"";
    return @"";
}

static void twab_logTextInputs(UIView *chatInput) {
    NSMutableArray<UIView *> *all = [NSMutableArray array];
    twab_collectTextInputs(chatInput, all, 0);
    for (UIView *v in all) {
        os_log(OS_LOG_DEFAULT, "[TWAB-Picker]   input %{public}@ %{public}@ usable=%d focused=%d text length %lu",
               NSStringFromClass(v.class), NSStringFromCGRect(v.frame),
               twab_isUsableTextInput(v), v.isFirstResponder, (unsigned long)twab_textOf(v).length);
    }
}

// Type the emote name at the cursor, padded with spaces so it's a separate
// word (emotes only match whole space-delimited words). `target` is the chat
// box captured when the picker opened; re-resolved if it's gone.
static void twab_insertEmoteWord(UIView *chatInput, UIView<UITextInput> *target, NSString *word) {
    UIView<UITextInput> *input = (target.window ? target : nil) ?: twab_chatTextInput(chatInput);
    if (!input) {
        os_log_error(OS_LOG_DEFAULT, "[TWAB-Picker] chat text input not found");
        twab_logTextInputs(chatInput);
        return;
    }
    if (!input.isFirstResponder) [input becomeFirstResponder];
    NSString *before = twab_textOf(input);
    UITextRange *sel = input.selectedTextRange;
    NSUInteger cursor = sel ? (NSUInteger)[input offsetFromPosition:input.beginningOfDocument
                                                         toPosition:sel.start]
                            : before.length;
    if (cursor > before.length) cursor = before.length;
    BOOL needsLeadingSpace = cursor > 0 &&
        ![NSCharacterSet.whitespaceAndNewlineCharacterSet
            characterIsMember:[before characterAtIndex:cursor - 1]];
    [input insertText:[NSString stringWithFormat:@"%@%@ ", needsLeadingSpace ? @" " : @"", word]];
    NSString *after = twab_textOf(input);
    // Lengths only: the box holds what you're typing.
    os_log(OS_LOG_DEFAULT, "[TWAB-Picker] inserted \"%{public}@\" into %{public}@ (focused=%d): text length %lu -> %lu",
           word, NSStringFromClass(input.class), input.isFirstResponder,
           (unsigned long)before.length, (unsigned long)after.length);
    if ([after isEqualToString:before]) twab_logTextInputs(chatInput);
}

static UIViewController *twab_presenterForView(UIView *view) {
    UIResponder *r = view;
    while (r && ![r isKindOfClass:UIViewController.class]) r = r.nextResponder;
    UIViewController *vc = (UIViewController *)r ?: view.window.rootViewController;
    while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed)
        vc = vc.presentedViewController;
    return vc;
}

@interface TWABEmotePickerButton : UIButton
@property (nonatomic, weak) UIView *chatInput;
// Zeroed when the button is hidden so the row closes the gap (a hidden view
// still takes up space outside a stack view).
@property (nonatomic, strong) NSLayoutConstraint *widthConstraint;
- (void)openPicker;
@end

// Show the picker sheet; the picked emote is typed into `target` (the chat
// box), falling back to re-finding it under `chatInput` if it went away.
static void twab_presentPicker(UIView *chatInput, UIView<UITextInput> *target) {
    UIViewController *presenter = twab_presenterForView(chatInput ?: target);
    if (!presenter) return;
    twab_featureWorked(@"picker-opens");
    os_log(OS_LOG_DEFAULT, "[TWAB-Picker] opening picker; chat box = %{public}@%{public}s",
           target ? NSStringFromClass(target.class) : @"(none)",
           [tweakDefaults boolForKey:TWABKeyPickerStillEmotes] ? "; stills only" : "");
    if (!target && chatInput) twab_logTextInputs(chatInput);

    // Drop the keyboard so the sheet's search field doesn't fight it; the
    // chat box is focused again when an emote is inserted.
    [target resignFirstResponder];

    TWABEmotePickerVC *picker = [TWABEmotePickerVC new];
    __weak UIView *weakInput = chatInput;
    __weak UIView<UITextInput> *weakTarget = target;
    picker.onPick = ^(NSString *word) { twab_insertEmoteWord(weakInput, weakTarget, word); };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:picker];
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *sheet = nav.sheetPresentationController;
        sheet.detents = @[ UISheetPresentationControllerDetent.mediumDetent,
                           UISheetPresentationControllerDetent.largeDetent ];
        sheet.prefersGrabberVisible = YES;
    }
    [presenter presentViewController:nav animated:YES completion:nil];
}

@implementation TWABEmotePickerButton

- (void)openPicker {
    // Remember the chat box now, while it's identifiable (focused/visible).
    UIView *chatInput = self.chatInput;
    if (chatInput) twab_presentPicker(chatInput, twab_chatTextInput(chatInput));
}

@end

static char twab_pickerButtonKey;
static char twab_pickerLongPressKey;

// ─── Status log ─────────────────────────────────────────────────────────────
// What the installer last saw, logged once per change so a missing button can
// be explained from a device log.

static NSString *twab_pickerStatus = @"chat input never laid out (hook not firing)";
static NSString *twab_pickerChain = @"";

static void twab_setPickerStatus(NSString *status, UIView *emoticon) {
    if ([status isEqualToString:twab_pickerStatus]) return;
    twab_pickerStatus = status;
    if ([status hasPrefix:@"installed"]) twab_featureWorked(@"picker-button");
    NSMutableArray *chain = [NSMutableArray array];
    for (UIView *v = emoticon.superview; v && chain.count < 6; v = v.superview)
        [chain addObject:NSStringFromClass(v.class)];
    twab_pickerChain = [chain componentsJoinedByString:@" → "];
    os_log(OS_LOG_DEFAULT, "[TWAB-Picker] %{public}@ (%{public}@)", status, twab_pickerChain);
}


// ─── Install ────────────────────────────────────────────────────────────────

static TWABEmotePickerButton *twab_makePickerButton(UIView *chatInput, UIView *emoticon) {
    TWABEmotePickerButton *btn = [TWABEmotePickerButton buttonWithType:UIButtonTypeSystem];
    btn.chatInput = chatInput;
    [btn setTitle:@"7TV" forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightHeavy];
    btn.tintColor = emoticon.tintColor;
    btn.accessibilityLabel = @"7TV, BetterTTV and FrankerFaceZ emotes";
    btn.accessibilityIdentifier = @"twab-7tv-bar";
    [btn addTarget:btn action:@selector(openPicker) forControlEvents:UIControlEventTouchUpInside];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    btn.widthConstraint = [btn.widthAnchor constraintEqualToConstant:36];
    btn.widthConstraint.active = YES;
    return btn;
}

// Long-press on Twitch's own emote button also opens our picker. Works no
// matter how the input bar is laid out, so it covers the times the visible
// button can't be placed.
@interface UIView (TWABPicker)
- (void)twab_emoticonLongPress:(UILongPressGestureRecognizer *)g;
@end

@implementation UIView (TWABPicker)
- (void)twab_emoticonLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    TWABEmotePickerButton *btn = objc_getAssociatedObject(self, &twab_pickerButtonKey);
    [btn openPicker];
}
@end

static BOOL twab_isLeadingAttr(NSLayoutAttribute a) {
    return a == NSLayoutAttributeLeading || a == NSLayoutAttributeLeft;
}
static BOOL twab_isTrailingAttr(NSLayoutAttribute a) {
    return a == NSLayoutAttributeTrailing || a == NSLayoutAttributeRight;
}

// The active constraint tying `view`'s leading edge to its left neighbour's
// trailing edge (either way round), searched in the nearest few ancestors.
static NSLayoutConstraint *twab_leadingLinkConstraint(UIView *view, UIView *exclude) {
    NSUInteger depth = 0;
    for (UIView *holder = view.superview; holder && depth < 3; holder = holder.superview, depth++) {
        for (NSLayoutConstraint *c in holder.constraints) {
            if (!c.active || ![c.firstItem isKindOfClass:UIView.class] ||
                ![c.secondItem isKindOfClass:UIView.class]) continue;
            if (c.firstItem == exclude || c.secondItem == exclude) continue;
            if (c.firstItem == view && twab_isLeadingAttr(c.firstAttribute) &&
                twab_isTrailingAttr(c.secondAttribute)) return c;
            if (c.secondItem == view && twab_isLeadingAttr(c.secondAttribute) &&
                twab_isTrailingAttr(c.firstAttribute)) return c;
        }
    }
    return nil;
}

// True if `btn` overlaps a visible sibling control (Twitch re-laid out the
// row under us, e.g. by re-activating its own constraints).
static BOOL twab_buttonOverlapsSibling(UIView *btn) {
    if (CGRectIsEmpty(btn.frame)) return NO;
    for (UIView *v in btn.superview.subviews) {
        if (v == btn || v.hidden || v.alpha < 0.01 || ![v isKindOfClass:UIControl.class]) continue;
        if (CGRectGetWidth(CGRectIntersection(v.frame, btn.frame)) > 4) return YES;
    }
    return NO;
}

// Put our button right before Twitch's emote button by splicing it into the
// Auto Layout chain (30.7: the Bits button's trailing edge is chained to the
// emote button's leading edge), so the neighbours make room. That link only
// exists in some input-bar states — Bits and the emote button share a slot
// otherwise — so until it appears there's no visible button (long-press still
// works). Idempotent; runs after every layout pass.
static void twab_installPickerButton(UIView *chatInput) {
    TWABEmotePickerButton *existing = objc_getAssociatedObject(chatInput, &twab_pickerButtonKey);
    BOOL enabled = [tweakDefaults boolForKey:TWABKeyEmotesEnabled];
    // Settings → "Hide 7TV Bar": no visible button, long-press only.
    BOOL buttonWanted = enabled && ![tweakDefaults boolForKey:TWABKeyHidePickerButton];
    if (existing.superview) {
        CGFloat width = buttonWanted ? 36 : 0;
        if (existing.widthConstraint.constant != width) existing.widthConstraint.constant = width;
        BOOL overlaps = buttonWanted && twab_buttonOverlapsSibling(existing);
        existing.hidden = !buttonWanted || overlaps;
        if (!enabled)
            twab_setPickerStatus(@"off: 3rd-Party Emotes disabled", nil);
        else if (!buttonWanted)
            twab_setPickerStatus(@"button hidden by setting (long-press works)", nil);
        else if (overlaps)
            twab_setPickerStatus(@"hidden: would overlap a Twitch button", nil);
        else
            twab_setPickerStatus(@"installed: button next to emote button", nil);
        return;
    }
    if (!enabled) {
        twab_setPickerStatus(@"off: 3rd-Party Emotes disabled", nil);
        return;
    }

    Class emoticonCls = objc_getClass("_TtC6Twitch27ChatInputViewEmoticonButton");
    if (!emoticonCls) {
        twab_setPickerStatus(@"failed: emote button class missing", nil);
        return;
    }
    UIView *emoticon = twab_findSubview(chatInput, ^BOOL(UIView *v) {
        return [v isKindOfClass:emoticonCls];
    }, 0);
    if (!emoticon || !emoticon.superview) {
        twab_setPickerStatus(@"waiting: emote button not in chat input yet", nil);
        return;
    }

    TWABEmotePickerButton *btn = existing ?: twab_makePickerButton(chatInput, emoticon);
    objc_setAssociatedObject(chatInput, &twab_pickerButtonKey, btn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    if (!objc_getAssociatedObject(emoticon, &twab_pickerLongPressKey)) {
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
            initWithTarget:chatInput action:@selector(twab_emoticonLongPress:)];
        [emoticon addGestureRecognizer:lp];
        objc_setAssociatedObject(emoticon, &twab_pickerLongPressKey, lp, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    // Don't touch Twitch's layout at all while the button is turned off; it
    // gets placed on the first layout pass after the setting is switched back.
    if (!buttonWanted) {
        twab_setPickerStatus(@"button hidden by setting (long-press works)", emoticon);
        return;
    }

    UIStackView *stack = (UIStackView *)emoticon.superview;
    NSUInteger index = [stack isKindOfClass:UIStackView.class]
        ? [stack.arrangedSubviews indexOfObject:emoticon] : NSNotFound;
    if (index != NSNotFound) {
        [stack insertArrangedSubview:btn atIndex:index];
        twab_setPickerStatus(@"installed: in stack view", emoticon);
        return;
    }

    NSLayoutConstraint *link = twab_leadingLinkConstraint(emoticon, btn);
    if (!link) {
        twab_setPickerStatus(@"waiting: no layout link into emote button yet (long-press works)", emoticon);
        return;
    }
    BOOL emoticonIsFirst = link.firstItem == emoticon;
    NSLayoutConstraint *spliced = [NSLayoutConstraint
        constraintWithItem:emoticonIsFirst ? btn : link.firstItem
                 attribute:link.firstAttribute
                 relatedBy:link.relation
                    toItem:emoticonIsFirst ? link.secondItem : btn
                 attribute:link.secondAttribute
                multiplier:link.multiplier
                  constant:link.constant];
    spliced.priority = link.priority;
    [emoticon.superview addSubview:btn];
    link.active = NO;
    [NSLayoutConstraint activateConstraints:@[
        spliced,
        [btn.trailingAnchor constraintEqualToAnchor:emoticon.leadingAnchor],
        [btn.centerYAnchor constraintEqualToAnchor:emoticon.centerYAnchor],
        [btn.heightAnchor constraintEqualToAnchor:emoticon.heightAnchor],
    ]];
    twab_setPickerStatus([NSString stringWithFormat:@"installed: spliced after %@",
                             NSStringFromClass([(emoticonIsFirst ? link.secondItem : link.firstItem) class])],
                         emoticon);
}

%hook _TtC6Twitch13ChatInputView
- (void)layoutSubviews {
    %orig;
    UIView *view = (UIView *)self;
    // Defer so we never mutate the row in the middle of its layout pass.
    dispatch_async(dispatch_get_main_queue(), ^{ twab_installPickerButton(view); });
}
%end

// ─── React Native chat (Twitch 31.x) ────────────────────────────────────────
// The React Native chat's input is twitch_rn_emote_input.TwitchEmoteInputView
// wrapping a UITextView; its emote button is a generic React Native view we
// can't reliably find, and React Native owns (and recycles) the layout. So
// instead of a button in the row, the chat text view gets a slim keyboard
// accessory bar with a 7TV button — independent of React Native's layout, and
// visible exactly while typing. insertText: on that text view goes through its
// delegate (textViewDidChange: → onChangeText), so the chat sees it as typing.

@interface TWABKeyboardBar : UIInputView
@property (nonatomic, weak) UIView<UITextInput> *target;
@end

@implementation TWABKeyboardBar

- (instancetype)init {
    if ((self = [super initWithFrame:CGRectMake(0, 0, UIScreen.mainScreen.bounds.size.width, 40)
                      inputViewStyle:UIInputViewStyleKeyboard])) {
        self.allowsSelfSizing = YES;
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        [btn setTitle:@"7TV" forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightHeavy];
        btn.accessibilityLabel = @"7TV, BetterTTV and FrankerFaceZ emotes";
        btn.accessibilityIdentifier = @"twab-7tv-keyboard";
        btn.translatesAutoresizingMaskIntoConstraints = NO;
        [btn addTarget:self action:@selector(openPicker) forControlEvents:UIControlEventTouchUpInside];
        UILabel *hint = [UILabel new];
        hint.text = @"7TV · BTTV · FFZ emotes";
        hint.font = [UIFont systemFontOfSize:13];
        hint.textColor = UIColor.secondaryLabelColor;
        hint.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:btn];
        [self addSubview:hint];
        [NSLayoutConstraint activateConstraints:@[
            [self.heightAnchor constraintEqualToConstant:40],
            [btn.leadingAnchor constraintEqualToAnchor:self.safeAreaLayoutGuide.leadingAnchor constant:12],
            [btn.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [hint.leadingAnchor constraintEqualToAnchor:btn.trailingAnchor constant:8],
            [hint.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        ]];
        // The hint is part of the tap target too.
        [self addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self
                                                                           action:@selector(openPicker)]];
    }
    return self;
}

- (void)openPicker {
    UIView<UITextInput> *target = self.target;
    if (target) twab_presentPicker(nil, target);
}

@end

static char twab_keyboardBarKey;

// ── Long-press on the React Native chat's emote button ──
// The button is a generic React Native view, so it's found by its
// accessibility label / testID (React Native maps testID to
// accessibilityIdentifier) containing "emote", within the chat input's row.

@interface TWABRNLongPress : NSObject
@property (nonatomic, weak) UIView<UITextInput> *target;
@property (nonatomic, weak) UIView *button;
@end

@implementation TWABRNLongPress
- (void)fired:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    // Cancel React Native's own touch so the button's tap doesn't also fire
    // (opening Twitch's palette under our sheet) when the finger lifts.
    // Toggling a recognizer's `enabled` cancels its in-flight touches.
    for (UIView *v = g.view; v; v = v.superview) {
        for (UIGestureRecognizer *r in v.gestureRecognizers) {
            if (r != g && [NSStringFromClass(r.class) containsString:@"TouchHandler"]) {
                r.enabled = NO;
                r.enabled = YES;
            }
        }
    }
    UIView<UITextInput> *target = self.target;
    if (target) twab_presentPicker(nil, target);
}
@end

static char twab_rnLongPressKey;

static BOOL twab_mentionsEmote(UIView *v) {
    NSString *s = [NSString stringWithFormat:@"%@ %@", v.accessibilityIdentifier ?: @"",
                                                       v.accessibilityLabel ?: @""];
    return [s rangeOfString:@"emote" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [s rangeOfString:@"emoji" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static UIView *twab_findRNEmoteButton(UIView *root, UIView *exclude, NSUInteger depth) {
    if (!root || depth > 10) return nil;
    for (UIView *v in root.subviews) {
        if (v == exclude || v.hidden) continue;
        CGSize s = v.bounds.size;
        if (twab_mentionsEmote(v) && s.width >= 16 && s.width <= 80 && s.height >= 16 && s.height <= 80)
            return v;
        UIView *found = twab_findRNEmoteButton(v, exclude, depth + 1);
        if (found) return found;
    }
    return nil;
}

// One-time layout dump of the chat input's surroundings, so the button can be
// matched precisely if the label heuristic misses.
static void twab_dumpRNComposer(UIView *v, NSUInteger depth, NSUInteger *budget) {
    if (!v || depth > 8 || *budget == 0) return;
    (*budget)--;
    NSMutableString *line = [NSMutableString string];
    for (NSUInteger i = 0; i < depth; i++) [line appendString:@". "];
    [line appendFormat:@"%@ %@", NSStringFromClass(v.class), NSStringFromCGRect(v.frame)];
    if (v.hidden) [line appendString:@" HIDDEN"];
    if (v.accessibilityIdentifier.length) [line appendFormat:@" id=%@", v.accessibilityIdentifier];
    if (v.accessibilityLabel.length) [line appendFormat:@" ax=\"%@\"", v.accessibilityLabel];
    if (v.gestureRecognizers.count) [line appendFormat:@" gr=%lu", (unsigned long)v.gestureRecognizers.count];
    os_log(OS_LOG_DEFAULT, "[TWAB-RNComposer] %{public}@", line);
    for (UIView *s in v.subviews) twab_dumpRNComposer(s, depth + 1, budget);
}

static void twab_installRNLongPress(UIView *emoteInput, UITextView *tv) {
    // Already attached to a live button for this input? (React Native can
    // recycle the button view, so re-search once it leaves the window.)
    TWABRNLongPress *existing = objc_getAssociatedObject(emoteInput, &twab_rnLongPressKey);
    if (existing.button.window) {
        existing.target = (UIView<UITextInput> *)tv;
        return;
    }
    // Search outward from the input: the emote button sits in the same row.
    UIView *button = nil, *scope = emoteInput;
    for (NSUInteger i = 0; i < 4 && scope.superview && !button; i++) {
        scope = scope.superview;
        button = twab_findRNEmoteButton(scope, emoteInput, 0);
    }
    if (!button) {
        static BOOL dumped;
        if (!dumped && scope) {
            dumped = YES;
            os_log(OS_LOG_DEFAULT, "[TWAB-Picker] React Native emote button not found; dumping chat input row");
            NSUInteger budget = 150;
            twab_dumpRNComposer(scope, 0, &budget);
        }
        return;
    }
    TWABRNLongPress *handler = objc_getAssociatedObject(button, &twab_rnLongPressKey);
    if (handler) {
        handler.target = (UIView<UITextInput> *)tv;
        objc_setAssociatedObject(emoteInput, &twab_rnLongPressKey, handler, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    handler = [TWABRNLongPress new];
    handler.target = (UIView<UITextInput> *)tv;
    handler.button = button;
    objc_setAssociatedObject(emoteInput, &twab_rnLongPressKey, handler, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
        initWithTarget:handler action:@selector(fired:)];
    lp.cancelsTouchesInView = YES;
    [button addGestureRecognizer:lp];
    // The recognizer holds its target weakly; keep the handler alive with it.
    objc_setAssociatedObject(button, &twab_rnLongPressKey, handler, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(handler, &twab_rnLongPressKey, lp, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    os_log(OS_LOG_DEFAULT, "[TWAB-Picker] React Native emote button long-press attached: %{public}@ id=%{public}@ ax=\"%{public}@\"",
           NSStringFromClass(button.class), button.accessibilityIdentifier ?: @"",
           button.accessibilityLabel ?: @"");
}

static void twab_installKeyboardBar(UIView *emoteInput) {
    UITextView *tv = (UITextView *)twab_findSubview(emoteInput, ^BOOL(UIView *v) {
        return [v isKindOfClass:UITextView.class];
    }, 0);
    if (!tv) return;
    // Hold-the-emote-button works whenever 3rd-party emotes are on — like
    // native chat, "Hide 7TV Bar" only removes the visible bar (or button).
    if ([tweakDefaults boolForKey:TWABKeyEmotesEnabled]) twab_installRNLongPress(emoteInput, tv);
    TWABKeyboardBar *bar = objc_getAssociatedObject(tv, &twab_keyboardBarKey);
    BOOL wanted = [tweakDefaults boolForKey:TWABKeyEmotesEnabled] &&
                  ![tweakDefaults boolForKey:TWABKeyHidePickerButton];
    UIView *current = tv.inputAccessoryView;
    if (wanted) {
        if (current && current != bar) {
            // Twitch set its own accessory; don't clobber it.
            twab_setPickerStatus(@"React Native chat: text view already has a keyboard accessory", nil);
            return;
        }
        if (current == bar && bar) return;
        if (!bar) {
            bar = [TWABKeyboardBar new];
            objc_setAssociatedObject(tv, &twab_keyboardBarKey, bar, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        bar.target = (UIView<UITextInput> *)tv;
        tv.inputAccessoryView = bar;
        if (tv.inputAccessoryView != bar) {
            twab_setPickerStatus(@"React Native chat: text view ignores keyboard accessories", nil);
            return;
        }
        if (tv.isFirstResponder) [tv reloadInputViews];
        twab_setPickerStatus(@"installed: React Native chat, 7TV bar above keyboard", nil);
    } else if (current && current == bar) {
        tv.inputAccessoryView = nil;
        if (tv.isFirstResponder) [tv reloadInputViews];
        twab_setPickerStatus(@"React Native chat: 7TV bar off", nil);
    }
}

%hook _TtC21twitch_rn_emote_input20TwitchEmoteInputView
- (void)didMoveToWindow {
    %orig;
    UIView *view = (UIView *)self;
    if (view.window) dispatch_async(dispatch_get_main_queue(), ^{ twab_installKeyboardBar(view); });
}
- (void)layoutSubviews {
    %orig;
    UIView *view = (UIView *)self;
    // Cheap when already installed; also picks up the settings toggle.
    dispatch_async(dispatch_get_main_queue(), ^{ twab_installKeyboardBar(view); });
}
%end
