#import <UIKit/UIKit.h>
#import <os/log.h>

// iOS 27.3.1 announces a keyboard 0 points tall when the phone is turned
// (UIKeyboardWillShow, end frame 0,402 874x0) and never a hide after it.
// Twitch then believes a keyboard is open for good, and its VOD player won't
// show its buttons while one is: taps do nothing and there's no way to full
// screen. A keyboard with no height isn't open: count it as hidden.

@interface TWKeyboardManager : NSObject
- (BOOL)isKeyboardVisible;
- (void)keyboardWillHide:(NSNotification *)note;
@end

%hook TWKeyboardManager
- (void)keyboardWillShow:(NSNotification *)note {
    NSValue *end = note.userInfo[UIKeyboardFrameEndUserInfoKey];
    if (![end isKindOfClass:NSValue.class] || CGRectGetHeight(end.CGRectValue) >= 1) {
        %orig;
        return;
    }
    static int logged;
    if (logged++ < 3) os_log(OS_LOG_DEFAULT, "[TWAB-Keyboard] iOS announced an empty keyboard: not counted as open");
    if ([self isKeyboardVisible]) [self keyboardWillHide:note];
}
%end
