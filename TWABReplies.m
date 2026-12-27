// Replies in landscape and iPad chat: Twitch marks a reply with a small grey
// tag holding only the name it answers ("chat-reply-inline-pill-capsule"),
// and the message it answers can't be seen (issue #40). Every reply carries
// that message in its own tags (reply-parent-msg-body), so it's kept as the
// reply arrives, and tapping the tag shows it.
//
// The tag's line is matched to its message by the invisible number added to
// every reply (TWABDeleted.m). Replies already in chat when it opens have no
// number unless Keep Deleted Messages is on, and no message kept: for those
// the pop-up says so.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/log.h>
#import "TWABStrings.h"

extern NSString *twab_deletedMessageIdIn(NSString *drawn);

static const NSUInteger kMaxReplies = 2000;

static NSObject *twab_replyLock(void) {
    static NSObject *o;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ o = [NSObject new]; });
    return o;
}

// Under twab_replyLock.
static NSMutableDictionary<NSString *, NSArray<NSString *> *> *twab_replies;  // reply's id -> [name, message]
static NSMutableArray<NSString *> *twab_replyOrder;                           // oldest first
static NSCountedSet<NSString *> *twab_replyParents;                          // lowercased names replied to
static NSString *twab_replyLead;                                             // "Replying to " in the app's language

// IRC tag values escape ";", space, "\", CR and LF.
static NSString *twab_ircUnescape(NSString *v) {
    if ([v rangeOfString:@"\\"].location == NSNotFound) return v;
    NSMutableString *out = [NSMutableString stringWithCapacity:v.length];
    for (NSUInteger i = 0; i < v.length; i++) {
        unichar c = [v characterAtIndex:i];
        if (c != '\\' || i + 1 >= v.length) { [out appendFormat:@"%C", c]; continue; }
        unichar n = [v characterAtIndex:++i];
        switch (n) {
            case 's': [out appendString:@" "]; break;
            case ':': [out appendString:@";"]; break;
            case 'r': [out appendString:@"\r"]; break;
            case 'n': [out appendString:@"\n"]; break;
            default:  [out appendFormat:@"%C", n]; break;
        }
    }
    return out;
}

void twab_replyRemember(NSString *msgId, NSString *parentName, NSString *parentBody) {
    if (!msgId.length || !parentBody.length) return;
    NSArray *entry = @[twab_ircUnescape(parentName ?: @""), twab_ircUnescape(parentBody)];
    @synchronized (twab_replyLock()) {
        if (!twab_replies) {
            twab_replies = [NSMutableDictionary dictionary];
            twab_replyOrder = [NSMutableArray array];
        }
        if (!twab_replyParents) twab_replyParents = [NSCountedSet set];
        if (!twab_replies[msgId]) {
            [twab_replyOrder addObject:msgId];
            [twab_replyParents addObject:[entry[0] lowercaseString]];
        }
        twab_replies[msgId] = entry;
        while (twab_replyOrder.count > kMaxReplies) {
            [twab_replyParents removeObject:[twab_replies[twab_replyOrder.firstObject][0] lowercaseString]];
            [twab_replies removeObjectForKey:twab_replyOrder.firstObject];
            [twab_replyOrder removeObjectAtIndex:0];
        }
    }
}

static UIView *twab_replyFind(UIView *root, NSString *testID, int depth) {
    if ([root.accessibilityIdentifier isEqualToString:testID]) return root;
    if (depth <= 0) return nil;
    for (UIView *sub in root.subviews) {
        UIView *found = twab_replyFind(sub, testID, depth - 1);
        if (found) return found;
    }
    return nil;
}

// The chat line the tag sits on: an ancestor, or the line inside the tag's
// message block.
static UIView *twab_replyLineFor(UIView *pill) {
    UIView *v = pill.superview;
    for (int i = 0; v && i < 12; i++, v = v.superview) {
        if ([v.accessibilityIdentifier isEqualToString:@"chat-message-line"]) return v;
        if ([v.accessibilityIdentifier isEqualToString:@"chat-message-block"])
            return twab_replyFind(v, @"chat-message-line", 6);
    }
    return nil;
}

static UIViewController *twab_replyTopVC(UIView *from) {
    UIViewController *vc = from.window.rootViewController;
    while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) vc = vc.presentedViewController;
    return vc;
}

@interface TWABReplyTap : NSObject
@end

@implementation TWABReplyTap
+ (instancetype)shared {
    static TWABReplyTap *t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [TWABReplyTap new]; });
    return t;
}

- (void)tapped:(UITapGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateEnded) return;
    UIView *pill = g.view;
    if (![pill.accessibilityIdentifier isEqualToString:@"chat-reply-inline-pill-capsule"]) return;
    UIView *line = twab_replyLineFor(pill);
    NSString *msgId = twab_deletedMessageIdIn(line.accessibilityLabel);
    NSArray<NSString *> *entry = nil;
    if (msgId) @synchronized (twab_replyLock()) { entry = twab_replies[msgId]; }
    // The name shown in the tag, for the title when the message isn't known.
    NSString *name = entry[0].length ? entry[0] : nil;
    if (!name) {
        for (UIView *sub in pill.subviews)
            if ([NSStringFromClass(sub.class) containsString:@"Paragraph"] && sub.accessibilityLabel.length) name = sub.accessibilityLabel;
    }
    NSString *title = name.length
        ? [NSString stringWithFormat:LOC(@"reply.title", @"Replying to @%@"), name]
        : LOC(@"reply.titlenoname", @"Replying to");
    NSString *text = entry ? entry[1]
        : LOC(@"reply.unknown", @"This reply was already in chat when you opened it, so the message it answers isn't available.");
    os_log(OS_LOG_DEFAULT, "[TWAB-Reply] tag tapped: %{public}s (line %{public}s, number %{public}s)",
           entry ? "showed the message it answers" : "message not known",
           line ? "found" : "not found", msgId ? "found" : "not found");

    UIViewController *top = twab_replyTopVC(pill);
    if (!top || [top isKindOfClass:UIAlertController.class]) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:text
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"reply.ok", @"OK") style:UIAlertActionStyleCancel handler:nil]];
    [top presentViewController:alert animated:YES completion:nil];
}
@end

static char twab_replyTapKey;

// Called for every layout of a tag (Tweak.x); adds the tap once per view.
void twab_replyPillLaidOut(UIView *pill) {
    if (objc_getAssociatedObject(pill, &twab_replyTapKey)) return;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:TWABReplyTap.shared action:@selector(tapped:)];
    tap.cancelsTouchesInView = YES;
    [pill addGestureRecognizer:tap];
    pill.userInteractionEnabled = YES;
    objc_setAssociatedObject(pill, &twab_replyTapKey, tap, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    static int logs;
    if (logs++ < 1) os_log(OS_LOG_DEFAULT, "[TWAB-Reply] reply tags can be tapped");
}

// React Native reuses views: a tag's view came back as the player's overlay with
// the tap still on it, and every tap on the stream opened the pop-up (issue #45).
void twab_replyPillRecycled(UIView *view) {
    UITapGestureRecognizer *tap = objc_getAssociatedObject(view, &twab_replyTapKey);
    if (!tap) return;
    [view removeGestureRecognizer:tap];
    objc_setAssociatedObject(view, &twab_replyTapKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    static int logs;
    if (logs++ < 3) os_log(OS_LOG_DEFAULT, "[TWAB-Reply] a reply tag's view is reused: its tap is taken off");
}

// ─── Show Full Reply Text ───────────────────────────────────────────────────
// Twitch cuts the "Replying to @name: message" line over a reply to one line.
// That line is found by "@name:" with a name a reply answered, or by the words
// before the "@" once they're known (replies already in chat when it opened).

static BOOL twab_replyInvisible(unichar c) {
    return (c >= 0x2060 && c <= 0x206F) || (c >= 0x200B && c <= 0x200F) || c == 0xFEFF;
}

BOOL twab_replyIsContextLine(NSString *s) {
    if (s.length < 4 || s.length > 2000) return NO;
    NSString *fingerprint = [NSString stringWithFormat:@"%C: %C", (unichar)0x2069, (unichar)0x2068];
    if ([s rangeOfString:fingerprint].location != NSNotFound) return NO;  // a chat message
    NSRange at = [s rangeOfString:@"@"];
    if (at.location == NSNotFound || at.location > 60) return NO;
    NSRange colon = [s rangeOfString:@":" options:0 range:NSMakeRange(at.location, MIN(s.length - at.location, 40))];
    if (colon.location == NSNotFound) return NO;
    NSMutableString *name = [NSMutableString string], *lead = [NSMutableString string];
    for (NSUInteger i = NSMaxRange(at); i < colon.location; i++) {
        unichar c = [s characterAtIndex:i];
        if (!twab_replyInvisible(c)) [name appendFormat:@"%C", c];
    }
    for (NSUInteger i = 0; i < at.location; i++) {
        unichar c = [s characterAtIndex:i];
        if (!twab_replyInvisible(c)) [lead appendFormat:@"%C", c];
    }
    if (!name.length || [name rangeOfString:@" "].location != NSNotFound) return NO;
    @synchronized (twab_replyLock()) {
        if ([twab_replyParents countForObject:name.lowercaseString]) {
            if (lead.length && ![lead isEqualToString:twab_replyLead]) {
                twab_replyLead = [lead copy];
                os_log(OS_LOG_DEFAULT, "[TWAB-Reply] reply lines found: shown in full");
            }
            return YES;
        }
        return twab_replyLead.length && [lead isEqualToString:twab_replyLead];
    }
}
