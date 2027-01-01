#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/log.h>
#import "SettingsKeys.h"

// ─── Play With Other Audio ───────────────────────────────────────────────────
// Twitch asks iOS for sound of its own, which pauses Spotify, Apple Music and so
// on. With the setting on, every request it makes is changed to one that mixes.
// iOS gives the lock screen player to the app that doesn't mix: the music app.

extern NSUserDefaults *tweakDefaults;

#define ALOG(fmt, ...) os_log(OS_LOG_DEFAULT, "[TWAB-Audio] " fmt, ##__VA_ARGS__)

extern BOOL twab_musicLowered(void);  // MusicVolume.x
extern float twab_musicVolume(void);

static BOOL twab_mixOn(void) { return [tweakDefaults boolForKey:TWABKeyPlayWithOtherAudio]; }

// What Twitch asked for last, to put back when the setting changes.
static NSString *twab_askedCategory, *twab_askedMode;
static AVAudioSessionCategoryOptions twab_askedOptions;
static __thread int twab_audioDepth;  // iOS's own methods call each other

static void twab_audioAsked(NSString *category, NSString *mode, AVAudioSessionCategoryOptions options) {
    if (twab_audioDepth) return;
    @synchronized(AVAudioSession.class) {
        BOOL same = [category isEqualToString:twab_askedCategory] && [mode isEqualToString:twab_askedMode] && options == twab_askedOptions;
        twab_askedCategory = [category copy];
        twab_askedMode = [mode copy];
        twab_askedOptions = options;
        if (!same) ALOG("Twitch asks for %{public}@, options %lu, mixing %{public}s", category, (unsigned long)options, twab_mixOn() ? "on" : "off");
    }
}

// One mode for everything. Twitch uses Ambient for previews and Playback for
// streams, and when it switches while a preview is still playing, iOS applies the
// mode first and the mixing option after: in between it pauses the music, even if
// the option was on before. So previews get Playback too, and asking again for
// what's already set is skipped. (The silent switch doesn't mute Playback.)
// Recording (going live, Stream Together) is left alone.
static BOOL twab_mixes(NSString *category) {
    return twab_mixOn() && ([category isEqualToString:AVAudioSessionCategoryPlayback] || [category isEqualToString:AVAudioSessionCategoryAmbient] ||
                            [category isEqualToString:AVAudioSessionCategorySoloAmbient]);
}

// Twitch's player, full size or minimized. After closing it on the Home tab
// Twitch keeps its sound session for the previews and doesn't tell iOS anything,
// so the music would stay turned down.
static _Atomic BOOL twab_playerOpen;
static __weak UIViewController *twab_player;

// Without the option that pauses podcasts. Other apps are turned down only if the
// slider says so, and only while a player is open, not for previews. By how
// much: twab_setMusicLevel.
static AVAudioSessionCategoryOptions twab_mixOptions(NSString *category, AVAudioSessionCategoryOptions options) {
    options &= ~(AVAudioSessionCategoryOptionDuckOthers | AVAudioSessionCategoryOptionInterruptSpokenAudioAndMixWithOthers);
    if (twab_musicLowered() && twab_playerOpen && [category isEqualToString:AVAudioSessionCategoryPlayback])
        options |= AVAudioSessionCategoryOptionDuckOthers;
    return options | AVAudioSessionCategoryOptionMixWithOthers;
}

// How far iOS turns the other app down: to 20% unless told otherwise. Not in
// Apple's documented API, so without it the slider has one step, those 20%. What iOS does with it
// (its own log, 27.3):
//   before the other app is turned down   kept for when it is, but reported as an error
//   while it's turned down                followed at once
static _Atomic BOOL twab_levelRefused;

// Each step is a fade of 0.5 s, and iOS keeps the next one waiting for more than
// half of it: too slow to follow a finger.
static void twab_setShortFades(AVAudioSession *session) {
    SEL sel = sel_registerName("setDuckingFadeOutDuration:fadeInDuration:error:");
    Method m = class_getInstanceMethod(object_getClass(session), sel);
    char *type = m ? method_copyArgumentType(m, 2) : NULL;
    NSError *error = nil;
    BOOL ok = type && type[0] == '@' && ((BOOL (*)(id, SEL, NSNumber *, NSNumber *, NSError **))method_getImplementation(m))(session, sel, @0.1, @0.1, &error);
    free(type);
    ALOG("short fades: %{public}s %ld", ok ? "ok" : "refused", (long)error.code);
}

// Both levels at once: iOS goes down to the first and up to the second, so the
// same number twice works in either direction. When Twitch stops or the mixing
// option changes, the other app goes back to full by itself.
static BOOL twab_setMusicLevel(AVAudioSession *session, float level) {
    SEL sel = sel_registerName("setDuckToLevelScalar:unduckToLevelScalar:error:");
    Method m = class_getInstanceMethod(object_getClass(session), sel);
    char *type = m ? method_copyArgumentType(m, 2) : NULL;
    NSError *error = nil;
    BOOL ok = type && type[0] == '@' && ((BOOL (*)(id, SEL, NSNumber *, NSNumber *, NSError **))method_getImplementation(m))(session, sel, @(level), @(level), &error);
    free(type);
    return ok;
}

static BOOL twab_setMixing(AVAudioSession *session, NSString *category, NSString *mode, AVAudioSessionCategoryOptions options, NSError **error) {
    options = twab_mixOptions(category, options);
    if ([session.category isEqualToString:AVAudioSessionCategoryPlayback] && [session.mode isEqualToString:mode] &&
        (session.categoryOptions | AVAudioSessionCategoryOptionMixWithOthers) == options)
        return YES;
    twab_audioDepth++;
    BOOL lower = options & AVAudioSessionCategoryOptionDuckOthers;
    float level = twab_musicVolume();
    if (lower) {
        twab_setShortFades(session);
        twab_setMusicLevel(session, level);
    }
    BOOL ok = [session setCategory:AVAudioSessionCategoryPlayback mode:mode options:options error:error];
    if (ok && lower) {
        twab_setShortFades(session);
        twab_levelRefused = !twab_setMusicLevel(session, level);
        ALOG("music at %.2f: %{public}s", level, twab_levelRefused ? "refused" : "ok");
    }
    twab_audioDepth--;
    ALOG("mixing with other apps%{public}s: %{public}s, options now %lu", options & AVAudioSessionCategoryOptionDuckOthers ? ", turned down" : "",
         ok ? "ok" : "refused by iOS", (unsigned long)session.categoryOptions);
    return ok;
}

%hook AVAudioSession
- (BOOL)setCategory:(NSString *)category error:(NSError **)error {
    if (!twab_audioDepth) {
        twab_audioAsked(category, AVAudioSessionModeDefault, 0);
        if (twab_mixes(category)) return twab_setMixing(self, category, AVAudioSessionModeDefault, 0, error);
    }
    twab_audioDepth++;
    BOOL ok = %orig;
    twab_audioDepth--;
    return ok;
}
- (BOOL)setCategory:(NSString *)category withOptions:(AVAudioSessionCategoryOptions)options error:(NSError **)error {
    if (!twab_audioDepth) {
        twab_audioAsked(category, AVAudioSessionModeDefault, options);
        if (twab_mixes(category)) return twab_setMixing(self, category, AVAudioSessionModeDefault, options, error);
    }
    twab_audioDepth++;
    BOOL ok = %orig;
    twab_audioDepth--;
    return ok;
}
- (BOOL)setCategory:(NSString *)category mode:(NSString *)mode options:(AVAudioSessionCategoryOptions)options error:(NSError **)error {
    if (!twab_audioDepth) {
        twab_audioAsked(category, mode, options);
        if (twab_mixes(category)) return twab_setMixing(self, category, mode, options, error);
    }
    twab_audioDepth++;
    BOOL ok = %orig;
    twab_audioDepth--;
    return ok;
}
- (BOOL)setCategory:(NSString *)category mode:(NSString *)mode routeSharingPolicy:(AVAudioSessionRouteSharingPolicy)policy options:(AVAudioSessionCategoryOptions)options error:(NSError **)error {
    if (!twab_audioDepth) {
        twab_audioAsked(category, mode, options);
        if (twab_mixes(category)) return twab_setMixing(self, category, mode, options, error);
    }
    twab_audioDepth++;
    BOOL ok = %orig;
    twab_audioDepth--;
    return ok;
}
- (BOOL)setActive:(BOOL)active withOptions:(AVAudioSessionSetActiveOptions)options error:(NSError **)error {
    // An app that never chose a category has the one that silences others.
    if (active && !twab_audioDepth && twab_mixOn() && [self.category isEqualToString:AVAudioSessionCategorySoloAmbient])
        twab_setMixing(self, AVAudioSessionCategoryAmbient, AVAudioSessionModeDefault, 0, nil);
    return %orig;
}
%end

// The setting changed (TWABSettingsVC.m): applies to the stream that's playing.
void twab_playWithOtherAudioChanged(void) {
    NSString *category, *mode;
    AVAudioSessionCategoryOptions options;
    @synchronized(AVAudioSession.class) {
        category = twab_askedCategory;
        mode = twab_askedMode;
        options = twab_askedOptions;
    }
    if (!category) return;
    NSError *error;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    BOOL ok = [session setCategory:category mode:mode options:options error:&error];
    ALOG("setting %{public}s: %{public}s, options now %lu", twab_mixOn() ? "on" : "off", ok ? "applied" : error.localizedDescription.UTF8String ?: "refused",
         (unsigned long)session.categoryOptions);
}

// The slider moved. Not on the main thread: each step takes iOS a tenth of a second.
void twab_musicVolumeMoved(void) {
    AVAudioSession *session = AVAudioSession.sharedInstance;
    if (!twab_musicLowered() || !(session.categoryOptions & AVAudioSessionCategoryOptionDuckOthers)) {
        twab_playWithOtherAudioChanged();
        return;
    }
    if (twab_levelRefused) return;
    BOOL ok = twab_setMusicLevel(session, twab_musicVolume());
    if (!ok) ALOG("music level refused");
}

static void twab_playerIsOpen(BOOL open) {
    if (twab_playerOpen == open) return;
    twab_playerOpen = open;
    ALOG("player %{public}s", open ? "opened" : "closed");
    if (!twab_musicLowered()) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ twab_playWithOtherAudioChanged(); });
}

@interface _TtC6Twitch30PictureInPictureViewController : UIViewController
@end

%hook _TtC6Twitch30PictureInPictureViewController
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    twab_player = self;
    twab_playerIsOpen(YES);
}
- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    // Still there under a full-screen page, or already replaced by the next one.
    if (self.presentingViewController || (twab_player && twab_player != self)) return;
    twab_playerIsOpen(NO);
}
%end

%ctor {
    %init;
    if (!objc_getClass("_TtC6Twitch30PictureInPictureViewController")) twab_playerOpen = YES;  // can't tell: as if always open
#ifdef TWAB_TEST_SERVER
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) {
            static int last = -1;
            int now = AVAudioSession.sharedInstance.isOtherAudioPlaying;
            if (now != last) ALOG("music from another app: %{public}s", now ? "playing" : "silent");
            last = now;
        }];
    });
#endif
    [NSNotificationCenter.defaultCenter addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        BOOL began = [n.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue] == AVAudioSessionInterruptionTypeBegan;
        ALOG("iOS %{public}s Twitch's sound, mixing %{public}s, options %lu", began ? "interrupted" : "gave back", twab_mixOn() ? "on" : "off",
             (unsigned long)AVAudioSession.sharedInstance.categoryOptions);
    }];
}
