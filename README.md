# AirSync

Play Spotify — or any app — on your **HomePod (or any AirPlay speaker) and your Mac's speakers at the same time, in sync**. Apple Music can do this; Spotify, browsers and everything else can't.

A tiny menu-bar app, ~1000 lines of Swift, no drivers, no BlackHole, no root. A free, open-source alternative to [Airfoil](https://rogueamoeba.com/airfoil/mac/) for the most common case: **your Mac + one AirPlay speaker**.

<img src="docs/menu.png" width="280" alt="AirSync menu">

**AirSync vs. Airfoil.** AirSync adds acoustic auto-calibration (sub-millisecond) and costs nothing. Airfoil is far more capable: several AirPlay speakers at once, Chromecast, Bluetooth and other computers as receivers, and it doesn't need the HomePod to be the system output. If you need any of that, buy Airfoil.

## How it works

1. Your Mac's sound output is the AirPlay speaker, so Spotify plays there as usual.
2. AirSync taps the chosen apps (Spotify by default) with a [Core Audio process tap](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps) (macOS 14.2+), delays it by the AirPlay latency (~2 s) and plays it on the Mac speakers.
3. Optional: every app you did *not* choose (browser, notifications…) is muted on the AirPlay speaker and played on the Mac instead (delayed like AirPlay, so video stays lip-synced), so only the music goes to the HomePod.

Choose apps under **Advanced → Play on HomePod and Mac**: tick apps from the list (apps currently making sound are marked with a speaker), or tick **All apps**. Helper processes are attributed to their app (Chrome Helper → Google Chrome).

### Auto-calibration (closed loop)

AirPlay latency depends on your network and speaker. Press **Auto-calibrate** while Spotify plays:

- a helper process plays a train of six 40 ms near-ultrasonic chirps (16 → 19.5 kHz) on the AirPlay speaker, exactly like Spotify does;
- AirSync taps that process the same way it taps Spotify and plays it on the Mac through a separate delay line set 500 ms *shorter*, so the Mac copy always arrives first (the music itself is untouched);
- the microphone hears every chirp twice; the gap between the two arrivals is measured per chirp with sub-sample precision;
- `delay = probe delay + gap`. No timestamps are involved and the microphone's latency cancels out.

Five trains are measured. On the author's MacBook Pro + HomePod a single train is repeatable to ±0.1 ms.

### What we learned about AirPlay timing

- **AirPlay jumps by one packet.** The HomePod's offset sits in one of two slots ~7.9 ms apart (an AirPlay packet is 352 frames = 7.98 ms at 44.1 kHz) and can switch between them. When calibration sees both, it aims for the middle, so the error stays within ±4 ms.
- **Re-tapping loses timing.** Audio already inside the delay line shifts by 0.4–0.5 s when the Core Audio taps are recreated. AirSync therefore avoids rebuilding while playing: on macOS 26 Spotify is tapped by bundle ID (new Spotify processes join automatically); on macOS 14–15 a rebuild restarts the delay line, so the Mac copy pauses ~2 s but comes back exact.
- **Apps compensate for the reported AirPlay latency** (2.0 s). Video players hold the picture back by that much, so "other apps on Mac only" delays them by the same amount (optional) to keep lip sync.

## Install

Requires **macOS 14.2+** and Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/bymaer/airsync && cd airsync
./build.sh                       # or ARCHS="arm64 x86_64" ./build.sh
open AirSync.app
```

Or download `AirSync.zip` from [Releases](../../releases). The app is ad-hoc signed, not notarized, so after unzipping run:

```bash
xattr -dr com.apple.quarantine AirSync.app
```

On first start macOS asks for **System Audio Recording** permission (to tap Spotify) and, on first calibration, **Microphone**.

## Use

1. Control Center → Sound → pick your HomePod.
2. Start Spotify, then AirSync (speaker icon in the menu bar).
3. Press **Auto-calibrate**, or nudge the delay with the ±5 / ±50 ms buttons until the echo is gone.

The menu is deliberately small: status, Mac and HomePod volume and a **Sync** button. Under **Advanced**: exact delay (1 ms steps), "Other apps play on Mac only", "Keep video in sync", output device, **Open at login** and **Show in menu bar** (hide the icon; open AirSync again from Spotlight to bring it back).

For "Open at login", keep the app in `/Applications`:

```bash
ditto AirSync.app /Applications/AirSync.app && open /Applications/AirSync.app
```

## Privacy

- **No network code.** AirSync never connects to the internet; audio never leaves your Mac.
- **System Audio Recording** (asked on first launch) is how macOS lets an app take the sound of other apps. AirSync only passes it to your Mac speakers; nothing is saved.
- **Microphone** is requested only the first time you press **Sync**, and used only for those few seconds of calibration. If you set the delay by hand, AirSync never touches the microphone.
- The code is ~1000 lines — read it.

## Limitations

- macOS only creates the AirPlay device while it is the system output, so the HomePod must be selected there.
- AirPlay latency can change after network changes — recalibrate if you hear an echo.
- After 30 s without Spotify output AirSync releases the audio device so the Mac can sleep; it comes back when Spotify plays.
- Safari and other WebKit apps play through a shared system process (`com.apple.WebKit.GPU`) that can't be attributed to one app — use **All apps** for them. The same goes for command-line tools without an app bundle.

## Debugging

```bash
open AirSync.app --stderr /tmp/airsync.log --args --log --calibrate   # one calibration, logged
open AirSync.app --stderr /tmp/airsync.log --args --log --monitor 30  # measure every 30 s, don't apply
tail -f /tmp/airsync.log
```

Please include this log when filing an issue, with your Mac model, macOS version and speaker.

## License

MIT
