// Social login (Google / Amazon) in the sideloaded app.
// Twitch signs in through ASWebAuthenticationSession and waits for the page to
// return to https://www.twitch.tv/auth/callback. iOS only hands an https
// return link to an app holding Twitch's associated domains, which a re-signed
// app can't have: the session fails ~100 ms after tapping (error 1, "Using
// HTTPS callbacks requires Associated Domains", 2026-12-12 log). When that
// happens, the same page opens in an in-app web view instead; when it reaches
// the return link, Twitch's own completion handler gets that URL as if iOS had
// delivered it, so the rest of Twitch's sign-in runs unchanged.
// Sign in with Apple isn't covered: the native sheet needs Twitch's signing
// (AKAuthenticationError -7026) and there's no web version in the app.
// Logs host + path only, never the query (it holds OAuth state/codes).

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/log.h>

@interface ASWebAuthenticationSession : NSObject
@property (nonatomic, weak) id presentationContextProvider;
- (instancetype)initWithURL:(NSURL *)URL callback:(id)callback completionHandler:(id)done;
@end

typedef void (^TWABAuthCompletion)(NSURL *, NSError *);

static NSString *twab_authURLShape(NSURL *u) {
  if (!u) return @"(none)";
  return [NSString stringWithFormat:@"%@://%@%@", u.scheme ?: @"", u.host ?: @"", u.path ?: @""];
}

static UIViewController *twab_topViewController(void) {
  UIWindow *win = nil;
  for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
    if (![s isKindOfClass:UIWindowScene.class]) continue;
    for (UIWindow *w in ((UIWindowScene *)s).windows) if (w.isKeyWindow) { win = w; break; }
    if (win) break;
  }
  UIViewController *vc = win.rootViewController;
  while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) vc = vc.presentedViewController;
  return vc;
}

// ─── In-app sign-in page ────────────────────────────────────────────────────

@interface TWABWebAuthVC : UIViewController
@property (nonatomic, strong) NSURL *startURL;
@property (nonatomic, strong) id callback;          // ASWebAuthenticationSessionCallback (matchesURL:)
@property (nonatomic, strong) NSURL *callbackBase;  // fallback match: scheme+host+path
@property (nonatomic, copy) TWABAuthCompletion done;
@property (nonatomic, strong) UIView *webView;
@end

@implementation TWABWebAuthVC

- (void)viewDidLoad {
  [super viewDidLoad];
  self.view.backgroundColor = UIColor.systemBackgroundColor;
  self.title = self.startURL.host;
  self.navigationItem.leftBarButtonItem =
      [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                                                    target:self action:@selector(cancelTapped)];
  Class cfgClass = objc_getClass("WKWebViewConfiguration"), webClass = objc_getClass("WKWebView");
  if (!cfgClass || !webClass) { [self finishWithURL:nil error:[self cancelError]]; return; }
  id cfg = [cfgClass new];
  // Google refuses sign-in from embedded web views by their user agent.
  // Only replace the app-name tail: WebKit then writes the OS part exactly as
  // Safari does (iOS 26+ Safari reports a frozen OS version, so a hand-built
  // "iPhone OS 27_x" string doesn't match any real Safari).
  NSArray *v = [UIDevice.currentDevice.systemVersion componentsSeparatedByString:@"."];
  NSString *safariVer = [NSString stringWithFormat:@"%@.%@", v.firstObject, v.count > 1 ? v[1] : @"0"];
  [cfg setValue:[NSString stringWithFormat:@"Version/%@ Mobile/15E148 Safari/604.1", safariVer]
         forKey:@"applicationNameForUserAgent"];
  [[cfg valueForKey:@"preferences"] setValue:@YES forKey:@"javaScriptCanOpenWindowsAutomatically"];
  UIView *web = ((UIView *(*)(id, SEL, CGRect, id))objc_msgSend)([webClass alloc], @selector(initWithFrame:configuration:),
                                                         self.view.bounds, cfg);
  web.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  [web setValue:self forKey:@"navigationDelegate"];
  [web setValue:self forKey:@"UIDelegate"];
  [self.view addSubview:web];
  self.webView = web;
  [web performSelector:@selector(loadRequest:) withObject:[NSURLRequest requestWithURL:self.startURL]];
}

- (NSError *)cancelError {
  return [NSError errorWithDomain:@"com.apple.AuthenticationServices.WebAuthenticationSession" code:1 userInfo:nil];
}

- (BOOL)isCallback:(NSURL *)url {
  if (!url) return NO;
  if (self.callback && [self.callback respondsToSelector:@selector(matchesURL:)])
    return ((BOOL (*)(id, SEL, NSURL *))objc_msgSend)(self.callback, @selector(matchesURL:), url);
  NSURL *b = self.callbackBase;
  return [url.scheme isEqualToString:b.scheme] && [url.host isEqualToString:b.host] && [url.path isEqualToString:b.path];
}

// WKNavigationDelegate (looked up by selector; WebKit isn't linked).
- (void)webView:(id)webView decidePolicyForNavigationAction:(id)action decisionHandler:(void (^)(NSInteger))decide {
  NSURLRequest *req = [action valueForKey:@"request"];
  if ([self isCallback:req.URL]) {
    decide(0);  // WKNavigationActionPolicyCancel
    os_log(OS_LOG_DEFAULT, "[TWAB-Login] in-app sign-in reached %{public}@", twab_authURLShape(req.URL));
    [self finishWithURL:req.URL error:nil];
    return;
  }
  if ([[action valueForKey:@"targetFrame"] valueForKey:@"isMainFrame"] != nil &&
      [[[action valueForKey:@"targetFrame"] valueForKey:@"isMainFrame"] boolValue])
    os_log(OS_LOG_DEFAULT, "[TWAB-Login] in-app page: %{public}@", twab_authURLShape(req.URL));
  decide(1);  // WKNavigationActionPolicyAllow
}

- (void)webView:(id)webView didFailProvisionalNavigation:(id)nav withError:(NSError *)e {
  os_log(OS_LOG_DEFAULT, "[TWAB-Login] in-app page failed to load: %{public}@ %ld", e.domain, (long)e.code);
}

- (void)webView:(id)webView didFailNavigation:(id)nav withError:(NSError *)e {
  os_log(OS_LOG_DEFAULT, "[TWAB-Login] in-app page failed: %{public}@ %ld", e.domain, (long)e.code);
}

// WKUIDelegate: a sign-in step that opens a new window (window.open /
// target=_blank) loads in this same page instead of being dropped.
- (id)webView:(id)webView createWebViewWithConfiguration:(id)cfg forNavigationAction:(id)action windowFeatures:(id)features {
  NSURLRequest *req = [action valueForKey:@"request"];
  os_log(OS_LOG_DEFAULT, "[TWAB-Login] in-app popup: %{public}@", twab_authURLShape(req.URL));
  if (req.URL) [webView performSelector:@selector(loadRequest:) withObject:req];
  return nil;
}

- (void)cancelTapped {
  os_log(OS_LOG_DEFAULT, "[TWAB-Login] in-app sign-in cancelled");
  [self finishWithURL:nil error:[self cancelError]];
}

- (void)finishWithURL:(NSURL *)url error:(NSError *)error {
  TWABAuthCompletion done = self.done;
  self.done = nil;
  if (!done) return;
  [self.webView setValue:nil forKey:@"navigationDelegate"];
  [self.webView setValue:nil forKey:@"UIDelegate"];
  UIViewController *nav = self.navigationController ?: self;
  [nav.presentingViewController dismissViewControllerAnimated:YES completion:^{ done(url, error); }];
  if (!nav.presentingViewController) done(url, error);
}

@end

// ─── Session hooks ──────────────────────────────────────────────────────────

static char twab_authURLKey, twab_authCallbackKey, twab_authFallbackVCKey;

static void twab_presentWebAuth(ASWebAuthenticationSession *session, TWABAuthCompletion done) {
  NSURL *url = objc_getAssociatedObject(session, &twab_authURLKey);
  id callback = objc_getAssociatedObject(session, &twab_authCallbackKey);
  UIViewController *top = twab_topViewController();
  if (!url || !top) { done(nil, [NSError errorWithDomain:@"com.apple.AuthenticationServices.WebAuthenticationSession" code:1 userInfo:nil]); return; }
  TWABWebAuthVC *vc = [TWABWebAuthVC new];
  vc.startURL = url;
  vc.callback = callback;
  vc.callbackBase = [NSURL URLWithString:@"https://www.twitch.tv/auth/callback"];
  vc.done = done;
  objc_setAssociatedObject(session, &twab_authFallbackVCKey, vc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
  nav.modalPresentationStyle = UIModalPresentationPageSheet;
  [top presentViewController:nav animated:YES completion:nil];
  os_log(OS_LOG_DEFAULT, "[TWAB-Login] iOS refused the https return link (re-signed app); signing in in-app: %{public}@",
         twab_authURLShape(url));
}

%hook ASWebAuthenticationSession

- (instancetype)initWithURL:(NSURL *)URL callbackURLScheme:(NSString *)scheme completionHandler:(TWABAuthCompletion)done {
  os_log(OS_LOG_DEFAULT, "[TWAB-Login] session for %{public}@, returns via scheme %{public}@",
         twab_authURLShape(URL), scheme ?: @"(nil)");
  return %orig;
}

// iOS 17.4+ https return link: needs the associated domain the re-signed app
// lacks. Try iOS first (works where the app keeps its signing); on that
// specific refusal, fall back to the in-app page.
- (instancetype)initWithURL:(NSURL *)URL callback:(id)callback completionHandler:(TWABAuthCompletion)done {
  os_log(OS_LOG_DEFAULT, "[TWAB-Login] session for %{public}@, returns via %{public}@",
         twab_authURLShape(URL), [callback description] ?: @"(nil)");
  __block __weak ASWebAuthenticationSession *weakSelf = nil;
  TWABAuthCompletion wrapped = !done ? done : ^(NSURL *cb, NSError *error) {
    NSString *reason = error.userInfo[NSLocalizedFailureReasonErrorKey] ?: error.localizedDescription ?: @"";
    ASWebAuthenticationSession *s = weakSelf;
    if (s && error.code == 1 && [reason rangeOfString:@"Associated Domains"].location != NSNotFound) {
      dispatch_async(dispatch_get_main_queue(), ^{ twab_presentWebAuth(s, done); });
      return;
    }
    os_log(OS_LOG_DEFAULT, "[TWAB-Login] session finished: callback=%{public}@ error=%ld",
           twab_authURLShape(cb), (long)error.code);
    done(cb, error);
  };
  ASWebAuthenticationSession *me = %orig(URL, callback, wrapped);
  weakSelf = me;
  objc_setAssociatedObject(me, &twab_authURLKey, URL, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  if (callback) objc_setAssociatedObject(me, &twab_authCallbackKey, callback, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  return me;
}

- (void)cancel {
  TWABWebAuthVC *vc = objc_getAssociatedObject(self, &twab_authFallbackVCKey);
  if (vc) [vc finishWithURL:nil error:[vc cancelError]];
  %orig;
}

%end

%ctor {
  if (objc_getClass("ASWebAuthenticationSession")) %init;
}
