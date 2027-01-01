#pragma once
#import <Foundation/Foundation.h>

// Single source of truth for every NSUserDefaults key the tweak reads or
// writes. Use these constants everywhere instead of @"..." literals so a
// typo becomes a compile-time error rather than a silently-NO boolForKey.

extern NSString *const TWABKeyAdBlockEnabled;
extern NSString *const TWABKeyAdBlockProxyEnabled;
extern NSString *const TWABKeyAdBlockCustomProxyEnabled;
extern NSString *const TWABKeyAdBlockProxy;
extern NSString *const TWABKeyEmotesEnabled;
// Integer index of the tab to land on at launch. Key absent (or value < 0)
// means "use Twitch's default tab".
extern NSString *const TWABKeyLaunchTab;
// Integer index of the SUB-tab within the chosen LaunchTab (Home or Browse
// have sub-tabs). Key absent means "no sub-tab override". Paired with
// TWABKeyLaunchTab — sub-tab is only applied when the chosen parent's
// container view controller appears.
extern NSString *const TWABKeyLaunchSubTab;
// BOOL — when YES, the Twitch Stories horizontal strip at the top of the
// Home tab is removed from the view hierarchy on first layout.
extern NSString *const TWABKeyHideStories;
// BOOL — when YES, the Turbo "Go Ad-Free" upsell banner on the Following tab
// is hidden/collapsed on layout.
extern NSString *const TWABKeyHideAdFreeButton;
// BOOL — when YES, the Evolve "Live" feed's max-watch-time limit is
// neutralized so a live preview keeps playing instead of stopping and
// showing the Watch/Follow blocking overlay. Implemented by rewriting the
// `maxStreamWatchSeconds` field in the FeedItems GraphQL response.
extern NSString *const TWABKeyDisableWatchLimit;
// Array of emote words — most recently picked first — shown in the "Recent"
// section of the chat emote picker. Not a user setting; not exported.
extern NSString *const TWABKeyRecentEmotes;
// BOOL - when YES, the 7TV bar above the keyboard (React Native chat) or the
// 7TV button in the chat bar (native chat) is hidden. Long-pressing
// Twitch's emote button still opens the 7TV picker.
extern NSString *const TWABKeyHidePickerButton;
// BOOL - when YES, animated 7TV emotes in the emote picker stay on their still
// frame instead of being upgraded to the animated file once scrolling settles.
// The still is about 1/50th the size. Default NO; read when the picker opens.
extern NSString *const TWABKeyPickerStillEmotes;
extern NSString *const TWABKey7TVCosmetics;
extern NSString *const TWABKeyTimeoutChoices;
// NSInteger MB - space for saved emote images (chat 60%, picker 40%). One of
// 100/250/500/1000; default 500 (the old fixed 300 + 200).
extern NSString *const TWABKeyEmoteStorageMB;
// BOOL - when YES, chat keeps messages a moderator deleted (CLEARMSG) and the
// messages of users who were timed out / banned (CLEARCHAT), and shows a
// system line saying what happened instead. Default NO.
extern NSString *const TWABKeyKeepDeletedMessages;
// NSInteger - how a kept message looks: 0 red highlight (default), 1 faded and
// crossed out, 2 red and crossed out.
extern NSString *const TWABKeyDeletedStyle;
// BOOL - green highlight on chat messages that reply to you or @mention you.
// Default NO.
extern NSString *const TWABKeyHighlightMentions;
// BOOL - the "Replying to @name: message" line over a reply isn't cut to one line.
extern NSString *const TWABKeyFullReplyText;
// BOOL - read chat as a guest in channels that banned you. Default NO.
extern NSString *const TWABKeyShowBannedChat;
extern NSString *const TWABKeyRemoveChatDelay;
// BOOL - when YES, the Live page's "From channels you follow" bar of clips /
// recaps (GraphQL op AnnouncementsRecapsBar) is emptied so it isn't shown.
extern NSString *const TWABKeyHideRecapsBar;
// BOOL - Declutter: remove the "+" (Create) tab from the bottom tab bar.
extern NSString *const TWABKeyHideCreateTab;
// BOOL - Declutter: remove the gifter/cheer leaderboard strip under the player.
extern NSString *const TWABKeyHideLeaderboard;
// BOOL - Declutter: remove the Subscribe and Gift a Sub buttons on the stream screen.
extern NSString *const TWABKeyHideSubscribe;
// BOOL - Declutter: remove the Bits (cheer) button from the chat box.
extern NSString *const TWABKeyHideBits;
extern NSString *const TWABKeyHideSharedChatBanner;
// BOOL - Declutter: no followers-only / unique chat bar above the chat box.
extern NSString *const TWABKeyHideChatModeBar;
// BOOL - Declutter: remove the bar under the player and let chat use its space.
// Its buttons come back while the channel info panel is open.
extern NSString *const TWABKeyHideChannelBar;
// BOOL - Declutter: remove the extensions button (e.g. viewer maps) on the stream screen.
extern NSString *const TWABKeyHideExtensions;
// BOOL - Declutter: hide the sub goal progress bar above chat (community highlight sub-toggle).
extern NSString *const TWABKeyHideSubGoal;
// BOOL - Declutter: master toggle for hiding community highlights above chat.
extern NSString *const TWABKeyHideCommunityHighlights;
// BOOL - Declutter: hide pinned chat messages (community highlight) via GQL.
extern NSString *const TWABKeyHidePinnedMessages;
// BOOL - Declutter: hide hype trains (community highlight) via GQL.
extern NSString *const TWABKeyHideHypeTrains;
// BOOL - Declutter: hide predictions (community highlight) via GQL.
extern NSString *const TWABKeyHidePredictions;
// BOOL - Declutter: hide polls (community highlight) via GQL.
extern NSString *const TWABKeyHidePolls;
// BOOL - Declutter: hide sub goal progress bar (community highlight) via GQL.
extern NSString *const TWABKeyHideSubGoal;
// BOOL - Declutter: hide Twitch Drops notifications (community highlight) via GQL.
extern NSString *const TWABKeyHideDrops;
// BOOL - Declutter: hide the clip button on the player controls.
extern NSString *const TWABKeyHideClipButton;
// BOOL - when YES, bonus channel points (the chest that appears after watching)
// are claimed automatically. Default NO.
extern NSString *const TWABKeyAutoClaimPoints;
// NSString (comma-separated) - channels that skip the ad-block proxy.
extern NSString *const TWABKeyProxyWhitelist;
// What goes through the ad block proxy: 0 streams (default), 1 + Twitch's integrity check and
// passport.twitch.tv, 2 all Twitch data. Modelled on TTV LOL PRO's Passport levels.
// Fetch live stream tokens logged out (no Authorization / Client-Integrity), like TTV LOL PRO's anonymous mode.
// NSInteger — emote size preset: 0 = Default (1.0x), 1 = Large (1.15x), 2 = Extra Large (1.3x).
extern NSString *const TWABKeyChatEmoteScale;
// NSInteger — text size preset: 0 = Default (1.0x), 1 = Large (1.15x), 2 = Extra Large (1.3x).
// Beta: scales all React Native text in the app, not just chat.
extern NSString *const TWABKeyChatTextScale;
// NSString — country name of the built-in proxy the user prefers, or
// nil/empty for Automatic. A preference, not a lock: if that proxy is down
// the pool still fails over to the others.
extern NSString *const TWABKeyPreferredProxy;
// BOOL — block Twitch's usage analytics, crash/usage reports and ad
// measurement (on by default).
extern NSString *const TWABKeyBlockTracking;
// BOOL - Stream Rewind: Twitch's own live rewind (scrub bar, double-tap skip,
// Jump to Live) on the live player, playing the stream's in-progress VOD.
// Experimental (Twitch hasn't released it), default NO.
extern NSString *const TWABKeyStreamRewind;
// BOOL - Play on External Display: the stream fills a connected screen, the
// phone keeps chat and the controls. Default NO.
extern NSString *const TWABKeyExternalDisplay;
// BOOL - Play With Other Audio: music from other apps keeps playing, and holding
// the mute button turns that music down. Default NO.
extern NSString *const TWABKeyPlayWithOtherAudio;
// float - how loud that music is: 0 = the slider's left end (1%), 1 = as it is.
// Absent = 1.
extern NSString *const TWABKeyMusicVolume;
// NSInteger - Default Quality: 0 = Twitch Default, TWABQualitySource = highest,
// otherwise the number of lines (1080, 720, ...).
extern NSString *const TWABKeyDefaultQuality;
// NSInteger - the same on cellular: 0 = same as Wi-Fi,
// TWABQualityTwitchOnCellular = Twitch Default.
extern NSString *const TWABKeyDefaultQualityCellular;
// BOOL - Fix Stuck Age Verification: drop Twitch's native "Verify your age"
// gate (AgeGatingViewController) and lift its playback/navigation blocks. The
// DeclaredAgeRange entitlement a resigned build can't carry makes the gate
// loop forever. Default YES.
extern NSString *const TWABKeyFixAgeGate;
enum { TWABQualityTwitchOnCellular = 1, TWABQualitySource = 99999 };
// BOOL - Sub-only VODs: when a VOD's usher playlist is refused (sub-only),
// rebuild it from the CDN so it plays. Experimental, default NO.
extern NSString *const TWABKeySubOnlyVODs;
// BOOL - Unmute VODs: put the original (with sound) back for muted VOD
// segments while the CDN still has it. Experimental, default NO; read when
// sessions are made, so it takes a restart.
extern NSString *const TWABKeyUnmuteVODs;
// BOOL - Recover VODs: list a channel's unlisted and deleted broadcasts (stream
// ids from a third-party index) and rebuild them from the CDN while it still has
// them. Experimental, default NO; read when sessions are made (needs a restart).
extern NSString *const TWABKeyRecoverVODs;

// Country names of the built-in proxies, in the same order as the addresses
// in the default proxy list.
NSArray<NSString *> *twab_defaultProxyNames(void);

// Built-in proxies that Automatic only uses when every other one is down
// (e.g. Russia, where Twitch caps quality at 720p). Empty with Custom Proxy
// on. Choosing one by country still uses it.
NSSet<NSString *> *twab_backupOnlyProxyAddresses(void);
// Default servers where Twitch caps live quality at 720p ("720p" flag in
// proxies.json), shown as "up to 720p" in the country menu.
NSSet<NSString *> *twab_max720ProxyAddresses(void);

// The built-in proxy address the user picked, or nil for Automatic (or when
// Custom Proxy is on, where the preference doesn't apply).
NSString *twab_preferredProxyAddress(void);

// Resolves which proxy address to use right now: the user's custom value
// when the custom-proxy toggle is on, otherwise the bundled default.
// Preserves the prior call-site semantics exactly (returns whatever
// stringForKey: returned, including nil/empty, when custom is enabled).
NSString *twab_effectiveProxyAddress(void);

// Normalizes a proxy address string into an NSURL. Prepends http:// if no
// scheme is present so addresses like "user:pass@host:port" parse with the
// expected scheme/host instead of NSURL treating "user" as the scheme.
// Returns nil if the address can't be parsed into something with a host.
NSURL *twab_normalizedProxyURL(NSString *address);

// Splits the effective proxy address on commas / newlines / whitespace into
// an ordered list of proxy addresses to try. Returns an empty array if the
// configured value has no parseable entries. Order is preserved — callers
// should ping each in sequence and use the first that responds.
NSArray<NSString *> *twab_effectiveProxyAddresses(void);

// Returns YES if the Twitch auth token embedded in the URL query string
// marks the user as subscribed or Turbo. Such users don't see preroll ads
// anyway, so proxying their requests just exposes their credentials to a
// third party with no ad-block benefit. The "token" query parameter is a
// JSON-encoded blob; this parses it leniently and returns NO on any
// malformed input.
BOOL twab_userIsAdExempt(NSString *queryString);

// Returns YES if the channel extracted from the Usher URL path is in the
// user's proxy-skip whitelist. Path format: /api/channel/hls/<name>.m3u8
BOOL twab_channelIsWhitelisted(NSURL *usherURL);
