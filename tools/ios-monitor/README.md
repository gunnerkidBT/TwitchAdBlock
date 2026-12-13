# iOS live log + screen viewer

Lets Claude watch TwitchMods on a real iPhone during a test session: the live
`[TWAB...]` log, screenshots, and a simulated slow connection. USB only.

## One-time setup (Windows)

1. `pip install --user pymobiledevice3` (Windows Python; no WSL or usbipd).
   Apple's device driver must be present (Apple Devices or iTunes).
2. Plug in the phone, unlock it, tap **Trust**.
3. Screenshots and slow-network need **Developer Mode** on the phone
   (Settings → Privacy & Security). The developer image mounts itself the
   first time.

## Use (Git Bash)

```
./ios-log.sh &                # [TWAB lines -> logs/latest.txt
./ios-screenshot-once.sh      # one frame -> screenshots/latest.png
./ios-screenshot-loop.sh &    # refresh it every 2 s
./ios-slow-net.sh &           # 2 Mbps until stopped (./ios-slow-net.sh off to clear)
```

Installing the app disconnects the phone: the log stream and slow-network
both stop and need starting again.

`logs/` and `screenshots/` are test output, not part of the tweak.
