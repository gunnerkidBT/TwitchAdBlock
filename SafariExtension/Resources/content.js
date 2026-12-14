// Opens twitch.tv links in the app (see twab_webURLFromAppLink in Tweak.x).
(function () {
  // Add ?web=1 to a link to stay in Safari for that page.
  if (new URLSearchParams(location.search).has('web')) return;

  // twitch.tv pages the app has no screen for: they stay in Safari.
  const webOnly = new Set([
    'downloads', 'jobs', 'login', 'logout', 'p', 'products', 'settings', 'signup', 'store', 'subscriptions',
    'subs', 'turbo', 'prime', 'wallet', 'payments', 'privacy', 'legal', 'help', 'broadcast', 'popout',
    'embed', 'u', 'dashboard', 'moderator', 'inventory', 'drops', 'friends', 'messages', 'creatorcamp',
  ]);

  // The whole twitch.tv address goes to the app, which opens it with Twitch's
  // own link handling (TwitchMods turns twitch://www.twitch.tv/... back into it).
  function targetFor(loc) {
    const path = loc.pathname.replace(/\/+$/, '');
    if (loc.hostname === 'clips.twitch.tv') {
      return /^\/[A-Za-z0-9_-]+$/.test(path) && path !== '/embed' ? 'twitch://clips.twitch.tv' + path : null;
    }
    const first = path.split('/')[1];
    if (!first || webOnly.has(first.toLowerCase())) return null;
    const query = loc.search.replace(/^\?/, '').split('&').filter(function (kv) { return kv && !/^web(=|$)/.test(kv); }).join('&');
    return 'twitch://www.twitch.tv' + path + (query ? '?' + query : '');
  }

  // Safari's own App Store banner offers to download Twitch: it doesn't know the
  // app is already here. Ours replaces it.
  function dropAppStoreBanner(root) {
    root.querySelectorAll('meta[name="apple-itunes-app"]').forEach(function (m) { m.remove(); });
  }
  dropAppStoreBanner(document);
  new MutationObserver(function () { dropAppStoreBanner(document); })
    .observe(document.documentElement, { childList: true, subtree: true });

  let target = targetFor(location);
  // Open the app straight away; the banner stays for anyone who taps Cancel.
  if (target) { try { location.replace(target); } catch (e) {} }

  // Safari's banner layout: icon, name, one line, button, close.
  const DISMISSED = 'twitchmods-banner-closed';
  function showBanner() {
    const existing = document.getElementById('twitchmods-banner');
    if (!target) { if (existing) existing.remove(); return; }
    if (existing) { existing.shadowRoot.querySelector('.open').href = target; return; }
    try { if (sessionStorage.getItem(DISMISSED)) return; } catch (e) {}
    const api = typeof browser !== 'undefined' ? browser : (typeof chrome !== 'undefined' ? chrome : null);
    const icon = api && api.runtime && api.runtime.getURL ? api.runtime.getURL('images/icon-128.png') : '';

    const host = document.createElement('div');
    host.id = 'twitchmods-banner';
    const shadow = host.attachShadow({ mode: 'open' });
    shadow.innerHTML = `
      <style>
        :host { all: initial; display: block; position: relative; z-index: 2147483647; }
        .bar { display: flex; align-items: center; gap: 12px; padding: 12px 14px 12px 16px;
               background: #f7f7f7; color: #000; border-bottom: 0.5px solid rgba(0,0,0,.15);
               font-family: -apple-system, system-ui, sans-serif; -webkit-font-smoothing: antialiased; }
        img { width: 57px; height: 57px; border-radius: 13px; flex: none; }
        .text { flex: 1; min-width: 0; }
        .title { font-size: 16px; font-weight: 500; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
        .sub { font-size: 14px; color: #8a8a8e; margin-top: 2px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
        .open { flex: none; padding: 7px 18px; border-radius: 999px; background: #e9e9eb; color: #007aff;
                font-size: 15px; font-weight: 700; text-decoration: none; letter-spacing: .2px; }
        .close { flex: none; width: 30px; height: 30px; border-radius: 50%; border: 0; padding: 0;
                 background: #e9e9eb; color: #007aff; font-size: 18px; line-height: 30px; text-align: center; }
        @media (prefers-color-scheme: dark) {
          .bar { background: #1c1c1e; color: #fff; border-bottom-color: rgba(255,255,255,.12); }
          .open, .close { background: #2c2c2e; color: #0a84ff; }
        }
      </style>
      <div class="bar">
        ${icon ? '<img alt="">' : ''}
        <div class="text"><div class="title">TwitchMods</div><div class="sub">Watch this in the app</div></div>
        <a class="open">Open</a>
        <button class="close" aria-label="Close">✕</button>
      </div>`;
    if (icon) shadow.querySelector('img').src = icon;
    shadow.querySelector('.open').href = target;
    shadow.querySelector('.close').addEventListener('click', function () {
      try { sessionStorage.setItem(DISMISSED, '1'); } catch (e) {}
      host.remove();
    });
    const body = document.body || document.documentElement;
    body.insertBefore(host, body.firstChild);
  }
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', showBanner);
  else showBanner();

  // twitch.tv changes pages without reloading (tapping a category, a channel,
  // a video), so this script doesn't run again: follow the address and keep
  // the banner's Open pointing at the page that's showing now.
  let lastHref = location.href;
  setInterval(function () {
    if (location.href === lastHref) return;
    lastHref = location.href;
    if (new URLSearchParams(location.search).has('web')) return;
    target = targetFor(location);
    if (document.body) showBanner();
  }, 500);
})();
