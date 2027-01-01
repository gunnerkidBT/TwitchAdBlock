#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/log.h>
#import "SettingsKeys.h"

// ─── Stream volume ───────────────────────────────────────────────────────────
// Part of Play With Other Audio, to set Twitch against the music. Hold the player's mute button for a slider that turns Twitch down and nothing
// else. It sets the video player's own volume, not the phone's. Keep the finger
// down and slide, or let go and use the slider. A tap still mutes.

extern NSUserDefaults *tweakDefaults;

#define VLOG(fmt, ...) os_log(OS_LOG_DEFAULT, "[TWAB-Volume] " fmt, ##__VA_ARGS__)

@interface IVSPlayer : NSObject
@property (nonatomic) float volume;
@property (nonatomic) BOOL muted;
@end

static const float kLowest = 0.05;  // silence is what the mute button is for

static BOOL twab_volumeOn(void) { return [tweakDefaults boolForKey:TWABKeyPlayWithOtherAudio]; }

// Where the slider is, 0.05-1.
static float twab_level(void) {
    NSNumber *n = [tweakDefaults objectForKey:TWABKeyVolumeLevel];
    return [n isKindOfClass:NSNumber.class] ? MIN(1, MAX(kLowest, n.floatValue)) : 1;
}

// Squared: to the ear that's closer to even steps.
static float twab_gain(void) { return twab_volumeOn() ? twab_level() * twab_level() : 1; }

// ─── The player ──────────────────────────────────────────────────────────────
// Twitch sets volumes of its own (ads next to the stream, for one). Ours is a
// share of that, and Twitch reads back what it asked for.

static char kAsked;
static __thread int twab_raw;  // > 0: the player's real volume

static NSHashTable<IVSPlayer *> *twab_players(void) {
    static NSHashTable *t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [NSHashTable weakObjectsHashTable]; });
    return t;
}

static void twab_applyVolume(IVSPlayer *player) {
    @synchronized(twab_players()) { [twab_players() addObject:player]; }
    NSNumber *asked = objc_getAssociatedObject(player, &kAsked);
    float gain = twab_gain();
    if (!asked && gain == 1) return;  // never touched
    twab_raw++;
    if (!asked) {
        asked = @(player.volume);
        objc_setAssociatedObject(player, &kAsked, asked, OBJC_ASSOCIATION_RETAIN);
    }
    float want = asked.floatValue * gain;
    if (fabsf(player.volume - want) > 0.001) {
        player.volume = want;
#ifdef TWAB_TEST_SERVER
        VLOG("player %p: Twitch asked %.2f, set %.3f, now %.3f, muted %d", player, asked.floatValue, want, player.volume, player.muted);
#endif
    }
    twab_raw--;
}

static void twab_applyToAll(void) {
    NSArray *all;
    @synchronized(twab_players()) { all = twab_players().allObjects; }
    for (IVSPlayer *p in all) twab_applyVolume(p);
}

%hook IVSPlayer
- (void)setVolume:(float)volume {
    if (twab_raw) { %orig; return; }
#ifdef TWAB_TEST_SERVER
    VLOG("player %p: Twitch sets %.2f", self, volume);
#endif
    objc_setAssociatedObject(self, &kAsked, @(volume), OBJC_ASSOCIATION_RETAIN);
    %orig(volume * twab_gain());
    @synchronized(twab_players()) { [twab_players() addObject:(IVSPlayer *)self]; }
}
- (float)volume {
    NSNumber *asked = twab_raw ? nil : objc_getAssociatedObject(self, &kAsked);
    return asked ? asked.floatValue : %orig;
}
- (void)load:(NSURL *)url {
    %orig;
    twab_applyVolume((IVSPlayer *)self);
}
- (void)play {
    twab_applyVolume((IVSPlayer *)self);
    %orig;
}
%end

// ─── The slider ──────────────────────────────────────────────────────────────

@interface TWABVolumeBar : UIView
@property (nonatomic) UISlider *slider;
@property (nonatomic) UILabel *percent;
@property (nonatomic) CGSize windowSize;
@end

static __weak TWABVolumeBar *twab_bar;

@implementation TWABVolumeBar
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.92];
    self.layer.cornerRadius = frame.size.height / 2;
    self.accessibilityIdentifier = @"twab-volume-bar";
    CGFloat h = frame.size.height, w = frame.size.width;

    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"speaker.wave.2.fill"]];
    icon.tintColor = UIColor.whiteColor;
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.frame = CGRectMake(14, (h - 18) / 2, 22, 18);
    [self addSubview:icon];

    _percent = [[UILabel alloc] initWithFrame:CGRectMake(w - 56, 0, 44, h)];
    _percent.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
    _percent.textColor = UIColor.whiteColor;
    _percent.textAlignment = NSTextAlignmentRight;
    _percent.accessibilityIdentifier = @"twab-volume-percent";
    [self addSubview:_percent];

    _slider = [[UISlider alloc] initWithFrame:CGRectMake(44, 0, w - 104, h)];
    _slider.minimumValue = kLowest;
    _slider.maximumValue = 1;
    _slider.minimumTrackTintColor = [UIColor colorWithRed:0.57 green:0.28 blue:1 alpha:1];
    _slider.accessibilityIdentifier = @"twab-volume-slider";
    [_slider addTarget:self action:@selector(touched) forControlEvents:UIControlEventTouchDown];
    [_slider addTarget:self action:@selector(moved) forControlEvents:UIControlEventValueChanged];
    [_slider addTarget:self action:@selector(letGo) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [self addSubview:_slider];
    [self show:twab_level()];
    return self;
}
- (void)show:(float)level {
    self.slider.value = level;
    self.percent.text = [NSString stringWithFormat:@"%d%%", (int)lroundf(level * 100)];
}
- (void)setLevel:(float)level {
    level = MIN(1, MAX(kLowest, level));
    [self show:level];
    [tweakDefaults setFloat:level forKey:TWABKeyVolumeLevel];
    twab_applyToAll();
}
- (void)touched { [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(close) object:nil]; }
- (void)moved {
    [self setLevel:self.slider.value];
    // iOS lets the slider settle after the finger is gone.
    if (!self.slider.tracking) [self closeSoon];
}
- (void)letGo {
    VLOG("volume set to %d%%", (int)lroundf(twab_level() * 100));
    [self closeSoon];
}
- (void)closeSoon {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(close) object:nil];
    [self performSelector:@selector(close) withObject:nil afterDelay:3];
}
- (void)close {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(close) object:nil];
    if (twab_bar == self) twab_bar = nil;
    [UIView animateWithDuration:0.2 animations:^{ self.alpha = 0; } completion:^(BOOL done) { [self removeFromSuperview]; }];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    // Turned sideways: the button is somewhere else now.
    if (self.window && !CGSizeEqualToSize(self.window.bounds.size, self.windowSize)) [self close];
}
@end

static void twab_openBar(UIWindow *window, UIView *button) {
    [twab_bar close];
    CGRect b = [button convertRect:button.bounds toView:window], all = UIEdgeInsetsInsetRect(window.bounds, window.safeAreaInsets);
    CGFloat w = MIN(260, all.size.width - 16), h = 44;
    CGFloat x = MIN(MAX(CGRectGetMidX(b) - w / 2, CGRectGetMinX(all) + 8), CGRectGetMaxX(all) - w - 8);
    CGFloat y = CGRectGetMinY(b) - h - 8;
    if (y < CGRectGetMinY(all) + 4) y = CGRectGetMaxY(b) + 8;
    TWABVolumeBar *bar = [[TWABVolumeBar alloc] initWithFrame:CGRectMake(x, y, w, h)];
    bar.windowSize = window.bounds.size;
    bar.autoresizingMask = UIViewAutoresizingFlexibleWidth;  // so turning the phone lays it out
    bar.alpha = 0;
    [window addSubview:bar];
    twab_bar = bar;
    [UIView animateWithDuration:0.15 animations:^{ bar.alpha = 1; }];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    VLOG("slider opened at %d%%", (int)lroundf(twab_level() * 100));
}

// ─── Holding the mute button ─────────────────────────────────────────────────

@interface TWABVolumeHold : NSObject <UIGestureRecognizerDelegate>
@end

static UIView *twab_named(UIView *root, NSString *name) {
    if (root.hidden || root.alpha < 0.1) return nil;
    if ([root.accessibilityIdentifier isEqualToString:name]) return root;
    for (UIView *v in root.subviews) {
        UIView *hit = twab_named(v, name);
        if (hit) return hit;
    }
    return nil;
}

// The live player (with or without Stream Rewind) has a React Native button, the
// VOD player a UIButton of 24x24 points: for that one, close to it will do. The
// Live feed's previews have names of their own and keep Twitch's button.
static UIView *twab_muteButton(UITouch *touch) {
    for (UIView *v = touch.view; v; v = v.superview) {
        NSString *name = v.accessibilityIdentifier;
        if ([name isEqualToString:@"player-controls-mute"] || [name isEqualToString:@"mute_button"]) return v;
        if ([name isEqualToString:@"theater-view"]) {
            if ([touch.view isKindOfClass:UIControl.class]) return nil;  // another button
            UIView *button = twab_named(v, @"mute_button");
            return button && CGRectContainsPoint(CGRectInset(button.bounds, -12, -12), [touch locationInView:button]) ? button : nil;
        }
    }
    return nil;
}

@implementation TWABVolumeHold {
    __weak UIView *_button;
    CGFloat _startX;
    float _startLevel;
}
+ (instancetype)shared {
    static TWABVolumeHold *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [self new]; });
    return s;
}
- (void)watch:(UIWindow *)window {
    static char kWatched;
    if (!window || objc_getAssociatedObject(window, &kWatched)) return;
    objc_setAssociatedObject(window, &kWatched, @YES, OBJC_ASSOCIATION_RETAIN);
    UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(held:)];
    hold.minimumPressDuration = 0.35;
    hold.delegate = self;
    [window addGestureRecognizer:hold];
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)touch {
    if (!twab_volumeOn()) return NO;
    UIView *button = twab_muteButton(touch);
    if (button) _button = button;
    return button != nil;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other { return YES; }
- (void)held:(UILongPressGestureRecognizer *)g {
    UIWindow *window = (UIWindow *)g.view;
    CGFloat x = [g locationInView:window].x;
    if (g.state == UIGestureRecognizerStateBegan) {
        UIView *button = _button;
        if (!button.window) return;
        // React Native would mute when the finger comes up.
        for (UIView *v = button; v; v = v.superview)
            for (UIGestureRecognizer *r in v.gestureRecognizers)
                if (r != g && r.enabled && [NSStringFromClass(r.class) containsString:@"TouchHandler"]) {
                    r.enabled = NO;
                    r.enabled = YES;
                }
        _startX = x;
        _startLevel = twab_level();
        twab_openBar(window, button);
    } else if (g.state == UIGestureRecognizerStateChanged) {
        // A finger never rests quite still.
        CGFloat moved = x - _startX;
        if (fabs(moved) > 6) {
            // As far as the slider itself, or less if the edge of the screen is
            // closer (the button can be in either corner).
            BOOL up = moved > 0;
            CGFloat room = (up ? window.bounds.size.width - _startX : _startX) - 18, left = up ? 1 - _startLevel : _startLevel - kLowest;
            CGFloat full = left > 0.01 ? MIN(156, MAX(70, room / left)) : 156;
            [twab_bar setLevel:_startLevel + (moved - copysign(6, moved)) / full];
        }
    } else if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        [twab_bar letGo];
    }
}
@end

// The setting changed (TWABSettingsVC.m).
void twab_streamVolumeChanged(void) {
    twab_applyToAll();
}

%ctor {
    %init;
    [NSNotificationCenter.defaultCenter addObserverForName:UIWindowDidBecomeVisibleNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        if ([n.object isKindOfClass:UIWindow.class]) [TWABVolumeHold.shared watch:n.object];
    }];
}
