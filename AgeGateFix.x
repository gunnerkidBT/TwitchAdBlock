// Fix Stuck Age Verification.
//
// Twitch 32.x can show a "share your age range" screen (AgeAssuranceManager)
// in some regions. It asks the user to share their age range through Apple's
// DeclaredAgeRange framework, which needs the
// com.apple.developer.declared-age-range entitlement a resigned / sideloaded
// build can't carry, so the request fails and the screen re-presents forever
// ("Re-presenting age-range gate; no age range shared yet") while navigation
// stays frozen. While the setting is on, the app-wide navigation freeze is
// lifted.
//
// What this does NOT touch (issue #29, 2026-12-04):
// - AgeGatingViewController is the per-channel age gate (requiredAge /
//   verificationBlock, paired with ContentVideoView.hasAgeGate /
//   ageGateCheckToken), not the age-range screen. Dropping it (0.1.31 test
//   builds) never ran its verificationBlock and crashed age-restricted
//   channels (F1NN5TER, FoxieKT).
// - Per-content blocks ("Due to local law, you must verify your age before
//   accessing this content": ActivePlaybackRegistry.isAgeAssuranceBlocked,
//   TwitchRNHost.ageAssuranceBlocksTheatrePlayback) stay as Twitch sets them.
//
// The age-range screen is SwiftUI with no ObjC class of its own, so age-related
// presentations are logged by class name to identify it on a gated device.

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/log.h>
#import "SettingsKeys.h"

extern NSUserDefaults *tweakDefaults;

#define AGLOG(fmt, ...) os_log(OS_LOG_DEFAULT, "[TWAB-AgeGate] " fmt, ##__VA_ARGS__)

static BOOL twab_ageFixOn(void) {
    return [tweakDefaults boolForKey:TWABKeyFixAgeGate];
}

%hook UIViewController
- (void)presentViewController:(UIViewController *)vc animated:(BOOL)flag completion:(void (^)(void))completion {
    static int logs;
    NSString *name = NSStringFromClass(vc.class);
    if (logs < 8 && ([name rangeOfString:@"Age"].location != NSNotFound ||
                     [name rangeOfString:@"Assurance"].location != NSNotFound ||
                     [name rangeOfString:@"Guardian"].location != NSNotFound)) {
        logs++;
        AGLOG("presenting %{public}@ from %{public}@", name, NSStringFromClass(self.class));
    }
    %orig;
}
%end

// Swift callers may skip objc_msgSend, in which case this never runs; it logs
// the first few times it lifts the block so a gated device's log shows it.
%hook _TtC6Twitch13URLController
- (BOOL)blockNavigationForAgeAssurance { // twab-compat: optional (Swift-only on 32.x; the presenting hook above still logs the gate)
    BOOL blocked = %orig;
    if (!blocked || !twab_ageFixOn()) return blocked;
    static int logs;
    if (logs++ < 6) AGLOG("lifted blockNavigationForAgeAssurance");
    return NO;
}
%end
