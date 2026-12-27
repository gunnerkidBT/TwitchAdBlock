// Keep Deleted Messages: a red highlight behind the messages that were deleted,
// or those messages faded and crossed out (Deleted Message Style).
//
// A chat line's view doesn't say which message it shows. Each message gets an
// invisible number at the end of its text as it arrives (chat connection and
// chat history); when Twitch deletes one, its number goes on a list, and the
// line is coloured whenever its text is drawn. Nothing is kept per view, so a
// view reused for another message while scrolling starts clean.
// Your own messages are drawn from what you typed and carry no number: those
// are found by Twitch's own marking where you're a moderator or the streamer
// (twab_deletedSetting turns it on), or else by name and text.
// Highlight Replies and Mentions uses the same numbers: replies to you and
// @mentions of you get a green highlight instead.
#import "TWABPerf.h"
#import "TWABCompat.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <os/log.h>
#import "SettingsKeys.h"

extern NSUserDefaults *tweakDefaults;

// U+2064, the number in binary (U+2060 = 0, U+2061 = 1), U+2064. None of them
// has a width or lets a line break.
static const unichar kEdge = 0x2064, kZero = 0x2060, kOne = 0x2061;
static const NSUInteger kMaxMessages = 4000;

static NSObject *twab_delLock(void) {
    static NSObject *o;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ o = [NSObject new]; });
    return o;
}

// All below under twab_delLock.
static NSMutableDictionary<NSString *, NSNumber *> *twab_delNumbers;    // message id -> number
static NSMutableDictionary<NSNumber *, NSArray<NSString *> *> *twab_delInfo;  // number -> [id, login, room id]
static NSMutableIndexSet *twab_delMarked;                                // numbers of deleted messages
// [login, text] of your own deleted messages you sent again: the same text,
// so the lines can't be told apart; only a line Twitch marks counts.
static NSMutableSet<NSArray *> *twab_delResent;
static int twab_delDiagLeft;  // lines still to describe in the log after a deletion
static NSMutableArray<NSArray<NSString *> *> *twab_delByText;           // [login, text], for lines without a number
static NSUInteger twab_delNext = 1;
static NSMutableIndexSet *twab_delMine;                                  // numbers of replies to you and @mentions of you
static NSString *twab_myLogin;                                           // your chat login, from the chat server's welcome

// Moderators on Twitch's "Detailed" setting see deleted messages crossed out by
// Twitch, with who did it. There our red goes behind Twitch's look and the grey
// note is left out. The app starts from the account's setting; a change made in
// chat settings lasts only while that chat is open and isn't sent anywhere, so
// it's learned from how deleted lines are drawn.
static NSString *twab_delSetting;             // the account's: BRIEF / DETAILED / LEGACY, @"" = never picked, nil = not seen
static NSMutableDictionary<NSString *, NSNumber *> *twab_delMyRole;  // channel login -> 0 viewer, 1 moderator, 2 broadcaster
static NSString *twab_delLearnedRoom;         // room id twab_delLearned is about
static BOOL twab_delLearned;                  // Twitch marks deleted lines itself there
static NSIndexSet *twab_delLatest;            // numbers of the latest deletion
static CFAbsoluteTime twab_delLatestAt;

static NSString *twab_delMarker(NSUInteger n) {
    unichar buf[40];
    NSUInteger len = 0;
    buf[len++] = kEdge;
    for (int bit = 63 - __builtin_clzll(n); bit >= 0; bit--) buf[len++] = (n >> bit) & 1 ? kOne : kZero;
    buf[len++] = kEdge;
    return [NSString stringWithCharacters:buf length:len];
}

static BOOL twab_delInvisible(unichar c) {
    return (c >= 0x2060 && c <= 0x206F) || (c >= 0x200B && c <= 0x200F) || c == 0xFEFF;
}

// The number at the end of a message in a drawn line, or 0. *more: there's text
// after it, which is how Twitch's own marking for moderators looks ("Detailed"
// in its chat settings: crossed out, then "(Deleted by name)").
static NSUInteger twab_delNumberIn(NSString *s, BOOL *more) {
    NSCharacterSet *ws = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSUInteger stop = s.length > 300 ? s.length - 300 : 0;
    *more = NO;
    for (NSUInteger i = s.length; i > stop; i--) {
        unichar last = [s characterAtIndex:i - 1];
        if (last == kEdge) {
            NSUInteger j = i - 1, n = 0, bit = 0;
            while (j > 0 && bit < 32) {
                unichar c = [s characterAtIndex:j - 1];
                if (c != kZero && c != kOne) break;
                if (c == kOne) n |= (NSUInteger)1 << bit;
                bit++; j--;
            }
            if (bit && j > 0 && [s characterAtIndex:j - 1] == kEdge) return n;
        }
        if (!twab_delInvisible(last) && ![ws characterIsMember:last]) *more = YES;
    }
    return 0;
}

static NSString *twab_delNumberFor(NSString *msgId, NSString *login, NSString *room) {
    @synchronized (twab_delLock()) {
        if (!twab_delNumbers) {
            twab_delNumbers = [NSMutableDictionary dictionary];
            twab_delInfo = [NSMutableDictionary dictionary];
            twab_delMarked = [NSMutableIndexSet indexSet];
            twab_delByText = [NSMutableArray array];
            twab_delMine = [NSMutableIndexSet indexSet];
        }
        // The same message can arrive on two connections: one number.
        NSNumber *n = twab_delNumbers[msgId];
        if (!n) {
            n = @(twab_delNext++);
            twab_delNumbers[msgId] = n;
            twab_delInfo[n] = @[msgId, login.lowercaseString ?: @"", room ?: @""];
            if (n.unsignedIntegerValue > kMaxMessages) {
                NSNumber *old = @(n.unsignedIntegerValue - kMaxMessages);
                NSString *oldId = twab_delInfo[old][0];
                if (oldId) [twab_delNumbers removeObjectForKey:oldId];
                [twab_delInfo removeObjectForKey:old];
                [twab_delMarked removeIndex:old.unsignedIntegerValue];
                [twab_delMine removeIndex:old.unsignedIntegerValue];
            }
        }
        return twab_delMarker(n.unsignedIntegerValue);
    }
}

// Links, mentions and cheers are found by the app in the text itself: a space
// keeps the number out of them.
static NSString *twab_delJoin(NSString *text, NSString *marker, BOOL bits) {
    NSRange sp = [text rangeOfString:@" " options:NSBackwardsSearch];
    NSString *last = sp.location == NSNotFound ? text : [text substringFromIndex:NSMaxRange(sp)];
    BOOL space = bits || [last rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"@./"]].location != NSNotFound;
    return [NSString stringWithFormat:@"%@%@%@", text, space ? @" " : @"", marker];
}

// "@tags :login!login@login.tmi.twitch.tv PRIVMSG #channel :text": where the
// text starts (NSNotFound if it isn't a message) and who sent it.
static NSUInteger twab_delSplit(NSString *line, NSString **login) {
    NSRange cmd = [line rangeOfString:@" PRIVMSG #"];
    if (cmd.location == NSNotFound) return NSNotFound;
    NSRange text = [line rangeOfString:@" :" options:0 range:NSMakeRange(cmd.location, line.length - cmd.location)];
    if (text.location == NSNotFound || NSMaxRange(text) >= line.length) return NSNotFound;
    NSString *head = [line substringToIndex:cmd.location];
    NSRange from = [head rangeOfString:@" :" options:NSBackwardsSearch];
    *login = from.location == NSNotFound ? nil
        : [[head substringFromIndex:NSMaxRange(from)] componentsSeparatedByString:@"!"].firstObject;
    return NSMaxRange(text);
}

// A chat line from the connection, with its number added. `line` unchanged if
// it isn't a message.
NSString *twab_deletedNumberLine(NSString *line, NSString *msgId, NSString *room, BOOL bits) {
    TWAB_PERF("deletedNumberLine");
    if (!msgId.length) return line;
    NSString *login = nil;
    NSUInteger start = twab_delSplit(line, &login);
    if (start == NSNotFound) return line;
    NSString *body = [line substringFromIndex:start], *tail = @"";
    if ([body hasSuffix:@"\x01"]) {  // a /me message ends with this
        tail = @"\x01";
        body = [body substringToIndex:body.length - 1];
    }
    return [NSString stringWithFormat:@"%@%@%@", [line substringToIndex:start],
            twab_delJoin(body, twab_delNumberFor(msgId, login, room), bits), tail];
}

// The message id behind a drawn line's number, or nil (replies, TWABReplies.m).
NSString *twab_deletedMessageIdIn(NSString *drawn) {
    BOOL more;
    NSUInteger n = drawn.length ? twab_delNumberIn(drawn, &more) : 0;
    if (!n) return nil;
    @synchronized (twab_delLock()) { return twab_delInfo[@(n)][0]; }
}

// ─── Highlight Replies and Mentions ─────────────────────────────────────────
// Messages for you get a number like any other (above) and go on a list; their
// lines get a green highlight when drawn.

// From the chat server's welcome (001), or GLOBALUSERSTATE's name.
void twab_mentionMyLogin(NSString *login) {
    login = login.lowercaseString;
    if (!login.length || [login hasPrefix:@"justinfan"]) return;  // logged out
    // A display name in another script isn't the login.
    NSCharacterSet *ok = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789_"];
    if ([login rangeOfCharacterFromSet:ok.invertedSet].location != NSNotFound) return;
    @synchronized (twab_delLock()) {
        if ([login isEqualToString:twab_myLogin]) return;
        twab_myLogin = [login copy];
    }
    os_log(OS_LOG_DEFAULT, "[TWAB-Mention] your chat name is known");
}

// "@name" with no letter, digit or _ after it.
static BOOL twab_mentionNamesMe(NSString *text, NSString *me) {
    NSString *at = [@"@" stringByAppendingString:me];
    NSRange r = NSMakeRange(0, text.length);
    while (r.length) {
        NSRange f = [text rangeOfString:at options:NSCaseInsensitiveSearch range:r];
        if (f.location == NSNotFound) return NO;
        NSUInteger e = NSMaxRange(f);
        if (e >= text.length) return YES;
        unichar c = [text characterAtIndex:e];
        if (!(c < 128 && (isalnum(c) || c == '_'))) return YES;
        r = NSMakeRange(e, text.length - e);
    }
    return NO;
}

// "reply", "mention" or nil. parent: the login whose message it answers.
static const char *twab_mentionKind(NSString *sender, NSString *parent, NSString *text) {
    if (![tweakDefaults boolForKey:TWABKeyHighlightMentions]) return NULL;
    NSString *me;
    @synchronized (twab_delLock()) { me = twab_myLogin; }
    if (!me.length || [sender.lowercaseString isEqualToString:me]) return NULL;
    if ([parent.lowercaseString isEqualToString:me]) return "reply";
    return text.length && twab_mentionNamesMe(text, me) ? "mention" : NULL;
}

static void twab_mentionMark(NSString *msgId, const char *kind) {
    @synchronized (twab_delLock()) {
        NSNumber *n = msgId ? twab_delNumbers[msgId] : nil;
        if (n) [twab_delMine addIndex:n.unsignedIntegerValue];
    }
    static int logs;
    if (logs < 10) { logs++; os_log(OS_LOG_DEFAULT, "[TWAB-Mention] a %{public}s to you arrived", kind); }
}

// A chat line from the connection: is it for you? `parent`: its
// reply-parent-user-login tag.
BOOL twab_mentionForMe(NSString *line, NSString *parent) {
    TWAB_PERF("mentionForMe");
    if (![tweakDefaults boolForKey:TWABKeyHighlightMentions]) return NO;
    NSString *login = nil;
    NSUInteger start = twab_delSplit(line, &login);
    return start != NSNotFound && twab_mentionKind(login, parent, [line substringFromIndex:start]);
}

// Once it has its number (twab_deletedNumberLine).
void twab_mentionNote(NSString *line, NSString *msgId, NSString *parent) {
    NSString *login = nil;
    NSUInteger start = twab_delSplit(line, &login);
    const char *kind = start == NSNotFound ? NULL : twab_mentionKind(login, parent, [line substringFromIndex:start]);
    if (kind) twab_mentionMark(msgId, kind);
}

// The messages already in chat when it opens (ChatHistory, GraphQL).
BOOL twab_deletedNumberHistory(id data) {
    BOOL keep = [tweakDefaults boolForKey:TWABKeyKeepDeletedMessages];
    if (!keep && ![tweakDefaults boolForKey:TWABKeyHighlightMentions]) return NO;
    NSDictionary *channel = [data isKindOfClass:NSDictionary.class] ? data[@"channel"] : nil;
    if (![channel isKindOfClass:NSDictionary.class]) return NO;
    NSString *room = [channel[@"id"] isKindOfClass:NSString.class] ? channel[@"id"] : nil;
    NSArray *msgs = [channel[@"recentChatMessages"] isKindOfClass:NSArray.class] ? channel[@"recentChatMessages"] : nil;
    NSUInteger n = 0;
    for (NSDictionary *m in msgs) {
        if (![m isKindOfClass:NSDictionary.class] || ![m[@"id"] isKindOfClass:NSString.class]) continue;
        NSDictionary *sender = [m[@"sender"] isKindOfClass:NSDictionary.class] ? m[@"sender"] : nil;
        NSMutableDictionary *content = [m[@"content"] isKindOfClass:NSMutableDictionary.class] ? m[@"content"] : nil;
        NSMutableArray *frags = [content[@"fragments"] isKindOfClass:NSMutableArray.class] ? content[@"fragments"] : nil;
        if (!frags.count) continue;
        NSString *login = [sender[@"login"] isKindOfClass:NSString.class] ? sender[@"login"] : nil;
        const char *kind = twab_mentionKind(login, nil, [content[@"text"] isKindOfClass:NSString.class] ? content[@"text"] : nil);
        if (!keep && !kind) continue;
        NSString *marker = twab_delNumberFor(m[@"id"], login, room);
        if (kind) twab_mentionMark(m[@"id"], kind);
        NSMutableDictionary *last = [frags.lastObject isKindOfClass:NSMutableDictionary.class] ? frags.lastObject : nil;
        BOOL plain = last && (!last[@"content"] || last[@"content"] == (id)NSNull.null) && [last[@"text"] isKindOfClass:NSString.class];
        if (plain) last[@"text"] = twab_delJoin(last[@"text"], marker, NO);
        else [frags addObject:[@{@"text": marker, @"content": NSNull.null} mutableCopy]];
        n++;
    }
    os_log(OS_LOG_DEFAULT, "[TWAB-Deleted] chat history: %lu of %lu messages numbered", (unsigned long)n, (unsigned long)msgs.count);
    return n > 0;
}

// Ask the chat's text views to draw again, so lines on screen are marked (also
// when the style is changed in settings).
void twab_delRedraw(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        Class text = NSClassFromString(@"RCTParagraphTextView");
        if (!text) return;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:w];
                while (queue.count) {
                    UIView *v = queue.lastObject;
                    [queue removeLastObject];
                    if ([v isKindOfClass:text]) { [v setNeedsDisplay]; continue; }
                    [queue addObjectsFromArray:v.subviews];
                }
            }
        }
    });
}

// From the app's ChatUISettings request (GraphQL). Twitch marks the deleted
// line itself, by message id, on "Detailed": its default as a moderator, but
// not in your own channel ("Brief"). Keep Deleted Messages gives the app
// "Detailed", so your own lines are marked there too, also among copies of the
// same text or with only emotes. Nothing is changed on the account.
BOOL twab_deletedSetting(id data) {
    NSDictionary *user = [data isKindOfClass:NSDictionary.class] ? data[@"currentUser"] : nil;
    NSMutableDictionary *ui = [user isKindOfClass:NSDictionary.class] ? user[@"chatUISettings"] : nil;
    if (![ui isKindOfClass:NSDictionary.class]) {
        os_log(OS_LOG_DEFAULT, "[TWAB-Deleted] Twitch's deleted messages setting: no chat settings in the answer");
        return NO;
    }
    id v = ui[@"deletedMessageDisplaySetting"];
    NSString *was = [v isKindOfClass:NSString.class] ? v : @"";
    BOOL edit = [tweakDefaults boolForKey:TWABKeyKeepDeletedMessages] && [ui isKindOfClass:NSMutableDictionary.class] &&
                ![was isEqualToString:@"DETAILED"];
    if (edit) ui[@"deletedMessageDisplaySetting"] = @"DETAILED";
    @synchronized (twab_delLock()) { twab_delSetting = edit ? @"DETAILED" : [was copy]; }
    os_log(OS_LOG_DEFAULT, "[TWAB-Deleted] Twitch's deleted messages setting: %{public}@%{public}s",
           was.length ? was : @"not picked", edit ? ", shown to the app as DETAILED" : "");
    return edit;
}

// A chat opened: the app is back on the account's setting, so what was learned
// in the last one no longer counts.
void twab_deletedChatOpened(void) {
    @synchronized (twab_delLock()) {
        if (twab_delLearnedRoom)
            os_log(OS_LOG_DEFAULT, "[TWAB-Deleted] chat opened: back to Twitch's setting for deleted messages");
        twab_delLearnedRoom = nil;
        twab_delLatest = nil;
    }
}

// From USERSTATE: what you are in this channel.
void twab_deletedMyRole(NSString *channel, BOOL moderator, BOOL broadcaster) {
    if (!channel.length) return;
    @synchronized (twab_delLock()) {
        if (!twab_delMyRole) twab_delMyRole = [NSMutableDictionary dictionary];
        twab_delMyRole[channel.lowercaseString] = @(broadcaster ? 2 : moderator ? 1 : 0);
    }
}

// Under twab_delLock. Does Twitch mark deleted lines itself in this chat?
static BOOL twab_delTwitchMarks(NSString *channel, NSString *room) {
    NSInteger role = twab_delMyRole[channel.lowercaseString ?: @""].integerValue;
    if (!role) return NO;
    if (room.length && [room isEqualToString:twab_delLearnedRoom]) return twab_delLearned;
    if (!twab_delSetting) return NO;  // not known: keep the note
    // The app's own defaults; it treats LEGACY as DETAILED.
    if (!twab_delSetting.length) return role == 1;
    return ![twab_delSetting isEqualToString:@"BRIEF"];
}

// One message deleted (msgId), or everything so far from one person (timeout,
// ban). A cleared chat (no login) isn't highlighted: that's every line.
// YES if Twitch shows on those lines what happened, so no note is needed.
BOOL twab_deletedNote(NSString *msgId, NSString *login, NSString *text, NSString *room, NSString *channel) {
    if (!login.length) return NO;
    login = login.lowercaseString;
    BOOL shown = NO;
    @synchronized (twab_delLock()) {
        if (!twab_delMarked) return NO;
        NSMutableIndexSet *found = [NSMutableIndexSet indexSet];
        if (msgId.length) {
            NSNumber *n = twab_delNumbers[msgId];
            if (n) [found addIndex:n.unsignedIntegerValue];
            // Also by name and text: lines without a number (your own), and
            // the line Twitch redraws itself for moderators (it drops the
            // number). Where Twitch marks deleted lines itself, only its marked
            // line counts: the same text sent again isn't deleted.
            BOOL onlyMarked = twab_delTwitchMarks(channel, room);
            NSArray *entry = text.length ? @[login, text, @(onlyMarked)] : nil;
            if (entry) [twab_delResent removeObject:@[login, text]];
            if (entry && ![twab_delByText containsObject:entry]) [twab_delByText addObject:entry];
            if (twab_delByText.count > 100) [twab_delByText removeObjectAtIndex:0];
            NSUInteger objs = [text componentsSeparatedByString:@"\uFFFC"].count - 1;
            os_log(OS_LOG_DEFAULT, "[TWAB-Deleted] deleted message: numbered %d, %lu characters, %lu emote marks, %lu remembered by text",
                   n != nil, (unsigned long)text.length, (unsigned long)objs, (unsigned long)twab_delByText.count);
            twab_delDiagLeft = 12;
        } else {
            [twab_delInfo enumerateKeysAndObjectsUsingBlock:^(NSNumber *n, NSArray<NSString *> *info, BOOL *stop) {
                if ([info[1] isEqualToString:login] && (!room.length || [info[2] isEqualToString:room]))
                    [found addIndex:n.unsignedIntegerValue];
            }];
        }
        if (found.count) {
            [twab_delMarked addIndexes:found];
            twab_delLatest = found;
            twab_delLatestAt = CFAbsoluteTimeGetCurrent();
            shown = twab_delTwitchMarks(channel, twab_delInfo[@(found.lastIndex)][2]);
        }
    }
    twab_delRedraw();
    // Once more when Twitch has had time to mark them (twab_delLearn).
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ twab_delRedraw(); });
    return shown;
}

// Under twab_delLock, for a deleted line being drawn. `marked`: by Twitch.
static void twab_delLearn(NSUInteger n, BOOL marked) {
    if (![twab_delLatest containsIndex:n]) return;
    // Twitch's marking comes over another connection: "not marked" counts
    // only after a few seconds.
    if (!marked && CFAbsoluteTimeGetCurrent() - twab_delLatestAt < 3) return;
    NSString *room = twab_delInfo[@(n)][2];
    if (!room.length || ([room isEqualToString:twab_delLearnedRoom] && twab_delLearned == marked)) return;
    twab_delLearnedRoom = room;
    twab_delLearned = marked;
    os_log(OS_LOG_DEFAULT, "[TWAB-Deleted] Twitch %{public}s deleted lines itself in this chat", marked ? "marks" : "doesn't mark");
}

#ifdef TWAB_TEST_SERVER
// Test runs: treat the newest messages from other people as deleted, on this
// phone only.
NSUInteger twab_deletedTestMarkLast(NSUInteger count) {
    NSUInteger done = 0;
    @synchronized (twab_delLock()) {
        for (NSUInteger n = twab_delNext; n > 1 && done < count; n--)
            if (twab_delInfo[@(n - 1)]) { [twab_delMarked addIndex:n - 1]; done++; }
    }
    twab_delRedraw();
    return done;
}
#endif

// Does a drawn line (emotes are U+FFFC in it) show this text?
// 0: no; 1: same text; 2: only emotes, as many as the text has words.
static int twab_delSameText(NSString *drawn, NSString *text) {
    // Twitch adds an invisible tag character to a message sent twice in a row.
    static NSRegularExpression *tags;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ tags = [NSRegularExpression regularExpressionWithPattern:@"[\\x{E0000}-\\x{E007F}]" options:0 error:nil]; });
    drawn = [tags stringByReplacingMatchesInString:drawn options:0 range:NSMakeRange(0, drawn.length) withTemplate:@""];
    text = [tags stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length) withTemplate:@""];
    NSMutableString *clean = [NSMutableString string];
    for (NSUInteger i = 0; i < drawn.length; i++) {
        unichar c = [drawn characterAtIndex:i];
        if (twab_delInvisible(c)) continue;
        [clean appendFormat:@"%C", c];
    }
    NSCharacterSet *ws = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    text = [text stringByTrimmingCharactersInSet:ws];
    NSArray<NSString *> *parts = [clean componentsSeparatedByString:@"\uFFFC"];
    if (parts.count == 1) return [[clean stringByTrimmingCharactersInSet:ws] isEqualToString:text] ? 1 : 0;
    NSUInteger at = 0, words = 0;
    for (NSUInteger i = 0; i < parts.count; i++) {
        NSString *p = [parts[i] stringByTrimmingCharactersInSet:ws];
        if (!p.length) continue;
        words++;
        NSRange r = [text rangeOfString:p options:0 range:NSMakeRange(at, text.length - at)];
        if (r.location == NSNotFound || (i == 0 && r.location != 0)) return 0;
        at = NSMaxRange(r);
    }
    if (words) return 1;
    NSUInteger n = 0;
    for (NSString *w in [text componentsSeparatedByString:@" "]) if (w.length) n++;
    return n == parts.count - 1 ? 2 : 0;
}


static BOOL twab_delByName;  // how the last one was found, for the log
static BOOL twab_delByTwitch;  // Twitch crossed the last one out itself

static BOOL twab_delIsDeleted(NSTextStorage *ts) {
    NSString *s = ts.string;
    twab_delByTwitch = NO;
    if (![tweakDefaults boolForKey:TWABKeyKeepDeletedMessages]) return NO;
    NSString *sep = [NSString stringWithFormat:@"%C: %C", (unichar)0x2069, (unichar)0x2068];
    NSRange end = [s rangeOfString:sep];
    if (end.location == NSNotFound) {
        return NO;
    }
    BOOL more;
    NSUInteger n = twab_delNumberIn(s, &more);
    twab_delByName = !n;
    // How many chat lines carry their number, for the log.
    static NSUInteger withNumber, without, loggedWith, loggedWithout;
    static CFAbsoluteTime loggedAt;
    if (n) withNumber++; else without++;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - loggedAt > 15 && (withNumber != loggedWith || without != loggedWithout)) {
        os_log(OS_LOG_DEFAULT, "[TWAB-Deleted] chat lines drawn: %lu with a number, %lu without (last %.0f s)",
               (unsigned long)(withNumber - loggedWith), (unsigned long)(without - loggedWithout), loggedAt ? now - loggedAt : 0);
        loggedWith = withNumber; loggedWithout = without; loggedAt = now;
    }
    BOOL diag = twab_delDiagLeft > 0;
    if (diag) twab_delDiagLeft--;
    @synchronized (twab_delLock()) {
        if (n) {
            if (![twab_delMarked containsIndex:n]) return NO;
            twab_delByTwitch = more;
            twab_delLearn(n, more);
            return YES;
        }
        if (!twab_delByText.count) return NO;
        NSRange open = [s rangeOfString:@"\u2068" options:NSBackwardsSearch range:NSMakeRange(0, end.location)];
        if (open.location == NSNotFound) return NO;
        NSString *name = [s substringWithRange:NSMakeRange(NSMaxRange(open), end.location - NSMaxRange(open))].lowercaseString;
        NSString *body = [s substringFromIndex:NSMaxRange(end)];
        // Your own line, marked by Twitch: crossed out, then "(Deleted by name)".
        NSString *before = nil;
        NSRange paren = [body rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"(\uFF08"]
                                              options:NSBackwardsSearch];
        if (paren.location != NSNotFound && paren.location > 0) {
            NSString *head = [body substringToIndex:paren.location];
            // Twitch's line doesn't go through emotes: a line of only emotes
            // before "(Deleted by name)" counts too.
            BOOL onlyEmotes = YES;
            for (NSUInteger i = 0; i < head.length && onlyEmotes; i++) {
                unichar c = [head characterAtIndex:i];
                onlyEmotes = c == 0xFFFC || c == ' ' || twab_delInvisible(c);
            }
            if (onlyEmotes || [[ts attribute:NSStrikethroughStyleAttributeName atIndex:NSMaxRange(end) effectiveRange:NULL] integerValue])
                before = head;
        }
        BOOL nameHit = NO;
        for (NSArray<NSString *> *e in twab_delByText) {
            if (![name isEqualToString:e[0]] && ![name hasSuffix:[NSString stringWithFormat:@"(%@)", e[0]]]) continue;
            nameHit = YES;
            if (diag) {
                NSUInteger parts = [body componentsSeparatedByString:@"\uFFFC"].count;
                NSMutableString *u = [NSMutableString string];
                for (NSUInteger i = 0; i < MIN(body.length, (NSUInteger)4); i++) [u appendFormat:@"%04X ", [body characterAtIndex:i]];
                os_log(OS_LOG_DEFAULT, "[TWAB-Deleted] check: name matches, line %lu characters (%lu parts, starts %{public}@, struck %d), deleted text %lu characters, same %d / %d",
                       (unsigned long)body.length, (unsigned long)parts, u, before != nil, (unsigned long)e[1].length,
                       twab_delSameText(body, e[1]), before ? twab_delSameText(before, e[1]) : 0);
            }
            // A line of only emotes matches any line from that person with as
            // many emotes: only Twitch's own marked line is taken as deleted.
            if (![e[2] boolValue] && ![twab_delResent containsObject:@[e[0], e[1]]] && twab_delSameText(body, e[1]) == 1) return YES;
            if (before && twab_delSameText(before, e[1])) { twab_delByTwitch = YES; return YES; }
        }
        if (diag && !nameHit) os_log(OS_LOG_DEFAULT, "[TWAB-Deleted] check: line without number, other name");
    }
    return NO;
}

// ─── Drawing (main thread) ──────────────────────────────────────────────────

static char twab_delLayerKey, twab_delFadedKey;
static BOOL twab_delDrawing, twab_delHit, twab_delMineHit;

static char twab_delKeepKey;  // a line marked deleted before you sent its text again
static NSString *twab_delKeepText, *twab_delHitText;
static char twab_delTextKey;  // the marked line's text
void twab_deletedDrawStart(UIView *textView) {
    twab_delDrawing = YES; twab_delHit = NO; twab_delMineHit = NO;
    twab_delHitText = nil;
    twab_delKeepText = textView.superview ? objc_getAssociatedObject(textView.superview, &twab_delKeepKey) : nil;
}

static BOOL twab_delIsMine(NSTextStorage *ts) {
    if (![tweakDefaults boolForKey:TWABKeyHighlightMentions]) return NO;
    NSString *s = ts.string;
    if ([s rangeOfString:[NSString stringWithFormat:@"%C: %C", (unichar)0x2069, (unichar)0x2068]].location == NSNotFound) return NO;
    BOOL more;
    NSUInteger n = twab_delNumberIn(s, &more);
    if (!n) return NO;
    @synchronized (twab_delLock()) { return [twab_delMine containsIndex:n]; }
}

// Deleted Message Style: 0 red, 1 faded and crossed out, 2 red and crossed out.
static BOOL twab_delFadeStyle(void) { return [tweakDefaults integerForKey:TWABKeyDeletedStyle] == 1; }
static BOOL twab_delStrikeStyle(void) { NSInteger st = [tweakDefaults integerForKey:TWABKeyDeletedStyle]; return st == 1 || st == 2; }

// A line through the message's own text, not the name or the emotes (those are
// separate views over the text; they fade with it).
static void twab_delStrike(NSLayoutManager *lm, NSRange glyphs, CGPoint origin) {
    NSTextStorage *ts = lm.textStorage;
    CGContextRef c = UIGraphicsGetCurrentContext();
    NSRange sep = [ts.string rangeOfString:[NSString stringWithFormat:@"%C: %C", (unichar)0x2069, (unichar)0x2068]];
    if (!c || sep.location == NSNotFound) return;
    NSRange body = NSMakeRange(NSMaxRange(sep), ts.length - NSMaxRange(sep));
    NSCharacterSet *ws = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    BOOL (^blank)(unichar) = ^BOOL(unichar ch) {
        return (ch >= 0x2060 && ch <= 0x206F) || [ws characterIsMember:ch];
    };
    CGContextSaveGState(c);
    [lm enumerateLineFragmentsForGlyphRange:glyphs usingBlock:^(CGRect rect, CGRect used, NSTextContainer *tc, NSRange lineGlyphs, BOOL *stop) {
        NSRange chars = NSIntersectionRange([lm characterRangeForGlyphRange:lineGlyphs actualGlyphRange:NULL], body);
        NSUInteger i = chars.location, end = NSMaxRange(chars);
        while (i < end) {
            unichar ch = [ts.string characterAtIndex:i];
            if (ch == 0xFFFC || blank(ch)) { i++; continue; }
            NSUInteger from = i, to = i + 1;  // up to the last letter before an emote or the line's end
            for (; i < end; i++) {
                ch = [ts.string characterAtIndex:i];
                if (ch == 0xFFFC) break;
                if (!blank(ch)) to = i + 1;
            }
            NSRange g = [lm glyphRangeForCharacterRange:NSMakeRange(from, to - from) actualCharacterRange:NULL];
            if (!g.length) continue;
            UIFont *font = [ts attribute:NSFontAttributeName atIndex:from effectiveRange:NULL] ?: [UIFont systemFontOfSize:14];
            UIColor *color = [ts attribute:NSForegroundColorAttributeName atIndex:from effectiveRange:NULL] ?: UIColor.grayColor;
            CGRect box = [lm boundingRectForGlyphRange:g inTextContainer:tc];
            CGFloat y = origin.y + rect.origin.y + [lm locationForGlyphAtIndex:g.location].y - font.xHeight / 2;
            CGContextSetFillColorWithColor(c, color.CGColor);
            CGContextFillRect(c, CGRectMake(origin.x + box.origin.x, y - 0.5, box.size.width, 1));
        }
    }];
    CGContextRestoreGState(c);
}

// From the layout manager, once the text is drawn.
void twab_deletedDrawText(NSLayoutManager *lm, NSRange glyphs, CGPoint origin) {
    TWAB_PERF("deletedDrawText");
    if (!twab_delDrawing || !NSThread.isMainThread) return;
    if (!twab_delHit) twab_delHit = twab_delIsDeleted(lm.textStorage);
    if (!twab_delHit && twab_delKeepText && [twab_delKeepText isEqualToString:lm.textStorage.string]) twab_delHit = YES;
    if (twab_delHit) twab_delHitText = [lm.textStorage.string copy];
    if (!twab_delHit && !twab_delMineHit) twab_delMineHit = twab_delIsMine(lm.textStorage);
    if (twab_delHit && !twab_delByTwitch && twab_delStrikeStyle()) twab_delStrike(lm, glyphs, origin);
}

// The highlight spans the whole row, as wide as the chat. It's put in the
// row's own layer: the views in between are only as wide as the text and clip.
static void twab_delPlace(UIView *para, CALayer *layer) {
    UIView *row = para;
    for (UIView *v = para; v; v = v.superview)
        if ([v.accessibilityIdentifier isEqualToString:@"chat-message-row"]) { row = v; break; }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (layer.superlayer != row.layer) [row.layer insertSublayer:layer atIndex:0];
    layer.frame = row.bounds;
    layer.sublayers.firstObject.frame = CGRectMake(0, 0, 3, layer.bounds.size.height);
    [CATransaction commit];
}

// The long-press menu sets the line's opacity back to full without drawing it
// again: a faded line's layer is watched, and faded again.
@interface TWABFadeGuard : NSObject
@property (nonatomic, weak) UIView *para;
@end
@implementation TWABFadeGuard
- (void)observeValueForKeyPath:(NSString *)path ofObject:(id)layer change:(NSDictionary *)change context:(void *)context {
    UIView *para = self.para;
    if (!para || !NSThread.isMainThread || ((CALayer *)layer).opacity != 1 || !objc_getAssociatedObject(para, &twab_delFadedKey)) return;
    static int logs;
    if (logs < 5) { logs++; os_log(OS_LOG_DEFAULT, "[TWAB-Deleted] a faded line was set back to full: faded again"); }
    para.alpha = 0.5;
}
@end

static void twab_delSetFaded(UIView *para, BOOL faded) {
    static char guardKey;
    BOOL was = objc_getAssociatedObject(para, &twab_delFadedKey) != nil;
    // Twitch sets the view's opacity again when it redraws a deleted line.
    if (was == faded && (!faded || para.alpha == 0.5)) return;
    objc_setAssociatedObject(para, &twab_delFadedKey, faded ? @YES : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    TWABFadeGuard *guard = objc_getAssociatedObject(para.layer, &guardKey);
    if (faded && !guard) {
        guard = [TWABFadeGuard new];
        guard.para = para;
        [para.layer addObserver:guard forKeyPath:@"opacity" options:0 context:NULL];
        objc_setAssociatedObject(para.layer, &guardKey, guard, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (!faded && guard) {
        [para.layer removeObserver:guard forKeyPath:@"opacity"];
        objc_setAssociatedObject(para.layer, &guardKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    para.alpha = faded ? 0.5 : 1;
}

static void twab_delRemoveRed(UIView *para) {
    CALayer *layer = objc_getAssociatedObject(para, &twab_delLayerKey);
    if (!layer) return;
    [layer removeFromSuperlayer];
    objc_setAssociatedObject(para, &twab_delLayerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void twab_deletedClear(UIView *para) {
    objc_setAssociatedObject(para, &twab_delKeepKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    twab_delRemoveRed(para);
    twab_delSetFaded(para, NO);
}

void twab_deletedLayout(UIView *para) {
    TWAB_PERF("deletedLayout");
    CALayer *layer = objc_getAssociatedObject(para, &twab_delLayerKey);
    if (layer) twab_delPlace(para, layer);
}

void twab_deletedDrawEnd(UIView *textView) {
    TWAB_PERF("deletedDrawEnd");
    twab_delDrawing = NO;
    UIView *para = textView.superview;
    if (!para) return;
    // Crossed Out on a line Twitch crossed out already: it's faded too, as
    // Twitch's line doesn't go through emotes.
    // Deleted wins over a reply or mention.
    BOOL deleted = twab_delHit;
    if (!deleted && !twab_delMineHit) { twab_deletedClear(para); return; }
    objc_setAssociatedObject(para, &twab_delTextKey, deleted ? twab_delHitText : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    static int logs;
    if (deleted && logs < 10 && !objc_getAssociatedObject(para, &twab_delLayerKey) && !objc_getAssociatedObject(para, &twab_delFadedKey)) {
        logs++;
        os_log(OS_LOG_DEFAULT, "[TWAB-Deleted] %{public}s a deleted message (found by %{public}s)%{public}s",
               twab_delFadeStyle() ? "faded" : twab_delStrikeStyle() ? "highlighted and crossed out" : "highlighted", twab_delByName ? "name and text" : "number",
               twab_delByTwitch ? ", crossed out by Twitch" : "");
    }
    if (deleted && twab_delFadeStyle()) {
        twab_delRemoveRed(para);
        twab_delSetFaded(para, YES);
        return;
    }
    twab_delSetFaded(para, NO);
    CALayer *layer = objc_getAssociatedObject(para, &twab_delLayerKey);
    static int mineLogs;
    if (!deleted && mineLogs < 10 && !layer) {
        mineLogs++;
        os_log(OS_LOG_DEFAULT, "[TWAB-Mention] highlighted a message for you");
    }
    if (!layer) {
        layer = [CALayer layer];
        layer.zPosition = -1;  // behind the text and the emotes
        [layer addSublayer:[CALayer layer]];  // the bar on the left
        objc_setAssociatedObject(para, &twab_delLayerKey, layer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    UIColor *color = deleted ? [UIColor colorWithRed:0.92 green:0.02 blue:0 alpha:1]
                             : [UIColor colorWithRed:0 green:0.78 blue:0.33 alpha:1];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.backgroundColor = [color colorWithAlphaComponent:deleted ? 0.18 : 0.25].CGColor;
    layer.sublayers.firstObject.backgroundColor = color.CGColor;
    [CATransaction commit];
    twab_delPlace(para, layer);
}

// From the chat send hook (Emotes.x): your message went out.
void twab_deletedOwnSent(NSString *text) {
    if (![tweakDefaults boolForKey:TWABKeyKeepDeletedMessages]) return;
    BOOL logged = NO;
    @synchronized (twab_delLock()) {
        NSString *me = twab_myLogin;
        if (!me.length || !twab_delByText.count) return;
        for (NSArray *e in twab_delByText) {
            if (![e[0] isEqualToString:me] || twab_delSameText(text, e[1]) != 1) continue;
            if (!twab_delResent) twab_delResent = [NSMutableSet set];
            [twab_delResent addObject:@[e[0], e[1]]];
            logged = YES;
        }
    }
    if (!logged) return;
    os_log(OS_LOG_DEFAULT, "[TWAB-Deleted] you sent a deleted message's text again: the lines marked now stay marked, new ones aren't");
    // The lines marked now keep it while on screen (until their view is reused).
    dispatch_async(dispatch_get_main_queue(), ^{
        Class para = NSClassFromString(@"RCTParagraphComponentView");
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:w];
                while (queue.count) {
                    UIView *v = queue.lastObject;
                    [queue removeLastObject];
                    CALayer *red = para && [v isKindOfClass:para] ? objc_getAssociatedObject(v, &twab_delLayerKey) : nil;
                    CGFloat r = 0, g = 0;
                    if (red.backgroundColor) [[UIColor colorWithCGColor:red.backgroundColor] getRed:&r green:&g blue:NULL alpha:NULL];
                    if (para && [v isKindOfClass:para] && (objc_getAssociatedObject(v, &twab_delFadedKey) || r > g))  // not a green mention
                        objc_setAssociatedObject(v, &twab_delKeepKey, objc_getAssociatedObject(v, &twab_delTextKey), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    [queue addObjectsFromArray:v.subviews];
                }
            }
        }
        twab_delRedraw();
    });
}
