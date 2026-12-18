// Issue #38: your own lengths for the three quick picks under TIMEOUT in the
// viewer card (Twitch's are 10 sec, 1 min, 5 min, then Other...).
//
// Twitch builds the three rows from a fixed list ({seconds: 10/60/300}); each
// row's testID ends in "-timeout-<seconds>" and a tap sends
// BanUserFromChatRoom with expiresIn "<seconds>s". So: the rows' labels are
// swapped in the chat text layout hook, a tap on a row is noted here, and the
// request that follows gets your length (Tweak.x twab_fixTimeoutRequest).
// A length typed into Other... is never changed: no row was tapped.

#import <UIKit/UIKit.h>
#import <os/log.h>
#import "SettingsKeys.h"

extern NSUserDefaults *tweakDefaults;

// Slots 0-2: the three rows; 3: the one-tap Timeout button (Mod View and the
// card's quick action, Twitch's DEFAULT_TIMEOUT_SECONDS = 600).
static const NSInteger kTwitchChoices[4] = {10, 60, 300, 600};
static const NSInteger kMaxTimeout = 1209600;  // 2 weeks, Twitch's limit

NSArray<NSNumber *> *twab_timeoutChoices(void) {
    NSArray *saved = [tweakDefaults arrayForKey:TWABKeyTimeoutChoices];
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:4];
    for (int i = 0; i < 4; i++) {
        id v = i < (int)saved.count ? saved[i] : nil;
        NSInteger s = [v isKindOfClass:NSNumber.class] ? [v integerValue] : 0;
        [out addObject:@(s >= 1 && s <= kMaxTimeout ? s : kTwitchChoices[i])];
    }
    return out;
}

void twab_setTimeoutChoice(NSInteger slot, NSInteger seconds) {
    if (slot < 0 || slot > 3 || seconds < 1 || seconds > kMaxTimeout) return;
    NSMutableArray *c = [twab_timeoutChoices() mutableCopy];
    c[slot] = @(seconds);
    [tweakDefaults setObject:c forKey:TWABKeyTimeoutChoices];
}

BOOL twab_timeoutChoicesChanged(void) {
    NSArray *c = twab_timeoutChoices();
    for (int i = 0; i < 4; i++) if ([c[i] integerValue] != kTwitchChoices[i]) return YES;
    return NO;
}

// Same style as Twitch's own rows ("10 sec", "1 min", "6 hr", "2 days"), in
// the app's language: iOS's short duration style matches Twitch's labels.
NSString *twab_timeoutLabel(NSInteger s) {
    static NSDateComponentsFormatter *f;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        f = [NSDateComponentsFormatter new];
        f.unitsStyle = NSDateComponentsFormatterUnitsStyleShort;
        f.allowedUnits = NSCalendarUnitWeekOfMonth | NSCalendarUnitDay | NSCalendarUnitHour |
                         NSCalendarUnitMinute | NSCalendarUnitSecond;
        f.maximumUnitCount = 2;
        NSCalendar *cal = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
        NSString *lang = NSBundle.mainBundle.preferredLocalizations.firstObject ?: NSLocale.preferredLanguages.firstObject;
        if (lang.length) cal.locale = [NSLocale localeWithLocaleIdentifier:lang];
        f.calendar = cal;
    });
    return [f stringFromTimeInterval:(NSTimeInterval)s] ?: [NSString stringWithFormat:@"%lds", (long)s];
}

// "3h", "90m", "2d 6h", "1w", "45" (seconds). -1 if it can't be read.
NSInteger twab_parseTimeout(NSString *text) {
    NSString *t = [[text lowercaseString] stringByReplacingOccurrencesOfString:@" " withString:@""];
    if (!t.length) return -1;
    if ([t rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location == NSNotFound)
        return t.integerValue;
    static NSRegularExpression *re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        re = [NSRegularExpression regularExpressionWithPattern:
              @"([0-9]+)(weeks?|w|days?|d|hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)" options:0 error:nil];
    });
    NSInteger total = 0;
    NSUInteger covered = 0;
    for (NSTextCheckingResult *m in [re matchesInString:t options:0 range:NSMakeRange(0, t.length)]) {
        if (m.range.location != covered) return -1;
        covered = NSMaxRange(m.range);
        NSInteger n = [t substringWithRange:[m rangeAtIndex:1]].integerValue;
        unichar u = [t characterAtIndex:[m rangeAtIndex:2].location];
        total += n * (u == 'w' ? 604800 : u == 'd' ? 86400 : u == 'h' ? 3600 : u == 'm' ? 60 : 1);
    }
    return covered == t.length ? total : -1;
}

#pragma mark - In the viewer card

static NSInteger twab_tappedSlot = -1;
static CFAbsoluteTime twab_tappedAt;

// Twitch's row for `seconds` (10/60/300) -> which of your three it is.
static NSInteger twab_slotForTwitchSeconds(NSInteger seconds) {
    for (int i = 0; i < 4; i++) if (kTwitchChoices[i] == seconds) return i;
    return -1;
}

// From UIWindow sendEvent: a touch began on a view. Walk up to the row.
void twab_timeoutNoteTouch(UIView *view) {
    for (int k = 0; k < 8 && view; k++, view = view.superview) {
        NSString *aid = view.accessibilityIdentifier;
        if (!aid.length) continue;
        if ([aid hasSuffix:@"-timeout-quick"] || [aid isEqualToString:@"chat-message-timeout-action"]) {
            twab_tappedSlot = 3;
            twab_tappedAt = CFAbsoluteTimeGetCurrent();
            return;
        }
        NSRange r = [aid rangeOfString:@"-timeout-" options:NSBackwardsSearch];
        if (r.location == NSNotFound) continue;
        NSString *tail = [aid substringFromIndex:NSMaxRange(r)];
        NSInteger slot = twab_slotForTwitchSeconds(tail.integerValue);
        if (slot < 0 || slot > 2 || ![tail isEqualToString:[@(kTwitchChoices[slot]) stringValue]]) return;
        twab_tappedSlot = slot;
        twab_tappedAt = CFAbsoluteTimeGetCurrent();
        return;
    }
}

// From the BanUserFromChatRoom rewrite: Twitch asked for `seconds`. Returns
// your length when that came from a tap on one of the three rows just now,
// else `seconds` unchanged.
NSInteger twab_timeoutSecondsFor(NSInteger seconds) {
    NSInteger slot = twab_slotForTwitchSeconds(seconds);
    BOOL tapped = slot >= 0 && slot == twab_tappedSlot && CFAbsoluteTimeGetCurrent() - twab_tappedAt < 10;
    twab_tappedSlot = -1;
    if (!tapped) return seconds;
    NSInteger mine = [twab_timeoutChoices()[slot] integerValue];
    if (mine != seconds)
        os_log(OS_LOG_DEFAULT, "[TWAB-Mod] %{public}@ tapped: %ld s -> your %ld s",
               slot == 3 ? @"one-tap Timeout" : [NSString stringWithFormat:@"timeout row %ld", (long)slot + 1], (long)seconds, (long)mine);
    return mine;
}

// From the chat text layout hook: a row's label ("10 sec" in English) -> your
// length's label. Only whole strings equal to one of Twitch's three labels.
NSString *twab_timeoutRelabel(NSString *text) {
    if (text.length > 12 || !twab_timeoutChoicesChanged()) return nil;
    // Twitch's own text for its three rows in each of its languages (from the
    // 32.5 app; a few of its translations say other lengths, like Spanish's
    // "60 s" for 10 sec). Spaces may be no-break spaces (French, German).
    static NSArray<NSSet<NSString *> *> *twitchLabels;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        twitchLabels = @[
            [NSSet setWithArray:@[@"10 sec", @"10 ثوان", @"10 сек", @"10 s", @"10 sek.", @"10 Sek", @"10 δευτ.", @"60 s",
                                  @"10 mp", @"10秒", @"10초", @"10 sek", @"10 seg", @"10 сек.", @"10 วินาที", @"90 sn",
                                  @"10 giây", @"10 秒"]],
            [NSSet setWithArray:@[@"1 min", @"دقيقة واحدة", @"1 минута", @"1 min.", @"1 Min", @"1 λεπ.", @"1 m", @"1 perc",
                                  @"1分", @"1분", @"1 мин.", @"1 นาที", @"1 dk", @"1 хв", @"1 phút", @"1 分钟", @"1 分鐘"]],
            [NSSet setWithArray:@[@"5 min", @"5 دقائق", @"5 мин", @"5 min.", @"5 Min.", @"5 λεπτά", @"5 m", @"5 perc",
                                  @"5分", @"5분", @"5 мин.", @"5 นาที", @"5 dk", @"5 хв", @"5 phút", @"5 分钟", @"5 分鐘"]],
        ];
    });
    NSString *plain = [[text stringByReplacingOccurrencesOfString:@"\u00A0" withString:@" "]
                       stringByReplacingOccurrencesOfString:@"\u202F" withString:@" "];
    NSUInteger i = NSNotFound;
    for (NSUInteger k = 0; k < 3 && i == NSNotFound; k++) if ([twitchLabels[k] containsObject:plain]) i = k;
    if (i == NSNotFound) return nil;
    NSInteger mine = [twab_timeoutChoices()[i] integerValue];
    return mine == kTwitchChoices[i] ? nil : twab_timeoutLabel(mine);
}
