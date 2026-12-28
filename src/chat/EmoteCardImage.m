#import <UIKit/UIKit.h>
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>
#import <os/log.h>

// ─── Emote info card: full-size image ────────────────────────────────────────
// The card draws every emote in a 56 pt box. Ours came out small there: chat
// and the card share one URL, so it got chat's 2x image, and wide emotes are
// padded to a square. The card gets its own sharp, unpadded image. Twitch's
// layout stays: same card, same height, same gap. A wide emote only takes the
// free space in the row, with the name and label moved along.

extern NSDictionary *twab_emoteEntry(NSString *fakeId);  // Emotes.x
extern NSString *twab_emoteCardCurrentId(void);          // EmoteCard.m
extern NSAttributedString *twab_emoteCardLabelText(NSAttributedString *text);
extern NSArray<NSString *> *twab_emoteCardCurrentOverlays(void);  // EmoteCard.m

static NSString *const kRawImage = @"TWABRawEmoteImage";
static char kOverlayKey, kKeyKey;
static __weak UIView *twab_cardImageView, *twab_cardCode, *twab_cardType;

// Tweak.x leaves these downloads unpadded.
BOOL twab_isRawEmoteRequest(NSURLRequest *request) {
    return request && [NSURLProtocol propertyForKey:kRawImage inRequest:request] != nil;
}

// Best first; the next is tried when one is missing or too big to animate.
static NSArray<NSString *> *twab_cardImageURLs(NSDictionary *e) {
    NSString *p = e[@"provider"], *i = e[@"id"];
    if ([p isEqual:@"7tv"]) return @[[NSString stringWithFormat:@"https://cdn.7tv.app/emote/%@/4x.webp", i],
                                     [NSString stringWithFormat:@"https://cdn.7tv.app/emote/%@/2x.webp", i]];
    if ([p isEqual:@"bttv"]) return @[[NSString stringWithFormat:@"https://cdn.betterttv.net/emote/%@/3x.webp", i],
                                      [NSString stringWithFormat:@"https://cdn.betterttv.net/emote/%@/2x.webp", i]];
    if ([p isEqual:@"ffz"]) {
        NSString *base = [@"https://cdn.frankerfacez.com/emote/" stringByAppendingString:i];
        if ([e[@"animated"] boolValue])
            return @[[base stringByAppendingString:@"/animated/4.webp"], [base stringByAppendingString:@"/animated/2.webp"]];
        return @[[base stringByAppendingString:@"/4"], [base stringByAppendingString:@"/2"]];
    }
    return @[];
}

// Long animations drop frames to stay under 40 MB; the total time is kept.
static UIImage *twab_decodeEmote(NSData *data) {
    CGImageSourceRef src = data ? CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL) : NULL;
    if (!src) return nil;
    size_t n = CGImageSourceGetCount(src), step = 1;
    NSMutableArray *frames = [NSMutableArray array];
    double total = 0;
    for (size_t k = 0; k < n; k++) {
        @autoreleasepool {
            NSDictionary *p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, k, NULL));
            NSDictionary *w = p[@"{WebP}"] ?: p[(id)kCGImagePropertyGIFDictionary];
            double d = [(w[@"UnclampedDelayTime"] ?: w[@"DelayTime"]) doubleValue];
            total += d > 0.01 ? d : 0.1;
            if (k % step) continue;
            CGImageRef cg = CGImageSourceCreateImageAtIndex(src, k, NULL);
            if (!cg) continue;
            if (k == 0) {
                size_t all = CGImageGetWidth(cg) * CGImageGetHeight(cg) * 4 * n, cap = 40 * 1024 * 1024;
                step = MAX((size_t)1, (all + cap - 1) / cap);
            }
            [frames addObject:[UIImage imageWithCGImage:cg]];
            CGImageRelease(cg);
        }
    }
    CFRelease(src);
    if (!frames.count) return nil;
    return frames.count == 1 ? frames[0] : [UIImage animatedImageWithImages:frames duration:total];
}

static void twab_loadCardImage(NSArray<NSString *> *urls, NSUInteger i, void (^done)(UIImage *)) {
    NSURL *url = i < urls.count ? [NSURL URLWithString:urls[i]] : nil;
    if (!url) { done(nil); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 10;
    [NSURLProtocol setProperty:@YES forKey:kRawImage inRequest:req];
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        BOOL ok = [r isKindOfClass:NSHTTPURLResponse.class] && ((NSHTTPURLResponse *)r).statusCode == 200;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            UIImage *img = ok ? twab_decodeEmote(d) : nil;
            if (!img) os_log(OS_LOG_DEFAULT, "[TWAB-EmoteCard] download failed: status %ld, %lu bytes, %{public}@ %{public}@",
                             (long)([r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0),
                             (unsigned long)d.length, e.localizedDescription ?: @"", urls[i]);
            if (img) done(img); else twab_loadCardImage(urls, i + 1, done);
        });
    }] resume];
}

static NSAttributedString *twab_textOf(UIView *v) {
    id t = [v respondsToSelector:@selector(attributedText)] ? [(id)v attributedText] : nil;
    return [t isKindOfClass:NSAttributedString.class] ? t : nil;
}

static UIView *twab_findView(UIView *v, int depth, BOOL (^test)(UIView *)) {
    if (v.hidden) return nil;
    if (test(v)) return v;
    if (depth <= 0) return nil;
    for (UIView *s in v.subviews.reverseObjectEnumerator) {
        UIView *f = twab_findView(s, depth - 1, test);
        if (f) return f;
    }
    return nil;
}

// Finds the open card by what's on it: the label only our cards swap, then the
// emote's name and the square image beside it. Returns what was missing, or nil.
static NSString *twab_findCard(NSString *word) {
    twab_cardImageView = twab_cardCode = twab_cardType = nil;
    Class para = NSClassFromString(@"RCTParagraphComponentView"), image = NSClassFromString(@"RCTImageComponentView");
    UIView *type = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows.reverseObjectEnumerator) {
            type = twab_findView(w, 80, ^BOOL(UIView *v) {
                if (![v isKindOfClass:para]) return NO;
                NSAttributedString *t = twab_textOf(v);
                return t.length && twab_emoteCardLabelText(t) != t;
            });
            if (type) break;
        }
        if (type) break;
    }
    if (!type) return @"label";
    UIView *code = nil, *img = nil, *root = type;
    for (int k = 0; k < 6 && root.superview && !(code && img); k++) {
        root = root.superview;
        if (!code) code = twab_findView(root, 6, ^BOOL(UIView *v) {
            return v != type && [v isKindOfClass:para] && [twab_textOf(v).string isEqualToString:word];
        });
        if (!code) continue;
        CGRect row = [code convertRect:code.bounds toView:nil];
        row = CGRectUnion(row, [type convertRect:type.bounds toView:nil]);
        img = twab_findView(root, 6, ^BOOL(UIView *v) {
            if (![v isKindOfClass:image]) return NO;
            CGRect r = [v convertRect:v.bounds toView:nil];
            return fabs(r.size.width - r.size.height) < 1 && r.size.width >= 40 && r.size.width <= 80 &&
                   fabs(CGRectGetMidY(r) - CGRectGetMidY(row)) < 24;
        });
    }
    if (!code) return @"name";
    if (!img) return [@"image near " stringByAppendingString:NSStringFromCGRect([code convertRect:code.bounds toView:nil])];
    twab_cardImageView = img;
    twab_cardCode = code;
    twab_cardType = type;
    return nil;
}

// Decoded images by emote id, and whoever is waiting for one still loading.
static NSCache *twab_cardImages(void) {
    static NSCache *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [NSCache new]; c.countLimit = 8; });
    return c;
}

static void twab_cardImage(NSString *eid, NSDictionary *entry, void (^done)(UIImage *img)) {
    static NSMutableDictionary<NSString *, NSMutableArray *> *waiting;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ waiting = [NSMutableDictionary dictionary]; });
    UIImage *hit = nil;
    @synchronized (twab_cardImages()) {
        hit = [twab_cardImages() objectForKey:eid];
        if (!hit) {
            NSMutableArray *list = waiting[eid];
            if (list) { [list addObject:[done copy]]; return; }
            waiting[eid] = [NSMutableArray arrayWithObject:[done copy]];
        }
    }
    if (hit) { done(hit); return; }
    twab_loadCardImage(twab_cardImageURLs(entry), 0, ^(UIImage *img) {
        NSArray *list;
        @synchronized (twab_cardImages()) {
            if (img) [twab_cardImages() setObject:img forKey:eid];
            list = waiting[eid];
            [waiting removeObjectForKey:eid];
        }
        for (void (^w)(UIImage *) in list) w(img);
    });
}

// Starts the image; `done` runs when it's decoded, or after 0.8 s at most.
void twab_emoteCardPrefetch(NSString *eid, NSDictionary *entry, void (^done)(void)) {
    NSObject *lock = [NSObject new];
    __block BOOL ran = !done;
    void (^finish)(void) = ^{
        @synchronized (lock) {
            if (ran) return;
            ran = YES;
        }
        done();
    };
    twab_cardImage(eid, entry, ^(UIImage *img) { finish(); });
    if (done)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), finish);
}

// Back to Twitch's own drawing. Views are recycled, so everything is undone,
// including the shift on the texts (kept weakly: they may be gone already).
static NSHashTable<UIView *> *twab_shifted(void) {
    static NSHashTable *t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [NSHashTable weakObjectsHashTable]; });
    return t;
}

void twab_emoteCardImageReset(UIView *view) {
    UIImageView *overlay = objc_getAssociatedObject(view, &kOverlayKey);
    if (!overlay) return;
    [overlay removeFromSuperview];
    objc_setAssociatedObject(view, &kOverlayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(view, &kKeyKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    for (UIView *s in view.subviews) s.alpha = 1;
    for (UIView *t in twab_shifted().allObjects) t.transform = CGAffineTransformIdentity;
    [twab_shifted() removeAllObjects];
}

// Free width in the card's row right of `code`/`type`'s text. The text views
// hug their text, so this goes by the card: the first ancestor wide enough to be
// it, with the same inset on the far side as the image has on the near one.
static CGFloat twab_cardRoom(UIView *view, UIView *code, UIView *type) {
    UIView *card = nil;
    CGFloat inset = 0;
    for (UIView *a = view.superview; a && a != view.window; a = a.superview) {
        CGRect r = [a convertRect:view.bounds fromView:view];
        if (a.bounds.size.width < 240 || CGRectGetMinX(r) < 1) continue;
        card = a;
        inset = CGRectGetMinX(r);
        break;
    }
    if (!card) return 0;
    CGFloat need = 0;
    // The view still holds Twitch's label; measure the one drawn instead.
    for (NSAttributedString *t in @[twab_textOf(code) ?: [NSAttributedString new],
                                    twab_emoteCardLabelText(twab_textOf(type)) ?: [NSAttributedString new]])
        need = MAX(need, ceil(t.size.width) + 1);
    // Where the text starts without our own shift.
    CGPoint c = [code.superview convertPoint:code.center toView:card];
    return card.bounds.size.width - inset - (c.x - code.bounds.size.width / 2 + need);
}

static void twab_cardLayout(UIView *view, UIImageView *overlay) {
    CGSize box = view.bounds.size, px = overlay.image.size;
    if (!overlay.image || box.height < 10 || px.height <= 0) return;
    CGFloat extra = 0;
    UIView *code = twab_cardCode, *type = twab_cardType;
    BOOL rtl = view.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    if (px.width > px.height * 1.1 && code && type && !rtl)
        extra = floor(MAX(0, MIN(twab_cardRoom(view, code, type), box.height * px.width / px.height - box.width)));
    CGRect f = CGRectMake(0, 0, box.width + extra, box.height);
    if (!CGRectEqualToRect(overlay.frame, f)) overlay.frame = f;
    for (UIView *t in twab_shifted().allObjects) if (t != code && t != type) t.transform = CGAffineTransformIdentity;
    [twab_shifted() removeAllObjects];
    CGAffineTransform shift = CGAffineTransformMakeTranslation(extra, 0);
    for (UIView *t in (code && type ? @[code, type] : @[])) {
        if (!CGAffineTransformEqualToTransform(t.transform, shift)) t.transform = shift;
        [twab_shifted() addObject:t];
    }
    // Combined emotes' zero-width ones: centred on the emote, at its height.
    for (UIView *z in overlay.subviews) if (!CGRectEqualToRect(z.frame, overlay.bounds)) z.frame = overlay.bounds;
    if (overlay.superview != view) [view addSubview:overlay];
    if (extra > 0) view.clipsToBounds = NO;
    for (UIView *s in view.subviews) if (s != overlay && s.alpha != 0) s.alpha = 0;
}

// From the image view's own hooks; only the card found above is touched.
static void twab_cardBeforeDraw(void);
void twab_emoteCardImageUpdate(UIView *view) {
    if (!view) return;
    CGSize vs = view.bounds.size;
    if (view != twab_cardImageView && view.window && vs.width >= 40 && vs.width <= 80 && fabs(vs.width - vs.height) < 1)
        twab_cardBeforeDraw();
    if (view != twab_cardImageView || !view.window) { twab_emoteCardImageReset(view); return; }
    NSString *eid = twab_emoteCardCurrentId();
    NSDictionary *entry = eid ? twab_emoteEntry(eid) : nil;
    // The name on screen must be this emote's: views are reused, and a Twitch
    // emote's card must never get our picture.
    if (!entry || ![twab_textOf(twab_cardCode).string isEqualToString:entry[@"word"]]) {
        twab_emoteCardImageReset(view);
        return;
    }
    NSArray<NSString *> *zw = twab_emoteCardCurrentOverlays();
    NSString *key = zw.count ? [@[eid] arrayByAddingObjectsFromArray:zw].description : eid;
    UIImageView *overlay = objc_getAssociatedObject(view, &kOverlayKey);
    if (overlay && [objc_getAssociatedObject(view, &kKeyKey) isEqual:key]) {
        if (overlay.image) twab_cardLayout(view, overlay);
        return;
    }
    twab_emoteCardImageReset(view);
    overlay = [UIImageView new];
    overlay.contentMode = UIViewContentModeScaleAspectFit;
    overlay.userInteractionEnabled = NO;
    objc_setAssociatedObject(view, &kOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(view, &kKeyKey, key, OBJC_ASSOCIATION_COPY_NONATOMIC);
    __weak UIImageView *weakTop = overlay;
    __weak UIView *weakHost = view;
    for (NSString *z in zw) {
        NSDictionary *ze = twab_emoteEntry(z);
        if (!ze) continue;
        UIImageView *zv = [UIImageView new];
        zv.contentMode = UIViewContentModeScaleAspectFit;
        zv.userInteractionEnabled = NO;
        [overlay addSubview:zv];
        __weak UIImageView *weakZ = zv;
        twab_cardImage(z, ze, ^(UIImage *img) {
            dispatch_async(dispatch_get_main_queue(), ^{
                UIImageView *o = weakTop, *zz = weakZ;
                if (!img || !o || !zz) return;
                zz.image = img;
                if (o.image && weakHost) twab_cardLayout(weakHost, o);
            });
        });
    }
    UIImage *ready = [twab_cardImages() objectForKey:eid];
    if (ready) {
        overlay.image = ready;
        twab_cardLayout(view, overlay);
        return;
    }
    __weak UIView *weakView = view;
    __weak UIImageView *weakOverlay = overlay;
    twab_cardImage(eid, entry, ^(UIImage *img) {
        dispatch_async(dispatch_get_main_queue(), ^{
            UIView *v = weakView;
            UIImageView *o = weakOverlay;
            if (!img || !v || !o || v != twab_cardImageView || objc_getAssociatedObject(v, &kOverlayKey) != o) {
                os_log(OS_LOG_DEFAULT, "[TWAB-EmoteCard] image ready but not drawn (image %d, card %d)", img != nil, v != nil);
                return;
            }
            o.image = img;
            twab_cardLayout(v, o);
        });
    });
}

// A card-sized image just appeared: once this run loop pass has mounted the rest
// of the card, and before Core Animation draws it (its observer is order
// 2000000), put ours in place so the small one is never seen.
static void twab_cardBeforeDraw(void) {
    static BOOL pending;
    if (pending || !twab_emoteCardCurrentId()) return;
    pending = YES;
    CFRunLoopObserverRef o = CFRunLoopObserverCreateWithHandler(NULL, kCFRunLoopBeforeWaiting | kCFRunLoopExit, false,
                                                                1999000, ^(CFRunLoopObserverRef ob, CFRunLoopActivity a) {
        pending = NO;
        NSString *eid = twab_emoteCardCurrentId();
        NSString *word = eid ? twab_emoteEntry(eid)[@"word"] : nil;
        UIView *was = twab_cardImageView;
        if (!word || twab_findCard(word)) return;
        if (was && was != twab_cardImageView) twab_emoteCardImageReset(was);
        twab_emoteCardImageUpdate(twab_cardImageView);
    });
    CFRunLoopAddObserver(CFRunLoopGetMain(), o, kCFRunLoopCommonModes);
    CFRelease(o);
}

// The card's text arrives after its image view does.
void twab_emoteCardImageRefreshSoon(void) {
    for (NSNumber *delay in @[@0.05, @0.25, @0.6, @1.5]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIView *was = twab_cardImageView;
            NSString *eid = twab_emoteCardCurrentId();
            // Drawn already (or drawn and closed since): nothing to look for.
            NSArray *zwNow = twab_emoteCardCurrentOverlays();
            NSString *keyNow = zwNow.count && eid ? [@[eid] arrayByAddingObjectsFromArray:zwNow].description : eid;
            if (was && eid && [objc_getAssociatedObject(was, &kKeyKey) isEqual:keyNow]) {
                twab_emoteCardImageUpdate(was);
                return;
            }
            NSString *word = eid ? twab_emoteEntry(eid)[@"word"] : nil;
            NSString *missing = word ? twab_findCard(word) : nil;
            if (!word) twab_cardImageView = nil;
            UIView *now = twab_cardImageView;
            if (was && was != now) twab_emoteCardImageReset(was);
            if (now) twab_emoteCardImageUpdate(now);
            if (word && missing && delay.doubleValue > 1)
                os_log(OS_LOG_DEFAULT, "[TWAB-EmoteCard] %{public}@: couldn't find the card's %{public}@", word, missing);
        });
    }
}
