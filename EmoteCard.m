#import "TWABCompat.h"
#import <UIKit/UIKit.h>
#import <os/log.h>
#import "EmoteCardLabels.h"
#import "SettingsKeys.h"

// ─── Emote info card ─────────────────────────────────────────────────────────
// Tapping an emote runs the EmoteCard query. Twitch doesn't know the ids given
// to 7TV/BTTV/FFZ emotes, so the card said "Error loading emote data". Those
// are answered here as a GLOBALS emote: that card is just the image, name and
// one label, with no Follow / Subscribe / Report rows. The label is always
// "Twitch Global Emote", so the text hook swaps it for what the emote is.

extern NSUserDefaults *tweakDefaults;
extern NSDictionary *twab_emoteEntry(NSString *fakeId);  // Emotes.x

extern void twab_emoteCardImageRefreshSoon(void);       // EmoteCardImage.m
extern void twab_emoteCardPrefetch(NSString *fakeId, NSDictionary *entry, void (^done)(void));

static NSString *twab_cardId;     // our emote on the card open now; nil = a Twitch emote
static NSString *twab_cardLabel;  // for the card open now; nil = a Twitch emote
static NSObject *twab_cardLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

static NSMutableDictionary<NSString *, NSString *> *twab_cardCredits(void) {
    static NSMutableDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}

// Combined emotes: the zero-width emotes drawn on the emote just tapped
// (Tweak.x notes them as the finger goes down; the tap lands on the base,
// since a zero-width emote has no room of its own). Used if the card that
// opens next is for that base.
static NSDictionary *twab_tapBase;              // entry of the tapped base
static NSString *twab_tapBaseId;
static NSArray<NSString *> *twab_tapOverlays;   // their ids
static CFAbsoluteTime twab_tapTime;
static NSArray<NSString *> *twab_cardOverlays;  // for the card open now

void twab_emoteCardNoteTap(NSString *baseId, NSArray<NSString *> *overlayIds) {
    NSDictionary *base = baseId.length ? twab_emoteEntry(baseId) : nil;
    @synchronized (twab_cardLock()) {
        twab_tapBase = overlayIds.count ? base : nil;
        twab_tapBaseId = twab_tapBase ? [baseId copy] : nil;
        twab_tapOverlays = twab_tapBase ? [overlayIds copy] : nil;
        twab_tapTime = CFAbsoluteTimeGetCurrent();
    }
    // The finger is still down: start the card's images now, so the ones on
    // top don't arrive after the card opens.
    if (base) for (NSString *o in overlayIds) {
        NSDictionary *oe = twab_emoteEntry(o);
        if (oe) twab_emoteCardPrefetch(o, oe, nil);
    }
}

NSArray<NSString *> *twab_emoteCardCurrentOverlays(void) {
    @synchronized (twab_cardLock()) { return twab_cardOverlays; }
}

static BOOL twab_sameEmote(NSDictionary *a, NSDictionary *b) {
    return a && b && [a[@"provider"] isEqual:b[@"provider"]] && [a[@"id"] isEqual:b[@"id"]];
}

// " · with SteerR" for the card open now.
static NSString *twab_overlaySuffix(void) {
    NSArray *ids;
    @synchronized (twab_cardLock()) { ids = twab_cardOverlays; }
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *i in ids) {
        NSString *w = twab_emoteEntry(i)[@"word"];
        if (w.length) [names addObject:w];
    }
    return names.count ? [@" · with " stringByAppendingString:[names componentsJoinedByString:@", "]] : @"";
}

static NSString *twab_labelFor(NSDictionary *entry, NSString *credit) {
    NSString *provider = @{@"7tv": @"7TV", @"bttv": @"BetterTTV", @"ffz": @"FrankerFaceZ"}[entry[@"provider"]] ?: @"Third-party";
    NSString *kind = [entry[@"room"] isEqual:@"__global__"] ? @"global emote" : @"channel emote";
    NSString *label = [NSString stringWithFormat:@"%@ %@", provider, kind];
    if (credit.length) label = [label stringByAppendingFormat:@" · %@", credit];
    return [label stringByAppendingString:twab_overlaySuffix()];
}

static NSString *twab_creditKey(NSDictionary *entry) {
    return [NSString stringWithFormat:@"%@/%@/%@", entry[@"provider"], entry[@"id"], entry[@"word"]];
}

NSString *twab_emoteCardCurrentId(void) {
    @synchronized (twab_cardLock()) { return twab_cardId; }
}

// The emote id an EmoteCard request asks for, and where it is in a batch.
static NSString *twab_cardEmoteId(NSURLRequest *request, NSUInteger *index, BOOL *batched) {
    if (![request.URL.host isEqualToString:@"gql.twitch.tv"] || !request.HTTPBody.length) return nil;
    NSData *needle = [@"EmoteCard" dataUsingEncoding:NSUTF8StringEncoding];
    if ([request.HTTPBody rangeOfData:needle options:0 range:NSMakeRange(0, request.HTTPBody.length)].location == NSNotFound)
        return nil;
    id body = [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:0 error:nil];
    BOOL array = [body isKindOfClass:NSArray.class];
    NSArray *ops = array ? body : body ? @[body] : @[];
    for (NSUInteger i = 0; i < ops.count; i++) {
        NSDictionary *op = ops[i];
        if (![op isKindOfClass:NSDictionary.class] || ![op[@"operationName"] isEqual:@"EmoteCard"]) continue;
        id vars = op[@"variables"];
        id eid = [vars isKindOfClass:NSDictionary.class] ? vars[@"emoteID"] : nil;
        if (![eid isKindOfClass:NSString.class]) return nil;
        if (index) *index = i;
        if (batched) *batched = array;
        return eid;
    }
    return nil;
}

BOOL twab_emoteCardIsOurs(NSURLRequest *request) {
    if (![tweakDefaults boolForKey:TWABKeyEmotesEnabled]) return NO;
    NSString *eid = twab_cardEmoteId(request, NULL, NULL);
    return eid && twab_emoteEntry(eid);
}

BOOL twab_isEmoteCardRequest(NSURLRequest *request) {
    return [tweakDefaults boolForKey:TWABKeyEmotesEnabled] && twab_cardEmoteId(request, NULL, NULL) != nil;
}

// A Twitch emote's own answer. Global emotes belong to user 0, whose follow
// lookup fails when logged in ("service error at emote.owner.self.follower"). The
// emote itself is there, but any error makes the app drop the answer and say
// "Error loading emote data", so the errors are left out.
NSData *twab_emoteCardRepair(NSData *data, NSURLRequest *request) {
    NSUInteger index = 0;
    NSString *eid = twab_cardEmoteId(request, &index, NULL);
    if (!eid || !data.length) return data;
    // 32.3 reads the errors and shows these cards itself.
    static BOOL handled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *v = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        handled = v && [v compare:@"32.3" options:NSNumericSearch] != NSOrderedAscending;
    });
    if (handled) return data;
    id json = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
    id op = json;
    if ([json isKindOfClass:NSArray.class]) op = index < [json count] ? json[index] : nil;
    if (![op isKindOfClass:NSMutableDictionary.class]) return data;
    id d = op[@"data"], errors = op[@"errors"];
    id emote = [d isKindOfClass:NSDictionary.class] ? d[@"emote"] : nil;
    if (![errors isKindOfClass:NSArray.class] || ![errors count]) return data;
    BOOL have = [emote isKindOfClass:NSDictionary.class];
    os_log(OS_LOG_DEFAULT, "[TWAB-EmoteCard] Twitch emote %{public}@ came with errors, %{public}s", eid,
           have ? "kept the emote" : "and no emote");
    if (!have) return data;
    [op removeObjectForKey:@"errors"];
    return [NSJSONSerialization dataWithJSONObject:json options:0 error:nil] ?: data;
}

// As the query goes out: a card reopened from the app's cache draws its label
// straight away, and a Twitch emote's card must keep its own.
void twab_emoteCardOpening(NSURLRequest *request) {
    NSString *eid = twab_cardEmoteId(request, NULL, NULL);
    if (!eid) return;
    NSDictionary *entry = [tweakDefaults boolForKey:TWABKeyEmotesEnabled] ? twab_emoteEntry(eid) : nil;
    static int asked;
    if (asked++ < 20)
        os_log(OS_LOG_DEFAULT, "[TWAB-EmoteCard] card asked for %{public}@ (%{public}s)", eid,
               entry ? "one of ours" : [eid hasPrefix:@"9"] && eid.length == 10 ? "ours by id, but not in the emote list now" : "Twitch's");
    @synchronized (twab_cardLock()) {
        BOOL recent = entry && CFAbsoluteTimeGetCurrent() - twab_tapTime < 3 && twab_tapBase;
        BOOL onBase = recent && twab_sameEmote(entry, twab_tapBase);
        // The tap can land on the zero-width emote drawn on top: show the
        // card for the emote it's on, with it.
        BOOL onOverlay = NO;
        if (recent && !onBase)
            for (NSString *o in twab_tapOverlays) if (twab_sameEmote(entry, twab_emoteEntry(o))) onOverlay = YES;
        twab_cardOverlays = (onBase || onOverlay) ? twab_tapOverlays : nil;
        if (onOverlay) { eid = twab_tapBaseId; entry = twab_tapBase; }
        twab_tapBase = nil;
        twab_tapBaseId = nil;
        twab_tapOverlays = nil;
    }
    if (twab_cardOverlays.count) {
        twab_featureWorked(@"emote-card-combined");
        os_log(OS_LOG_DEFAULT, "[TWAB-EmoteCard] %{public}@ opened%{public}@", entry[@"word"], twab_overlaySuffix());
    }
    @synchronized (twab_cardLock()) {
        twab_cardLabel = entry ? twab_labelFor(entry, twab_cardCredits()[twab_creditKey(entry)]) : nil;
        twab_cardId = entry ? [eid copy] : nil;
    }
    if (entry) twab_emoteCardPrefetch(eid, entry, nil);
    twab_emoteCardImageRefreshSoon();
}

// Who made it, from 7TV / FFZ (BTTV's lookup isn't public). Short wait: the
// card is open and loading.
static void twab_fetchCredit(NSDictionary *entry, void (^done)(NSString *credit)) {
    NSString *provider = entry[@"provider"], *key = twab_creditKey(entry), *known;
    @synchronized (twab_cardLock()) { known = twab_cardCredits()[key]; }
    BOOL seven = [provider isEqual:@"7tv"];
    NSString *eid = [entry[@"id"] stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.alphanumericCharacterSet];
    if (known || !(seven || [provider isEqual:@"ffz"]) || !eid.length) { done(known); return; }
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        cfg.timeoutIntervalForRequest = cfg.timeoutIntervalForResource = 2;
        session = [NSURLSession sessionWithConfiguration:cfg];
    });
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:
        seven ? @"https://7tv.io/v3/emotes/%@" : @"https://api.frankerfacez.com/v1/emote/%@", eid]];
    [[session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *r, NSError *e) {
        id j = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (!seven && [j isKindOfClass:NSDictionary.class]) j = j[@"emote"];
        NSDictionary *emote = [j isKindOfClass:NSDictionary.class] ? j : nil;
        id owner = emote[@"owner"], name = emote[@"name"];
        id by = [owner isKindOfClass:NSDictionary.class] ? owner[@"display_name"] : nil;
        NSString *credit = nil;
        if ([by isKindOfClass:NSString.class] && [by length]) {
            // A channel can rename an emote; say what it really is.
            BOOL renamed = [name isKindOfClass:NSString.class] && [name length] && ![name isEqual:entry[@"word"]];
            credit = renamed ? [NSString stringWithFormat:@"%@ by %@", name, by] : [@"by " stringByAppendingString:by];
            @synchronized (twab_cardLock()) { twab_cardCredits()[key] = credit; }
        }
        done(credit);
    }] resume];
}

void twab_emoteCardFill(NSData *data, NSURLRequest *request, void (^done)(NSData *filled)) {
    NSUInteger index = 0;
    BOOL batched = NO;
    NSString *eid = twab_cardEmoteId(request, &index, &batched);
    NSDictionary *entry = eid ? twab_emoteEntry(eid) : nil;
    if (!entry) { done(data); return; }
    // Opened on a zero-width emote of a combined one: answer with the emote
    // it's on (twab_emoteCardOpening switched the card to it).
    NSString *shownId;
    NSArray *overlays;
    @synchronized (twab_cardLock()) { shownId = twab_cardId; overlays = twab_cardOverlays; }
    NSDictionary *shown = shownId ? twab_emoteEntry(shownId) : nil;
    NSString *queryId = eid;
    if (overlays.count && shown && !twab_sameEmote(shown, entry)) { entry = shown; eid = shownId; }
    twab_fetchCredit(entry, ^(NSString *credit) {
      // The card shows a spinner until this answer, so the image goes first and
      // the card opens with it (the wait is capped).
      twab_emoteCardPrefetch(eid, entry, ^{
        NSString *label = twab_labelFor(entry, credit);
        @synchronized (twab_cardLock()) { twab_cardLabel = label; }
        NSNull *none = NSNull.null;
        NSDictionary *op = @{ @"data": @{ @"emote": @{
            @"__typename": @"Emote", @"id": queryId, @"token": entry[@"word"], @"type": @"GLOBALS",
            @"subscriptionTier": none, @"setID": @"0", @"owner": none, @"subscriptionProduct": none,
            @"subscriptionSummaries": none, @"bitsBadgeTierSummary": none } } };
        id json = op;
        if (batched) {
            json = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
            if (![json isKindOfClass:NSMutableArray.class] || index >= [json count]) { done(data); return; }
            json[index] = op;
        }
        NSData *out = [NSJSONSerialization dataWithJSONObject:json options:0 error:nil];
        twab_featureWorked(@"emote-card");
        os_log(OS_LOG_DEFAULT, "[TWAB-EmoteCard] %{public}@: %{public}@", entry[@"word"], label);
        done(out ?: data);
        twab_emoteCardImageRefreshSoon();
      });
    });
}

// Text hook (measuring and drawing): our card's label instead of "Twitch
// Global Emote", whatever language the app is in.
NSAttributedString *twab_emoteCardLabelText(NSAttributedString *text) {
    if (!text.length || text.length > 48) return text;
    NSString *label;
    @synchronized (twab_cardLock()) { label = twab_cardLabel; }
    if (!label) return text;
    static NSSet *labels;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ labels = [NSSet setWithArray:TWAB_GLOBAL_EMOTE_LABELS]; });
    if (![labels containsObject:text.string]) return text;
    return [[NSAttributedString alloc] initWithString:label attributes:[text attributesAtIndex:0 effectiveRange:NULL]];
}
