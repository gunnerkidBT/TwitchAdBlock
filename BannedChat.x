#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/log.h>
#import "SettingsKeys.h"
#import "TWABStrings.h"

// Show Chat When Banned (issue #47): Twitch won't let a banned account into a
// channel's chat, but anyone who isn't logged in can read it. When the chat
// server answers "banned", that chat's connection is closed; the app reconnects
// by itself a second later, and this time it's logged in as a guest (justinfan,
// Twitch's own logged-out name, which the app uses too). Reading only: messages
// are sent another way, which still refuses them. The app's own question about
// your ban is answered with no, or it would cover the chat.
//
// The app has one connection per channel and sends CAP, PASS, NICK, USER, JOIN in
// a row, so the login is held back until JOIN says which channel it's for. It only
// counts itself as joined when the server uses its own name, so the guest name
// is turned back into yours in what the server sends.

extern NSUserDefaults *tweakDefaults;

@interface SRWebSocket : NSObject
- (NSURL *)url;
- (BOOL)sendString:(NSString *)string error:(NSError **)error;
- (void)closeWithCode:(NSInteger)code reason:(NSString *)reason;
@end

@interface TWABChatLogin : NSObject
@property (nonatomic, strong) NSMutableArray<NSString *> *held;  // PASS, NICK, USER not sent yet
@property (nonatomic, copy) NSString *login, *guest;             // guest: set once logged in as one
@property (nonatomic, copy) NSString *channel, *roomID;
@property (nonatomic) BOOL closing;
@end
@implementation TWABChatLogin
@end

static char twab_chatLoginKey;
static NSMutableDictionary<NSString *, NSDate *> *twab_bannedChannels;  // lowercase login -> last seen banned

static NSHashTable *twab_chatSockets;  // the chats that are open

static BOOL twab_showBannedChat(void) { return [tweakDefaults boolForKey:TWABKeyShowBannedChat]; }

static BOOL twab_isBannedChannel(NSString *channel) {
    @synchronized (TWABChatLogin.class) {
        NSDate *seen = channel ? twab_bannedChannels[channel] : nil;
        // Now and then try the real login again: you may have been unbanned.
        if (seen && -seen.timeIntervalSinceNow > 600) { [twab_bannedChannels removeObjectForKey:channel]; seen = nil; }
        return seen != nil;
    }
}

static void twab_noteBannedChannel(NSString *channel) {
    @synchronized (TWABChatLogin.class) {
        if (!twab_bannedChannels) twab_bannedChannels = [NSMutableDictionary dictionary];
        twab_bannedChannels[channel] = NSDate.date;
    }
}

static TWABChatLogin *twab_chatLogin(id socket, BOOL create) {
    TWABChatLogin *l = objc_getAssociatedObject(socket, &twab_chatLoginKey);
    if (!l && create) {
        l = [TWABChatLogin new];
        objc_setAssociatedObject(socket, &twab_chatLoginKey, l, OBJC_ASSOCIATION_RETAIN);
    }
    return l;
}

// With the ban hidden, the text box would say "Send Chat": it says you're banned
// instead while the open chat is read as a guest.
static BOOL twab_bannedChatOpen;                         // main thread
static NSHashTable<UIView *> *twab_chatInputs;           // main thread
static char twab_chatHintKey;

@interface TWABHiddenHint : NSObject
@property (nonatomic, weak) UIView *label;  // the app's "Send Chat", hidden meanwhile
@end
@implementation TWABHiddenHint
@end

@interface _TtC21twitch_rn_emote_input20TwitchEmoteInputView : UIView
@property (nonatomic, copy) NSString *placeholder;
@end

// "Send Chat" is a label of its own, drawn over the box; the box only carries the
// same words as its accessibility label, and its own hint is empty.
static UIView *twab_findHintLabel(UIView *view, NSString *text, int depth) {
    if ([view respondsToSelector:@selector(attributedText)] && ![view isKindOfClass:UITextView.class] &&
        [[(UILabel *)view attributedText].string isEqualToString:text]) return view;
    if (depth <= 0) return nil;
    for (UIView *sub in view.subviews) {
        UIView *hit = twab_findHintLabel(sub, text, depth - 1);
        if (hit) return hit;
    }
    return nil;
}

static void twab_fixChatHint(_TtC21twitch_rn_emote_input20TwitchEmoteInputView *box) {
    TWABHiddenHint *was = objc_getAssociatedObject(box, &twab_chatHintKey);
    if (!twab_bannedChatOpen || !box.window) {
        if (!was) return;
        was.label.hidden = NO;
        objc_setAssociatedObject(box, &twab_chatHintKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        box.placeholder = @"";
        os_log(OS_LOG_DEFAULT, "[TWAB-Banned] text box: back to normal");
        return;
    }
    if (was.label.window && was.label.hidden) return;
    NSString *text = box.accessibilityLabel;
    UIView *around = box.superview, *label = nil;
    for (int i = 0; i < 4 && around && !label && text.length; i++, around = around.superview)
        label = twab_findHintLabel(around, text, 5);
    if (!label) return;
    NSAttributedString *drawn = [(UILabel *)label attributedText];
    UIColor *color = drawn.length ? [drawn attribute:NSForegroundColorAttributeName atIndex:0 effectiveRange:NULL] : nil;
    TWABHiddenHint *now = [TWABHiddenHint new];
    now.label = label;
    objc_setAssociatedObject(box, &twab_chatHintKey, now, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    label.hidden = YES;
    box.placeholder = LOC(@"chat.banned.hint", @"You're banned from Chat");
    // The color of "Send Chat". (placeholderTextColor isn't a UIColor: it crashed.)
    Ivar iv = class_getInstanceVariable(object_getClass(box), "placeholderLabel");
    id own = iv ? object_getIvar(box, iv) : nil;
    if ([own isKindOfClass:UILabel.class] && [color isKindOfClass:UIColor.class]) ((UILabel *)own).textColor = color;
    os_log(OS_LOG_DEFAULT, "[TWAB-Banned] text box: says you're banned");
}

// Its label can be put on screen just after the box, so look a moment later.
static void twab_fixChatHintSoon(UIView *box) {
    __weak UIView *weak = box;
    dispatch_async(dispatch_get_main_queue(), ^{ if (weak) twab_fixChatHint((id)weak); });
}

static void twab_setBannedChatOpen(BOOL open) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (open == twab_bannedChatOpen) return;
        twab_bannedChatOpen = open;
        for (UIView *box in twab_chatInputs.allObjects) twab_fixChatHint((id)box);
    });
}

%hook _TtC21twitch_rn_emote_input20TwitchEmoteInputView
- (void)didMoveToWindow {
    %orig;
    if (!twab_chatInputs) twab_chatInputs = [NSHashTable weakObjectsHashTable];
    [twab_chatInputs addObject:self];
    twab_fixChatHintSoon(self);
}
- (void)layoutSubviews {
    %orig;
    if (twab_bannedChatOpen) twab_fixChatHintSoon(self);
}
%end

static NSString *twab_channelIn(NSString *line, NSString *command) {
    NSRange r = [line rangeOfString:[command stringByAppendingString:@" #"]];
    if (r.location == NSNotFound) return nil;
    NSString *rest = [line substringFromIndex:NSMaxRange(r)];
    NSRange end = [rest rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (end.location != NSNotFound) rest = [rest substringToIndex:end.location];
    return rest.length ? rest.lowercaseString : nil;
}

// The app sees a dropped connection and opens a new one, which logs in again.
static void twab_reconnectChat(id socket, TWABChatLogin *l) {
    l.closing = YES;
    dispatch_async(dispatch_get_main_queue(), ^{ [(SRWebSocket *)socket closeWithCode:1000 reason:nil]; });
}

// Banned or unbanned while the app is open: Twitch tells the app at once
// (PubSub chatrooms-user-v1). A ban in an open chat isn't passed on, or the app
// covers it and hangs up; that chat goes on as a guest. Returns YES to drop it.
BOOL twab_bannedChatModeration(NSString *pubsub) {
    if (!twab_showBannedChat() || [pubsub rangeOfString:@"\"user_moderation_action\""].location == NSNotFound) return NO;
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:[pubsub dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSDictionary *d = [j isKindOfClass:NSDictionary.class] ? j[@"data"] : nil;
    if (![d isKindOfClass:NSDictionary.class]) return NO;
    BOOL ban = [d[@"action"] isEqual:@"ban"], unban = [d[@"action"] isEqual:@"unban"];
    if (!ban && !unban) return NO;
    NSString *room = [NSString stringWithFormat:@"%@", d[@"channel_id"]];
    BOOL found = NO;
    // Twitch sends it twice (two subscriptions).
    static NSString *lastBan;
    static NSDate *lastBanAt;
    NSArray *sockets;
    @synchronized (TWABChatLogin.class) {
        if (ban && [lastBan isEqualToString:room] && -lastBanAt.timeIntervalSinceNow < 10) return YES;
        lastBan = nil;
    }
    @synchronized (TWABChatLogin.class) { sockets = twab_chatSockets.allObjects; }
    for (id socket in sockets) {
        TWABChatLogin *l = twab_chatLogin(socket, NO);
        if (l.closing || ![l.roomID isEqualToString:room] || (l.guest != nil) == ban) continue;
        found = YES;
        if (ban) twab_noteBannedChannel(l.channel);
        else @synchronized (TWABChatLogin.class) { [twab_bannedChannels removeObjectForKey:l.channel]; }
        twab_setBannedChatOpen(ban);
        twab_reconnectChat(socket, l);
    }
    if (ban && found) @synchronized (TWABChatLogin.class) { lastBan = room; lastBanAt = NSDate.date; }
    os_log(OS_LOG_DEFAULT, "[TWAB-Banned] %{public}s while the app is open: %{public}s", ban ? "banned" : "unbanned",
           !found ? "that chat isn't open" : ban ? "going on as a guest" : "back to your account");
    return ban && found;
}

// What the chat server sent, before anything else reads it. Called by the
// RCTWebSocketModule hooks in Emotes.x.
NSString *twab_bannedChatIncoming(id socket, NSString *frame) {
    if (!frame.length || !twab_showBannedChat()) return frame;
    TWABChatLogin *l = twab_chatLogin(socket, NO);
    if (l && !l.roomID && [frame rangeOfString:@" ROOMSTATE #" options:NSLiteralSearch].location != NSNotFound) {
        NSRange id0 = [frame rangeOfString:@"(?<=[@;]room-id=)[0-9]+" options:NSRegularExpressionSearch];
        if (id0.location != NSNotFound) l.roomID = [frame substringWithRange:id0];
    }
    if (l.guest && l.login) return [frame stringByReplacingOccurrencesOfString:l.guest withString:l.login];
    if ([frame rangeOfString:@" NOTICE #" options:NSLiteralSearch].location == NSNotFound) return frame;
    NSMutableArray<NSString *> *lines = [[frame componentsSeparatedByString:@"\r\n"] mutableCopy];
    for (NSUInteger i = 0; i < lines.count; i++) {
        NSString *line = lines[i];
        // Which notice it was (never its text).
        static int logged;
        if ([line hasPrefix:@"@msg-id="] && logged < 20) {
            NSString *kind = [[line substringFromIndex:8] componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"; "]].firstObject;
            logged++;
            os_log(OS_LOG_DEFAULT, "[TWAB-Banned] notice from the chat server: %{public}@", kind);
        }
        // The tags come first, so a chat message that contains this isn't taken for it.
        if (![line hasPrefix:@"@msg-id=msg_banned "] && ![line hasPrefix:@"@msg-id=msg_banned;"]) continue;
        lines[i] = @":tmi.twitch.tv PONG tmi.twitch.tv";  // not told: it would stop reconnecting
        NSString *channel = twab_channelIn(line, @" NOTICE");
        if (!channel || l.closing || ![socket respondsToSelector:@selector(closeWithCode:reason:)]) continue;
        twab_noteBannedChannel(channel);
        twab_setBannedChatOpen(YES);
        os_log(OS_LOG_DEFAULT, "[TWAB-Banned] this chat refused your account: reconnecting as a guest");
        l = twab_chatLogin(socket, YES);
        twab_reconnectChat(socket, l);
    }
    return [lines componentsJoinedByString:@"\r\n"];
}

// The app asks Twitch whether you're banned (CurrentUserStrikeStatus) and, if so,
// covers the messages with "You are banned from Chat" and gives up on the
// connection. Only that answer about yourself is changed; Twitch still refuses
// what you send.
NSData *twab_bannedChatHideBan(NSData *data) {
    if (!data.length || !twab_showBannedChat()) return data;
    id json = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
    BOOL changed = NO;
    for (id answer in [json isKindOfClass:NSArray.class] ? json : json ? @[json] : @[]) {
        id at = answer;
        for (NSString *key in @[@"data", @"channel", @"self", @"chatModeratorStrikeStatus"])
            at = [at isKindOfClass:NSDictionary.class] ? at[key] : nil;
        if (![at isKindOfClass:NSMutableDictionary.class] || ![at[@"banDetails"] isKindOfClass:NSDictionary.class]) continue;
        at[@"banDetails"] = NSNull.null;
        changed = YES;
    }
    if (!changed) return data;
    os_log(OS_LOG_DEFAULT, "[TWAB-Banned] you're banned here: chat isn't covered");
    return [NSJSONSerialization dataWithJSONObject:json options:0 error:nil] ?: data;
}

%hook RCTWebSocketModule
- (void)webSocket:(id)webSocket didCloseWithCode:(NSInteger)code reason:(NSString *)reason wasClean:(BOOL)clean {
    if (twab_chatLogin(webSocket, NO).closing)
        os_log(OS_LOG_DEFAULT, "[TWAB-Banned] the old connection is closed (code %ld)", (long)code);
    %orig;
}
%end

%hook SRWebSocket
- (BOOL)sendString:(NSString *)string error:(NSError **)error {
    if (![string isKindOfClass:NSString.class] || !twab_showBannedChat()) return %orig;
    TWABChatLogin *l = twab_chatLogin(self, NO);
    if (!l.held) {
        if (![string hasPrefix:@"PASS oauth:"] || ![[self url].host hasPrefix:@"irc-ws."]) return %orig;
        twab_chatLogin(self, YES).held = [NSMutableArray arrayWithObject:string];
        return YES;
    }
    if ([string hasPrefix:@"NICK "] || [string hasPrefix:@"USER "]) {
        if ([string hasPrefix:@"NICK "])
            l.login = [[string substringFromIndex:5] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        [l.held addObject:string];
        return YES;
    }
    NSArray<NSString *> *held = l.held;
    l.held = nil;
    NSString *channel = [string hasPrefix:@"JOIN #"] ? twab_channelIn(string, @"JOIN") : nil;
    BOOL banned = l.login.length && twab_isBannedChannel(channel);
    if (channel) {
        twab_setBannedChatOpen(banned);
        l.channel = channel;
        @synchronized (TWABChatLogin.class) {
            if (!twab_chatSockets) twab_chatSockets = [NSHashTable weakObjectsHashTable];
            [twab_chatSockets addObject:self];
        }
    }
    if (banned) {
        twab_noteBannedChannel(channel);
        NSString *end = [string hasSuffix:@"\r\n"] ? @"\r\n" : @"";
        l.guest = [NSString stringWithFormat:@"justinfan%u", 10000 + arc4random_uniform(89999)];
        held = @[[@"PASS SCHMOOPIIE" stringByAppendingString:end],
                 [NSString stringWithFormat:@"NICK %@%@", l.guest, end],
                 [NSString stringWithFormat:@"USER %@ 8 * :%@%@", l.guest, l.guest, end]];
        os_log(OS_LOG_DEFAULT, "[TWAB-Banned] reading this chat as a guest");
    }
    for (NSString *line in held) %orig(line, error);
    return %orig;
}
%end
