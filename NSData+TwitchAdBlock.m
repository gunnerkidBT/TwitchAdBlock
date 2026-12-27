#import "TWABPerf.h"
#import "TWABCompat.h"
#import "JSONDig.h"
#import "NSData+TwitchAdBlock.h"
#import "SettingsKeys.h"
#import <os/log.h>
#import "ChannelPoints.h"

extern NSUserDefaults *tweakDefaults;

// Known ad-related __typename values, split by how aggressively we can
// strip them. Two semantics:
//
//   arrayAdTypenames — safe to remove from array contexts only (matches
//     the original feedItems.edges filter behavior). Used for things like
//     FeedAd where the typename might also appear inside legitimate
//     objects as a typed metadata field that the renderer expects to
//     exist (e.g., a Stream or Clip with an ad-context field).
//
//   fieldAdTypenames — also safe to remove as dict fields (e.g., the
//     entire `data.offerPromotion` key gets dropped). Used for top-level
//     banner/prompt typenames that renderers handle gracefully when nil.
//     A field-strip subset is more aggressive — only add typenames here
//     that are CONFIRMED as standalone banners, not as nested metadata.
static NSSet *twab_arrayAdTypenames(void) {
    static NSSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithObjects:
            @"FeedAd",                // Following-feed ad cards
            @"OfferPromotion",        // brand offers (McDonalds banner etc.)
            @"PromotionDisplay",      // wrapper around offer promotions
            @"BitsProductPromotion",  // "buy Bits" prompt
            @"HostReadAd",            // streamer-read sponsor ad node
            nil];
    });
    return s;
}

static NSSet *twab_fieldAdTypenames(void) {
    static NSSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // FeedAd intentionally excluded — Live/Clips streams carry
        // FeedAd-typed metadata fields and removing them breaks rendering.
        s = [NSSet setWithObjects:
            @"OfferPromotion",
            @"PromotionDisplay",
            @"BitsProductPromotion",
            nil];
    });
    return s;
}

// Single-pass walk over a GraphQL response that BOTH (a) discovers new
// ad-surface typenames for diagnostics AND (b) strips known ad nodes.
// Replaces the prior two-pass implementation (twab_scanForAdTypenames +
// twab_stripAdNodes) which walked the same tree twice and allocated an
// intermediate `allValues` array per dict. Sets *dirty=YES if any node
// was removed so callers can skip a no-op re-serialize (Apollo cache
// normalization is sensitive to byte-level differences).
static void twab_logStrip(NSString *typename) {
    static int count = 0;
    if (count++ >= 50) return;  // cap so a busy response doesn't flood logs
    twab_featureWorked(@"ad-strip");
    os_log(OS_LOG_DEFAULT, "[TWAB-Strip] removed typename=%{public}@", typename);
}

// Where in the answer the walk is: one link per level, on the stack, so it costs
// nothing until a line is logged. A list adds no link.
typedef struct TWABPath {
    const struct TWABPath *up;
    __unsafe_unretained NSString *key;
} TWABPath;

static NSString *twab_pathString(const TWABPath *path) {
    NSMutableArray *keys = [NSMutableArray array];
    for (; path && keys.count < 12; path = path->up) [keys insertObject:path->key atIndex:0];
    return keys.count ? [keys componentsJoinedByString:@"."] : @"top";
}

static void twab_logSuspect(NSString *typename, NSString *opName, const TWABPath *path, BOOL filtered) {
    static NSMutableSet *seen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ seen = [NSMutableSet set]; });
    NSString *key = [NSString stringWithFormat:@"%@|%@", opName ?: @"?", typename];
    @synchronized (seen) {
        if ([seen containsObject:key] || seen.count >= 150) return;
        [seen addObject:key];
    }
    os_log(OS_LOG_DEFAULT,
        "[TWAB-Ad] suspect typename=%{public}@ op=%{public}@ at=%{public}@ filtered=%d",
        typename, opName ?: @"?", twab_pathString(path), filtered);
}

// Returns YES if the typename is a candidate for ad-surface diagnostic
// logging (contains Ad/Promot/Sponsor/Headliner substring).
static BOOL twab_isSuspectTypename(NSString *typename) {
    return [typename containsString:@"Ad"] ||
           [typename containsString:@"Promot"] ||
           [typename containsString:@"Sponsor"] ||
           [typename containsString:@"Headliner"] ||
           [typename containsString:@"Upsell"] ||
           [typename containsString:@"Recommendation"];
}

// fieldSet applies to the top level only (`data.offerPromotion`). The same types
// are ordinary data deeper down: a sub offer's `promotion` is an OfferPromotion
// and its `promoDisplay` a PromotionDisplay. Native Apollo fails the whole
// response when a requested key is missing, which broke profiles (issue #28).
static void twab_processTree(id obj, NSSet *arraySet, NSSet *fieldSet,
                             NSString *opName, const TWABPath *path, BOOL *dirty) {
    if ([obj isKindOfClass:NSMutableDictionary.class]) {
        NSMutableDictionary *d = obj;
        // Log this dict's own typename if suspect (single pass — was a
        // separate scan walk previously).
        NSString *ownType = d[@"__typename"];
        if ([ownType isKindOfClass:NSString.class] && twab_isSuspectTypename(ownType)) {
            twab_logSuspect(ownType, opName, path, [arraySet containsObject:ownType]);
        }
        NSMutableArray *toRemove = nil;
        for (NSString *key in d) {
            id val = d[key];
            if ([val isKindOfClass:NSDictionary.class]) {
                NSString *t = ((NSDictionary *)val)[@"__typename"];
                if ([t isKindOfClass:NSString.class] && [fieldSet containsObject:t]) {
                    if (!toRemove) toRemove = [NSMutableArray array];
                    [toRemove addObject:key];
                    twab_logStrip(t);
                    continue;  // skip recursion into a doomed subtree
                }
            }
            TWABPath here = {path, key};
            twab_processTree(val, arraySet, nil, opName, &here, dirty);
        }
        if (toRemove.count > 0) {
            *dirty = YES;
            [d removeObjectsForKeys:toRemove];
        }
    } else if ([obj isKindOfClass:NSMutableArray.class]) {
        // For array elements we match two shapes:
        //   - direct ad: element's own __typename is in arraySet
        //   - edge-style ad: element has a `node` subfield whose
        //     __typename is in arraySet (matches the GraphQL
        //     Connection { edges { node } } pattern)
        NSMutableArray *a = obj;
        NSMutableIndexSet *toRemove = nil;
        for (NSUInteger i = 0; i < a.count; i++) {
            id val = a[i];
            BOOL matched = NO;
            if ([val isKindOfClass:NSDictionary.class]) {
                NSDictionary *dval = (NSDictionary *)val;
                NSString *t = dval[@"__typename"];
                if ([t isKindOfClass:NSString.class] && [arraySet containsObject:t]) {
                    twab_logStrip(t);
                    matched = YES;
                } else {
                    id node = dval[@"node"];
                    if ([node isKindOfClass:NSDictionary.class]) {
                        NSString *nt = ((NSDictionary *)node)[@"__typename"];
                        if ([nt isKindOfClass:NSString.class] && [arraySet containsObject:nt]) {
                            twab_logStrip(nt);
                            matched = YES;
                        }
                    }
                }
            }
            if (matched) {
                if (!toRemove) toRemove = [NSMutableIndexSet indexSet];
                [toRemove addIndex:i];
                continue;
            }
            twab_processTree(val, arraySet, nil, opName, path, dirty);
        }
        if (toRemove) {
            *dirty = YES;
            [a removeObjectsAtIndexes:toRemove];
        }
    }
}

// The Evolve "Live" feed stops a preview after `watchBehavior.maxStreamWatchSeconds`
// and shows the EvolveFeedMaxWatchtimeOverlayView (the Watch/Follow blocking
// overlay). Rewriting that value to an effectively-infinite number means the
// countdown bar never depletes within a session, so playback continues (1,000,000
// seconds, see below for why not INT_MAX). Sets *dirty=YES on change.
//
// SCOPED to the Evolve feed only. The Following "Live Now" list shares the SAME
// FeedItemsQuery, and its `feedItems` object also carries watchBehavior — but it
// has no watch limit. Rewriting it there changed every paginated Following page,
// which made Apollo re-render the whole list and snap the user's scroll to the
// top (reported bug). Both feeds request the `isEvolveFeed` flag, so we skip any
// feedItems object where it's explicitly false — leaving the Following response
// byte-identical while still neutralizing the real Evolve feed.
static void twab_neutralizeWatchLimits(id obj, BOOL *dirty) {
    if ([obj isKindOfClass:NSMutableDictionary.class]) {
        NSMutableDictionary *d = obj;
        // A feedItems object: has watchBehavior. Only rewrite it when this isn't
        // explicitly the Following (non-Evolve) feed.
        id wb = d[@"watchBehavior"];
        if ([wb isKindOfClass:NSMutableDictionary.class]) {
            id evolve = d[@"isEvolveFeed"];
            BOOL isFollowingFeed = [evolve isKindOfClass:NSNumber.class] && ![evolve boolValue];
            // 31.x's Live feed is React Native, which turns this into a
            // JavaScript timer in milliseconds. The old INT_MAX seconds
            // overflowed JS's maximum timer delay (2^31-1 ms ≈ 24.8 days) —
            // and an overflowed timer fires immediately, so the "infinite"
            // limit cut streams off instead. 1,000,000 s (≈11.5 days) is
            // 1e9 ms: effectively unlimited, and safe for both native and JS.
            NSNumber *capped = @(1000000);
            for (NSString *key in @[@"maxStreamWatchSeconds", @"maxWatchSeconds"]) {
                id secs = ((NSMutableDictionary *)wb)[key];
                if (isFollowingFeed || ![secs isKindOfClass:NSNumber.class]) continue;
                if ([secs isEqual:capped]) continue;
                ((NSMutableDictionary *)wb)[key] = capped;
                *dirty = YES;
                os_log(OS_LOG_DEFAULT,
                    "[TWAB-Watch] neutralized %{public}@ (was %{public}@)", key, secs);
            }
        }
        for (NSString *key in d) twab_neutralizeWatchLimits(d[key], dirty);
    } else if ([obj isKindOfClass:NSMutableArray.class]) {
        for (id val in (NSMutableArray *)obj) twab_neutralizeWatchLimits(val, dirty);
    }
}

// Hide Stories, data side. The Stories shelf at the top of Home is fed by one
// GraphQL query — StoryPreviewsWithOrder (native Home) or StoryShelfPreviews
// (React Native Home, Twitch 31.x) — both returning storyPreviewsWithOrder.
// Emptying its previews works no matter which Home implementation renders the
// shelf (the native view-removal in Tweak.x can't see a React Native shelf).
// Matched by operation name, NOT by field: RecapsPreviews uses the same
// storyPreviewsWithOrder field for Recaps and must be left alone.
static BOOL twab_isStoryShelfOperation(NSString *opName) {
    return [opName isEqualToString:@"StoryShelfPreviews"] ||
           [opName isEqualToString:@"StoryPreviewsWithOrder"];
}

static void twab_emptyStoryShelf(NSMutableDictionary *data, BOOL *dirty) {
    NSMutableDictionary *shelf = data[@"storyPreviewsWithOrder"];
    if (![shelf isKindOfClass:NSMutableDictionary.class]) return;
    for (NSString *key in [shelf allKeys]) {
        id val = shelf[key];
        if ([val isKindOfClass:NSArray.class] && [(NSArray *)val count]) {
            shelf[key] = [NSMutableArray array];   // previews (and any other lists)
            *dirty = YES;
        } else if ([key isEqualToString:@"creatorSelfPreview"] && val && val != (id)kCFNull) {
            shelf[key] = (id)kCFNull;               // native: your own story bubble
            *dirty = YES;
        } else if ([key isEqualToString:@"hasNextPage"] && [val isEqual:@YES]) {
            shelf[key] = @NO;
            *dirty = YES;
        }
    }
    if (*dirty) os_log(OS_LOG_DEFAULT, "[TWAB-Stories] emptied Stories shelf response");
}

// The stronger lever: StoriesViewAccess / StoriesCreationAccess return the
// account's story eligibilities, which decide whether the Stories shelf (and
// the "add your story" bubble) is shown at all. Emptying them hides the shelf
// even when the React Native Apollo cache still holds old previews — the
// paginated previews list merges, so an empty StoryShelfPreviews alone doesn't
// clear what's cached; these plain arrays overwrite on every fetch.
static BOOL twab_isStoryAccessOperation(NSString *opName) {
    return [opName isEqualToString:@"StoriesViewAccess"] ||
           [opName isEqualToString:@"StoriesCreationAccess"];
}

static void twab_denyStoryAccess(NSMutableDictionary *data, NSString *opName, BOOL *dirty) {
    for (NSString *key in [data allKeys]) {
        NSMutableDictionary *access = data[key];
        if (![access isKindOfClass:NSMutableDictionary.class]) continue;
        NSArray *elig = access[@"eligibilities"];
        if ([elig isKindOfClass:NSArray.class] && elig.count) {
            os_log(OS_LOG_DEFAULT, "[TWAB-Stories] %{public}@: cleared eligibilities %{public}@",
                   opName, [elig componentsJoinedByString:@","]);
            access[@"eligibilities"] = [NSMutableArray array];
            *dirty = YES;
        }
    }
}

// Community highlight GQL operations → setting key mapping.
static NSString *twab_highlightSettingForOp(NSString *opName) {
    if ([opName isEqualToString:@"GetPinnedChat"])
        return TWABKeyHidePinnedMessages;
    // Bonus Round (32.5): a sponsored gift train in the leaderboard's place,
    // loaded from the channel's hypeTrain.promoExecution (issue #39).
    if ([opName isEqualToString:@"GetOngoingHypeTrain"] ||
        [opName isEqualToString:@"BonusRound2026PromoTrain"])
        return TWABKeyHideHypeTrains;
    if ([opName isEqualToString:@"GetActivePrediction"])
        return TWABKeyHidePredictions;
    if ([opName isEqualToString:@"GetViewablePoll"])
        return TWABKeyHidePolls;
    if ([opName isEqualToString:@"GetActiveGoals"] ||
        [opName isEqualToString:@"CommunityChallengeGoals"])
        return TWABKeyHideSubGoal;
    if ([opName isEqualToString:@"ChannelDropsCampaigns"] ||
        [opName isEqualToString:@"DropChannelCampaignsProgress"])
        return TWABKeyHideDrops;
    return nil;
}

// Apollo container types whose cache records are shared across many queries.
// We recurse into these (preserving __typename + id) so Apollo navigates to
// the right record, and null the CONTENT fields (PredictionEvent, HypeTrain,
// Poll, PinnedChatMessages, etc.) which are specific to these operations.
static BOOL twab_isContainerTypename(NSString *typename) {
    return [typename hasPrefix:@"User"] ||
           [typename isEqualToString:@"Channel"] ||
           [typename isEqualToString:@"Community"];
}

static void twab_deepNullify(NSMutableDictionary *dict, BOOL *dirty, int depth) {
    if (depth > 8) return;
    for (NSString *key in dict.allKeys) {
        if ([key isEqualToString:@"__typename"] ||
            [key isEqualToString:@"id"]) continue;
        id val = dict[key];
        if ([val isKindOfClass:NSMutableDictionary.class]) {
            NSMutableDictionary *sub = val;
            NSString *tn = sub[@"__typename"];
            if ([tn isKindOfClass:NSString.class] && twab_isContainerTypename(tn)) {
                twab_deepNullify(sub, dirty, depth + 1);
            } else {
                dict[key] = [NSNull null];
                *dirty = YES;
            }
        } else if ([val isKindOfClass:NSArray.class] && [(NSArray *)val count]) {
            dict[key] = [NSMutableArray array];
            *dirty = YES;
        } else if (val && val != (id)kCFNull &&
                   ![val isKindOfClass:NSString.class] &&
                   ![val isKindOfClass:NSNumber.class]) {
            dict[key] = [NSNull null];
            *dirty = YES;
        }
    }
}

static void twab_nullifyCommunityHighlight(NSMutableDictionary *data, NSString *opName, BOOL *dirty) {
    if (![data isKindOfClass:NSMutableDictionary.class]) return;
    BOOL wasDirty = *dirty;
    // Channel points goals sit in channel.communityPointsSettings, the same
    // cached object the chat box's points button reads. Nulling the whole
    // object hid the points button once this arrived (issue #29), so only
    // the goals list is emptied.
    if ([opName isEqualToString:@"CommunityChallengeGoals"]) {
        NSMutableDictionary *settings = twab_dig(data, @[@"channel", @"communityPointsSettings"]);
        if ([settings isKindOfClass:NSMutableDictionary.class] &&
            [settings[@"goals"] isKindOfClass:NSArray.class] && [settings[@"goals"] count]) {
            settings[@"goals"] = [NSMutableArray array];
            *dirty = YES;
            os_log(OS_LOG_DEFAULT, "[TWAB-Hide] emptied channel points goals");
        }
        return;
    }
    twab_deepNullify(data, dirty, 0);
    if (*dirty && !wasDirty)
        os_log(OS_LOG_DEFAULT, "[TWAB-Hide] nullified %{public}@ community highlight", opName);
}


// Operation name for a response element: Twitch echoes it in
// extensions.operationName; fall back to the matching request op (batched
// requests and responses are index-aligned).
static NSString *twab_responseOperationName(NSDictionary *op, NSURLRequest *request, NSUInteger index) {
    NSString *name = twab_dig(op, @[@"extensions", @"operationName"]);
    if ([name isKindOfClass:NSString.class]) return name;
    if (!request.HTTPBody) return nil;
    id req = [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:0 error:nil];
    NSArray *reqOps = [req isKindOfClass:NSArray.class] ? req : (req ? @[req] : @[]);
    NSDictionary *reqOp = index < reqOps.count ? reqOps[index] : nil;
    name = [reqOp isKindOfClass:NSDictionary.class] ? reqOp[@"operationName"] : nil;
    return [name isKindOfClass:NSString.class] ? name : nil;
}

// Live feed previews get their stream tokens inside the feed query
// (MwebVerticalFeedItemsQuery), not from a token request, so they kept
// platform "ios" and got ads through a proxy full streams didn't (2026-12-13).
// Replace any platform value under the variables, the same as full streams.
static void twab_spoofPlatformVars(id node, NSString *spoof, NSString *path, NSMutableArray *changed, int depth) {
    if (depth > 5 || changed.count > 8) return;
    if (![node isKindOfClass:NSMutableDictionary.class]) return;
    NSMutableDictionary *d = node;
    for (NSString *k in d.allKeys) {
        id v = d[k];
        NSString *here = path.length ? [NSString stringWithFormat:@"%@.%@", path, k] : k;
        if ([v isKindOfClass:NSString.class] && [k.lowercaseString isEqualToString:@"platform"]) {
            [changed addObject:[NSString stringWithFormat:@"%@ (was %@)", here, [v length] <= 12 ? v : @"long"]];
            d[k] = spoof;
        } else if ([v isKindOfClass:NSMutableDictionary.class]) {
            twab_spoofPlatformVars(v, spoof, here, changed, depth + 1);
        }
    }
}

// The player type a token request asks for, wherever it sits in the variables.
static NSString *twab_findPlayerType(id node, int depth) {
    if (depth > 4 || ![node isKindOfClass:NSDictionary.class]) return nil;
    for (NSString *k in (NSDictionary *)node) {
        id v = ((NSDictionary *)node)[k];
        NSString *lk = [k isKindOfClass:NSString.class] ? k.lowercaseString : @"";
        if ([v isKindOfClass:NSString.class] && ([lk isEqualToString:@"playertype"] || [lk isEqualToString:@"player_type"]))
            return v;
        NSString *deeper = twab_findPlayerType(v, depth + 1);
        if (deeper) return deeper;
    }
    return nil;
}

static void twab_applyFeedTokenSpoof(NSMutableDictionary *op) {
    NSString *opName = op[@"operationName"];
    if (![opName isKindOfClass:NSString.class] || !([opName containsString:@"FeedItems"] || [opName containsString:@"FeedPreload"])) return;
    NSMutableDictionary *vars = op[@"variables"];
    NSMutableArray *changed = [NSMutableArray array];
    if ([vars isKindOfClass:NSMutableDictionary.class])
        twab_spoofPlatformVars(vars, [NSUUID UUID].UUIDString, @"", changed, 0);
    static int logged;
    if (logged++ < 10) {
        NSArray *keys = [vars isKindOfClass:NSDictionary.class] ? [vars.allKeys sortedArrayUsingSelector:@selector(compare:)] : @[];
        os_log(OS_LOG_DEFAULT, "[TWAB-Token] %{public}@: %{public}@ (variables: %{public}@)", opName,
               changed.count ? [@"spoofed " stringByAppendingString:[changed componentsJoinedByString:@", "]] : @"no platform variable",
               [keys componentsJoinedByString:@","]);
    }
}

static void twab_applyPlatformSpoof(NSMutableDictionary *op) {
    // Feed preview tokens keep platform "ios": from Twitch 32.5 the feed query
    // honours a spoofed platform, and an unknown one gets web pre-rolls on
    // previews (missmikkaa via Portugal and Belarus, 2026-12-16). Kept for
    // testing; not called.
    (void)twab_applyFeedTokenSpoof;
    NSString *opName = op[@"operationName"];
    NSString *query  = op[@"query"];
    NSString *spoof  = [NSUUID UUID].UUIDString;

    // 31.x's React Native player names its operations StreamAccessTokenQuery /
    // VodAccessTokenQuery / PrefetchPlaybackAccessToken; match by prefix so a
    // hash-only (no query text) request is still caught.
    BOOL isStream = [opName isEqualToString:@"PlaybackAccessToken"] ||
                    [opName isEqualToString:@"PlaybackAccessToken_Template"] ||
                    [opName hasPrefix:@"StreamAccessToken"] ||
                    [opName isEqualToString:@"PrefetchPlaybackAccessToken"] ||
                    [query containsString:@"PlaybackAccessToken"] ||
                    [query containsString:@"StreamAccessToken"];
    BOOL isVod    = [opName hasPrefix:@"VodAccessToken"];
    BOOL isClip   = [opName isEqualToString:@"ClipAccessToken"];

    if (isStream || isVod) {
        NSMutableDictionary *vars = op[@"variables"];
        if (![vars isKindOfClass:NSMutableDictionary.class]) return;
        // Previews (player type "autoplay") keep platform "ios": on Twitch 32.5
        // they fetch their token here too, and a random platform gets them web
        // pre-rolls (missmikkaa preview via Portugal, 2026-12-18), the same as
        // the feed query did on 2026-12-16.
        NSString *playerType = twab_findPlayerType(vars, 0);
        if ([playerType.lowercaseString isEqualToString:@"autoplay"]) {
            static int previewLogs;
            if (previewLogs++ < 5)
                os_log(OS_LOG_DEFAULT, "[TWAB-Token] %{public}@: preview token (autoplay), platform left as is", opName ?: @"?");
            return;
        }
        // 29.x: playerType at top level of variables
        if (vars[@"playerType"])
            vars[@"playerType"] = spoof;
        // Platform wherever it sits: top level (31.x PrefetchPlaybackAccessToken),
        // under params (pre-29.x) or deeper. A full stream's token still said
        // platform=ios via PrefetchPlaybackAccessToken (2026-12-13).
        NSMutableArray *changed = [NSMutableArray array];
        twab_spoofPlatformVars(vars, spoof, @"", changed, 0);
        static int logged;
        if (logged++ < 10)
            os_log(OS_LOG_DEFAULT, "[TWAB-Token] %{public}@: %{public}@ (variables: %{public}@)", opName ?: @"?",
                   changed.count ? [@"spoofed " stringByAppendingString:[changed componentsJoinedByString:@", "]] : @"no platform variable",
                   [[vars.allKeys sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@","]);
    } else if (isClip) {
        NSMutableDictionary *tokenParams = twab_dig(op, @[@"variables", @"tokenParams"]);
        if ([tokenParams isKindOfClass:NSMutableDictionary.class] && tokenParams[@"platform"])
            tokenParams[@"platform"] = spoof;
    }
}

id twab_stripPreloadFeedAds(id result, NSUInteger depth) {
    if (!result || depth > 12) return result;
    if ([result isKindOfClass:NSString.class]) {
        NSString *text = result;
        if (![text containsString:@"FeedAd"]) return result;
        NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
        id json = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
        if (!json) {
            os_log(OS_LOG_DEFAULT, "[TWAB-Strip] preload text has FeedAd but isn't JSON (%lu chars)", (unsigned long)text.length);
            return result;
        }
        id stripped = twab_stripPreloadFeedAds(json, depth + 1);
        NSData *out = [NSJSONSerialization dataWithJSONObject:stripped options:0 error:nil];
        NSString *outText = out ? [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] : nil;
        return outText ?: result;
    }
    if ([result isKindOfClass:NSDictionary.class] || [result isKindOfClass:NSArray.class]) {
        NSData *copy = [NSJSONSerialization isValidJSONObject:result]
            ? [NSJSONSerialization dataWithJSONObject:result options:0 error:nil] : nil;
        id tree = copy ? [NSJSONSerialization JSONObjectWithData:copy options:NSJSONReadingMutableContainers error:nil] : nil;
        if (!tree) return result;
        BOOL dirty = NO;
        twab_processTree(tree, twab_arrayAdTypenames(), [NSSet set], @"feedPreload", NULL, &dirty);
        if ([tree isKindOfClass:NSMutableDictionary.class]) {
            NSMutableDictionary *dict = tree;
            for (NSString *key in dict.allKeys) {
                if ([dict[key] isKindOfClass:NSString.class]) dict[key] = twab_stripPreloadFeedAds(dict[key], depth + 1);
            }
        }
        return tree;
    }
    return result;
}

@implementation NSData (TwitchAdBlock)

- (NSData *)twab_requestDataForRequest:(NSURLRequest *)request {
    TWAB_PERF("requestDataForRequest");
    if (!request) return self;
    if (![request.URL.host isEqualToString:@"gql.twitch.tv"] ||
        ![request.URL.path isEqualToString:@"/gql"])
        return self;

    NSError *error;
    id json = [NSJSONSerialization JSONObjectWithData:self
                                             options:NSJSONReadingMutableContainers
                                               error:&error];
    if (!json || error) return self;
    twab_pointsStashHeaders(request);
    // Handle both single operation (dict) and Apollo-batched operations (array)
    if ([json isKindOfClass:NSMutableDictionary.class]) {
        twab_applyPlatformSpoof(json);
    } else if ([json isKindOfClass:NSMutableArray.class]) {
        for (id op in json)
            if ([op isKindOfClass:NSMutableDictionary.class])
                twab_applyPlatformSpoof(op);
    } else {
        return self;
    }

    NSData *out = [NSJSONSerialization dataWithJSONObject:json options:0 error:&error];
    return (out && !error) ? out : self;
}

// Drop campaigns can reward their top gifters (rewardGroups[].leaderboardConfig,
// "Top 5 gifters unlock a badge!"). The leaderboard strip picks its
// top-supporter campaign from those, so clearing them keeps the strip away
// while the drop card itself stays.
static void twab_clearLeaderboardConfigs(id node, int depth, BOOL *dirty) {
    if (depth > 10) return;
    if ([node isKindOfClass:NSMutableDictionary.class]) {
        NSMutableDictionary *d = node;
        if (d[@"leaderboardConfig"] && d[@"leaderboardConfig"] != (id)kCFNull) {
            d[@"leaderboardConfig"] = [NSNull null];
            *dirty = YES;
        }
        for (id v in d.allValues) twab_clearLeaderboardConfigs(v, depth + 1, dirty);
    } else if ([node isKindOfClass:NSArray.class]) {
        for (id v in (NSArray *)node) twab_clearLeaderboardConfigs(v, depth + 1, dirty);
    }
}

// Hide Leaderboard: answer ChannelLeaderboards as if the streamer had turned all
// leaderboards off, so Twitch drops the strip itself and leaves no gap.
- (NSData *)twab_dataHidingLeaderboardsForRequest:(NSURLRequest *)request {
    // Other settings hold some of these responses too (drops).
    if (![tweakDefaults boolForKey:TWABKeyHideLeaderboard]) return self;
    id json = [NSJSONSerialization JSONObjectWithData:self options:NSJSONReadingMutableContainers error:nil];
    if (!json) return self;
    BOOL dirty = NO;
    NSArray *ops = [json isKindOfClass:NSMutableArray.class] ? json : @[json];
    for (NSUInteger i = 0; i < ops.count; i++) {
        NSMutableDictionary *op = ops[i];
        if (![op isKindOfClass:NSMutableDictionary.class]) continue;
        NSString *opName = twab_responseOperationName(op, request, i);
        // A sub campaign (e.g. "Sub for Norway26") has its own top-supporter
        // board, shown in the same strip (issue #29, studytme). No board = no
        // top supporter, so the strip isn't drawn for it.
        if ([opName isEqualToString:@"CampaignTopSupporters"]) {
            NSDictionary *d = op[@"data"];
            NSDictionary *u = [d isKindOfClass:NSDictionary.class] ? d[@"user"] : nil;
            NSMutableDictionary *ch = [u isKindOfClass:NSDictionary.class] ? u[@"channel"] : nil;
            if ([ch isKindOfClass:NSMutableDictionary.class] && ch[@"campaignLeaderboard"]) {
                ch[@"campaignLeaderboard"] = [NSNull null];
                dirty = YES;
            }
            continue;
        }
        if ([opName isEqualToString:@"DropChannelCampaignsProgress"]) {
            twab_clearLeaderboardConfigs(op[@"data"], 0, &dirty);
            continue;
        }
        if (![opName isEqualToString:@"ChannelLeaderboards"]) continue;
        NSDictionary *data = op[@"data"];
        NSDictionary *user = [data isKindOfClass:NSDictionary.class] ? data[@"user"] : nil;
        if (![user isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *userSettings = user[@"settings"];
        NSMutableDictionary *board = [userSettings isKindOfClass:NSDictionary.class] ? userSettings[@"leaderboard"] : nil;
        if ([board isKindOfClass:NSMutableDictionary.class]) {
            for (NSString *key in @[@"isCheerEnabled", @"isSubGiftEnabled", @"isClipEnabled"]) board[key] = @NO;
            dirty = YES;
        }
        NSDictionary *channel = user[@"channel"];
        NSDictionary *set = [channel isKindOfClass:NSDictionary.class] ? channel[@"leaderboardSet"] : nil;
        if (![set isKindOfClass:NSDictionary.class]) continue;
        for (NSString *kind in @[@"bits", @"subGift", @"clip"]) {
            NSMutableDictionary *entry = set[kind];
            if (![entry isKindOfClass:NSMutableDictionary.class]) continue;
            NSMutableDictionary *items = entry[@"items"];
            if ([items isKindOfClass:NSMutableDictionary.class]) items[@"edges"] = [NSMutableArray array];
            entry[@"myPosition"] = [NSNull null];
            dirty = YES;
        }
    }
    if (!dirty) return self;
    os_log(OS_LOG_DEFAULT, "[TWAB-Hide] leaderboard response edited (%lu bytes)", (unsigned long)self.length);
    NSData *out = [NSJSONSerialization dataWithJSONObject:json options:0 error:nil];
    return out ?: self;
}

// Requests that load the viewer's turboStatus (Twitch 32.2). They share one
// cached user record, so all of them must be edited or a later one (e.g. on
// opening the profile's Videos tab) brings "Try Ad-Free" back.
BOOL twab_isTurboStatusOperation(NSString *opName) {
    return [opName isEqualToString:@"ChannelProfileShell"] ||
           [opName isEqualToString:@"CurrentUser"] ||
           [opName isEqualToString:@"MwebDiscoveryFeedPreloadQuery"];
}

// WORKAROUND, Twitch 32.2/32.3 bell menu (re-check on every Twitch version; see
// check_ipa.py): choosing Off only sets disableNotifications, leaving
// followsSettingState on the old mode, and the menu shows that mode, so Off never
// looks chosen. While notifications are off the mode doesn't apply, so it's shown
// as NEVER (Off). Remove when Twitch's Off sends NEVER itself: then the log line
// below stops appearing.
BOOL twab_isBellOperation(NSString *opName) {
    return [opName isEqualToString:@"ChannelProfileShell"] || [opName isEqualToString:@"FollowUser"];
}

static void twab_fixBellState(id node, NSUInteger depth, BOOL *dirty) {
    if (!node || depth > 30) return;
    if ([node isKindOfClass:NSMutableDictionary.class]) {
        NSMutableDictionary *d = node;
        id state = d[@"followsSettingState"];
        if ([state isKindOfClass:NSString.class] && ![state isEqual:@"NEVER"] && [d[@"isEnabled"] isEqual:@NO]) {
            d[@"followsSettingState"] = @"NEVER";
            *dirty = YES;
            os_log(OS_LOG_DEFAULT, "[TWAB-Bell] notifications off but mode %{public}@: showing Off", state);
        }
        for (id v in d.allValues) twab_fixBellState(v, depth + 1, dirty);
    } else if ([node isKindOfClass:NSArray.class]) {
        for (id v in (NSArray *)node) twab_fixBellState(v, depth + 1, dirty);
    }
}

// Hide "Go Ad-Free": marks every turboStatus in a response as active Turbo.
static void twab_markTurboActive(id node, NSUInteger depth, BOOL *dirty) {
    if (!node || depth > 30) return;
    if ([node isKindOfClass:NSMutableDictionary.class]) {
        NSMutableDictionary *d = node;
        id status = d[@"turboStatus"];
        if ([status isKindOfClass:NSMutableDictionary.class] &&
            ![status[@"hasActiveTurbo"] isEqual:@YES]) {
            status[@"hasActiveTurbo"] = @YES;
            *dirty = YES;
            twab_featureWorked(@"hide-ad-free");
            os_log(OS_LOG_DEFAULT, "[TWAB-AdFree] profile: hid Try Ad-Free");
        }
        for (id v in d.allValues) twab_markTurboActive(v, depth + 1, dirty);
    } else if ([node isKindOfClass:NSArray.class]) {
        for (id v in (NSArray *)node) twab_markTurboActive(v, depth + 1, dirty);
    }
}

- (NSData *)twab_responseDataForRequest:(NSURLRequest *)request {
    TWAB_PERF("responseDataForRequest");
    if (!request) return self;
    if (![request.URL.host isEqualToString:@"gql.twitch.tv"] ||
        ![request.URL.path isEqualToString:@"/gql"])
        return self;

    NSError *error;
    id json = [NSJSONSerialization JSONObjectWithData:self
                                             options:NSJSONReadingMutableContainers
                                               error:&error];
    if (!json || error) return self;

    // Any request Twitch turns down for its integrity check, by operation
    // name (only Twitch's own error text is logged). Found so far: Past
    // Broadcasts "load more" pages; suspected: username change (#35).
    {
        id reqJSON = request.HTTPBody.length ? [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:0 error:nil] : nil;
        NSArray *reqOps = [reqJSON isKindOfClass:NSArray.class] ? reqJSON : (reqJSON ? @[reqJSON] : @[]);
        NSArray *respOps = [json isKindOfClass:NSArray.class] ? json : @[json];
        for (NSUInteger i = 0; i < respOps.count; i++) {
            NSDictionary *op = [respOps[i] isKindOfClass:NSDictionary.class] ? respOps[i] : nil;
            for (id e in [op[@"errors"] isKindOfClass:NSArray.class] ? op[@"errors"] : @[]) {
                NSString *msg = [e isKindOfClass:NSDictionary.class] && [e[@"message"] isKindOfClass:NSString.class] ? e[@"message"] : nil;
                if (![msg.lowercaseString containsString:@"integrity"]) continue;
                NSDictionary *rq = i < reqOps.count && [reqOps[i] isKindOfClass:NSDictionary.class] ? reqOps[i] : nil;
                NSString *name = [rq[@"operationName"] isKindOfClass:NSString.class] ? rq[@"operationName"] : @"?";
                // When there's no name, whatever else says which request it
                // was: the persisted query id, the first field the query
                // asks for, the field Twitch failed on (error path) and the
                // fields it did answer. Never variables.
                NSMutableArray *what = [NSMutableArray array];
                if (!rq) [what addObject:request.HTTPBody.length ? @"body not JSON"
                                       : request.HTTPBodyStream ? @"body streamed" : @"no body"];
                id pq = [rq[@"extensions"] isKindOfClass:NSDictionary.class] ? rq[@"extensions"][@"persistedQuery"] : nil;
                id hash = [pq isKindOfClass:NSDictionary.class] ? pq[@"sha256Hash"] : nil;
                if ([hash isKindOfClass:NSString.class] && [hash length] >= 16)
                    [what addObject:[@"hash " stringByAppendingString:[hash substringToIndex:16]]];
                NSString *q = [rq[@"query"] isKindOfClass:NSString.class] ? rq[@"query"] : nil;
                if (q.length) {
                    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
                        @"^\\s*(query|mutation|subscription)?\\s*(\\w+)?[^{]*\\{\\s*(\\w+)" options:0 error:nil];
                    NSTextCheckingResult *m = [re firstMatchInString:q options:0 range:NSMakeRange(0, q.length)];
                    if (m) {
                        NSRange k = [m rangeAtIndex:1], n = [m rangeAtIndex:2], f = [m rangeAtIndex:3];
                        if (n.location != NSNotFound && [name isEqualToString:@"?"]) name = [q substringWithRange:n];
                        [what addObject:[NSString stringWithFormat:@"%@ %@",
                            k.location != NSNotFound ? [q substringWithRange:k] : @"query", [q substringWithRange:f]]];
                    }
                }
                id path = [e[@"path"] isKindOfClass:NSArray.class] ? e[@"path"] : nil;
                if ([path count]) {
                    NSMutableArray *parts = [NSMutableArray array];
                    for (id p in path) [parts addObject:[p isKindOfClass:NSString.class] ? p : @"#"];
                    [what addObject:[@"at " stringByAppendingString:[parts componentsJoinedByString:@"."]]];
                }
                if ([op[@"data"] isKindOfClass:NSDictionary.class] && [op[@"data"] count])
                    [what addObject:[@"answered " stringByAppendingString:
                        [[[op[@"data"] allKeys] sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@","]]];
                if (respOps.count > 1)
                    [what addObject:[NSString stringWithFormat:@"%lu of %lu in batch", (unsigned long)i + 1, (unsigned long)respOps.count]];
                static int logged;
                if (logged++ < 40)
                    os_log(OS_LOG_DEFAULT, "[TWAB-Integrity] %{public}@ failed: %{public}@ (token %{public}s; %{public}@)", name,
                           msg.length > 120 ? [msg substringToIndex:120] : msg,
                           [request valueForHTTPHeaderField:@"Client-Integrity"].length ? "sent" : "missing",
                           what.count ? [what componentsJoinedByString:@"; "] : @"nothing else known");
            }
        }
    }

    // Issue #35: what Twitch answers a username change. Error codes and
    // messages only (never the name).
    NSData *body = request.HTTPBody;
    if (body.length && [body rangeOfData:[@"ChangeUsername" dataUsingEncoding:NSUTF8StringEncoding]
                                 options:0 range:NSMakeRange(0, body.length)].location != NSNotFound) {
        for (id op in [json isKindOfClass:NSArray.class] ? json : @[json]) {
            if (![op isKindOfClass:NSDictionary.class]) continue;
            NSMutableArray *errs = [NSMutableArray array];
            for (id e in [op[@"errors"] isKindOfClass:NSArray.class] ? op[@"errors"] : @[])
                if ([e isKindOfClass:NSDictionary.class] && [e[@"message"] isKindOfClass:NSString.class]) [errs addObject:e[@"message"]];
            id payload = [op[@"data"] isKindOfClass:NSDictionary.class] ? op[@"data"][@"changeUsername"] : nil;
            id code = [payload isKindOfClass:NSDictionary.class] && [payload[@"error"] isKindOfClass:NSDictionary.class]
                ? payload[@"error"][@"code"] : nil;
            os_log(OS_LOG_DEFAULT, "[TWAB-Account] username change answer: errors=[%{public}@] code=%{public}@ ok=%d",
                   [errs componentsJoinedByString:@"; "], code ?: @"none",
                   errs.count == 0 && !code && [payload isKindOfClass:NSDictionary.class]);
        }
    }

    // Strip ad nodes. Two strip semantics: arraySet matches array elements
    // (including edge-style {node: {...}}) and is the safe-default; fieldSet
    // additionally removes the parent's key when a dict field has a
    // matching typename — used only for confirmed top-level banners.
    // Skip re-serialize if nothing was removed (Apollo cache normalization
    // is sensitive to byte-level differences, which broke Clips).
    NSSet *arraySet = twab_arrayAdTypenames();
    NSSet *fieldSet = twab_fieldAdTypenames();
    // Ad stripping + watch limit ride on the ad-block toggle; Hide Stories is
    // independent of it.
    BOOL adBlock = [tweakDefaults boolForKey:TWABKeyAdBlockEnabled];
    BOOL stripWatchLimit = adBlock && [tweakDefaults boolForKey:TWABKeyDisableWatchLimit];
    BOOL hideStories = [tweakDefaults boolForKey:TWABKeyHideStories];
    BOOL hideAdFree = [tweakDefaults boolForKey:TWABKeyHideAdFreeButton];
    BOOL hideHighlights = [tweakDefaults boolForKey:TWABKeyHideCommunityHighlights];
    BOOL dirty = NO;
    NSArray *ops = [json isKindOfClass:NSMutableArray.class] ? json : @[json];
    for (NSUInteger i = 0; i < ops.count; i++) {
        NSMutableDictionary *op = ops[i];
        if ([op isKindOfClass:NSMutableDictionary.class] && twab_isBellOperation(twab_responseOperationName(op, request, i)))
            twab_fixBellState(op[@"data"], 0, &dirty);
        // How Twitch shows deleted messages to moderators (Keep Deleted Messages).
        if ([op isKindOfClass:NSDictionary.class] &&
            [twab_responseOperationName(op, request, i) isEqualToString:@"ChatUISettings"]) {
            extern BOOL twab_deletedSetting(id data);
            if (twab_deletedSetting(op[@"data"])) dirty = YES;
        }
        // 7TV/BTTV/FFZ emotes in the chat history shown when chat opens.
        if ([op isKindOfClass:NSMutableDictionary.class] &&
            [twab_responseOperationName(op, request, i) isEqualToString:@"ChatHistory"]) {
            extern BOOL twab_injectHistoryEmotes(id data);
            if (twab_injectHistoryEmotes(op[@"data"])) dirty = YES;
            extern BOOL twab_deletedNumberHistory(id data);
            if (twab_deletedNumberHistory(op[@"data"])) dirty = YES;
        }
#ifdef TWAB_FREEZELOG
        if ([op isKindOfClass:NSDictionary.class] &&
            [twab_responseOperationName(op, request, i) isEqualToString:@"DeleteChatMessage"]) {
            extern void twab_freezeNote(NSString *what);
            id data = [op[@"data"] isKindOfClass:NSDictionary.class] ? op[@"data"][@"deleteChatMessage"] : nil;
            twab_freezeNote([NSString stringWithFormat:@"delete answered by Twitch: %@",
                             [data isKindOfClass:NSDictionary.class] ? data[@"responseCode"] : op[@"errors"] ? @"error" : @"?"]);
        }
#endif
        // Issue #33: what the server says to a timeout/ban.
        if ([op isKindOfClass:NSDictionary.class] &&
            [twab_responseOperationName(op, request, i) isEqualToString:@"BanUserFromChatRoom"]) {
            NSData *d = [NSJSONSerialization dataWithJSONObject:@{@"data": op[@"data"] ?: NSNull.null,
                                                                  @"errors": op[@"errors"] ?: NSNull.null}
                                                        options:0 error:nil];
            NSString *str = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"?";
            // Error codes only: the reply names the person timed out.
            NSMutableArray *codes = [NSMutableArray array];
            NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"\"code\":\"([A-Za-z0-9_]+)\""
                                                                                options:0 error:nil];
            for (NSTextCheckingResult *m in [re matchesInString:str options:0 range:NSMakeRange(0, str.length)])
                [codes addObject:[str substringWithRange:[m rangeAtIndex:1]]];
            os_log(OS_LOG_DEFAULT, "[TWAB-Mod] BanUserFromChatRoom reply: %{public}@",
                   codes.count ? [codes componentsJoinedByString:@","] : @"no error code");
        }
    }
    if (!adBlock && !hideStories && !hideAdFree && !hideHighlights) {
        if (!dirty) return self;
        NSData *out = [NSJSONSerialization dataWithJSONObject:json options:0 error:&error];
        return (out && !error) ? out : self;
    }
    for (NSUInteger i = 0; i < ops.count; i++) {
        NSMutableDictionary *op = ops[i];
        if (![op isKindOfClass:NSMutableDictionary.class]) continue;
        NSString *opName = twab_responseOperationName(op, request, i);
        // Profile page (React Native since Twitch 32.2) shows "Try Ad-Free"
        // unless turboStatus.hasActiveTurbo, so the button is never created.
        if (hideAdFree && twab_isTurboStatusOperation(opName))
            twab_markTurboActive(op[@"data"], 0, &dirty);
#ifdef TWAB_TEST_SERVER
        // tools/apptest: no channel may have one today. "show" leaves a made-up
        // campaign in, "hide" lets the code below remove it.
        NSString *testStrip = [tweakDefaults stringForKey:@"TWTestSponsorStrip"];
        if (testStrip.length && [opName isEqualToString:@"ChannelSkins"]) {
            NSMutableDictionary *channel = twab_dig(op, @[@"data", @"channel"]);
            if ([channel isKindOfClass:NSMutableDictionary.class]) {
                NSString *pic = @"https://static-cdn.jtvnw.net/emoticons/v2/25/default/dark/3.0";
                NSDictionary *image = @{@"__typename": @"SponsorshipImageAsset", @"lightModeURL": pic, @"darkModeURL": pic};
                NSDictionary *signals = @{@"__typename": @"SponsorshipSelectionSignals", @"isShownBasedOffUserDsaContext": @NO,
                                          @"isShownBasedOffUserDsaLocation": @NO, @"dsaPastActivity": @NO};
                NSDictionary *made = @{@"__typename": @"Sponsorships", @"channelSkin": @{
                    @"__typename": @"ChannelSkin", @"name": @"test", @"campaign": @"test", @"activationProgression": @"test",
                    @"nextDisableAt": @"2030-01-01T00:00:00Z",
                    @"adsAudiencePolicy": @{@"__typename": @"AdsAudiencePolicy", @"shouldShowToTurbo": @YES, @"shouldShowToChannelSubscriber": @YES},
                    @"activation": @{@"__typename": @"SponsorshipActivation", @"id": @"test", @"version": @1},
                    @"advertiser": @{@"__typename": @"SponsorshipAdvertiser", @"ctaMessage": @"TwitchMods test strip", @"ctaURL": @"https://www.twitch.tv"},
                    @"placements": @[@{@"__typename": @"SponsorshipPlacement", @"location": @"RIBBON", @"assetPosition": @"LEFT",
                                       @"backgroundType": @"SOLID_COLOR", @"colorHexCode": @"#1A237E",
                                       @"iconBackgroundColorHexCode": @"#1A237E", @"imageAsset": image}],
                    @"campaignInstance": @{@"__typename": @"SponsorshipCampaignInstance", @"id": @"test", @"displayRef": @"", @"clickRef": @"",
                        @"advertiser": @{@"__typename": @"Advertiser", @"name": @"Test", @"colorHexCode": @"#1A237E", @"imageAsset": image},
                        @"transparencyInfo": NSNull.null,
                        @"directSponsorshipTransparency": @{@"__typename": @"DirectSponsorshipTransparency", @"selectionSignals": signals}},
                }};
                channel[@"sponsorships"] = [NSJSONSerialization JSONObjectWithData:
                    [NSJSONSerialization dataWithJSONObject:made options:0 error:nil] options:NSJSONReadingMutableContainers error:nil];
                dirty = YES;
                os_log(OS_LOG_DEFAULT, "[TWAB-Test] made-up sponsor strip put in");
            }
        }
#endif
        if (adBlock) twab_processTree(op[@"data"], arraySet, fieldSet, opName, NULL, &dirty);
        // The ad strip between the player and chat ("Ad", a round logo, a line of
        // text; ChannelSkinsRibbon, issue #39). Null is Twitch's "no campaign".
#ifdef TWAB_TEST_SERVER
        if (adBlock && ![testStrip isEqualToString:@"show"] && [opName isEqualToString:@"ChannelSkins"]) {
#else
        if (adBlock && [opName isEqualToString:@"ChannelSkins"]) {
#endif
            NSMutableDictionary *sponsors = twab_dig(op, @[@"data", @"channel", @"sponsorships"]);
            if ([sponsors isKindOfClass:NSMutableDictionary.class] &&
                [sponsors[@"channelSkin"] isKindOfClass:NSDictionary.class]) {
                sponsors[@"channelSkin"] = NSNull.null;
                dirty = YES;
                twab_featureWorked(@"hide-sponsor-strip");
                os_log(OS_LOG_DEFAULT, "[TWAB-Hide] removed the sponsor strip under the player");
            }
        }
        // The sponsor's logo (Marvel Rivals, issue #39): asked for again when
        // the app comes back from the background, after the stream opened clean.
        if (adBlock && [opName isEqualToString:@"SponsorBannerEligibility"]) {
            NSMutableDictionary *e = twab_dig(op, @[@"data", @"sponsorBannerEligibility"]);
            if ([e isKindOfClass:NSMutableDictionary.class] &&
                ([e[@"shouldShowSponsorLogo"] boolValue] || (e[@"sponsor"] && e[@"sponsor"] != (id)kCFNull))) {
                e[@"shouldShowSponsorLogo"] = @NO;
                e[@"sponsor"] = NSNull.null;
                dirty = YES;
                twab_featureWorked(@"hide-sponsor-logo");
                os_log(OS_LOG_DEFAULT, "[TWAB-Hide] removed the sponsor logo");
            }
        }
        if (stripWatchLimit) twab_neutralizeWatchLimits(op[@"data"], &dirty);
        if (hideAdFree && [opName isEqualToString:@"TurboUpsellButton"] &&
            [op[@"data"] isKindOfClass:NSMutableDictionary.class]) {
            op[@"data"] = [NSMutableDictionary dictionary];
            dirty = YES;
        }
        if (hideStories) {
            if ([op[@"data"] isKindOfClass:NSMutableDictionary.class] && twab_isStoryShelfOperation(opName))
                twab_emptyStoryShelf(op[@"data"], &dirty);
            if ([op[@"data"] isKindOfClass:NSMutableDictionary.class] && twab_isStoryAccessOperation(opName))
                twab_denyStoryAccess(op[@"data"], opName, &dirty);
        }
        // Partner Plus goal ("Help me earn points to reach Plus Level 2"),
        // shown in the leaderboard strip: a goal, so it follows Sub Goal.
        // Twitch only draws it when canShowWidget is true.
        if (hideHighlights && [opName isEqualToString:@"PartnerPlusPublic"] &&
            [tweakDefaults boolForKey:TWABKeyHideSubGoal]) {
            NSMutableDictionary *program = twab_dig(op, @[@"data", @"plusStatus", @"partnerPlusProgram"]);
            if ([program isKindOfClass:NSMutableDictionary.class] && [program[@"canShowWidget"] boolValue]) {
                program[@"canShowWidget"] = @NO;
                dirty = YES;
                os_log(OS_LOG_DEFAULT, "[TWAB-Hide] hid Partner Plus goal");
            }
        }
        if (hideHighlights && opName) {
            NSString *settingKey = twab_highlightSettingForOp(opName);
            if (settingKey) {
                if ([tweakDefaults boolForKey:settingKey] && [op[@"data"] isKindOfClass:NSMutableDictionary.class])
                    twab_nullifyCommunityHighlight(op[@"data"], opName, &dirty);
            }
        }
    }
    if (!dirty) return self;
    NSData *out = [NSJSONSerialization dataWithJSONObject:json options:0 error:&error];
    return (out && !error) ? out : self;
}

@end
