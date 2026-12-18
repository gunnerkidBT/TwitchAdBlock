#import "TWABCompat.h"
#import <UIKit/UIKit.h>
#import <os/log.h>
#import "SettingsKeys.h"

// ─── 7TV name paints ────────────────────────────────────────────────────────
// 7TV users can pick a "paint" (a gradient or picture drawn in their name) and
// a badge. Chat lines don't carry them: each sender's Twitch user id comes from
// the message tags (Emotes.x), 7TV is asked which paint and badge those users
// have (up to 40 per request), and each paint is fetched once by id. A chat
// line laid out after that draws the name with the paint as its text colour.
// Lines laid out before the answer keep Twitch's colour (a first message from
// someone new, usually).

extern NSUserDefaults *tweakDefaults;

static dispatch_queue_t twab_cosQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("twab.cosmetics", DISPATCH_QUEUE_SERIAL); });
    return q;
}

// All below are only touched on twab_cosQueue, except twab_cosByName (read on
// the text-layout thread under its own lock).
static NSMutableDictionary<NSString *, NSString *> *twab_cosUserForName;   // lowercased display name -> user id
static NSMutableDictionary<NSString *, NSDictionary *> *twab_cosUsers;     // user id -> @{paint, badge, t}
static NSMutableDictionary<NSString *, id> *twab_cosPaints;                // paint id -> definition or NSNull (loading/failed)
static NSMutableOrderedSet<NSString *> *twab_cosPending;                   // user ids to ask about
static BOOL twab_cosFlushScheduled;
static NSMutableDictionary<NSString *, id> *twab_cosBadges;                // badge id -> UIImage or NSNull (loading/failed)
static NSMutableDictionary<NSString *, NSDictionary *> *twab_cosByName;    // lowercased name -> @{paint: definition, badge: UIImage}
static BOOL twab_cosAnyBadge;  // a line has been given a badge (the draw hook does nothing until then)
static NSUInteger twab_cosAsked, twab_cosPainted, twab_cosBadged;

BOOL twab_cosmeticsOn(void) {
    return [tweakDefaults boolForKey:TWABKey7TVCosmetics] && [tweakDefaults boolForKey:TWABKeyEmotesEnabled];
}

static NSDictionary *twab_cosPost(NSString *query) {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://7tv.io/v4/gql"]];
    r.HTTPMethod = @"POST";
    r.timeoutInterval = 10;
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    r.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"query": query} options:0 error:nil];
    __block NSDictionary *out = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession dataTaskWithRequest:r completionHandler:^(NSData *d, NSURLResponse *resp, NSError *e) {
        id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
        if ([j isKindOfClass:NSDictionary.class]) out = j;
        dispatch_semaphore_signal(done);
    }] resume];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC));
    return out;
}

// Lines already on screen were drawn before 7TV answered: ask Twitch's text
// views to draw again, which paints the names (twab_cosmeticsAfterDraw).
static void twab_cosRedrawSoon(void) {
    static BOOL scheduled;
    if (scheduled) return;
    scheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        dispatch_async(twab_cosQueue(), ^{ scheduled = NO; });
        Class para = NSClassFromString(@"RCTParagraphComponentView");
        if (!para) return;
        NSUInteger n = 0;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:w];
                while (queue.count) {
                    UIView *v = queue.lastObject;
                    [queue removeLastObject];
                    if (v.hidden) continue;
                    if ([v isKindOfClass:para]) { [v setNeedsDisplay]; n++; continue; }
                    [queue addObjectsFromArray:v.subviews];
                }
            }
        }
        static int logs;
        if (logs++ < 3) os_log(OS_LOG_DEFAULT, "[TWAB-7TV] new paints known: %lu text views drawn again", (unsigned long)n);
    });
}

static void twab_cosPublishNames(void) {
    // Names whose user has a paint that's loaded: what the layout thread reads.
    NSMutableDictionary *ready = [NSMutableDictionary dictionary];
    [twab_cosUserForName enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSString *uid, BOOL *stop) {
        NSDictionary *u = twab_cosUsers[uid];
        id def = u[@"paint"] ? twab_cosPaints[u[@"paint"]] : nil;
        id badge = u[@"badge"] ? twab_cosBadges[u[@"badge"]] : nil;
        NSMutableDictionary *e = [NSMutableDictionary dictionary];
        if ([def isKindOfClass:NSDictionary.class]) e[@"paint"] = def;
        if ([badge isKindOfClass:UIImage.class]) e[@"badge"] = badge;
        if (e.count) ready[name] = e;
    }];
    NSUInteger before;
    @synchronized (NSNull.null) { before = twab_cosByName.count; twab_cosByName = ready; }
    if (ready.count > before) twab_cosRedrawSoon();
}

static void twab_cosFetchBadge(NSString *bid) {
    if (twab_cosBadges[bid]) return;
    twab_cosBadges[bid] = NSNull.null;
    NSDictionary *j = twab_cosPost([NSString stringWithFormat:@"{ badges { badge(id: \"%@\") { id name images { url scale mime } } } }", bid]);
    NSString *url = nil;
    for (NSDictionary *img in j[@"data"][@"badges"][@"badge"][@"images"])
        if ([img[@"scale"] intValue] == 2 && [img[@"mime"] isEqual:@"image/webp"]) url = img[@"url"];
    NSData *d = url ? [NSData dataWithContentsOfURL:[NSURL URLWithString:url]] : nil;
    UIImage *im = d ? [UIImage imageWithData:d scale:2] : nil;
    if (!im) {
        os_log(OS_LOG_DEFAULT, "[TWAB-7TV] badge %{public}@ couldn't be loaded", bid);
        return;
    }
    twab_cosBadges[bid] = im;
}

static void twab_cosFetchPaint(NSString *pid) {
    if (twab_cosPaints[pid]) return;
    twab_cosPaints[pid] = NSNull.null;
    NSString *q = [NSString stringWithFormat:
        @"{ paints { paint(id: \"%@\") { id name data { layers { opacity ty { __typename "
         "... on PaintLayerTypeLinearGradient { angle repeating stops { at color { hex } } } "
         "... on PaintLayerTypeRadialGradient { repeating shape stops { at color { hex } } } "
         "... on PaintLayerTypeImage { images { url mime scale } } "
         "... on PaintLayerTypeSingleColor { color { hex } } } } "
         "shadows { color { hex } offsetX offsetY blur } } } } }", pid];
    NSDictionary *j = twab_cosPost(q);
    id def = j[@"data"][@"paints"][@"paint"];
    if (![def isKindOfClass:NSDictionary.class]) {
        os_log(OS_LOG_DEFAULT, "[TWAB-7TV] paint %{public}@ couldn't be loaded", pid);
        return;
    }
    // An image layer's picture is fetched once here, so drawing never waits.
    NSMutableDictionary *m = [def mutableCopy];
    for (NSDictionary *layer in def[@"data"][@"layers"]) {
        NSDictionary *ty = layer[@"ty"];
        if (![ty[@"__typename"] isEqual:@"PaintLayerTypeImage"]) continue;
        NSString *url = nil;
        for (NSDictionary *img in ty[@"images"])
            if ([img[@"scale"] intValue] == 2 && [img[@"mime"] isEqual:@"image/webp"]) url = img[@"url"];
        NSData *d = url ? [NSData dataWithContentsOfURL:[NSURL URLWithString:url]] : nil;
        UIImage *im = d ? [UIImage imageWithData:d] : nil;
        if (im) m[@"image"] = im;
        break;
    }
    twab_cosPaints[pid] = m;
}

static void twab_cosFlush(void) {
    twab_cosFlushScheduled = NO;
    if (!twab_cosPending.count) return;
    NSArray *batch = [twab_cosPending.array subarrayWithRange:NSMakeRange(0, MIN(40, twab_cosPending.count))];
    [twab_cosPending removeObjectsInArray:batch];
    NSMutableString *q = [NSMutableString stringWithString:@"{ users { "];
    for (NSUInteger i = 0; i < batch.count; i++)
        [q appendFormat:@"u%lu: userByConnection(platform: TWITCH, platformId: \"%@\") { style { activePaintId activeBadgeId } } ",
                        (unsigned long)i, batch[i]];
    [q appendString:@"} }"];
    NSDictionary *users = twab_cosPost(q)[@"data"][@"users"];
    if (![users isKindOfClass:NSDictionary.class]) {
        os_log(OS_LOG_DEFAULT, "[TWAB-7TV] paint lookup failed for %lu chatters", (unsigned long)batch.count);
    } else {
        twab_cosAsked += batch.count;
        for (NSUInteger i = 0; i < batch.count; i++) {
            id u = users[[NSString stringWithFormat:@"u%lu", (unsigned long)i]];
            id style = [u isKindOfClass:NSDictionary.class] ? u[@"style"] : nil;
            id paint = [style isKindOfClass:NSDictionary.class] ? style[@"activePaintId"] : nil;
            id badge = [style isKindOfClass:NSDictionary.class] ? style[@"activeBadgeId"] : nil;
            NSMutableDictionary *e = [@{@"t": @(CFAbsoluteTimeGetCurrent())} mutableCopy];
            if ([paint isKindOfClass:NSString.class]) { e[@"paint"] = paint; twab_cosPainted++; twab_cosFetchPaint(paint); }
            if ([badge isKindOfClass:NSString.class]) { e[@"badge"] = badge; twab_cosBadged++; twab_cosFetchBadge(badge); }
            twab_cosUsers[batch[i]] = e;
        }
        static int logs;
        if (logs++ < 8)
            os_log(OS_LOG_DEFAULT, "[TWAB-7TV] looked up %lu chatters: so far %lu, %lu with a paint, %lu with a badge",
                   (unsigned long)batch.count, (unsigned long)twab_cosAsked, (unsigned long)twab_cosPainted,
                   (unsigned long)twab_cosBadged);
        twab_cosPublishNames();
    }
    if (twab_cosPending.count) {
        twab_cosFlushScheduled = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), twab_cosQueue(), ^{ twab_cosFlush(); });
    }
}

// From each chat message's tags (Emotes.x).
void twab_cosmeticsNoteChatter(NSString *displayName, NSString *userId) {
    if (!displayName.length || !userId.length || !twab_cosmeticsOn()) return;
    NSString *name = displayName.lowercaseString, *uid = [userId copy];
    dispatch_async(twab_cosQueue(), ^{
        if (!twab_cosUsers) {
            twab_cosUserForName = [NSMutableDictionary dictionary];
            twab_cosUsers = [NSMutableDictionary dictionary];
            twab_cosPaints = [NSMutableDictionary dictionary];
            twab_cosBadges = [NSMutableDictionary dictionary];
            twab_cosPending = [NSMutableOrderedSet orderedSet];
        }
        BOOL newName = ![twab_cosUserForName[name] isEqual:uid];
        twab_cosUserForName[name] = uid;
        NSDictionary *known = twab_cosUsers[uid];
        // Asked again after 30 minutes: people change their paint.
        if (!known || CFAbsoluteTimeGetCurrent() - [known[@"t"] doubleValue] > 1800) {
            [twab_cosPending addObject:uid];
            if (!twab_cosFlushScheduled) {
                twab_cosFlushScheduled = YES;
                // A short wait gathers a batch; a busy chat fills one quickly.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), twab_cosQueue(), ^{ twab_cosFlush(); });
            }
        } else if (newName) {
            twab_cosPublishNames();
        }
    });
}

// ─── Drawing ────────────────────────────────────────────────────────────────

static UIColor *twab_cosHex(NSString *hex) {
    if (![hex isKindOfClass:NSString.class] || ![hex hasPrefix:@"#"] || hex.length < 7) return nil;
    unsigned long long v = 0;
    [[NSScanner scannerWithString:[hex substringFromIndex:1]] scanHexLongLong:&v];
    BOOL alpha = hex.length >= 9;
    CGFloat r = ((alpha ? v >> 24 : v >> 16) & 0xFF) / 255.0, g = ((alpha ? v >> 16 : v >> 8) & 0xFF) / 255.0,
            b = ((alpha ? v >> 8 : v) & 0xFF) / 255.0, a = alpha ? (v & 0xFF) / 255.0 : 1;
    return [UIColor colorWithRed:r green:g blue:b alpha:a];
}

// Gradient stops; a repeating gradient's stops are tiled to fill 0...1.
static void twab_cosStops(NSArray *stops, BOOL repeating, NSMutableArray *colors, NSMutableArray<NSNumber *> *locs) {
    NSMutableArray *at = [NSMutableArray array], *cs = [NSMutableArray array];
    for (NSDictionary *s in stops) {
        UIColor *c = twab_cosHex(s[@"color"][@"hex"]);
        if (!c) continue;
        [at addObject:@(fmin(fmax([s[@"at"] doubleValue], 0), 1))];
        [cs addObject:(id)c.CGColor];
    }
    if (!at.count) return;
    double first = [at.firstObject doubleValue], last = [at.lastObject doubleValue], span = last - first;
    if (repeating && span > 0.01 && span < 1) {
        for (double base = first - span * ceil(first / span); base < 1; base += span)
            for (NSUInteger i = 0; i < at.count; i++) {
                double x = base + [at[i] doubleValue] - first;
                if (x < 0 || x > 1) continue;
                [locs addObject:@(x)];
                [colors addObject:cs[i]];
            }
    } else {
        [locs addObjectsFromArray:at];
        [colors addObjectsFromArray:cs];
    }
}

// The paint as a picture covering `name` in a box `size` big, with the name
// starting `x` points in. Text colour patterns start at the text view's own
// origin, not the name's, so the picture covers the badges before it too
// (with nothing drawn there).
static UIImage *twab_cosPaintImage(NSDictionary *def, CGFloat x, CGSize nameSize) {
    NSDictionary *layer = [def[@"data"][@"layers"] firstObject];
    NSDictionary *ty = layer[@"ty"];
    NSString *type = ty[@"__typename"];
    if (!type || nameSize.width < 1 || nameSize.height < 1) return nil;
    CGSize full = CGSizeMake(ceil(x + nameSize.width), ceil(nameSize.height));
    CGRect box = CGRectMake(x, 0, nameSize.width, nameSize.height);
    UIGraphicsImageRendererFormat *f = [UIGraphicsImageRendererFormat preferredFormat];
    f.opaque = NO;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:full format:f] imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef cg = rc.CGContext;
        CGContextSetAlpha(cg, layer[@"opacity"] ? [layer[@"opacity"] doubleValue] : 1);
        CGContextClipToRect(cg, box);
        if ([type isEqual:@"PaintLayerTypeImage"]) {
            UIImage *im = def[@"image"];
            if (!im) return;
            // Like CSS "cover": fill the name's box, keeping the picture's shape.
            CGFloat s = fmax(box.size.width / im.size.width, box.size.height / im.size.height);
            CGSize d = CGSizeMake(im.size.width * s, im.size.height * s);
            [im drawInRect:CGRectMake(CGRectGetMidX(box) - d.width / 2, CGRectGetMidY(box) - d.height / 2, d.width, d.height)];
            return;
        }
        if ([type isEqual:@"PaintLayerTypeSingleColor"]) {
            [twab_cosHex(ty[@"color"][@"hex"]) setFill];
            UIRectFill(box);
            return;
        }
        NSMutableArray *colors = [NSMutableArray array];
        NSMutableArray<NSNumber *> *locs = [NSMutableArray array];
        twab_cosStops(ty[@"stops"], [ty[@"repeating"] boolValue], colors, locs);
        if (colors.count < 2) {
            if (colors.count) { CGContextSetFillColorWithColor(cg, (CGColorRef)colors[0]); CGContextFillRect(cg, box); }
            return;
        }
        CGFloat l[locs.count];
        for (NSUInteger i = 0; i < locs.count; i++) l[i] = locs[i].doubleValue;
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, l);
        CGColorSpaceRelease(space);
        CGGradientDrawingOptions ends = kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation;
        if ([type isEqual:@"PaintLayerTypeLinearGradient"]) {
            // CSS angle: 0deg points up, 90deg right; the line is long enough
            // that the corners get the first and last colours.
            double a = [ty[@"angle"] doubleValue] * M_PI / 180.0;
            CGPoint dir = CGPointMake(sin(a), -cos(a));
            double len = fabs(box.size.width * sin(a)) + fabs(box.size.height * cos(a));
            CGPoint c = CGPointMake(CGRectGetMidX(box), CGRectGetMidY(box));
            CGContextDrawLinearGradient(cg, g, CGPointMake(c.x - dir.x * len / 2, c.y - dir.y * len / 2),
                                        CGPointMake(c.x + dir.x * len / 2, c.y + dir.y * len / 2), ends);
        } else {
            CGPoint c = CGPointMake(CGRectGetMidX(box), CGRectGetMidY(box));
            double r = hypot(box.size.width, box.size.height) / 2;
            CGContextDrawRadialGradient(cg, g, c, 0, c, r, ends);
        }
        CGGradientRelease(g);
    }];
}

// Text-layout hook (Tweak.x): a chat line "<badges> ⁨Name⁩: ⁨message⁩" gets the
// sender's paint as the name's colour.
NSAttributedString *twab_cosmeticsApply(NSAttributedString *s) {
    if (!twab_cosmeticsOn() || s.length < 4) return s;
    NSDictionary *byName;
    @synchronized (NSNull.null) { byName = twab_cosByName; }
    if (!byName.count) return s;
    NSString *str = s.string;
    NSString *sep = [NSString stringWithFormat:@"%C: %C", (unichar)0x2069, (unichar)0x2068];
    NSRange end = [str rangeOfString:sep];
    if (end.location == NSNotFound) return s;
    NSRange open = [str rangeOfString:[NSString stringWithFormat:@"%C", (unichar)0x2068] options:NSBackwardsSearch
                                range:NSMakeRange(0, end.location)];
    if (open.location == NSNotFound) return s;
    NSRange nameRange = NSMakeRange(NSMaxRange(open), end.location - NSMaxRange(open));
    NSString *name = [str substringWithRange:nameRange];
    NSDictionary *cos = byName[name.lowercaseString];
    if (!cos || !nameRange.length) return s;
    NSDictionary *def = cos[@"paint"];
    UIImage *badge = cos[@"badge"];
    NSMutableAttributedString *out = [s mutableCopy];
    UIFont *font = [s attribute:NSFontAttributeName atIndex:nameRange.location effectiveRange:NULL];

    // Badge: room is made before the name (kerning on the character before it,
    // or a first-line indent when the name starts the line) and the picture is
    // drawn there after the text (twab_cosmeticsDrawBadges). Nothing is added
    // to the text: Twitch places its own badges and emotes by their position.
    if (badge && font) {
        CGFloat h = round(font.pointSize * 1.15), w = round(h * badge.size.width / fmax(badge.size.height, 1));
        CGFloat room = w + 4;
        NSUInteger before = open.location;  // the invisible mark that opens the name
        if (before > 0) {
            NSNumber *k = [out attribute:NSKernAttributeName atIndex:before - 1 effectiveRange:NULL];
            [out addAttribute:NSKernAttributeName value:@(k.doubleValue + room) range:NSMakeRange(before - 1, 1)];
        } else {
            NSMutableParagraphStyle *ps = [([out attribute:NSParagraphStyleAttributeName atIndex:0 effectiveRange:NULL]
                                              ?: NSParagraphStyle.defaultParagraphStyle) mutableCopy];
            ps.firstLineHeadIndent += room;
            [out addAttribute:NSParagraphStyleAttributeName value:ps range:NSMakeRange(0, out.length)];
        }
        [out addAttribute:@"TWAB7TVBadge" value:@{@"image": badge, @"w": @(w), @"h": @(h)}
                    range:NSMakeRange(nameRange.location, 1)];
        twab_cosAnyBadge = YES;
        static int blogs;
        if (blogs++ < 3) {
            twab_featureWorked(@"7tv-badge");
            os_log(OS_LOG_DEFAULT, "[TWAB-7TV] badge placed before a name (%.0fx%.0f)", w, h);
        }
    }
    if (!def) return out;

    // Where the name starts and how big it is, laid out like the line.
    NSAttributedString *before = [out attributedSubstringFromRange:NSMakeRange(0, nameRange.location)];
    CGFloat x = before.length ? ceil([before boundingRectWithSize:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX)
                                                          options:NSStringDrawingUsesLineFragmentOrigin context:nil].size.width) : 0;
    CGSize nameSize = [[s attributedSubstringFromRange:nameRange] boundingRectWithSize:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX)
                                                                                options:NSStringDrawingUsesLineFragmentOrigin context:nil].size;
    if (font) nameSize.height = fmax(nameSize.height, font.lineHeight);
    // A little extra on the right: the line's own layout can differ by a point or two.
    UIImage *img = twab_cosPaintImage(def, x, CGSizeMake(ceil(nameSize.width) + 6, ceil(nameSize.height) + 4));
    if (!img) return out;

    [out addAttribute:NSForegroundColorAttributeName value:[UIColor colorWithPatternImage:img] range:nameRange];
    [out addAttribute:@"TWAB7TVPainted" value:@YES range:nameRange];
    NSDictionary *sh = [def[@"data"][@"shadows"] firstObject];
    UIColor *shColor = twab_cosHex(sh[@"color"][@"hex"]);
    if (shColor) {
        NSShadow *shadow = [NSShadow new];
        shadow.shadowColor = shColor;
        shadow.shadowOffset = CGSizeMake([sh[@"offsetX"] doubleValue], [sh[@"offsetY"] doubleValue]);
        shadow.shadowBlurRadius = fmin([sh[@"blur"] doubleValue], 3);
        [out addAttribute:NSShadowAttributeName value:shadow range:nameRange];
    }
    static int logs;
    if (logs++ < 5) {
        twab_featureWorked(@"7tv-paint");
        os_log(OS_LOG_DEFAULT, "[TWAB-7TV] name drawn with the paint \"%{public}@\" (%{public}@)",
               def[@"name"], def[@"data"][@"layers"][0][@"ty"][@"__typename"]);
    }
    return out;
}

// After Twitch draws a text view's glyphs (Tweak.x, NSLayoutManager hook): the
// 7TV badges in the room left before their names.
static BOOL twab_cosOverpainting;

// A name laid out before its paint was known: drawn again on top with the
// paint, only where the name's letters are (a layer with "source in").
static void twab_cosOverpaint(NSLayoutManager *lm, NSRange chars, CGPoint origin, NSTextStorage *ts) {
    NSDictionary *byName;
    @synchronized (NSNull.null) { byName = twab_cosByName; }
    if (!byName.count || !twab_cosmeticsOn()) return;
    NSString *str = ts.string;
    NSString *sep = [NSString stringWithFormat:@"%C: %C", (unichar)0x2069, (unichar)0x2068];
    NSRange end = [str rangeOfString:sep];
    if (end.location == NSNotFound) return;
    NSRange open = [str rangeOfString:[NSString stringWithFormat:@"%C", (unichar)0x2068] options:NSBackwardsSearch
                                range:NSMakeRange(0, end.location)];
    if (open.location == NSNotFound) return;
    NSRange nameRange = NSMakeRange(NSMaxRange(open), end.location - NSMaxRange(open));
    if (!nameRange.length || !NSLocationInRange(nameRange.location, chars)) return;
    if ([ts attribute:@"TWAB7TVPainted" atIndex:nameRange.location effectiveRange:NULL]) return;
    NSDictionary *def = byName[[str substringWithRange:nameRange].lowercaseString][@"paint"];
    if (!def) return;
    NSRange g = [lm glyphRangeForCharacterRange:nameRange actualCharacterRange:NULL];
    NSTextContainer *tc = g.length ? [lm textContainerForGlyphAtIndex:g.location effectiveRange:NULL] : nil;
    CGContextRef c = UIGraphicsGetCurrentContext();
    if (!tc || !c) return;
    CGRect box = CGRectOffset([lm boundingRectForGlyphRange:g inTextContainer:tc], origin.x, origin.y);
    UIImage *img = twab_cosPaintImage(def, 0, CGSizeMake(ceil(box.size.width) + 2, ceil(box.size.height) + 2));
    if (!img) return;
    CGContextSaveGState(c);
    CGContextBeginTransparencyLayerWithRect(c, CGRectInset(box, -2, -2), NULL);
    twab_cosOverpainting = YES;
    [lm drawGlyphsForGlyphRange:g atPoint:origin];
    twab_cosOverpainting = NO;
    CGContextSetBlendMode(c, kCGBlendModeSourceIn);
    [img drawInRect:CGRectMake(box.origin.x, box.origin.y, img.size.width, img.size.height)];
    CGContextEndTransparencyLayer(c);
    CGContextRestoreGState(c);
    static int logs;
    if (logs++ < 3)
        os_log(OS_LOG_DEFAULT, "[TWAB-7TV] name already on screen painted with \"%{public}@\"", def[@"name"]);
}

void twab_cosmeticsAfterDraw(NSLayoutManager *lm, NSRange glyphs, CGPoint origin) {
    if (twab_cosOverpainting) return;
    NSTextStorage *ts = lm.textStorage;
    if (ts.length < 4) return;
    NSRange chars = [lm characterRangeForGlyphRange:glyphs actualGlyphRange:NULL];
    if (NSMaxRange(chars) > ts.length) return;
    twab_cosOverpaint(lm, chars, origin, ts);
    if (!twab_cosAnyBadge) return;
    [ts enumerateAttribute:@"TWAB7TVBadge" inRange:chars options:0 usingBlock:^(NSDictionary *b, NSRange r, BOOL *stop) {
        if (![b isKindOfClass:NSDictionary.class]) return;
        NSRange g = [lm glyphRangeForCharacterRange:NSMakeRange(r.location, 1) actualCharacterRange:NULL];
        if (!g.length) return;
        NSTextContainer *tc = [lm textContainerForGlyphAtIndex:g.location effectiveRange:NULL];
        if (!tc) return;
        CGRect glyph = [lm boundingRectForGlyphRange:g inTextContainer:tc];
        CGRect line = [lm lineFragmentUsedRectForGlyphAtIndex:g.location effectiveRange:NULL];
        CGFloat w = [b[@"w"] doubleValue], h = [b[@"h"] doubleValue];
        CGRect box = CGRectMake(origin.x + glyph.origin.x - w - 3, origin.y + line.origin.y + (line.size.height - h) / 2, w, h);
        [(UIImage *)b[@"image"] drawInRect:box];
    }];
}
