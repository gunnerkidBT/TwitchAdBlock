#import "TWABPerf.h"
#import "TWABDefaults.h"
#import "TWABCompat.h"
#import <dlfcn.h>
#import <os/log.h>
#import <objc/message.h>
#import <stdatomic.h>
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import "TWABLogTools.h"
#import "TWABCacheTrim.h"
#import "Tweak.h"
#import "SettingsKeys.h"
#import "ChannelPoints.h"
#import "TWABProxyPool.h"
#import "TWABRemoteProxies.h"

// RN's TextMeasurement (size + attachments vector) and TextLayoutContext, by
// size only: they're passed through untouched.
typedef struct { double width, height; void *a, *b, *c; } TWABTextMeasurement;
typedef struct { double pointScaleFactor; int64_t surfaceId; } TWABTextLayoutContext;

NSUserDefaults *tweakDefaults;
TWAdBlockAssetResourceLoaderDelegate *assetResourceLoaderDelegate;

// Ad-domain blocklist — requests to these hosts are failed immediately.
// `exact` is matched as-is; `suffixes` match the bare domain OR any subdomain
// (so `amazon-adsystem.com` blocks `aax-eu.amazon-adsystem.com` etc.).
// Non-static so the shared __NSURLSessionLocal hook in Emotes.x reuses it.
BOOL twab_isAdHost(NSString *host) {
  if (!host.length) return NO;
  static NSSet *exact;
  static NSArray *suffixes;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    exact = [NSSet setWithObjects:
      @"edge.ads.twitch.tv",
      @"spade.twitch.tv",
      @"secure-sts-prod.imrworldwide.com",
      nil];
    suffixes = @[ @"amazon-adsystem.com" ];
  });
  if ([exact containsObject:host]) return YES;
  for (NSString *s in suffixes) {
    if ([host isEqualToString:s] ||
        [host hasSuffix:[@"." stringByAppendingString:s]]) return YES;
  }
  return NO;
}

// What a blocked ad request was for, so a log shows which ad it would have been.
// The stream banners (JS SkylineBannerAd and StreamDisplayAd, 32.5) both load
// through /ads with an "sdaseq" number. Never the rest of the query.
NSString *twab_adRequestKind(NSURL *url) {
  if (![url.host isEqualToString:@"edge.ads.twitch.tv"]) return url.host ?: @"?";
  NSString *kind = [url.query containsString:@"sdaseq="] ? @" (stream banner)" : @"";
  return [NSString stringWithFormat:@"%@%@%@", url.host, url.path ?: @"", kind];
}

// Block Tracking: Twitch's usage analytics, crash/usage reporting SDKs, audience
// measurement and ad-verification (Open Measurement) hosts. Found in the 32.2
// app. Not blocked on purpose: branch.io (share links open the app through it),
// firebaseinstallations (push notifications), d3aqoihi2n8ty8.cloudfront.net
// (app images and animations).
BOOL twab_isTrackingHost(NSString *host) {
  if (!host.length) return NO;
  static NSSet *exact;
  static NSArray *suffixes;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    exact = [NSSet setWithObjects:
      @"spade.twitch.tv",
      @"ddacn6pr5v0tl.cloudfront.net",           // Open Measurement scripts
      @"firebaselogging.googleapis.com",
      @"crashlyticsreports-pa.googleapis.com",
      @"firebase-settings.crashlytics.com",
      nil];
    suffixes = @[ @"scorecardresearch.com", @"imrworldwide.com", @"ingest.sentry.io",
                  @"ingest.us.sentry.io", @"moatads.com", @"adsafeprotected.com",
                  @"doubleverify.com" ];
  });
  if ([exact containsObject:host]) return YES;
  for (NSString *s in suffixes)
    if ([host isEqualToString:s] || [host hasSuffix:[@"." stringByAppendingString:s]]) return YES;
  return NO;
}

// ddacn6pr5v0tl.cloudfront.net serves the Open Measurement scripts (/mobile-dev/)
// and also stores VODs, in folders named <20 hex>_<login>_<stream id>_<time>.
static BOOL twab_isVodStorageURL(NSURL *url) {
  if (![url.host isEqualToString:@"ddacn6pr5v0tl.cloudfront.net"]) return NO;
  return [url.path rangeOfString:@"^/[0-9a-f]{20}_[^/]+_[0-9]+_[0-9]+/"
                         options:NSRegularExpressionSearch].location != NSNotFound;
}

// The request rewritten so it fails at once (unsupported scheme), or nil when
// it isn't a tracking request or Block Tracking is off. Callers expect a task
// back, so tracking requests are failed rather than refused with nil.
NSURLRequest *twab_markHookedGql(NSURLRequest *request);  // TWABGqlProtocol.m

NSURL *twab_trackingBlockedURL(NSURL *url) {
  if (!url.host || ![tweakDefaults boolForKey:TWABKeyBlockTracking] || !twab_isTrackingHost(url.host) ||
      twab_isVodStorageURL(url))
    return nil;
  // One summary line a minute (per host counts), so a retry loop would show.
  static NSCountedSet *counts;
  static CFAbsoluteTime windowStart;
  @synchronized (NSCountedSet.class) {
    if (!counts) counts = [NSCountedSet set];
    [counts addObject:url.host];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!windowStart) windowStart = now;
    if (now - windowStart >= 60) {
      NSMutableArray *parts = [NSMutableArray array];
      NSUInteger total = 0;
      for (NSString *h in counts) {
        [parts addObject:[NSString stringWithFormat:@"%@ %lu", h, (unsigned long)[counts countForObject:h]]];
        total += [counts countForObject:h];
      }
      os_log(OS_LOG_DEFAULT, "[TWAB-Track] blocked %lu requests in the last %.0fs: %{public}@",
             (unsigned long)total, now - windowStart, [parts componentsJoinedByString:@", "]);
      [counts removeAllObjects];
      windowStart = now;
    }
  }
  return [NSURL URLWithString:[@"twab-blocked://" stringByAppendingString:url.host]];
}

NSURLRequest *twab_trackingBlockedRequest(NSURLRequest *request) {
  NSURL *blocked = twab_trackingBlockedURL(request.URL);
  if (!blocked) return nil;
  NSMutableURLRequest *m = request.mutableCopy;
  m.URL = blocked;
  return m;
}

// Playlist + HLS segment hosts. Non-static so the shared
// __NSURLSessionLocal hook in Emotes.x can use the same matcher.
// Twitch 29.4.2 uses regional / cloudfront subdomains beyond the two
// exact hosts of older builds.
BOOL twab_isPlaylistHost(NSString *host) {
  if (!host.length) return NO;
  return [host isEqualToString:@"usher.ttvnw.net"] ||
         [host isEqualToString:@"playlist.ttvnw.net"] ||
         [host hasSuffix:@".playlist.ttvnw.net"] ||   // use22.playlist.ttvnw.net etc.
         [host hasSuffix:@".hls.ttvnw.net"];          // <id>.j.cloudfront.hls.ttvnw.net etc.
}

// Stricter: hosts that serve the MASTER playlist (the one Luminous V1
// proxies know how to rewrite). Variant playlists + segments live on
// other hosts and must NOT be rewritten — the Luminous protocol can't
// handle them and the rewritten URL is meaningless to the proxy.
BOOL twab_isMasterPlaylistHost(NSString *host) {
  if (!host.length) return NO;
  return [host isEqualToString:@"usher.ttvnw.net"];
}

// ─── External-playback (Cast / AirPlay) detection ──────────────────────────
//
// When the stream goes to a TV (Chromecast or AirPlay video), the TV fetches
// the URL itself — it can't reproduce our proxy rewrite (Luminous URL / Basic
// auth / local twab: scheme), so a rewritten URL makes it crash or go
// "offline". We therefore skip proxy rewriting only while external playback is
// actually happening; normal phone viewing keeps full ad-blocking. (The cast
// stream itself is unavoidably un-ad-blocked — we can't reach the TV's fetches.)
//
// IMPORTANT: "actively casting" means a Cast session with media LOADED and not
// idle — NOT merely "connected". A connected session lingers after you stop
// casting, and using that as the signal wrongly disabled the proxy during
// normal viewing (the earlier regression). We go one level deeper:
//   currentCastSession -> remoteMediaClient -> mediaStatus -> playerState
// and require playerState to be non-idle. All via objc_msgSend so we don't link
// GoogleCast; guarded by +isSharedInstanceInitialized so we never trip the SDK.
static BOOL twab_isActivelyCasting(void) {
  Class ctxCls = objc_getClass("GCKCastContext");
  if (!ctxCls) return NO;
  if ([ctxCls respondsToSelector:@selector(isSharedInstanceInitialized)] &&
      !((BOOL (*)(id, SEL))objc_msgSend)(ctxCls, @selector(isSharedInstanceInitialized)))
    return NO;
  if (![ctxCls respondsToSelector:@selector(sharedInstance)]) return NO;
  id ctx = ((id (*)(id, SEL))objc_msgSend)(ctxCls, @selector(sharedInstance));
  if (![ctx respondsToSelector:@selector(sessionManager)]) return NO;
  id mgr = ((id (*)(id, SEL))objc_msgSend)(ctx, @selector(sessionManager));
  if (![mgr respondsToSelector:@selector(currentCastSession)]) return NO;
  id session = ((id (*)(id, SEL))objc_msgSend)(mgr, @selector(currentCastSession));
  if (!session || ![session respondsToSelector:@selector(remoteMediaClient)]) return NO;
  id rmc = ((id (*)(id, SEL))objc_msgSend)(session, @selector(remoteMediaClient));
  if (!rmc || ![rmc respondsToSelector:@selector(mediaStatus)]) return NO;
  id status = ((id (*)(id, SEL))objc_msgSend)(rmc, @selector(mediaStatus));
  if (!status) return NO;  // nothing loaded on the receiver → not actively casting
  if (![status respondsToSelector:@selector(playerState)]) return YES;
  NSInteger ps = ((NSInteger (*)(id, SEL))objc_msgSend)(status, @selector(playerState));
  return ps != 0 && ps != 1;  // GCKMediaPlayerState: 0 Unknown, 1 Idle → not active
}

// AirPlay: audio routed to an AirPlay output. Covers AirPlay video (the case
// that breaks); also true during screen mirroring, where skipping the proxy is
// unnecessary but harmless (that mirrored stream just isn't ad-blocked).
static BOOL twab_isAirPlaying(void) {
  AVAudioSession *s = [AVAudioSession sharedInstance];
  for (AVAudioSessionPortDescription *o in s.currentRoute.outputs)
    if ([o.portType isEqualToString:AVAudioSessionPortAirPlay]) return YES;
  return NO;
}

// Skip the proxy while the stream is on an external device. Logs only when it
// actually skips (rare — external playback only), matching the proxy-debug
// logging style. Non-static so Emotes.x's __NSURLSessionLocal hook can use it.
BOOL twab_isExternalPlayback(void) {
  BOOL cast = twab_isActivelyCasting();
  BOOL air = cast ? NO : twab_isAirPlaying();
  if (cast || air)
    os_log(OS_LOG_DEFAULT,
        "[TWAB-Ext] external playback (cast=%d airplay=%d) — skipping proxy", cast, air);
  return cast || air;
}

// ─── Ad detection logging ───────────────────────────────────────────────────
// Scans m3u8 variant playlist response data for Twitch SSAI ad markers and
// logs when ads are detected. Lightweight — only runs on playlist-host
// responses whose URL ends in .m3u8. Non-static so the proxy delegate can
// call it too.
static _Atomic uint64_t twab_adDetectCount;
static _Atomic double twab_lastAdLogTime;

// Stream Rewind plays the stream's VOD: its master playlist comes from
// usher (/vod/), its quality playlists from the VOD CDN (CloudFront etc.),
// which the live check above never looked at. Every VOD playlist is scanned
// whole for ad markers; each one logs a line the first time and whenever its
// ad markers change, so it's clear whether rewinding brings ads.
static void twab_checkVodPlaylistForAds(NSData *data, NSURLRequest *request) {
  NSString *host = request.URL.host, *path = request.URL.path;
  if (!host || ![path hasSuffix:@".m3u8"]) return;
  // Quality playlists are recognised from the VOD master's own list of them.
  static NSMutableSet<NSString *> *vodPlaylistURLs;
  static dispatch_once_t setOnce;
  dispatch_once(&setOnce, ^{ vodPlaylistURLs = [NSMutableSet set]; });
  BOOL vodMaster = [host isEqualToString:@"usher.ttvnw.net"] && [path hasPrefix:@"/vod/"];
  NSString *bare = [host stringByAppendingString:path];
  BOOL vodMedia;
  @synchronized (vodPlaylistURLs) { vodMedia = [vodPlaylistURLs containsObject:bare]; }
  if (!vodMedia) vodMedia = [path containsString:@"index-dvr"] || [path containsString:@"index-muted"];
  if (!vodMaster && !vodMedia) return;
  if (data.length < 7) return;
  NSData *head = [data subdataWithRange:NSMakeRange(0, 7)];
  if (![head isEqualToData:[@"#EXTM3U" dataUsingEncoding:NSUTF8StringEncoding]]) return;
  if (vodMaster) {
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
    NSMutableArray *hosts = [NSMutableArray array];
    for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
      if (![line hasPrefix:@"http"]) continue;
      NSURL *u = [NSURL URLWithString:[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]];
      if (!u.host || !u.path) continue;
      @synchronized (vodPlaylistURLs) { [vodPlaylistURLs addObject:[u.host stringByAppendingString:u.path]]; }
      if (![hosts containsObject:u.host]) [hosts addObject:u.host];
    }
    os_log(OS_LOG_DEFAULT, "[TWAB-Rewind-Ads] VOD qualities served from %{public}@",
           hosts.count ? [hosts componentsJoinedByString:@", "] : @"(none listed)");
  }

  static NSArray<NSString *> *markers;
  static NSMutableDictionary<NSString *, NSString *> *seen;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    markers = @[@"stitched-ad", @"twitch-stitched", @"twitch-ad", @"X-TV-TWITCH-AD", @"SCTE35",
                @"EXT-X-CUE-OUT", @"EXT-X-CUE-IN", @"amazon", @"Amazon", @"preroll", @"midroll",
                @"video-weaver", @"\"ad\"", @"CLASS=\"ad"];
    seen = [NSMutableDictionary dictionary];
  });
  NSMutableArray *found = [NSMutableArray array];
  NSRange firstHit = NSMakeRange(NSNotFound, 0);
  for (NSString *m in markers) {
    NSData *needle = [m dataUsingEncoding:NSUTF8StringEncoding];
    NSRange r = [data rangeOfData:needle options:0 range:NSMakeRange(0, data.length)];
    if (r.location == NSNotFound) continue;
    [found addObject:m];
    if (firstHit.location == NSNotFound || r.location < firstHit.location) firstHit = r;
  }
  // Discontinuities usually mark where something was spliced in.
  NSUInteger disc = 0;
  NSData *discNeedle = [@"#EXT-X-DISCONTINUITY" dataUsingEncoding:NSUTF8StringEncoding];
  NSRange search = NSMakeRange(0, data.length);
  while (disc < 1000) {
    NSRange r = [data rangeOfData:discNeedle options:0 range:search];
    if (r.location == NSNotFound) break;
    disc++;
    search = NSMakeRange(NSMaxRange(r), data.length - NSMaxRange(r));
  }
  NSString *summary = found.count ? [found componentsJoinedByString:@","] : @"none";
  NSString *key = [host stringByAppendingString:path];
  @synchronized (seen) {
    if ([seen[key] isEqualToString:summary]) return;
    seen[key] = summary;
  }
  NSString *snippet = @"";
  if (NO && firstHit.location != NSNotFound) {  // not logged: playlist lines can carry session data
    NSUInteger start = firstHit.location > 80 ? firstHit.location - 80 : 0;
    NSUInteger len = MIN((NSUInteger)240, data.length - start);
    snippet = [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(start, len)]
                                    encoding:NSUTF8StringEncoding] ?: @"";
    snippet = [snippet stringByReplacingOccurrencesOfString:@"\n" withString:@" | "];
  }
  os_log(OS_LOG_DEFAULT,
         "[TWAB-Rewind-Ads] %{public}s %{public}@%{public}@ (%lu KB, %lu discontinuities): ad markers %{public}@%{public}@%{public}@",
         vodMaster ? "VOD master" : "VOD playlist", host, path, (unsigned long)(data.length / 1024),
         (unsigned long)disc, summary, snippet.length ? @" — " : @"", snippet);
}

void twab_checkPlaylistForAds(NSData *data, NSURLRequest *request) {
    TWAB_PERF("checkPlaylistForAds");
  if (!data.length || !request) return;
  twab_checkVodPlaylistForAds(data, request);
  NSString *host = request.URL.host;
  if (!host || !twab_isPlaylistHost(host)) return;
  NSString *path = request.URL.path;
  if (!path || ![path hasSuffix:@".m3u8"]) return;
  NSRange range = NSMakeRange(0, MIN(data.length, 8192));
  NSString *text = [[NSString alloc] initWithData:[data subdataWithRange:range]
                                         encoding:NSUTF8StringEncoding];
  if (!text) return;
  NSString *marker = nil;
  for (NSString *m in @[@"stitched-ad", @"SCTE35-OUT", @"X-TV-TWITCH-AD", @"CLASS=\"twitch-ad", @"video-weaver"])
    if ([text containsString:m]) { marker = m; break; }
  // Once per playlist: long ones arrive in pieces, and usher's list of
  // qualities never has ad markers.
  if (marker || ([text hasPrefix:@"#EXTM3U"] && ![host isEqualToString:@"usher.ttvnw.net"]))
    twab_notePlaylistChecked(marker != nil);
  if (!marker) return;
  uint64_t count = atomic_fetch_add(&twab_adDetectCount, 1) + 1;
  double now = CFAbsoluteTimeGetCurrent();
  double last = atomic_exchange(&twab_lastAdLogTime, now);
  if (now - last < 5.0 && count > 1) return;
  os_log(OS_LOG_DEFAULT,
    "[TWAB-AD-DETECT] ad content in playlist #%llu (%{public}@) host=%{public}@",
    count, marker, host);
}

// Issue #33: viewer card -> Timeout -> Other with more than 999 seconds fails
// with "Unable to timeout user." (Mod View works). The viewer card sends
// BanUserFromChatRoom expiresIn as plain seconds ("1000s"), and Twitch's
// duration parser rejects any number longer than 3 digits (same parser in
// Twitch's web code: t.length>3 -> null). Mod View and /timeout send the
// compound form ("16m40s"), so rewrite every expiresIn to that.
static NSString *twab_formatMagicDuration(NSInteger secs) {
  NSMutableString *out = [NSMutableString string];
  NSInteger left = secs;
  const NSInteger sizes[] = {2592000, 604800, 86400, 3600, 60};
  NSString *const units[] = {@"mo", @"w", @"d", @"h", @"m"};
  for (int k = 0; k < 5; k++) {
    if (left > sizes[k]) {
      NSInteger n = left / sizes[k];
      left -= n * sizes[k];
      [out appendFormat:@"%ld%@", (long)n, units[k]];
    }
  }
  if (left > 0) [out appendFormat:@"%lds", (long)left];
  return out.length ? out : @"0s";
}

static NSInteger twab_magicDurationSeconds(NSString *text) {
  NSString *t = [[text lowercaseString] stringByReplacingOccurrencesOfString:@" " withString:@""];
  if (!t.length) return -1;
  static NSRegularExpression *re;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    re = [NSRegularExpression regularExpressionWithPattern:@"([0-9]+)(mo|w|d|h|m|s)" options:0 error:nil];
  });
  NSCharacterSet *nonDigits = NSCharacterSet.decimalDigitCharacterSet.invertedSet;
  if ([t rangeOfCharacterFromSet:nonDigits].location == NSNotFound) return t.integerValue;
  NSInteger total = 0;
  NSUInteger covered = 0;
  for (NSTextCheckingResult *m in [re matchesInString:t options:0 range:NSMakeRange(0, t.length)]) {
    if (m.range.location != covered) return -1;
    covered = NSMaxRange(m.range);
    NSInteger n = [t substringWithRange:[m rangeAtIndex:1]].integerValue;
    NSString *u = [t substringWithRange:[m rangeAtIndex:2]];
    NSInteger mult = [u isEqualToString:@"mo"] ? 2592000 : [u isEqualToString:@"w"] ? 604800
                   : [u isEqualToString:@"d"] ? 86400 : [u isEqualToString:@"h"] ? 3600
                   : [u isEqualToString:@"m"] ? 60 : 1;
    total += n * mult;
  }
  return covered == t.length ? total : -1;
}

NSURLRequest *twab_fixTimeoutRequest(NSURLRequest *request) {
    TWAB_PERF("fixTimeoutRequest");
  if (![request.URL.host isEqualToString:@"gql.twitch.tv"] || !request.HTTPBody.length) return request;
#ifdef TWAB_FREEZELOG
  extern void twab_freezeNoteModAction(NSString *what);
  for (NSString *op in @[@"DeleteChatMessage", @"BanUserFromChatRoom"])
    if ([request.HTTPBody rangeOfData:[op dataUsingEncoding:NSUTF8StringEncoding] options:0
                                range:NSMakeRange(0, request.HTTPBody.length)].location != NSNotFound)
      twab_freezeNoteModAction(op);
#endif
  NSData *needle = [@"BanUserFromChatRoom" dataUsingEncoding:NSUTF8StringEncoding];
  if ([request.HTTPBody rangeOfData:needle options:0 range:NSMakeRange(0, request.HTTPBody.length)].location == NSNotFound)
    return request;
  id body = [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:NSJSONReadingMutableContainers error:nil];
  BOOL changed = NO;
  for (id op in [body isKindOfClass:NSArray.class] ? body : (body ? @[body] : @[])) {
    if (![op isKindOfClass:NSDictionary.class]) continue;
    id vars = op[@"variables"];
    id input = [vars isKindOfClass:NSDictionary.class] ? vars[@"input"] : nil;
    if (![input isKindOfClass:NSMutableDictionary.class]) continue;
    id exp = input[@"expiresIn"];
    NSString *raw = [exp isKindOfClass:NSString.class] ? exp
                  : [exp isKindOfClass:NSNumber.class] ? [exp stringValue] : nil;
    if (!raw) {
      os_log(OS_LOG_DEFAULT, "[TWAB-Mod] %{public}@ ban, no expiresIn", op[@"operationName"] ?: @"?");
      continue;
    }
    NSInteger secs = twab_magicDurationSeconds(raw);
    // Issue #38: one of the three quick rows was tapped -> your length.
    extern NSInteger twab_timeoutSecondsFor(NSInteger seconds);
    if (secs > 0) secs = twab_timeoutSecondsFor(secs);
    NSString *fixed = secs > 0 ? twab_formatMagicDuration(secs) : nil;
    os_log(OS_LOG_DEFAULT, "[TWAB-Mod] %{public}@ expiresIn=%{public}@ -> %{public}@",
           op[@"operationName"] ?: @"?", raw, fixed ?: @"(left as is)");
    if (fixed && ![fixed isEqualToString:exp]) {
      input[@"expiresIn"] = fixed;
      changed = YES;
    }
  }
  if (!changed) return request;
  NSData *out = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
  if (!out) return request;
  NSMutableURLRequest *m = request.mutableCopy;
  m.HTTPBody = out;
  return m;
}

// Past broadcasts list: Twitch fails "load more" pages an integrity check
// the app doesn't always pass, so the list stops short of the website. Ask
// for 100 a page (the API's maximum) so one page covers the whole archive.
// The app's own most recent integrity token (and the device id it was issued
// for), from its other GQL requests.
#ifndef TWAB_WIDEN_VIDEO_LIST
#define TWAB_WIDEN_VIDEO_LIST 1  // the app stops after two pages, so ask for 100 a page
#endif
static NSString *twab_appIntegrity, *twab_appIntegrityDevice;
static NSString *twab_headerNamed(NSDictionary *headers, NSString *name) {
  for (NSString *k in headers) if ([k caseInsensitiveCompare:name] == NSOrderedSame) return headers[k];
  return nil;
}

// React Native can hand its GraphQL body over as a stream, which can't be
// searched. Read it into a normal body (GraphQL bodies are small).
static NSURLRequest *twab_unstreamGQLBody(NSURLRequest *request) {
  NSInputStream *in = request.HTTPBodyStream;
  if (request.HTTPBody.length || !in) return request;
  NSMutableData *d = [NSMutableData data];
  uint8_t buf[16384];
  [in open];
  NSInteger n;
  while ((n = [in read:buf maxLength:sizeof buf]) > 0) {
    [d appendBytes:buf length:(NSUInteger)n];
    if (d.length > 4 * 1024 * 1024) break;
  }
  BOOL failed = n < 0 || d.length > 4 * 1024 * 1024;
  [in close];
  NSMutableURLRequest *m = request.mutableCopy;
  m.HTTPBodyStream = nil;
  m.HTTPBody = d;
  static int logged;
  if (logged++ < 3 || failed)
    os_log(OS_LOG_DEFAULT, "[TWAB-Integrity] read a streamed GraphQL body (%lu bytes%{public}s)",
           (unsigned long)d.length, failed ? ", incomplete" : "");
  return m;
}

NSURLRequest *twab_widenVideoListRequest(NSURLRequest *request) {
    TWAB_PERF("widenVideoListRequest");
  if (![request.URL.host isEqualToString:@"gql.twitch.tv"]) return request;
  request = twab_unstreamGQLBody(request);
  if (!request.HTTPBody.length) return request;
  NSDictionary *headers = request.allHTTPHeaderFields;
  NSString *integrity = twab_headerNamed(headers, @"Client-Integrity");
  if (integrity.length) {
    @synchronized (NSURLRequest.class) {
      twab_appIntegrity = integrity;
      twab_appIntegrityDevice = twab_headerNamed(headers, @"X-Device-Id");
    }
  }
  NSData *reqBody = request.HTTPBody;
  NSRange all = NSMakeRange(0, reqBody.length);
  BOOL isList = [reqBody rangeOfData:[@"VideosListVideos" dataUsingEncoding:NSUTF8StringEncoding] options:0 range:all].location != NSNotFound;
  // Username change (issue #35): an error in the app, works in the App Store
  // version; likely the same integrity check. Same fix, untested until a
  // username can be changed (once per 60 days).
  BOOL isRename = !isList && [reqBody rangeOfData:[@"ChangeUsername" dataUsingEncoding:NSUTF8StringEncoding] options:0 range:all].location != NSNotFound;
  // Follow / unfollow: refused by the integrity check when sent without a
  // token (seen 2026-12-13: "failed integrity check" at unfollowUser).
  NSString *lowerBody = (isList || isRename) ? nil
      : [[NSString alloc] initWithData:reqBody encoding:NSUTF8StringEncoding].lowercaseString;
  BOOL isFollow = [lowerBody containsString:@"followuser"];
  // Drops progress on a channel (channelDropCampaignsProgress): refused
  // without a token, seen 2026-12-13 in a batch of 6 as a stream opened.
  BOOL isDrops = !isFollow && [lowerBody containsString:@"dropcampaignsprogress"];
  if (!isList && !isRename && !isFollow && !isDrops) return request;
  NSString *what = isRename ? @"username change" : isFollow ? @"follow/unfollow" : isDrops ? @"drops progress" : @"list page";
  if (isFollow)
    os_log(OS_LOG_DEFAULT, "[TWAB-Account] follow/unfollow sent %{public}s an integrity token",
           integrity.length ? "with" : "without");
  if (isRename)
    os_log(OS_LOG_DEFAULT, "[TWAB-Account] username change sent %{public}s an integrity token",
           integrity.length ? "with" : "without");
  // Give the request the app's own token if it went out without one, so it
  // passes the first time instead of failing and being retried.
  if (!integrity.length) {
    NSString *token, *device;
    @synchronized (NSURLRequest.class) { token = twab_appIntegrity; device = twab_appIntegrityDevice; }
    NSString *ourDevice = twab_headerNamed(headers, @"X-Device-Id");
    if (token.length && (!device.length || !ourDevice.length || [device isEqualToString:ourDevice])) {
      NSMutableURLRequest *m = request.mutableCopy;
      [m setValue:token forHTTPHeaderField:@"Client-Integrity"];
      request = m;
      static int added;
      if (added++ < 10) os_log(OS_LOG_DEFAULT, "[TWAB-Videos] %{public}@: added the app's integrity token", what);
    } else {
      static int missing;
      if (missing++ < 10) os_log(OS_LOG_DEFAULT, "[TWAB-Videos] %{public}@: no integrity token yet%{public}s",
                                 what, token.length ? " (device differs)" : "");
    }
  }
  if (isRename || isFollow || isDrops) return request;
  id body = [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:NSJSONReadingMutableContainers error:nil];
  BOOL changed = NO;
  for (id op in [body isKindOfClass:NSArray.class] ? body : (body ? @[body] : @[])) {
    if (![op isKindOfClass:NSDictionary.class] || ![op[@"operationName"] isEqual:@"VideosListVideos"]) continue;
    id vars = op[@"variables"];
    if (![vars isKindOfClass:NSMutableDictionary.class]) continue;
    id limit = vars[@"limit"];
    if (TWAB_WIDEN_VIDEO_LIST == 0 || ![limit isKindOfClass:NSNumber.class] || [limit integerValue] >= 100) continue;
    twab_featureWorked(@"past-broadcasts-all");
    os_log(OS_LOG_DEFAULT, "[TWAB-Videos] list page %{public}s: limit %{public}@ -> 100",
           vars[@"cursor"] && vars[@"cursor"] != NSNull.null ? "more" : "first", limit);
    vars[@"limit"] = @100;
    changed = YES;
  }
  if (!changed) return request;
  NSData *out = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
  if (!out) return request;
  NSMutableURLRequest *m = request.mutableCopy;
  m.HTTPBody = out;
  return m;
}

// Server-side video ad blocking

%hook NSURLSession
- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request {
  request = twab_fixTimeoutRequest(request);
  request = twab_widenVideoListRequest(request);
  // Targeted diagnostic — only video-path hosts. See the same comment in
  // Emotes.x's __NSURLSessionLocal hook: per-URL logging at Twitch's
  // request rate overflows the log buffers and we lose the lines that
  // actually matter ([TWAB-Proxy], rewrite confirmations).
  NSString *_host = request.URL.host;
  if (_host && (twab_isPlaylistHost(_host) ||
                [_host hasSuffix:@"ttvnw.net"])) {
    twab_logRequest(@"NSURLSession", request.URL);
  }
  NSURLRequest *untracked = twab_trackingBlockedRequest(request);
  if (untracked) return %orig(untracked);
  if (![tweakDefaults boolForKey:TWABKeyAdBlockEnabled]) return %orig;
  if (twab_isAdHost(request.URL.host)) {
    os_log(OS_LOG_DEFAULT, "[TWAB-Rewind-Ads] blocked ad host %{public}@", twab_adRequestKind(request.URL));
    return nil;
  }
  if (![request isKindOfClass:NSMutableURLRequest.class]) request = request.mutableCopy;
  ((NSMutableURLRequest *)request).HTTPBody = [request.HTTPBody twab_requestDataForRequest:request];
  if (![tweakDefaults boolForKey:TWABKeyAdBlockProxyEnabled]) return %orig;
  if (!twab_isMasterPlaylistHost(request.URL.host)) return %orig;
  if (twab_isExternalPlayback()) return %orig;  // Cast/AirPlay — send a clean URL
  if (twab_channelIsWhitelisted(request.URL)) return %orig;
  // V2 URL rewrite only on this shadowed public hook (video traffic goes
  // through __NSURLSessionLocal in Emotes.x which has the richer routing
  // logic including CONNECT fallback + subscriber bypass). Try each
  // configured proxy until one rewrites successfully.
  for (NSString *proxyAddr in twab_effectiveProxyAddresses()) {
    NSURL *proxyURL = twab_normalizedProxyURL(proxyAddr);
    if (!proxyURL) continue;
    NSURL *rewritten = [request.URL twab_URLWithProxyURL:proxyURL];
    if (![rewritten isEqual:request.URL]) {
      ((NSMutableURLRequest *)request).URL = rewritten;
      NSString *auth = twab_basicAuthHeader(proxyURL);
      if (auth) [(NSMutableURLRequest *)request setValue:auth forHTTPHeaderField:@"Authorization"];
      break;
    }
  }
  return %orig;
}
- (NSURLSessionUploadTask *)uploadTaskWithRequest:(NSURLRequest *)request
                                         fromData:(NSData *)bodyData {
  NSURLRequest *untracked = twab_trackingBlockedRequest(request);
  if (untracked) return %orig(untracked, bodyData);
  if (![tweakDefaults boolForKey:TWABKeyAdBlockEnabled]) return %orig;
  if (twab_isAdHost(request.URL.host))
    return nil;
  if (![request isKindOfClass:NSMutableURLRequest.class]) request = request.mutableCopy;
  bodyData = [bodyData twab_requestDataForRequest:request];
  if (![tweakDefaults boolForKey:TWABKeyAdBlockProxyEnabled]) return %orig;
  if (!twab_isMasterPlaylistHost(request.URL.host)) return %orig;
  if (twab_isExternalPlayback()) return %orig;  // Cast/AirPlay — send a clean URL
  if (twab_channelIsWhitelisted(request.URL)) return %orig;
  for (NSString *proxyAddr in twab_effectiveProxyAddresses()) {
    NSURL *proxyURL = twab_normalizedProxyURL(proxyAddr);
    if (!proxyURL) continue;
    NSURL *rewritten = [request.URL twab_URLWithProxyURL:proxyURL];
    if (![rewritten isEqual:request.URL]) {
      ((NSMutableURLRequest *)request).URL = rewritten;
      NSString *auth = twab_basicAuthHeader(proxyURL);
      if (auth) [(NSMutableURLRequest *)request setValue:auth forHTTPHeaderField:@"Authorization"];
      break;
    }
  }
  return %orig;
}
%end

%hook AVURLAsset
- (instancetype)initWithURL:(NSURL *)URL options:(NSDictionary<NSString *, id> *)options {
  // AVURLAsset hits are rare (one per stream-load), so log unconditionally.
  if (URL.host && ([URL.host hasSuffix:@"ttvnw.net"] || [URL.host hasSuffix:@"twitch.tv"])) {
    os_log(OS_LOG_DEFAULT,
      "[TWAB-URL] AVAsset host=%{public}@ scheme=%{public}@ path=%{public}@ playlist=%d",
      URL.host, URL.scheme ?: @"?", URL.path ?: @"/", twab_isPlaylistHost(URL.host));
  }
  if (![tweakDefaults boolForKey:TWABKeyAdBlockEnabled] ||
      ![tweakDefaults boolForKey:TWABKeyAdBlockProxyEnabled] ||
      ![URL.scheme isEqualToString:@"https"] || !twab_isPlaylistHost(URL.host))
    return %orig;
  // While casting / AirPlaying, don't rewrite — the TV can't reproduce the
  // proxy URL / twab: scheme. Send a clean, playable URL instead.
  if (twab_isExternalPlayback()) return %orig;
  // Only the master playlist host (usher.ttvnw.net) can be V2-rewritten.
  // Variant playlists + segments fall through to the AVAssetResourceLoaderDelegate
  // path below, which proxies them via its own NSURLSession. Try each
  // configured proxy until one rewrites successfully. AVURLAsset accepts
  // extra HTTP headers via the undocumented AVURLAssetHTTPHeaderFieldsKey
  // option — used here to inject Basic auth for proxies that need it.
  if (twab_isMasterPlaylistHost(URL.host) && !twab_channelIsWhitelisted(URL)) {
    for (NSString *proxyAddr in twab_effectiveProxyAddresses()) {
      NSURL *proxyURL = twab_normalizedProxyURL(proxyAddr);
      if (!proxyURL) continue;
      NSURL *rewritten = [URL twab_URLWithProxyURL:proxyURL];
      if (![rewritten isEqual:URL]) {
        NSString *auth = twab_basicAuthHeader(proxyURL);
        if (auth) {
          NSMutableDictionary *opts = options.mutableCopy ?: [NSMutableDictionary dictionary];
          NSMutableDictionary *headers = [opts[@"AVURLAssetHTTPHeaderFieldsKey"] mutableCopy] ?: [NSMutableDictionary dictionary];
          headers[@"Authorization"] = auth;
          opts[@"AVURLAssetHTTPHeaderFieldsKey"] = headers;
          options = opts;
        }
        return %orig(rewritten, options);
      }
    }
  }
  NSURLComponents *components = [NSURLComponents componentsWithURL:URL resolvingAgainstBaseURL:YES];
  components.scheme = @"twab";
  URL = components.URL;
  if ((self = %orig)) {
    [self.resourceLoader setDelegate:assetResourceLoaderDelegate
                               queue:dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0)];
  }
  return self;
}
%end

// Asset resource loader delegate hook — present in older Twitch versions; silently skipped if missing.
%hook _TtC6Twitch27AssetResourceLoaderDelegate  // twab-compat: optional
%new
- (BOOL)handleLoadingRequest:(AVAssetResourceLoadingRequest *)loadingRequest {
  NSURL *URL = loadingRequest.request.URL;
  if (![URL.scheme isEqualToString:@"twab"]) return NO;
  AVAssetResourceLoadingDataRequest *dataRequest = loadingRequest.dataRequest;
  NSURLComponents *components = [NSURLComponents componentsWithURL:URL resolvingAgainstBaseURL:YES];
  components.scheme = @"https";
  NSMutableURLRequest *request = loadingRequest.request.mutableCopy;
  request.URL = components.URL;
  NSString *proxy = twab_proxyPoolPick(twab_effectiveProxyAddresses());
  NSURLSession *session = [[NSURLSession alloc] twab_proxySessionWithAddress:proxy];
  [[session dataTaskWithRequest:request
              completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                twab_proxyPoolReportResult(proxy, error);
                if (error) return [loadingRequest finishLoadingWithError:error];
                loadingRequest.contentInformationRequest.contentType = AVFileTypeMPEG4;
                [dataRequest respondWithData:data];
                [loadingRequest finishLoading];
              }] resume];
  return YES;
}
- (BOOL)resourceLoader:(AVAssetResourceLoader *)resourceLoader
    shouldWaitForLoadingOfRequestedResource:(AVAssetResourceLoadingRequest *)loadingRequest {
  return ![self handleLoadingRequest:loadingRequest] ? %orig : YES;
}
- (BOOL)resourceLoader:(AVAssetResourceLoader *)resourceLoader
    shouldWaitForRenewalOfRequestedResource:(AVAssetResourceRenewalRequest *)renewalRequest {
  return ![self handleLoadingRequest:renewalRequest] ? %orig : YES;
}
%end

%hook AVPlayer
- (instancetype)init {
  if ((self = %orig)) {
    [self addObserver:self forKeyPath:@"status" options:NSKeyValueObservingOptionNew context:NULL];
  }
  return self;
}
%new
- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
  if ([keyPath isEqualToString:@"status"] &&
      [change[NSKeyValueChangeNewKey] integerValue] == AVPlayerStatusReadyToPlay)
    [self play];
}
%end

// Client-side video ad blocking

static void removeAdControllers(void *ptr) {
  if (((uintptr_t)ptr & 0xFFFF800000000000) != 0) return;
  id obj = (__bridge id)ptr;
  Ivar theaterAdControllerIvar =
      class_getInstanceVariable(object_getClass(obj), "theaterAdController");
  if (!theaterAdControllerIvar) return;
  id theaterAdController = object_getIvar(obj, theaterAdControllerIvar);
  const char *ivars[] = {"displayAdController", "streamDisplayAdStateManager", "vastAdController"};
  for (int i = 0; i < sizeof(ivars) / sizeof(ivars[0]); i++) {
    Ivar adControllerIvar =
        class_getInstanceVariable(object_getClass(theaterAdController), ivars[i]);
    if (adControllerIvar) object_setIvar(theaterAdController, adControllerIvar, nil);
  }
}

static void *(*orig_swift_unknownObjectWeakAssign)(void *, void *);
static void *hook_swift_unknownObjectWeakAssign(void *ref, void *value) {
  void *result = orig_swift_unknownObjectWeakAssign(ref, value);
  if (![tweakDefaults boolForKey:TWABKeyAdBlockEnabled]) return result;
  removeAdControllers(value);
  return result;
}

static void *(*orig_swift_unknownObjectWeakLoadStrong)(void *);
static void *hook_swift_unknownObjectWeakLoadStrong(void *ref) {
  void *result = orig_swift_unknownObjectWeakLoadStrong(ref);
  if (![tweakDefaults boolForKey:TWABKeyAdBlockEnabled]) return result;
  removeAdControllers(result);
  return result;
}

// Block ads in feed tab — hook old TKURLSessionClient name (pre-29.x) and
// Apollo name (29.x+). Whichever class doesn't exist at runtime is silently
// skipped. Both hook bodies delegate to the same helper so adding another
// client class in a future Twitch version means one more hook block but no
// duplicated logic.

// Keep Live Feed Playing, byte level. Independent of which operation carries
// it, whether the JSON arrives in one chunk, or whether it parses at all:
// rewrite the number after "maxStreamWatchSeconds": / "maxWatchSeconds": in
// the raw bytes to 1,000,000 (JS-timer-safe; see NSData+TwitchAdBlock.m).
// Also traces every response carrying such a field, so a new source shows up
// in the log. (A key split across two chunks would slip past; rare, and the
// JSON-level pass catches whole documents anyway.)
// Audio Only on DJ channels: Twitch's player hides the Audio Only option for
// channels in its DJ program (isParticipatingDJ, "disabled due to DMCA
// licensing restrictions"). Report every channel as not participating; the
// option still needs the stream to offer an audio-only rendition.
static NSData *twab_rewriteDJBytes(NSData *data, NSURLRequest *request) {
  if (data.length < 20 || ![request.URL.host isEqualToString:@"gql.twitch.tv"]) return data;
  NSData *needle = [@"\"isParticipatingDJ\":true" dataUsingEncoding:NSUTF8StringEncoding];
  if ([data rangeOfData:needle options:0 range:NSMakeRange(0, data.length)].location == NSNotFound) return data;
  NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  if (!s) return data;
  NSUInteger count = 0;
  NSString *out = [s stringByReplacingOccurrencesOfString:@"\"isParticipatingDJ\":true" withString:@"\"isParticipatingDJ\":false"
                                                  options:0 range:NSMakeRange(0, s.length)];
  for (NSRange r = [s rangeOfString:@"\"isParticipatingDJ\":true"]; r.location != NSNotFound;
       r = [s rangeOfString:@"\"isParticipatingDJ\":true" options:0 range:NSMakeRange(NSMaxRange(r), s.length - NSMaxRange(r))])
    count++;
  static int logged;
  if (logged++ < 10) os_log(OS_LOG_DEFAULT, "[TWAB-DJ] DJ channel: allowed Audio Only (%lu in response)", (unsigned long)count);
  return [out dataUsingEncoding:NSUTF8StringEncoding] ?: data;
}

// Chat delay: Twitch's chat holds each message for chatSettings.chatDelayMs
// (ChatDelay query) before showing it. A number there is the streamer's own
// Chat Delay setting (2, 4 or 6 s: it gives mods time to remove a message
// before viewers see it), so it's kept unless Remove Chat Delay is on. A
// channel that reports no delay (null) gets 0 so the app adds no hold-up of
// its own.
static NSData *twab_rewriteChatDelayBytes(NSData *data, NSURLRequest *request) {
  if (data.length < 20 || ![request.URL.host isEqualToString:@"gql.twitch.tv"]) return data;
  NSData *needle = [@"\"chatDelayMs\"" dataUsingEncoding:NSUTF8StringEncoding];
  if ([data rangeOfData:needle options:0 range:NSMakeRange(0, data.length)].location == NSNotFound) return data;
  NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  if (!s) return data;
  static NSRegularExpression *re;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    re = [NSRegularExpression regularExpressionWithPattern:@"(\"chatDelayMs\"\\s*:\\s*)(\\d+|null)" options:0 error:nil];
  });
  BOOL removeAll = [tweakDefaults boolForKey:TWABKeyRemoveChatDelay];
  NSMutableString *out = s.mutableCopy;
  NSMutableArray<NSString *> *seen = [NSMutableArray array];
  BOOL changed = NO;
  NSArray<NSTextCheckingResult *> *matches = [re matchesInString:s options:0 range:NSMakeRange(0, s.length)];
  for (NSTextCheckingResult *m in matches.reverseObjectEnumerator) {
    NSString *value = [s substringWithRange:[m rangeAtIndex:2]];
    [seen insertObject:value atIndex:0];
    if ([value isEqualToString:@"0"] || (!removeAll && ![value isEqualToString:@"null"])) continue;
    [out replaceCharactersInRange:[m rangeAtIndex:2] withString:@"0"];
    changed = YES;
  }
  if (seen.count) {  // asked for each time a chat opens
    extern void twab_deletedChatOpened(void);
    twab_deletedChatOpened();
  }
  static int logged;
  if (seen.count && logged++ < 20) {
    NSString *joined = [seen componentsJoinedByString:@","];
    BOOL streamerSet = !changed && ![joined isEqualToString:@"0"];
    os_log(OS_LOG_DEFAULT, "[TWAB-ChatDelay] channel chat delay was %{public}@ ms: %{public}s", joined,
           changed ? "set to 0" : streamerSet ? "kept (streamer's setting; Remove Chat Delay is off)" : "none");
  }
  return changed ? ([out dataUsingEncoding:NSUTF8StringEncoding] ?: data) : data;
}

static NSData *twab_rewriteWatchLimitBytes(NSData *data, NSURLRequest *request, NSString *via) {
    TWAB_PERF("rewriteWatchLimitBytes");
  data = twab_rewriteDJBytes(data, request);
  data = twab_rewriteChatDelayBytes(data, request);
  if (data.length < 20 || ![tweakDefaults boolForKey:TWABKeyAdBlockEnabled] ||
      ![tweakDefaults boolForKey:TWABKeyDisableWatchLimit]) return data;
  if ([data rangeOfData:[@"atchSeconds\"" dataUsingEncoding:NSUTF8StringEncoding]
                options:0 range:NSMakeRange(0, data.length)].location == NSNotFound) return data;
  NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  if (!s) return data;  // chunk split mid-UTF-8 sequence; JSON pass may still catch it
  static NSRegularExpression *re;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    re = [NSRegularExpression regularExpressionWithPattern:
            @"(\"(?:maxStreamWatchSeconds|maxWatchSeconds)\"\\s*:\\s*)(\\d+)" options:0 error:nil];
  });
  NSArray<NSTextCheckingResult *> *matches = [re matchesInString:s options:0 range:NSMakeRange(0, s.length)];
  if (!matches.count) return data;
  // React Native's Live feed (31.x) still cut off with 1,000,000, so its JS
  // evidently clamps large values; for it, null — "no limit configured" — is
  // used instead (JS doesn't schema-check, and treats a missing limit as none).
  // Native Apollo parses against the schema, so it keeps the big number.
  NSString *replacement = [via isEqualToString:@"RCTHTTPRequestHandler"] ? @"null" : @"1000000";
  NSMutableArray *seen = [NSMutableArray array];
  NSMutableString *out = [s mutableCopy];
  BOOL changed = NO;
  // Back to front so earlier ranges stay valid.
  for (NSTextCheckingResult *m in matches.reverseObjectEnumerator) {
    [seen insertObject:[s substringWithRange:m.range] atIndex:0];
    NSRange num = [m rangeAtIndex:2];
    if (![[s substringWithRange:num] isEqualToString:replacement]) {
      [out replaceCharactersInRange:num withString:replacement];
      changed = YES;
    }
  }
  twab_featureWorked(@"watch-limit");
  os_log(OS_LOG_DEFAULT, "[TWAB-Watch] watch limit in %{public}@%{public}@ via %{public}@: %{public}@ -> %{public}@",
         request.URL.host ?: @"?", request.URL.path ?: @"", via,
         [seen componentsJoinedByString:@", "], replacement);
  return changed ? [out dataUsingEncoding:NSUTF8StringEncoding] : data;
}

// ─── Wide 3rd-party emotes ──────────────────────────────────────────────────
// Twitch draws every chat emote into a fixed square box (React Native's
// EMOTE_SIZE; the native Swift chat does the same), stretching wide 7TV/BTTV/
// FFZ emotes into squished squares. We can't widen the box, but we control the
// image: wide (or tall) emotes are redrawn centred on a transparent square, so
// the square box shows them at their true proportions — smaller, not
// distorted. Animated GIFs are padded frame-by-frame, keeping their timing.
static BOOL twab_isEmoteImageRequest(NSURLRequest *req) {
  NSString *host = req.URL.host;
  return [host isEqualToString:@"cdn.7tv.app"] || [host isEqualToString:@"cdn.betterttv.net"] ||
         [host isEqualToString:@"cdn.frankerfacez.com"];
}

// Returns the padded image, or nil to keep the original (already ~square,
// not an image, or anything failed).
// Also turns animated WebP into GIF: emotes are downloaded as WebP (several
// times smaller than the CDNs' GIFs) but Twitch's image view only animates
// GIF. `pad` = Keep Wide Emote Shape is on.
static NSData *twab_padEmoteToSquare(NSData *data, BOOL pad) {
  CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
  if (!src) return nil;
  size_t count = CGImageSourceGetCount(src);
  CGImageRef first = count ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
  if (!first) { CFRelease(src); return nil; }
  size_t w = CGImageGetWidth(first), h = CGImageGetHeight(first);
  CGImageRelease(first);
  BOOL animated = count > 1;
  NSString *type = (__bridge NSString *)CGImageSourceGetType(src);
  BOOL isWebP = [type isEqualToString:@"org.webmproject.webp"];
  // Within ~10% of square already looks fine stretched.
  // Animated WebP (React Native's chat path) isn't padded: a padded square
  // GIF came out 2.75x the size (52 MB vs 20 MB across a day of logs) and
  // twice the pixels to decode every frame. Its image views are set to
  // aspect-fit instead (twab_markWideEmoteImage), which draws it the same.
  // The native path (VOD replay, GIF sources) still pads: replay reads the
  // real shape from the padding (twab_bandFraction).
  BOOL needPad = pad && !(animated && isWebP) && w && h && !(w * 10 <= h * 11 && h * 10 <= w * 11);
  BOOL needGif = animated && isWebP;
  if (!w || !h || (!needPad && !needGif)) { CFRelease(src); return nil; }
  size_t cw = needPad ? MAX(w, h) : w, ch = needPad ? MAX(w, h) : h;
  NSMutableData *out = [NSMutableData data];
  CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out,
      animated ? CFSTR("com.compuserve.gif") : CFSTR("public.png"), count, NULL);
  if (!dst) { CFRelease(src); return nil; }
  if (animated) {
    NSDictionary *props = CFBridgingRelease(CGImageSourceCopyProperties(src, NULL));
    NSNumber *loops = props[(id)kCGImagePropertyGIFDictionary][(id)kCGImagePropertyGIFLoopCount] ?:
                      props[@"{WebP}"][@"LoopCount"] ?: @0;
    CGImageDestinationSetProperties(dst, (__bridge CFDictionaryRef)@{
      (id)kCGImagePropertyGIFDictionary: @{ (id)kCGImagePropertyGIFLoopCount: loops } });
  }
  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
  for (size_t i = 0; i < count; i++) {
    CGImageRef frame = CGImageSourceCreateImageAtIndex(src, i, NULL);
    if (!frame) continue;
    CGContextRef ctx = CGBitmapContextCreate(NULL, cw, ch, 8, 0, cs,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    if (ctx) {
      size_t fw = CGImageGetWidth(frame), fh = CGImageGetHeight(frame);
      CGContextDrawImage(ctx, CGRectMake((cw - fw) / 2.0, (ch - fh) / 2.0, fw, fh), frame);
      CGImageRef padded = CGBitmapContextCreateImage(ctx);
      NSDictionary *frameProps = nil;
      if (animated) {
        NSDictionary *fp = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, i, NULL));
        NSDictionary *gif = fp[(id)kCGImagePropertyGIFDictionary];
        NSDictionary *webp = fp[@"{WebP}"];
        NSNumber *delay = gif[(id)kCGImagePropertyGIFUnclampedDelayTime] ?:
                          gif[(id)kCGImagePropertyGIFDelayTime] ?:
                          webp[@"UnclampedDelayTime"] ?:
                          webp[@"DelayTime"] ?: @0.1;
        frameProps = @{ (id)kCGImagePropertyGIFDictionary: @{ (id)kCGImagePropertyGIFDelayTime: delay } };
      }
      if (padded) {
        CGImageDestinationAddImage(dst, padded, (__bridge CFDictionaryRef)frameProps);
        CGImageRelease(padded);
      }
      CGContextRelease(ctx);
    }
    CGImageRelease(frame);
  }
  CGColorSpaceRelease(cs);
  BOOL ok = CGImageDestinationFinalize(dst);
  CFRelease(dst);
  CFRelease(src);
  if (!ok || !out.length) return nil;
  os_log(OS_LOG_DEFAULT, "[TWAB-Emote] %{public}s %zux%zu%{public}s emote to %zux%zu (%lu -> %lu bytes)",
         needPad ? "padded" : "converted", w, h, animated ? " animated" : "", cw, ch,
         (unsigned long)data.length, (unsigned long)out.length);
  return out;
}

// Twitch's chat fetches the same emote image several times in a row; cache
// the result per URL (padded bytes, or NSNull = "leave as is"). NSCache is
// thread-safe, so lookups happen on the network queue and fills off it.
static NSCache *twab_emoteFitCache(void) {
  static NSCache *cache;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 400; cache.totalCostLimit = 40 << 20; });
  return cache;
}

// The padded result is also kept on disk (empty file = "leave as is") so
// each emote is only processed once, not on every launch. The CDN images
// behind these URLs never change.
// Cache key for the padded (wide-shape) version of an emote.
static NSString *twab_fitKey(NSURL *url) {
  return [url.absoluteString stringByAppendingString:@"#pad"];
}

static NSString *twab_fitDiskPath(NSURL *url) {
  static NSString *dir;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ dir = twab_chatEmoteImageDir(); });  // size limit: TWABCacheTrim.m
  uint64_t h = 1469598103934665603ULL;
  for (const char *c = twab_fitKey(url).UTF8String; c && *c; c++) { h ^= (uint8_t)*c; h *= 1099511628211ULL; }
  return [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%016llx", h]];
}

// Cached result for `url`, or nil if not computed yet.
static NSData *twab_cachedFitEmote(NSURL *url, NSData *data) {
  if (!url) return nil;
  id hit = [twab_emoteFitCache() objectForKey:twab_fitKey(url)];
  if (!hit) {
    NSString *path = twab_fitDiskPath(url);
    NSData *disk = [NSData dataWithContentsOfFile:path];
    if (!disk) return nil;
    hit = disk.length ? disk : (id)kCFNull;
    [twab_emoteFitCache() setObject:hit forKey:twab_fitKey(url) cost:disk.length];
    // Older builds wrote an empty file for "leave as is"; store the bytes so
    // the emote can be served from disk next time.
    if (!disk.length && data.length)
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if ([data writeToFile:path atomically:YES]) twab_emoteImageCacheNoteWrite(NO, data.length);
      });
  }
  return hit == (id)kCFNull ? data : hit;
}

// The finished emote on disk, for serving a repeat request without the
// network (RN drops its decoded images when the app is backgrounded, then
// asks again for every emote on screen).
NSURL *twab_emoteLocalFileURL(NSURL *url) {
  if (!url) return nil;
  NSString *path = twab_fitDiskPath(url);
  NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
  if ([attrs fileSize] == 0) return nil;
  // Mark it used (the size limit drops the least recently used first); at
  // most once a day per file, not on every chat line.
  if (-[attrs fileModificationDate].timeIntervalSinceNow > 24 * 3600)
    [[NSFileManager defaultManager] setAttributes:@{NSFileModificationDate: [NSDate date]} ofItemAtPath:path error:nil];
  return [NSURL fileURLWithPath:path];
}

// Original width/height of emote images we've padded, by URL — padding
// hides the real shape from anything that sees the image afterwards.
static NSCache<NSString *, NSNumber *> *twab_emoteAspectCache(void) {
  static NSCache *cache;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 2000; });
  return cache;
}

CGFloat twab_emoteAspectForURL(NSURL *url) {
  NSString *key = url.absoluteString;
  return key ? [[twab_emoteAspectCache() objectForKey:key] doubleValue] : 0;
}

static void twab_recordEmoteAspect(NSURL *url, NSData *data) {
  NSString *key = url.absoluteString;
  if (!key) return;
  CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
  if (!src) return;
  NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
  CFRelease(src);
  double w = [props[(id)kCGImagePropertyPixelWidth] doubleValue];
  double h = [props[(id)kCGImagePropertyPixelHeight] doubleValue];
  if (w > 0 && h > 0) [twab_emoteAspectCache() setObject:@(w / h) forKey:key];
}

static NSData *twab_fitEmoteImage(NSURL *url, NSData *data) {
  NSData *cached = twab_cachedFitEmote(url, data);
  if (cached) return cached;
  twab_recordEmoteAspect(url, data);
  NSData *padded = twab_padEmoteToSquare(data, YES);
  if (url) {
    [twab_emoteFitCache() setObject:padded ?: (id)kCFNull forKey:twab_fitKey(url) cost:padded.length];
    NSString *path = twab_fitDiskPath(url);
    NSData *toWrite = padded ?: data;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      if ([toWrite writeToFile:path atomically:YES]) twab_emoteImageCacheNoteWrite(NO, toWrite.length);
    });
  }
  return padded ?: data;
}

// Delegate path: emote images arrive in chunks; hold them until the task
// completes, then deliver the (padded) whole image in one go.
extern NSData *twab_injectChatEmoteSets(NSData *data, NSURLRequest *request);
extern NSData *twab_bannedChatHideBan(NSData *data);  // BannedChat.x
extern void twab_recoveryInjectVideos(NSData *data, NSURLRequest *request, void (^done)(NSData *out));
extern void twab_recoveryVideoByIdentifier(NSData *data, NSURLRequest *request, void (^done)(NSData *out));
extern void twab_recoveryVodToken(NSData *data, NSURLRequest *request, void (^done)(NSData *out));
extern void twab_injectReplayEmotes(NSData *data, NSURLRequest *request, void (^done)(NSData *out));
// EmoteCard.m
extern BOOL twab_isEmoteCardRequest(NSURLRequest *request);
extern NSData *twab_emoteCardRepair(NSData *data, NSURLRequest *request);
extern BOOL twab_isRawEmoteRequest(NSURLRequest *request);
extern void twab_emoteCardImageUpdate(UIView *view);
extern void twab_emoteCardImageReset(UIView *view);
extern BOOL twab_emoteCardIsOurs(NSURLRequest *request);
extern void twab_emoteCardFill(NSData *data, NSURLRequest *request, void (^done)(NSData *filled));
extern NSAttributedString *twab_emoteCardLabelText(NSAttributedString *text);
// SubVOD.x
extern NSData *twab_subVodApply(NSData *data, NSURLRequest *request);
extern void twab_logVideoList(NSData *data, NSURLRequest *request);  // VodRecovery.x
static char twab_emoteBufferKey, twab_emoteFlushingKey, twab_emoteStartKey, twab_wholeResponseHeldKey;

// Hide Leaderboard: this response can arrive in several chunks, which can't be
// edited one at a time, so it's held like an emote image and edited whole at completion.
// Every "Name" in a GQL request's body, read in one pass and kept with the
// request: one reply is checked for about 30 operations.
static NSSet<NSString *> *twab_requestNames(NSURLRequest *request) {
  static char namesKey;
  NSSet *names = objc_getAssociatedObject(request, &namesKey);
  if (names) return names;
  NSMutableSet *found = [NSMutableSet set];
  NSData *body = [request.URL.host isEqualToString:@"gql.twitch.tv"] ? request.HTTPBody : nil;
  const char *p = body.bytes, *end = p + body.length;
  while (p < end && (p = memchr(p, '"', end - p))) {
    const char *s = ++p;
    while (p < end && (isalnum((unsigned char)*p) || *p == '_')) p++;
    if (p < end && *p == '"' && p > s && p - s < 80)
      [found addObject:[[NSString alloc] initWithBytes:s length:p - s encoding:NSASCIIStringEncoding]];
  }
  objc_setAssociatedObject(request, &namesKey, found, OBJC_ASSOCIATION_RETAIN);
  return found;
}

static BOOL twab_requestNamesOperation(NSURLRequest *request, NSString *operation) {
  return request && [twab_requestNames(request) containsObject:operation];
}

// Emote downloads taking over a second are logged with where the time went.
static NSMutableDictionary<NSString *, NSNumber *> *twab_emoteNetStarts;
static _Atomic unsigned long twab_emoteNetOK, twab_emoteNetSlow, twab_emoteNetFails;
static NSOperationQueue *twab_emotePadQueue;
extern _Atomic unsigned long twab_emoteDiskServes, twab_emoteCacheable, twab_emoteDiskUnique, twab_emoteDiskMaxReads;  // defined by the RCTImageCache hook
extern _Atomic unsigned long twab_rnCacheAsked, twab_rnCacheHitRN, twab_rnCacheHitOurs;
static _Atomic unsigned long twab_rescueStarted, twab_rescueFull, twab_rescueSmall, twab_rescueFailed;

// [TWAB-Status] Emote images: downloads done, failed, still waiting (and for
// how long), and the processing backlog.
__attribute__((constructor)) static void twab_emoteNetStatusInit(void) {
  twab_statusRegisterHeaderOnly(@"Emote images", ^NSString *{
    NSUInteger waiting = 0, stuck = 0;
    double oldest = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    @synchronized (NSNull.null) {
      for (NSNumber *t in twab_emoteNetStarts.allValues) {
        double age = now - t.doubleValue;
        waiting++;
        if (age > 30) stuck++;
        oldest = MAX(oldest, age);
      }
    }
    unsigned long rescued = atomic_load(&twab_rescueStarted);
    NSString *stalled = rescued
        ? [NSString stringWithFormat:@"; %lu stalled and fetched separately (%lu full size, %lu smaller, %lu failed)",
           rescued, atomic_load(&twab_rescueFull), atomic_load(&twab_rescueSmall), atomic_load(&twab_rescueFailed)]
        : @"";
    return [NSString stringWithFormat:@"%lu loaded (%lu slow), %lu served from disk (%lu different files, most-read %lu times; %lu handed to RN's cache; RN asked %lu times: %lu from its cache, %lu from ours), %lu failed, %lu loading%@, %lu waiting to be processed%@",
            atomic_load(&twab_emoteNetOK), atomic_load(&twab_emoteNetSlow), atomic_load(&twab_emoteDiskServes),
            atomic_load(&twab_emoteDiskUnique), atomic_load(&twab_emoteDiskMaxReads),
            atomic_load(&twab_emoteCacheable),
            atomic_load(&twab_rnCacheAsked), atomic_load(&twab_rnCacheHitRN), atomic_load(&twab_rnCacheHitOurs), atomic_load(&twab_emoteNetFails),
            (unsigned long)waiting,
            stuck ? [NSString stringWithFormat:@" (%lu for over 30 s, oldest %.0f s)", (unsigned long)stuck, oldest] : @"",
            (unsigned long)twab_emotePadQueue.operationCount, stalled];
  });
}

void twab_emoteNetStart(NSURL *url) {
  NSString *k = url.absoluteString;
  if (!k) return;
  @synchronized (NSNull.null) {
    if (!twab_emoteNetStarts) twab_emoteNetStarts = [NSMutableDictionary dictionary];
    if (!twab_emoteNetStarts[k]) twab_emoteNetStarts[k] = @(CFAbsoluteTimeGetCurrent());
  }
}

// firstByte 0 = unknown.
static void twab_emoteNetEnd(NSURL *url, CFAbsoluteTime firstByte, double padMs, NSError *error, NSUInteger bytes) {
  NSString *k = url.absoluteString;
  if (!k) return;
  NSNumber *st;
  @synchronized (NSNull.null) {
    st = twab_emoteNetStarts[k];
    [twab_emoteNetStarts removeObjectForKey:k];
  }
  if (!st || error) return;
  double total = (CFAbsoluteTimeGetCurrent() - st.doubleValue) * 1000;
  atomic_fetch_add(&twab_emoteNetOK, 1);
  if (total > 1000) atomic_fetch_add(&twab_emoteNetSlow, 1);
  if (total > 1000)
    os_log(OS_LOG_DEFAULT, "[TWAB-EmoteNet] slow: %.0fms total, first byte after %.0fms, processing %.0fms, %lu bytes %{public}@%{public}@",
           // Two requests for one URL can share the start time; a first byte
           // from before it (issue #34 log: -853ms) is unknown, not negative.
           total, firstByte > st.doubleValue ? (firstByte - st.doubleValue) * 1000 : -1, padMs,
           (unsigned long)bytes, url.host, url.path);
}

// Failed emote downloads (HTTP error or network error). The first few are
// logged in full, then a running count every 25.
static void twab_emoteNetFailed(NSURL *url, NSInteger status, NSError *error) {
  @synchronized (NSNull.null) { [twab_emoteNetStarts removeObjectForKey:url.absoluteString ?: @""]; }
  int n = (int)atomic_fetch_add(&twab_emoteNetFails, 1) + 1;
  if (n <= 10 || n % 25 == 0)
    os_log(OS_LOG_DEFAULT, "[TWAB-EmoteNet] failed #%d: HTTP %ld %{public}@ %{public}@%{public}@",
           n, (long)status, error.localizedDescription ?: @"", url.host, url.path);
}

// Padding jobs run on their own queue, three at a time at low priority. Logs when a backlog
// builds up (a big channel's emotes all arriving at once).
static void twab_emotePadAsync(dispatch_block_t job) {
  static NSOperationQueue *queue;
  static _Atomic int peakLogged;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    queue = [NSOperationQueue new];
    queue.name = @"twab.emote.pad";
    // Three at a time (two left new emotes in a busy chat waiting too long),
    // below video and scrolling: each animated emote is converted once
    // (then served from disk).
    queue.maxConcurrentOperationCount = 3;
    queue.qualityOfService = NSQualityOfServiceUtility;
    twab_emotePadQueue = queue;
  });
  int w = (int)queue.operationCount + 1;
  if (w >= 50 && w >= atomic_load(&peakLogged) + 50) {
    atomic_store(&peakLogged, w);
    os_log(OS_LOG_DEFAULT, "[TWAB-EmoteNet] %d emotes waiting to be processed", w);
  } else if (w == 1) {
    atomic_store(&peakLogged, 0);
  }
  [queue addOperationWithBlock:^{ @autoreleasepool { job(); } }];
}

// ─── Stalled emote downloads ────────────────────────────────────────────────
// Twitch's image loader runs only a few downloads at a time. When the 7TV CDN
// slows to a trickle (seen 2026-12-10: 100-450 KB taking 20-136 s, while the
// same emote's 1x.webp came in under a second), a handful of stuck downloads
// hold every slot and no other emote in chat appears. A download still
// running after 8 s is cancelled to free its slot (that one message shows
// it blank) and fetched here instead, 2x with 1x as a fallback, then saved
// processed to disk, so the next time it's in chat it comes from disk.
static char twab_emoteGaveUpKey;

static NSURLSession *twab_rescueSession(void) {
  static NSURLSession *session;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    cfg.URLCache = nil;
    cfg.HTTPMaximumConnectionsPerHost = 16;
    cfg.timeoutIntervalForRequest = 15;
    cfg.timeoutIntervalForResource = 25;
    session = [NSURLSession sessionWithConfiguration:cfg];
  });
  return session;
}

// The same emote one size down: 7TV/BTTV 2x.webp -> 1x.webp, FFZ /2 -> /1,
// Twitch animated/2.webp -> 1.webp.
static NSURL *twab_smallerEmoteURL(NSURL *url) {
  NSString *last = url.lastPathComponent, *small = nil;
  if ([last hasPrefix:@"2x."]) small = [@"1x." stringByAppendingString:[last substringFromIndex:3]];
  else if ([last isEqualToString:@"2"]) small = @"1";
  else if ([last isEqualToString:@"2.webp"]) small = @"1.webp";
  return small ? [url.URLByDeletingLastPathComponent URLByAppendingPathComponent:small] : nil;
}

static BOOL twab_isImageResponse(NSData *d, NSURLResponse *r, NSError *e) {
  NSInteger st = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
  return !e && d.length && st >= 200 && st < 300;
}

static void twab_rescueEmote(NSURL *url) {
  static NSMutableSet<NSString *> *busy;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ busy = [NSMutableSet set]; });
  NSString *key = url.absoluteString;
  if (!key) return;
  @synchronized (busy) {
    if ([busy containsObject:key]) return;
    [busy addObject:key];
  }
  unsigned long n = atomic_fetch_add(&twab_rescueStarted, 1) + 1;
  if (n <= 3)
    os_log(OS_LOG_DEFAULT, "[TWAB-EmoteNet] stalled download cancelled after 8 s, fetching it separately: %{public}@%{public}@",
           url.host, url.path);
  NSURL *small = twab_smallerEmoteURL(url);
  // Prefer the full size; use the smaller one only if the full one fails.
  NSMutableDictionary *st = [NSMutableDictionary dictionary];  // guarded by @synchronized(st)
  void (^finish)(NSData *, BOOL) = ^(NSData *d, BOOL full) {
    if (d) {
      atomic_fetch_add(full ? &twab_rescueFull : &twab_rescueSmall, 1);
      twab_emotePadAsync(^{ (void)twab_fitEmoteImage(url, d); });  // writes the disk copy
    } else {
      atomic_fetch_add(&twab_rescueFailed, 1);
    }
    @synchronized (busy) { [busy removeObject:key]; }
  };
  NSURLSessionDataTask *smallTask = nil;
  if (small) {
    smallTask = [twab_rescueSession() dataTaskWithURL:small completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
      NSData *got = twab_isImageResponse(d, r, e) ? d : nil;
      BOOL use = NO;
      @synchronized (st) {
        if (st[@"done"]) return;
        if ([st[@"fullFailed"] boolValue]) { st[@"done"] = @YES; use = YES; }
        else { st[@"small"] = got ?: (id)NSNull.null; }
      }
      if (use) finish(got, NO);
    }];
  }
  [[twab_rescueSession() dataTaskWithURL:url completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
    NSData *got = twab_isImageResponse(d, r, e) ? d : nil;
    id smallResult = nil;
    @synchronized (st) {
      if (st[@"done"]) return;
      if (got || !small) { st[@"done"] = @YES; }
      else {
        smallResult = st[@"small"];
        if (smallResult) st[@"done"] = @YES;
        else st[@"fullFailed"] = @YES;  // wait for the smaller one
      }
    }
    if (got) { [smallTask cancel]; finish(got, YES); }
    else if (!small) finish(nil, YES);
    else if (smallResult) finish(smallResult == NSNull.null ? nil : smallResult, NO);
  }] resume];
  [smallTask resume];
}

// Called by the request hook (Emotes.x) for each emote download handed to
// Twitch's own session. Checks every 2 s; the 8 s counts from when the task
// actually runs (the image loader may queue it first).
static void twab_emoteWatchTick(__weak NSURLSessionDataTask *weakTask, NSURL *real, CFAbsoluteTime runningSince, int ticks) {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    NSURLSessionDataTask *t = weakTask;
    if (!t || ticks > 150) return;  // finished, or 5 minutes queued
    NSURLSessionTaskState state = t.state;
    if (state == NSURLSessionTaskStateCanceling || state == NSURLSessionTaskStateCompleted) return;
    CFAbsoluteTime since = runningSince;
    if (state == NSURLSessionTaskStateRunning && !since) since = CFAbsoluteTimeGetCurrent();
    if (since && CFAbsoluteTimeGetCurrent() - since >= 8) {
      objc_setAssociatedObject(t, &twab_emoteGaveUpKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
      [t cancel];
      twab_rescueEmote(real);
      return;
    }
    twab_emoteWatchTick(weakTask, real, since, ticks + 1);
  });
}

void twab_emoteWatch(NSURLSessionDataTask *task, NSURL *real) {
  if (!task || !real) return;
  twab_emoteWatchTick(task, real, 0, 0);
}

static NSData *twab_bufferEmoteChunk(NSData *data, NSURLSessionDataTask *task) {
  NSMutableData *buf = objc_getAssociatedObject(task, &twab_emoteBufferKey);
  if (!buf) {
    buf = [NSMutableData data];
    objc_setAssociatedObject(task, &twab_emoteBufferKey, buf, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(task, &twab_emoteStartKey, @(CFAbsoluteTimeGetCurrent()),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
  [buf appendData:data];
  return [NSData data];
}

static void twab_deliverEmote(id delegate, NSURLSession *session, NSURLSessionTask *task, NSData *out) {
  if (!out.length) return;
  objc_setAssociatedObject(task, &twab_emoteFlushingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  ((void (*)(id, SEL, NSURLSession *, NSURLSessionDataTask *, NSData *))objc_msgSend)(
      delegate, @selector(URLSession:dataTask:didReceiveData:), session, (NSURLSessionDataTask *)task, out);
  objc_setAssociatedObject(task, &twab_emoteFlushingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// ─── Stream Rewind ───────────────────────────────────────────────────────────
// Twitch 32.2 has its own live rewind (scrub bar, double-tap skip, Jump to
// Live) that plays the stream's in-progress VOD. It needs two things the app
// only gets for viewers in Twitch's rollout: the savvy flags (added to the
// React Native start-up flag overrides below) and channel.self.dvr.vodID in
// NativeChannelLiveQuery, which the server leaves null. That VOD is the
// channel's archive that is recording right now, so it's looked up (started as
// soon as the live query is sent, and remembered for a few minutes) and filled
// in before the response reaches the app. Any failure leaves it unchanged.
@interface TWABDvrLookup : NSObject
@property (nonatomic) BOOL finished;
@property (nonatomic, copy) NSString *vodID;
@property (nonatomic) CFAbsoluteTime started;
@property (nonatomic, strong) NSMutableArray *waiters;
@end
@implementation TWABDvrLookup
@end

static NSString *twab_dvrLoginFromRequest(NSURLRequest *request) {
  if (!request.HTTPBody.length) return nil;
  id body = [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:0 error:nil];
  NSArray *ops = [body isKindOfClass:NSArray.class] ? body : (body ? @[body] : @[]);
  for (NSDictionary *op in ops) {
    if (![op isKindOfClass:NSDictionary.class]) continue;
    if (![op[@"operationName"] isEqual:@"NativeChannelLiveQuery"]) continue;
    NSDictionary *vars = op[@"variables"];
    if ([vars isKindOfClass:NSDictionary.class] && [vars[@"login"] isKindOfClass:NSString.class])
      return [vars[@"login"] lowercaseString];
  }
  return nil;
}

static void twab_dvrFetchLiveVod(NSURLRequest *original, NSString *login, void (^done)(NSString *vodID)) {
  NSString *safe = [[login componentsSeparatedByCharactersInSet:
      [[NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyz0123456789_"] invertedSet]] componentsJoinedByString:@""];
  if (!safe.length) { done(nil); return; }
  NSString *q = [NSString stringWithFormat:
      @"query{user(login:\"%@\"){videos(first:1,type:ARCHIVE,sort:TIME){edges{node{id status}}}}}", safe];
  NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://gql.twitch.tv/gql"]];
  req.HTTPMethod = @"POST";
  req.timeoutInterval = 4;
  for (NSString *h in @[@"Client-Id", @"Authorization", @"X-Device-Id", @"Accept-Language", @"User-Agent"]) {
    NSString *v = [original valueForHTTPHeaderField:h];
    if (v) [req setValue:v forHTTPHeaderField:h];
  }
  [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
  req.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{ @"query": q } options:0 error:nil];
  NSURLSession *session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
  [[session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
    NSString *vodID = nil, *status = nil;
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    @try {
      NSDictionary *node = json[@"data"][@"user"][@"videos"][@"edges"][0][@"node"];
      if ([node isKindOfClass:NSDictionary.class]) {
        status = node[@"status"];
        if ([status isEqual:@"RECORDING"] && [node[@"id"] isKindOfClass:NSString.class]) vodID = node[@"id"];
      }
    } @catch (__unused id e) {}
    BOOL gqlError = [json isKindOfClass:NSDictionary.class] && json[@"errors"];
    if (!gqlError) twab_featureWorked(@"stream-rewind");
    os_log(OS_LOG_DEFAULT, "[TWAB-Rewind] %{public}@: %{public}@%{public}@", safe,
           vodID ? [@"VOD " stringByAppendingString:vodID]
                 : [NSString stringWithFormat:@"no live VOD (latest is %@)", status ?: @"none"],
           err ? @", request failed" : (gqlError ? @", query error" : @""));
    [session finishTasksAndInvalidate];
    done(vodID);
  }] resume];
}

// One lock for the lookups and their waiters.
static NSObject *twab_dvrLock(void) {
  static NSObject *lock;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ lock = [NSObject new]; });
  return lock;
}

// The lookup for `login`: a recent one, or a new one started now.
static TWABDvrLookup *twab_dvrLookup(NSURLRequest *request, NSString *login) {
  static NSMutableDictionary<NSString *, TWABDvrLookup *> *lookups;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ lookups = [NSMutableDictionary dictionary]; });
  CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
  TWABDvrLookup *l;
  @synchronized (twab_dvrLock()) {
    l = lookups[login];
    // Found: good for 5 minutes (a new broadcast gets a new VOD). Not found: 1.
    CFTimeInterval keep = l.vodID ? 300 : 60;
    if (l && (!l.finished || now - l.started < keep)) return l;
    l = [TWABDvrLookup new];
    l.started = now;
    l.waiters = [NSMutableArray array];
    lookups[login] = l;
  }
  twab_dvrFetchLiveVod(request, login, ^(NSString *vodID) {
    NSArray *waiters;
    @synchronized (twab_dvrLock()) {
      l.vodID = vodID;
      l.finished = YES;
      waiters = [l.waiters copy];
      [l.waiters removeAllObjects];
    }
    for (void (^w)(NSString *) in waiters) w(vodID);
  });
  return l;
}

static void twab_dvrWhenFound(TWABDvrLookup *l, void (^block)(NSString *vodID)) {
  BOOL ready = NO;
  NSString *vod = nil;
  @synchronized (twab_dvrLock()) {
    if (l.finished) { ready = YES; vod = l.vodID; }
    else [l.waiters addObject:[block copy]];
  }
  if (ready) block(vod);
}

// Exported for the __NSURLSessionLocal task hook (Emotes.x): starts the lookup
// as the live query goes out, so it's usually done when the response lands.
void twab_streamRewindPrefetch(NSURLRequest *request) {
  if (![tweakDefaults boolForKey:TWABKeyStreamRewind]) return;
  if (!twab_requestNamesOperation(request, @"NativeChannelLiveQuery")) return;
  NSString *login = twab_dvrLoginFromRequest(request);
  if (login) twab_dvrLookup(request, login);
}

// Called from didCompleteWithError:. Returns NO if nothing was held (caller
// completes normally). Otherwise the held image is delivered and then
// `complete` (the original didCompleteWithError:) runs:
//  - cached / nothing to do → right now, on this queue;
//  - needs padding → padded on a background queue, then delivered + completed
//    on the session's delegate queue. Padding an animated GIF takes a moment;
//    doing it inline used to stall the delegate queue — and with it every
//    other image in a fast chat.
static BOOL twab_completeHeldEmote(id delegate, NSURLSession *session, NSURLSessionTask *task,
                                   void (^complete)(void)) {
    TWAB_PERF("completeHeldEmote");
  NSMutableData *buf = objc_getAssociatedObject(task, &twab_emoteBufferKey);
  if (task.error && twab_isEmoteImageRequest(task.originalRequest))
    twab_emoteNetEnd(task.originalRequest.URL, 0, 0, task.error, 0);
  if (!buf || ![task isKindOfClass:NSURLSessionDataTask.class]) return NO;
  objc_setAssociatedObject(task, &twab_emoteBufferKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  if (objc_getAssociatedObject(task, &twab_wholeResponseHeldKey) &&
      twab_requestNamesOperation(task.originalRequest, @"NativeChannelLiveQuery")) {
    NSData *nullID = [@"\"vodID\":null" dataUsingEncoding:NSUTF8StringEncoding];
    NSString *login = twab_dvrLoginFromRequest(task.originalRequest);
    if (!login || task.error ||
        [buf rangeOfData:nullID options:0 range:NSMakeRange(0, buf.length)].location == NSNotFound) {
      // Twitch sending the VOD itself means rewind has reached this account.
      NSData *dvrField = [@"\"dvr\":{\"vodID\":\"" dataUsingEncoding:NSUTF8StringEncoding];
      if (login && !task.error && [buf rangeOfData:dvrField options:0 range:NSMakeRange(0, buf.length)].location != NSNotFound)
        os_log(OS_LOG_DEFAULT, "[TWAB-Rewind] Twitch sent the rewind VOD itself for %{public}@ — Stream Rewind is live for this account", login);
      twab_deliverEmote(delegate, session, task, buf);
      complete();
      return YES;
    }
    NSData *held = [buf copy];
    twab_dvrWhenFound(twab_dvrLookup(task.originalRequest, login), ^(NSString *vodID) {
      NSData *out = held;
      if (vodID) {
        NSString *str = [[NSString alloc] initWithData:held encoding:NSUTF8StringEncoding];
        NSString *filled = [str stringByReplacingOccurrencesOfString:@"\"vodID\":null"
            withString:[NSString stringWithFormat:@"\"vodID\":\"%@\"", vodID]];
        NSData *d = [filled dataUsingEncoding:NSUTF8StringEncoding];
        if (d) out = d;
      }
      void (^finish)(void) = ^{
        twab_deliverEmote(delegate, session, task, out);
        complete();
      };
      NSOperationQueue *q = session.delegateQueue;
      if (q) [q addOperationWithBlock:finish];
      else dispatch_async(dispatch_get_main_queue(), finish);
    });
    return YES;
  }
  if (objc_getAssociatedObject(task, &twab_wholeResponseHeldKey) &&
      (twab_requestNamesOperation(task.originalRequest, @"VideoCommentsByContentOffset") ||
       twab_requestNamesOperation(task.originalRequest, @"VideoCommentsByCursor") ||
       twab_requestNamesOperation(task.originalRequest, @"SkylineVodChatReplayComments"))) {
    if (task.error) { twab_deliverEmote(delegate, session, task, buf); complete(); return YES; }
    twab_injectReplayEmotes([buf copy], task.originalRequest, ^(NSData *out) {
      void (^finish)(void) = ^{ twab_deliverEmote(delegate, session, task, out); complete(); };
      NSOperationQueue *q = session.delegateQueue;
      if (q) [q addOperationWithBlock:finish]; else dispatch_async(dispatch_get_main_queue(), finish);
    });
    return YES;
  }
  if (objc_getAssociatedObject(task, &twab_wholeResponseHeldKey) && !task.error &&
      [tweakDefaults boolForKey:TWABKeyRecoverVODs] &&
      twab_requestNamesOperation(task.originalRequest, @"VideoByIdentifier")) {
    twab_recoveryVideoByIdentifier([buf copy], task.originalRequest, ^(NSData *out) {
      void (^finish)(void) = ^{ twab_deliverEmote(delegate, session, task, out); complete(); };
      NSOperationQueue *q = session.delegateQueue;
      if (q) [q addOperationWithBlock:finish]; else dispatch_async(dispatch_get_main_queue(), finish);
    });
    return YES;
  }
  if (objc_getAssociatedObject(task, &twab_wholeResponseHeldKey) && !task.error &&
      [tweakDefaults boolForKey:TWABKeyRecoverVODs] &&
      twab_requestNamesOperation(task.originalRequest, @"VodAccessToken")) {
    twab_recoveryVodToken([buf copy], task.originalRequest, ^(NSData *out) {
      void (^finish)(void) = ^{ twab_deliverEmote(delegate, session, task, out); complete(); };
      NSOperationQueue *q = session.delegateQueue;
      if (q) [q addOperationWithBlock:finish]; else dispatch_async(dispatch_get_main_queue(), finish);
    });
    return YES;
  }
  if (objc_getAssociatedObject(task, &twab_wholeResponseHeldKey) && !task.error &&
      (twab_requestNamesOperation(task.originalRequest, @"ChannelProfileVideos") ||
       twab_requestNamesOperation(task.originalRequest, @"VideosListVideos")))
    twab_logVideoList(buf, task.originalRequest);
  if (objc_getAssociatedObject(task, &twab_wholeResponseHeldKey) && !task.error &&
      [tweakDefaults boolForKey:TWABKeyRecoverVODs] &&
      (twab_requestNamesOperation(task.originalRequest, @"ChannelProfileVideos") ||
       twab_requestNamesOperation(task.originalRequest, @"ProfileVideos") ||
       twab_requestNamesOperation(task.originalRequest, @"UserVideos") ||
       twab_requestNamesOperation(task.originalRequest, @"VideosListVideos"))) {
    twab_recoveryInjectVideos([buf copy], task.originalRequest, ^(NSData *out) {
      void (^finish)(void) = ^{ twab_deliverEmote(delegate, session, task, out); complete(); };
      NSOperationQueue *q = session.delegateQueue;
      if (q) [q addOperationWithBlock:finish];
      else dispatch_async(dispatch_get_main_queue(), finish);
    });
    return YES;
  }
  if (objc_getAssociatedObject(task, &twab_wholeResponseHeldKey) && !task.error &&
      twab_emoteCardIsOurs(task.originalRequest)) {
    twab_emoteCardFill([buf copy], task.originalRequest, ^(NSData *filled) {
      void (^finish)(void) = ^{
        twab_deliverEmote(delegate, session, task, filled);
        complete();
      };
      NSOperationQueue *q = session.delegateQueue;
      if (q) [q addOperationWithBlock:finish];
      else dispatch_async(dispatch_get_main_queue(), finish);
    });
    return YES;
  }
  if (objc_getAssociatedObject(task, &twab_wholeResponseHeldKey)) {
    NSData *edited = [buf twab_dataHidingLeaderboardsForRequest:task.originalRequest];
    if (twab_requestNamesOperation(task.originalRequest, @"ChatEmoteSets"))
      edited = twab_injectChatEmoteSets(edited, task.originalRequest);
    if (!task.error && twab_requestNamesOperation(task.originalRequest, @"CurrentUserStrikeStatus"))
      edited = twab_bannedChatHideBan(edited);
    if (task.error && twab_isEmoteCardRequest(task.originalRequest))
      os_log(OS_LOG_DEFAULT, "[TWAB-EmoteCard] card query failed: %{public}@ %ld", task.error.domain, (long)task.error.code);
    if (!task.error && twab_isEmoteCardRequest(task.originalRequest))
      edited = twab_emoteCardRepair(edited, task.originalRequest);
    edited = twab_rewriteWatchLimitBytes(edited, task.currentRequest, NSStringFromClass([delegate class]));
    edited = [edited twab_responseDataForRequest:task.currentRequest];
    twab_deliverEmote(delegate, session, task, edited);
    complete();
    return YES;
  }
  NSURL *url = task.originalRequest.URL;
  CFAbsoluteTime start = [objc_getAssociatedObject(task, &twab_emoteStartKey) doubleValue];
  NSInteger status = [task.response isKindOfClass:NSHTTPURLResponse.class]
      ? ((NSHTTPURLResponse *)task.response).statusCode : 0;
  if (task.error || (status && (status < 200 || status >= 300))) {
    // A failed download isn't an image: pass it on untouched (the slot stays
    // blank, as it would without the mod) and say why.
    // Stopped by us (stalled, fetched separately) or by RN (its row scrolled
    // away): not a failure.
    if (objc_getAssociatedObject(task, &twab_emoteGaveUpKey) ||
        ([task.error.domain isEqualToString:NSURLErrorDomain] && task.error.code == NSURLErrorCancelled)) {
      @synchronized (NSNull.null) { [twab_emoteNetStarts removeObjectForKey:url.absoluteString ?: @""]; }
    } else {
      twab_emoteNetFailed(url, status, task.error);
    }
    twab_deliverEmote(delegate, session, task, buf);
    complete();
    return YES;
  }
  NSData *cached = buf.length ? twab_cachedFitEmote(url, buf) : buf;
  if (cached) {
    twab_emoteNetEnd(url, start, 0, nil, buf.length);
    twab_deliverEmote(delegate, session, task, cached);
    complete();
    return YES;
  }
  // A few at a time: a big channel asks for hundreds of emotes at once, and
  // each animated one is decoded and re-encoded frame by frame.
  twab_emotePadAsync(^{
    CFAbsoluteTime padStart = CFAbsoluteTimeGetCurrent();
    NSData *out = twab_fitEmoteImage(url, buf);
    CFAbsoluteTime padMs = (CFAbsoluteTimeGetCurrent() - padStart) * 1000;
    void (^finish)(void) = ^{
      twab_deliverEmote(delegate, session, task, out);
      complete();
      twab_emoteNetEnd(url, start, padMs, nil, buf.length);
    };
    NSOperationQueue *q = session.delegateQueue;
    if (q) [q addOperationWithBlock:finish];
    else dispatch_async(dispatch_get_main_queue(), finish);
  });
  return YES;
}

static NSData *twab_filteredFeedData(id delegate, NSData *data, NSURLSessionDataTask *dataTask) {
    TWAB_PERF("filteredFeedData");
  NSURLRequest *orig = dataTask.originalRequest;
  twab_checkPlaylistForAds(data, dataTask.currentRequest);
  twab_pointsCheckResponse(data, dataTask.currentRequest);
  // Wide emotes: hold 7TV/BTTV/FFZ image chunks for padding at completion
  // (only for delegates that tell us about completion, or nothing would flush).
  if (!objc_getAssociatedObject(dataTask, &twab_emoteFlushingKey) &&
      [tweakDefaults boolForKey:TWABKeyEmotesEnabled] &&
      twab_isEmoteImageRequest(orig) &&
      [delegate respondsToSelector:@selector(URLSession:task:didCompleteWithError:)])
    return twab_bufferEmoteChunk(data, dataTask);
  if (objc_getAssociatedObject(dataTask, &twab_emoteFlushingKey)) return data;
  // Recover VODs: buffer the whole VideoByIdentifier response (any delegate that
  // reports completion) so a recovered id's null can be replaced and re-delivered
  // at full length — rewriting it in place would be cut off by Content-Length.
  if ([tweakDefaults boolForKey:TWABKeyRecoverVODs] &&
      !objc_getAssociatedObject(dataTask, &twab_emoteFlushingKey) &&
      (twab_requestNamesOperation(orig, @"VideoByIdentifier") ||
       twab_requestNamesOperation(orig, @"VodAccessToken") ||
       twab_requestNamesOperation(orig, @"ProfileVideos") ||  // native profile
       twab_requestNamesOperation(orig, @"UserVideos")) &&
      [delegate respondsToSelector:@selector(URLSession:task:didCompleteWithError:)]) {
    objc_setAssociatedObject(dataTask, &twab_wholeResponseHeldKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return twab_bufferEmoteChunk(data, dataTask);
  }
  // Custom emotes in VOD chat replay: buffer the whole comments page.
  if ([tweakDefaults boolForKey:TWABKeyEmotesEnabled] &&
      !objc_getAssociatedObject(dataTask, &twab_emoteFlushingKey) &&
      (twab_requestNamesOperation(orig, @"VideoCommentsByContentOffset") ||
       twab_requestNamesOperation(orig, @"VideoCommentsByCursor") ||
       twab_requestNamesOperation(orig, @"SkylineVodChatReplayComments")) &&
      [delegate respondsToSelector:@selector(URLSession:task:didCompleteWithError:)]) {
    objc_setAssociatedObject(dataTask, &twab_wholeResponseHeldKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return twab_bufferEmoteChunk(data, dataTask);
  }
  if ([delegate isKindOfClass:objc_getClass("RCTHTTPRequestHandler")]) {
    BOOL needHold = NO;
    if ([tweakDefaults boolForKey:TWABKeyAdBlockEnabled] &&
        (twab_requestNamesOperation(orig, @"ChannelSkins") ||               // the sponsor strip between player and chat
         twab_requestNamesOperation(orig, @"SponsorBannerEligibility")))   // the sponsor's logo (issue #39)
      needHold = YES;
    if (!needHold && [tweakDefaults boolForKey:TWABKeyHideLeaderboard] &&
        (twab_requestNamesOperation(orig, @"ChannelLeaderboards") ||
         twab_requestNamesOperation(orig, @"CampaignTopSupporters") ||
         twab_requestNamesOperation(orig, @"DropChannelCampaignsProgress")))
      needHold = YES;
    if (!needHold && [tweakDefaults boolForKey:TWABKeyHideCommunityHighlights] &&
        (twab_requestNamesOperation(orig, @"GetPinnedChat") ||
         twab_requestNamesOperation(orig, @"GetOngoingHypeTrain") ||
         twab_requestNamesOperation(orig, @"BonusRound2026PromoTrain") ||
         twab_requestNamesOperation(orig, @"GetActivePrediction") ||
         twab_requestNamesOperation(orig, @"GetViewablePoll") ||
         twab_requestNamesOperation(orig, @"GetActiveGoals") ||
         twab_requestNamesOperation(orig, @"CommunityChallengeGoals") ||
         twab_requestNamesOperation(orig, @"PartnerPlusPublic") ||
         twab_requestNamesOperation(orig, @"ChannelDropsCampaigns") ||
         twab_requestNamesOperation(orig, @"DropChannelCampaignsProgress")))
      needHold = YES;
    if (!needHold && [tweakDefaults boolForKey:TWABKeyEmotesEnabled] &&
        twab_requestNamesOperation(orig, @"ChatEmoteSets"))
      needHold = YES;
    // Chat history: numbered for Keep Deleted Messages and Highlight Replies
    // and Mentions (with emotes on it came along with ChatEmoteSets).
    if (!needHold && ([tweakDefaults boolForKey:TWABKeyKeepDeletedMessages] ||
                      [tweakDefaults boolForKey:TWABKeyHighlightMentions] ||
                      [tweakDefaults boolForKey:TWABKeyEmotesEnabled]) &&
        twab_requestNamesOperation(orig, @"ChatHistory"))
      needHold = YES;
    // Keep Deleted Messages: Twitch's own marking is turned on (twab_deletedSetting).
    if (!needHold && [tweakDefaults boolForKey:TWABKeyKeepDeletedMessages] &&
        twab_requestNamesOperation(orig, @"ChatUISettings"))
      needHold = YES;
    // Profile page's "Try Ad-Free" (React Native since Twitch 32.2): every
    // request that loads the viewer's turboStatus.
    if (!needHold && [tweakDefaults boolForKey:TWABKeyHideAdFreeButton] &&
        (twab_requestNamesOperation(orig, @"ChannelProfileShell") ||
         twab_requestNamesOperation(orig, @"CurrentUser") ||
         twab_requestNamesOperation(orig, @"MwebDiscoveryFeedPreloadQuery")))
      needHold = YES;
    if (!needHold && [tweakDefaults boolForKey:TWABKeyStreamRewind] &&
        twab_requestNamesOperation(orig, @"NativeChannelLiveQuery"))
      needHold = YES;  // Stream Rewind: fill in the live VOD
    if (!needHold &&
        (twab_requestNamesOperation(orig, @"ChannelProfileVideos") ||
         twab_requestNamesOperation(orig, @"VideosListVideos")))
      needHold = YES;  // Recover VODs: add the channel's hidden broadcasts (and the list log)
    if (!needHold && twab_isEmoteCardRequest(orig)) needHold = YES;
    // Show Chat When Banned: the answer about your own ban (BannedChat.x).
    if (!needHold && [tweakDefaults boolForKey:TWABKeyShowBannedChat] &&
        twab_requestNamesOperation(orig, @"CurrentUserStrikeStatus"))
      needHold = YES;
    // Issue #35: read the username change answer whole for its log line.
    if (!needHold && twab_requestNamesOperation(orig, @"ChangeUsername")) needHold = YES;
    // Bell menu workaround (see twab_isBellOperation): edited whole.
    if (!needHold && (twab_requestNamesOperation(orig, @"ChannelProfileShell") ||
                      twab_requestNamesOperation(orig, @"FollowUser")))
      needHold = YES;
    if (needHold) {
      objc_setAssociatedObject(dataTask, &twab_wholeResponseHeldKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
      return twab_bufferEmoteChunk(data, dataTask);
    }
  }
  data = twab_rewriteWatchLimitBytes(data, dataTask.currentRequest, NSStringFromClass([delegate class]));
  // Ad-block (ad strip, watch limit) and Hide Stories (empties the Stories
  // shelf response) both filter here; each is gated inside on its own toggle.
  if (![tweakDefaults boolForKey:TWABKeyAdBlockEnabled] &&
      ![tweakDefaults boolForKey:TWABKeyHideStories] &&
      ![tweakDefaults boolForKey:TWABKeyHideAdFreeButton] &&
      ![tweakDefaults boolForKey:TWABKeyHideCommunityHighlights] &&
      !twab_requestNamesOperation(orig, @"ChannelProfileShell") &&
      !twab_requestNamesOperation(orig, @"FollowUser") &&
      !twab_requestNamesOperation(orig, @"ChangeUsername")) return data;
  return [data twab_responseDataForRequest:dataTask.currentRequest];
}

// Keep Live Feed Playing — the native feed prefetch (31.x). The React Native
// Live feed's first page is fetched natively (DiscoveryFeedPreloadGqlFetcher,
// behind ios_discovery_feed_native_gql_prefetch) outside every network hook
// above, then handed to JS by the bridge method -awaitFeedPreload:rejecter:.
// Its watch limit is what the feed actually enforces. Wrap that method's
// resolve block so whatever it hands JS (JSON text or parsed objects) has
// maxStreamWatchSeconds / maxWatchSeconds nulled — "no limit" to JS.
typedef void (^twab_rnResolve)(id result);
typedef void (^twab_rnReject)(NSString *code, NSString *message, NSError *error);

static NSUInteger twab_preloadLimitsNulled;

static id twab_nullWatchLimits(id obj, NSUInteger depth) {
  if (!obj || depth > 40) return obj;
  if ([obj isKindOfClass:NSDictionary.class]) {
    NSMutableDictionary *d = [(NSDictionary *)obj mutableCopy];
    for (id key in [d allKeys]) {
      if ([key isEqual:@"maxStreamWatchSeconds"] || [key isEqual:@"maxWatchSeconds"]) {
        if (d[key] != (id)kCFNull) {
          os_log(OS_LOG_DEFAULT, "[TWAB-Watch] feed preload: %{public}@ %{public}@ -> null", key, d[key]);
          d[key] = (id)kCFNull;
          twab_preloadLimitsNulled++;
        }
      } else {
        d[key] = twab_nullWatchLimits(d[key], depth + 1);
      }
    }
    return d;
  }
  if ([obj isKindOfClass:NSArray.class]) {
    NSMutableArray *a = [NSMutableArray arrayWithCapacity:[(NSArray *)obj count]];
    for (id v in (NSArray *)obj) [a addObject:twab_nullWatchLimits(v, depth + 1) ?: (id)kCFNull];
    return a;
  }
  if ([obj isKindOfClass:NSString.class] && [(NSString *)obj containsString:@"atchSeconds"]) {
    // JSON text (possibly escaped inside another JSON string).
    static NSRegularExpression *re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      re = [NSRegularExpression regularExpressionWithPattern:
              @"(\\\\?\"(?:maxStreamWatchSeconds|maxWatchSeconds)\\\\?\"\\s*:\\s*)\\d+" options:0 error:nil];
    });
    NSString *s = obj;
    NSUInteger before = [re numberOfMatchesInString:s options:0 range:NSMakeRange(0, s.length)];
    if (!before) return obj;
    os_log(OS_LOG_DEFAULT, "[TWAB-Watch] feed preload: nulled %lu watch limit(s) in JSON text", (unsigned long)before);
    twab_preloadLimitsNulled += before;
    return [re stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length)
                                   withTemplate:@"$1null"];
  }
  return obj;
}

// Hide "Go Ad-Free" (Twitch 32.2): the feed preload also carries the viewer's
// turboStatus (MwebDiscoveryFeedPreloadQuery). Mark it active, as for the
// network responses, in objects or JSON text.
static id twab_markTurboActiveAny(id obj, NSUInteger depth) {
  if (!obj || depth > 40) return obj;
  if ([obj isKindOfClass:NSDictionary.class]) {
    NSMutableDictionary *d = [(NSDictionary *)obj mutableCopy];
    for (id key in [d allKeys]) {
      if ([key isEqual:@"turboStatus"] && [d[key] isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *status = [d[key] mutableCopy];
        status[@"hasActiveTurbo"] = @YES;
        d[key] = status;
      } else {
        d[key] = twab_markTurboActiveAny(d[key], depth + 1);
      }
    }
    return d;
  }
  if ([obj isKindOfClass:NSArray.class]) {
    NSMutableArray *a = [NSMutableArray arrayWithCapacity:[(NSArray *)obj count]];
    for (id v in (NSArray *)obj) [a addObject:twab_markTurboActiveAny(v, depth + 1) ?: (id)kCFNull];
    return a;
  }
  if ([obj isKindOfClass:NSString.class] && [(NSString *)obj containsString:@"hasActiveTurbo"]) {
    static NSRegularExpression *re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      re = [NSRegularExpression regularExpressionWithPattern:
              @"(\\\\?\"hasActiveTurbo\\\\?\"\\s*:\\s*)false" options:0 error:nil];
    });
    NSString *s = obj;
    return [re stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length)
                                   withTemplate:@"$1true"];
  }
  return obj;
}

static void twab_hookFeedPreload(void) {
  SEL sel = NSSelectorFromString(@"awaitFeedPreload:rejecter:");
  BOOL found = NO;
  unsigned int count = 0;
  const char **names = objc_copyClassNamesForImage(NSBundle.mainBundle.executablePath.UTF8String, &count);
  for (unsigned int i = 0; i < count; i++) {
    // Only bridge-module-ish classes; avoids realizing thousands of classes.
    if (!strstr(names[i], "RN") && !strstr(names[i], "Preload") && !strstr(names[i], "Feed")) continue;
    Class cls = objc_getClass(names[i]);
    Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (!m) continue;
    Class sup = class_getSuperclass(cls);
    if (sup && class_getInstanceMethod(sup, sel) == m) continue;  // inherited; hook the definer
    IMP orig = method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^(id self, twab_rnResolve resolve, twab_rnReject reject) {
      twab_rnResolve wrapped = resolve;
      BOOL adBlock = [tweakDefaults boolForKey:TWABKeyAdBlockEnabled];
      BOOL hideAdFree = [tweakDefaults boolForKey:TWABKeyHideAdFreeButton];
      if (resolve && (adBlock || hideAdFree)) {
        wrapped = ^(id result) {
          id out = result;
          if (adBlock) {
            // This page skips the network hooks, so feed ads are removed here too. Left
            // in, one stayed as a tall empty slot under the first channel.
            out = twab_stripPreloadFeedAds(out, 0);
            if ([tweakDefaults boolForKey:TWABKeyDisableWatchLimit]) {
              NSUInteger before = twab_preloadLimitsNulled;
              out = twab_nullWatchLimits(out, 0);
              os_log(OS_LOG_DEFAULT, "[TWAB-Watch] feed preload resolved (%{public}@), limits nulled: %lu",
                     NSStringFromClass([result class]), (unsigned long)(twab_preloadLimitsNulled - before));
            }
          }
          if (hideAdFree) out = twab_markTurboActiveAny(out, 0);
          resolve(out);
        };
      }
      ((void (*)(id, SEL, twab_rnResolve, twab_rnReject))orig)(self, sel, wrapped, reject);
    }));
    os_log(OS_LOG_DEFAULT, "[TWAB-Watch] hooked feed preload bridge on %{public}s", names[i]);
    found = YES;
  }
  free(names);
  if (!found)
    os_log(OS_LOG_DEFAULT, "[TWAB-Watch] no class implements awaitFeedPreload:rejecter: (pre-31 Twitch?)");
}

// Diagnostic: tells whether the Watch/Follow overlay on screen is the native
// one (this view) or React Native's (no log line).
%hook _TtC6Twitch33EvolveFeedMaxWatchtimeOverlayView
- (void)didMoveToWindow {
  %orig;
  if (((UIView *)self).window)
    os_log(OS_LOG_DEFAULT, "[TWAB-Watch] NATIVE max-watch overlay shown (EvolveFeedMaxWatchtimeOverlayView)");
}
%end

// Completion-handler requests (including Swift's async data(for:)) never
// reach the delegate hooks below, so the watch-limit byte rewrite also wraps
// their handlers. Only touches responses that contain a watch-limit field.
typedef void (^twab_dataCompletion)(NSData *, NSURLResponse *, NSError *);

static twab_dataCompletion twab_wrapWatchCompletion(NSURLRequest *request, twab_dataCompletion handler) {
  if (!handler) return handler;
  return ^(NSData *data, NSURLResponse *response, NSError *error) {
    // The provider's own GIF (native screens) goes through untouched: that's
    // what Twitch's native GIF player can play.
    BOOL providerGif = [request.URL.path hasSuffix:@".gif"] ||
        ([request.URL.host isEqualToString:@"cdn.betterttv.net"] && !request.URL.pathExtension.length);
    if (data && !providerGif && [tweakDefaults boolForKey:TWABKeyEmotesEnabled] && twab_isEmoteImageRequest(request) &&
        !twab_isRawEmoteRequest(request)) {
      // Wide 3rd-party emotes. Cached → now; otherwise pad off this queue
      // and call back on it, so padding never stalls other responses.
      NSData *cached = twab_cachedFitEmote(request.URL, data);
      if (cached) {
        twab_emoteNetEnd(request.URL, 0, 0, error, data.length);
        handler(cached, response, error);
        return;
      }
      NSOperationQueue *back = NSOperationQueue.currentQueue;
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CFAbsoluteTime padStart = CFAbsoluteTimeGetCurrent();
        NSData *out = twab_fitEmoteImage(request.URL, data);
        twab_emoteNetEnd(request.URL, 0, (CFAbsoluteTimeGetCurrent() - padStart) * 1000, error, data.length);
        if (back) [back addOperationWithBlock:^{ handler(out, response, error); }];
        else handler(out, response, error);
      });
      return;
    }
    handler(data ? twab_rewriteWatchLimitBytes(data, request, @"completionHandler") : data, response, error);
  };
}

extern NSURL *twab_realEmoteURL(NSURL *url);

%hook __NSURLSessionLocal
- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request
                            completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
  request = twab_markHookedGql(request);  // TWABGqlProtocol.m
  NSURLRequest *untracked = twab_trackingBlockedRequest(request);
  if (untracked) return %orig(untracked, completionHandler);
  // Our 3rd-party emote IDs only exist on their real CDNs.
  twab_compatNoteRequest(request);  // TWABCompat.m
  NSURL *real = request.URL ? twab_realEmoteURL(request.URL) : nil;
  if (real) {
    NSMutableURLRequest *m = request.mutableCopy;
    m.URL = real;
    request = m;
  }
  return %orig(request, twab_wrapWatchCompletion(request, completionHandler));
}
// The chat box's emote previews use sharedSession dataTaskWithURL:.
- (NSURLSessionDataTask *)dataTaskWithURL:(NSURL *)url
                        completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
  NSURL *untracked = twab_trackingBlockedURL(url);
  if (untracked) return %orig(untracked, completionHandler);
  NSURL *real = url ? twab_realEmoteURL(url) : nil;
  if (real && completionHandler)
    return [(NSURLSession *)self dataTaskWithRequest:[NSURLRequest requestWithURL:real]
                                   completionHandler:completionHandler];
  return %orig(real ?: url, completionHandler);
}
// Block Tracking: crash/usage SDKs (Firebase, Sentry) upload their reports.
- (NSURLSessionUploadTask *)uploadTaskWithRequest:(NSURLRequest *)request
                                         fromData:(NSData *)bodyData
                                completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
  NSURLRequest *untracked = twab_trackingBlockedRequest(request);
  return %orig(untracked ?: request, bodyData, completionHandler);
}
- (NSURLSessionUploadTask *)uploadTaskWithRequest:(NSURLRequest *)request
                                         fromFile:(NSURL *)fileURL
                                completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
  NSURLRequest *untracked = twab_trackingBlockedRequest(request);
  return %orig(untracked ?: request, fileURL, completionHandler);
}
- (NSURLSessionUploadTask *)uploadTaskWithRequest:(NSURLRequest *)request fromFile:(NSURL *)fileURL {
  NSURLRequest *untracked = twab_trackingBlockedRequest(request);
  return %orig(untracked ?: request, fileURL);
}
- (NSURLSessionUploadTask *)uploadTaskWithRequest:(NSURLRequest *)request fromData:(NSData *)bodyData {
  NSURLRequest *untracked = twab_trackingBlockedRequest(request);
  return %orig(untracked ?: request, bodyData);
}
%end

%hook _TtC9TwitchKit18TKURLSessionClient  // twab-compat: optional
- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
  %orig(session, dataTask, twab_subVodApply(twab_filteredFeedData(self, data, dataTask), dataTask.currentRequest));
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    didCompleteWithError:(NSError *)error {
  // Held wide-emote image: delivered (padded) first, then completion.
  if (twab_completeHeldEmote(self, session, task, ^{ %orig; })) return;
  %orig;
}
%end

// Apollo.URLSessionClient — used in Twitch 29.x+
%hook _TtC6Apollo16URLSessionClient  // twab-compat: optional
- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
  %orig(session, dataTask, twab_subVodApply(twab_filteredFeedData(self, data, dataTask), dataTask.currentRequest));
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    didCompleteWithError:(NSError *)error {
  // Held wide-emote image: delivered (padded) first, then completion.
  if (twab_completeHeldEmote(self, session, task, ^{ %orig; })) return;
  %orig;
}
%end

// React Native's networking (Twitch 31.x ships React Native screens that make
// their own GraphQL calls via fetch). Same filter; it only rewrites
// gql.twitch.tv/gql responses that actually carry ad nodes or a watch limit.
%hook RCTHTTPRequestHandler
- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
  %orig(session, dataTask, twab_subVodApply(twab_filteredFeedData(self, data, dataTask), dataTask.currentRequest));
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    didCompleteWithError:(NSError *)error {
  // Held wide-emote image: delivered (padded) first, then completion.
  if (twab_completeHeldEmote(self, session, task, ^{ %orig; })) return;
  %orig;
}
%end

// Declutter: stream-screen buttons, matched by their React Native testID. Twitch
// reuses these views for other elements, so one we hid is restored on reuse.
static char twab_declutterHiddenKey;

static BOOL twab_shouldHideTestID(NSString *testID) {
  if ([testID isEqualToString:@"subscribe-button"] || [testID isEqualToString:@"gift-button"])
    return [tweakDefaults boolForKey:TWABKeyHideSubscribe];
  // Landscape and iPad, chat beside the video: Twitch's test
  // ultralight_colchat_sub_button puts these over the video or next to "CHAT"
  // (issue #46). Follow, in the same rows, stays.
  if ([testID hasPrefix:@"column-chat-overlay-"] || [testID hasPrefix:@"column-chat-header-"]) {
    if ([testID hasSuffix:@"-subscribe"] || [testID hasSuffix:@"-gift"] || [testID hasSuffix:@"-upgrade"])
      return [tweakDefaults boolForKey:TWABKeyHideSubscribe];
    return NO;
  }
  if ([testID isEqualToString:@"chat-tray-button-bits"])
    return [tweakDefaults boolForKey:TWABKeyHideBits];
  if ([testID isEqualToString:@"collaboration-cohost-button"])  // "Live and Sharing Chat With"
    return [tweakDefaults boolForKey:TWABKeyHideSharedChatBanner];
  if ([testID isEqualToString:@"channel-leaderboard-strip-pressable"])
    return [tweakDefaults boolForKey:TWABKeyHideLeaderboard];
  if ([testID isEqualToString:@"feed-recaps-shelf-absorb"])
    return [tweakDefaults boolForKey:TWABKeyHideRecapsBar];
  if ([testID isEqualToString:@"extensions-icon"])
    return [tweakDefaults boolForKey:TWABKeyHideExtensions];
  if ([testID isEqualToString:@"stage-inflow-metadata"])
    return [tweakDefaults boolForKey:TWABKeyHideChannelBar];
  if ([testID isEqualToString:@"player-controls-clips"] ||
      [testID isEqualToString:@"clip-reaction-button"] ||
      [testID isEqualToString:@"theatre-clip-button-overlay-region"])
    return [tweakDefaults boolForKey:TWABKeyHideClipButton];
  if ([testID isEqualToString:@"following-turbo-upsell"])
    return [tweakDefaults boolForKey:TWABKeyHideAdFreeButton];
  return NO;
}

// Sub goal views are standalone banners above chat — hidden + removeFromSuperview
// so they don't leave a white box.
// The chat box's buttons (Bits) are hidden in place. If the named view turns
// out to hold the text field or be much bigger than a button (Twitch 32.2's
// chat input layout), hiding it would blank the chat box, so it's left shown.
static BOOL twab_containsChatInput(UIView *view, int depth) {
  static Class inputCls;
  if (!inputCls) inputCls = objc_getClass("_TtC21twitch_rn_emote_input20TwitchEmoteInputView");
  if (inputCls && [view isKindOfClass:inputCls]) return YES;
  if (depth <= 0) return NO;
  for (UIView *sub in view.subviews)
    if (twab_containsChatInput(sub, depth - 1)) return YES;
  return NO;
}

// A chat-tray-button-* view that itself holds another tray button is a
// container of several, not one button, so hiding it would take the others too.
static BOOL twab_containsOtherTrayButton(UIView *view, int depth) {
  if (depth <= 0) return NO;
  for (UIView *sub in view.subviews) {
    if ([sub.accessibilityIdentifier hasPrefix:@"chat-tray-button-"]) return YES;
    if (twab_containsOtherTrayButton(sub, depth - 1)) return YES;
  }
  return NO;
}

static BOOL twab_isSafeChatButton(UIView *view, NSString *testID) {
  if (![testID hasPrefix:@"chat-tray-button-"]) return YES;
  CGSize s = view.bounds.size;
  // A tray button can widen with a label (Bits "expanded", more room on
  // channels without channel points), so width gets more slack than height.
  // Holding the text field, or wrapping another tray button, rules it out.
  BOOL big = s.width > 180 || s.height > 60;
  BOOL hasInput = twab_containsChatInput(view, 8) || twab_containsOtherTrayButton(view, 8);
  static int logs;
  if (logs < 12 && (s.width > 0 || hasInput)) {
    logs++;
    os_log(OS_LOG_DEFAULT,
        "[TWAB-Hide] %{public}@ size=%.0fx%.0f subviews=%lu parent=%{public}@ input=%d",
        testID, s.width, s.height, (unsigned long)view.subviews.count,
        view.superview.accessibilityIdentifier ?: NSStringFromClass(view.superview.class), hasInput);
  }
  return !big && !hasInput;
}

static BOOL twab_shouldRemoveTestID(NSString *testID) {
  if ([testID hasPrefix:@"highlight-creator-goal"] ||
      [testID hasPrefix:@"chat-sub-goal"] ||
      [testID hasPrefix:@"creator-goal"] ||
      [testID isEqualToString:@"community-goal-progress"])
    return [tweakDefaults boolForKey:TWABKeyHideCommunityHighlights] &&
           [tweakDefaults boolForKey:TWABKeyHideSubGoal];
  return NO;
}

// Hide Channel Bar: React Native keeps the bar's space. Resizing chat fights its
// layout and leaves touches outside the parent, so the message list stays where
// it is and is allowed to draw upward into that space: rows above its top edge
// are already mounted. A mask stops them at the video, and any banner above chat
// moves up with it. The bar's height animates, so the banner tracks what was
// applied and only adds the difference.
static char twab_barShiftKey, twab_barCenterKey, twab_touchExtensionKey, twab_touchCutoffKey;
// What the collapse changed, so switching Hide Channel Bar off can undo it:
// views it unclipped, the region mask it added. Set once anything was
// collapsed this session; views that weren't on screen when the switch went
// off are undone as they come back (twab_undoBarOnView).
static char twab_unclippedKey, twab_regionMaskKey;
static BOOL twab_barCollapsed;

// The channel points rewards pane's scroller (parent "tray-body", confirmed
// on-device). Recognised each time rather than marked, so a recycled view
// carries nothing over.
static BOOL twab_isPaneScroller(UIView *v) {
  return [v isKindOfClass:UIScrollView.class] &&
         [v.superview.accessibilityIdentifier isEqualToString:@"tray-body"];
}

static void twab_unclipForBar(UIView *v) {
  if (!v.clipsToBounds || twab_isPaneScroller(v)) return;
  v.clipsToBounds = NO;
  objc_setAssociatedObject(v, &twab_unclippedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static BOOL twab_isPanelOnlyTestID(NSString *testID) {
  return [testID isEqualToString:@"channel-metadata"] ||
         [testID isEqualToString:@"follow-button"] ||
         [testID isEqualToString:@"gift-button"] ||
         [testID isEqualToString:@"subscribe-button"] ||
         [testID isEqualToString:@"extensions-icon"] ||
         [testID hasPrefix:@"support-action-row-"] ||
         [testID isEqualToString:@"channel-metadata-persistent-row"] ||
         [testID isEqualToString:@"channel-metadata-actions"] ||
         [testID hasPrefix:@"support-action-cell-"];
}

static UIView *twab_findTestID(UIView *root, NSString *testID, NSUInteger depth) {
  if ([root.accessibilityIdentifier isEqualToString:testID]) return root;
  if (depth == 0) return nil;
  for (UIView *sub in root.subviews) {
    UIView *found = twab_findTestID(sub, testID, depth - 1);
    if (found) return found;
  }
  return nil;
}

static void twab_collectTestID(UIView *root, NSString *testID, NSUInteger depth, NSMutableArray *found) {
  if ([root.accessibilityIdentifier isEqualToString:testID]) [found addObject:root];
  if (depth == 0) return;
  for (UIView *sub in root.subviews) twab_collectTestID(sub, testID, depth - 1, found);
}

// Moves a view that sits above chat (banner, pinned card) up by `shift`, adding
// only the difference from what's already applied.
static void twab_moveAboveChat(UIView *view, CGFloat shift) {
  if (!view) return;
  NSValue *last = objc_getAssociatedObject(view, &twab_barCenterKey);
  BOOL untouched = last && CGPointEqualToPoint(last.CGPointValue, view.center);
  CGFloat applied = untouched ? [objc_getAssociatedObject(view, &twab_barShiftKey) doubleValue] : 0;
  CGFloat delta = shift - applied;
  if (delta == 0) return;
  CGPoint center = view.center;
  center.y -= delta;
  view.center = center;
  objc_setAssociatedObject(view, &twab_barShiftKey, @(shift), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  objc_setAssociatedObject(view, &twab_barCenterKey, [NSValue valueWithCGPoint:view.center],
                           OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// Hide Channel Bar: the message scroller's mask lets rows draw up into the
// bar's space but not below the scroller. A scroller's layer coordinates
// move with its content offset, so the mask is re-placed on every layout pass
// (which runs on every scroll).
static char twab_scrollMaskKey;
static void twab_updateScrollMask(UIScrollView *scroll) {
    TWAB_PERF("updateScrollMask");
  CALayer *m = objc_getAssociatedObject(scroll, &twab_scrollMaskKey);
  CGFloat extra = [objc_getAssociatedObject(scroll, &twab_touchExtensionKey) doubleValue];
  if (!m) return;
  CGRect b = scroll.bounds;
  CGRect f = CGRectMake(b.origin.x, b.origin.y - extra, b.size.width, b.size.height + extra);
  if (CGRectEqualToRect(m.frame, f)) return;
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  m.frame = f;
  [CATransaction commit];
}

// In a window, sized, and neither it nor a parent hidden. Opacity isn't
// checked: the shared chat pill fades in, and it must count while it does.
static BOOL twab_isShown(UIView *v) {
  if (!v.window || v.bounds.size.height < 1) return NO;
  for (UIView *p = v; p && p != p.window; p = p.superview)
    if (p.hidden) return NO;
  return YES;
}

static void twab_restoreDecluttered(UIView *view);

static void twab_collapseChannelBar(UIView *changed) {
    TWAB_PERF("collapseChannelBar");
  // A collapse queued (dispatch_async) before the switch went off must not
  // run after the undo.
  if (![tweakDefaults boolForKey:TWABKeyHideChannelBar]) return;
  UIView *layout = changed.superview;
  while (layout && ![layout.accessibilityIdentifier isEqualToString:@"theatre-portrait-layout"])
    layout = layout.superview;
  if (!layout) return;  // landscape has no bar to make room for
  UIView *bar = twab_findTestID(layout, @"stage-inflow-metadata", 8);
  UIView *region = twab_findTestID(layout, @"chat-message-region", 20);
  UIView *list = twab_findTestID(region, @"chat-message-list", 14);
  if (!bar || !region || !list) return;
  CGFloat height = bar.frame.size.height;

  // Tapping the video opens the channel info panel, the way to reach Follow and
  // the stream title with the bar gone. The panel's background and buttons are
  // siblings of it rather than children (confirmed on-device), so each one is
  // shown only while the panel is open. Closed, they'd cover chat.
  UIView *panel = twab_findTestID(layout, @"channel-metadata-collapsible", 20);
  BOOL panelOpen = panel.frame.size.height >= 1;
  for (UIView *sub in panel.superview.subviews) {
    NSString *subID = sub.accessibilityIdentifier;
    if (twab_isPanelOnlyTestID(subID)) sub.hidden = !panelOpen || twab_shouldHideTestID(subID);
  }
  // Buttons can sit in unnamed parents (Follow moves into one when the panel closes),
  // so they're also set directly. Each one's own switch still applies while open.
  for (NSString *button in @[@"follow-button", @"gift-button", @"subscribe-button", @"extensions-icon"]) {
    twab_findTestID(layout, button, 20).hidden = !panelOpen || twab_shouldHideTestID(button);
  }

  // Shared chat: with the panel closed, Twitch floats its collaboration view
  // (testID collaboration-metadata) at the top of the bar's space: the "Live
  // and Sharing Chat With" pill, or for a while a "Stream Together Session
  // Started" notice in its place. Chat and banners only move up as far as its
  // bottom edge, or pinned cards and drops slid under it (issue #29). With Hide
  // Shared Chat Banner on, the whole view goes (it has a background, so hiding
  // only the pill left a blank strip) and chat gets all the room.
  CGFloat room = height;
  UIView *collab = twab_findTestID(layout, @"collaboration-metadata", 20);
  if (collab) {
    if (!panelOpen && [tweakDefaults boolForKey:TWABKeyHideSharedChatBanner]) {
      if (!collab.hidden) {
        objc_setAssociatedObject(collab, &twab_declutterHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        collab.hidden = YES;
      }
    } else {
      twab_restoreDecluttered(collab);
    }
  }
  if (!panelOpen && twab_isShown(collab)) {
    CGFloat barTop = CGRectGetMinY([bar convertRect:bar.bounds toView:nil]);
    CGFloat covered = CGRectGetMaxY([collab convertRect:collab.bounds toView:nil]) + 4 - barTop;
    if (covered > 4) room = MAX(0, height - covered);
    static CGFloat lastRoom = -1;
    if (fabs(room - lastRoom) >= 1 && (lastRoom = room, YES))
      os_log(OS_LOG_DEFAULT, "[TWAB-Hide] shared chat view covers %.0f of the bar's %.0f, chat moves up %.0f",
             covered, height, room);
  }

  twab_barCollapsed = YES;
  for (UIView *v = list; v && v != layout; v = v.superview) twab_unclipForBar(v);
  for (UIView *sub in list.subviews) {
    if (![sub isKindOfClass:UIScrollView.class] || twab_isPaneScroller(sub)) continue;
    twab_unclipForBar(sub);
    objc_setAssociatedObject(sub, &twab_touchExtensionKey, @(room), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
  CALayer *mask = region.layer.mask;
  if (!mask) {
    mask = [CALayer layer];
    mask.backgroundColor = UIColor.whiteColor.CGColor;
    region.layer.mask = mask;
    objc_setAssociatedObject(region, &twab_regionMaskKey, mask, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // Twitch resets the mask on relayout; say it once per stream screen.
    static char loggedKey;
    if (!objc_getAssociatedObject(region, &loggedKey)) {
      objc_setAssociatedObject(region, &loggedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
      os_log(OS_LOG_DEFAULT, "[TWAB-Hide] chat drawing into channel bar space, bar height %.0f", height);
    }
  }
  // The message scroller is unclipped so its rows can draw up into the bar's
  // space, but they must never draw below its bottom edge: that's the chat
  // box, and while the box grows to two lines the rows covered it ("chat box
  // goes blank", Twitch 32.2). The mask goes on the scroller, not the list,
  // because the channel points button lives in the list and would be cut off.
  BOOL masked = NO;
  for (UIView *sub in list.subviews) {
    if (![sub isKindOfClass:UIScrollView.class] || twab_isPaneScroller(sub)) continue;
    if (!objc_getAssociatedObject(sub, &twab_scrollMaskKey)) {
      CALayer *m = [CALayer layer];
      m.backgroundColor = UIColor.whiteColor.CGColor;
      sub.layer.mask = m;
      objc_setAssociatedObject(sub, &twab_scrollMaskKey, m, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    twab_updateScrollMask((UIScrollView *)sub);
    masked = YES;
  }
  static BOOL warned;
  if (!masked && !warned) {
    warned = YES;
    os_log(OS_LOG_DEFAULT, "[TWAB-Box] no message scroller under chat-message-list; rows not masked");
  }
  CGRect lb = list.bounds;
  static int boxLogs;
  static CGFloat lastListH;
  if (boxLogs < 3 && fabs(lb.size.height - lastListH) >= 1) {
    boxLogs++;
    lastListH = lb.size.height;
    CGRect lw = [list convertRect:lb toView:nil], rw = [region convertRect:region.bounds toView:nil];
    os_log(OS_LOG_DEFAULT, "[TWAB-Box] list y=%.0f-%.0f region y=%.0f-%.0f bar=%.0f",
           CGRectGetMinY(lw), CGRectGetMaxY(lw), CGRectGetMinY(rw), CGRectGetMaxY(rw), height);
  }
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  mask.frame = CGRectMake(0, -room, region.bounds.size.width, region.bounds.size.height + room);
  [CATransaction commit];

  // Pinned messages and offers live in chat-top-of-chat. With the panel open they
  // stay in Twitch's own spot, below it, instead of sliding behind it.
  // An expanded hype train is taller than the space it's given, so moved up its
  // top band (the only way to collapse it) slid behind the video (issue #29).
  // While it's expanded, banners stay in Twitch's own spot.
  BOOL trainOpen = twab_isShown(twab_findTestID(layout, @"highlight-hype-train-expanded", 40));
  static BOOL lastTrainOpen;
  if (trainOpen != lastTrainOpen) {
    lastTrainOpen = trainOpen;
    os_log(OS_LOG_DEFAULT, "[TWAB-Hide] hype train %{public}s, banners %{public}s",
           trainOpen ? "expanded" : "collapsed", trainOpen ? "stay below the bar space" : "move up");
  }
  CGFloat shift = panelOpen || trainOpen ? 0 : room;
  NSMutableArray *banners = [NSMutableArray array];
  twab_collectTestID(layout, @"chat-top-banner-carousel", 20, banners);
  UIView *pinned = twab_findTestID(layout, @"chat-top-of-chat", 20);
  // The visible strip is in a scroller beside the view named chat-top-banner-carousel,
  // so it's their shared, same-sized parent that has to move (confirmed on-device).
  NSMutableArray *moved = [NSMutableArray arrayWithObject:list];
  for (UIView *banner in banners) {
    UIView *parent = banner.superview;
    BOOL sameSize = fabs(parent.bounds.size.height - banner.bounds.size.height) < 1;
    UIView *box = sameSize && parent != layout ? parent : banner;
    twab_moveAboveChat(box, shift);
    [moved addObject:box];
  }
  twab_moveAboveChat(pinned, shift);

  // The unnamed view holding the video and bar still spans the bar's space and
  // swallowed taps there (confirmed on-device), so while the panel is closed it
  // only takes touches on the video.
  UIView *stage = bar;
  while (stage.superview && stage.superview != layout) stage = stage.superview;
  UIView *video = twab_findTestID(layout, @"theatre-video-zoom", 8);
  NSNumber *cutoff = nil;
  if (!panelOpen && video && [video isDescendantOfView:stage]) {
    CGFloat bottom = CGRectGetMaxY([video convertRect:video.bounds toView:stage]);
    // The shared chat pill floats below the video and opens the list of
    // streamers; chat starts under it (issue #48).
    if (twab_isShown(collab) && [collab isDescendantOfView:stage])
      bottom = MAX(bottom, CGRectGetMaxY([collab convertRect:collab.bounds toView:stage]));
    cutoff = @(bottom);
  }
  objc_setAssociatedObject(stage, &twab_touchCutoffKey, cutoff, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

  // React Native drops touches outside a parent unless its own layout says a child
  // overflows, so every parent of what moved takes touches that far up too.
  objc_setAssociatedObject(list, &twab_touchExtensionKey, @(room), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  if (pinned) [moved addObject:pinned];
  for (UIView *m in moved) {
    for (UIView *v = m.superview; v && v != layout; v = v.superview)
      objc_setAssociatedObject(v, &twab_touchExtensionKey, @(room), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
}

static BOOL twab_pointInExtendedTop(UIView *view, CGPoint point) {
    TWAB_PERF("pointInExtendedTop");
  CGFloat extra = [objc_getAssociatedObject(view, &twab_touchExtensionKey) doubleValue];
  if (extra <= 0) return NO;
  CGRect bounds = view.bounds;
  bounds.origin.y -= extra;
  bounds.size.height += extra;
  return CGRectContainsPoint(bounds, point);
}

static void twab_restoreDecluttered(UIView *view) {
  if (!objc_getAssociatedObject(view, &twab_declutterHiddenKey)) return;
  objc_setAssociatedObject(view, &twab_declutterHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  view.hidden = NO;
}

// Hide Channel Bar switched off: put back everything twab_collapseChannelBar
// changed (clipping, masks, moved banners, touch areas, hidden panel views).
// Without this the leftovers stayed until the next stream, and a goal banner
// moved up into the bar's old space drew over chat.
static int twab_undoBarOnView(UIView *view) {
  int undone = 0;
  if (objc_getAssociatedObject(view, &twab_unclippedKey)) {
    objc_setAssociatedObject(view, &twab_unclippedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    view.clipsToBounds = YES;
    undone++;
  }
  const void *maskKeys[] = {&twab_scrollMaskKey, &twab_regionMaskKey};
  for (int i = 0; i < 2; i++) {
    const void *key = maskKeys[i];
    CALayer *ours = objc_getAssociatedObject(view, key);
    if (!ours) continue;
    if (view.layer.mask == ours) view.layer.mask = nil;
    objc_setAssociatedObject(view, key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    undone++;
  }
  if (objc_getAssociatedObject(view, &twab_barShiftKey)) {
    twab_moveAboveChat(view, 0);
    objc_setAssociatedObject(view, &twab_barShiftKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(view, &twab_barCenterKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    undone++;
  }
  objc_setAssociatedObject(view, &twab_touchExtensionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  objc_setAssociatedObject(view, &twab_touchCutoffKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  NSString *testID = view.accessibilityIdentifier;
  if (twab_isPanelOnlyTestID(testID) && view.hidden && !twab_shouldHideTestID(testID)) {
    view.hidden = NO;
    undone++;
  }
  if ([testID isEqualToString:@"stage-inflow-metadata"]) twab_restoreDecluttered(view);
  return undone;
}

// For views as they lay out or come back on screen while the switch is off:
// a stream screen in another tab or a recycled view wasn't reached by the walk.
static void twab_undoBarIfNeeded(UIView *view) {
    TWAB_PERF("undoBarIfNeeded");
  if (twab_barCollapsed && ![tweakDefaults boolForKey:TWABKeyHideChannelBar]) twab_undoBarOnView(view);
}

static int twab_expandChannelBarIn(UIView *view, int depth) {
  int undone = twab_undoBarOnView(view);
  if (depth > 0)
    for (UIView *sub in view.subviews) undone += twab_expandChannelBarIn(sub, depth - 1);
  return undone;
}

static void twab_expandChannelBar(void) {
  if (!twab_barCollapsed) return;
  int undone = 0;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  for (UIWindow *window in UIApplication.sharedApplication.windows)
    undone += twab_expandChannelBarIn(window, 120);
#pragma clang diagnostic pop
  os_log(OS_LOG_DEFAULT, "[TWAB-Hide] channel bar shown again, undid %d changes", undone);
}

// The channel points rewards pane must clip its own content: unclipped (Hide
// Channel Bar unclips scrollers under chat-message-list and the containers
// above it), the grid drew over chat and the chat box when scrolled, while
// touches stayed inside the pane (issue #29, iPhone SE, Watch Streak card on
// top). Its scroller is marked so the collapse leaves it alone.
static void twab_keepPaneClipped(UIView *anchor) {
  UIView *s = anchor.superview;
  for (int k = 0; k < 14 && s && !twab_isPaneScroller(s); k++) {
    NSString *aid = s.accessibilityIdentifier;
    if ([aid isEqualToString:@"chat-message-list"] || [aid isEqualToString:@"theatre-portrait-layout"]) return;
    s = s.superview;
  }
  if (!twab_isPaneScroller(s)) return;
  CALayer *ours = objc_getAssociatedObject(s, &twab_scrollMaskKey);
  BOOL fixedMask = NO, fixedClip = NO;
  if (ours) {
    if (s.layer.mask == ours) s.layer.mask = nil;
    objc_setAssociatedObject(s, &twab_scrollMaskKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(s, &twab_touchExtensionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    fixedMask = YES;
  }
  if (!s.clipsToBounds) {
    s.clipsToBounds = YES;
    objc_setAssociatedObject(s, &twab_unclippedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    fixedClip = YES;
  }
  static int logs;
  if (logs < 4) {
    logs++;
    NSMutableString *chain = [NSMutableString string];
    for (UIView *p = s; p && p != s.window; p = p.superview)
      [chain appendFormat:@" > %@[%@]%s", NSStringFromClass(p.class), p.accessibilityIdentifier ?: @"",
                          p.clipsToBounds ? "" : "(unclipped)"];
    os_log(OS_LOG_DEFAULT, "[TWAB-Box] points pane via %{public}@: clip fixed=%d mask removed=%d;%{public}@",
           anchor.accessibilityIdentifier, fixedClip, fixedMask, chain);
  }
}

// Hide "From Channels You Follow": emptying the bar's data left the Live feed on
// one channel until it was scrolled, so the data stays and the bar is hidden. Its
// space is scrolled past and made unreachable with a negative top inset. Rows stay
// where React Native put them, so Twitch's scroll position matches the screen and
// autoplay starts in the right place.
static char twab_feedTopKey;

// Live page category chips (All, League of Legends…, Twitch 32.2) hide when
// the feed scrolls down by more than ~1.5x their height and show again after
// a move up. Holding the feed at the bar's height counts as a scroll down, so
// they stayed hidden until the user scrolled. When they fade out while the
// feed sits at its top, scroll the feed a little further down and back:
// Twitch sees a move up and shows the chips. While it's moved, the feed's
// drawing is shifted back by the same amount (sublayerTransform), so nothing
// moves on screen. Triggered by the fade itself, since the chips can start
// listening to scrolls after the feed was already moved.
static char twab_chipsNudgeKey;

static void twab_setScrollQuietly(UIScrollView *s, CGFloat y, CGFloat drawShift) {
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  s.contentOffset = CGPointMake(s.contentOffset.x, y);
  s.layer.sublayerTransform = drawShift ? CATransform3DMakeTranslation(0, drawShift, 0)
                                        : CATransform3DIdentity;
  [CATransaction commit];
}

static void twab_nudgeChipsVisible(UIScrollView *scroll, CGFloat top) {
  if (!scroll || objc_getAssociatedObject(scroll, &twab_chipsNudgeKey)) return;
  objc_setAssociatedObject(scroll, &twab_chipsNudgeKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  // The move back up must exceed 0.75x Twitch's base height for the chips,
  // which is taller than the 48pt row (48 didn't work, 80 did).
  static const CGFloat overshoot = 100;
  __weak UIScrollView *weakScroll = scroll;
  // Steps 80 ms apart so React Native sends each one as its own scroll event
  // (it throttles and merges events closer together).
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(80 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
    UIScrollView *s = weakScroll;
    if (!s) return;
    if (s.tracking || s.dragging || s.decelerating || fabs(s.contentOffset.y - top) >= 1) {
      objc_setAssociatedObject(s, &twab_chipsNudgeKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
      return;
    }
    twab_setScrollQuietly(s, top + overshoot, overshoot);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(80 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
      UIScrollView *s2 = weakScroll;
      if (!s2) return;
      // Always drop the draw shift; only move back if nothing else moved it.
      BOOL untouched = !s2.tracking && !s2.dragging && !s2.decelerating &&
                       fabs(s2.contentOffset.y - (top + overshoot)) < 1;
      twab_setScrollQuietly(s2, untouched ? top : s2.contentOffset.y, 0);
      os_log(OS_LOG_DEFAULT, "[TWAB-Chips] nudged feed so the category chips show (top %.0f)", top);
      objc_setAssociatedObject(s2, &twab_chipsNudgeKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    });
  });
}

// The Live feed scroller next to the chips row (testID subfeed-chips-visibility)
// when it's at its top (or mid-nudge), where the chips should always show;
// otherwise nil. *outTop gets the top.
static UIScrollView *twab_chipsFeedAtTop(UIView *chips, CGFloat *outTop) {
  for (UIView *a = chips.superview; a; a = a.superview) {
    UIView *list = twab_findTestID(a, @"feed-list", 4);
    if (!list) continue;
    for (UIView *sub in list.subviews) {
      if (![sub isKindOfClass:UIScrollView.class]) continue;
      UIScrollView *scroll = (UIScrollView *)sub;
      CGFloat top = [objc_getAssociatedObject(scroll, &twab_feedTopKey) doubleValue];
      if (top <= 0 || scroll.tracking || scroll.dragging || scroll.decelerating) return nil;
      BOOL nudging = objc_getAssociatedObject(scroll, &twab_chipsNudgeKey) != nil;
      if (!nudging && fabs(scroll.contentOffset.y - top) >= 1) return nil;
      if (outTop) *outTop = top;
      return scroll;
    }
    return nil;
  }
  return nil;
}

// Called as Twitch updates the chips row's props: once Twitch has faded them
// out while the feed sits at its top, a nudge brings them back (Twitch fades
// them in again).
static void twab_chipsPropsUpdated(UIView *chips) {
  if (!chips || chips.layer.opacity >= 0.05) return;
  CGFloat top = 0;
  UIScrollView *scroll = twab_chipsFeedAtTop(chips, &top);
  if (!scroll) return;
  static CFAbsoluteTime last, windowStart;
  static int inWindow;
  CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
  // Twitch can fade them out again after a nudge brought them back, and it
  // sends no further updates once they're hidden: so a fade during the
  // cooldown (or mid-nudge) is retried when it ends, never dropped.
  CFTimeInterval wait = MAX(1.0 - (now - last), 0);
  if (objc_getAssociatedObject(scroll, &twab_chipsNudgeKey)) wait = MAX(wait, 0.3);
  static BOOL retryPending;
  if (wait > 0) {
    if (retryPending) return;
    retryPending = YES;
    __weak UIView *weakChips = chips;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((wait + 0.05) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
      retryPending = NO;
      twab_chipsPropsUpdated(weakChips);
    });
    return;
  }
  // Never loop: at most 6 nudges in any 10 s.
  if (now - windowStart > 10) { windowStart = now; inWindow = 0; }
  if (++inWindow > 6) return;
  last = now;
  twab_nudgeChipsVisible(scroll, top);
}

// Diagnostic: what sits at the top of the Live feed (blank space report,
// 2026-12-13). Rows' testIDs, frames and the first named views inside them.
static void twab_dumpFeedTopIn(UIView *v, int depth, NSMutableArray *out) {
  if (depth > 6 || out.count > 12) return;
  for (UIView *sub in v.subviews) {
    NSString *t = sub.accessibilityIdentifier;
    if (t.length) {
      [out addObject:[NSString stringWithFormat:@"%@ %.0f,%.0f %.0fx%.0f%@%@", t,
                      sub.frame.origin.x, sub.frame.origin.y, sub.frame.size.width, sub.frame.size.height,
                      sub.hidden ? @" hidden" : @"", sub.layer.opacity < 0.05 ? @" clear" : @""]];
      if (out.count > 12) return;
    }
    twab_dumpFeedTopIn(sub, depth + 1, out);
  }
}

static void twab_dumpFeedTop(UIView *list) {
  static int dumps;
  if (!list.window || dumps >= 4) return;
  for (UIView *sub in list.subviews) {
    if (![sub isKindOfClass:UIScrollView.class]) continue;
    dumps++;
    UIScrollView *scroll = (UIScrollView *)sub;
    os_log(OS_LOG_DEFAULT, "[TWAB-FeedTop] feed %.0fx%.0f offset %.0f inset top %.0f; hide recaps bar %d",
           scroll.bounds.size.width, scroll.bounds.size.height, scroll.contentOffset.y, scroll.contentInset.top,
           [tweakDefaults boolForKey:TWABKeyHideRecapsBar]);
    NSArray *rows = [scroll.subviews.firstObject.subviews sortedArrayUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
      return a.frame.origin.y < b.frame.origin.y ? NSOrderedAscending : a.frame.origin.y > b.frame.origin.y ? NSOrderedDescending : NSOrderedSame;
    }];
    int n = 0;
    for (UIView *row in rows) {
      if (row.frame.origin.y > scroll.contentOffset.y + scroll.bounds.size.height || n++ >= 4) break;
      NSMutableArray *inside = [NSMutableArray array];
      twab_dumpFeedTopIn(row, 0, inside);
      os_log(OS_LOG_DEFAULT, "[TWAB-FeedTop] row %{public}@ y %.0f h %.0f%{public}s: %{public}@",
             row.accessibilityIdentifier.length ? row.accessibilityIdentifier : NSStringFromClass(row.class),
             row.frame.origin.y, row.frame.size.height, row.hidden ? " hidden" : "",
             [inside componentsJoinedByString:@" | "]);
    }
    return;
  }
}

static void twab_shiftFeedRows(UIView *shelf, CGFloat height) {
  UIView *list = shelf.superview;
  while (list && ![list.accessibilityIdentifier isEqualToString:@"feed-list"]) list = list.superview;
  static int quiet;
  if (!list && height > 0 && quiet++ < 6)
    os_log(OS_LOG_DEFAULT, "[TWAB-Shelf] bar isn't inside the Live feed list (%{public}s)", shelf.window ? "on screen" : "off screen");
  BOOL sawScroll = NO;
  for (UIView *sub in list.subviews) if ([sub isKindOfClass:UIScrollView.class]) sawScroll = YES;
  if (list && !sawScroll && height > 0 && quiet++ < 6)
    os_log(OS_LOG_DEFAULT, "[TWAB-Shelf] Live feed list has no scroller yet");
  for (UIView *sub in list.subviews) {
    if (![sub isKindOfClass:UIScrollView.class]) continue;
    UIScrollView *scroll = (UIScrollView *)sub;
    objc_setAssociatedObject(scroll, &twab_feedTopKey, height > 0 ? @(height) : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIEdgeInsets inset = scroll.contentInset;
    if (inset.top == -height) return;
    inset.top = -height;
    scroll.contentInset = inset;
    if (scroll.contentOffset.y < height) scroll.contentOffset = CGPointMake(scroll.contentOffset.x, height);
    os_log(OS_LOG_DEFAULT, "[TWAB-Shelf] scrolled Live feed past bar space, %.0f", height);
    return;
  }
}

// The bar can still be 0 tall (not laid out yet) when it's first seen; the
// shift then did nothing and its space stayed as a blank gap at the top of
// Live. Try again until it has a height (up to ~3 s).
static void twab_shiftFeedRowsWhenSized(UIView *shelf, int attempt) {
  __weak UIView *weakShelf = shelf;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(attempt ? 0.25 * NSEC_PER_SEC : 0)), dispatch_get_main_queue(), ^{
    UIView *s = weakShelf;
    if (!s || ![tweakDefaults boolForKey:TWABKeyHideRecapsBar]) return;
    if (s.bounds.size.height > 0) {
      if (attempt) os_log(OS_LOG_DEFAULT, "[TWAB-Shelf] bar got its height after %d tries", attempt);
      twab_shiftFeedRows(s, s.bounds.size.height);
    } else if (attempt < 12) {
      twab_shiftFeedRowsWhenSized(s, attempt + 1);
    } else {
      os_log(OS_LOG_DEFAULT, "[TWAB-Shelf] bar still 0 tall after 3 s%{public}s", s.window ? "" : " (off screen)");
    }
  });
}

// The declutter pass doesn't always meet the bar (gap came back with no
// [TWAB-Shelf] line at all), so the Live feed also looks for it itself when
// it appears: every 0.5 s for up to 5 s.
static void twab_checkFeedShelf(UIView *list, int attempt) {
  __weak UIView *weakList = list;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    UIView *l = weakList;
    if (!l || !l.window || ![tweakDefaults boolForKey:TWABKeyHideRecapsBar]) return;
    UIView *shelf = twab_findTestID(l, @"feed-recaps-shelf-absorb", 14);
    if (shelf) {
      // Keep checking for the rest of the 5 s: the shift can fail to take
      // the first time (gap on first launch, 2026-12-13) or be undone.
      CGFloat h = shelf.bounds.size.height;
      UIScrollView *scroll = nil;
      for (UIView *sub in l.subviews) if ([sub isKindOfClass:UIScrollView.class]) { scroll = (UIScrollView *)sub; break; }
      BOOL done = h > 0 && scroll && fabs(scroll.contentInset.top + h) < 1;
      static int logs;
      if (!done && logs++ < 8)
        os_log(OS_LOG_DEFAULT, "[TWAB-Shelf] Live feed found the bar itself (%.0f tall, try %d, feed inset %.0f)",
               h, attempt, scroll ? scroll.contentInset.top : -1);
      // Shift the scroller we already have: walking up from the bar can miss
      // the list right after launch ("bar isn't inside the Live feed list").
      if (!done && h > 0 && scroll) {
        objc_setAssociatedObject(scroll, &twab_feedTopKey, @(h), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UIEdgeInsets inset = scroll.contentInset;
        inset.top = -h;
        scroll.contentInset = inset;
        if (scroll.contentOffset.y < h) scroll.contentOffset = CGPointMake(scroll.contentOffset.x, h);
        os_log(OS_LOG_DEFAULT, "[TWAB-Shelf] scrolled Live feed past bar space, %.0f (feed check)", h);
      } else if (!done) {
        twab_shiftFeedRowsWhenSized(shelf, 0);
      }
      if (attempt < 10) twab_checkFeedShelf(l, attempt + 1);
    } else if (attempt < 10) {
      twab_checkFeedShelf(l, attempt + 1);
    } else {
      static int none;
      if (none++ < 4) os_log(OS_LOG_DEFAULT, "[TWAB-Shelf] Live feed: no bar found in 5 s");
    }
  });
}

// ─── Chat text + emote scaling ──────────────────────────────────────────────
static BOOL twab_isInsideChatMessageList(UIView *view);
static CGFloat twab_chatTextScale(void);
// Both sizes are read once per launch. React Native keeps the measured size
// of chat lines it has already laid out (same text = same cached size), so a
// change mid-session gave lines measured at the old size drawn at the new
// one: small emotes and names cut off (#34). Settings says to restart.
static CGFloat twab_chatTextScale(void) {
  static CGFloat scale;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSInteger idx = [tweakDefaults integerForKey:TWABKeyChatTextScale];
    scale = idx == 1 ? 1.25 : idx == 2 ? 1.5 : 1.0;
  });
  return scale;
}

static CGFloat twab_emoteScale(void) {
  // Extra Large (2) was removed from Emote Size; a saved 2 counts as Large.
  static CGFloat scale;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    scale = [tweakDefaults integerForKey:TWABKeyChatEmoteScale] >= 1 ? 1.25 : 1.0;
  });
  return scale;
}

// Hook RCTFont to scale font size directly for chat text. We modify the `size`
// parameter rather than `scaleMultiplier` because Twitch sets allowFontScaling=false
// (scaleMultiplier=0) on chat text, bypassing the multiplier path entirely.
// Font scaling in the layout manager, for chat message lines only — both
// measurement and drawing use the scaled fonts, so text reflows correctly.
// Wide emotes: Twitch gives every emote a square slot. Emotes.x puts a
// marker (U+2063 + one U+2064 per quarter of width/height) before wide ones;
// widening that attachment makes the line leave room for the whole emote.
static void twab_widenMarkedAttachments(NSAttributedString *s) {
  NSString *str = s.string;
  if ([str rangeOfString:[NSString stringWithFormat:@"%C", (unichar)0x2063]].location == NSNotFound) return;
  NSUInteger len = str.length;
  for (NSUInteger i = 0; i < len; i++) {
    if ([str characterAtIndex:i] != 0x2063) continue;
    // U+2063 U+2062: zero-width emote, drawn over the emote before it
    // (twab_layoutZeroWidthEmote). 1pt so the view still gets laid out.
    if (i + 2 < len && [str characterAtIndex:i + 1] == 0x2062) {
      NSTextAttachment *zatt = [s attribute:NSAttachmentAttributeName atIndex:i + 2 effectiveRange:NULL];
      if ([zatt isKindOfClass:[NSTextAttachment class]] && zatt.bounds.size.height > 0) {
        CGRect zb = zatt.bounds;
        zb.size.width = 1;
        zatt.bounds = zb;
      }
      i += 2;
      continue;
    }
    NSUInteger j = i + 1, n = 0;
    while (j < len && [str characterAtIndex:j] == 0x2064) { n++; j++; }
    if (j >= len || n < 5) continue;
    NSTextAttachment *att = [s attribute:NSAttachmentAttributeName atIndex:j effectiveRange:NULL];
    if (![att isKindOfClass:[NSTextAttachment class]]) continue;
    CGRect b = att.bounds;
    if (b.size.height <= 0) continue;
    b.size.width = round(b.size.height * (CGFloat)n / 4.0);
    att.bounds = b;
    i = j;
  }
}

extern NSArray<NSValue *> *twab_sentEmoteSlots(NSString *str);
extern NSString *twab_ownDisplayName(void);

// First pointer-sized word of an ivar (the raw pointer inside a
// std::shared_ptr / std::weak_ptr), or NULL when there's no such ivar.
static void *twab_ivarWord(id obj, const char *name) {
  if (!obj) return NULL;
  Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
  if (!iv) return NULL;
  return *(void **)((uint8_t *)(__bridge void *)obj + ivar_getOffset(iv));
}

// ─── Own-line emotes by event emitter (issue #34) ───
// Your own line arrives as "<you>: U+FFFC", so a one-emote message can't be
// told apart from another by its text. But each U+FFFC carries an
// "EventEmitter" attribute (8 bytes: the emote wrapper's event emitter) and
// the mounted wrapper view (testID chat-emote-wrapper-<id>) holds the same
// pointer in _eventEmitter. Wrappers are noted as they appear; a line laid
// out again later (scrolling, rows reused) finds its exact emotes. Brand-new
// lines (wrappers not mounted yet) fall back to the typed/sent match.
extern CGFloat twab_wideRatioForEmoteId(NSString *fakeId);
static NSMutableDictionary<NSNumber *, NSArray *> *twab_emitterEmotes;  // ptr -> @[weak box, emote id]

@interface TWABWeakBox : NSObject
@property (nonatomic, weak) id obj;
@end
@implementation TWABWeakBox
@end

static void twab_noteEmoteWrapper(UIView *wrapper, NSString *eid) {
  void *ptr = twab_ivarWord(wrapper, "_eventEmitter");
  if (!ptr || !eid.length) return;
  TWABWeakBox *box = [TWABWeakBox new];
  box.obj = wrapper;
  @synchronized (TWABWeakBox.class) {
    if (!twab_emitterEmotes) twab_emitterEmotes = [NSMutableDictionary dictionary];
    twab_emitterEmotes[@((uintptr_t)ptr)] = @[box, eid];
    if (twab_emitterEmotes.count > 600) {
      // Drop entries whose view is gone or now holds another emitter.
      for (NSNumber *k in twab_emitterEmotes.allKeys) {
        UIView *v = [twab_emitterEmotes[k][0] obj];
        if (!v || (uintptr_t)twab_ivarWord(v, "_eventEmitter") != k.unsignedLongValue)
          [twab_emitterEmotes removeObjectForKey:k];
      }
    }
  }
}

// The emote id behind the U+FFFC at `i`, or nil when its wrapper isn't known.
static NSString *twab_emoteIdForAttachment(NSAttributedString *s, NSUInteger i) {
  NSData *d = [s attribute:@"EventEmitter" atIndex:i effectiveRange:NULL];
  if (![d isKindOfClass:NSData.class] || d.length != sizeof(void *)) return nil;
  void *ptr = NULL;
  [d getBytes:&ptr length:sizeof(ptr)];
  if (!ptr) return nil;
  @synchronized (TWABWeakBox.class) {
    NSArray *e = twab_emitterEmotes[@((uintptr_t)ptr)];
    UIView *v = [e[0] obj];
    // The address can be reused by a later emitter: the view must still hold it.
    if (!v || twab_ivarWord(v, "_eventEmitter") != ptr) return nil;
    return e[1];
  }
}

// Your own line: the name before ": " is yours.
static BOOL twab_isOwnChatLine(NSString *str) {
  NSString *me = twab_ownDisplayName();
  if (!me.length || [str rangeOfString:@"￼"].location == NSNotFound) return NO;
  NSMutableString *clean = [str mutableCopy];
  for (NSString *mark in @[@"⁦", @"⁧", @"⁨", @"⁩", @"‎", @"‏"])
    [clean replaceOccurrencesOfString:mark withString:@"" options:0 range:NSMakeRange(0, clean.length)];
  return [clean rangeOfString:[me stringByAppendingString:@": "] options:NSCaseInsensitiveSearch].location != NSNotFound;
}

// Issue #37: ids of emotes in your own lines, so the view sizing below can say
// what it did with them (the text slot was right but the picture stayed small).
static NSMutableSet<NSString *> *twab_ownEmoteIds;
static void twab_noteOwnEmoteId(NSString *eid) {
  @synchronized (NSNull.null) {
    if (!twab_ownEmoteIds) twab_ownEmoteIds = [NSMutableSet set];
    if (twab_ownEmoteIds.count < 200) [twab_ownEmoteIds addObject:eid];
  }
}
static void twab_logOwnEmoteView(NSString *eid, NSString *what) {
  if (!eid.length) return;
  BOOL own;
  @synchronized (NSNull.null) { own = [twab_ownEmoteIds containsObject:eid]; }
  if (!own) return;
  static NSMutableSet *said;
  if (!said) said = [NSMutableSet set];
  NSString *key = [NSString stringWithFormat:@"%@ %@", eid, what];
  if (said.count >= 40 || [said containsObject:key]) return;
  [said addObject:key];
  os_log(OS_LOG_DEFAULT, "[TWAB-Sent] own emote %{public}@ view: %{public}@", eid, what);
}

// Returns the U+FFFC indexes the typed/sent match found to be zero-width
// emotes right after another emote.
// Issue #37: a line of yours is matched to what you sent by its shape only,
// and "you: <emote>" fits every one-emote message you sent. Once a line has
// its widths, keep them for that line (keyed by its first emote's event
// emitter, which it has from its first layout) so a later message with the
// same shape (Binoculars after widepeepoHappy) can't resize it.
static NSArray<NSValue *> *twab_ownLineSlots(NSAttributedString *s) {
  NSString *str = s.string;
  NSRange colon = [str rangeOfString:@": "];
  uintptr_t key = 0;
  for (NSUInteger i = colon.location == NSNotFound ? str.length : colon.location; i < str.length && !key; i++) {
    if ([str characterAtIndex:i] != 0xFFFC) continue;
    NSData *d = [s attribute:@"EventEmitter" atIndex:i effectiveRange:NULL];
    if ([d isKindOfClass:NSData.class] && d.length == sizeof(void *)) [d getBytes:&key length:sizeof(key)];
  }
  static NSMutableDictionary<NSNumber *, NSArray *> *byLine;
  @synchronized (NSNull.null) {
    if (!byLine) byLine = [NSMutableDictionary dictionary];
    NSArray *e = key ? byLine[@(key)] : nil;
    if (e && [e[0] isEqualToString:str]) return e[1];
  }
  NSArray<NSValue *> *slots = twab_sentEmoteSlots(str);
  if (key && slots.count) {
    @synchronized (NSNull.null) {
      if (byLine.count > 400) [byLine removeAllObjects];
      byLine[@(key)] = @[str, slots];
    }
  }
  return slots;
}

static NSIndexSet *twab_widenSentAttachments(NSAttributedString *s) {
  // Exact emotes first; the typed/sent match only fills in the rest.
  NSMutableIndexSet *exact = [NSMutableIndexSet indexSet];
  NSMutableIndexSet *zeroWidth = [NSMutableIndexSet indexSet];
  if (twab_isOwnChatLine(s.string)) {
    NSString *str = s.string;
    NSRange colon = [str rangeOfString:@": "];
    for (NSUInteger i = colon.location == NSNotFound ? str.length : colon.location; i < str.length; i++) {
      if ([str characterAtIndex:i] != 0xFFFC) continue;
      NSString *eid = twab_emoteIdForAttachment(s, i);
      if (!eid) continue;
      NSTextAttachment *att = [s attribute:NSAttachmentAttributeName atIndex:i effectiveRange:NULL];
      if (![att isKindOfClass:[NSTextAttachment class]]) continue;
      CGRect b = att.bounds;
      if (b.size.height <= 0) continue;
      [exact addIndex:i];
      twab_noteOwnEmoteId(eid);
      CGFloat q = twab_wideRatioForEmoteId(eid);
      CGFloat w = q > 0 ? round(b.size.height * round(q * 4.0) / 4.0) : b.size.height;
      if (q <= 0) {
        static NSMutableSet *told;
        if (!told) told = [NSMutableSet set];
        if (told.count < 20 && ![told containsObject:eid]) {
          [told addObject:eid];
          extern NSString *twab_emoteSquareReason(NSString *fakeId);
          os_log(OS_LOG_DEFAULT, "[TWAB-Sent] own emote %{public}@ drawn square: %{public}@", eid, twab_emoteSquareReason(eid));
        }
      }
      if (fabs(b.size.width - w) > 0.5) {
        static int logs;
        if (logs < 12) {
          logs++;
          os_log(OS_LOG_DEFAULT, "[TWAB-Sent] own emote %{public}@ resized by its own width: %.0f -> %.0f (h %.0f)",
                 eid, b.size.width, w, b.size.height);
        }
        b.size.width = w;
        att.bounds = b;
      }
    }
  }
  for (NSValue *v in twab_ownLineSlots(s)) {
    NSRange r = v.rangeValue;
    if (r.location >= s.length || [exact containsIndex:r.location]) continue;
    NSTextAttachment *att = [s attribute:NSAttachmentAttributeName atIndex:r.location effectiveRange:NULL];
    if (![att isKindOfClass:[NSTextAttachment class]]) continue;
    CGRect b = att.bounds;
    if (b.size.height <= 0) continue;
    // 0 quarters: a zero-width emote (twab_joinZeroWidthAttachments).
    b.size.width = r.length ? round(b.size.height * (CGFloat)r.length / 4.0) : 1;
    att.bounds = b;
    if (!r.length) [zeroWidth addIndex:r.location];
  }
  return zeroWidth;
}

// Chat message lines are "<name>: <message>" with the name and the message
// each wrapped in invisible U+2068...U+2069 marks; other text in the app isn't.
static BOOL twab_isChatMessageLine(NSString *str) {
  static NSString *needle;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ needle = [NSString stringWithFormat:@"%C: %C", (unichar)0x2069, (unichar)0x2068]; });
  return [str rangeOfString:needle].location != NSNotFound;
}

// Emote Size makes each emote's slot in the message part bigger (width and
// height), so the text after it moves over and the row gets taller: nothing
// overlaps. twab_scaleEmoteIfNeeded then fills the slot with the emote.
// Badges sit before the name and are left alone. The same attachment can come
// through here more than once; its height marks it as already done (widening
// only ever changes the width).
static char twab_grownHeightKey;

static void twab_growEmoteSlots(NSMutableAttributedString *s, CGFloat emoteScale) {
  NSString *str = s.string;
  NSString *sep = [NSString stringWithFormat:@"%C: %C", (unichar)0x2069, (unichar)0x2068];
  NSRange cut = [str rangeOfString:sep];
  if (cut.location == NSNotFound) return;
  NSUInteger start = NSMaxRange(cut);
  if (start >= s.length) return;
  [s enumerateAttribute:NSAttachmentAttributeName inRange:NSMakeRange(start, s.length - start) options:0
             usingBlock:^(NSTextAttachment *att, NSRange range, BOOL *stop) {
    if (![att isKindOfClass:[NSTextAttachment class]]) return;
    CGRect b = att.bounds;
    NSNumber *grown = objc_getAssociatedObject(att, &twab_grownHeightKey);
    if (grown && fabs(grown.doubleValue - b.size.height) < 0.5) return;
    // Same size floor as before (badges and small icons stay put).
    if (b.size.width < 20 || b.size.height < 20) return;
    CGRect nb = CGRectMake(b.origin.x, round(b.origin.y * emoteScale),
                           round(b.size.width * emoteScale), round(b.size.height * emoteScale));
    att.bounds = nb;
    objc_setAssociatedObject(att, &twab_grownHeightKey, @(nb.size.height), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }];
}

extern BOOL twab_isZeroWidthEmoteId(NSString *fakeId);

// Zero-width emotes the chat text doesn't mark: your own lines (Twitch draws
// them from your typed text) and messages split before the zero-width flag
// was known. Once the emote views are mounted, each U+FFFC's event emitter
// names its emote: a zero-width one right after "<emote> " gets a 1pt slot
// and the space before it is kerned away, so it's laid out like a marked one
// (twab_layoutZeroWidthEmote puts it over the emote before it).
static NSAttributedString *twab_joinZeroWidthAttachments(NSAttributedString *s, NSIndexSet *known) {
  NSString *str = s.string;
  if (str.length < 3 || [str rangeOfString:@"￼"].location == NSNotFound || !twab_isChatMessageLine(str))
    return s;
  NSMutableAttributedString *out = nil;
  for (NSUInteger i = 2; i < str.length; i++) {
    if ([str characterAtIndex:i] != 0xFFFC || [str characterAtIndex:i - 1] != ' ' ||
        [str characterAtIndex:i - 2] != 0xFFFC) continue;
    NSString *eid = twab_emoteIdForAttachment(s, i);
    if (eid ? !twab_isZeroWidthEmoteId(eid) : ![known containsIndex:i]) continue;
    if (!eid) eid = @"(your message)";
    NSTextAttachment *att = [s attribute:NSAttachmentAttributeName atIndex:i effectiveRange:NULL];
    if (![att isKindOfClass:[NSTextAttachment class]] || att.bounds.size.height <= 0) continue;
    CGRect b = att.bounds;
    b.size.width = 1;
    att.bounds = b;
    UIFont *font = [s attribute:NSFontAttributeName atIndex:i - 1 effectiveRange:NULL];
    if (![font isKindOfClass:[UIFont class]]) continue;
    // The chat text scale is applied to this space's font afterwards.
    CGFloat w = [@" " sizeWithAttributes:@{NSFontAttributeName: font}].width * twab_chatTextScale();
    if (!out) out = [s mutableCopy];
    [out addAttribute:NSKernAttributeName value:@(-w) range:NSMakeRange(i - 1, 1)];
    static int logs;
    if (logs < 4) {
      logs++;
      os_log(OS_LOG_DEFAULT, "[TWAB-Emote] zero-width %{public}@ joined by its view (space %.1f)", eid, w);
    }
  }
  return out ?: s;
}

extern NSAttributedString *twab_cosmeticsApply(NSAttributedString *s);  // TWABCosmetics.m
extern void twab_cosmeticsAfterDraw(NSLayoutManager *lm, NSRange glyphs, CGPoint origin);
// Keep Deleted Messages' red highlight (TWABDeleted.m)
extern void twab_deletedDrawStart(UIView *textView);
extern void twab_deletedDrawText(NSLayoutManager *lm, NSRange glyphs, CGPoint origin);
extern void twab_deletedDrawEnd(UIView *textView);
extern void twab_deletedLayout(UIView *para);
extern void twab_deletedClear(UIView *para);

%hook NSLayoutManager
- (void)drawGlyphsForGlyphRange:(NSRange)glyphsToShow atPoint:(CGPoint)origin {
  %orig;
  twab_cosmeticsAfterDraw(self, glyphsToShow, origin);
  twab_deletedDrawText(self, glyphsToShow, origin);
}
%end

%hook RCTParagraphTextView
- (void)drawRect:(CGRect)rect {
  twab_deletedDrawStart((UIView *)self);
  %orig;
  twab_deletedDrawEnd((UIView *)self);
}
%end

static NSAttributedString *twab_chatLayoutText(NSAttributedString *orig);

static void twab_liftReplyLineLimit(NSAttributedString *s, void *paragraphAttributes) {
  if (!paragraphAttributes || *(int32_t *)paragraphAttributes != 1) return;
  if (![tweakDefaults boolForKey:TWABKeyFullReplyText]) return;
  extern BOOL twab_replyIsContextLine(NSString *s);
  if (twab_replyIsContextLine(s.string)) *(int32_t *)paragraphAttributes = 0;
}

%hook RCTTextLayoutManager
// Show Full Reply Text: the line over a reply isn't cut to one line. Twitch's
// paragraph attributes (a C++ struct, passed by address) start with the most
// lines to show; measuring reads it twice, so it's lifted on the way in.
- (TWABTextMeasurement)measureNSAttributedString:(NSAttributedString *)s paragraphAttributes:(void *)paragraphAttributes layoutContext:(TWABTextLayoutContext)layoutContext layoutConstraints:(const void *)layoutConstraints {
  twab_liftReplyLineLimit(s, paragraphAttributes);
  return %orig;
}
// Drawing gets Twitch's C++ text, so there the limit is lifted where the
// text is laid out.
- (NSTextStorage *)_textStorageAndLayoutManagerWithAttributesString:(NSAttributedString *)s paragraphAttributes:(void *)paragraphAttributes size:(CGSize)size {
  twab_liftReplyLineLimit(s, paragraphAttributes);
  return %orig;
}
- (NSAttributedString *)_nsAttributedStringFromAttributedString:(const void *)attributedString {
  NSAttributedString *laid = twab_chatLayoutText(%orig);
  // Issue #38: the viewer card's timeout rows show your lengths.
  if (laid.length && laid.length <= 12) {
    extern NSString *twab_timeoutRelabel(NSString *text);
    NSString *mine = twab_timeoutRelabel(laid.string);
    if (mine) return [[NSAttributedString alloc] initWithString:mine attributes:[laid attributesAtIndex:0 effectiveRange:NULL]];
  }
  // Paints last: the name has to be measured at its final (scaled) size.
  return laid.length && twab_isChatMessageLine(laid.string) ? twab_cosmeticsApply(laid) : laid;
}
%end

static NSAttributedString *twab_chatLayoutText(NSAttributedString *orig) {
    TWAB_PERF("chatLayoutText");
  NSAttributedString *result = twab_emoteCardLabelText(orig);
  if (result.length) {
    twab_widenMarkedAttachments(result);
    result = twab_joinZeroWidthAttachments(result, twab_widenSentAttachments(result));
  }
  CGFloat scale = twab_chatTextScale();
  CGFloat emoteScale = twab_emoteScale();
  BOOL textScaled = fabs(scale - 1.0) >= 0.01, emotesScaled = fabs(emoteScale - 1.0) >= 0.01;
  if ((!textScaled && !emotesScaled) || result.length == 0 || !twab_isChatMessageLine(result.string)) return result;

  static BOOL loggedScale;
  if (!loggedScale) {
    loggedScale = YES;
    os_log(OS_LOG_DEFAULT, "[TWAB-Chat] chat size applied: text x%.2f, emotes x%.2f", scale, emoteScale);
  }
  NSMutableAttributedString *scaled = [result mutableCopy];
  if (emotesScaled) twab_growEmoteSlots(scaled, emoteScale);
  if (!textScaled) return scaled;
  [scaled enumerateAttribute:NSFontAttributeName
                     inRange:NSMakeRange(0, scaled.length)
                     options:0
                  usingBlock:^(UIFont *font, NSRange range, BOOL *stop) {
    if (!font) return;
    // Skip attachment characters (emote/image placeholders) — scaling their
    // font disrupts inline image sizing and makes emotes disappear.
    if ([scaled attribute:NSAttachmentAttributeName atIndex:range.location effectiveRange:nil]) return;
    [scaled addAttribute:NSFontAttributeName
                   value:[font fontWithSize:font.pointSize * scale]
                   range:range];
  }];
  return scaled;
}

// The emote card's label is swapped when drawn (above); VoiceOver reads the
// view's accessibility text instead, which still said "Twitch Global Emote".
%hook RCTParagraphComponentView
- (void)layoutSubviews {
  %orig;
  twab_deletedLayout((UIView *)self);
}
- (void)prepareForRecycle {
  twab_deletedClear((UIView *)self);
  %orig;
}
- (NSString *)accessibilityLabel {
  NSString *s = %orig;
  if (!s.length || s.length > 48) return s;
  NSAttributedString *t = [[NSAttributedString alloc] initWithString:s];
  NSAttributedString *swapped = twab_emoteCardLabelText(t);
  return swapped == t ? s : swapped.string;
}
%end


// ─── Pop-ups iOS refused to show ────────────────────────────────────────────
// React Native marks a pop-up (RN Modal) as shown before asking iOS to show
// it, once. iOS refuses while another one, such as the long-press menu, is
// opening or closing; the pop-up then never appears, but its host view stays
// over the whole screen and takes every tap. Reported after deleting a chat
// message (iOS 18.7, the viewer card's sheet): the app looked frozen.
// The content lives in the pop-up's own view controller, so the host itself
// never needs touches, and a refused pop-up is closed the way a swipe would.
@interface RCTModalHostViewComponentView : UIView
- (void)presentationControllerDidAttemptToDismiss:(UIPresentationController *)controller;  // emits onRequestClose
@end

#ifdef TWAB_TEST_SERVER
BOOL twab_testRefuseModal;  // TWABTestHook.m: act as if iOS refused the next one
#endif

static void twab_checkModalShown(UIView *host, UIViewController *vc, int tries) {
  __weak UIView *weakHost = host;
  __weak UIViewController *weakVC = vc;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    RCTModalHostViewComponentView *h = (RCTModalHostViewComponentView *)weakHost;
    UIViewController *v = weakVC;
    if (!h.window || !v || v.presentingViewController) return;  // closed already, or showing
    os_log(OS_LOG_DEFAULT, "[TWAB-Modal] %{public}@ was never shown by iOS: closing it (%d)",
           h.accessibilityIdentifier.length ? h.accessibilityIdentifier : @"pop-up", tries);
#ifdef TWAB_FREEZELOG
    extern void twab_freezeNote(NSString *what);
    twab_freezeNote([NSString stringWithFormat:@"pop-up %@ was never shown by iOS: closing it (%d)",
                                               h.accessibilityIdentifier ?: @"?", tries]);
#endif
    if ([h respondsToSelector:@selector(presentationControllerDidAttemptToDismiss:)])
      [h presentationControllerDidAttemptToDismiss:nil];
    if (tries < 3) twab_checkModalShown(h, v, tries + 1);
  });
}

%hook RCTModalHostViewComponentView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
  return nil;
}
- (void)presentViewController:(UIViewController *)vc animated:(BOOL)animated completion:(void (^)(void))completion {
#ifdef TWAB_TEST_SERVER
  if (twab_testRefuseModal) {
    twab_testRefuseModal = NO;
    os_log(OS_LOG_DEFAULT, "[TWAB-Test] refused pop-up %{public}@", ((UIView *)self).accessibilityIdentifier ?: @"?");
    twab_checkModalShown((UIView *)self, vc, 1);
    return;
  }
#endif
  %orig;
  twab_checkModalShown((UIView *)self, vc, 1);
}
%end

static BOOL twab_isInsideChatMessageList(UIView *view) {
  for (UIView *v = view.superview; v; v = v.superview) {
    NSString *aid = v.accessibilityIdentifier;
    if ([aid isEqualToString:@"chat-message-list"]) return YES;
    if ([aid isEqualToString:@"theatre-portrait-layout"]) return NO;
  }
  return NO;
}

// Lets a grown emote draw past its row by unclipping the views between it
// and the chat list. Never touches the list or anything above it: unclipped,
// its rows draw over the chat box while the box resizes ("chat box goes
// blank"). An emote that isn't inside the list is left alone entirely, so a
// changed view layout in a Twitch update can't unclip the whole screen.
static void twab_unclipToChatList(UIView *view) {
  static int dumps;
  if (!twab_isInsideChatMessageList(view)) {
    if (dumps < 3) {
      dumps++;
      NSMutableString *chain = [NSMutableString string];
      for (UIView *p = view.superview; p && p != view.window; p = p.superview)
        [chain appendFormat:@" > %@[%@]", NSStringFromClass(p.class), p.accessibilityIdentifier ?: @""];
      os_log(OS_LOG_DEFAULT, "[TWAB-Box] emote outside chat list, left clipped:%{public}@", chain);
    }
    return;
  }
  for (UIView *p = view.superview; p && p != view.window; p = p.superview) {
    if ([p.accessibilityIdentifier isEqualToString:@"chat-message-list"]) break;
    if (p.clipsToBounds) p.clipsToBounds = NO;
  }
}

static void twab_scaleEmoteIfNeeded(UIView *view);

// Wide animated emotes aren't padded to square any more (see
// twab_padEmoteToSquare), so a square slot would squish them. An animated
// image view showing a wide image is switched to aspect-fit, which draws it
// letterboxed exactly as the padding did. Twitch's own animated emotes are
// square, so they're unaffected. (Checked on the image itself: wrapping RN's
// image-loaded callback to tag our images crashed on device.)
static void twab_fitTaggedEmoteImage(UIImageView *iv) {
    TWAB_PERF("fitTaggedEmoteImage");
  static Class animCls;
  if (!animCls) animCls = objc_getClass("RCTUIImageViewAnimated");
  if (!animCls || ![iv isKindOfClass:animCls]) return;
  UIImage *img = [iv respondsToSelector:@selector(animatedImage)]
      ? ((UIImage *(*)(id, SEL))objc_msgSend)(iv, @selector(animatedImage)) : nil;
  if (!img) return;  // stills keep their padding; leave them alone
  CGSize sz = img.size;
  if (sz.height <= 0 || sz.width <= sz.height * 1.1) return;
  if (iv.contentMode != UIViewContentModeScaleAspectFit) iv.contentMode = UIViewContentModeScaleAspectFit;
}


// ─── Live declutter ─────────────────────────────────────────────────────────
// Settings switches for stream-screen buttons apply to what's on screen right
// away, instead of waiting for the next stream. Hiding the channel bar applies
// live, and so does showing it again (twab_expandChannelBar undoes the masks,
// clipping and moved banners). Showing the leaderboard again waits for the
// next stream (its data was already emptied).
static void twab_applyDeclutterIn(UIView *view, NSMutableArray *regions, int depth) {
  static Class rnView;
  if (!rnView) rnView = objc_getClass("RCTViewComponentView");
  NSString *testID = view.accessibilityIdentifier;
  if (testID.length && rnView && [view isKindOfClass:rnView]) {
    BOOL barHidden = [tweakDefaults boolForKey:TWABKeyHideChannelBar];
    BOOL wasHidden = objc_getAssociatedObject(view, &twab_declutterHiddenKey) != nil;
    if ([testID isEqualToString:@"chat-message-region"]) {
      [regions addObject:view];
    } else if ([testID isEqualToString:@"feed-recaps-shelf-absorb"] ||
               (barHidden && twab_isPanelOnlyTestID(testID))) {
      // Feed shelf needs its row shift; panel buttons follow the channel bar.
    } else if ([testID isEqualToString:@"stage-inflow-metadata"]) {
      if (barHidden && !wasHidden) {
        objc_setAssociatedObject(view, &twab_declutterHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        view.hidden = YES;
      }
    } else if (twab_shouldHideTestID(testID) && twab_isSafeChatButton(view, testID)) {
      if (!wasHidden) {
        if ([testID isEqualToString:@"channel-leaderboard-strip-pressable"]) {
          static int logs;
          if (logs++ < 8) os_log(OS_LOG_DEFAULT, "[TWAB-Hide] hid leaderboard strip %.0fx%.0f (parent %.0f tall)",
                                 view.bounds.size.width, view.bounds.size.height, view.superview.bounds.size.height);
        }
        objc_setAssociatedObject(view, &twab_declutterHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        view.hidden = YES;
      }
    } else if (wasHidden && ![testID isEqualToString:@"channel-leaderboard-strip-pressable"]) {
      twab_restoreDecluttered(view);
    }
  }
  if (depth <= 0) return;
  for (UIView *sub in view.subviews) twab_applyDeclutterIn(sub, regions, depth - 1);
}

static void twab_applyDeclutterNow(void) {
  NSMutableArray *regions = [NSMutableArray array];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  for (UIWindow *window in UIApplication.sharedApplication.windows)
    twab_applyDeclutterIn(window, regions, 120);
#pragma clang diagnostic pop
  if (![tweakDefaults boolForKey:TWABKeyHideChannelBar]) twab_expandChannelBar();
  if ([tweakDefaults boolForKey:TWABKeyHideChannelBar]) {
    for (UIView *region in regions) {
      twab_collapseChannelBar(region);
      __weak UIView *weakRegion = region;
      dispatch_async(dispatch_get_main_queue(), ^{ twab_collapseChannelBar(weakRegion); });
    }
  }
  os_log(OS_LOG_DEFAULT, "[TWAB-Hide] applied settings live (%lu stream screens)",
         (unsigned long)regions.count);
}

// TWABSettingsVC.m: a stream opened, so waiting setting changes are in effect.
extern void twab_settingsStreamOpened(void);

// A chat tray button shown earlier (mid-layout it looked like more than a
// button) is hidden again once it's a plain button. Issue #29 threedogg:
// Bits stayed visible after ~1 in 4 resumes.
static void twab_rehideTrayButton(UIView *view) {
  NSString *testID = view.accessibilityIdentifier;
  if (![testID hasPrefix:@"chat-tray-button-"] || !view.window || view.bounds.size.width <= 0) return;
  if (objc_getAssociatedObject(view, &twab_declutterHiddenKey)) return;
  if (!twab_shouldHideTestID(testID) || !twab_isSafeChatButton(view, testID)) return;
  objc_setAssociatedObject(view, &twab_declutterHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  view.hidden = YES;
  static int rehides;
  if (rehides++ < 10)
    os_log(OS_LOG_DEFAULT, "[TWAB-Hide] re-hid %{public}@ (%.0fx%.0f)", testID, view.bounds.size.width, view.bounds.size.height);
}

%hook RCTViewComponentView
- (void)setAccessibilityIdentifier:(NSString *)identifier {
  %orig;
  TWAB_PERF("RCTView setAccessibilityIdentifier");
  UIView *view = (UIView *)self;
  if ([identifier isEqualToString:@"chat-message-region"]) twab_settingsStreamOpened();
  if ([identifier isEqualToString:@"channel-points-reward-grid"] ||
      [identifier isEqualToString:@"channel-points-powerups-section"] ||
      [identifier isEqualToString:@"channel-points-empty"]) {
    __weak UIView *weakPane = view;
    dispatch_async(dispatch_get_main_queue(), ^{ twab_keepPaneClipped(weakPane); });
  }
  // New buttons and banners aren't attached yet, so they're checked once they are.
  if ((twab_isPanelOnlyTestID(identifier) || [identifier isEqualToString:@"chat-top-banner-carousel"] ||
       [identifier isEqualToString:@"chat-top-of-chat"] ||
       [identifier isEqualToString:@"collaboration-cohost-button"] ||
       [identifier isEqualToString:@"collaboration-metadata"] ||
       [identifier isEqualToString:@"highlight-hype-train-expanded"]) &&
      [tweakDefaults boolForKey:TWABKeyHideChannelBar]) {
    __weak UIView *weakNew = view;
    dispatch_async(dispatch_get_main_queue(), ^{ twab_collapseChannelBar(weakNew); });
    // The shared chat pill animates in; measure it again once it's settled.
    if ([identifier hasPrefix:@"collaboration-"])
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(),
                     ^{ twab_collapseChannelBar(weakNew); });
  }
  if (twab_shouldRemoveTestID(identifier)) {
    objc_setAssociatedObject(view, &twab_declutterHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    view.hidden = YES;
    __weak UIView *weakView = view;
    dispatch_async(dispatch_get_main_queue(), ^{
      UIView *v = weakView;
      if (v) [v removeFromSuperview];
    });
    os_log(OS_LOG_DEFAULT, "[TWAB-Hide] removed %{public}@", identifier);
  } else if (twab_shouldHideTestID(identifier) && twab_isSafeChatButton(view, identifier)) {
    objc_setAssociatedObject(view, &twab_declutterHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    view.hidden = YES;
    os_log(OS_LOG_DEFAULT, "[TWAB-Hide] hid %{public}@", identifier);
  } else {
    twab_restoreDecluttered(view);
  }
}
- (void)updateLayoutMetrics:(const void *)layoutMetrics oldLayoutMetrics:(const void *)oldLayoutMetrics {
  %orig;
  TWAB_PERF("RCTView updateLayoutMetrics");
  UIView *view = (UIView *)self;
  twab_undoBarIfNeeded(view);
  // A wide emote's slot can widen after its image was laid out.
  if ([view.accessibilityIdentifier hasPrefix:@"chat-emote-wrapper-"]) {
    static Class imgCls;
    if (!imgCls) imgCls = objc_getClass("RCTImageComponentView");
    for (UIView *sub in view.subviews)
      if ([sub isKindOfClass:imgCls]) twab_scaleEmoteIfNeeded(sub);
  }
  NSString *testID = view.accessibilityIdentifier;
  if ([testID isEqualToString:@"chat-reply-inline-pill-capsule"]) {
    extern void twab_replyPillLaidOut(UIView *pill);
    twab_replyPillLaidOut(view);
  }
  // Layout can reset `hidden` from React Native's own display value. A chat
  // button that has grown into more than a button (or now holds the text
  // field) is shown again instead.
  if (objc_getAssociatedObject(view, &twab_declutterHiddenKey)) {
    if (twab_isSafeChatButton(view, testID)) {
      view.hidden = YES;
    } else {
      twab_restoreDecluttered(view);
      os_log(OS_LOG_DEFAULT, "[TWAB-Hide] %{public}@ is not just a button here (%.0fx%.0f), left visible",
             testID, view.bounds.size.width, view.bounds.size.height);
    }
  } else {
    twab_rehideTrayButton(view);
  }
  if ([testID isEqualToString:@"feed-recaps-shelf-absorb"] && [tweakDefaults boolForKey:TWABKeyHideRecapsBar]) {
    twab_shiftFeedRowsWhenSized(view, 0);
  }
  if (([testID isEqualToString:@"stage-inflow-metadata"] ||
       [testID isEqualToString:@"chat-message-region"] ||
       [testID isEqualToString:@"chat-message-list"] ||
       [testID isEqualToString:@"channel-metadata-collapsible"] ||
       twab_isPanelOnlyTestID(testID) ||
       [testID isEqualToString:@"chat-top-of-chat"] ||
       [testID isEqualToString:@"chat-top-banner-carousel"] ||
       [testID isEqualToString:@"collaboration-cohost-button"] ||
       [testID isEqualToString:@"collaboration-metadata"] ||
       [testID isEqualToString:@"highlight-hype-train-expanded"]) &&
      [tweakDefaults boolForKey:TWABKeyHideChannelBar]) {
    twab_collapseChannelBar(view);
    __weak UIView *weakView = view;
    dispatch_async(dispatch_get_main_queue(), ^{ twab_collapseChannelBar(weakView); });
  }
}
// Live page category chips fade by opacity props (see twab_chipsPropsUpdated).
- (void)updateProps:(const void *)props oldProps:(const void *)oldProps {
  %orig;
  UIView *view = (UIView *)self;
  if ([view.accessibilityIdentifier isEqualToString:@"subfeed-chips-visibility"] &&
      [tweakDefaults boolForKey:TWABKeyHideRecapsBar] && view.layer.opacity < 0.05) {
    __weak UIView *weakChips = view;
    dispatch_async(dispatch_get_main_queue(), ^{
      UIView *chips = weakChips;
      if (chips) twab_chipsPropsUpdated(chips);
    });
  }
}
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
  NSNumber *cutoff = objc_getAssociatedObject(self, &twab_touchCutoffKey);
  if (cutoff && point.y >= cutoff.doubleValue) return NO;
  return %orig || twab_pointInExtendedTop((UIView *)self, point);
}
- (void)didMoveToWindow {
  %orig;
  if (((UIView *)self).window) {
    twab_undoBarIfNeeded((UIView *)self);
    if ([((UIView *)self).accessibilityIdentifier isEqualToString:@"feed-list"]) {
      __weak UIView *weakList = (UIView *)self;
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (weakList) twab_dumpFeedTop(weakList);
      });
      twab_checkFeedShelf((UIView *)self, 0);
    }
    twab_rehideTrayButton((UIView *)self);
  }
}
- (void)prepareForRecycle {
  twab_restoreDecluttered((UIView *)self);
  extern void twab_replyPillRecycled(UIView *view);
  twab_replyPillRecycled((UIView *)self);
  if (objc_getAssociatedObject(self, &twab_unclippedKey)) {
    objc_setAssociatedObject(self, &twab_unclippedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ((UIView *)self).clipsToBounds = YES;
  }
  objc_setAssociatedObject(self, &twab_touchCutoffKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  objc_setAssociatedObject(self, &twab_touchExtensionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  objc_setAssociatedObject(self, &twab_barShiftKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  objc_setAssociatedObject(self, &twab_barCenterKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  NSString *recycledID = ((UIView *)self).accessibilityIdentifier;
  if ([recycledID isEqualToString:@"feed-recaps-shelf-absorb"]) twab_shiftFeedRows((UIView *)self, 0);
  if ([recycledID isEqualToString:@"chat-message-region"]) ((UIView *)self).layer.mask = nil;
  if ([recycledID isEqualToString:@"chat-message-list"]) {
    for (UIView *sub in ((UIView *)self).subviews) {
      if (!objc_getAssociatedObject(sub, &twab_scrollMaskKey)) continue;
      sub.layer.mask = nil;
      objc_setAssociatedObject(sub, &twab_scrollMaskKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
  }
  if (twab_isPanelOnlyTestID(recycledID)) ((UIView *)self).hidden = NO;
  %orig;
}
%end

// Stream Rewind: the Eppo flags, added to the flag overrides the native app
// hands React Native at start-up (eppoFlagOverrides, a JSON object as a
// string, read by parseHostFlagOverrides in AppCore). Whatever is already
// there is kept.
static NSDictionary *twab_dvrInjectProps(NSDictionary *props, NSString *module, const char *site) {
  if (![props isKindOfClass:NSDictionary.class] || ![tweakDefaults boolForKey:TWABKeyStreamRewind]) return props;
  id cur = props[@"eppoFlagOverrides"];
  if (!cur && !props[@"clientId"] && !props[@"appVersion"]) return props;
  NSMutableDictionary *flags = [NSMutableDictionary dictionary];
  if ([cur isKindOfClass:NSString.class] && [(NSString *)cur length]) {
    id parsed = [NSJSONSerialization JSONObjectWithData:[(NSString *)cur dataUsingEncoding:NSUTF8StringEncoding]
                                                options:0 error:nil];
    if ([parsed isKindOfClass:NSDictionary.class]) [flags addEntriesFromDictionary:parsed];
  } else if ([cur isKindOfClass:NSDictionary.class]) {
    [flags addEntriesFromDictionary:cur];
  }
  if ([flags[@"savvy-v2-ultralight"] isEqual:@YES] && [flags[@"savvy-double-tap-ultralight"] isEqual:@YES]) {
    if (cur && ![cur isKindOfClass:NSDictionary.class] && ![props[@"twabRewind"] boolValue])
      os_log(OS_LOG_DEFAULT, "[TWAB-Rewind] Twitch already turns the rewind flags on itself (%{public}@)", module ?: @"?");
    return props;  // already on
  }
  flags[@"savvy-v2-ultralight"] = @YES;
  flags[@"savvy-double-tap-ultralight"] = @YES;
  NSData *json = [NSJSONSerialization dataWithJSONObject:flags options:0 error:nil];
  NSMutableDictionary *out = [props mutableCopy];
  out[@"twabRewind"] = @YES;  // marks the overrides as ours
  out[@"eppoFlagOverrides"] = [cur isKindOfClass:NSDictionary.class]
      ? flags : ([[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] ?: @"{}");
  os_log(OS_LOG_DEFAULT, "[TWAB-Rewind] flags on for %{public}@ (%{public}s)", module ?: @"?", site);
  return out;
}

%hook RCTHost  // twab-compat: any
- (id)createSurfaceWithModuleName:(NSString *)moduleName mode:(int)mode initialProperties:(NSDictionary *)properties {
  return %orig(moduleName, mode, twab_dvrInjectProps(properties, moduleName, "host"));
}
- (id)createSurfaceWithModuleName:(NSString *)moduleName initialProperties:(NSDictionary *)properties {
  return %orig(moduleName, twab_dvrInjectProps(properties, moduleName, "host2"));
}
%end

%hook RCTFabricSurface  // twab-compat: any
- (id)initWithSurfacePresenter:(id)presenter moduleName:(NSString *)moduleName initialProperties:(NSDictionary *)properties {
  return %orig(presenter, moduleName, twab_dvrInjectProps(properties, moduleName, "surface"));
}
- (void)setProperties:(NSDictionary *)properties {
  %orig(twab_dvrInjectProps(properties, nil, "setProperties"));
}
%end

%hook RCTSurfaceHostingProxyRootView
- (void)setAppProperties:(NSDictionary *)properties {
  %orig(twab_dvrInjectProps(properties, nil, "appProperties"));
}
%end

%hook RCTEnhancedScrollView
// Hide "From Channels You Follow": Twitch scrolling the feed to its top (e.g. on a new
// category) stops below the bar's space. Finger drags and bounces are left alone.
- (void)setContentOffset:(CGPoint)offset {
  UIScrollView *scroll = (UIScrollView *)self;
  CGFloat top = [objc_getAssociatedObject(self, &twab_feedTopKey) doubleValue];
  BOOL held = top > 0 && offset.y < top && !scroll.tracking && !scroll.dragging && !scroll.decelerating;
  if (held) offset.y = top;
  %orig(offset);
}
// Hide Channel Bar: drags in the space above the message list still scroll it.
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
  return %orig || twab_pointInExtendedTop((UIView *)self, point);
}
// Hide Channel Bar: keep the message mask in place as the chat scrolls.
- (void)layoutSubviews {
  %orig;
  twab_undoBarIfNeeded((UIView *)self);
  twab_updateScrollMask((UIScrollView *)self);
}
- (void)didMoveToWindow {
  %orig;
  if (((UIView *)self).window) twab_undoBarIfNeeded((UIView *)self);
}
%end

// ─── Emote scaling ──────────────────────────────────────────────────────────
// RCTImageComponentView emote scaling. Only scale images larger than badge
// size (~18pt) so subscriber/VIP/mod badges stay at their normal size.

extern CGFloat twab_wideRatioForEmoteId(NSString *fakeId);
static char twab_wideOrigKey;

// Chat emote images carry testID "chat-emote-<id>" inside a wrapper with
// "chat-emote-wrapper-<id>".
static NSString *twab_chatEmoteId(UIView *view) {
  UIView *v = view;
  for (int k = 0; k < 3 && v; k++, v = v.superview) {
    NSString *aid = v.accessibilityIdentifier;
    if ([aid hasPrefix:@"chat-emote-wrapper-"]) return [aid substringFromIndex:19];
    if ([aid hasPrefix:@"chat-emote-"] && ![aid hasPrefix:@"chat-emote-press-"])
      return [aid substringFromIndex:11];
  }
  return nil;
}

// The text layout leaves a slot h*ratio wide for a wide emote (see
// twab_widenMarkedAttachments) but the view stays h×h at the slot's left
// edge. Grow it to a (h*ratio)-sided square centred on the line: the image
// is padded to square, so its visible part exactly fills the slot.
static void twab_restoreWideEmote(UIView *view) {
  NSArray *orig = objc_getAssociatedObject(view, &twab_wideOrigKey);
  if (!orig) return;
  objc_setAssociatedObject(view, &twab_wideOrigKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  view.bounds = [orig[0] CGRectValue];
  view.center = [orig[1] CGPointValue];
  for (UIView *sub in view.subviews)
    if ([sub isKindOfClass:[UIImageView class]]) sub.frame = view.bounds;
}

// Size the image views to the emote view's new bounds, and drop/resize the
// mask that's sized to the original square (it would crop the grown image
// to its top-left corner).
static void twab_fitEmoteImageViews(UIView *view, CGRect b) {
  for (UIView *sub in view.subviews) {
    if (![sub isKindOfClass:[UIImageView class]]) continue;
    if (!CGRectEqualToRect(sub.frame, b)) sub.frame = b;
    sub.contentMode = UIViewContentModeScaleAspectFit;
    CALayer *mask = sub.layer.mask;
    if ([mask isKindOfClass:[CAShapeLayer class]]) {
      sub.layer.mask = nil;
    } else if (mask && !CGRectEqualToRect(mask.frame, sub.layer.bounds)) {
      [CATransaction begin];
      [CATransaction setDisableActions:YES];
      mask.frame = sub.layer.bounds;
      [CATransaction commit];
    }
  }
}

extern BOOL twab_isZeroWidthEmoteId(NSString *fakeId);

static BOOL twab_hostsChatEmote(UIView *v, int depth) {
  if ([v.accessibilityIdentifier hasPrefix:@"chat-emote"]) return YES;
  if (depth <= 0) return NO;
  for (UIView *sub in v.subviews)
    if (twab_hostsChatEmote(sub, depth - 1)) return YES;
  return NO;
}

// The emote a zero-width emote goes over: the text layout gave the
// zero-width one a 1pt slot right after it, so it's the sibling emote slot
// whose right edge meets ours on the same line. Returns its rect in
// `view.superview`'s coordinates, or CGRectNull.
static CGRect twab_zeroWidthBaseRect(UIView *view) {
  UIView *level = view.superview;
  for (int k = 0; k < 4 && level.superview; k++, level = level.superview) {
    CGRect me = level.frame;
    // Normally the text layout gave us a 1pt slot right after the emote.
    // Without the marker (the message was split before the zero-width flag
    // was known) our slot is a full emote with a space before it: take the
    // emote just left of us, up to about a space's width away.
    BOOL slot = me.size.width <= 3;
    BOOL wrapper = [level.accessibilityIdentifier hasPrefix:@"chat-emote-wrapper-"];
    if (!slot && !wrapper) continue;
    UIView *best = nil;
    CGFloat bestGap = slot ? 4 : MAX(4, me.size.height * 0.6);
    for (UIView *sib in level.superview.subviews) {
      if (sib == level) continue;
      CGRect f = sib.frame;
      if (f.size.width <= 3 || f.size.height <= 0) continue;
      CGFloat gap = CGRectGetMinX(me) - CGRectGetMaxX(f);
      if (gap < -2) continue;
      gap = fabs(gap);
      CGFloat overlap = MIN(CGRectGetMaxY(f), CGRectGetMaxY(me)) - MAX(CGRectGetMinY(f), CGRectGetMinY(me));
      if (gap >= bestGap || overlap < MIN(f.size.height, me.size.height) * 0.5) continue;
      if (!twab_hostsChatEmote(sib, 2)) continue;
      best = sib;
      bestGap = gap;
    }
    if (best) return [level.superview convertRect:best.frame toView:view.superview];
    if (wrapper) break;
  }
  return CGRectNull;
}

// Zero-width ("combined") emote: centre it on the emote before it, at that
// emote's height (a wide overlay keeps its shape: the image is padded to
// square, so the square grows by its ratio).
static BOOL twab_layoutZeroWidthEmote(UIView *view, NSString *eid) {
  CGRect base = twab_zeroWidthBaseRect(view);
  NSArray *orig = objc_getAssociatedObject(view, &twab_wideOrigKey);
  if (CGRectIsNull(base) || base.size.height < 10 || base.size.height > 120) {
    static int missLogs;
    if (missLogs < 6 && view.window) {
      missLogs++;
      NSMutableArray *chain = [NSMutableArray array];
      for (UIView *v = view.superview; v && chain.count < 5; v = v.superview)
        [chain addObject:[NSString stringWithFormat:@"%@ %.0fx%.0f n=%lu",
                          v.accessibilityIdentifier.length ? v.accessibilityIdentifier : NSStringFromClass(v.class),
                          v.frame.size.width, v.frame.size.height, (unsigned long)v.superview.subviews.count]];
      os_log(OS_LOG_DEFAULT, "[TWAB-Emote] zero-width %{public}@ found no emote to go over: %{public}@",
             eid, [chain componentsJoinedByString:@" < "]);
    }
    return NO;
  }
  if (!orig) {
    orig = @[[NSValue valueWithCGRect:view.bounds], [NSValue valueWithCGPoint:view.center]];
    objc_setAssociatedObject(view, &twab_wideOrigKey, orig, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
  CGFloat q = twab_wideRatioForEmoteId(eid);
  CGFloat side = round(base.size.height * MAX(1.0, q));
  CGRect b = CGRectMake(0, 0, side, side);
  CGPoint c = CGPointMake(CGRectGetMidX(base), CGRectGetMidY(base));
  if (!CGRectEqualToRect(view.bounds, b)) view.bounds = b;
  if (!CGPointEqualToPoint(view.center, c)) view.center = c;
  twab_fitEmoteImageViews(view, b);
  twab_unclipToChatList(view);
  static int okLogs;
  if (okLogs < 4) {
    okLogs++;
    os_log(OS_LOG_DEFAULT, "[TWAB-Emote] zero-width %{public}@ placed over %.0fx%.0f emote",
           eid, base.size.width, base.size.height);
  }
  return YES;
}

// React Native measures a paragraph once per content and reuses the result:
// "you: <emote>" is the same content whichever emote it holds, so your line
// can get the emote space of an earlier one before our text layout runs
// (widepeepoHappy in Binoculars' 30 pt: issue #37). When the emote is the
// whole message nothing is to its right, so it can take its own width.
static BOOL twab_isSoloEmoteLine(UIView *slot) {
  UIView *para = slot.superview;
  for (int k = 0; k < 3 && para && ![NSStringFromClass(para.class) containsString:@"Paragraph"]; k++) para = para.superview;
  if (!para || ![para respondsToSelector:@selector(attributedText)]) return NO;
  NSString *str = [(NSAttributedString *)[para valueForKey:@"attributedText"] string];
  if (!twab_isChatMessageLine(str)) return NO;
  NSRange sep = [str rangeOfString:@"\u2069: \u2068"];
  if (sep.location == NSNotFound) return NO;
  NSUInteger emotes = 0;
  for (NSUInteger i = NSMaxRange(sep); i < str.length; i++) {
    unichar c = [str characterAtIndex:i];
    if (c == 0xFFFC) { emotes++; continue; }
    if (c == ' ' || c == 0x200E || c == 0x200F || (c >= 0x2066 && c <= 0x2069) || c == 0x200B || c == 0x034F || c == 0xDB40 ||
        (c >= 0xDC00 && c <= 0xDC7F)) continue;
    return NO;
  }
  return emotes == 1;
}

static void twab_layoutWideEmote(UIView *view) {
  NSString *zid = twab_chatEmoteId(view);
  if (twab_isZeroWidthEmoteId(zid)) {
    if (!twab_layoutZeroWidthEmote(view, zid)) twab_restoreWideEmote(view);
    return;
  }
  CGFloat q = twab_wideRatioForEmoteId(twab_chatEmoteId(view));
  NSArray *orig = objc_getAssociatedObject(view, &twab_wideOrigKey);
  CGFloat h = orig ? [orig[0] CGRectValue].size.height : view.bounds.size.height;
  // Only grow into a slot the text layout actually widened; otherwise the
  // emote would cover its neighbours.
  CGFloat slotW = view.superview.bounds.size.width;
  if (q > 1.15 && h >= 10 && h <= 80 && slotW < round(h * q) - 1 && twab_isSoloEmoteLine(view.superview)) {
    static int soloLogs;
    if (soloLogs++ < 6)
      os_log(OS_LOG_DEFAULT, "[TWAB-Emote] emote %{public}@ alone in its message: given its own width %.0f (space was %.0f)",
             twab_chatEmoteId(view), round(h * q), slotW);
    slotW = round(h * q);
  }
  if (q <= 0 || h < 10 || h > 80 || slotW < h * 1.15) {
    static int skipLogs;
    NSString *eid = twab_chatEmoteId(view);
    // A slot made wide for this emote, but no width known for the id the view
    // carries: the view and the text disagree about which emote this is.
    static int idLogs;
    if (q <= 0 && eid.length && h >= 10 && slotW > h * 1.5 && idLogs < 8 && view.window) {
      idLogs++;
      os_log(OS_LOG_DEFAULT, "[TWAB-Emote] emote view id=%{public}@ sits in a %.0f wide slot (h %.0f) but no width is known for it",
             eid, slotW, h);
    }
    twab_logOwnEmoteView(eid, [NSString stringWithFormat:@"left at %.0fx%.0f (slot %.0f wide, ratio %.2f, h %.0f)",
                                  view.bounds.size.width, view.bounds.size.height, slotW, q, h]);
    if (q > 0 && skipLogs < 6) {
      skipLogs++;
      os_log(OS_LOG_DEFAULT, "[TWAB-Emote] wide emote %{public}@ not grown: h=%.0f slot=%.0f ratio=%.2f",
             eid, h, slotW, q);
    }
    twab_restoreWideEmote(view);
    return;
  }
  if (!orig) {
    orig = @[[NSValue valueWithCGRect:view.bounds], [NSValue valueWithCGPoint:view.center]];
    objc_setAssociatedObject(view, &twab_wideOrigKey, orig, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
  CGPoint oc = [orig[1] CGPointValue];
  // Never bigger than the emote's own width: your own line can get a slot
  // sized for a different emote you sent before (issue #34: Binoculars,
  // 42x32, drawn twice its size in PauseSNIPER's 2.5-wide slot).
  CGFloat w = round(MIN(slotW, h * q * 1.05));
  if (slotW > h * q * 1.1) {
    static int bigLogs;
    if (bigLogs < 6) {
      bigLogs++;
      os_log(OS_LOG_DEFAULT, "[TWAB-Emote] wide emote %{public}@ kept to its own width: slot=%.0f h=%.0f ratio=%.2f",
             twab_chatEmoteId(view), slotW, h, q);
    }
  }
  CGRect b = CGRectMake(0, 0, w, w);
  // Emote Size made the slot taller too: centre on the slot, not on the
  // emote's original square at its top.
  CGFloat slotH = view.superview.bounds.size.height;
  CGPoint c = CGPointMake(oc.x - h / 2.0 + w / 2.0, slotH > h * 1.1 ? slotH / 2.0 : oc.y);
  if (!CGRectEqualToRect(view.bounds, b)) view.bounds = b;
  if (!CGPointEqualToPoint(view.center, c)) view.center = c;
  twab_fitEmoteImageViews(view, b);
  twab_unclipToChatList(view);
  UIView *pic = nil;
  for (NSMutableArray<UIView *> *q2 = [NSMutableArray arrayWithObject:view]; q2.count && !pic;) {
    UIView *x = q2.firstObject; [q2 removeObjectAtIndex:0];
    if ([x isKindOfClass:UIImageView.class]) pic = x; else [q2 addObjectsFromArray:x.subviews];
  }
  twab_logOwnEmoteView(twab_chatEmoteId(view), [NSString stringWithFormat:@"grown to %.0f wide (slot %.0f, ratio %.2f), picture %.0fx%.0f",
                                                 w, slotW, q, pic.frame.size.width, pic.frame.size.height]);
}

static void twab_scaleEmoteIfNeeded(UIView *view) {
    TWAB_PERF("scaleEmoteIfNeeded");
  for (UIView *sub in view.subviews)
    if ([sub isKindOfClass:[UIImageView class]]) twab_fitTaggedEmoteImage((UIImageView *)sub);
  UIView *wrapper = view.superview;
  if ([wrapper.accessibilityIdentifier hasPrefix:@"chat-emote-wrapper-"])
    twab_noteEmoteWrapper(wrapper, [wrapper.accessibilityIdentifier substringFromIndex:19]);
  twab_layoutWideEmote(view);
  if (!view.window) return;
  CGFloat totalScale = twab_emoteScale();
  if (fabs(totalScale - 1.0) < 0.01) {
    view.transform = CGAffineTransformIdentity;
    return;
  }
  CGSize sz = view.bounds.size;
  BOOL small = sz.width < 20 || sz.height < 20;
  BOOL inList = !small && twab_isInsideChatMessageList(view);
  if (small || !inList) {
    // Issue #29: your own sent 7TV/BTTV/FFZ emotes looked smaller than the
    // same emote from others, about Emote Size's 1.25. Log chat emotes we skip
    // (first few) with the view chain, to see which check they miss.
    static int skipLogs;
    NSString *eid = twab_chatEmoteId(view);
    if (eid && skipLogs < 8) {
      skipLogs++;
      NSMutableArray *chain = [NSMutableArray array];
      for (UIView *v = view.superview; v && chain.count < 14; v = v.superview)
        [chain addObject:v.accessibilityIdentifier.length ? v.accessibilityIdentifier : NSStringFromClass(v.class)];
      os_log(OS_LOG_DEFAULT, "[TWAB-Emote] emote %{public}@ not resized (%{public}s, %.0fx%.0f) via %{public}@",
             eid, small ? "small" : "outside chat list", sz.width, sz.height,
             [chain componentsJoinedByString:@" < "]);
    }
    return;
  }
  // A wide emote already fills its (grown) slot: twab_layoutWideEmote.
  if (objc_getAssociatedObject(view, &twab_wideOrigKey)) {
    view.transform = CGAffineTransformIdentity;
    return;
  }
  // Fill the slot the text layout grew (twab_growEmoteSlots): scale to its
  // height, centred on it. If the slot hasn't grown (yet), stay normal size
  // rather than cover the text around it.
  UIView *slot = view.superview;
  CGSize ss = slot.bounds.size;
  if (ss.height < sz.height * 1.1 || ss.height > sz.height * 2) {
    view.transform = CGAffineTransformIdentity;
    return;
  }
  CGFloat k = ss.height / sz.height;
  CGPoint c = view.center;
  view.transform = CGAffineTransformMake(k, 0, 0, k, ss.width / 2.0 - c.x, ss.height / 2.0 - c.y);
  twab_unclipToChatList(view);
}

%hook RCTImageComponentView
- (void)didMoveToWindow {
  %orig;
  twab_scaleEmoteIfNeeded((UIView *)self);
  twab_emoteCardImageUpdate((UIView *)self);
}
- (void)updateLayoutMetrics:(const void *)layoutMetrics oldLayoutMetrics:(const void *)oldLayoutMetrics {
  twab_restoreWideEmote((UIView *)self);
  %orig;
  twab_scaleEmoteIfNeeded((UIView *)self);
  twab_emoteCardImageUpdate((UIView *)self);
}
- (void)updateProps:(const void *)props oldProps:(const void *)oldProps {
  %orig;
  twab_scaleEmoteIfNeeded((UIView *)self);
  twab_emoteCardImageUpdate((UIView *)self);
}
- (void)updateState:(const void *)state oldState:(const void *)oldState {
  %orig;
  twab_scaleEmoteIfNeeded((UIView *)self);
  twab_emoteCardImageUpdate((UIView *)self);
}
- (void)layoutSubviews {
  %orig;
  twab_scaleEmoteIfNeeded((UIView *)self);
  twab_emoteCardImageUpdate((UIView *)self);
}
- (void)prepareForRecycle {
  UIView *v = (UIView *)self;
  v.transform = CGAffineTransformIdentity;
  twab_restoreWideEmote(v);
  twab_emoteCardImageReset(v);
  %orig;
}
%end

// ─── Animated emotes in sync ────────────────────────────────────────────────
// Browsers (and so the 7TV/BTTV/FFZ extensions) play every copy of the same
// animated image from one clock, so a wall of the same emote moves together.
// React Native gives each image view its own timeline starting when it
// appeared. Before each display-link tick, set the view's frame position from
// a shared clock instead: the frame the image would be on if it had been
// playing since boot, looped. RN's own tick then lands on that frame.
@interface RCTUIImageViewAnimated : UIImageView
@property (nonatomic, strong) UIImage *animatedImage;
@property (nonatomic, assign) NSUInteger totalFrameCount;
@property (nonatomic, assign) NSUInteger currentFrameIndex;
@property (nonatomic, assign) NSTimeInterval currentTime;
@property (nonatomic, assign) BOOL bufferMiss;
@end

static char twab_animEndsKey;

// Cumulative end time of each frame (last = loop length), kept on the image
// as a plain double array (this runs every screen refresh for every animated
// emote on screen, so no boxed numbers or linear scans).
static NSData *twab_animFrameEnds(UIImage *img, NSUInteger n) {
  NSData *ends = objc_getAssociatedObject(img, &twab_animEndsKey);
  if (ends.length == n * sizeof(double)) return ends;
  SEL durSel = sel_registerName("animatedImageDurationAtIndex:");
  if (![img respondsToSelector:durSel]) return nil;
  NSMutableData *m = [NSMutableData dataWithLength:n * sizeof(double)];
  double *e = m.mutableBytes, total = 0;
  for (NSUInteger i = 0; i < n; i++) {
    double d = ((NSTimeInterval (*)(id, SEL, NSUInteger))objc_msgSend)(img, durSel, i);
    total += d > 0 ? d : 0.1;
    e[i] = total;
  }
  objc_setAssociatedObject(img, &twab_animEndsKey, m, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  return m;
}

// The Emotes setting, re-read at most once a second instead of on every
// refresh of every animated view.
static BOOL twab_emotesOnCached(void) {
  static BOOL on;
  static CFTimeInterval checked;
  CFTimeInterval now = CACurrentMediaTime();
  if (now - checked > 1.0) {
    checked = now;
    on = [tweakDefaults boolForKey:TWABKeyEmotesEnabled];
  }
  return on;
}

static void twab_syncAnimatedFrame(RCTUIImageViewAnimated *v, CADisplayLink *link) {
    TWAB_PERF("syncAnimatedFrame");
  if (!twab_emotesOnCached()) return;
  // A frame not decoded yet: RN waits for it; resync once it's there.
  if (v.bufferMiss) return;
  NSUInteger n = v.totalFrameCount;
  UIImage *img = v.animatedImage;
  if (n < 2 || !img) return;
  NSData *endsData = twab_animFrameEnds(img, n);
  if (!endsData) return;
  const double *ends = endsData.bytes;
  double total = ends[n - 1];
  if (total <= 0) return;
  double toNext = link.targetTimestamp - CACurrentMediaTime();  // what RN adds this tick
  double t = fmod(link.targetTimestamp, total);
  // First frame whose end is past t.
  NSUInteger lo = 0, hi = n - 1;
  while (lo < hi) {
    NSUInteger mid = (lo + hi) / 2;
    if (ends[mid] <= t) lo = mid + 1; else hi = mid;
  }
  NSUInteger i = lo;
  double offset = t - (i ? ends[i - 1] : 0);
  if (v.currentFrameIndex == i) {
    v.currentTime = offset - toNext;  // RN adds toNext, stays on frame i
  } else {
    // Put it on the frame before, due now: RN steps onto frame i at offset.
    NSUInteger prev = (i + n - 1) % n;
    double prevDur = ends[prev] - (prev ? ends[prev - 1] : 0);
    v.currentFrameIndex = prev;
    v.currentTime = prevDur + offset - toNext;
  }
}

%hook RCTUIImageViewAnimated
- (void)setImage:(UIImage *)image {
  %orig;
  twab_fitTaggedEmoteImage((UIImageView *)self);
}
- (void)displayDidRefresh:(CADisplayLink *)link {
  twab_syncAnimatedFrame((RCTUIImageViewAnimated *)self, link);
  %orig;
}
// RN never sets a frame rate, and Twitch opts into 120 Hz, so every animated
// image on screen woke 120 times a second. Animated emotes change frame at
// most 50 times a second (20 ms delays), so 60 shows them the same at half
// the wake-ups. Video and scrolling keep their own rate.
- (CADisplayLink *)displayLink {
  CADisplayLink *link = %orig;
  if (@available(iOS 15.0, *)) {
    if (link && link.preferredFrameRateRange.maximum != 60) {
      static dispatch_once_t once;
      dispatch_once(&once, ^{
        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] animated images refresh at up to 60/s (screen max %ld/s)",
               (long)UIScreen.mainScreen.maximumFramesPerSecond);
      });
      link.preferredFrameRateRange = CAFrameRateRangeMake(30, 60, 60);
    }
  }
  return link;
}
%end

// React Native decodes a still image down to the size its view has when the
// load starts. A wide emote's view starts as the h×h slot and is grown
// afterwards (twab_layoutWideEmote), so the small bitmap was stretched:
// blurry wide stills, while animated ones (never downscaled) stayed sharp
// (issue #29). Our emotes are requested with no target size, so RN decodes
// them at the file's full size (64 px tall at 2x; tiny in memory).
// React Native keeps decoded images in RCTImageCache only for HTTP responses
// whose headers allow it (Cache-Control / Expires / Last-Modified). Emotes
// served from our disk copy come back as plain file responses, so they were
// never cached: every time an emote appeared in chat it was read from disk and
// decoded again (about 8,000 times an hour in one busy chat). Give those a
// cacheable HTTP response so RN keeps the decoded image like a CDN one.
_Atomic unsigned long twab_emoteDiskServes, twab_emoteCacheable, twab_emoteDiskUnique, twab_emoteDiskMaxReads;
_Atomic unsigned long twab_rnCacheAsked, twab_rnCacheHitRN, twab_rnCacheHitOurs;
static NSCache *twab_rnEmoteCache(void) {
  static NSCache *c;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    c = [NSCache new];
    c.totalCostLimit = 24 * 1024 * 1024;  // first-frame bytes; ~1,500 chat-size emotes
  });
  return c;
}
// Reload Emotes: drop our decoded copies so chat fetches the images again.
void twab_rnEmoteCacheClear(void) { [twab_rnEmoteCache() removeAllObjects]; }
%hook RCTImageCache
- (void)addImageToCache:(UIImage *)image URL:(NSString *)url size:(CGSize)size scale:(CGFloat)scale
             resizeMode:(NSInteger)resizeMode response:(NSURLResponse *)response {
  static NSString *dir;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ dir = twab_chatEmoteImageDir(); });
  if (response.URL.isFileURL && dir && [response.URL.path hasPrefix:dir] &&
      ![response isKindOfClass:NSHTTPURLResponse.class]) {
    static NSDateFormatter *fmt;
    static dispatch_once_t fOnce;
    dispatch_once(&fOnce, ^{
      fmt = [NSDateFormatter new];
      fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
      fmt.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"GMT"];
      fmt.dateFormat = @"EEE, dd MMM yyyy HH:mm:ss zzz";
    });
    NSString *date;
    @synchronized (fmt) { date = [fmt stringFromDate:[NSDate date]]; }
    NSHTTPURLResponse *cacheable = [[NSHTTPURLResponse alloc] initWithURL:response.URL statusCode:200 HTTPVersion:@"HTTP/1.1"
        headerFields:@{@"Date": date, @"Cache-Control": @"public, max-age=86400"}];
    if (cacheable) { response = cacheable; atomic_fetch_add(&twab_emoteCacheable, 1); }
    // RN still read the same file up to 101 times in 3.5 min after this
    // (2026-12-10), so keep the decoded image ourselves as well.
    if (image && url) {
      CGSize px = image.size;
      NSUInteger cost = (NSUInteger)(px.width * px.height * image.scale * image.scale * 4);
      [twab_rnEmoteCache() setObject:image forKey:url cost:cost ?: 1];
    }
  }
  %orig(image, url, size, scale, resizeMode, response);
}

- (UIImage *)imageForUrl:(NSString *)url size:(CGSize)size scale:(CGFloat)scale resizeMode:(NSInteger)resizeMode {
  UIImage *img = %orig;
  if (!url) return img;
  UIImage *ours = [twab_rnEmoteCache() objectForKey:url];
  if (!ours) return img;  // not a disk-served emote
  atomic_fetch_add(&twab_rnCacheAsked, 1);
  if (img) { atomic_fetch_add(&twab_rnCacheHitRN, 1); return img; }
  atomic_fetch_add(&twab_rnCacheHitOurs, 1);
  return ours;
}
%end

%hook RCTImageLoader
- (id)loadImageWithURLRequest:(NSURLRequest *)request size:(CGSize)size scale:(CGFloat)scale
                      clipped:(BOOL)clipped resizeMode:(NSInteger)resizeMode priority:(NSInteger)priority
                  attribution:(const void *)attribution progressBlock:(id)progress
             partialLoadBlock:(id)partial completionBlock:(id)completion {
  NSURL *u = request.URL;
  NSArray<NSString *> *parts = u.pathComponents;
  if (size.width > 0 && [u.host hasSuffix:@"jtvnw.net"] && [u.path containsString:@"emoticons/v2/"] &&
      parts.count > 3 && parts[3].longLongValue >= 9000000000LL) {
    static int logs;
    if (logs++ < 3)
      os_log(OS_LOG_DEFAULT, "[TWAB-Emote] decoding emote %{public}@ at full size (view asked for %.0fx%.0f)",
             parts[3], size.width, size.height);
    size = CGSizeZero;
  }
  return %orig(request, size, scale, clipped, resizeMode, priority, attribution, progress, partial, completion);
}
%end

// ─── Wide emotes in VOD chat replay ─────────────────────────────────────────
// Replay is drawn natively: each emote is a MessageStringImageDataAttachment
// given a square slot. Wide 3rd-party emotes arrive padded to square (see
// twab_padEmoteToSquare), so the padding rows tell us the real shape: crop
// them off and widen the slot to match.

// Height/width of the visible band of `img` (rows with any alpha, across all
// frames), or 0 if the image isn't square-padded wide.
static CGFloat twab_bandFraction(UIImage *img, CGRect *bandOut) {
  NSArray<UIImage *> *frames = img.images.count ? img.images : @[img];
  CGImageRef first = frames.firstObject.CGImage;
  if (!first) return 0;
  size_t w = CGImageGetWidth(first), h = CGImageGetHeight(first);
  // Twitch's own emotes come at exactly 112 px; ours are any other size.
  if (!w || !h || w != h || w == 112 || w > 1024) return 0;
  uint8_t *px = malloc(w * h * 4);
  if (!px) return 0;
  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
  size_t top = h, bottom = 0;
  NSUInteger step = MAX((NSUInteger)1, frames.count / 12);
  for (NSUInteger fi = 0; fi < frames.count; fi += step) {
    CGImageRef cg = frames[fi].CGImage;
    if (!cg || CGImageGetWidth(cg) != w || CGImageGetHeight(cg) != h) continue;
    memset(px, 0, w * h * 4);
    CGContextRef ctx = CGBitmapContextCreate(px, w, h, 8, w * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    if (!ctx) continue;
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cg);
    CGContextRelease(ctx);
    for (size_t y = 0; y < h; y++) {
      const uint8_t *row = px + y * w * 4;
      for (size_t x = 0; x < w; x++) if (row[x * 4 + 3]) { if (y < top) top = y; if (y > bottom) bottom = y; break; }
    }
  }
  CGColorSpaceRelease(cs);
  free(px);
  if (top >= bottom) return 0;
  size_t bandH = bottom - top + 1;
  // Padding is centred: the band must sit in the middle (±2 px).
  long gapTop = (long)top, gapBottom = (long)(h - 1 - bottom);
  if (labs(gapTop - gapBottom) > 2) return 0;
  CGFloat frac = (CGFloat)bandH / (CGFloat)h;
  if (frac > 0.8) return 0;  // ratio under 1.25: leave square
  if (bandOut) *bandOut = CGRectMake(0, top, w, bandH);
  return frac;
}

// Replay's MessageStringView lays the text out with TextKit (emotes are
// plain NSTextAttachments with square bounds) and draws each emote in an
// ImageAttachmentLayer that stretches the image to the slot.

static char twab_layerShapeKey;

// Wide ratio of `img` (0 = not wide) and the part of it to show (unit rect).
static CGFloat twab_layerImageShape(CALayer *layer, CGImageRef img, CGRect *unitOut) {
  size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
  if (!w || !h) return 0;
  NSArray *cached = objc_getAssociatedObject(layer, &twab_layerShapeKey);
  if (cached && [cached[0] unsignedLongValue] == w && [cached[1] unsignedLongValue] == h) {
    if (unitOut) *unitOut = [cached[3] CGRectValue];
    return [cached[2] doubleValue];
  }
  CGFloat q = 0;
  CGRect unit = CGRectMake(0, 0, 1, 1);
  if ((CGFloat)w / h >= 1.25) {
    q = (CGFloat)w / h;
  } else {
    CGRect band = CGRectZero;
    CGFloat frac = twab_bandFraction([UIImage imageWithCGImage:img], &band);
    if (frac > 0) { q = 1.0 / frac; unit = CGRectMake(0, band.origin.y / h, 1, band.size.height / h); }
  }
  q = fmin(q, 6.0);
  objc_setAssociatedObject(layer, &twab_layerShapeKey,
      @[@(w), @(h), @(q), [NSValue valueWithCGRect:unit]], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  if (unitOut) *unitOut = unit;
  return q;
}

// The image itself is on a sublayer (static or animated) of the
// ImageAttachmentLayer; the attachment layer's frame is the text slot.
static CGSize twab_slotTextSize(CALayer *slot);

static void twab_fixZeroWidthLayers(CALayer *msl, const char *via);

static void twab_replayLayerGotImage(CALayer *imgLayer, id contents) {
  static Class attCls;
  if (!attCls) attCls = objc_getClass("_TtC6Twitch20ImageAttachmentLayer");
  if (!contents || CFGetTypeID((__bridge CFTypeRef)contents) != CGImageGetTypeID()) return;
  CALayer *slot = nil;
  int k = 0;
  for (CALayer *l = imgLayer; l && k < 4; l = l.superlayer, k++)
    if ([l isKindOfClass:attCls]) { slot = l; break; }
  if (!slot) return;
  twab_fixZeroWidthLayers(slot.superlayer, "image");
  CGRect unit = CGRectMake(0, 0, 1, 1);
  CGFloat q = twab_layerImageShape(imgLayer, (__bridge CGImageRef)contents, &unit);
  if (q <= 0) return;
  CGRect sf = slot.frame;
  CGSize text = sf.size.height > 16 ? twab_slotTextSize(slot) : CGSizeZero;
  if (text.width > sf.size.width + 0.5 || text.height > sf.size.height + 1.5)
    slot.frame = sf;  // runs through the setFrame: hook below, which resizes it
  if (!CGRectEqualToRect(imgLayer.contentsRect, unit)) {
    // No implicit animation: it would copy Twitch's Swift layer for the
    // presentation tree, which Twitch's layer class traps on.
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    imgLayer.contentsRect = unit;
    [CATransaction commit];
  }
}

extern NSString *twab_replayLineKey(NSString *name, NSUInteger emoteCount, NSString *text);
extern NSArray<NSString *> *twab_replayEmoteIds(NSString *key);

// Give a replay emote its real width the first time TextKit lays the line
// out: find the line's "name: " prefix, count which emote in the message this
// attachment is, and look it up in what Emotes.x recorded for that comment.
static CGFloat twab_replayAttachmentRatioAt(NSString *str, NSUInteger idx, BOOL *found, NSString **idOut) {
  if (idx >= str.length || [str characterAtIndex:idx] != 0xFFFC) return 0;
  if ([str rangeOfString:@"⁩"].location != NSNotFound) return 0;  // RN live chat line
  NSRange colon = [str rangeOfString:@": "];
  if (colon.location == NSNotFound || idx < NSMaxRange(colon)) return 0;
  NSUInteger nameEnd = colon.location, nameStart = nameEnd;
  while (nameStart > 0) {
    unichar c = [str characterAtIndex:nameStart - 1];
    if (c == ' ' || c == 0xFFFC || c == 0xFEFF) break;
    nameStart--;
  }
  if (nameStart == nameEnd) return 0;
  NSString *name = [str substringWithRange:NSMakeRange(nameStart, nameEnd - nameStart)];
  NSUInteger msgStart = NSMaxRange(colon);
  NSString *msg = [str substringFromIndex:msgStart];
  NSUInteger total = 0, k = 0;
  for (NSUInteger i = msgStart; i < str.length; i++) {
    if ([str characterAtIndex:i] != 0xFFFC) continue;
    if (i < idx) k++;
    total++;
  }
  NSString *key = twab_replayLineKey(name, total, msg);
  NSArray<NSString *> *ids = twab_replayEmoteIds(key);
  if (!ids) return 0;
  if (found) *found = YES;
  if (idOut && k < ids.count) *idOut = ids[k];
  return k < ids.count ? twab_wideRatioForEmoteId(ids[k]) : 0;
}

// Is the character at idx inside the message part ("name: <here>") of a
// replay line? RN live chat lines are excluded (they carry U+2069).
static BOOL twab_replayIdxInMessage(NSString *str, NSUInteger idx) {
  if (idx >= str.length) return NO;
  if ([str rangeOfString:@"⁩"].location != NSNotFound) return NO;
  NSRange colon = [str rangeOfString:@": "];
  return colon.location != NSNotFound && idx >= NSMaxRange(colon);
}

// On a replay NSTextAttachment: the zero-width emote's ratio (>= 1).
static char twab_replayZeroWidthKey;
extern BOOL twab_isZeroWidthEmoteId(NSString *fakeId);

%hook NSTextAttachment
- (CGRect)attachmentBoundsForTextContainer:(NSTextContainer *)tc proposedLineFragment:(CGRect)frag
                             glyphPosition:(CGPoint)pos characterIndex:(NSUInteger)idx {
  // Decide once per attachment: Twitch measures a line and draws it in
  // separate passes, and both must agree on every emote's size.
  static char decidedKey, baseKey;
  NSValue *decided = objc_getAssociatedObject(self, &decidedKey);
  if (decided) return decided.CGRectValue;
  // Twitch's own size, from before we changed the attachment's bounds, so a
  // later pass never scales an already scaled emote again.
  NSValue *base = objc_getAssociatedObject(self, &baseKey);
  CGRect r = base ? base.CGRectValue : %orig;
  if (!base && r.size.height > 0) objc_setAssociatedObject(self, &baseKey, [NSValue valueWithCGRect:r], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  if (r.size.height <= 0 || fabs(r.size.width - r.size.height) > 1) return r;
  NSString *str = [tc.layoutManager.textStorage.string copy];
  if (!str.length) return r;
  BOOL found = NO;
  NSString *rid = nil;
  CGFloat q = twab_replayAttachmentRatioAt(str, idx, &found, &rid);
  BOOL inMsg = twab_replayIdxInMessage(str, idx);
  // Zero-width emote joined to the emote before it (Emotes.x put U+2060 in
  // place of the space): 1pt slot; its image layer goes over that emote.
  // Twitch puts its own spacing around emotes, so: only spacing characters
  // between this emote and the one before.
  BOOL zw = NO;
  if (rid.length && twab_isZeroWidthEmoteId(rid)) {
    NSMutableString *between = [NSMutableString string];
    NSUInteger j = idx;
    while (j > 0) {
      unichar c = [str characterAtIndex:j - 1];
      if (c == 0xFFFC) { zw = YES; break; }
      if (!(c == ' ' || c == 0xFEFF || c == 0x2060 || c == 0x200B || c == 0x00A0 || c == 0x200E || c == 0x200F)) break;
      if (between.length < 40) [between appendFormat:@"%04X ", c];
      j--;
    }
    static int zwLogs;
    if (!zw && zwLogs < 6) {
      zwLogs++;
      os_log(OS_LOG_DEFAULT, "[TWAB-Emote] replay zero-width %{public}@ in a line: %{public}s, between it and the emote before: %{public}@",
             rid, zw ? "joined" : "after text", between.length ? between : @"nothing");
    }
  }
  CGRect out = r;
  if (q > 0) out.size.width = round(r.size.height * q);
  // Emote Size: emotes (26 pt; badges are 18) in the message part grow before
  // the line is measured, so the line itself gets taller and nothing overlaps.
  CGFloat scale = (inMsg && r.size.height > 20) ? twab_emoteScale() : 1;
  static CGFloat loggedReplayScale;  // logs again when the setting changes
  if (inMsg && r.size.height > 20 && scale != loggedReplayScale) {
    loggedReplayScale = scale;
    // Replay chat draws a burst of lines at once, which the log drops; say it after.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      os_log(OS_LOG_DEFAULT, "[TWAB-Chat] replay emote size x%.2f", scale);
    });
  }
  if (scale > 1.01) {
    out.size.width = round(out.size.width * scale);
    out.size.height = round(r.size.height * scale);
    out.origin.y = round(r.origin.y * scale);
  }
  if (zw) {
    objc_setAssociatedObject(self, &twab_replayZeroWidthKey, @(MAX(1.0, q)), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    out.size.width = 1;
    static int logs;
    if (logs < 4) {
      logs++;
      twab_featureWorked(@"combined-emotes-replay");
      os_log(OS_LOG_DEFAULT, "[TWAB-Emote] replay zero-width %{public}@ joined to the emote before it", rid);
    }
  }
  // Only lock in an answer once the line is recognised (a measuring pass
  // can see the text without its "name: " prefix).
  if (found)
    objc_setAssociatedObject(self, &decidedKey, [NSValue valueWithCGRect:out], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  if (!CGRectEqualToRect(out, r)) {
    // Twitch sizes the emote's image layer from the attachment's own bounds.
    NSTextAttachment *me = (NSTextAttachment *)self;
    if (me.bounds.size.height > 0) me.bounds = out;
  }
  return out;
}
%end

static id twab_ivarObj(id obj, const char *name) {
  if (!obj) return nil;
  Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
  return iv ? object_getIvar(obj, iv) : nil;
}

// The attachment drawn by `slot`: the Nth image layer in a line draws the
// Nth attachment (whose bounds the hook above set). `prevOut`: the one before.
static NSTextAttachment *twab_slotAttachment(CALayer *slot, NSTextAttachment **prevOut) {
  static Class attCls;
  if (!attCls) attCls = objc_getClass("_TtC6Twitch20ImageAttachmentLayer");
  CALayer *msl = slot.superlayer;
  if (!msl) return nil;
  NSUInteger idx = 0;
  BOOL found = NO;
  for (CALayer *l in msl.sublayers) {
    if (![l isKindOfClass:attCls]) continue;
    if (l == slot) { found = YES; break; }
    idx++;
  }
  if (!found) return nil;
  id engine = twab_ivarObj(msl, "$__lazy_storage_$_layoutEngine");
  NSLayoutManager *lm = twab_ivarObj(engine, "layoutManager");
  if (![lm isKindOfClass:NSLayoutManager.class]) return nil;
  NSTextStorage *ts = lm.textStorage;
  __block NSUInteger n = 0;
  __block NSTextAttachment *hit = nil, *prev = nil;
  [ts enumerateAttribute:NSAttachmentAttributeName inRange:NSMakeRange(0, ts.length) options:0
              usingBlock:^(NSTextAttachment *att, NSRange r, BOOL *stop) {
    if (![att isKindOfClass:NSTextAttachment.class]) return;
    if (n++ != idx) { prev = att; return; }
    hit = att;
    *stop = YES;
  }];
  if (prevOut) *prevOut = hit ? prev : nil;
  return hit;
}

static CGSize twab_slotTextSize(CALayer *slot) {
  NSTextAttachment *att = twab_slotAttachment(slot, NULL);
  return att ? att.bounds.size : CGSizeZero;
}

// Zero-width emotes: Twitch places each emote layer at its slot with its
// own square size, and doesn't place the line's layers again after the
// zero-width one got its 1pt slot. So after anything touches a line's
// layers, move each zero-width emote's layer over the emote before it.
static BOOL twab_fixingZeroWidth;

static void twab_fixZeroWidthLayers(CALayer *msl, const char *via) {
  if (!msl || twab_fixingZeroWidth) return;
  static Class attCls;
  if (!attCls) attCls = objc_getClass("_TtC6Twitch20ImageAttachmentLayer");
  id engine = twab_ivarObj(msl, "$__lazy_storage_$_layoutEngine");
  NSLayoutManager *lm = twab_ivarObj(engine, "layoutManager");
  if (![lm isKindOfClass:NSLayoutManager.class]) return;
  NSTextStorage *ts = lm.textStorage;
  NSMutableArray<NSTextAttachment *> *atts = [NSMutableArray array];
  __block BOOL any = NO;
  [ts enumerateAttribute:NSAttachmentAttributeName inRange:NSMakeRange(0, ts.length) options:0
              usingBlock:^(NSTextAttachment *att, NSRange r, BOOL *stop) {
    if (![att isKindOfClass:NSTextAttachment.class]) return;
    [atts addObject:att];
    if (objc_getAssociatedObject(att, &twab_replayZeroWidthKey)) any = YES;
  }];
  if (!any) return;
  NSMutableArray<CALayer *> *layers = [NSMutableArray array];
  for (CALayer *l in msl.sublayers) if ([l isKindOfClass:attCls]) [layers addObject:l];
  if (layers.count != atts.count) {
    static int countLogs;
    if (layers.count && countLogs < 4) {
      countLogs++;
      os_log(OS_LOG_DEFAULT, "[TWAB-Emote] replay zero-width: %lu emote layers for %lu attachments (%{public}s), left alone",
             (unsigned long)layers.count, (unsigned long)atts.count, via);
    }
    return;
  }
  for (NSUInteger i = 1; i < atts.count; i++) {
    NSNumber *zq = objc_getAssociatedObject(atts[i], &twab_replayZeroWidthKey);
    if (!zq) continue;
    CGRect base = layers[i - 1].frame;
    if (base.size.width <= 3 || base.size.height <= 3) continue;
    CGFloat zh = base.size.height, zw = round(zh * zq.doubleValue);
    CGRect f = CGRectMake(round(CGRectGetMidX(base) - zw / 2.0), round(CGRectGetMidY(base) - zh / 2.0), zw, zh);
    if (CGRectEqualToRect(layers[i].frame, f)) continue;
    twab_fixingZeroWidth = YES;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layers[i].frame = f;
    [CATransaction commit];
    twab_fixingZeroWidth = NO;
    static int logs;
    if (logs < 4) {
      logs++;
      os_log(OS_LOG_DEFAULT, "[TWAB-Emote] replay zero-width layer placed over %.0fx%.0f emote (%{public}s)",
             base.size.width, base.size.height, via);
    }
  }
}

%hook _TtC6Twitch20ImageAttachmentLayer
- (void)setFrame:(CGRect)frame {
  if (twab_fixingZeroWidth) { %orig; return; }
  CGFloat h = frame.size.height;
  CGSize want = h > 16 ? twab_slotTextSize((CALayer *)self) : CGSizeZero;
  BOOL wider = want.width > frame.size.width + 0.5 && want.width > want.height * 1.15 &&
               fabs(want.height - h) < 1.5;                       // wide emote, same height
  BOOL bigger = want.height > h + 1.5 && want.height < h * 2;     // Emote Size grew the slot
  if (wider || bigger) {
    static dispatch_once_t once;
    if (bigger) dispatch_once(&once, ^{
      os_log(OS_LOG_DEFAULT, "[TWAB-Emote] replay emote layer %.0fx%.0f grown to slot %.0fx%.0f",
             frame.size.width, h, want.width, want.height);
    });
    if (bigger) frame.origin.y -= want.height - h;  // keep the bottom on the baseline
    frame.size = want;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    %orig(frame);
    [CATransaction commit];
  } else {
    %orig;
  }
  twab_fixZeroWidthLayers(((CALayer *)self).superlayer, "frame");
}
%end

%hook _TtC6Twitch18MessageStringLayer
- (void)layoutSublayers {
  %orig;
  twab_fixZeroWidthLayers((CALayer *)self, "layout");
}
%end

%hook _TtC6Twitch26StaticImageAttachmentLayer
- (void)setContents:(id)contents { %orig; twab_replayLayerGotImage((CALayer *)self, contents); }
%end
%hook _TtC6Twitch28AnimatedImageAttachmentLayer
- (void)setContents:(id)contents {
  %orig;
  twab_replayLayerGotImage((CALayer *)self, contents);
}
%end
%hook _TtC6Twitch18AnimatedImageLayer
- (void)setContents:(id)contents {
  %orig;
  twab_replayLayerGotImage((CALayer *)self, contents);
}
%end

// ─── twitch.tv links from Safari ─────────────────────────────────────────────
// A sideloaded copy can't receive twitch.tv universal links (they're tied to
// Twitch's own signing), so the Safari extension rewrites
// https://www.twitch.tv/<anything> to twitch://www.twitch.tv/<anything>. Here
// that becomes the https link again and goes to the app as a universal link
// would, so Twitch's own router opens channels, VODs, clips and the rest.
static NSURL *twab_webURLFromAppLink(NSURL *url) {
  if (![url.scheme.lowercaseString isEqualToString:@"twitch"]) return nil;
  NSString *host = url.host.lowercaseString;
  if (![host isEqualToString:@"twitch.tv"] && ![host hasSuffix:@".twitch.tv"]) return nil;
  if ([host isEqualToString:@"m.twitch.tv"] || [host isEqualToString:@"twitch.tv"]) host = @"www.twitch.tv";
  NSURLComponents *c = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
  c.scheme = @"https";
  c.host = host;
  return c.URL;
}

static void twab_openWebLink(id delegate, UIScene *scene, NSURL *web) {
  NSUserActivity *activity = [[NSUserActivity alloc] initWithActivityType:NSUserActivityTypeBrowsingWeb];
  activity.webpageURL = web;
  os_log(OS_LOG_DEFAULT, "[TWAB-Links] opening a %{public}@ link", web.host ?: @"?");
  if ([delegate respondsToSelector:@selector(scene:continueUserActivity:)])
    [(id<UISceneDelegate>)delegate scene:scene continueUserActivity:activity];
}

%hook _TtC6Twitch13SceneDelegate
- (void)scene:(UIScene *)scene openURLContexts:(NSSet<UIOpenURLContext *> *)contexts {
  NSMutableSet *rest = [NSMutableSet set];
  for (UIOpenURLContext *ctx in contexts) {
    NSURL *web = twab_webURLFromAppLink(ctx.URL);
    if (web) twab_openWebLink(self, scene, web);
    else [rest addObject:ctx];
  }
  if (rest.count) %orig(scene, rest);
}
// Cold start: the link arrives with the scene; hand it over once the app is up.
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
  %orig;
  for (UIOpenURLContext *ctx in options.URLContexts) {
    NSURL *web = twab_webURLFromAppLink(ctx.URL);
    if (!web) continue;
    __weak id weakSelf = self;
    __weak UIScene *weakScene = scene;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      id strong = weakSelf;
      if (strong && weakScene) twab_openWebLink(strong, weakScene, web);
    });
  }
}
%end

// Block ads in following tab.
// All init variants are listed; Logos silently skips selectors that don't exist.

%hook _TtC6Twitch23FollowingViewController  // twab-compat: optional (viewDidLayoutSubviews below is the backstop)

static void twab_clearFollowingAds(id self) {
  Ivar headlinerManagerIvar = class_getInstanceVariable(object_getClass(self), "headlinerManager");
  if (!headlinerManagerIvar) return;
  Ivar displayAdStateManagerIvar =
      class_getInstanceVariable(object_getClass(self), "displayAdStateManager");
  if (displayAdStateManagerIvar) object_setIvar(self, displayAdStateManagerIvar, nil);
}

// Pre-29.x (2-arg)
- (instancetype)initWithGraphQL:(_TtC9TwitchKit9TKGraphQL *)graphQL
                   themeManager:(id)themeManager {
  if (![tweakDefaults boolForKey:TWABKeyAdBlockEnabled]) return %orig;
  if ((self = %orig)) twab_clearFollowingAds(self);
  return self;
}
// 23.x – 28.x (3-arg)
- (instancetype)initWithGraphQL:(_TtC9TwitchKit9TKGraphQL *)graphQL
                   themeManager:(id)themeManager
                  urlController:(_TtC6Twitch13URLController *)urlController {
  if (![tweakDefaults boolForKey:TWABKeyAdBlockEnabled]) return %orig;
  if ((self = %orig)) twab_clearFollowingAds(self);
  return self;
}
// 29.x – 30.x (4-arg)
- (instancetype)initWithGraphQL:(_TtC9TwitchKit9TKGraphQL *)graphQL
                   themeManager:(id)themeManager
                  urlController:(_TtC6Twitch13URLController *)urlController
                   isInitialTab:(BOOL)isInitialTab {
  if (![tweakDefaults boolForKey:TWABKeyAdBlockEnabled]) return %orig;
  if ((self = %orig)) twab_clearFollowingAds(self);
  return self;
}
// 31.x+ — the GraphQL argument was dropped.
- (instancetype)initWithThemeManager:(id)themeManager
                       urlController:(_TtC6Twitch13URLController *)urlController
                        isInitialTab:(BOOL)isInitialTab {
  if (![tweakDefaults boolForKey:TWABKeyAdBlockEnabled]) return %orig;
  if ((self = %orig)) twab_clearFollowingAds(self);
  return self;
}
- (instancetype)initWithThemeManager:(id)themeManager
                       urlController:(_TtC6Twitch13URLController *)urlController {
  if (![tweakDefaults boolForKey:TWABKeyAdBlockEnabled]) return %orig;
  if ((self = %orig)) twab_clearFollowingAds(self);
  return self;
}
%end

%hook _TtC6Twitch27HeadlinerFollowingAdManager
+ (instancetype)shared { // twab-compat: optional (Swift static on 32.x; the Following viewDidLayoutSubviews backstop clears ads)
  if (![tweakDefaults boolForKey:TWABKeyAdBlockEnabled]) return %orig;
  _TtC6Twitch27HeadlinerFollowingAdManager *shared = %orig;
  if (shared) {
    Ivar displayAdStateManagerIvar =
        class_getInstanceVariable(object_getClass(shared), "displayAdStateManager");
    if (displayAdStateManagerIvar) object_setIvar(shared, displayAdStateManagerIvar, nil);
  }
  return shared;
}
%end

// Block update prompt (TWAppUpdatePrompt on ≤31.x, Swift VC on 32.x+)

%hook TWAppUpdatePrompt  // twab-compat: optional
+ (void)startMonitoringSavantSettingsToShowPromptIfNeeded {
}
%end

%hook _TtC6Twitch29AppUpdatePromptViewController  // twab-compat: optional
- (void)viewDidLoad {
  %orig;
  [(UIViewController *)self dismissViewControllerAnimated:NO completion:nil];
}
%end

// Default-launch tab + sub-tab. dispatch_once on each hook so manual user
// navigation after launch is never overridden.
//
// Tab bar: TWLaunchTab >= 0 → set selectedIndex.
// Home sub (DiscoveryFeedTabViewController): TWLaunchSubTab >= 0 AND
//   parent tab == 0 → call selectViewControllerAtIndex:.
// Browse sub (BrowseViewController): TWLaunchSubTab >= 0 AND parent tab
//   == 1 → call selectViewControllerAtIndex:.
// 31.x picks its own starting tab (InitialHomeTabSetting / an initial-tab
// experiment) during a splash phase, which can land *after* the tab bar first
// appears and silently undo ours. So: apply on first appearance, then re-check
// at 0.5s / 1.5s / 3s and re-apply if something else moved it — but stop for
// good the moment the user taps a tab, so we never fight them.
static BOOL twab_userPickedTab = NO;
static BOOL twab_launchChecking = NO;  // between first appearance and the last re-check
static BOOL twab_launchTouched = NO;   // any touch since launch: the Home page is theirs now
// Declutter → Hide "+" (Create): position the Create tab had before we removed
// it (-1 = not removed). Saved launch-tab positions are the original ones.
static NSInteger twab_removedTabIndex = -1;

// Twitch 32.3 can draw "+" as a button of its own (createActionButton) instead
// of a tab. nil when it doesn't, and always before 32.3.
static UIView *twab_createActionButton(UITabBarController *tbc) {
    Ivar iv = tbc ? class_getInstanceVariable(object_getClass(tbc), "createActionButton") : NULL;
    id v = iv ? object_getIvar(tbc, iv) : nil;
    return [v isKindOfClass:UIView.class] ? v : nil;
}

// Only undoes our own hiding, so Twitch's choice of when to show it stands.
static void twab_applyCreateButton(UITabBarController *tbc) {
    static char hidKey;
    UIView *button = twab_createActionButton(tbc);
    if (!button) return;
    BOOL hid = objc_getAssociatedObject(button, &hidKey) != nil;
    if ([tweakDefaults boolForKey:TWABKeyHideCreateTab]) {
        if (!button.hidden) {
            button.hidden = YES;
            objc_setAssociatedObject(button, &hidKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (!hid) os_log(OS_LOG_DEFAULT, "[TWAB-Declutter] hid the Create button");
        }
    } else if (hid) {
        button.hidden = NO;
        objc_setAssociatedObject(button, &hidKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void twab_applyLaunchTab(UITabBarController *tbc, NSString *when) {
    if (twab_userPickedTab || ![tweakDefaults objectForKey:TWABKeyLaunchTab]) return;
    NSInteger idx = [tweakDefaults integerForKey:TWABKeyLaunchTab];
    if (twab_removedTabIndex >= 0) {
        if (idx == twab_removedTabIndex) return;  // the removed Create tab
        if (idx > twab_removedTabIndex) idx--;    // tabs after it shifted left
    } else if (tbc.viewControllers.count == 4 && twab_createActionButton(tbc)) {
        if (idx == 2) return;                     // "+" is a button here, not tab 2
        if (idx > 2) idx--;
    }
    NSUInteger count = tbc.viewControllers.count;
    if (idx < 0 || idx >= (NSInteger)count) {
        os_log(OS_LOG_DEFAULT, "[TWAB-Launch] tab %ld out of range (%lu tabs) at %{public}@",
               (long)idx, (unsigned long)count, when);
        return;
    }
    if (tbc.selectedIndex == (NSUInteger)idx) return;
    os_log(OS_LOG_DEFAULT, "[TWAB-Launch] %{public}@: selected tab %lu (%{public}@) -> %ld (%{public}@)",
           when, (unsigned long)tbc.selectedIndex,
           NSStringFromClass([tbc.selectedViewController class]), (long)idx,
           NSStringFromClass([tbc.viewControllers[idx] class]));
    tbc.selectedIndex = (NSUInteger)idx;
}

static __weak UITabBarController *twab_tabBarController;
static UIViewController *twab_removedCreateVC;  // kept so the tab can come back live

// "+" tab, applied live from settings: removed by setting the tabs again
// (the hook below drops it), or put back where it was.
static void twab_applyCreateTabNow(void) {
  UITabBarController *tbc = twab_tabBarController;
  if (!tbc) return;
  twab_applyCreateButton(tbc);
  NSArray<UIViewController *> *vcs = tbc.viewControllers;
  if ([tweakDefaults boolForKey:TWABKeyHideCreateTab]) {
    Class createCls = objc_getClass("_TtC6Twitch16CreateTabBarItem");
    BOOL present = NO;
    for (UIViewController *vc in vcs) if (createCls && [vc.tabBarItem isKindOfClass:createCls]) present = YES;
    if (present) [tbc setViewControllers:vcs animated:NO];
  } else if (twab_removedCreateVC && ![vcs containsObject:twab_removedCreateVC]) {
    NSMutableArray *restored = [vcs mutableCopy];
    NSUInteger at = twab_removedTabIndex >= 0 ? MIN((NSUInteger)twab_removedTabIndex, restored.count)
                                              : restored.count;
    [restored insertObject:twab_removedCreateVC atIndex:at];
    twab_removedTabIndex = -1;
    twab_removedCreateVC = nil;
    [tbc setViewControllers:restored animated:NO];
    os_log(OS_LOG_DEFAULT, "[TWAB-Declutter] put the Create tab back (position %lu)", (unsigned long)at);
  }
}

// Called by the settings screen after a declutter switch changes.
void twab_applySettingsLive(void) {
  dispatch_async(dispatch_get_main_queue(), ^{
    twab_applyDeclutterNow();
    twab_applyCreateTabNow();
  });
}

extern NSString *twab_screenSummary(void);

%hook _TtC6Twitch16TabBarController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    twab_tabBarController = (UITabBarController *)self;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Which screen bug reports come from (folded/unfolded, iPad, rotation).
        os_log(OS_LOG_DEFAULT, "[TWAB-Screen] at launch: %{public}@", twab_screenSummary());
        UITabBarController *tbc = (UITabBarController *)self;
        NSMutableArray *names = [NSMutableArray array];
        for (UIViewController *vc in tbc.viewControllers) [names addObject:NSStringFromClass(vc.class)];
        os_log(OS_LOG_DEFAULT, "[TWAB-Launch] tab bar appeared: %lu tabs [%{public}@], selected %lu, Create button %{public}s",
               (unsigned long)names.count, [names componentsJoinedByString:@", "],
               (unsigned long)tbc.selectedIndex, twab_createActionButton(tbc) ? "separate" : "none");
        twab_launchChecking = YES;
        twab_applyLaunchTab(tbc, @"appear");
        __weak UITabBarController *weakTbc = tbc;
        for (NSNumber *ms in @[@500, @1500, @3000]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ms.longLongValue * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{
                UITabBarController *strong = weakTbc;
                if (strong) twab_applyLaunchTab(strong, [NSString stringWithFormat:@"+%@ms", ms]);
                if (ms.intValue == 3000) twab_launchChecking = NO;
            });
        }
    });
}
- (void)viewDidLayoutSubviews {
    %orig;
    twab_applyCreateButton((UITabBarController *)self);
}
// Window resized: folding/unfolding, iPad multitasking, rotation.
- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    %orig;
    os_log(OS_LOG_DEFAULT, "[TWAB-Screen] window resizing to %.0fx%.0f", size.width, size.height);
    [coordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
        os_log(OS_LOG_DEFAULT, "[TWAB-Screen] now: %{public}@", twab_screenSummary());
    }];
}
// Declutter: drop the "+" (Create) tab — the view controller whose tab item is
// Twitch's CreateTabBarItem — whenever Twitch sets the tabs.
- (void)setViewControllers:(NSArray<UIViewController *> *)vcs animated:(BOOL)animated {
    if ([tweakDefaults boolForKey:TWABKeyHideCreateTab] && vcs.count) {
        Class createCls = objc_getClass("_TtC6Twitch16CreateTabBarItem");
        NSUInteger i = createCls ? [vcs indexOfObjectPassingTest:^BOOL(UIViewController *vc, NSUInteger n, BOOL *stop) {
            return [vc.tabBarItem isKindOfClass:createCls];
        }] : NSNotFound;
        if (i != NSNotFound) {
            twab_removedTabIndex = (NSInteger)i;
            twab_removedCreateVC = vcs[i];
            twab_tabBarController = (UITabBarController *)self;
            NSMutableArray *kept = [vcs mutableCopy];
            [kept removeObjectAtIndex:i];
            twab_featureWorked(@"hide-create-tab");
            os_log(OS_LOG_DEFAULT, "[TWAB-Declutter] removed Create tab (position %lu of %lu)",
                   (unsigned long)i, (unsigned long)vcs.count);
            vcs = kept;
        } else {
            NSMutableArray *items = [NSMutableArray array];
            for (UIViewController *vc in vcs) [items addObject:NSStringFromClass(vc.tabBarItem.class)];
            os_log(OS_LOG_DEFAULT, "[TWAB-Declutter] Create tab not found; tab items: %{public}@",
                   [items componentsJoinedByString:@", "]);
        }
    }
    %orig(vcs, animated);
}
// A real tab tap — from here on the user is in charge. Not every tab bar calls
// this (it was missed on 32.3), so the touch itself is watched for below too.
- (void)tabBar:(UITabBar *)tabBar didSelectItem:(UITabBarItem *)item { // twab-compat: optional (the touch watcher below is the backstop)
    twab_userPickedTab = YES;
    %orig;
}
%end

// While the launch tab is still being re-checked: a touch on the tab bar, or
// where one would be, means the user is choosing.
// Hide Channel Bar touch extension for views that aren't React Native's own
// classes: chat-message-list sits inside TwitchScrollEndPin (an older-style
// native view React Native wraps), which said "not inside" above its top
// edge, so taps in the space chat moved into stopped at
// chat-message-list-container (confirmed with [TWAB-TopTap]).
%hook UIView
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
  return %orig || (point.y < 0 && twab_pointInExtendedTop((UIView *)self, point));
}
%end

%hook TwitchScrollEndPin
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
  return %orig || twab_pointInExtendedTop((UIView *)self, point);
}
%end

// ─── Combined emotes on the emote card ──────────────────────────────────────
// Live chat (replay has no emote cards). As the finger goes down on a
// combined emote (base or the zero-width one on top), note which zero-width
// emotes are drawn on the base; EmoteCard.m uses that if the card opens for
// any of them.
extern void twab_emoteCardNoteTap(NSString *baseId, NSArray<NSString *> *overlayIds);

static NSString *twab_wrapperEmoteId(UIView *v) {
  NSString *aid = v.accessibilityIdentifier;
  return [aid hasPrefix:@"chat-emote-wrapper-"] ? [aid substringFromIndex:19] : nil;
}

// Live chat: the wrapper touched, and the zero-width wrappers right after it.
static BOOL twab_noteLiveChatTap(UIView *hit) {
  UIView *w = hit;
  for (int k = 0; k < 6 && w && !twab_wrapperEmoteId(w); k++) w = w.superview;
  NSString *wid = twab_wrapperEmoteId(w);
  if (!wid) return NO;
  UIView *line = w.superview;
  UIView *base = w;
  if (twab_isZeroWidthEmoteId(wid)) {
    base = nil;
    CGFloat tol = MAX(4, w.frame.size.height * 0.6), best = tol;
    for (UIView *s in line.subviews) {
      if (s == w || !twab_wrapperEmoteId(s) || s.frame.size.width <= 3) continue;
      CGFloat gap = CGRectGetMinX(w.frame) - CGRectGetMaxX(s.frame);
      if (gap < -2 || fabs(gap) >= best || fabs(CGRectGetMidY(s.frame) - CGRectGetMidY(w.frame)) > s.frame.size.height / 2) continue;
      base = s;
      best = fabs(gap);
    }
    if (!base) return YES;
  }
  NSMutableArray *zw = [NSMutableArray array];
  CGFloat edge = CGRectGetMaxX(base.frame), tol = MAX(4, base.frame.size.height * 0.6);
  NSArray *sorted = [line.subviews sortedArrayUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
    return [@(CGRectGetMinX(a.frame)) compare:@(CGRectGetMinX(b.frame))];
  }];
  for (UIView *s in sorted) {
    NSString *sid = twab_wrapperEmoteId(s);
    if (s == base || !sid || !twab_isZeroWidthEmoteId(sid)) continue;
    if (fabs(CGRectGetMidY(s.frame) - CGRectGetMidY(base.frame)) > base.frame.size.height / 2) continue;
    CGFloat gap = CGRectGetMinX(s.frame) - edge;
    if (gap < -2 || gap > tol) continue;
    [zw addObject:sid];
    edge = MAX(edge, CGRectGetMaxX(s.frame) > edge + 3 ? CGRectGetMaxX(s.frame) : edge);
  }
  twab_emoteCardNoteTap(twab_wrapperEmoteId(base), zw);
  return YES;
}

static void twab_noteEmoteTap(UIWindow *window, UIEvent *event) {
  if (![tweakDefaults boolForKey:TWABKeyEmotesEnabled]) return;
  for (UITouch *t in event.allTouches) {
    if (t.phase != UITouchPhaseBegan) continue;
    twab_noteLiveChatTap(t.view);
    break;
  }
}

%hook UIWindow
- (void)sendEvent:(UIEvent *)event {
#ifdef TWAB_FREEZELOG
    if (event.type == UIEventTypeTouches) {
        extern void twab_freezeNoteTouch(UIWindow *window, UITouch *t);
        for (UITouch *t in event.allTouches) twab_freezeNoteTouch((UIWindow *)self, t);
    }
#endif
    if (event.type == UIEventTypeTouches) twab_noteEmoteTap((UIWindow *)self, event);
    if (event.type == UIEventTypeTouches) {
        extern void twab_timeoutNoteTouch(UIView *view);
        for (UITouch *t in event.allTouches)
            if (t.phase == UITouchPhaseBegan) { twab_timeoutNoteTouch(t.view); break; }
    }
    if (!twab_launchTouched && event.type == UIEventTypeTouches) {
        for (UITouch *t in event.allTouches)
            if (t.phase == UITouchPhaseBegan) { twab_launchTouched = YES; break; }
    }
    if (twab_launchChecking && !twab_userPickedTab && event.type == UIEventTypeTouches) {
        UITabBarController *tbc = twab_tabBarController;
        UIWindow *window = (UIWindow *)self;
        if (tbc.view.window == window) {
            UITabBar *bar = tbc.tabBar;
            CGRect area = CGRectInset([bar convertRect:bar.bounds toView:window], 0, -24);
            for (UITouch *t in event.allTouches) {
                if (t.phase != UITouchPhaseBegan) continue;
                if (![t.view isDescendantOfView:bar] && !CGRectContainsPoint(area, [t locationInView:window])) continue;
                twab_userPickedTab = YES;
                CGPoint p = [t locationInView:window];
                os_log(OS_LOG_DEFAULT, "[TWAB-Launch] tab bar touched, leaving the tab alone (touch at %.0f,%.0f, bar y=%.0f-%.0f, on %{public}s)",
                       p.x, p.y, CGRectGetMinY(area) + 24, CGRectGetMaxY(area) - 24,
                       [t.view isDescendantOfView:bar] ? "the bar" : "the space above it");
                break;
            }
        }
    }
    %orig;
}
%end

static void twab_applySubTab(id self, NSInteger expectedParent, BOOL animated) {
    if (![tweakDefaults objectForKey:TWABKeyLaunchSubTab]) return;
    NSInteger parent = [tweakDefaults integerForKey:TWABKeyLaunchTab];
    if (parent != expectedParent) return;
    NSInteger sub = [tweakDefaults integerForKey:TWABKeyLaunchSubTab];
    SEL sel = @selector(selectViewControllerAtIndex:animated:);
    if (![self respondsToSelector:sel]) {
        os_log_error(OS_LOG_DEFAULT,
            "[TWAB-Launch] subTab: %{public}@ does not respond to selectViewControllerAtIndex:",
            NSStringFromClass([self class]));
        return;
    }
    os_log(OS_LOG_DEFAULT,
        "[TWAB-Launch] subTab: selectViewControllerAtIndex:%ld animated:%d on %{public}@",
        (long)sub, animated, NSStringFromClass([self class]));
    ((void (*)(id, SEL, NSInteger, BOOL))objc_msgSend)(self, sel, sub, animated);
}

// Find the paged scroll view (the one whose contentSize is wider than its
// bounds — that's the horizontal page strip).
static UIScrollView *twab_findPagedScrollView(UIView *root) {
    if (!root) return nil;
    if ([root isKindOfClass:[UIScrollView class]]) {
        UIScrollView *sv = (UIScrollView *)root;
        if (sv.contentSize.width > sv.bounds.size.width + 1) return sv;
    }
    for (UIView *sub in root.subviews) {
        UIScrollView *found = twab_findPagedScrollView(sub);
        if (found) return found;
    }
    return nil;
}

// Home sub-tab override. selectViewControllerAtIndex: was a no-op, KVC
// throws on Swift-private ivars, and init runs before our hooks install.
// Use animated:YES so UIKit calls scrollViewDidEndScrollingAnimation: on
// the delegate, which properly transitions child VCs (theme + touch).
// Defined later in this file — scans all windows for the "Go Ad-Free" upsell.
static void twab_handleAdFree(void);

// Issue #29: Twitch's pager sometimes jumps back to Live after our switch,
// and Live then stays blank (the pager thinks the other page is showing)
// until you swipe. So the later checks look again and, while nobody has
// touched the screen, switch again (up to 3 times in all).
static BOOL twab_applyHomeSubTab(id self, NSString *when) {
    static BOOL userSwiped = NO;
    static int applied = 0;
    if (userSwiped || applied >= 3) return YES;
    if (applied && twab_launchTouched) {
        // Log once if the page went back after a touch stopped us (#34).
        static BOOL logged;
        UIScrollView *sv0 = twab_findPagedScrollView(((UIViewController *)self).view);
        CGFloat w0 = sv0.bounds.size.width;
        NSInteger want = [tweakDefaults integerForKey:TWABKeyLaunchSubTab];
        if (!logged && w0 > 0 && fabs(sv0.contentOffset.x - w0 * (CGFloat)want) >= 1.0) {
            logged = YES;
            os_log(OS_LOG_DEFAULT, "[TWAB-Launch] homeSubTab back on page %.0f at %{public}@, not switching again: the screen was touched",
                   sv0.contentOffset.x / w0, when);
        }
        return YES;
    }
    if (![tweakDefaults objectForKey:TWABKeyLaunchSubTab]) return YES;
    if ([tweakDefaults integerForKey:TWABKeyLaunchTab] != 0) return YES;
    NSInteger sub = [tweakDefaults integerForKey:TWABKeyLaunchSubTab];
    if (sub < 0) return YES;

    UIView *view = ((UIViewController *)self).view;
    UIScrollView *sv = twab_findPagedScrollView(view);
    if (!sv) return NO;
    if (sv.isTracking || sv.isDragging || sv.isDecelerating) {
        userSwiped = YES;
        return YES;
    }
    CGFloat pageWidth = sv.bounds.size.width;
    if (pageWidth <= 0) return NO;
    CGFloat desired = pageWidth * (CGFloat)sub;
    CGFloat currentX = sv.contentOffset.x;
    if (fabs(currentX - desired) < 1.0) return YES;

    if (applied)
        os_log(OS_LOG_DEFAULT, "[TWAB-Launch] homeSubTab moved back to page %.0f at %{public}@, switching again",
               currentX / pageWidth, when);
    applied++;
    SEL sel = @selector(selectViewControllerAtIndex:animated:);
    if ([self respondsToSelector:sel]) {
        os_log(OS_LOG_DEFAULT, "[TWAB-Launch] homeSubTab via selectVC:%ld at %{public}@", (long)sub, when);
        ((void (*)(id, SEL, NSInteger, BOOL))objc_msgSend)(self, sel, sub, YES);
    } else {
        // RN Fabric (32.x+): wire delegate and simulate a full swipe sequence
        // so RN updates its internal page state and touch responders.
        UIView *wrapper = sv.superview;
        if (!sv.delegate && [wrapper conformsToProtocol:@protocol(UIScrollViewDelegate)])
            sv.delegate = (id<UIScrollViewDelegate>)wrapper;
        id<UIScrollViewDelegate> d = sv.delegate;
        os_log(OS_LOG_DEFAULT, "[TWAB-Launch] homeSubTab via simulated swipe at %{public}@", when);
        CGPoint dest = CGPointMake(desired, 0);
        if (d && [d respondsToSelector:@selector(scrollViewWillBeginDragging:)])
            [d scrollViewWillBeginDragging:sv];
        [sv setContentOffset:dest animated:NO];
        if (d) {
            if ([d respondsToSelector:@selector(scrollViewDidScroll:)])
                [d scrollViewDidScroll:sv];
            if ([d respondsToSelector:@selector(scrollViewWillEndDragging:withVelocity:targetContentOffset:)]) {
                CGPoint t = dest;
                [d scrollViewWillEndDragging:sv withVelocity:CGPointZero targetContentOffset:&t];
            }
            if ([d respondsToSelector:@selector(scrollViewDidEndDragging:willDecelerate:)])
                [d scrollViewDidEndDragging:sv willDecelerate:YES];
            if ([d respondsToSelector:@selector(scrollViewDidEndDecelerating:)])
                [d scrollViewDidEndDecelerating:sv];
        }
    }
    return YES;
}

// Home sub-tab: hook both old and new class names for version compat.
// 31.7-: DiscoveryFeedTabViewController; 31.9+: DiscoveryFeedRNContainerViewController.
static void twab_homeSubTabLayout(id self) {
    twab_handleAdFree();
    static int attempts = 0;
    if (attempts >= 5) return;
    attempts++;
    twab_applyHomeSubTab(self, [NSString stringWithFormat:@"layout %d", attempts]);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // RN builds the page strip about a second after launch, after these
        // layout passes; the old checks at +0.5 / +1.5 s showed Live for up
        // to a second first. Look every 50 ms for the first 3 s: the strip
        // can start on the wanted page and be moved to Live by Twitch a
        // moment later, so "already there" doesn't end the watch. One more
        // check at 4.5 s in case Twitch moves it back later (issue #29).
        __weak id weakSelf = self;
        CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC, 10 * NSEC_PER_MSEC);
        __block dispatch_source_t keep = timer;
        dispatch_source_set_event_handler(timer, ^{
            id strong = weakSelf;
            int ms = (int)((CFAbsoluteTimeGetCurrent() - start) * 1000);
            if (strong && ms <= 3000) {
                twab_applyHomeSubTab(strong, [NSString stringWithFormat:@"+%dms", ms]);
                return;
            }
            dispatch_source_cancel(keep);
            keep = nil;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                id s2 = weakSelf;
                if (s2) twab_applyHomeSubTab(s2, @"recheck +4500ms");
            });
        });
        dispatch_resume(timer);
    });
}

%hook _TtC6Twitch30DiscoveryFeedTabViewController
- (void)viewDidLayoutSubviews {
    %orig;
    twab_homeSubTabLayout(self);
}
%end

%hook _TtC6Twitch38DiscoveryFeedRNContainerViewController
- (void)viewDidLayoutSubviews {
    %orig;
    twab_homeSubTabLayout(self);
}
%end

%hook _TtC6Twitch20BrowseViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ twab_applySubTab(self, 1, NO); });
}
%end

// Hide Stories: the Home tab carries a horizontal "Stories" strip wrapped
// in a ShelfView, hosting a UIHostingController whose Swift generic
// parameter is Twitch.StoryViewerListCollapsibleView. The host is nested
// 2+ levels deep so we recurse the child-VC tree (and as a fallback the
// subview tree, in case the wrapper is a plain UIView).
//
// Dispatch_once so toggling off requires an app restart — re-attaching a
// removed VC is more involved than the cost saves.
static UIViewController *twab_findChildVCMatching(UIViewController *parent, NSString *needle) {
    for (UIViewController *child in parent.childViewControllers) {
        if ([NSStringFromClass([child class]) containsString:needle]) return child;
        UIViewController *deep = twab_findChildVCMatching(child, needle);
        if (deep) return deep;
    }
    return nil;
}

static UIView *twab_findSubviewMatching(UIView *root, NSString *needle) {
    if (!root) return nil;
    if ([NSStringFromClass([root class]) containsString:needle]) return root;
    for (UIView *sub in root.subviews) {
        UIView *deep = twab_findSubviewMatching(sub, needle);
        if (deep) return deep;
    }
    return nil;
}

static void twab_dumpVCTree(UIViewController *vc, int depth) {
    NSMutableString *indent = [NSMutableString string];
    for (int i = 0; i < depth; i++) [indent appendString:@"  "];
    os_log(OS_LOG_DEFAULT, "[TWAB-Stories] %{public}@%{public}@",
           indent, NSStringFromClass([vc class]));
    for (UIViewController *child in vc.childViewControllers) {
        twab_dumpVCTree(child, depth + 1);
    }
}

// Collapse a view's height to 0 by removing it from its superview AND
// pinning the immediate parent's height to 0. The parent doesn't auto-
// collapse on its own (it isn't a UIStackView), so the second step is
// what actually closes the gap.
static void twab_removeAndCollapseSlot(UIView *view) {
    UIView *parent = view.superview;
    [view removeFromSuperview];
    if (!parent) return;
    parent.hidden = YES;
    NSLayoutConstraint *zero = [parent.heightAnchor constraintEqualToConstant:0];
    zero.priority = UILayoutPriorityRequired;
    zero.active = YES;
}

static BOOL twab_tryHideStories(UIViewController *vc) {
    UIView *targetView = twab_findSubviewMatching(vc.view, @"StoryViewerListCollapsibleView");
    if (targetView) {
        os_log(OS_LOG_DEFAULT,
            "[TWAB-Stories] removing view %{public}@ (parent=%{public}@)",
            NSStringFromClass([targetView class]),
            NSStringFromClass([targetView.superview class]));
        twab_removeAndCollapseSlot(targetView);
        return YES;
    }
    UIViewController *targetVC = twab_findChildVCMatching(vc, @"StoryViewerListCollapsibleView");
    if (targetVC) {
        os_log(OS_LOG_DEFAULT,
            "[TWAB-Stories] removing VC %{public}@ (parent view=%{public}@)",
            NSStringFromClass([targetVC class]),
            NSStringFromClass([targetVC.view.superview class]));
        UIView *parent = targetVC.view.superview;
        [targetVC willMoveToParentViewController:nil];
        [targetVC.view removeFromSuperview];
        [targetVC removeFromParentViewController];
        if (parent) {
            parent.hidden = YES;
            NSLayoutConstraint *zero = [parent.heightAnchor constraintEqualToConstant:0];
            zero.priority = UILayoutPriorityRequired;
            zero.active = YES;
        }
        return YES;
    }
    return NO;
}

// Per screen, not app-wide: a static "done" meant a feed rebuilt later (tab
// switch, account switch, refresh) never got checked again and the stories
// row came back. Each screen keeps looking until it finds the row, and looks
// again whenever it reappears.
static char twab_storiesDoneKey;

static BOOL twab_storiesDone(UIViewController *vc) {
    return [objc_getAssociatedObject(vc, &twab_storiesDoneKey) boolValue];
}

static void twab_setStoriesDone(UIViewController *vc, BOOL done) {
    objc_setAssociatedObject(vc, &twab_storiesDoneKey, done ? @YES : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void twab_hideStoriesIn(UIViewController *vc) {
    if (twab_storiesDone(vc)) return;
    if (twab_tryHideStories(vc)) { twab_setStoriesDone(vc, YES); return; }
    // The SwiftUI host is added lazily a moment after the first layout, so
    // sweep across the first few seconds.
    __weak UIViewController *weakVC = vc;
    for (NSNumber *ms in @[@500, @1500, @3000, @5000]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ms.intValue * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            UIViewController *strong = weakVC;
            if (!strong || twab_storiesDone(strong)) return;
            if (twab_tryHideStories(strong)) twab_setStoriesDone(strong, YES);
        });
    }
    static dispatch_once_t once;  // diagnostic only, first screen
    dispatch_once(&once, ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            UIViewController *strong = weakVC;
            if (strong && !twab_storiesDone(strong)) {
                os_log_error(OS_LOG_DEFAULT, "[TWAB-Stories] gave up after 6s — host never appeared");
                twab_dumpVCTree(strong, 0);
            }
        });
    });
}

%hook _TtC6Twitch41DiscoveryFeedShelfContainerViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (![tweakDefaults boolForKey:TWABKeyHideStories]) return;
    twab_setStoriesDone((UIViewController *)self, NO);  // may have been rebuilt
    twab_hideStoriesIn((UIViewController *)self);
}
- (void)viewDidLayoutSubviews {
    %orig;
    if (![tweakDefaults boolForKey:TWABKeyHideStories]) return;
    UIViewController *vc = (UIViewController *)self;
    if (twab_storiesDone(vc)) return;
    if (twab_tryHideStories(vc)) twab_setStoriesDone(vc, YES);
}
%end

// Hide the "Go Ad-Free" Turbo upsell button on the Following tab.
//
// It's a TwitchCoreUI.StandardButton with the title "Go Ad-Free", living in the
// "Live Now" section header (NOT in FollowingViewController.view directly). We
// hook the button class so it's hidden the instant it lays out — matched by its
// title / accessibility label (it's drawn by a Swift control, so we can't key
// off the class name). A window scan runs as a backup. We never touch the
// dedicated Turbo purchase screen. NOTE: the leftover header height is fixed by
// Twitch's feed collection layout (it ignores view-level size overrides), so we
// hide the button but don't fight the layout to reclaim that ~24pt of padding.
static BOOL twab_viewInPurchaseScreen(UIView *v) {
  Class purchase = objc_getClass("_TtC6Twitch25TurboUpsellViewController");
  if (!purchase) return NO;
  for (UIResponder *r = v.nextResponder; r; r = r.nextResponder)
    if ([r isKindOfClass:purchase]) return YES;
  return NO;
}

static BOOL twab_strContains(NSString *s, NSString *needle) {
  return s && [s rangeOfString:needle options:NSCaseInsensitiveSearch].location != NSNotFound;
}

// Best-effort visible text of a view across UIKit/SwiftUI: label text, button
// title, or accessibility label (custom/Swift controls expose their visible
// text via accessibilityLabel even though they draw it rather than using a
// UILabel — this is how we match the "Go Ad-Free" pill).
static NSString *twab_viewText(UIView *v) {
  if ([v isKindOfClass:[UILabel class]] && [(UILabel *)v text].length)
    return [(UILabel *)v text];
  if ([v isKindOfClass:[UIButton class]]) {
    UIButton *b = (UIButton *)v;
    if (b.currentTitle.length) return b.currentTitle;
    if (b.currentAttributedTitle.string.length) return b.currentAttributedTitle.string;
  }
  if (v.accessibilityLabel.length) return v.accessibilityLabel;
  return nil;
}

// Button-like text only: a short label such as "Go Ad-Free". React Native
// containers often expose all of their children's text as one combined
// accessibilityLabel, so a long label that merely *contains* "Ad-Free" is a
// whole card (e.g. the profile page's Stream Manager / Analytics block) and
// must not match.
static BOOL twab_isAdFreeText(NSString *txt) {
  if (txt.length == 0 || txt.length > 32) return NO;
  return twab_strContains(txt, @"Ad-Free") || twab_strContains(txt, @"Ad Free");
}

// Only button-sized views are candidates — never cards or sections.
static BOOL twab_isButtonSized(UIView *v) {
  CGSize s = v.bounds.size;
  return s.height <= 80 && s.width <= 400;
}

// Hide + zero-size the matched control, once per instance (associated-object
// guard so we don't re-add constraints every layout, which would loop).
static void twab_killAdFreeButton(UIView *v) {
  if (!v || !v.superview) return;
  static char doneKey;
  // Inside a stack view (profile page, ProfileInfoView): marking it hidden made
  // the whole stack collapse and pinning its height clipped Stream Manager /
  // Analytics, so it's taken out of the stack's arrangement. It stays a subview: Twitch
  // re-activates constraints on it when the theme refreshes, and fully removing it
  // crashed on tab switches ("no common ancestor", confirmed by a crash log).
  // Checked before doneKey so that if Twitch re-adds it, it goes again. Deferred:
  // this runs during layout, where changing the hierarchy isn't safe.
  if ([v.superview isKindOfClass:UIStackView.class] && !twab_viewInPurchaseScreen(v)) {
    v.alpha = 0;
    if (![((UIStackView *)v.superview).arrangedSubviews containsObject:v]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
      UIStackView *stack = (UIStackView *)v.superview;
      if (![stack isKindOfClass:UIStackView.class]) return;
      os_log(OS_LOG_DEFAULT, "[TWAB-AdFree] removed button from %{public}@ %{public}@ in %{public}@",
             NSStringFromClass(stack.class), NSStringFromCGRect(stack.frame),
             NSStringFromClass(stack.superview.class));
      [stack removeArrangedSubview:v];
      v.hidden = YES;
      // Without this the header above keeps its old height and clips the
      // Stream Manager / Analytics row (confirmed on-device).
      NSUInteger depth = 0;
      for (UIView *a = stack; a && depth < 8; a = a.superview, depth++) {
        [a invalidateIntrinsicContentSize];
        [a setNeedsLayout];
      }
    });
    return;
  }
  if (objc_getAssociatedObject(v, &doneKey)) return;
  if (twab_viewInPurchaseScreen(v)) return;
  objc_setAssociatedObject(v, &doneKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  v.hidden = YES;
  v.translatesAutoresizingMaskIntoConstraints = NO;  // hidden, so frame loss is fine
  NSLayoutConstraint *w = [v.widthAnchor constraintEqualToConstant:0];
  NSLayoutConstraint *h = [v.heightAnchor constraintEqualToConstant:0];
  w.priority = h.priority = (UILayoutPriority)999;
  w.active = h.active = YES;
}

// Backup window scan: hide button-sized Upsell/AdFree-classed or
// "Ad-Free"-titled views. (Unrestricted, this used to hide whole containers —
// e.g. the profile page's Stream Manager / Analytics card.)
static void twab_scanForAdFree(UIView *root) {
  if (!root) return;
  NSString *cls = NSStringFromClass([root class]);
  // React Native views lay out by frame: pinning one to zero size with
  // constraints breaks the page around it (the 32.2 profile page's "Try
  // Ad-Free" exposes that title). Those buttons are removed through Twitch's
  // data instead (ChannelProfileShell, TurboUpsellButton).
  if ([cls hasPrefix:@"RCT"]) {
    for (UIView *sub in [root.subviews copy]) twab_scanForAdFree(sub);
    return;
  }
  if ((twab_strContains(cls, @"Upsell") || twab_strContains(cls, @"AdFree") ||
       twab_isAdFreeText(twab_viewText(root))) && !root.hidden && twab_isButtonSized(root)) {
    twab_killAdFreeButton(root);
    return;  // handled; don't descend
  }
  for (UIView *sub in [root.subviews copy]) twab_scanForAdFree(sub);
}

static void twab_handleAdFree(void) {
  if (![tweakDefaults boolForKey:TWABKeyHideAdFreeButton]) return;
  for (UIWindow *w in [UIApplication.sharedApplication.windows copy])
    twab_scanForAdFree(w);
}

// Catch the "Go Ad-Free" pill the instant it lays out — no touch/scroll needed.
%hook _TtC12TwitchCoreUI14StandardButton
- (void)didMoveToWindow {
  %orig;
  if (![tweakDefaults boolForKey:TWABKeyHideAdFreeButton]) return;
  UIView *btn = (UIView *)self;
  if (twab_isAdFreeText(twab_viewText(btn))) twab_killAdFreeButton(btn);
}
- (void)layoutSubviews {
  %orig;
  if (![tweakDefaults boolForKey:TWABKeyHideAdFreeButton]) return;
  UIView *btn = (UIView *)self;
  if (twab_isAdFreeText(twab_viewText(btn))) twab_killAdFreeButton(btn);
}
%end

%hook _TtC6Twitch23FollowingViewController
- (void)viewDidLayoutSubviews {
  %orig;
  twab_handleAdFree();
  // Backstop for the init hooks above: Twitch renames FollowingViewController's
  // initializer every few versions (31.x dropped the GraphQL argument), and a
  // missed rename would silently re-enable the display ads. Clear once per
  // instance on first layout too.
  static char clearedKey;
  if ([tweakDefaults boolForKey:TWABKeyAdBlockEnabled] &&
      !objc_getAssociatedObject(self, &clearedKey)) {
    objc_setAssociatedObject(self, &clearedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    twab_clearFollowingAds(self);
  }
}
%end


%ctor {
  // Ping proxies early so the first stream usually has a verdict to use, and
  // start the background health checks that pick between them.
  dispatch_async(dispatch_get_main_queue(), ^{
    twab_remoteProxiesStart();
    twab_proxyPoolStart();
    if (![tweakDefaults boolForKey:TWABKeyAdBlockEnabled] || ![tweakDefaults boolForKey:TWABKeyAdBlockProxyEnabled]) return;
    for (NSString *address in twab_effectiveProxyAddresses()) {
      NSURL *proxyURL = twab_normalizedProxyURL(address);
      if (proxyURL) twab_proxyPingVerdict(proxyURL);
    }
  });
  rebind_symbols(
      (struct rebinding[]){
          {"swift_unknownObjectWeakAssign", (void *)hook_swift_unknownObjectWeakAssign,
           (void **)&orig_swift_unknownObjectWeakAssign},
          {"swift_unknownObjectWeakLoadStrong", (void *)hook_swift_unknownObjectWeakLoadStrong,
           (void **)&orig_swift_unknownObjectWeakLoadStrong},
      },
      2);
  tweakDefaults = [[TWABDefaults alloc] initWithSuiteName:@"com.level3tjg.twitchadblock"];
  if (![tweakDefaults objectForKey:TWABKeyAdBlockEnabled])
    [tweakDefaults setBool:YES forKey:TWABKeyAdBlockEnabled];
  if (![tweakDefaults objectForKey:TWABKeyAdBlockProxyEnabled])
    [tweakDefaults setBool:YES forKey:TWABKeyAdBlockProxyEnabled];
  if (![tweakDefaults objectForKey:TWABKeyAdBlockCustomProxyEnabled])
    [tweakDefaults setBool:NO forKey:TWABKeyAdBlockCustomProxyEnabled];
  if (![tweakDefaults objectForKey:TWABKeyDisableWatchLimit])
    [tweakDefaults setBool:YES forKey:TWABKeyDisableWatchLimit];
  if (![tweakDefaults objectForKey:TWABKeyHideAdFreeButton])
    [tweakDefaults setBool:YES forKey:TWABKeyHideAdFreeButton];
  if (![tweakDefaults objectForKey:TWABKeyBlockTracking])
    [tweakDefaults setBool:YES forKey:TWABKeyBlockTracking];
  // Off by default: it asks 7TV about chatters (extra network requests).
  if (![tweakDefaults objectForKey:TWABKey7TVCosmetics])
    [tweakDefaults setBool:NO forKey:TWABKey7TVCosmetics];
  if (![tweakDefaults objectForKey:TWABKeyFixAgeGate])
    [tweakDefaults setBool:YES forKey:TWABKeyFixAgeGate];
  // Saved values of settings that were removed.
  for (NSString *gone in @[@"TWDismissPinnedSeconds", @"TWHighlightDeletedNotes", @"TWFitWideEmotes"])
    if ([tweakDefaults objectForKey:gone]) [tweakDefaults removeObjectForKey:gone];
  // Emote default lives here (not in Emotes.x's %ctor) because Logos
  // doesn't guarantee inter-file %ctor ordering — Emotes.x's %ctor
  // could run before Tweak.x's, when `tweakDefaults` is still nil, and
  // `[nil setBool:forKey:]` is a silent no-op. Setting it here, AFTER
  // tweakDefaults is allocated, is the only safe place.
  if (![tweakDefaults objectForKey:TWABKeyEmotesEnabled])
    [tweakDefaults setBool:YES forKey:TWABKeyEmotesEnabled];
  // One-shot migration: force emotes on for users on installs from
  // earlier builds where the ctor-ordering bug left the key absent and
  // boolForKey: returned NO, looking like an explicit user disable.
  // Runs once per device; user can toggle off afterwards and it sticks.
  static NSString *const kEmotesMigrationKey = @"TWABMigrated_emotesDefault_v1";
  if (![tweakDefaults boolForKey:kEmotesMigrationKey]) {
    [tweakDefaults setBool:YES forKey:TWABKeyEmotesEnabled];
    [tweakDefaults setBool:YES forKey:kEmotesMigrationKey];
  }
  assetResourceLoaderDelegate = [[TWAdBlockAssetResourceLoaderDelegate alloc] init];

  // Hooked classes and methods are checked against this Twitch by TWABCompat.m
  // (list generated from the sources at build time).
  // React Native feed prefetch bridge (31.x) — see twab_hookFeedPreload.
  twab_hookFeedPreload();
  // Both are marked optional in the hook list (Twitch ships one or the
  // other), so the one-of-two rule is checked here.
  BOOL urlClientPresent = objc_getClass("_TtC9TwitchKit18TKURLSessionClient") ||
                          objc_getClass("_TtC6Apollo16URLSessionClient");
  if (!urlClientPresent) {
    os_log_error(OS_LOG_DEFAULT,
        "[TWAB-Compat] MISSING: neither TKURLSessionClient nor Apollo.URLSessionClient (native GQL responses aren't edited)");
  }
}
