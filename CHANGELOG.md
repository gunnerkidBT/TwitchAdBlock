# What's New

A plain-language list of what's changed in TwitchMods — what each update
actually *does for you*, in normal words. Newest changes are at the top.

---

## v0.1.42 — January 2, 2027

**Watch on a TV or monitor.** New setting: Play on External Display (TwitchMods
settings → Playback, off by default). Connect a screen with a cable, and the
stream or past broadcast fills it while your phone keeps chat and the controls.
You can browse Twitch, switch streams or turn your phone without changing what's
on the big screen. If you open another app, iOS goes back to showing a copy of
your phone there, and the video continues in a floating window. Made for iOS 27;
it may not work on older versions.

**Keep your music playing.** New setting: Play With Other Audio (TwitchMods
settings → Playback, off by default). Spotify, Apple Music and podcasts keep
playing while you watch. Hold the player's mute button for a Music slider that
turns the music down and leaves the stream as it is. While the setting is on, the
lock screen controls belong to the music app, and the phone's silent switch
doesn't mute stream previews.

**Read chat where you're banned.** New setting: Show Chat When Banned
(TwitchMods settings → Chat → Messages, off by default). Channels that banned
you show their chat instead of the "You are banned from Chat" screen. You still
can't send messages there. If you're banned or unbanned while watching, the chat
switches over by itself.

**Sub-only past broadcasts that wouldn't start.** Twitch no longer keeps the
original-quality copy of some broadcasts. TwitchMods now goes straight to the next
best quality, so those play too.

**Easier to minimize past broadcasts.** The minimize button in the corner is very
small. Taps right next to it now count too.

**Shared chat banner works again.** With Hide Channel Bar on, tapping "Live and
Sharing Chat With" did nothing. It opens the list of streamers again.

**One name: TwitchMods.** The downloads and the jailbreak package used to be
called TwitchAdBlock. They now match the name in the app. It's the same mod, it
updates as usual, and your settings stay.

---

## v0.1.41 — December 27, 2026

**Korean.** TwitchMods settings show in Korean when Twitch is set to Korean
(iOS Settings → Apps → Twitch → Language).

**Keep Deleted Messages fixes.**
- In your own channel, a message you delete is now marked by Twitch itself,
  with "(Deleted by your name)" after it. Only that message is marked, even if you
  sent the same text twice, and messages that are only emotes work too.
- Sending the same text again no longer changes how the deleted one looks.
- A faded message stays faded after you press and hold it.

**Tapping the lock screen player opens Twitch** on installs where it did
nothing or only made the player bigger, such as ones signed with Feather or
RyukSign. The Dynamic Island on those installs now works like the App Store
app too: it shows the stream in audio only mode, but not while video plays.
Thanks to YTMACE for the fix.

**Fixed: past broadcasts ignoring taps on iOS 27.3.1.** After turning the phone,
tapping the video didn't bring up its buttons, so you couldn't go full screen,
pause or skip.

**Fixed: a "Replying to" pop-up when tapping the stream.** It could open on any
tap after watching a chat with replies in landscape or on iPad.

**Hide Subscribe Buttons covers landscape and iPad too.** Twitch is trying out
Gift and Subscribe buttons over the video or at the top of chat there; the
setting now hides those as well.

**Hide Stream in Dynamic Island is removed.** It's no longer needed for video,
which now stays out of the Dynamic Island by itself.

## v0.1.40 — December 25, 2026

**Keep Deleted Messages fixes.**
- Deleting one message no longer marks another message from the same person
  as deleted (it happened most with messages that were only emotes, and stayed
  after reopening chat).
- As a moderator with the Crossed Out style, deleted messages are faded as
  well as crossed out, so messages that are only emotes show as deleted too.
- With 7TV/BTTV/FFZ emotes turned off, messages already in chat when it opened
  are now recognised when they're deleted.
- After deleting your own message as a moderator, sending the same text or
  emote again no longer shows the new one as deleted.

**Hide Stream in Dynamic Island** (Playback settings, off by default). Keeps
the stream out of the Dynamic Island while it plays in the background. The
lock screen and Control Center player stays, without the title or picture, so
pause still works.

**Show Full Reply Text** (Chat settings, off by default). The "Replying to
@name: message" line above a reply shows the whole message, not just its first
line. Restart Twitch after turning it on or off.

**Landscape and iPad chat show what a reply answers, like portrait.** Replies
now have the "Replying to @name: message" line above them, with emotes, in
place of the small name tag. (IPA only; on jailbroken phones, tap the name tag
to see the message.)

## v0.1.39 — December 22, 2026

**Highlight Replies and Mentions** (Chat settings, off by default). Messages
that reply to you or @mention you get a green highlight, so you can spot them in
a busy chat.

**New deleted message style: Red and Crossed Out.** Deleted Message Style has
a third choice that shows the red highlight and a line through the text, so
deleted messages stand out from other highlights.

**Hide Followers-Only and Unique Chat Bar** (Declutter: Chat, off by default).
Removes the bar above the chat box that says chat is in followers-only or unique
chat mode, giving that space back to chat. If a message can't be sent, chat
still tells you why.

**See what a reply answers in landscape and iPad chat.** There, Twitch marks a
reply with only the name it answers. Tap that name to see the message.

**The sponsor logo stays hidden after returning to the app.** Unlocking the
phone during background play could bring back a sponsor's logo above chat.

**Smoother streams with 7TV Paints on.** When new paints arrived, chat redrew
every line several times in a few seconds, which could make the stream stutter.
Now it redraws at most once every 3 seconds.

**Skip Proxy for Channels works on every channel.** Some channels load
their stream from a newer Twitch address, and the list had no effect on them.

## v0.1.38 — December 20, 2026

**Fix for the app not responding after deleting a chat message.** On some
phones an invisible pop-up could stay over the screen and catch every tap. It
no longer catches taps, and it closes by itself.

**Deleted messages stand out.** With Keep Deleted Messages on, a message a
moderator deletes now gets a red highlight, and so do the messages of someone
who gets timed out or banned. The grey note saying what happened is still there.
Moderators with Twitch's own setting on Detailed get the red behind Twitch's
crossed-out text, and no grey note, since Twitch already says who did it.
Prefer them faded and crossed out? Pick it in **Deleted Message Style**, right
under Keep Deleted Messages.

**Hides the Bonus Round banner.** Twitch's new sponsored gift banner above chat
("Marvel Rivals is gifting!", levels and rewards) now goes away with Hide
Community Highlights → Hype Trains.

**Removes the ad strip under the video.** The thin sponsored bar between the
video and chat, marked "Ad", is now removed with Ad Block on.

**Search in settings.** A search box at the top of the TwitchMods page finds any
setting by name or description. Tap a result to go straight to it.

**Settings in Spanish and Traditional Chinese.** The TwitchMods pages follow the
language Twitch is in. Every other language still gets English.

**7TV name paints in past broadcasts.** With 7TV Name Paints on, names in the
chat replay of a VOD get their paint too. 7TV badges still only show in live
chat.

**Past broadcast chat no longer starts late.** In some past broadcasts the chat
replay could stay empty or stop for a minute or more, even though the video
played. It now keeps up with the video.

**Emotes next to Russian, Japanese and other non-English text in past
broadcasts.** They could cover the wrong letters in chat replay. They now sit
exactly where the emote's name was, and the first messages get their 7TV emotes
too.

**Your own emotes work the first time you open a live channel.** The first time you
watched a channel, its 7TV emotes could stay as plain text in the messages you
sent, until you opened the channel again.

**Less work in the background.** TwitchMods does less for every chat message,
page load and scroll, so it takes a bit less of the phone's processor.

**7TV badges no longer cover Twitch badges.** The 7TV badge now has its own
space next to the others, at the same size and height.

**Replies keep their own paint.** Someone replying to a person with a 7TV paint
or badge could show up with that person's paint for a message or two.

## v0.1.37 — December 18, 2026

**7TV Name Paints setting shows up.** In 0.1.36 the setting was missing from
Chat settings, so paints couldn't be turned on. It's now in Chat → Emotes.

**7TV, BTTV and FFZ emotes in chat history.** The messages already in chat when
you open it showed emote names as plain words. They now show as emotes,
including wide and combined ones.

## v0.1.36 — December 18, 2026

**Works with Twitch 32.5.** This update is built for the newest Twitch app.
Everything from 0.1.35 was checked on it: ad blocking, emotes, chat, Stream
Rewind, sub-only, recovered and unmuted VODs.

**7TV name paints and badges.** Names in chat show the colours and patterns
people pick on 7TV, and their 7TV badge sits in front of their name. Someone's
very first message may still show Twitch's colour; the next ones get their
paint. Off by default (it asks 7TV about the people chatting); turn it on
in Chat → 7TV Name Paints.

**Pick your own timeout lengths.** For moderators: the three quick lengths
under Timeout (10 sec, 1 min, 5 min) can be any lengths you like, up to 2
weeks, so a longer timeout no longer means going through Other... every time.
Works in every language Twitch offers. Mod View's one-tap Timeout button
(10 min) can have its own length too. Set them in Chat → Timeout Buttons.

**Your own wide emotes keep their size.** Sending a wide 7TV emote on its
own (like widepeepoHappy) right after a narrower one could draw it small.
Fixed.

**Fixed a crash during playback.** The app could close while watching, most
often a few seconds into a sub-only VOD. Fixed.

**Recovered VODs play after a sub-only VOD.** If you had just watched a
sub-only VOD, a recovered (unlisted or deleted) VOD could say it wasn't
available in your region. Fixed.

**No ads on stream previews on Twitch 32.5.** Previews on the home feed and
in channel lists now ask for the stream the same way the Twitch app normally
does, which keeps them ad-free.

**VoiceOver reads emote cards correctly.** On a 7TV, BTTV or FFZ emote's card,
VoiceOver said "Twitch Global Emote". It now reads what the emote is, like
"7TV channel emote".

**Albania server added.** The servers are now Portugal, Belarus and Albania
(all up to 1080p), with Serbia as the backup. Russia was removed. This already
reached your app through the server list.

## v0.1.35 — December 16, 2026

**New Belarus server with full quality.** The built-in servers are now
Portugal and Belarus (both up to 1080p), with Russia and Serbia kept as
backups. This already reached your app through the server list.

**Server menu shows which servers are capped at 720p.** Twitch only
offers up to 720p through some servers (Russia and Serbia); they're now
marked "up to 720p" in the country menu.

**Faster server picked when you open a stream.** The app could stay on
a server that had become much slower than the others (for example one it
picked before it had finished checking them all). It now moves to a
faster one when you open a stream, never in the middle of one.

**Chat keeps up with the stream.** Channels without a chat delay now
show messages as soon as they arrive. Some streamers turn on a chat delay
(2–6 seconds) so their mods can remove messages before viewers see them;
that's kept unless you turn on the new **Remove Chat Delay** setting
(Chat → Messages).

**Emote Size and Chat Text Size apply after a restart.** Changing them
while chat was open could leave some lines with small emotes and cut-off
names. The settings now say to restart Twitch after changing them.

**Fewer ways for Twitch to see your real country.** With the proxy on,
Twitch's app check, its sign-in session and the video player's own
reports back to Twitch now go through the proxy too, not just the stream.

**Home feed previews go through the proxy.** The feed fetched its stream
previews straight from your own connection, so Twitch still saw your real
country and put ads in them even with the proxy on. They now go through the
proxy like every other stream.

**Fewer wasted checks after proxy logins change.** When the built-in
servers get new passwords, the app stops re-testing the old ones in the
background.

## v0.1.34 — December 14, 2026

**Emote picker loads much faster on far-away connections.** When 7TV is
slow to answer each request (common far from its servers), the picker no
longer mistakes that for a slow connection: it keeps many downloads going
and stops throwing away half-finished ones while you scroll.

**The picker fills in top to bottom**, and once everything on screen has
loaded it keeps loading the rest of the channel's emotes in the
background. Emotes that arrive while the picker is open show up without
reopening it.

**Emote Storage setting.** Chat → Emote Storage sets how much space saved
emote images can use: 100 MB, 250 MB, 500 MB (default) or 1 GB.

**No more blank space at the top of Live.** With "Hide From Channels You
Follow" on, the space it left could stay empty above the first stream.

**Following and unfollowing channels gets through.** Twitch could turn the
request down as failing its app check.

**Open in TwitchMods follows you around twitch.tv.** After moving to
another page on the site (like a category), the banner's Open button now
opens that page instead of the one you first landed on.

**Audio Only on DJ channels.** Channels in Twitch's DJ program now offer
Audio Only in the player settings like any other channel.

## v0.1.33 — December 12, 2026

**Sign in with Google and Amazon works.** These used to fail straight away
in the sideloaded app. The sign-in page now opens inside Twitch instead.
Sign in with Apple still doesn't work in the sideloaded app.

**Less battery use in busy chats.** Emotes are loaded once and kept ready,
animated emotes take much less work to play, and on 120 Hz phones they
redraw at 60. In a busy chat, emotes now cost about the same as having
them off.

**Faster, more reliable emotes.** The emote picker fills in quickly on
big channels, reuses emotes you've already seen in chat, and no longer
leaves blanks. When 7TV is slow, a few stuck images no longer stop the
rest of chat's emotes from showing.

**Still Emotes in Picker.** New setting under Chat that shows the picker's
7TV emotes as still pictures. They're up to 50 times smaller, so the picker
fills in much faster on a slow connection.

**Combined emotes.** 7TV zero-width emotes and BTTV overlays (like
SantaHat) now sit on top of the emote before them, in live chat and VOD
replay.

**Animated emotes in VOD chat replay** now move, with the right colours.

**Hide Hype Trains** also hides trains that start while you're watching.

**Ad blocking keeps working when proxy logins change**, without
restarting the app.

**Past Broadcasts** loads the full list instead of stopping partway.

**Launch page** (like Following) is already showing when the app opens,
without Live flashing first.

**Saved emote images are capped** (300 MB chat, 200 MB picker). Reload
Emotes shows the space used and clears it.

**Send Logs** leaves out chat text, names and other personal details, and
the logs are shorter and more useful.

## v0.1.32 — December 8, 2026

**Twitch 32.4.** Built for the latest Twitch version.

**Tapping the top of chat works again.** With Hide Channel Bar on, the
messages that moved up into the bar's old space couldn't be tapped
(usernames, emotes), most noticeable with several other Declutter options on.

**Send Logs button.** Settings → Send Logs collects what TwitchMods logged
since you opened the app into one file you can attach to a bug report. Proxy
logins, tokens and chat messages are left out. Needs iOS 15 or later. The file also
includes your previous session, so it still helps if you closed the app
after the problem happened, and it still has your lines after a long
session where iOS no longer gives them back.

**Your own wide emotes keep their size.** A wide 7TV/BTTV/FFZ emote in a
message you sent could shrink to a square a little while later, while the
same emote from other people stayed wide, came out narrower than everyone
else's, or came out far too big after you sent a different wide emote. Emotes
picked from the suggestions while typing (like ":b" → Binoculars) get their
own size too. It now matches.

**Emotes in repeated messages.** Some chat apps add a hidden character to a
message when someone sends it twice in a row, which made the emote show as
plain text. Those now show as emotes too.

**Long custom timeouts.** For moderators: tapping a name → Timeout → Other
and entering more than 999 seconds failed with "Unable to timeout user." It
now works like it does in Mod View.

**Emote Size in VOD chat replay.** Large emotes now apply to chat replay on
past broadcasts too. The line makes room for them, so nothing overlaps.

**Large emotes make room.** With Emote Size on Large, emotes no longer cover
the words after them or the message below: the line makes space and the row
gets taller.

**Updated channel emotes show up.** When a channel replaced a 7TV/BTTV/FFZ
emote with a new one under the same name (a Christmas version, say), the app
kept showing the old one. The new one now replaces it.

**Hide Stories stays on.** The stories row could come back after switching
tabs or accounts. It's now hidden again whenever the feed reappears.

**Sturdier Default Quality.** If a Twitch update changes how the player
reports its qualities, Default Quality now just stops instead of crashing
the app.

## v0.1.31 — December 6, 2026

**Settings in pages.** TwitchMods settings now open on a short list: Ad
Blocking, Chat, Playback, Past Broadcasts, Declutter and General. Tap one to
see its settings. Chat is grouped into Emotes, Messages
and Channel Points, and Community Highlights has its own page under Declutter.

**Crash opening some channels.** With Default Quality set, channels that
stream in both landscape and portrait (like FoxieKT and F1NN5TER) crashed the
app as soon as the stream opened. They open normally now.

**Animated emotes in sync.** When the same animated 7TV, BTTV or FFZ emote is
in chat several times, every copy now moves together, like on the website.

**Emotes matched like 7TV.** When 7TV, FFZ and BTTV all have an emote with the
same name, chat now picks the same one the 7TV extension does (the channel's
own emotes first, then 7TV, FFZ, BTTV), instead of whichever loaded first.
Twitch emotes in a message are never replaced. Emotes after an emoji such as
❤️ or a flag no longer land in the wrong spot. Thanks to dragonplus8 for the
groundwork.

**Sharper wide emotes.** Wide 7TV, BTTV and FFZ emotes that don't move were
blurry in chat. They now show at full resolution.

**Emotes reloading after switching apps.** 7TV, BTTV and FFZ emotes in chat
no longer blank out and load again one by one when you come back to Twitch.
Emotes you've already seen now load straight from your phone.

**Emotes on big channels load more reliably.** Channels with hundreds of 7TV,
BTTV or FFZ emotes could leave many of them blank in chat and in the emote
picker. They're now processed a few at a time instead of all at once. The emote
picker also keeps its images between openings, so reopening it on a big channel
no longer leaves blank spots.

**Bigger emotes no longer cover names.** With a bigger Emote Size, wide emotes
grew over the username in front of them. They now grow to the right, and
the line leaves room for them, so text after an emote isn't covered either. Extra Large
is gone from Emote Size because those emotes spilled over the lines around
them; if you had it, you're now on Large.

**Launch screen stuck on a blank Live tab.** With the launch screen set to
Following, Twitch sometimes jumped back to Live right after opening, and Live
stayed empty until you swiped. TwitchMods now switches back to your choice if
that happens, unless you've already started using the app.

**Shared chat banner.** With Hide Channel Bar on, the "Live and Sharing Chat
With" banner covered pinned messages and the top of chat. Chat now starts below
it. There's also a new switch, Settings → Declutter → Hide Shared Chat
Banner, if you'd rather not see it (off by default).

**Hype train stuck open.** With Hide Channel Bar on, an expanded hype train
slid partly behind the video and couldn't be closed. It now stays fully in view
while open.

**Blank bar after gifted subs.** With Hide Sub Goal or Hide Leaderboard on, a
batch of gifted subs could bring back an empty gap above chat. It now stays
hidden.

**Hide Channel Bar fixes.** Turning it off now puts everything back straight
away, instead of on the next stream. Before, a sub goal banner could end up
drawn over the chat messages. The channel points rewards could also draw over
the chat when you scrolled them, mostly on smaller iPhones.

**Hide Leaderboard covers sub campaigns.** During a sub campaign ("Sub for
..." with gift badges), the campaign's top supporters showed in the leaderboard
strip under the video even with Hide Leaderboard on. They're hidden now too.
Hide Sub Goal now also hides the Partner Plus goal ("Help me earn points to
reach Plus Level 2") shown in the same place.

**Hide Bits works on more channels.** On some channels without channel points,
the Bits button in the chat bar could stay visible, or come back after leaving
and returning to the app.

**Channel points button stays put.** With Hide Sub Goal on, the channel points
button next to the chat box could show for a moment and then disappear until you
left and came back to the app.

## v0.1.30 — December 3, 2026

**Updated for Twitch 32.3.**

**Open Twitch links in TwitchMods.** A Safari extension now comes with the app:
tapping a twitch.tv channel, video or clip link in Safari opens it in TwitchMods.
If you tap Cancel, an Open banner stays at the top of the page, in place of
Safari's "download Twitch" banner.
Turn it on in Settings → Apps → Safari → Extensions → Open in TwitchMods, and
allow it on twitch.tv. Add ?web=1 to a link to stay in Safari. Not in the
no-plugins IPA or the jailbreak packages.

**Bigger, sharper emotes on the info card.** Tapping a 7TV, BTTV or FFZ emote
now shows it at full quality, and wide ones use the free space next to the name
instead of shrinking into a square.

**Fixed the info card for Twitch's global emotes.** Tapping ones like <3 could
say "Error loading emote data", because of an error on Twitch's side. Twitch
fixed this in 32.3; this covers older versions.

**Launch Screen no longer pulls you back.** Switching tabs in the first few
seconds after opening the app could jump you back to your launch tab.

**Unlisted VODs show up more reliably, in the right order.** Recover VODs could
miss them if the list loaded before they were found, put them all at the top
instead of by date, and didn't work on the older profile page some people
still have.

**Notification bell shows Off when it's off.** On a channel's profile, choosing
Off in the bell menu turned notifications off but kept showing the previous
choice, so it looked like it didn't work.

**Fixed profiles not loading.** With ad blocking on, opening some channels'
profiles could show just a Retry button, when the channel had a discount on
subscriptions. The same problem could affect subscription, gifting and Bits
screens and the user card in chat.

---

## v0.1.29 — November 30, 2026

**Unlisted broadcasts are labeled.** With Recover VODs on, the unlisted and
deleted past broadcasts it finds start with "[Unlisted]" in the list and the
player, and the player now shows their own title instead of another video's.
Their chat replay stays empty, because Twitch doesn't provide it for them.

**Fixed a crash when opening an unlisted or deleted past broadcast.** With
3rd-Party Emotes on, the app could close when its chat replay loaded.

**Fixed some past broadcasts being blocked by Block Tracking.** One of the
servers Twitch keeps past broadcasts on is also used for ad tracking, so with
Block Tracking on, videos stored there could be blocked too, including ones
Recover VODs was looking for. The videos now get through and the tracking is
still blocked.

---

## v0.1.28 — November 30, 2026

**7TV, BTTV and FFZ emotes in VOD chat replay.** The chat that plays alongside
a past broadcast now shows the channel's 7TV, BTTV and FFZ emotes, just like
live chat. Wide emotes show at their full width. Uses your existing 3rd-Party
Emotes setting.

**Recover VODs.** A channel's unlisted and deleted past broadcasts now show up in
its Videos list and play, as long as the video is still on Twitch's servers.
They play at your Default Quality, and Unmute VODs works on them too. Experimental
and off by default: turn it on in Settings → Home & Playback → Past Broadcasts
(VODs) → Recover VODs, then
restart Twitch.

**Fewer VODs that refuse to play.** Normal past broadcasts no longer get caught up
in the experimental VOD features, and Unmute VODs goes easier on Twitch's
servers, so videos should load more reliably. Muted-for-music sections on VODs
that use the newer video format now turn green when their sound is back.

**Watch sub-only VODs.** Past broadcasts that are limited to subscribers now
play. It works while the video is still on Twitch's servers, and plays at your
Default Quality (the Wi‑Fi or cellular one, whichever you're on). Experimental
and off by default: turn it on in Settings → Home & Playback → Past Broadcasts
(VODs) → Watch Sub-Only VODs, then restart Twitch.

**Unmute VODs.** Parts of a past broadcast that Twitch muted for music get
their sound back, as long as Twitch still has the original audio (usually for
a day or two after the stream). Sections with their sound back show in green
on the seek bar instead of red. Some qualities keep more than others, so a
section may be restored at one quality and not another. It's experimental and
off by default: turn it on in Settings → Home & Playback → Past Broadcasts
(VODs) → Unmute VODs, then
restart Twitch.

**Emote info for 7TV, BTTV and FFZ emotes.** Tapping one used to say "Error
loading emote data". It now shows the emote, its name, where it's from and,
for 7TV and FFZ, who made it.

**Past Broadcasts settings screen.** The VOD options (Unmute VODs, Watch
Sub-Only VODs, Recover VODs) now live on their own screen under Settings → Home
& Playback → Past Broadcasts (VODs), so the main settings list stays short. The
first time you turn on Watch Sub-Only VODs or Recover VODs you'll get a quick reminder to
support the streamer.

**Default Quality.** Pick the quality streams open in, so you don't have to set
it every time. If a stream doesn't have it, you get the next one down, and your
choice is never forgotten. You can pick a different one for cellular. Changing
the quality on a stream still works and only affects that stream. It's in
Settings → Home & Playback, and stays on Twitch Default until you change it.

---

## v0.1.27 — November 28, 2026

**Stream Rewind.** Rewind a live stream without leaving it. Drag the bar on
the player to go back, double-tap the left or right of the video to skip, and
tap Jump to Live to catch up again. Chat keeps going live the whole time. It
works on channels that save their past broadcasts. This is an unreleased
feature Twitch is still building, so it's marked experimental and off by
default: turn it on in Settings → Home & Playback → Stream Rewind.

**Nicer pickers in settings.** Launch Screen and Default Proxy now open a
proper iOS menu right where you tap, with an icon for each choice and a
checkmark on the current one, and each row shows what's picked ("Home · Live",
"Automatic"). Launch Screen is grouped into Home and Browse. Default Proxy
shows each country's current speed, or Offline, under its name, and the
server status now sits under the row's title.

**Tidier Custom Proxy list.** Each of your proxies now shows its server
(without the password) and its current speed or Offline. Tap one for Edit,
Move Up, Move Down or Delete. Add Proxy opens a box to type the address in,
and tells you if it doesn't look right.

**One look for all settings.** Every setting now has the same layout: its name,
a short line under it saying what it does, and on the right a switch, the
current choice, or an arrow. Emote Size and Chat Text Size are now menus like
Launch Screen, and Skip Proxy for Channels shows your list under its name
instead of cutting it off.

**Deleted message notes read like Twitch's.** With Keep Deleted Messages on,
the note under a removed message now uses Twitch's own wording, like
"name's message was deleted by a moderator", "name has been timed out for 600
seconds." or "name is now banned from this channel.", without the shield icon.
They're now always a plain grey line like Twitch's own notices, so the
Highlight Notes option is gone.

**Wide emotes always keep their shape.** The Keep Wide Emote Shape setting is
gone. Wide 7TV, BTTV and FFZ emotes now always show at full size in their real
shape, for everyone.

**Diagnostics removed.** The Diagnostics screen under Tools is gone; Tools now
has just Export Settings and Import Settings.

---

## v0.1.26 — November 27, 2026

**Block Tracking.** A new switch under Ad Blocking, on by default, stops
Twitch's usage tracking, crash reports and ad measurement from being sent.
Nothing in the app changes; it just sends less about you.

**Full quality on Automatic.** One of the built-in servers is in a country
where Twitch limits streams to 720p. Automatic now only uses it as a backup
when the others are down, so you get 1080p (and higher) without changing
anything. It's marked "backup, up to 720p" in the server list, and you can
still pick it yourself.

**Servers update without an app update.** The server list now updates by
itself in the background. If a server goes down, slows down or starts
showing ads, it can be swapped out or a new one added within minutes, and
you get it the next time you open the app, with nothing to install. If the
list can't be downloaded, the app keeps using the one it already has.

**Fixed "Try Ad-Free" on your profile.** Twitch 32.2 rebuilt the profile
page, so Hide "Go Ad-Free" Button no longer removed its "Try Ad-Free" button,
and the old way of hiding it could upset the layout of the page. It's now
removed cleanly, with no leftover gap.

**Fixed missing category buttons on the Live page.** With Hide "From
Channels You Follow" on, the buttons above the streams (All, League of
Legends and so on) didn't show until you scrolled or switched tabs. They now
show as soon as the page opens.

---

## v0.1.25 — November 24, 2026

**Updated for Twitch 32.2.**

**Fixed the chat box disappearing.** While typing a longer message, the chat
box could go blank above the keyboard for a moment, mostly when your channel
points button was showing your points total. It now stays visible.

**Fixed channels wrongly blocked for your region.** Some channels showed
"Due to your age and/or region, you cannot access this content" (for example
ones labelled Gambling) or said they were restricted in your country, even
though they work for you normally. Content restrictions are now based on
your own location, so these channels open just like they would on regular
Twitch.

**More reliable when a server has problems.** With more than one server set
up, TwitchMods checks them in the background, spreads streams across the
ones that work, and switches to another automatically if one goes down. The
status in settings now shows how many are online.

**Choose your server.** Tap "Default proxy" in settings to pick a country
yourself, with each one's current speed shown, or leave it on Automatic
(recommended). If the country you picked goes down, TwitchMods switches to
another one until it's back.

**Tidier Declutter settings.** The long Declutter list is now split into
three groups (Stream, Chat, and Feeds & Tabs), so it's easier to find what
you're after. Your settings stay exactly as they were.

**Fewer restarts.** Hiding Subscribe, Extensions, Clip, Bits and the "+" tab
now happens the moment you flip the switch, and so does showing them again.
Hiding the channel bar and leaderboard also happens right away (showing those
two again still waits until you next open a stream). When a change you make
has to wait like that, an orange "Applies the next time you open a stream"
note shows under it until it has taken effect.

**Settings fix.** The proxy status and "Skip Proxy for Channels" rows no
longer get cut off at larger text sizes.

---

## v0.1.24 — November 22, 2026

**Wide emotes at full size.** With Keep Wide Emote Shape on (Settings →
Emotes, on by default), wide 7TV/BTTV/FFZ emotes now show at the same height
as normal emotes, and the chat line makes room for them so nothing overlaps.

**Much faster emotes.** Third-party emotes now show up almost instantly, even
in busy chats. Each channel's emote list is remembered between launches, emote
images load from a smaller format, and each image is only prepared once.

**Fixed emotes showing as plain text.** If two channels used the same name for
different emotes, the second channel's emote could show as text. Each channel
now gets its own emotes, and a channel's emote wins over a global one with
the same name, like the 7TV extension.

**Your own emotes show up.** When you send a message with a 7TV, BTTV or
FFZ emote, it now shows as the emote in your own chat right away instead of
as text (wide ones at full size too), and the chat box previews it while
you type.

**7TV/BTTV/FFZ emotes in Twitch's emote picker.** Twitch's own emote picker
now lists the channel's and global 7TV, BTTV and FFZ emotes in two extra
sections, below your Twitch emotes.

**Chat Text Size.** New option in Settings → Chat to make chat messages
bigger: Default, Large, or Extra Large. Only chat messages change size; the
rest of the app stays the same.

**Bigger Emote Size steps.** Large and Extra Large are now noticeably bigger
than Default.

---

## v0.1.23 — November 21, 2026

**Emote Size setting.** New option in Settings → Chat to make emotes bigger.
Choose between Default, Large, and Extra Large.

**Improved proxy reliability.** Switched to a more reliable proxy server so
ad-blocking stays working. If you'd like to help keep the proxy server running,
there's a new "Support the Developer" tip button at the bottom of Settings.

**Fixed Emote Size cell appearance.** The Emote Size selector now matches the
rest of the settings in both light and dark mode.

---

## v0.1.22 — November 20, 2026

**Works with Twitch 32.1.** Updated to run on the latest Twitch app.

**Blocked the "update Twitch" nag.** Twitch 32.x added a new update prompt that
could pop up and interrupt you. It's now automatically dismissed.

**Fixed Home launch screen on Twitch 32.x.** The "Home → Following", "Home →
Live", and "Home → Clips" launch screen options now work correctly on Twitch 32
and newer.

**Fixed "Go Ad-Free" button hiding on Twitch 32.x.** The declutter toggle to
hide the Go Ad-Free button works again on the latest Twitch version.

---

## v0.1.21 — November 15, 2026

**Hide community highlights.** New master toggle in Settings → Declutter that
lets you hide distracting overlays above chat — pinned messages, hype trains,
predictions, polls, sub goals, and Twitch Drops notifications. Each one has its
own sub-toggle so you can pick exactly what to hide.

**Skip proxy for specific channels.** Some channels don't run ads at all. You
can now list channels that should skip the ad-block proxy entirely in
Settings → Proxy → **Skip Proxy for Channels**. Subscribed channels already
skip it automatically.

**Hide clip button.** New toggle to remove the clip button from the video
player controls.

**Fixed Home launch screen on Twitch 31.9.** The "Home → Following", "Home →
Live", and "Home → Clips" options now work again on the latest Twitch version.

**Fixed 7TV emotes from other channels showing in chat.** Emotes from a
channel you previously visited no longer leak into other channels' chats.
Only the current channel's emotes and globals are shown.

**Fixed a video playback error with proxied streams.** Some streams could
show "an error has occurred trying to play this content" when using the
proxy. Fixed.

**Fixed settings import.** Importing an old settings file no longer causes
playback errors — stale settings are properly cleared first.

---

## v0.1.20 — November 14, 2026

**Fixed ad blocking (for real this time).** Twitch changed how they serve ads
on their backend. The previous fix didn't fully cover it — this one does.
Ad blocking should now work reliably again.

---

## v0.1.19 — November 12, 2026

**Fixed ad blocking.** Ads were getting through even with the proxy on. Fixed
the issue — ads should be blocked again.

---

## v0.1.18 — November 8, 2026

**Auto-claim bonus channel points.** When you watch a stream long enough, a
bonus points chest appears in chat. Now the mod claims it for you automatically
— no tapping needed. Turn it on in Settings → Chat → **Auto-Claim Bonus
Points**. It's off by default.

**Works with Twitch 31.9.** Verified that all features still work on the latest
Twitch update.

**Fixed:** setting your launch screen to "Following" made streams unclickable
until you switched tabs and came back. It also showed the wrong theme (dark
mode) until you moved away. Both are fixed.

---

## v0.1.17 — November 1, 2026

**Fixed:** with ad-blocking on, the Live page could show a big empty gap under the
first channel until you scrolled. It was a blocked ad leaving its space behind.
v0.1.16 said this was fixed, but it wasn't.

**Fixed:** the TwitchMods wrench icon could appear on top of other icons in
Twitch's menus, like the Settings gear, and the TwitchMods name didn't line up
with the rows around it. It also now always shows the arrow on the right.

---

## v0.1.16 — October 31, 2026

**Wide emotes aren't squished anymore.** Twitch fits every chat emote into the
same square box, so wide 7TV, BetterTTV and FrankerFaceZ emotes used to get
squeezed. Now they keep their real shape. They're a bit smaller, but not
distorted, and animated ones still move. Prefer the old look? Turn off
**Keep Wide Emote Shape** in Settings → Emotes. It's on by default.

**New Declutter section in Settings.** All the "hide" options now live in one
place: **Go Ad-Free**, **Twitch Stories**, **From Channels You Follow**, the
**7TV Bar**, and a new one, the **"+" (Create) button** in the bottom tab bar.
Your existing choices carry over.

**Clear up the stream screen.** More options in Declutter: **Hide
Leaderboard** removes the top gifters and cheerers strip under the video, **Hide
Subscribe Buttons** removes Subscribe and Gift a Sub, and **Hide Bits Button**
removes the cheering button from the chat box. **Hide Extensions Button** removes
the button for extensions like viewer maps. **Hide Channel Bar** removes the bar
under the video and gives that space to chat. Tap the video to see the channel
info and buttons again. All are off by default.

**Fixed:** with **Hide "Go Ad-Free" Button** on, Twitch could crash when switching
tabs, such as coming back to your profile page.

**Fixed:** with an ad-block proxy on, the first channel on the Live page could get
stuck loading and never play.

**Fixed:** with **Hide "Go Ad-Free" Button** on, Stream Manager and Analytics
disappeared from your profile page. Now only the button goes, with no gap left
behind.

**Fixed:** 3rd-party emotes showing up late or not at all in fast chats after
wide emotes were reshaped.

---

## v0.1.15 — October 24, 2026

**See what moderators delete.** Turn on **Keep Deleted Messages** in
Settings → Emotes. When a moderator deletes a message, or times out or bans
someone, their messages stay in chat instead of disappearing, and a short note
like "🛡 ronni was timed out for 10m" shows up so you know what happened. Want
the notes to stand out? Turn on **Highlight Notes**, which appears right under
it, to give them a highlighted background. Both are off by default. It only
works for things that happen while you're in chat.

**Hide the "From channels you follow" bar.** Turn on **Hide "From Channels
You Follow"** in Settings → Home to remove the row of clips and recaps above the
live channels on the Live page.

**The "Go Ad-Free" button on the Following tab is hidden again.** Twitch 31.7
rebuilt that tab, so the old way of hiding it stopped working.

---

## v0.1.14 — October 24, 2026

**Works with Twitch 31.7.** This is a big Twitch update: parts of the app are
now built differently under the hood. Ad-blocking, 3rd-party emotes, the
Following tab's ad cleanup, **Keep Live Feed Playing**, **Hide Twitch Stories**
and your **default launch screen** have all been updated to keep working with it.
Also fixed: the app crashing when you scrolled down to TwitchMods in Settings.

**You can now send 7TV, BetterTTV and FrankerFaceZ emotes, not just see them.**
When you tap into chat to type, a **7TV** bar appears just above the keyboard
(on older versions of Twitch's chat it's a 7TV button next to Twitch's own emote
button instead). Tap it to see all the emotes for the channel you're watching,
plus the global ones. Animated emotes move in the picker, just like in chat.
Search by name, tap one, and it's typed into your message. Your most recent
picks show up at the top. Anyone in chat who uses 7TV, BTTV or FFZ (or this mod)
sees the emote.

You can also **press and hold Twitch's own emote button** to open the same
picker. If you'd rather not have the bar, turn on **Hide 7TV Bar** in
Settings → Emotes. Press-and-hold keeps working. Turning off
**3rd-Party Emotes** removes both.

**Get updates automatically in AltStore, SideStore or Feather.** Add this
source and the app will tell you when a new TwitchMods version is out, even
when only the mod changed and the Twitch version stayed the same:
`https://raw.githubusercontent.com/gunnerkidBT/TwitchAdBlock/master/apps.json`

(Heads up: your *own* message still shows the emote as its name on your screen.
Twitch draws your messages itself, so the mod can't swap in the picture there.
Everyone else sees the picture.)

---

## v0.1.13 — August 13, 2026

**Casting and AirPlay to a TV now work with ad-blocking on.** Before, having the
ad-block proxy turned on could make casting to a Chromecast crash after a few
seconds, or make AirPlay to an Apple TV show "offline." Now the mod
automatically steps aside while you're actually casting or AirPlaying, so the
stream plays on the TV normally — and your phone goes right back to blocking ads
the moment you stop. (The stream playing *on the TV* still shows ads — that part
can't be blocked, since the TV fetches the video itself — but your phone stays
ad-free.)

---

## August 11, 2026 — Works with Twitch 30.7

Updated to run on the latest Twitch app (**30.7**). No feature changes — just
making sure everything keeps working after Twitch's update. (Same v0.1.12
features as below.)

---

## July 7, 2026 — Works with Twitch 30.2

Updated to run on the latest Twitch app (**30.2**). No feature changes — just
making sure everything keeps working after Twitch's update. (Same v0.1.12
features as below.)

---

## v0.1.12 — June 25, 2026

**The Live tab keeps playing now.** It used to stop the stream after a while
and force you to tap *Watch* or *Follow* to keep going. That's gone — live
streams just keep playing. (On by default. Toggle: Home & Playback → "Keep
Live Feed Playing".)

**Hid the "Go Ad-Free" button.** The Turbo upsell banner that shows up on the
Following tab is now hidden. (On by default. Toggle: Ad Blocking → Hide
"Go Ad-Free" Button.)

**Blocks a few more ads.** Added blocking for streamer-read sponsor ad spots,
and improved the behind-the-scenes detection so new kinds of ads are easier
to catch in the future.

**New "Reload Emotes" button.** If a streamer adds new 7TV/BTTV/FFZ emotes
while you're watching, you can now refresh them without restarting the app.
(Settings → Emotes → Reload Emotes.)

**Back up and restore your settings.** You can now export all your settings
(toggles + proxy list) to a file and import it back later — handy when you
have to reinstall. Export saves a dated file like
`TwitchMods-Settings-2026-06-25.json`; import lets you pick that file.
(Settings → Tools.)

**New Diagnostics screen.** Shows a quick green/red checklist of whether the
mod's features still work on your version of Twitch — useful for spotting
when a Twitch update breaks something. (Settings → Tools → Diagnostics.)

**Settings are easier to read.** Each option now has a short description right
underneath it, and everything is grouped under clear headings (Ad Blocking,
Proxy, Emotes, Home & Playback, Tools).

---

## June 12, 2026 — Works with the latest Twitch app

Updated to keep working with newer versions of the Twitch app (29.8, and now
29.9). No feature changes — just making sure everything keeps running after
Twitch's own updates.

---

## May 18, 2026

**Animated emotes actually move now.** 7TV / BTTV / FrankerFaceZ animated
emotes used to show as a frozen single frame — now they animate in chat.

**Fixed emotes being off for some people.** On certain installs the 3rd-party
emotes switch was stuck off even though it should be on by default. Fixed, and
it now turns itself on once so it sticks.

---

## May 17, 2026

**Use more than one proxy.** You can now add a list of proxies with up/down
buttons to set the order, instead of just one. If the first is down, it falls
back to the next. Swipe to delete.

**Ad blocking now works on recorded videos (VODs) too,** not just live streams.

---

## May 16, 2026

**Big proxy upgrade.** Ad-blocking proxies now work with a lot more proxy
services — including paid ones that need a username/password, and ones that
need a different connection method. Set it up once and it just works.

**Subscribers/Turbo users are left alone.** If you already pay for an ad-free
experience, the mod skips the proxy entirely (no point, and it keeps your
account info private).

**Pick which screen Twitch opens to.** New "Launch Screen" setting lets you
start on Following, Live, Clips, Browse, Activity, or your Profile instead of
Twitch's default.

**Hide the Stories bar** at the top of the Home tab, if you don't use it.

**Proxy status indicator.** Settings now shows whether your proxy is Online,
Offline, or still checking.

**Blocks more banners** — the "buy Bits" prompt and brand/sponsor offer
banners (like fast-food promos) in the feed.

**Renamed to "TwitchMods"** in the menus and settings.

**Ad-block proxy is on by default** for new installs.

---

## May 15, 2026

**Third-party emotes added!** 7TV, BetterTTV, and FrankerFaceZ emotes now show
up inline in chat right next to normal Twitch emotes. Channel emotes load
automatically when you open a stream. There's an on/off switch in settings.

*Heads up:* your own messages won't show these emotes on your screen (Twitch
handles your own messages differently), but everyone else watching sees them
fine.

---

## May 7, 2026

**Lots of fixes to get ad blocking working on the current Twitch app** and to
stop the settings screen from crashing. Also added support for proxies that
need a username and password, and immediate blocking of known ad-serving
sites.
