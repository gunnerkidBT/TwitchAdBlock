# TwitchMods

**Formerly TwitchAdBlock.** Same mod, new name. This page and the update links
keep the old address so existing installs go on getting updates.

> **This isn't my original project.** It's an unofficial fork of TwitchAdBlock,
> created by [level3tjg](https://github.com/level3tjg/TwitchAdBlock) — all credit
> for the original idea and work goes to them. This fork keeps it working on newer
> versions of Twitch and iOS, and adds a few extra options. Please **don't**
> report issues with this fork to the original author.
>
> The changes here were made with the help of Claude (Anthropic AI); I'm not an
> iOS developer.

In the app, open it from the **TwitchMods** row in your account menu. Settings are split into pages (Ad Blocking, Chat, Playback,
Past Broadcasts, Declutter and General), and every feature below has its own
on/off switch.

---

## What it does

A modified Twitch iOS app that blocks ads and adds some handy extras.

### Blocks ads
- No pre-roll ads on **live streams** or **VODs** (routed through ad-free-country proxies).
- No ad banners, Bits prompts, sponsor spots or **"Go Ad-Free"** buttons.
- Built-in servers that pick themselves and update without an app update. Choose a country or add your own.
- **Block Tracking** stops Twitch's usage tracking, crash reports and ad measurement.
- Skips the proxy if you have Turbo or a sub, or on channels you pick.

### Chat emotes
- **7TV**, **BetterTTV** and **FrankerFaceZ** emotes, animated, global and per channel.
- Loads almost instantly, even in busy chats.
- **Wide emotes** at full size, without overlapping text.
- **Send them** by name, from Twitch's emote picker, or from the searchable **7TV** bar.
- Works in **VOD chat replay** too.
- Tap an emote for its **info card** (name, source, creator).

### Chat
- **Emote Size** and **Chat Text Size**.
- **Keep Deleted Messages** shows what moderators removed.
- **Auto-Claim Bonus Points.**

### Make the app yours
- **Default Quality**, with a separate setting for cellular.
- **Pick your launch screen** (Following, Live, Clips, Browse and more).
- **Declutter**: hide Stories, the leaderboard, chat buttons, the channel bar, the Create tab and banners above chat.
- **Keep Live Feed Playing**: no more "tap Watch or Follow" interruptions.
- **Open Twitch links in TwitchMods** from Safari (Settings → Apps → Safari → Extensions; not in the no-plugins IPA).
- **Stream Rewind** *(experimental)*: rewind live streams in the player.
- **Past broadcasts** *(experimental)*: **Unmute VODs**, **Watch Sub-Only VODs** and **Recover VODs** (unlisted and deleted ones still on Twitch's servers).
- **Back up & restore** your settings.

For a plain-language list of everything that's changed, see
[CHANGELOG.md](CHANGELOG.md).

---

## Get it

### Add the source (get update notifications)

Add this source in **AltStore**, **SideStore** or **Feather** to install
TwitchMods and be told when a new version comes out:

```
https://raw.githubusercontent.com/gunnerkidBT/TwitchAdBlock/master/apps.json
```

- **AltStore / SideStore:** Sources tab → **+** → paste the link → install
  **TwitchMods** from the source.
- **Feather:** Sources → **+** → paste the link.

The source installs the full app. If you're on a free Apple ID and run out of
App IDs, AltStore offers to remove the app extensions for you. You can also use
the `-no-plugins` IPA from Releases instead.

### Or download the IPA

Grab it from the [Releases](https://github.com/gunnerkidBT/TwitchAdBlock/releases)
page and install it with AltStore / SideStore (drag in the IPA) or TrollStore
(tap **+**, pick the IPA).

### Jailbroken?

Each release also has a `.deb`: `iphoneos-arm` for rootful jailbreaks
(unc0ver, checkra1n) and `iphoneos-arm64` for rootless ones (Dopamine,
palera1n). Install it with your package manager.

---

## Why this fork exists

The original stopped working on recent Twitch and iOS versions when sideloaded
(no jailbreak). This fork fixes that, keeps it up to date with new Twitch
releases, and adds the extras above.

---

## Building it yourself

You only need this if you want to compile from source. Otherwise grab a
prebuilt IPA from the [Releases](https://github.com/gunnerkidBT/TwitchAdBlock/releases)
page and jump to **Install**.

**You'll need**

- Linux, macOS, or Windows with WSL (Ubuntu)
- [Theos](https://theos.dev/docs/installation) (the installer below sets it up at `~/theos`)
- Python 3
- A **decrypted** Twitch IPA (the App Store version is encrypted and can't be
  patched)

**Steps**

1. Install Theos (first time only):

   ```bash
   bash -c "$(curl -fsSL https://raw.githubusercontent.com/theos/theos/master/bin/install-theos)"
   ```

2. Get the code and build:

   ```bash
   git clone --recursive https://github.com/gunnerkidBT/TwitchAdBlock.git
   cd TwitchAdBlock
   ./build.sh /path/to/Twitch-decrypted.ipa
   ```

   That builds the tweak and the Safari extension and patches them into your
   IPA. The result is `TwitchMods-<version>.ipa` in the repo folder.

   Add `--no-plugins` for a build without app extensions. It needs fewer App
   IDs, which helps on a free Apple ID.

**Jailbreak packages**

```bash
./build.sh --debs
```

This puts rootful (`iphoneos-arm`) and rootless (`iphoneos-arm64`) debs in
`packages/`. On WSL the script builds from a copy in your Linux home folder,
because `dpkg-deb` rejects files on the Windows drive.

**Publishing a release (maintainer)**

1. Bump `Version:` in `control` and `PACKAGE_VERSION` in the `Makefile`, and
   add a `## vX.Y.Z` section to CHANGELOG.md.
2. Build both IPAs and the debs:

   ```bash
   ./build.sh Twitch-decrypted.ipa
   ./build.sh Twitch-decrypted.ipa --no-plugins
   ./build.sh --debs
   ```

   The IPAs get the mod version as their build number, so AltStore sees an
   update even when only the mod changed. Rename them to
   `TwitchMods-<version>-Twitch-<Twitch version>[-no-plugins].ipa`, and the debs
   to `TwitchMods-<version>-Twitch-<Twitch version>-iphoneos-<arm|arm64>.deb`.
3. Upload the IPAs and debs to a GitHub release tagged like `v32.3-0.1.31`.
4. Add the release to the source and commit `apps.json`:

   ```bash
   python3 tools/make_source.py TwitchMods-0.1.31-Twitch-32.3.ipa --tag v32.3-0.1.31 --heading "v0.1.31"
   ```

   The "What's New" text comes from the matching `## v0.1.31` section of
   CHANGELOG.md. For a Twitch-only rebuild, pass e.g. `--heading "Twitch 32.4"`.
   Every version in `apps.json` needs a unique build number, or AltStore
   rejects the whole source.

**Changing the default servers (maintainer)**

Apps download `proxies.json` from this repo at launch, so servers can be
added, removed or swapped without a new release:

1. Edit `proxies.local.txt` (not committed), one server per line:
   `Name | user:pass@host:port`, adding `| backup` for servers that should
   only be used when the others are down.
2. Run `python tools/make_proxies.py` (needs `pip install cryptography`). It
   writes `proxies.json` and `Secrets.h` (the list built into the app). `--show` prints what's in `proxies.json`, and
   `--builtin` sends apps back to their built-in list.
3. Commit and push `proxies.json`. Apps pick it up next time they open, or
   when they come back after a few hours. Rebuild at release time so the
   built-in list matches.

`proxies.key` (created on first run), `Secrets.h` and `proxies.local.txt`
are never committed. Keep `proxies.key`: released apps can only read lists
made with it. Building without `Secrets.h` works, but the app then has no
default servers (Custom Proxy only).

If the file is missing or invalid, apps keep the last list they had, or the
built-in one.

**Install**

| Method | Steps |
|--------|-------|
| **TrollStore** | Open TrollStore → tap `+` → pick the patched IPA |
| **AltStore / SideStore** | Drag the patched IPA into the app to install and sign |

---

## Community

Join the Telegram group for updates, help, and discussion:
**https://t.me/+gj-e1h1I6d1lYjhh**

---

## Credits & license

- Original project by [level3tjg](https://github.com/level3tjg) —
  <https://github.com/level3tjg/TwitchAdBlock>
- The past-broadcast features build on ideas from two other open-source
  projects. Thanks to both:
  - [TwitchNoSub](https://github.com/besuper/TwitchNoSub) by besuper
    (Apache-2.0) — the approach behind Watch Sub-Only VODs.
  - [TwitchUnblock](https://github.com/MXFia19/TwitchUnblock) by MXFia19
    (MIT) — the approach behind Recover VODs, including its list of video
    servers, and part of how muted sections are handled.
- Released under the MIT license, same as the original. See [LICENSE](LICENSE).
  Third-party notices: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
