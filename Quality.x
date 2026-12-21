#import <Network/Network.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <stdatomic.h>
#import "SettingsKeys.h"
#import "TWABLogTools.h"

// ─── Default Quality ─────────────────────────────────────────────────────────
// Twitch saves a quality picked by hand, but drops it as soon as a stream
// doesn't offer an exact match. This applies the chosen default to each stream
// (next one down, else the lowest) through the player view's own setQuality:,
// the call the gear menu makes. A quality picked by hand lasts for that stream.

extern NSUserDefaults *tweakDefaults;

@interface IVSQuality : NSObject
@property (nonatomic, readonly) NSString *name;
@property (nonatomic, readonly) float framerate;
@property (nonatomic, readonly) NSInteger bitrate;
@property (nonatomic, readonly) NSArray *sourceGroups;  // strings, or IVSSourceGroup
@end

// CMTime's layout, so CoreMedia needn't be linked.
typedef struct { int64_t value; int32_t timescale; uint32_t flags; int64_t epoch; } TWABTime;

@interface IVSPlayer : NSObject
@property (nonatomic, readonly) TWABTime liveLatency;  // invalid (flags & 1 == 0) on VODs
@property (nonatomic, readonly) float playbackRate;
@property (nonatomic, readonly) NSArray<IVSQuality *> *qualities;
@property (nonatomic, readonly) IVSQuality *quality;
@property (nonatomic, readonly) id sourceGroup;  // IVSSourceGroup on 32.3, not a string
@property (nonatomic, readonly) BOOL autoQualityMode;
@end

@interface IVSPlayerView : UIView
@property (nonatomic, readonly) IVSPlayer *player;
@end

@interface TwitchIVSPlayerView : UIView
@property (nonatomic, readonly) NSString *streamUrl;
@property (nonatomic, readonly) BOOL ownsMediaSession;
@property (nonatomic, readonly) BOOL qualityCapEnabled;
- (void)setQuality:(NSString *)name;
@end

// Per player (they're pooled and move between views). Main thread only, except
// `loading`.
@interface TWABQualityState : NSObject
@property (atomic) BOOL loading;                // new source: `qualities` is still the old one's
@property (nonatomic, copy) NSString *url;      // source the quality was last applied to
@property (nonatomic, copy) NSString *content;  // channel / VOD it belongs to
@property (nonatomic) CFAbsoluteTime appliedAt;
@property (nonatomic) BOOL manual;              // picked by hand on this stream
@property (nonatomic) NSInteger manualLines;    // what was picked; 0 = Auto / audio
@property (nonatomic) int reapplies;
@property (nonatomic, weak) TwitchIVSPlayerView *view;
// Playback log (main thread): stalls after the first frame, and falling behind live.
@property (nonatomic) BOOL played;
@property (nonatomic) CFAbsoluteTime bufferingSince;
@property (nonatomic) double lowLatency, lastRate;
@property (nonatomic) BOOL behind;
@end
@implementation TWABQualityState
@end

#define QLOG(fmt, ...) os_log(OS_LOG_DEFAULT, "[TWAB-Quality] " fmt, ##__VA_ARGS__)

static char twab_qualityStateKey;
static BOOL twab_settingQuality;  // main thread: this call is ours
static atomic_bool twab_onCellular;

static TWABQualityState *twab_qualityState(id player) {
  @synchronized (player) {
    TWABQualityState *s = objc_getAssociatedObject(player, &twab_qualityStateKey);
    if (!s) {
      s = [TWABQualityState new];
      objc_setAssociatedObject(player, &twab_qualityStateKey, s, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return s;
  }
}

// 0 = leave it to Twitch, TWABQualitySource = highest, otherwise lines (1080…).
// Non-static: SubVOD.x reads it to pick the sub-only VOD's single rendition.
NSInteger twab_wantedQuality(void) {
  if (atomic_load(&twab_onCellular)) {
    NSInteger cell = [tweakDefaults integerForKey:TWABKeyDefaultQualityCellular];
    if (cell == TWABQualityTwitchOnCellular) return 0;
    if (cell) return cell;  // 0 = same as Wi-Fi
  }
  return [tweakDefaults integerForKey:TWABKeyDefaultQuality];
}

// IVS getters checked before use: sourceGroup turned from a string into an
// object in 32.3 and crashed dual-format channels (issue #29). If another one
// changes type, Default Quality stops (with one log line) instead of crashing.
static void twab_logWrongType(const char *what, id v) {
  static NSMutableSet *seen;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ seen = [NSMutableSet set]; });
  NSString *key = @(what);
  @synchronized (seen) {
    if ([seen containsObject:key]) return;
    [seen addObject:key];
  }
  os_log(OS_LOG_DEFAULT, "[TWAB-Quality] %{public}s is %{public}@, not a string; skipping",
         what, NSStringFromClass(object_getClass(v)));
}

static NSString *twab_qName(IVSQuality *q) {
  id v = [q respondsToSelector:@selector(name)] ? q.name : nil;
  if (!v || [v isKindOfClass:NSString.class]) return v;
  twab_logWrongType("IVSQuality.name", v);
  return nil;
}

static NSString *twab_viewStreamUrl(TwitchIVSPlayerView *view) {
  id v = [view respondsToSelector:@selector(streamUrl)] ? view.streamUrl : nil;
  if (!v || [v isKindOfClass:NSString.class]) return v;
  if ([v isKindOfClass:NSURL.class]) return [v absoluteString];
  twab_logWrongType("TwitchIVSPlayerView.streamUrl", v);
  return nil;
}

static NSArray<IVSQuality *> *twab_qualities(IVSPlayer *player) {
  id v = [player respondsToSelector:@selector(qualities)] ? player.qualities : nil;
  return [v isKindOfClass:NSArray.class] ? v : nil;
}

// The number a name starts with ("1080p60" -> 1080). Portrait renditions are
// named the same way, so this works where the pixel height wouldn't. 0 = audio.
static NSInteger twab_qualityLines(IVSQuality *q) {
  return twab_qName(q).integerValue;
}

// A source group as a string to compare. Streams with both a landscape and a
// portrait feed (dual format) give the player an IVSSourceGroup object, not a
// string; calling -length on it crashed opening those channels. Reads the
// first string-returning name-like getter; nil (no filtering) if none.
static NSString *twab_groupKey(id g) {
  if (!g) return nil;
  if ([g isKindOfClass:NSString.class]) return g;
  static const char *names[] = {"name", "identifier", "groupId", "groupID", "sourceGroup", "rawValue", "value"};
  for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
    Method m = class_getInstanceMethod(object_getClass(g), sel_registerName(names[i]));
    if (!m) continue;
    char ret[8] = {0};
    method_getReturnType(m, ret, sizeof(ret));
    if (ret[0] != '@') continue;
    id v = ((id (*)(id, SEL))method_getImplementation(m))(g, method_getName(m));
    if ([v isKindOfClass:NSString.class]) return v;
  }
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSMutableArray *found = [NSMutableArray array];
    unsigned int n = 0;
    Method *list = class_copyMethodList(object_getClass(g), &n);
    for (unsigned int i = 0; i < n && i < 40; i++) [found addObject:NSStringFromSelector(method_getName(list[i]))];
    free(list);
    os_log(OS_LOG_DEFAULT, "[TWAB-Quality] source group %{public}@ has no name; methods %{public}@",
           NSStringFromClass(object_getClass(g)), [found componentsJoinedByString:@","]);
  });
  return nil;
}

static BOOL twab_qualityInGroup(IVSQuality *q, NSString *group) {
  if (!group.length) return YES;
  NSArray *groups = [q respondsToSelector:@selector(sourceGroups)] ? q.sourceGroups : nil;
  if (![groups isKindOfClass:NSArray.class] || !groups.count) return YES;
  for (id g in groups) if ([twab_groupKey(g) isEqualToString:group]) return YES;
  return NO;
}

static IVSQuality *twab_pickQuality(IVSPlayer *player, NSInteger wanted) {
  NSString *group = [player respondsToSelector:@selector(sourceGroup)] ? twab_groupKey(player.sourceGroup) : nil;
  IVSQuality *best = nil, *lowest = nil;
  for (IVSQuality *q in twab_qualities(player)) {
    NSInteger lines = twab_qualityLines(q);
    if (lines <= 0) continue;
    if (!twab_qualityInGroup(q, group)) continue;
    NSInteger lowLines = twab_qualityLines(lowest);
    if (!lowest || lines < lowLines || (lines == lowLines && q.bitrate < lowest.bitrate)) lowest = q;
    if (lines > wanted) continue;
    NSInteger bestLines = twab_qualityLines(best);
    if (!best || lines > bestLines ||
        (lines == bestLines && (q.framerate > best.framerate + 1 ||
                                (fabsf(q.framerate - best.framerate) <= 1 && q.bitrate > best.bitrate))))
      best = q;
  }
  return best ?: lowest;
}

// "channel/name" or "vod/123" for a playlist URL; nil for clips and the rest.
static NSString *twab_contentKey(NSString *url) {
  NSString *path = [NSURL URLWithString:url ?: @""].path.lowercaseString;
  if (![path hasSuffix:@".m3u8"]) return nil;
  NSString *last = path.lastPathComponent.stringByDeletingPathExtension;
  if ([path containsString:@"/vod/"]) return [@"vod/" stringByAppendingString:last];
  if ([path containsString:@"/channel/hls/"]) return [@"channel/" stringByAppendingString:last];
  return nil;
}

static NSString *twab_qualityNames(IVSPlayer *player) {
  NSMutableArray *names = [NSMutableArray array];
  for (IVSQuality *q in twab_qualities(player)) [names addObject:twab_qName(q) ?: @"?"];
  return [names componentsJoinedByString:@","];
}

static void twab_setQuality(TwitchIVSPlayerView *view, IVSPlayer *player, const char *why) {
  TWABQualityState *s = twab_qualityState(player);
  NSInteger target = s.manual ? s.manualLines : twab_wantedQuality();
  IVSQuality *q = target ? twab_pickQuality(player, target) : nil;
  NSString *name = twab_qName(q);
  if (!name.length) return;
  if (player.autoQualityMode || ![twab_qName(player.quality) isEqualToString:name]) {
    twab_settingQuality = YES;
    [view setQuality:name];
    twab_settingQuality = NO;
  }
  QLOG("%{public}@: %{public}@ (%{public}s%{public}s, %{public}s), offers %{public}@", s.content, name, why,
       s.manual ? ", kept hand pick" : "", atomic_load(&twab_onCellular) ? "cellular" : "wifi",
       twab_qualityNames(player));
}

// Real streams own the media session; feed previews don't and are capped.
static void twab_applyDefaultQuality(TwitchIVSPlayerView *view, IVSPlayer *player) {
  if (!twab_wantedQuality() || !view.ownsMediaSession || view.qualityCapEnabled) return;
  TWABQualityState *s = twab_qualityState(player);
  NSString *url = twab_viewStreamUrl(view), *content = twab_contentKey(url);
  if (s.loading || !content || !twab_qualities(player).count) return;
  BOOL sameView = s.view == view;
  if (sameView && [s.url isEqualToString:url]) return;
  // A hand pick lasts through reloads and rewinding on the stream it was made
  // on; opening a stream again (a new view) starts from the default.
  BOOL rewind = [tweakDefaults boolForKey:TWABKeyStreamRewind] &&
                [s.content hasPrefix:@"channel/"] && [content hasPrefix:@"vod/"];
  if (!sameView || !([s.content isEqualToString:content] || rewind)) s.manual = NO;
  if (!(sameView && rewind)) s.content = content;
  s.view = view;
  s.url = url;
  s.reapplies = 0;
  s.appliedAt = CFAbsoluteTimeGetCurrent();
  twab_setQuality(view, player, "opened");
}

// Someone else changed the quality. While a source is loading or has just
// opened that's Twitch (restoring its own saved choice, or resetting a player
// it's done with), so ours goes back on; later it's the person watching.
static void twab_qualityChangedElsewhere(IVSPlayer *player, NSString *name) {
  if (!NSThread.isMainThread) {
    dispatch_async(dispatch_get_main_queue(), ^{ twab_qualityChangedElsewhere(player, name); });
    return;
  }
  TWABQualityState *s = objc_getAssociatedObject(player, &twab_qualityStateKey);
  if (!s.url || s.loading || !twab_wantedQuality()) return;
  TwitchIVSPlayerView *view = s.view;
  if (CFAbsoluteTimeGetCurrent() - s.appliedAt >= 3) {
    if (!view.window) return;  // closing: Twitch resetting the player
    s.manual = YES;
    s.manualLines = name.integerValue;
    QLOG("%{public}@: %{public}@ picked by hand", s.content, name);
    return;
  }
  if (s.reapplies >= 3) return;
  s.reapplies++;
  __weak TwitchIVSPlayerView *weakView = view;
  dispatch_async(dispatch_get_main_queue(), ^{
    TwitchIVSPlayerView *v = weakView;
    if (v && !s.loading && [s.url isEqualToString:twab_viewStreamUrl(v)]) twab_setQuality(v, player, "put back");
  });
}

// Pooled players report to PooledPlayerDelegateProxy, which calls the view in
// Swift, so the view's own callbacks can't be hooked. The player's
// onStateChanged: is the trigger instead, and the stream view showing a player
// is the one whose IVSPlayerView holds it.
static NSHashTable<TwitchIVSPlayerView *> *twab_playerViews(void) {
  static NSHashTable *views;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ views = [NSHashTable weakObjectsHashTable]; });
  return views;
}

static IVSPlayer *twab_playerInView(UIView *view, int depth) {
  static Class cls;
  if (!cls) cls = objc_getClass("IVSPlayerView");
  if (cls && [view isKindOfClass:cls]) return ((IVSPlayerView *)view).player;
  if (depth <= 0) return nil;
  for (UIView *sub in view.subviews) {
    IVSPlayer *p = twab_playerInView(sub, depth - 1);
    if (p) return p;
  }
  return nil;
}

static void twab_playerReady(IVSPlayer *player) {
  if (!twab_wantedQuality()) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    for (TwitchIVSPlayerView *v in twab_playerViews().allObjects)
      if (twab_playerInView(v, 4) == player) twab_applyDefaultQuality(v, player);
  });
}

// The view may take over a player that's already playing.
static void twab_viewChanged(TwitchIVSPlayerView *view) {
  [twab_playerViews() addObject:view];
  __weak TwitchIVSPlayerView *weakView = view;
  dispatch_async(dispatch_get_main_queue(), ^{
    TwitchIVSPlayerView *v = weakView;
    IVSPlayer *player = v ? twab_playerInView(v, 4) : nil;
    if (player) twab_applyDefaultQuality(v, player);
  });
}

%hook TwitchIVSPlayerView
- (void)setOwnsMediaSession:(BOOL)owns {
  %orig;
  if (owns) twab_viewChanged((TwitchIVSPlayerView *)self);
}
- (void)didMoveToWindow {
  %orig;
  if (((UIView *)self).window) twab_viewChanged((TwitchIVSPlayerView *)self);
}
- (void)setStreamUrl:(NSString *)url {
  %orig;
  twab_viewChanged((TwitchIVSPlayerView *)self);
}
%end

// ─── Playback log ────────────────────────────────────────────────────────────
// Choppy or out-of-sync playback left no trace in the log. This logs each stall
// after the first frame, and the stream falling behind live and catching up
// (the player speeds up to catch up, which looks choppy). Counts go into the
// stream summary.

static double twab_liveLatency(IVSPlayer *player) {
  if (![player respondsToSelector:@selector(liveLatency)]) return 0;
  TWABTime t = player.liveLatency;
  if (!(t.flags & 1) || t.timescale <= 0) return 0;
  return (double)t.value / t.timescale;
}

static void twab_resetPlayback(TWABQualityState *s) {
  s.played = NO;
  s.bufferingSince = 0;
  s.lowLatency = 0;
  s.lastRate = 1;
  s.behind = NO;
}

static void twab_playbackStateChanged(IVSPlayer *player, int state) {
  dispatch_async(dispatch_get_main_queue(), ^{
    TWABQualityState *s = twab_qualityState(player);
    if (state == 2 && s.played && !s.bufferingSince) s.bufferingSince = CFAbsoluteTimeGetCurrent();  // buffering
    if (state != 3) return;  // playing
    if (s.bufferingSince) {
      double secs = CFAbsoluteTimeGetCurrent() - s.bufferingSince;
      s.bufferingSince = 0;
      os_log(OS_LOG_DEFAULT, "[TWAB-Play] %{public}@ stalled %.1f s (quality %{public}@, live latency %.1f s)",
             s.content ?: @"stream", secs, twab_qName(player.quality) ?: @"-", twab_liveLatency(player));
      twab_notePlayerStall(secs);
    }
    s.played = YES;
  });
}

// Every 5 s, for players on screen: latency well above the stream's lowest
// means it fell behind; the playback speed shows the player catching up.
static void twab_checkPlayback(void) {
  for (TwitchIVSPlayerView *v in twab_playerViews().allObjects) {
    if (!v.window) continue;
    IVSPlayer *player = twab_playerInView(v, 4);
    if (!player) continue;
    TWABQualityState *s = objc_getAssociatedObject(player, &twab_qualityStateKey);
    if (!s.played || s.bufferingSince) continue;
    double lat = twab_liveLatency(player);
    if (lat > 0) {
      if (!s.lowLatency || lat < s.lowLatency) s.lowLatency = lat;
      if (!s.behind && lat > s.lowLatency + 2) {
        s.behind = YES;
        os_log(OS_LOG_DEFAULT, "[TWAB-Play] %{public}@ fell behind: live latency %.1f s (lowest %.1f s)",
               s.content ?: @"stream", lat, s.lowLatency);
        twab_notePlayerBehind();
      } else if (s.behind && lat < s.lowLatency + 1) {
        s.behind = NO;
        os_log(OS_LOG_DEFAULT, "[TWAB-Play] %{public}@ caught up: live latency %.1f s", s.content ?: @"stream", lat);
      }
    }
    if ([player respondsToSelector:@selector(playbackRate)]) {
      double rate = player.playbackRate;
      if (rate > 0 && fabs(rate - s.lastRate) >= 0.01) {
        os_log(OS_LOG_DEFAULT, "[TWAB-Play] %{public}@ playback speed %.2fx (live latency %.1f s)",
               s.content ?: @"stream", rate, lat);
        s.lastRate = rate;
      }
    }
  }
}

%hook IVSPlayer
- (void)load:(NSURL *)url configuration:(id)configuration {
  twab_qualityState(self).loading = YES;
  dispatch_async(dispatch_get_main_queue(), ^{ twab_resetPlayback(twab_qualityState(self)); });
  %orig;
}
- (void)loadSource:(id)source configuration:(id)configuration {
  twab_qualityState(self).loading = YES;
  dispatch_async(dispatch_get_main_queue(), ^{ twab_resetPlayback(twab_qualityState(self)); });
  %orig;
}
- (void)onStateChanged:(int)state {
  %orig;
  twab_playbackStateChanged((IVSPlayer *)self, state);
  if (state != 1 && state != 3) return;  // ready, playing
  twab_qualityState(self).loading = NO;
  twab_playerReady((IVSPlayer *)self);
}
- (void)setQuality:(IVSQuality *)quality {
  %orig;
  if (!NSThread.isMainThread || !twab_settingQuality)
    twab_qualityChangedElsewhere((IVSPlayer *)self, twab_qName(quality) ?: @"-");
}
- (void)setQuality:(IVSQuality *)quality adaptive:(BOOL)adaptive {
  %orig;
  if (!NSThread.isMainThread || !twab_settingQuality)
    twab_qualityChangedElsewhere((IVSPlayer *)self, twab_qName(quality) ?: @"-");
}
- (void)setAutoQualityMode:(BOOL)autoMode {
  BOOL was = ((IVSPlayer *)self).autoQualityMode;
  %orig;
  if (autoMode && !was && !(NSThread.isMainThread && twab_settingQuality))
    twab_qualityChangedElsewhere((IVSPlayer *)self, @"Auto");
}
%end

%ctor {
  %init;
  static nw_path_monitor_t monitor;
  monitor = nw_path_monitor_create();
  nw_path_monitor_set_queue(monitor, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
  nw_path_monitor_set_update_handler(monitor, ^(nw_path_t path) {
    atomic_store(&twab_onCellular, nw_path_uses_interface_type(path, nw_interface_type_cellular));
  });
  nw_path_monitor_start(monitor);
  static dispatch_source_t playTimer;
  playTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  dispatch_source_set_timer(playTimer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), 5 * NSEC_PER_SEC, NSEC_PER_SEC);
  dispatch_source_set_event_handler(playTimer, ^{ twab_checkPlayback(); });
  dispatch_resume(playTimer);
}
