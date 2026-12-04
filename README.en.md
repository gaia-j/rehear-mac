<p align="center">
  <img src="docs/brand/rehear-app-icon-256.png" width="128" height="128" alt="rehear. app icon">
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/rehear-logo-horizontal-off-white.svg">
    <img src="docs/brand/rehear-logo-horizontal-preto.svg" width="280" alt="rehear.">
  </picture>
</p>

<p align="center"><strong>Hear what just happened.</strong></p>

<p align="center">
  <a href="README.md">Português</a> · English
</p>

---

Sound doesn't wait. A key sentence in a call, an idea you said out loud, a few bars of
music on a stream, a glitch that only shows up once in a while: by the time you think "I
should have recorded that," it's gone.

**rehear.** gives your Mac a short-term memory for sound. It sits quietly in the menu bar,
keeping the last few minutes of system audio and microphone. When something is worth
keeping, a click or a shortcut saves what just happened: the last 30 seconds, 1 minute,
5 minutes, or the whole buffer. Anything you don't save simply expires.

- **After the fact:** you decide what to keep after you've heard it, with no "record" button to press beforehand.
- **Two sources, in sync:** system audio and microphone are kept on separate tracks, aligned to the same clock. Export them mixed or separate, as M4A or WAV.
- **Unobtrusive:** menu bar only, no Dock icon, with low CPU, memory and energy use so it can stay open all day.
- **Private:** everything stays on your Mac. No network, no account, no telemetry.
- **Native:** Swift 6, SwiftUI and Apple frameworks:
  - **Core Audio Process Taps** for system audio, with no virtual driver;
  - **AVAudioEngine** for the microphone.

  No third-party dependencies. It never captures video or screen images.

## Contents

- [Requirements](#requirements)
- [Building](#building)
- [Installing](#installing)
- [Code signing and stable permissions](#code-signing-and-stable-permissions)
- [Permissions](#permissions)
- [Usage](#usage)
- [Architecture](#architecture)
- [Tests](#tests)
- [Project layout](#project-layout)
- [Known limitations](#known-limitations)

## Requirements

| | |
|---|---|
| Hardware | Apple Silicon Mac (the project builds for `arm64` only) |
| OS | macOS 14.2 or later (the first release with the Process Tap API) |
| Tools | Xcode 16 or later (verified with Xcode 27.2 / Swift 6.4, macOS 27.2 SDK) |

## Building

### In Xcode

1. Open `AudioReplay.xcodeproj`.
2. Under *Signing & Capabilities*, pick your **Team** (see [Code signing](#code-signing-and-stable-permissions)).
3. Select the **AudioReplay** scheme and press ⌘R to run or ⌘U to test.

### From the command line

If `xcode-select` points at the Command Line Tools, set `DEVELOPER_DIR` or run
`sudo xcode-select -s /Applications/Xcode.app` once.

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
```

```bash
xcodebuild -project AudioReplay.xcodeproj -scheme AudioReplay -configuration Release -derivedDataPath build/DerivedData build
```

```bash
xcodebuild -project AudioReplay.xcodeproj -scheme AudioReplay -derivedDataPath build/DerivedData test
```

The app is written to `build/DerivedData/Build/Products/Release/Rehear.app`.

## Installing

1. Build the **Release** configuration (command above).
2. Copy the app to `/Applications`:

   ```bash
   cp -R build/DerivedData/Build/Products/Release/Rehear.app /Applications/
   ```

3. Open it from `/Applications`. The rehear. symbol (a sound wave inside a return arrow) appears in the menu bar.
4. To start it at login, turn on **Settings › General › Open at login**. This uses `SMAppService.mainApp`. If macOS asks for approval, use the "Approve in Login Items…" button.

The login item points at the app where it currently lives. Install it in `/Applications`
before turning the option on.

## Code signing and stable permissions

The project ships with *ad hoc* signing (`CODE_SIGN_IDENTITY = "-"`), so it builds on any
machine without a developer account. The app runs that way, with Hardened Runtime and the
`com.apple.security.device.audio-input` entitlement.

TCC (the macOS privacy system) ties permissions to the code signature. With ad hoc
signing, **every new build may ask for permissions again**. For everyday use:

- pick your *Team* (a free Apple ID works) under *Signing & Capabilities*, or
- pass `DEVELOPMENT_TEAM=YOUR_TEAM_ID CODE_SIGN_IDENTITY="Apple Development"` to `xcodebuild`.

If permissions get into an odd state during development, this resets every permission
for **this app only** (the given bundle id):

```bash
tccutil reset All com.audioreplay.AudioReplay
```

To distribute the app to other people, sign it with a *Developer ID* certificate and
notarize it. The default bundle id is `com.audioreplay.AudioReplay`; you can change it in
the project.

## Permissions

| Permission | When it is requested | Where to change it later |
|---|---|---|
| **System audio recording** (`NSAudioCaptureUsageDescription`) | The first time tap capture starts | System Settings › Privacy & Security › Screen & System Audio Recording › *System Audio Recording Only* |
| **Microphone** (`NSMicrophoneUsageDescription`) | The first time the microphone is captured (`AVCaptureDevice.requestAccess`) | System Settings › Privacy & Security › Microphone |
| **Login items** | When you turn on "Open at login" | System Settings › General › Login Items |

Notes:

- There is no public API to *check* the system audio permission. When it is denied, the tap still runs but delivers silence. rehear. watches the signal level: after 2 minutes of total silence while capturing, the menu shows a warning with a shortcut to System Settings.
- The microphone permission is re-checked whenever the menu or Settings open and when the Mac wakes. If it is revoked, microphone capture stops and the menu shows "No permission".
- Global shortcuts use Carbon's `RegisterEventHotKey` and do **not** need the Accessibility or Input Monitoring permissions.
- While the microphone is captured continuously, macOS shows its orange microphone-in-use indicator the whole time. This is expected. Turn the microphone off in Settings › Audio if you only want system audio.

## Usage

Click the menu bar icon to see:

- whether capture is on and how much audio is in the buffer (also shown next to the icon, e.g. `4:32`);
- the state and level of each source (System and Microphone);
- the **30 s · 1 min · 5 min · All** buttons, which save that stretch of audio;
- the export format (M4A or WAV) and content: mixed, separate sources, or both.

Default global shortcuts (configurable in **Settings › Shortcuts**):

| Action | Shortcut |
|---|---|
| Save last 30 s | ⌃⌥⌘1 |
| Save last 1 min | ⌃⌥⌘2 |
| Save last 5 min | ⌃⌥⌘3 |
| Save the whole buffer | ⌃⌥⌘0 |
| Pause / resume | (unassigned) |

**Saving removes the saved audio from the buffer.** Only the last 3 seconds of the saved
clip are kept. That way the next save doesn't repeat what you already kept, but it also
doesn't start on a hard cut: it picks up with a 3 s overlap.

Recordings are saved to `~/Music/rehear` (configurable), with names such as
`rehear 2026-12-04 11-23-45 - Mix.m4a`, `... - Sistema.m4a` and `... - Microfone.m4a`.

> The app's interface is currently in Brazilian Portuguese. That includes the file-name suffixes "Sistema" (system) and "Microfone" (microphone).

### Settings

- **Buffer length**: 30 s to 60 min.
- **Storage**:
  - *Automatic* (default): RAM for buffers up to 10 min, disk above that.
  - *RAM*.
  - *Disk*: temporary files in `~/Library/Caches/com.audioreplay.AudioReplay/Sessions/`.
  - Approximate usage: about 2.1 MB per minute (192 + 96 kbps).
- **Microphone**: which input device to use ("System default" follows the macOS default).
- **Volume** of each source (0–200%), applied at export time, so you can adjust it after recording.
- **Export**:
  - M4A: AAC 48 kHz, 192 kbps stereo for Mix/System and 96 kbps mono for the microphone.
  - WAV: 24-bit PCM, 48 kHz.

## Architecture

```
 HAL IO thread (real time)            AVAudioEngine tap thread
 Process Tap → private aggregate       inputNode.installTap
          │ memcpy only                        │ memcpy only
          ▼                                    ▼
   ARRing (C, lock-free SPSC)          ARRing (C, lock-free SPSC)
          │  mach host timestamps              │  mach host timestamps
          ▼  ("pipeline.system" queue)         ▼  ("pipeline.mic" queue)
   ┌───────────────────────────────────────────────────────────┐
   │ 1 s timer (with leeway) → drain the ring                  │
   │ → resample to 48 kHz (AVAudioConverter)                   │
   │ → drift correction (duplicate/drop 1 sample, fill gaps    │
   │   with silence, start a new run on large jumps)           │
   │ → continuous AAC (192k stereo / 96k mono)                 │
   │ → segments of 469 packets ≈ 10 s → expiry                 │
   └───────────────────────────────────────────────────────────┘
          │ immutable segments (RAM, or a file on the "writer" queue)
          ▼
   Export ("export" queue) — reads snapshots, never stops capture
   TimelineReader (decodes on demand, with pre-roll) → mix + limiter
   → AVAudioFile (M4A/WAV)
```

- **Nothing blocks the audio threads.** The callbacks only copy samples into a lock-free C ring buffer (`ARRingBuffer.c`, C11 atomics). They never allocate memory, take a lock, touch the disk or encode. If the ring is full, the record is dropped and counted.
- **Independent, synchronized sources.** Each source has its own pipeline, encoder and segments. Within a *run* (continuous capture), sample `k` maps to `anchor + k/48000` on the monotonic `mach_absolute_time` clock, the same clock used by `AudioTimeStamp.mHostTime` and `AVAudioTime.hostTime`. At export time each source is placed by its anchor.
- **Drift correction.** The error "position expected from the timestamp − samples produced" is smoothed and corrected one sample per block once it exceeds 0.5 ms. Jumps above 50 ms become silence (or dropped overlap). Jumps above 5 s start a new run.
- **Seamless AAC.** The encoder runs continuously for the whole run, so segment boundaries add no priming silence. Codec latency is measured once with an impulse and compensated. Decoding from the middle of the buffer uses 3 packets of pre-roll.
- **Exporting never interrupts capture.** Segments are immutable. An export works on a snapshot, including the partial segment, on its own queue. If a segment expires during an export, its file is deleted only when the last reference goes away.
- **No clipping.** After gain and mixing, audio goes through a peak limiter (instant attack, 150 ms release, −1 dBFS ceiling) followed by a clamp.
- **System events:**
  - Default output device or tap format changes: the tap and aggregate device are rebuilt.
  - `AVAudioEngine` configuration changes, a microphone is unplugged or reconnected, or the default input changes: the microphone is restarted.
  - Sleep: capture stops before the Mac sleeps and resumes 1.5 s after it wakes. The buffer is kept.
- **Cleanup.** Every launch uses a new `Sessions/<uuid>` folder. Folders left by earlier sessions (crash, force quit) are deleted at startup, and the current one is deleted on quit.

### CPU, memory and energy

The app is designed to stay open all day:

- **Few wake-ups**:
  - Pipelines process in batches once per second, on a timer with 300 ms leeway.
  - The aggregate's IOProc asks for buffers of about 2048 frames. This is a per-client setting, so it does not affect other apps.
  - The microphone tap uses ~100 ms blocks.
- **Batch encoding**: one AAC `AVAudioConverter` per source, fed blocks of up to 2 s.
- **Predictable memory**:
  - The buffer stores AAC, not PCM: ~21 MB for 10 min.
  - Above 10 min, automatic mode uses the disk.
  - Exports decode in a stream, in 64 k-frame blocks.
- **Light UI**:
  - The menu bar text updates every 1 s only while the buffer is filling or the menu is open. Otherwise it updates every 5 s, with timer tolerance.
  - Level meters are only published while the UI is visible.
- **Resampling only when needed**: if the device already runs at 48 kHz, no conversion happens.

## Tests

`AudioReplayTests` compiles the core (`AudioReplayCore/`) straight into the test bundle. It
needs no host app, so no permission prompt appears. There are 36 tests:

- **RingBufferTests**:
  - stereo, mono and interleaved round trips;
  - downmix;
  - overflow with counted drops;
  - wrap-around integrity;
  - concurrent producer and consumer.
- **RollingBufferTests**:
  - contiguous 10 s segments;
  - expiry;
  - shrinking the buffer;
  - disk mode (files created and deleted);
  - an expired segment stays alive while referenced;
  - cleanup of old sessions;
  - codec latency measurement.
- **SyncTests**:
  - 44.1 kHz and 48 kHz sources with different start times aligned within ±1 ms;
  - +400 ppm and −250 ppm drift corrected over 90 s;
  - a 700 ms gap filled while staying in sync;
  - corrector decisions.
- **ExportTests**:
  - M4A/WAV duration and format;
  - channel counts;
  - mixed + separate;
  - no clipping with 2× gain on full-scale signals;
  - gains applied;
  - continuity across segments;
  - exporting while capturing;
  - unique file names with no leftover temporary files.
- **DiscardAfterSaveTests**:
  - after a save, only the last 3 s stay in the buffer;
  - the next save starts 3 s before the previous one ended;
  - audio in the overlap is aligned in the new file;
  - saving twice in a row only returns the overlap;
  - exporting before the discard point fails.

## Project layout

```
AudioReplay.xcodeproj        project (Xcode 16+ synchronized folders) + shared scheme
AudioReplay/App/             app: MenuBarExtra, Settings, capture (tap/aggregate, AVAudioEngine),
                             controller, global shortcuts, login item, brand
AudioReplay/Assets.xcassets  app icon, menu bar icons and logo
AudioReplayCore/             testable core: C ring buffer, pipeline, AAC codec, segments,
                             drift correction, timeline reader, limiter, exporter
AudioReplayTests/            unit tests (XCTest)
Config/                      Info.plist, entitlements, bridging header
docs/brand/                  icon and logo used in the READMEs
```

## Known limitations

- The global tap captures the mix of every process. rehear. itself is excluded.
- Microphone input latency is compensated with `presentationLatency`. Speaker output latency is not added to the system audio. In practice the difference is usually a few milliseconds.
- M4A export re-encodes the audio (AAC → PCM → AAC) to apply gain, mixing and limiting. For the highest fidelity, export as WAV.
