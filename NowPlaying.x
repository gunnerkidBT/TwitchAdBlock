// Hide Now Playing (issue #42): no stream in the Dynamic Island, on the lock
// screen or in Control Center. Twitch has no Live Activity; what shows there
// is iOS's Now Playing, filled from the stream's title and picture that
// Twitch hands to MPNowPlayingInfoCenter. With the setting on it's handed
// nothing, and the playback state says stopped.
#import <Foundation/Foundation.h>
#import <os/log.h>
#import <objc/message.h>
#import "SettingsKeys.h"

extern NSUserDefaults *tweakDefaults;

static BOOL twab_hideNowPlaying(void) { return [tweakDefaults boolForKey:TWABKeyHideNowPlaying]; }

static void twab_nowPlayingLog(const char *what) {
    static int logs;
    if (logs++ < 5) os_log(OS_LOG_DEFAULT, "[TWAB-NowPlaying] %{public}s", what);
}

%hook MPNowPlayingInfoCenter
- (void)setNowPlayingInfo:(NSDictionary *)info {
    if (info && twab_hideNowPlaying()) {
        twab_nowPlayingLog("kept the stream out of Now Playing");
        %orig(nil);
        return;
    }
    %orig;
}
- (void)setPlaybackState:(NSUInteger)state {
    %orig(twab_hideNowPlaying() ? 4 /* MPNowPlayingPlaybackStateStopped */ : state);
}
%end

// From the setting's switch: clear what's showing now.
void twab_nowPlayingSettingChanged(void) {
    id center = [NSClassFromString(@"MPNowPlayingInfoCenter") performSelector:@selector(defaultCenter)];
    if (center && twab_hideNowPlaying())
        ((void (*)(id, SEL, id))objc_msgSend)(center, sel_registerName("setNowPlayingInfo:"), nil);
}
