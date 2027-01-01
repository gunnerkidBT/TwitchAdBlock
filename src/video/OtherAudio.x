#import <AVFoundation/AVFoundation.h>
#import <os/log.h>
#import "SettingsKeys.h"

// ─── Play With Other Audio ───────────────────────────────────────────────────
// Twitch asks iOS for sound of its own, which pauses Spotify, Apple Music and so
// on. With the setting on, every request it makes is changed to one that mixes.
// iOS gives the lock screen player to the app that doesn't mix: the music app.

extern NSUserDefaults *tweakDefaults;

#define ALOG(fmt, ...) os_log(OS_LOG_DEFAULT, "[TWAB-Audio] " fmt, ##__VA_ARGS__)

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

// Without the options that turn other apps down or pause podcasts.
static AVAudioSessionCategoryOptions twab_mixOptions(AVAudioSessionCategoryOptions options) {
    options &= ~(AVAudioSessionCategoryOptionDuckOthers | AVAudioSessionCategoryOptionInterruptSpokenAudioAndMixWithOthers);
    return options | AVAudioSessionCategoryOptionMixWithOthers;
}

static BOOL twab_setMixing(AVAudioSession *session, NSString *mode, AVAudioSessionCategoryOptions options, NSError **error) {
    options = twab_mixOptions(options);
    if ([session.category isEqualToString:AVAudioSessionCategoryPlayback] && [session.mode isEqualToString:mode] && session.categoryOptions == options)
        return YES;
    twab_audioDepth++;
    BOOL ok = [session setCategory:AVAudioSessionCategoryPlayback mode:mode options:options error:error];
    twab_audioDepth--;
    ALOG("mixing with other apps: %{public}s", ok ? "ok" : "refused by iOS");
    return ok;
}

%hook AVAudioSession
- (BOOL)setCategory:(NSString *)category error:(NSError **)error {
    if (!twab_audioDepth) {
        twab_audioAsked(category, AVAudioSessionModeDefault, 0);
        if (twab_mixes(category)) return twab_setMixing(self, AVAudioSessionModeDefault, 0, error);
    }
    twab_audioDepth++;
    BOOL ok = %orig;
    twab_audioDepth--;
    return ok;
}
- (BOOL)setCategory:(NSString *)category withOptions:(AVAudioSessionCategoryOptions)options error:(NSError **)error {
    if (!twab_audioDepth) {
        twab_audioAsked(category, AVAudioSessionModeDefault, options);
        if (twab_mixes(category)) return twab_setMixing(self, AVAudioSessionModeDefault, options, error);
    }
    twab_audioDepth++;
    BOOL ok = %orig;
    twab_audioDepth--;
    return ok;
}
- (BOOL)setCategory:(NSString *)category mode:(NSString *)mode options:(AVAudioSessionCategoryOptions)options error:(NSError **)error {
    if (!twab_audioDepth) {
        twab_audioAsked(category, mode, options);
        if (twab_mixes(category)) return twab_setMixing(self, mode, options, error);
    }
    twab_audioDepth++;
    BOOL ok = %orig;
    twab_audioDepth--;
    return ok;
}
- (BOOL)setCategory:(NSString *)category mode:(NSString *)mode routeSharingPolicy:(AVAudioSessionRouteSharingPolicy)policy options:(AVAudioSessionCategoryOptions)options error:(NSError **)error {
    if (!twab_audioDepth) {
        twab_audioAsked(category, mode, options);
        if (twab_mixes(category)) return twab_setMixing(self, mode, options, error);
    }
    twab_audioDepth++;
    BOOL ok = %orig;
    twab_audioDepth--;
    return ok;
}
- (BOOL)setActive:(BOOL)active withOptions:(AVAudioSessionSetActiveOptions)options error:(NSError **)error {
    // An app that never chose a category has the one that silences others.
    if (active && !twab_audioDepth && twab_mixOn() && [self.category isEqualToString:AVAudioSessionCategorySoloAmbient])
        twab_setMixing(self, AVAudioSessionModeDefault, 0, nil);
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

%ctor {
    %init;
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
