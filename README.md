# AirSync

Play Spotify — or any app — on your **HomePod (or any AirPlay speaker) and your Mac at the same time, in sync**. Apple Music can do this; Spotify, browsers and everything else can't.

A small menu-bar app in Swift: no drivers, no BlackHole, no root. A free, open-source alternative to [Airfoil](https://rogueamoeba.com/airfoil/mac/) for the most common case: **your Mac + one AirPlay speaker**. If you need several speakers, Chromecast or other computers as receivers, buy Airfoil.

> **0.4 is a test version.** Direct AirPlay is new and has [known issues](#known-issues), including a possible freeze. The previous stable version is [release 0.2](https://github.com/bymaer/airsync/releases/tag/v0.2.0).

## Two modes

Choose one in **Settings → Engine**.

| | Direct AirPlay (default) | System AirPlay (0.3) |
|---|---|---|
| macOS sound output | headphones or Mac speakers | the AirPlay speaker |
| AirSync plays sound on | the AirPlay speaker and the Mac | the Mac (macOS feeds the speaker) |
| Bass Boost, 16/24-bit input | yes, AirPlay copy only | no |
| macOS volume control changes | the Mac | the AirPlay speaker |

The two outputs always have separate volumes. Use the sliders in the AirSync menu to balance them.

### Direct AirPlay

1. Keep the system output on headphones or Mac speakers.
2. Turn AirSync on, press the AirPlay button and pick your speaker. Wait for its check mark.
3. Set the speaker's volume **low** in the same AirPlay menu: with Bass Boost off, AirSync sends the sound at full level.
4. Set Spotify to **Mac + AirPlay** and press **Send**. **Stop** disconnects and gives the sound back to macOS.

A separate speaker slider appears in the menu when macOS exposes one. Reconnect after the Mac sleeps.

#### Reading the status

- **Starting…** macOS may ask for System Audio Recording again after an update. **Cancel** discards the pending connection. A system prompt may still need a response. For Mac + AirPlay, the original output is muted when the tap is being read. AirPlay-only sources stay muted locally for the lifetime of the tap.
- **Receiving audio** means the player has received nonzero samples. The peak and status use the same interval. Confirm the speaker check mark in the AirPlay picker.
- **Waiting for audio** is normal during a pause. **Checking input…** means a selected app has an active audio output but is delivering silence.
- **No signal** while music is playing? Use **Retry** to reattach the capture without replacing the AirPlay player. The Mac delay line needs to refill. **Stop** returns sound to macOS.
- **Buffering…** or **Recovering…** means the player is starting or catching up. Wait for the queue to settle before adjusting the delay.

### System AirPlay

1. Control Center → Sound → pick your AirPlay speaker.
2. Turn AirSync on, start Spotify and press **Sync**.

AirSync taps the chosen apps with a [Core Audio process tap](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps), delays them by the AirPlay latency (~2 s) and plays them on the Mac.

## Features

- **Routing per app:** Mac + AirPlay, Mac only or AirPlay only, plus a rule for all other apps.
- **Bass Boost** (Direct): up to +6 dB below about 120 Hz, with a peak limiter. Click the dB value to reset.
- **Player input** (Direct): 16-bit or 24-bit PCM. AirPlay may convert it afterwards.
- **Delay** (Direct): both outputs play about 4–5 seconds behind the app, so pausing or skipping a track is heard late. AirSync tracks the exact delay: it estimates the delay from the player queue, without a microphone. Fine-tune with ±250 ms or in Settings.
- **Speaker profiles** (Direct): a saved delay per local output and speaker name.
- **Open at login** and a hideable menu bar icon (open AirSync again to bring it back).

### Sync

**Sync** plays short 16–19.5 kHz chirps on both outputs, listens with the microphone and sets the delay from the measured gap, so the microphone's own latency cancels out. Take headphones off first and keep both outputs low. In Direct mode the music fades down by 24 dB and comes back afterwards. If the measurements disagree, the old delay stays.

### What we learned about AirPlay timing

These were measured in System AirPlay mode.

- **AirPlay jumps by one packet.** The HomePod's offset sits in one of two slots ~7.9 ms apart (an AirPlay packet is 352 frames = 7.98 ms at 44.1 kHz) and can switch between them. When calibration sees both, it aims for the middle, so the error stays within ±4 ms.
- **Re-tapping loses timing.** Audio already inside the delay line shifts by 0.4–0.5 s when the Core Audio taps are recreated, so AirSync avoids rebuilding while playing. On macOS 26 apps are tapped by bundle ID, and new processes join automatically.
- **Apps compensate for the reported AirPlay latency** (2.0 s). Video players hold the picture back by that much, so Mac-only apps can be delayed by the same amount to keep lip sync.

## Install

Requires **macOS 14.2+** and the Xcode Command Line Tools (`xcode-select --install`):

```bash
git clone https://github.com/bymaer/airsync && cd airsync
./build.sh                       # or ARCHS="arm64 x86_64" ./build.sh
open AirSync.app
```

Or download `AirSync.zip` from [Releases](../../releases). The app is ad-hoc signed, not notarized, so macOS blocks the first launch. Try to open it once, then go to **System Settings → Privacy & Security** and press **Open Anyway**. Or run this after unzipping:

```bash
xattr -dr com.apple.quarantine AirSync.app
```

Quit any older AirSync first: all versions share one bundle ID. macOS asks for **System Audio Recording** on first use and for the **Microphone** on the first Sync. If there is no sound after you allow it, quit and reopen AirSync.

## Privacy

- **No accounts, analytics or servers.** Audio is never saved to disk.
- **Direct AirPlay sends the chosen apps' sound to the speaker you pick**, using Apple's player.
- **The microphone** is used only for Sync.

## Known issues

- **Direct AirPlay can freeze the app.** Seen once in 0.4.12 on an Intel Mac with macOS 26.7.4, about 15 minutes after launch: the main thread was blocked inside Apple's media player. Not fixed yet. Force-quit AirSync (⌥⌘Esc) to recover. The separate freeze after pressing Send, while macOS asks for permission, is fixed in 0.4.16.
- Direct capture starts and stops on a serial background queue. This addresses the permission wait in AudioDeviceStart. Other delays inside macOS media frameworks are still possible. The legacy System AirPlay engine starts capture synchronously.
- In Direct mode with one Mac + AirPlay source and all other apps local, a running source can stop delivering audio after a Core Audio overload. After previously receiving audio, AirSync tries reattaching the capture once after six seconds of digital silence while the source still reports active output. This can briefly restore normal Mac playback while the delay refills. A paused app that keeps its audio device running can also meet this condition. Recovery rearms only after sound returns and is limited to once per minute for the same capture session.
- **Direct AirPlay can go silent for a few seconds.** macOS sometimes halts the player that feeds the speaker. AirSync requests read-ahead beyond the 4.3-second queue target and spaces out retries even when macOS reports a stall late. It allows up to four stall restarts in two minutes before disconnecting.
- AirSync cannot confirm that the speaker is really playing. Check it in the AirPlay menu.
- The delay can change with the network. Press Sync again if you hear an echo.
- Safari and other WebKit apps play through a shared system process and cannot be routed separately. Use "Play all apps on both".

## Development

```bash
./test.sh                  # routing, calibration, PCM and muted playback; no speaker needed
CYCLES=50 bash bench.sh    # repeated muted sessions: CPU, memory, leaks
open AirSync.app --stderr /tmp/airsync.log --args --log
```

The playback checks are timing-sensitive. Run them on an idle Mac. The tests simulate delayed capture startup, cancellation, failure, silence, recovery and redundant routing preferences. They do not request audio capture access or connect to a physical speaker.

Please attach the log to issues, with your Mac model, macOS version and speaker.

## License

MIT
