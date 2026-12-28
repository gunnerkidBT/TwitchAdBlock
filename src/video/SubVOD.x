#import "TWABPerf.h"
#import "TWABCompat.h"
#import "JSONDig.h"
#import <Foundation/Foundation.h>
#import <os/log.h>
#import <stdatomic.h>
#import <unistd.h>
#import "SettingsKeys.h"

// ─── Sub-only VODs ───────────────────────────────────────────────────────────
// A sub-only VOD's usher playlist (usher.ttvnw.net/vod/{id}.m3u8) returns 403,
// so the player shows an error. The VOD files themselves sit on the CDN with no
// auth; usher only gates the handshake. This reconstructs the master playlist
// straight from the CDN, the way TwitchNoSub and yt-dlp do, and swaps it in when
// usher refuses. The reconstructed master points at absolute CDN media-playlist
// URLs, so the player fetches media playlists and segments directly over HTTPS —
// no proxy, no on-device server. Muted segments are always reachable, so the CDN
// media playlists get -unmuted → -muted applied as they pass back through.

extern NSUserDefaults *tweakDefaults;

// Recover VODs (VodRecovery.x): a recovered id's CDN folder, or nil. Consulted
// before the GQL lookup so unlisted/deleted VODs (no usable GQL metadata) rebuild
// from the folder derived off-platform.
extern NSString *twab_recoveryCdnBase(NSString *streamID);

// Either VOD-rebuild feature is on (sub-only playback and recovery share the
// usher-swap path; only the folder's source differs).
static BOOL twab_vodFeatureOn(void) {
    return [tweakDefaults boolForKey:TWABKeySubOnlyVODs] || [tweakDefaults boolForKey:TWABKeyRecoverVODs];
}

static NSString *const kTwitchWebClientID = @"kimne78kx3ncx6brgo4mv6wki5h1ko";

// Best first. "chunked" is source. audio_only last so it's never auto-picked.
static NSArray<NSString *> *twab_vodQualities(void) {
    return @[@"chunked", @"1080p60", @"720p60", @"720p30", @"480p30", @"360p30", @"160p30", @"audio_only"];
}

typedef struct { NSInteger w, h, bw; } TWABQ;
static TWABQ twab_vodDims(NSString *q) {
    if ([q isEqualToString:@"chunked"])   return (TWABQ){1920, 1080, 8000000};
    if ([q isEqualToString:@"1080p60"])   return (TWABQ){1920, 1080, 6000000};
    if ([q isEqualToString:@"720p60"])    return (TWABQ){1280, 720, 3500000};
    if ([q isEqualToString:@"720p30"])    return (TWABQ){1280, 720, 2500000};
    if ([q isEqualToString:@"480p30"])    return (TWABQ){854, 480, 1400000};
    if ([q isEqualToString:@"360p30"])    return (TWABQ){640, 360, 700000};
    if ([q isEqualToString:@"160p30"])    return (TWABQ){284, 160, 300000};
    return (TWABQ){0, 0, 160000};  // audio_only
}

static double twab_vodFps(NSString *q) {
    return [q hasSuffix:@"p60"] || [q isEqualToString:@"chunked"] ? 60.0 : 30.0;
}

extern NSInteger twab_wantedQuality(void);  // Quality.x, network-aware

// The order to try qualities in for the single rendition, honouring the user's
// Default Quality (and its cellular variant). Source/Twitch-default keeps
// best-first; a capped setting (e.g. 720) puts the highest quality at or below
// the cap first, then source as fallback, audio last.
static NSArray<NSString *> *twab_vodQualitiesPreferred(void) {
    NSInteger wanted = twab_wantedQuality();
    NSArray<NSString *> *all = twab_vodQualities();
    if (wanted <= 0 || wanted >= TWABQualitySource) return all;
    NSMutableArray *atOrBelow = [NSMutableArray array], *above = [NSMutableArray array], *audio = [NSMutableArray array];
    for (NSString *q in all) {
        NSInteger h = twab_vodDims(q).h;
        if (h <= 0) [audio addObject:q];
        else if (h <= wanted) [atOrBelow addObject:q];
        else [above addObject:q];
    }
    NSMutableArray *order = [NSMutableArray arrayWithArray:atOrBelow];
    [order addObjectsFromArray:above];
    [order addObjectsFromArray:audio];
    return order.count ? order : all;
}

// ─── Caches ──────────────────────────────────────────────────────────────────
// Reconstructed masters (5 min) and in-flight reconstructions, keyed by vod id.
static NSObject *twab_vodLock(void) {
    static NSObject *l; static dispatch_once_t o;
    dispatch_once(&o, ^{ l = [NSObject new]; });
    return l;
}
static NSMutableDictionary *twab_vodMasters(void) {   // id -> @{ @"master": NSString, @"at": date }
    static NSMutableDictionary *d; static dispatch_once_t o;
    dispatch_once(&o, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
static NSMutableSet *twab_vodInFlight(void) {
    static NSMutableSet *s; static dispatch_once_t o;
    dispatch_once(&o, ^{ s = [NSMutableSet set]; });
    return s;
}
// Each quality's media playlist, saved during the rebuild (keyed by CDN URL).
// The live refetch sometimes 403s under the player's burst of probes; this is
// the fallback so playback never breaks on a transient refusal.
static NSMutableDictionary<NSString *, NSData *> *twab_vodPlaylistCache(void) {
    static NSMutableDictionary *d; static dispatch_once_t o;
    dispatch_once(&o, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}

static NSString *twab_vodCachedMaster(NSString *vodId) {
    @synchronized (twab_vodLock()) {
        NSDictionary *e = twab_vodMasters()[vodId];
        if (!e) return nil;
        if ([(NSDate *)e[@"at"] timeIntervalSinceNow] < -300) { [twab_vodMasters() removeObjectForKey:vodId]; return nil; }
        return e[@"master"];
    }
}

// Non-blocking: the ready CDN playlist for this VOD, or nil. Never wait on a
// network/delegate thread (blocking dataTaskWithRequest: trips the watchdog).
static NSString *twab_vodCachedPrimary(NSString *vodId) {
    @synchronized (twab_vodLock()) {
        NSDictionary *e = twab_vodMasters()[vodId];
        if (!e || [(NSDate *)e[@"at"] timeIntervalSinceNow] < -300) return nil;
        NSString *p = e[@"primary"];
        return p.length ? p : nil;
    }
}

// ─── CDN fetches: cookie-free, Twitch referer, 8 at a time, one retry on 5xx ──
static NSURLSession *twab_vodSession(void) {
    static NSURLSession *s; static dispatch_once_t o;
    dispatch_once(&o, ^{
        NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;  // no cookies
        cfg.timeoutIntervalForRequest = 6;
        cfg.timeoutIntervalForResource = 6;
        cfg.HTTPShouldSetCookies = NO;
        cfg.HTTPAdditionalHeaders = @{ @"Referer": @"https://www.twitch.tv/", @"Origin": @"https://www.twitch.tv" };
        s = [NSURLSession sessionWithConfiguration:cfg];
    });
    return s;
}

static dispatch_semaphore_t twab_vodGate(void) {
    static dispatch_semaphore_t g; static dispatch_once_t o;
    dispatch_once(&o, ^{ g = dispatch_semaphore_create(8); });
    return g;
}

// Blocking GET (callers already run off the main thread). Returns body on 200,
// nil otherwise. Retries once on a 5xx. *status gets the last HTTP status.
extern NSString *const kTWABUnmuteMark;  // Unmute.x
static NSData *twab_vodGet(NSURL *url, NSInteger *status) {
    __block NSData *out = nil;
    __block NSInteger code = 0;
    // Past TWABUnmuteProtocol: its long retries are for the player. Here a quality
    // that isn't there (Twitch can remove the source copy) used up the whole 6 s,
    // and the player gave up before the next quality was tried.
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    [NSURLProtocol setProperty:@YES forKey:kTWABUnmuteMark inRequest:req];
    for (int attempt = 0; attempt < 3; attempt++) {
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        dispatch_semaphore_wait(twab_vodGate(), DISPATCH_TIME_FOREVER);
        [[twab_vodSession() dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            code = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
            if (code == 200) out = d;
            dispatch_semaphore_signal(done);
        }] resume];
        dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)8 * NSEC_PER_SEC));
        dispatch_semaphore_signal(twab_vodGate());
        // CloudFront 403s these playlist paths under a burst of probes; a short
        // backoff clears it. Retry 403 and 5xx only — not a timeout (code 0,
        // which blocks too long on retry) or a real 4xx.
        if (code != 403 && code < 500) break;
        usleep(250000);
    }
    if (status) *status = code;
    return out;
}

// ─── Reconstruction ──────────────────────────────────────────────────────────
// The GQL `video` query gives broadcastType and seekPreviewsURL; the CDN base
// and the VOD's storage id come from the latter (the folder before /storyboards).
static BOOL twab_vodMetadata(NSString *vodId, NSString **cdnBase, NSString **broadcastType) {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://gql.twitch.tv/gql"]];
    req.HTTPMethod = @"POST";
    [req setValue:kTwitchWebClientID forHTTPHeaderField:@"Client-ID"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    NSString *q = @"query($id: ID!){ video(id:$id){ broadcastType createdAt seekPreviewsURL owner{ login } lengthSeconds } }";
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{ @"query": q, @"variables": @{ @"id": vodId } } options:0 error:nil];

    __block NSData *body = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[twab_vodSession() dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        body = d; dispatch_semaphore_signal(done);
    }] resume];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)8 * NSEC_PER_SEC));

    id j = body ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
    id video = twab_dig(j, @[@"data", @"video"]);
    if (![video isKindOfClass:NSDictionary.class]) {  // deleted / expired / wrong id
        id errors = [j isKindOfClass:NSDictionary.class] ? j[@"errors"] : nil;
        id first = [errors isKindOfClass:NSArray.class] && [errors count] ? errors[0] : nil;
        id msg = [first isKindOfClass:NSDictionary.class] ? first[@"message"] : nil;
        if (!msg) twab_featureWorked(@"sub-only-vods");
        os_log(OS_LOG_DEFAULT, "[TWAB-SubVOD] %{public}@ metadata: %{public}@", vodId,
               !body ? @"no answer in 8 s" : msg ? [NSString stringWithFormat:@"error %@", msg] : @"video is null");
        return NO;
    }
    NSString *seek = video[@"seekPreviewsURL"];
    if (![seek isKindOfClass:NSString.class] || !seek.length) {  // no CDN path (e.g. still processing)
        os_log(OS_LOG_DEFAULT, "[TWAB-SubVOD] %{public}@ metadata: no seekPreviewsURL", vodId);
        return NO;
    }

    NSURL *seekURL = [NSURL URLWithString:seek];
    NSArray<NSString *> *comps = seekURL.pathComponents;  // ["/", <vodSpecialID>, "storyboards", ...]
    NSUInteger sb = [comps indexOfObject:@"storyboards"];
    if (sb == NSNotFound || sb == 0) return NO;
    NSString *special = comps[sb - 1];
    *cdnBase = [NSString stringWithFormat:@"https://%@/%@", seekURL.host, special];
    id bt = video[@"broadcastType"];
    *broadcastType = [bt isKindOfClass:NSString.class] ? [bt uppercaseString] : @"ARCHIVE";
    return YES;
}

// index-dvr.m3u8 for archives/uploads, highlight-{id}.m3u8 for highlights.
static NSString *twab_vodMediaName(NSString *broadcastType, NSString *vodId) {
    if ([broadcastType isEqualToString:@"HIGHLIGHT"]) return [NSString stringWithFormat:@"highlight-%@.m3u8", vodId];
    return @"index-dvr.m3u8";
}

// Builds the synthetic master, or nil if no quality resolved. Validates each
// candidate by fetching its media playlist (200); reads init-0.mp4 for the
// codec (hev1 => H.265, else H.264). Returns the master and logs a summary.
static NSString *twab_vodBuildMaster(NSString *vodId, NSString *cdnBase, NSString *broadcastType, NSString **primaryOut) {
    NSString *media = twab_vodMediaName(broadcastType, vodId);
    NSMutableString *master = [NSMutableString stringWithString:@"#EXTM3U\n#EXT-X-VERSION:4\n"];
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    for (NSString *q in twab_vodQualitiesPreferred()) {
        NSURL *playlistURL = [NSURL URLWithString:[NSString stringWithFormat:@"%@/%@/%@", cdnBase, q, media]];
        NSInteger st = 0;
        NSData *pl = twab_vodGet(playlistURL, &st);
        if (!pl) {
            os_log(OS_LOG_DEFAULT, "[TWAB-SubVOD] %{public}@ %{public}@: %ld", vodId, q, (long)st);
            continue;
        }
        @synchronized (twab_vodLock()) { twab_vodPlaylistCache()[playlistURL.absoluteString] = pl; }
        // First quality that resolves (best-first) is the single-rendition
        // fallback the usher wrapper is pointed at.
        if (primaryOut && !*primaryOut && ![q isEqualToString:@"audio_only"]) *primaryOut = playlistURL.absoluteString;
        // Codec: .mp4 segments may be H.265; .ts are H.264. Check init-0.mp4.
        NSString *codecs = @"avc1.4D401F,mp4a.40.2";
        NSData *init = twab_vodGet([NSURL URLWithString:[NSString stringWithFormat:@"%@/%@/init-0.mp4", cdnBase, q]], NULL);
        if (init.length) {
            NSData *hev1 = [@"hev1" dataUsingEncoding:NSASCIIStringEncoding];
            if ([init rangeOfData:hev1 options:0 range:NSMakeRange(0, MIN(init.length, (NSUInteger)4096))].location != NSNotFound)
                codecs = @"hvc1.1.6.L120.90,mp4a.40.2";
        }
        TWABQ dim = twab_vodDims(q);
        BOOL audioOnly = [q isEqualToString:@"audio_only"];
        if (audioOnly) {
            [master appendFormat:@"#EXT-X-STREAM-INF:BANDWIDTH=%ld,CODECS=\"mp4a.40.2\",NAME=\"audio_only\"\n%@\n",
                                 (long)dim.bw, playlistURL.absoluteString];
        } else {
            [master appendFormat:@"#EXT-X-STREAM-INF:BANDWIDTH=%ld,CODECS=\"%@\",RESOLUTION=%ldx%ld,FRAME-RATE=%.0f,VIDEO=\"%@\",NAME=\"%@\"\n%@\n",
                                 (long)dim.bw, codecs, (long)dim.w, (long)dim.h, twab_vodFps(q), q, q, playlistURL.absoluteString];
        }
        [found addObject:q];
        // One rendition only. Each extra variant the player fetches is another
        // source manifest, and those extra fetches trip the CDN's anti-ripping
        // throttle (403s that fail the load). Best-first, so this is the highest
        // quality that resolved. A quality menu is impossible here: any
        // multi-manifest fetch, however gently paced, triggers the throttle.
        break;
    }
    os_log(OS_LOG_DEFAULT, "[TWAB-SubVOD] %{public}@ (%{public}@): %{public}@", vodId, broadcastType,
           found.count ? [found componentsJoinedByString:@","] : @"no qualities resolved on CDN");
    return found.count ? master : nil;
}

static void twab_vodReconstruct(NSString *vodId) {
    @synchronized (twab_vodLock()) {
        if (twab_vodCachedMaster(vodId) || [twab_vodInFlight() containsObject:vodId]) return;
        [twab_vodInFlight() addObject:vodId];
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *cdnBase = twab_recoveryCdnBase(vodId), *broadcastType = @"ARCHIVE", *master = nil, *primary = nil;
        if (cdnBase || twab_vodMetadata(vodId, &cdnBase, &broadcastType))
            master = twab_vodBuildMaster(vodId, cdnBase, broadcastType, &primary);
        else
            os_log(OS_LOG_DEFAULT, "[TWAB-SubVOD] %{public}@: no metadata (deleted, expired, or region-blocked)", vodId);
        @synchronized (twab_vodLock()) {
            if (master) twab_vodMasters()[vodId] = @{ @"master": master, @"primary": primary ?: @"", @"at": [NSDate date] };
            [twab_vodInFlight() removeObject:vodId];
        }
    });
}

// ─── Public hooks (called from Emotes.x / Tweak.x) ───────────────────────────
// The vod id in a usher master URL, or nil if it isn't one.
static NSString *twab_usherVodId(NSURLRequest *request) {
    NSURL *url = request.URL;
    if (![url.host isEqualToString:@"usher.ttvnw.net"]) return nil;
    NSString *path = url.path;  // /vod/{id}.m3u8 or /vod/v2/{id}.m3u8
    if (![path hasPrefix:@"/vod/"] || ![path hasSuffix:@".m3u8"]) return nil;
    NSString *id_ = path.lastPathComponent.stringByDeletingPathExtension;
    return id_.integerValue > 0 ? id_ : nil;
}

// As the player asks usher for a VOD, start rebuilding in the background so the
// reconstruction is ready if usher refuses.
void twab_subVodPrefetch(NSURLRequest *request) {
    TWAB_PERF("subVodPrefetch");
    if (![tweakDefaults boolForKey:TWABKeySubOnlyVODs]) return;
    NSString *vodId = twab_usherVodId(request);
    if (vodId) twab_vodReconstruct(vodId);
}

// A usher VOD master response. If it's a real playlist, pass it through; if usher
// refused (not an #EXTM3U body) and a reconstruction is ready, swap it in.
NSData *twab_subVodRewriteResponse(NSData *data, NSURLRequest *request) {
    if (![tweakDefaults boolForKey:TWABKeySubOnlyVODs]) return data;
    NSString *vodId = twab_usherVodId(request);
    if (!vodId) return data;
    BOOL realMaster = data.length >= 7 &&
        [[data subdataWithRange:NSMakeRange(0, 7)] isEqualToData:[@"#EXTM3U" dataUsingEncoding:NSASCIIStringEncoding]];
    // The resolve layer's usher response (wrapper, or an actual refusal). We
    // don't swap it — the IVS engine's own nested usher fetch is redirected to
    // the CDN at the request hook. Starting reconstruction here (before the
    // engine's fetch) gets it ready so that redirect is non-blocking.
    if (!realMaster) twab_vodReconstruct(vodId);
    return data;
}

// A CDN media playlist (index-dvr.m3u8 / highlight-*.m3u8). Muted segments are
// always reachable; unmuted ones may be DMCA-blocked, so point at the muted
// variant. Only touches our reconstructed VODs' CDN host responses.
NSData *twab_subVodRewriteMediaPlaylist(NSData *data, NSURLRequest *request) {
    if (!twab_vodFeatureOn() || !data.length) return data;
    NSString *path = request.URL.path;
    if (!([path hasSuffix:@"index-dvr.m3u8"] || ([path.lastPathComponent hasPrefix:@"highlight-"] && [path hasSuffix:@".m3u8"])))
        return data;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    // Only .ts VODs: the CDN refuses "-unmuted.ts", so point at "-muted.ts"
    // (silent but playable). fMP4 VODs are the other way round — "-unmuted.mp4"
    // carries the audio and "-muted.mp4" is the silent one — so leave .mp4
    // alone, or we'd silence audio that plays fine. (TwitchUnblock's finding.)
    if (![text containsString:@"-unmuted.ts"]) return data;
    NSString *fixed = [text stringByReplacingOccurrencesOfString:@"-unmuted.ts" withString:@"-muted.ts"];
    return [fixed dataUsingEncoding:NSUTF8StringEncoding] ?: data;
}

// Request hook (__NSURLSessionLocal): the IVS engine's own fetches pass here.
// The resolve layer gets usher's wrapper via the delivery hooks; the engine
// then fetches the nested usher url itself — that's what we see here, and for
// sub-only it 403s. Redirect it straight to the CDN playlist. Also logs the
// engine's usher + CDN fetches (invisible to the delivery hooks) so the chain
// is traceable. Returns a replacement request, or nil to leave it unchanged.
NSURLRequest *twab_subVodRewriteRequest(NSURLRequest *request) {
    if (![tweakDefaults boolForKey:TWABKeySubOnlyVODs]) return nil;
    NSString *host = request.URL.host, *path = request.URL.path ?: @"";
    NSString *vodId = twab_usherVodId(request);
    if (vodId) {
        NSString *primary = twab_vodCachedPrimary(vodId);  // never blocks
        if (primary) {
            os_log(OS_LOG_DEFAULT, "[TWAB-SubVOD] engine usher %{public}@ -> CDN %{public}@", vodId, primary);
            NSMutableURLRequest *r = [request mutableCopy];
            r.URL = [NSURL URLWithString:primary];
            return r;
        }
        twab_vodReconstruct(vodId);  // ready for a retry / next attempt
        os_log(OS_LOG_DEFAULT, "[TWAB-SubVOD] engine usher %{public}@, CDN not ready yet", vodId);
        return nil;
    }
    // CloudFront VOD playlists only — never live (eun*.playlist.ttvnw.net).
    if ([host hasSuffix:@"cloudfront.net"] &&
        ([path containsString:@"index-dvr"] || [path hasSuffix:@"init-0.mp4"])) {
        static NSMutableSet *seen; static dispatch_once_t o; dispatch_once(&o, ^{ seen = [NSMutableSet set]; });
        BOOL fresh; @synchronized (seen) { fresh = ![seen containsObject:host]; if (fresh) [seen addObject:host]; }
        if (fresh) os_log(OS_LOG_DEFAULT, "[TWAB-SubVOD] engine CDN fetch %{public}@%{public}@", host, path);
    }
    return nil;
}

// Both response rewrites, for a delivery hook to wrap its data with.
NSData *twab_subVodApply(NSData *data, NSURLRequest *request) {
    TWAB_PERF("subVodApply");
    if (!request || ![tweakDefaults boolForKey:TWABKeySubOnlyVODs]) return data;
    return twab_subVodRewriteMediaPlaylist(twab_subVodRewriteResponse(data, request), request);
}

// ─── Protocol seam (called from Unmute.x's NSURLProtocol) ────────────────────
// The IVS engine's own usher /vod/ fetch reaches that protocol, so the master
// swap happens there instead of the delivery hooks (which the engine bypasses).

// The media playlist saved during the rebuild, or nil. The protocol serves
// this when the live CDN refetch of the same URL is refused.
NSData *twab_subVodCachedPlaylist(NSString *urlString) {
    if (!urlString.length) return nil;
    @synchronized (twab_vodLock()) { return twab_vodPlaylistCache()[urlString]; }
}

// Keep a playlist the protocol fetched successfully. VOD manifests never
// change, so every later request for it is served from here instead of asking
// the CDN again (which is what keeps hitting the CDN's intermittent 403).
void twab_subVodStorePlaylist(NSString *urlString, NSData *data) {
    if (!urlString.length || !data.length) return;
    @synchronized (twab_vodLock()) { twab_vodPlaylistCache()[urlString] = data; }
}

// Is this the engine's usher VOD master request we want to answer ourselves?
BOOL twab_subVodWantsUsher(NSURLRequest *request) {
    if (!twab_vodFeatureOn()) return NO;
    return twab_usherVodId(request) != nil;
}

// Blocking (caller runs off-main). The synthetic master for a usher VOD request
// whose real master was refused, or nil. Cached 5 min; prefetch usually has it
// ready, so this returns at once.
NSData *twab_subVodMasterData(NSURLRequest *request) {
    NSString *vodId = twab_usherVodId(request);
    if (!vodId) return nil;
    NSString *master = twab_vodCachedMaster(vodId);
    if (!master) {
        NSString *cdnBase = twab_recoveryCdnBase(vodId), *broadcastType = @"ARCHIVE", *primary = nil;
        if (cdnBase || twab_vodMetadata(vodId, &cdnBase, &broadcastType))
            master = twab_vodBuildMaster(vodId, cdnBase, broadcastType, &primary);
        @synchronized (twab_vodLock()) {
            if (master) twab_vodMasters()[vodId] = @{ @"master": master, @"primary": primary ?: @"", @"at": [NSDate date] };
        }
    }
    return master.length ? [master dataUsingEncoding:NSUTF8StringEncoding] : nil;
}
