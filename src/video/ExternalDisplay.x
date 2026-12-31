#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/log.h>
#import "SettingsKeys.h"
#import "TWABStrings.h"

// ─── Play on External Display ────────────────────────────────────────────────
// With a screen plugged in (or mirrored to), the stream fills that screen and
// the phone keeps chat and the controls. iOS mirrors the phone unless the app
// has a window on the screen:
//   iOS 27 and later: only after a view controller registers a "scene accessory"
//   before that:      iOS asks the app delegate for a scene by itself
// The picture there is our own IVSPlayerLayer on Twitch's player, so it's the
// same stream, already loaded. A player draws in one layer only, so the phone's
// is empty meanwhile. iOS takes the screen back when another app is in front:
// the stream then goes on in a floating window.

extern NSUserDefaults *tweakDefaults;

#define XLOG(fmt, ...) os_log(OS_LOG_DEFAULT, "[TWAB-External] " fmt, ##__VA_ARGS__)

@interface IVSPlayer : NSObject
@property (nonatomic, readonly) NSInteger state;  // 3 = playing
@property (nonatomic) BOOL muted;
- (void)pause;
- (void)play;
@property (nonatomic, readonly) id delegate;
@end

@interface IVSPlayerLayer : CALayer
@property (nonatomic) IVSPlayer *player;
@end

@interface TwitchIVSPlayerView : UIView
@property (nonatomic, readonly) BOOL ownsMediaSession;
@end

static BOOL twab_externalOn(void) { return [tweakDefaults boolForKey:TWABKeyExternalDisplay]; }

// ─── The other screen ────────────────────────────────────────────────────────

@interface TWABExternalView : UIView
@property (nonatomic) IVSPlayerLayer *video;
@property (nonatomic) UILabel *hint;
@end

@implementation TWABExternalView
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = UIColor.blackColor;
    _hint = [UILabel new];
    _hint.text = LOC(@"external.hint", @"Open a stream on your phone");
    _hint.textColor = [UIColor colorWithWhite:1 alpha:0.5];
    _hint.font = [UIFont systemFontOfSize:28 weight:UIFontWeightMedium];
    _hint.textAlignment = NSTextAlignmentCenter;
    [self addSubview:_hint];
    Class layerClass = objc_getClass("IVSPlayerLayer");
    if (layerClass) {
        _video = [layerClass new];
        _video.hidden = YES;
        [self.layer addSublayer:_video];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _hint.frame = self.bounds;
    _video.frame = self.bounds;
    [CATransaction commit];
}
@end

// Over Twitch's video on the phone while it plays on the other screen.
@interface TWABExternalCover : UIView
@end

@implementation TWABExternalCover {
    UILabel *_label;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = UIColor.blackColor;
    self.userInteractionEnabled = NO;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _label = [UILabel new];
    _label.text = LOC(@"external.cover", @"Playing on the other screen");
    _label.textColor = [UIColor colorWithWhite:1 alpha:0.6];
    _label.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    _label.textAlignment = NSTextAlignmentCenter;
    _label.adjustsFontSizeToFitWidth = YES;
    [self addSubview:_label];
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    _label.frame = CGRectInset(self.bounds, 12, 0);
}
@end

// ─── Which stream ────────────────────────────────────────────────────────────
// Main thread only from here on.

static UIWindow *twab_extWindow;
static TWABExternalView *twab_extView;
static TWABExternalCover *twab_extCover;
static __weak IVSPlayerLayer *twab_extSource;  // Twitch's layer whose player is on the other screen
static IVSPlayer *twab_extPlayer;
static NSTimer *twab_extTimer;
static BOOL twab_extSwitching;

// Every layer Twitch gave a player: live streams and the feed (React Native),
// VODs (Twitch's native player) and clips all draw through one.
static NSHashTable<IVSPlayerLayer *> *twab_extLayers(void) {
    static NSHashTable *layers;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ layers = [NSHashTable weakObjectsHashTable]; });
    return layers;
}

static UIView *twab_extHost(CALayer *layer) {
    for (CALayer *l = layer; l; l = l.superlayer)
        if ([(id)l.delegate isKindOfClass:UIView.class]) return (UIView *)l.delegate;
    return nil;
}

// Can this layer be the stream being watched?
static BOOL twab_extCanBe(IVSPlayerLayer *layer) {
    IVSPlayer *player = layer.player;
    if (!player) return NO;
    UIView *host = twab_extHost(layer);
    if (!host.window) return NO;
    if (layer == twab_extSource) return YES;
    static Class streamView;
    if (!streamView) streamView = objc_getClass("TwitchIVSPlayerView");
    for (UIView *v = host; v; v = v.superview)
        if (streamView && [v isKindOfClass:streamView]) return ((TwitchIVSPlayerView *)v).ownsMediaSession;  // NO = a preview
    if ([player respondsToSelector:@selector(muted)] && player.muted) return NO;
    return host.bounds.size.width >= host.window.bounds.size.width * 0.5;
}

// The stream being watched: a playing one first, then the one already over
// there, then the largest.
static IVSPlayerLayer *twab_extPick(void) {
    IVSPlayerLayer *best = nil;
    double bestScore = -1;
    for (IVSPlayerLayer *l in twab_extLayers().allObjects) {
        if (!twab_extCanBe(l)) continue;
        CGSize size = twab_extHost(l).bounds.size;
        double score = (l.player.state == 3 ? 4e9 : 0) + (l == twab_extSource ? 2e9 : 0) + size.width * size.height;
        if (score > bestScore) { bestScore = score; best = l; }
    }
    return best;
}

// Every picture in picture controller Twitch makes.
static NSHashTable *twab_extControllers(void) {
    static NSHashTable *all;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ all = [NSHashTable weakObjectsHashTable]; });
    return all;
}

static id twab_extGet(id obj, NSString *name) {
    SEL sel = NSSelectorFromString(name);
    return [obj respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(obj, sel) : nil;
}

// ─── "Playing on the other screen" as picture in picture ─────────────────────
// On a swipe out of Twitch the cover becomes a floating window. iOS closes our
// window on the other screen 0.1 s later, and the stream moves into this one.
static BOOL twab_extAway;   // Twitch isn't in front
static BOOL twab_extPipOn;
static BOOL twab_extPipReturn;  // the window was tapped to go back to Twitch
static id twab_extPip;      // AVPictureInPictureController
static IVSPlayerLayer *twab_extPipVideo;

@interface TWABExternalPipDelegate : NSObject
@end
@implementation TWABExternalPipDelegate
- (void)pictureInPictureControllerWillStartPictureInPicture:(id)c {
    twab_extPipOn = YES;
    twab_extPipReturn = NO;
}
- (void)pictureInPictureControllerDidStopPictureInPicture:(id)c {
    twab_extPipOn = NO;
    BOOL closed = !twab_extPipReturn && UIApplication.sharedApplication.applicationState == UIApplicationStateBackground;
    // Closing the window stops the stream, like Twitch's own.
    if (closed && !twab_extView) [twab_extPlayer pause];
}
- (void)pictureInPictureController:(id)c failedToStartPictureInPictureWithError:(NSError *)e {
    twab_extPipOn = NO;
    XLOG("floating window failed: %{public}@ %ld", e.domain, (long)e.code);
}
- (void)pictureInPictureController:(id)c restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:(void (^)(BOOL))done {
    twab_extPipReturn = YES;
    done(YES);
}
@end

@interface TWABExternalPipView : TWABExternalCover
@end
@implementation TWABExternalPipView
- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    twab_extPipVideo.frame = self.bounds;
    [CATransaction commit];
}
@end

// One controller per view the cover sits in.
static NSString *const TWABAutoPip = @"canStartPictureInPictureAutomaticallyFromInline";

static void twab_extPreparePip(void) {
    if (!twab_extCover) return;
    Class controller = objc_getClass("AVPictureInPictureController");
    Class sourceClass = objc_getClass("AVPictureInPictureControllerContentSource");
    Class pageClass = objc_getClass("AVPictureInPictureVideoCallViewController");
    SEL makeSource = NSSelectorFromString(@"initWithActiveVideoCallSourceView:contentViewController:");
    SEL makeController = NSSelectorFromString(@"initWithContentSource:");
    if (![sourceClass instancesRespondToSelector:makeSource] || ![controller instancesRespondToSelector:makeController] || !pageClass) {
        XLOG("no picture in picture for views on this iOS");
        return;
    }
    static TWABExternalPipDelegate *delegate;
    if (!delegate) delegate = [TWABExternalPipDelegate new];
    [twab_extPip setValue:@NO forKey:TWABAutoPip];
    [twab_extPip setValue:nil forKey:@"delegate"];
    UIViewController *page = [pageClass new];
    page.preferredContentSize = CGSizeMake(1280, 720);
    TWABExternalPipView *view = [[TWABExternalPipView alloc] initWithFrame:page.view.bounds];
    twab_extPipVideo = [objc_getClass("IVSPlayerLayer") new];
    twab_extPipVideo.hidden = YES;
    [view.layer addSublayer:twab_extPipVideo];
    [page.view addSubview:view];
    id source = ((id (*)(id, SEL, id, id))objc_msgSend)([sourceClass alloc], makeSource, twab_extCover, page);
    twab_extPip = ((id (*)(id, SEL, id))objc_msgSend)([controller alloc], makeController, source);
    [twab_extControllers() removeObject:twab_extPip];
    [twab_extPip setValue:delegate forKey:@"delegate"];
    [twab_extPip setValue:@YES forKey:TWABAutoPip];
}

static void twab_extPlaceCover(IVSPlayerLayer *source) {
    UIView *host = twab_extHost(source);
    if (!host) return;
    if (twab_extPipOn) return;
    [twab_extCover removeFromSuperview];
    twab_extCover = [[TWABExternalCover alloc] initWithFrame:host.bounds];
    // Right above the video, below any controls in the same view.
    [host insertSubview:twab_extCover atIndex:0];
    if (source.superlayer == host.layer) [host.layer insertSublayer:twab_extCover.layer above:source];
    twab_extPreparePip();
}

// ─── Twitch's own picture in picture ─────────────────────────────────────────
// The VOD's minimize button starts it when iOS says it's possible: with the picture on the other screen it never
// starts, Twitch waits for it and the player is stuck. The same goes for that
// player after unplugging. So for a player that has been over there it's not
// possible while Twitch is in front, and Twitch uses its mini player.
static void *twab_extField(id obj, const char *name) {
    Ivar iv = obj ? class_getInstanceVariable(object_getClass(obj), name) : NULL;
    return iv ? (uint8_t *)(__bridge void *)obj + ivar_getOffset(iv) : NULL;
}

static const char twab_extVodPip = 0;  // marks a VOD controller that has been over there

static id twab_extVodController(IVSPlayer *player) {
    id owner = [player respondsToSelector:@selector(delegate)] ? player.delegate : nil;
    void **p = twab_extField(owner, "avPictureInPictureController");
    id c = p && *p ? (__bridge id)*p : nil;
    return [c isKindOfClass:objc_getClass("AVPictureInPictureController")] ? c : nil;
}

// Two that start by themselves on a swipe end up with none. So Twitch's own (VOD
// and live) don't while their stream is on the other screen.
static NSMapTable *twab_extHeld;  // weak controller -> what Twitch wants it to be
static BOOL twab_extHolding;

static void twab_extSetAuto(id controller, BOOL on) {
    twab_extHolding = YES;
    [controller setValue:@(on) forKey:TWABAutoPip];
    twab_extHolding = NO;
}

static void twab_extHoldTheirPip(IVSPlayer *player) {
    id vod = player ? twab_extVodController(player) : nil;
    if (vod) objc_setAssociatedObject(vod, &twab_extVodPip, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!twab_extHeld) twab_extHeld = [NSMapTable weakToStrongObjectsMapTable];
    IVSPlayerLayer *layer = player ? twab_extSource : nil;
    for (id c in twab_extControllers().allObjects) {
        if (c == twab_extPip) continue;
        BOOL held = [twab_extHeld objectForKey:c] != nil;
        BOOL hold = layer && twab_extGet(twab_extGet(c, @"contentSource"), @"sampleBufferPlaybackDelegate") == (id)layer;
        if (hold == held) continue;
        if (hold) {
            [twab_extHeld setObject:[c valueForKey:TWABAutoPip] forKey:c];
            twab_extSetAuto(c, NO);
        } else {
            BOOL wanted = [[twab_extHeld objectForKey:c] boolValue];
            [twab_extHeld removeObjectForKey:c];
            twab_extSetAuto(c, wanted);
        }
    }
}

// Picture in picture is tied to the surface inside the player's layer. That one is
// thrown away when the stream goes to the other screen, and the layer makes a new
// one when it comes back: Twitch's controllers (VOD and live) get the new one.
static void twab_extReconnectPip(IVSPlayerLayer *layer) {
    if (!layer || (twab_extPlayer && layer == twab_extSource)) return;
    SEL make = NSSelectorFromString(@"initWithIVSPlayerLayer:"), set = NSSelectorFromString(@"setContentSource:");
    Class sourceClass = objc_getClass("AVPictureInPictureControllerContentSource");
    if (![sourceClass instancesRespondToSelector:make]) return;
    for (id c in twab_extControllers().allObjects) {
        id old = twab_extGet(c, @"contentSource");
        if (c == twab_extPip || twab_extGet(old, @"sampleBufferPlaybackDelegate") != (id)layer || ![c respondsToSelector:set]) continue;
        if ([[c valueForKey:@"pictureInPictureActive"] boolValue]) continue;
        // Look at the surface first: iOS keeps an unsafe pointer from the surface
        // to the last source made for it, so one that isn't used must not be made.
        void **p = twab_extField(layer, "_sampleBufferDisplayLayer");
        id surface = p && *p ? (__bridge id)*p : nil;
        if (!surface || surface == twab_extGet(old, @"sampleBufferDisplayLayer")) continue;
        id fresh = ((id (*)(id, SEL, id))objc_msgSend)([sourceClass alloc], make, layer);
        if (!fresh) continue;
        ((void (*)(id, SEL, id))objc_msgSend)(c, set, fresh);
        XLOG("Twitch's picture in picture connected to the new surface");
        break;
    }
}

static void twab_extShow(IVSPlayerLayer *source) {
    IVSPlayer *player = twab_extView ? source.player : nil;
    if (player && player == twab_extPlayer && source == twab_extSource) {
        if (twab_extCover.superview != twab_extHost(source)) twab_extPlaceCover(source);
        return;
    }
    IVSPlayerLayer *old = twab_extSource;
    IVSPlayer *oldPlayer = twab_extPlayer;
    twab_extSwitching = YES;
    twab_extSource = player ? source : nil;
    twab_extPlayer = player;
    twab_extPipVideo.player = nil;
    twab_extPipVideo.hidden = YES;
    twab_extView.video.player = player;
    twab_extView.video.hidden = !player;
    twab_extView.hint.hidden = player != nil;
    [twab_extCover removeFromSuperview];
    if (player) {
        twab_extPlaceCover(source);
    } else if (!twab_extPipOn) {
        [twab_extPip setValue:@NO forKey:TWABAutoPip];
        twab_extPip = nil;
    }
    twab_extHoldTheirPip(player);
    // The player draws in one layer: giving it to ours emptied the phone's, so
    // the phone's gets it back here.
    if (old && old != source && oldPlayer && oldPlayer != player && !old.player) old.player = oldPlayer;
    twab_extSwitching = NO;
    if (player) {
        XLOG("stream now on the other screen");
    } else if (oldPlayer) {
        XLOG("stream back on the phone");
        // The new surface may take a moment.
        for (NSNumber *ms in @[@0, @200, @1000, @3000]) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ms.intValue * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            twab_extReconnectPip(old);
        });
    }
}

static void twab_extUpdate(void) {
    if (!twab_extView || twab_extAway) return;
    IVSPlayerLayer *pick = twab_externalOn() ? twab_extPick() : nil;
    twab_extShow(pick);
    twab_extHoldTheirPip(twab_extPlayer);  // Twitch may have made new ones
}

static void twab_extOpen(UIWindow *window) {
    twab_extWindow = window;
    twab_extView = [[TWABExternalView alloc] initWithFrame:window.bounds];
    UIViewController *vc = [UIViewController new];
    vc.view = twab_extView;
    window.rootViewController = vc;
    window.hidden = NO;
    if (twab_extPlayer) twab_extShow(nil);
    [twab_extTimer invalidate];
    // Twitch swaps players and views on its own; only runs with a screen connected.
    twab_extTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) { twab_extUpdate(); }];
    XLOG("window on the other screen: %.0fx%.0f points", window.bounds.size.width, window.bounds.size.height);
    twab_extUpdate();
}

static BOOL twab_extScreenThere(void);

static void twab_extClose(void) {
    if (!twab_extView) return;
    [twab_extTimer invalidate];
    twab_extTimer = nil;
    TWABExternalView *view = twab_extView;
    twab_extView = nil;
    twab_extWindow.hidden = YES;
    twab_extWindow = nil;
    IVSPlayer *player = twab_extPlayer;
    BOOL playing = player.state == 2 || player.state == 3;
    // Unplugged, or Twitch left the front? iOS closes this window a few
    // milliseconds before it says the latter.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        BOOL left = twab_extAway || twab_extPipOn;
        XLOG("window closed: %{public}s, floating window %{public}s", left ? "Twitch left the front" : "screen gone", twab_extPipOn ? "on" : "off");
        if (twab_extView || !player || player != twab_extPlayer) { view.video.player = nil; return; }
        if (twab_extPipOn && twab_extPipVideo) {
            // The cover stays: the floating window grows out of it.
            twab_extSwitching = YES;
            view.video.player = nil;
            twab_extPipVideo.player = player;
            twab_extPipVideo.hidden = NO;
            twab_extSwitching = NO;
        } else {
            twab_extShow(nil);
            view.video.player = nil;
        }
        if (!playing) return;
        // Twitch stops a VOD when the screen is unplugged, and any stream in the
        // background when its own picture in picture isn't running. It goes on
        // after unplugging, in our floating window and with the phone locked (then
        // the screen stays connected; after a swipe it doesn't).
        __block BOOL resumed = NO;
        for (NSNumber *ms in @[@300, @1000, @2000, @3500]) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ms.intValue * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (player.state != 0) return;
            BOOL go;
            if (left) go = twab_extAway && (twab_extPipOn ? twab_extPlayer == player : twab_extScreenThere());
            else go = !twab_extAway && !resumed && ms.intValue <= 1000;  // once: after that it's the user's pause
            if (!go) return;
            resumed = YES;
            XLOG("Twitch stopped the stream %{public}s: playing again", left ? "in the background" : "after unplugging");
            [player play];
        });
    });
}

@interface TWABExternalSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic) UIWindow *window;
@end

@implementation TWABExternalSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    XLOG("scene connected, role %{public}@, setting %{public}s", session.role, twab_externalOn() ? "on" : "off");
    if (![scene isKindOfClass:UIWindowScene.class] || !twab_externalOn()) return;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    twab_extOpen(self.window);
}
- (void)sceneDidDisconnect:(UIScene *)scene {
    if (self.window && self.window == twab_extWindow) twab_extClose();
    self.window = nil;
}
@end

// ─── Asking iOS for the screen ───────────────────────────────────────────────

static NSString *const TWABExternalRole = @"UIWindowSceneSessionRoleExternalDisplayNonInteractive";

static UISceneConfiguration *twab_extConfiguration(NSString *role) {
    UISceneConfiguration *c = [UISceneConfiguration configurationWithName:nil sessionRole:role];
    c.sceneClass = UIWindowScene.class;
    c.delegateClass = TWABExternalSceneDelegate.class;
    return c;
}

// iOS closes the other screen's scene as soon as another page covers the view
// controller that registered (opening a stream covers Twitch's main page). So a
// 1x1 window of our own, behind Twitch's, registers: nothing is presented over it.
@interface TWABExternalAnchor : UIViewController
@end
@implementation TWABExternalAnchor
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    UIInterfaceOrientationMask all = UIInterfaceOrientationMaskAllButUpsideDown;
    for (UIWindow *w in self.view.window.windowScene.windows)
        if (w != self.view.window && w.isKeyWindow && w.rootViewController) return w.rootViewController.supportedInterfaceOrientations;
    return all;
}
@end

static UIWindow *twab_extAnchorWindow;
static NSMapTable<UIViewController *, id> *twab_extRegistrations;  // weak view controller -> registration
static NSTimer *twab_extRetry;
static int twab_extTry;

static UIWindowScene *twab_extPhoneScene(void) {
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class] && [s.session.role isEqualToString:UIWindowSceneSessionRoleApplication])
            return (UIWindowScene *)s;
    return nil;
}

static UIViewController *twab_extAnchor(void) {
    UIWindowScene *scene = twab_extPhoneScene();
    if (!scene) return nil;
    if (twab_extAnchorWindow.windowScene != scene) {
        twab_extAnchorWindow = [[UIWindow alloc] initWithWindowScene:scene];
        twab_extAnchorWindow.frame = CGRectMake(0, 0, 1, 1);
        twab_extAnchorWindow.windowLevel = UIWindowLevelNormal - 1;
        twab_extAnchorWindow.userInteractionEnabled = NO;
        twab_extAnchorWindow.backgroundColor = UIColor.clearColor;
        twab_extAnchorWindow.rootViewController = [TWABExternalAnchor new];
        twab_extAnchorWindow.hidden = NO;
    }
    return twab_extAnchorWindow.rootViewController;
}

// The page on top, in the highest full-size window.
static UIViewController *twab_extTopPage(void) {
    UIWindow *best = nil;
    for (UIWindow *w in twab_extPhoneScene().windows)
        if (!w.hidden && w != twab_extAnchorWindow && w.rootViewController && w.bounds.size.width > 200 && (!best || w.windowLevel >= best.windowLevel))
            best = w;
    UIViewController *vc = best.rootViewController;
    while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) vc = vc.presentedViewController;
    return vc;
}

static void twab_extEnable(id registration, BOOL on) {
    SEL enable = NSSelectorFromString(@"setEnabled:");
    if ([registration respondsToSelector:enable]) ((void (*)(id, SEL, BOOL))objc_msgSend)(registration, enable, on);
    else XLOG("iOS has no %{public}s to turn the registration %{public}s", "setEnabled:", on ? "on" : "off");
}

// iOS 27. The SDK here is older, so everything goes by name.
static void twab_extRegisterWith(UIViewController *vc) {
    Class accessoryClass = objc_getClass("UISceneAccessory");
    if (!accessoryClass) return;
    if (!twab_extRegistrations) twab_extRegistrations = [NSMapTable weakToStrongObjectsMapTable];
    for (UIViewController *other in twab_extRegistrations.keyEnumerator.allObjects)
        if (other != vc) twab_extEnable([twab_extRegistrations objectForKey:other], NO);
    if (!vc) return;
    id registration = [twab_extRegistrations objectForKey:vc];
    if (registration) {
        twab_extEnable(registration, YES);
        return;
    }
    SEL make = NSSelectorFromString(@"externalNonInteractiveSceneAccessoryWithConfiguration:");
    SEL reg = NSSelectorFromString(@"registerSceneAccessory:");
    if (![accessoryClass respondsToSelector:make] || ![vc respondsToSelector:reg]) {
        XLOG("iOS names differ: accessory %{public}s, register %{public}s", [accessoryClass respondsToSelector:make] ? "ok" : "missing",
             [vc respondsToSelector:reg] ? "ok" : "missing");
        return;
    }
    id accessory = ((id (*)(id, SEL, id))objc_msgSend)(accessoryClass, make, twab_extConfiguration(TWABExternalRole));
    registration = accessory ? ((id (*)(id, SEL, id))objc_msgSend)(vc, reg, accessory) : nil;
    if (registration) [twab_extRegistrations setObject:registration forKey:vc];
    XLOG("registered with %{public}s: %{public}s", object_getClassName(vc), registration ? "ok" : "refused");
}

static BOOL twab_extScreenThere(void) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return UIScreen.screens.count > 1;
#pragma clang diagnostic pop
}

static void twab_extRegister(void) {
    [twab_extRetry invalidate];
    twab_extRetry = nil;
    if (!objc_getClass("UISceneAccessory")) return;
    twab_extTry = 0;
    twab_extRegisterWith(twab_externalOn() ? twab_extAnchor() : nil);
    if (!twab_externalOn() || !twab_extScreenThere()) return;
    // A screen but no scene: iOS didn't take that one. Every 3 s, by turns the
    // page on top and our own window.
    twab_extRetry = [NSTimer scheduledTimerWithTimeInterval:3 repeats:YES block:^(NSTimer *t) {
        if (!twab_externalOn() || !twab_extScreenThere() || twab_extTry > 20) { [t invalidate]; return; }
        if (twab_extView || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
        twab_extTry++;
        UIViewController *vc = twab_extTry % 2 ? twab_extTopPage() : twab_extAnchor();
        XLOG("a screen but no scene, try %d: %{public}s", twab_extTry, vc ? object_getClassName(vc) : "no page");
        twab_extRegisterWith(vc);
    }];
}

// Before iOS 27: iOS asks the app delegate. Twitch's doesn't answer, so the
// method is added; every other scene keeps the setup from Info.plist.
static UISceneConfiguration *twab_extForScene(id self, SEL _cmd, UIApplication *app, UISceneSession *session, UISceneConnectionOptions *options) {
    if (![session.role isEqualToString:UIWindowSceneSessionRoleApplication])
        XLOG("iOS asks for a scene, role %{public}@", session.role);
    if (twab_externalOn() && ![session.role isEqualToString:UIWindowSceneSessionRoleApplication] &&
        [session.role containsString:@"ExternalDisplay"])
        return twab_extConfiguration(session.role);
    return session.configuration;
}

// The setting changed (TWABSettingsVC.m).
void twab_externalDisplayChanged(void) {
    XLOG("setting %{public}s", twab_externalOn() ? "on" : "off");
    if (!twab_externalOn()) twab_extClose();  // iOS mirrors the phone again
    twab_extRegister();
}

%hook IVSPlayerLayer
// While its stream is on the other screen the phone's layer has no player any
// more. Twitch and Default Quality still get the right answer from it.
- (IVSPlayer *)player {
    if (twab_extPlayer && NSThread.isMainThread && !twab_extSwitching && (IVSPlayerLayer *)self == twab_extSource) return twab_extPlayer;
    return %orig;
}
// Twitch gives the stream's layer another player or none, or this player to
// another layer: let go and pick again.
- (void)setPlayer:(IVSPlayer *)player {
    IVSPlayerLayer *layer = (IVSPlayerLayer *)self;
    if (!NSThread.isMainThread || layer == twab_extView.video || layer == twab_extPipVideo) { %orig; return; }
    if (player) [twab_extLayers() addObject:layer];
    if (!twab_extPlayer || twab_extSwitching || (player != twab_extPlayer && layer != twab_extSource)) { %orig; return; }
    XLOG("Twitch %{public}s", !player ? "took the player away" : player == twab_extPlayer ? "set the same player again" : "set another player");
    twab_extSwitching = YES;
    twab_extPlayer = nil;
    twab_extSource = nil;
    twab_extView.video.player = nil;
    twab_extPipVideo.player = nil;
    twab_extPipVideo.hidden = YES;
    [twab_extCover removeFromSuperview];
    %orig;
    twab_extSwitching = NO;
    dispatch_async(dispatch_get_main_queue(), ^{ twab_extUpdate(); });
}
%end

%hook AVPictureInPictureController
- (id)initWithContentSource:(id)source {
    id me = %orig;
    if (me && NSThread.isMainThread) [twab_extControllers() addObject:me];
    return me;
}
- (void)setCanStartPictureInPictureAutomaticallyFromInline:(BOOL)on {
    if (!twab_extHolding && NSThread.isMainThread && [twab_extHeld objectForKey:self]) {
        [twab_extHeld setObject:@(on) forKey:self];
        on = NO;
    }
    %orig(on);
}
// Only Twitch's own code gets this answer: iOS asks as well before it starts one.
- (BOOL)isPictureInPicturePossible {
    if (!twab_extAway && objc_getAssociatedObject(self, &twab_extVodPip)) {
        Dl_info from;
        if (dladdr(__builtin_return_address(0), &from) && from.dli_fbase == (void *)_dyld_get_image_header(0)) return NO;
    }
    return %orig;
}
%end

%ctor {
    %init;
    if (!objc_getClass("UISceneAccessory")) {
        Class delegate = objc_getClass("_TtC6Twitch13TWAppDelegate");
        SEL sel = @selector(application:configurationForConnectingSceneSession:options:);
        BOOL has = class_getInstanceMethod(delegate, sel) != NULL;
        if (delegate && !has) class_addMethod(delegate, sel, (IMP)twab_extForScene, "@@:@@@");
        XLOG("before iOS 27: app delegate %{public}s", !delegate ? "not found" : has ? "already answers for scenes, left alone" : "ready");
    }
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        twab_extAway = YES;
    }];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        twab_extAway = NO;
        if (twab_extPipOn && [twab_extPip respondsToSelector:@selector(stopPictureInPicture)]) [twab_extPip performSelector:@selector(stopPictureInPicture)];
        if (twab_extPlayer && !twab_extView) twab_extShow(nil);
        if (!twab_extView) twab_extRegister();
        else twab_extUpdate();
    }];
    [nc addObserverForName:UIScreenDidConnectNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        UIScreen *s = n.object;
        XLOG("screen connected: %.0fx%.0f, setting %{public}s", s.nativeBounds.size.width, s.nativeBounds.size.height, twab_externalOn() ? "on" : "off");
        twab_extRegister();
    }];
}
