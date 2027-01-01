#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/log.h>
#import "SettingsKeys.h"
#import "TWABStrings.h"

// ─── Music volume ────────────────────────────────────────────────────────────
// Part of Play With Other Audio. Hold the player's mute button for a slider that
// turns the other app down and leaves Twitch alone. Keep the finger down and
// slide, or let go and use the slider. A tap still mutes. OtherAudio.x does the
// turning down.

extern NSUserDefaults *tweakDefaults;
extern void twab_musicVolumeMoved(void);  // OtherAudio.x

#define VLOG(fmt, ...) os_log(OS_LOG_DEFAULT, "[TWAB-Volume] " fmt, ##__VA_ARGS__)

static BOOL twab_volumeOn(void) { return [tweakDefaults boolForKey:TWABKeyPlayWithOtherAudio]; }

// Where the slider is: 1 = the music as it is.
static float twab_level(void) {
    NSNumber *n = [tweakDefaults objectForKey:TWABKeyMusicVolume];
    return [n isKindOfClass:NSNumber.class] ? MIN(1, MAX(0, n.floatValue)) : 1;
}

BOOL twab_musicLowered(void) { return twab_volumeOn() && twab_level() < 1; }

// 1% at the left end, not silence. Squared: to the ear that's closer to even steps.
float twab_musicVolume(void) {
    float v = 0.1f + 0.9f * twab_level();
    return v * v;
}
static int twab_percent(void) { return 1 + (int)lroundf(twab_level() * 99); }

// ─── The slider ──────────────────────────────────────────────────────────────

// Apple's slider moves less than the finger on iOS 27 (80% or so): from the
// middle, the end was past the edge of the screen.
@interface TWABMusicSlider : UIControl
@property (nonatomic) float value;
@end

@implementation TWABMusicSlider {
    UIView *_line, *_thumb;
    CGFloat _grab;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    UIView *(^add)(CGFloat, CGFloat, CGFloat) = ^(CGFloat w, CGFloat h, CGFloat white) {
        UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, h)];
        v.backgroundColor = [UIColor colorWithWhite:1 alpha:white];
        v.layer.cornerRadius = MIN(w, h) / 2;
        v.userInteractionEnabled = NO;
        [self addSubview:v];
        return v;
    };
    _line = add(frame.size.width, 4, 0.3);
    _thumb = add(28, 28, 1);
    _line.center = CGPointMake(frame.size.width / 2, frame.size.height / 2);
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitAdjustable;
    return self;
}
- (CGFloat)way { return self.bounds.size.width - 28; }
- (CGFloat)xFor:(float)value { return 14 + value * self.way; }
- (void)setValue:(float)value {
    _value = MIN(1, MAX(0, value));
    _thumb.center = CGPointMake([self xFor:_value], self.bounds.size.height / 2);
}
- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    CGFloat off = [touch locationInView:self].x - _thumb.center.x;
    _grab = fabs(off) < 30 ? off : 0;  // further away: the thumb comes to the finger
    return [self continueTrackingWithTouch:touch withEvent:event];
}
- (BOOL)continueTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    float before = _value;
    self.value = ([touch locationInView:self].x - _grab - 14) / self.way;
    if (_value != before) [self sendActionsForControlEvents:UIControlEventValueChanged];
    return YES;
}
- (void)step:(float)by {
    self.value = _value + by;
    [self sendActionsForControlEvents:UIControlEventValueChanged];
}
- (void)accessibilityIncrement { [self step:0.1]; }
- (void)accessibilityDecrement { [self step:-0.1]; }
@end

@interface TWABVolumeBar : UIView
@property (nonatomic) TWABMusicSlider *slider;
@property (nonatomic) UILabel *percent;
@property (nonatomic) CGSize windowSize;
@end

static __weak TWABVolumeBar *twab_bar;

@implementation TWABVolumeBar
- (UILabel *)label:(NSString *)text frame:(CGRect)frame {
    UILabel *l = [[UILabel alloc] initWithFrame:frame];
    l.text = text;
    l.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    l.textColor = UIColor.whiteColor;
    l.textAlignment = NSTextAlignmentCenter;
    l.adjustsFontSizeToFitWidth = YES;
    l.minimumScaleFactor = 0.7;
    [self addSubview:l];
    return l;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.92];
    self.layer.cornerRadius = frame.size.height / 2;
    self.accessibilityIdentifier = @"twab-volume-bar";
    CGFloat h = frame.size.height, w = frame.size.width;
    [self label:LOC(@"musicvolume.label", @"Music") frame:CGRectMake(12, 0, 44, h)];
    _percent = [self label:@"" frame:CGRectMake(w - 56, 0, 44, h)];
    _percent.accessibilityIdentifier = @"twab-volume-percent";

    _slider = [[TWABMusicSlider alloc] initWithFrame:CGRectMake(60, 0, w - 120, h)];
    _slider.value = twab_level();
    _slider.accessibilityIdentifier = @"twab-volume-slider";
    [_slider addTarget:self action:@selector(touched) forControlEvents:UIControlEventTouchDown];
    [_slider addTarget:self action:@selector(moved) forControlEvents:UIControlEventValueChanged];
    [_slider addTarget:self action:@selector(letGo) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [self addSubview:_slider];
    _slider.accessibilityLabel = LOC(@"musicvolume.label", @"Music");
    [self showPercent];
    return self;
}
- (void)showPercent {
    self.percent.text = [NSString stringWithFormat:@"%d%%", twab_percent()];
}
- (void)setLevel:(float)level {
    level = MIN(1, MAX(0, level));
    if (level > 0.98) level = 1;
    if (!self.slider.tracking) self.slider.value = level;
    if (level == twab_level()) return;
    [tweakDefaults setFloat:level forKey:TWABKeyMusicVolume];
    [self showPercent];
    // Takes iOS a tenth of a second each time; the finger shouldn't wait for it.
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("twab.musicvolume", DISPATCH_QUEUE_SERIAL); });
    static _Atomic BOOL waiting;
    if (waiting) return;
    waiting = YES;
    dispatch_async(queue, ^{
        waiting = NO;
        twab_musicVolumeMoved();
    });
}
- (void)touched { [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(close) object:nil]; }
- (void)moved {
    [self setLevel:self.slider.value];
    if (!self.slider.tracking) [self closeSoon];
}
- (void)letGo {
    self.slider.value = twab_level();
    VLOG("music set to %d%%", twab_percent());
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
    CGFloat w = MIN(300, all.size.width - 16), h = 44;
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
    VLOG("slider opened at %d%%", twab_percent());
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
            CGFloat room = (up ? window.bounds.size.width - _startX : _startX) - 18, left = up ? 1 - _startLevel : _startLevel;
            CGFloat full = left > 0.01 ? MIN(152, MAX(70, room / left)) : 152;
            [twab_bar setLevel:_startLevel + (moved - copysign(6, moved)) / full];
        }
    } else if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        [twab_bar letGo];
    }
}
@end

%ctor {
    [NSNotificationCenter.defaultCenter addObserverForName:UIWindowDidBecomeVisibleNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        if ([n.object isKindOfClass:UIWindow.class]) [TWABVolumeHold.shared watch:n.object];
    }];
}
