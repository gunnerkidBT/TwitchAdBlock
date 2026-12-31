#import <UIKit/UIKit.h>

// The VOD player's minimize button is 24x24 points in the corner, and a tap next
// to it only shows or hides the buttons. Taps close to it count as well.

@interface _TtC6Twitch25TheaterPlayerControlsView : UIView
@property (nonatomic, readonly) UIButton *dockButton;
@end

%hook _TtC6Twitch25TheaterPlayerControlsView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = %orig;
    if ([hit isKindOfClass:UIControl.class]) return hit;
    UIButton *button = [self respondsToSelector:@selector(dockButton)] ? self.dockButton : nil;
    if (![button isKindOfClass:UIButton.class] || !button.enabled || ![button isDescendantOfView:self]) return hit;
    // Only while it can be seen.
    for (UIView *v = button; v; v = v.superview) {
        if (v.hidden || v.alpha < 0.1 || !v.userInteractionEnabled) return hit;
        if (v == self) break;
    }
    CGRect area = UIEdgeInsetsInsetRect([button convertRect:button.bounds toView:self], UIEdgeInsetsMake(-16, -16, -16, -24));
    return CGRectContainsPoint(area, point) ? button : hit;
}
%end
