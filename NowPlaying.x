// Hide Now Playing (issue #42): no stream in the Dynamic Island, on the lock
// screen or in Control Center. Twitch has no Live Activity; what shows there
// is iOS's Now Playing, filled from the stream's title and picture that
// Twitch hands to MPNowPlayingInfoCenter. With the setting on it's handed
// nothing, and the playback state says stopped.
#import <Foundation/Foundation.h>
#import <os/log.h>
#import <objc/message.h>
#import <dlfcn.h>
#import "SettingsKeys.h"

extern NSUserDefaults *tweakDefaults;

static BOOL twab_hideNowPlaying(void) { return [tweakDefaults boolForKey:TWABKeyHideNowPlaying]; }

static void twab_nowPlayingLog(const char *what) {
    static int logs;
    if (logs++ < 5) os_log(OS_LOG_DEFAULT, "[TWAB-NowPlaying] %{public}s", what);
}

// Issue #44: tapping the lock screen player or the Dynamic Island opens the app
// with the id this one is signed under. Feather and RyukSign can sign it under a
// profile's fixed id while it stays installed as tv.twitch: nothing opens. Then,
// and only then, the player's parent is set to the installed id. With matching
// ids the tap already works, and setting it made iOS drop the player. From
// YTMACE (github.com/itzzace/ytmace, MIT, MusicPlaybackHooks.mm).
static NSString *twab_signedAppId(void) {
    void *sec = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY);
    if (!sec) return nil;
    CFTypeRef (*fromSelf)(CFAllocatorRef) = (CFTypeRef (*)(CFAllocatorRef))dlsym(sec, "SecTaskCreateFromSelf");
    CFTypeRef (*entitlement)(CFTypeRef, CFStringRef, CFErrorRef *) =
        (CFTypeRef (*)(CFTypeRef, CFStringRef, CFErrorRef *))dlsym(sec, "SecTaskCopyValueForEntitlement");
    CFTypeRef task = fromSelf && entitlement ? fromSelf(kCFAllocatorDefault) : NULL;
    if (!task) return nil;
    id v = CFBridgingRelease(entitlement(task, CFSTR("application-identifier"), NULL));
    CFRelease(task);
    if (![v isKindOfClass:NSString.class]) return nil;
    NSRange dot = [v rangeOfString:@"."];  // "TEAMID.the.app.id"
    return dot.location == NSNotFound ? nil : [v substringFromIndex:NSMaxRange(dot)];
}

static void twab_nowPlayingFixParent(void) {
    static NSString *installed;
    static BOOL differs;
    static void *(*getOrigin)(void);
    static void (*setParent)(void *, CFStringRef);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *plist = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Info.plist"];
        installed = [[NSDictionary dictionaryWithContentsOfFile:plist][@"CFBundleIdentifier"] copy];
        NSString *signedAs = twab_signedAppId();
        differs = installed.length && signedAs.length && ![signedAs hasSuffix:@"*"] && ![signedAs isEqualToString:installed];
        if (differs) {
            void *mr = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
            if (mr) {
                getOrigin = (void *(*)(void))dlsym(mr, "MRMediaRemoteGetLocalOrigin");
                setParent = (void (*)(void *, CFStringRef))dlsym(mr, "MRMediaRemoteSetParentApplication");
            }
        }
        os_log(OS_LOG_DEFAULT, "[TWAB-NowPlaying] signed id %{public}s the installed one: %{public}s",
               !signedAs.length ? "unknown, not compared with" : differs ? "differs from" : "matches",
               !differs ? "left alone" : getOrigin && setParent ? "tapping the player is pointed at the installed app" : "can't point the player at it");
    });
    if (!differs || !getOrigin || !setParent) return;
    void *origin = getOrigin();
    if (origin) setParent(origin, (__bridge CFStringRef)installed);
}

%hook MPNowPlayingInfoCenter
- (void)setNowPlayingInfo:(NSDictionary *)info {
    if (info && twab_hideNowPlaying()) {
        twab_nowPlayingLog("kept the stream out of Now Playing");
        %orig(nil);
        return;
    }
    %orig;
    if (info) dispatch_async(dispatch_get_main_queue(), ^{ twab_nowPlayingFixParent(); });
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
