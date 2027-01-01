# HapticSpeaker

Plays whatever your Mac is playing on the trackpad's haptic motor, live, from the terminal.

Two versions:

- **HapticSpeaker** plays the strongest frequencies across the audio.
- **HapticBass** listens only to the bass, so the trackpad acts like a tiny subwoofer. It can also follow your speaker volume.

## Requirements

- macOS 13 or later
- A Force Touch trackpad (built-in or Magic Trackpad)
- Swift compiler (`xcode-select --install`)

## Download

Get the zip from the [latest release](https://github.com/Doominator1/HapticSpeaker/releases/latest) (Apple silicon and Intel), unzip it, and open a terminal in the unzipped folder.

The binaries aren't notarized by Apple, so macOS blocks them at first. To allow them:

```bash
xattr -d com.apple.quarantine HapticSpeaker HapticBass
```

Then run `./HapticSpeaker` or `./HapticBass`.

## Build and run

```bash
swiftc -O HapticSpeaker.swift -o HapticSpeaker
```

```bash
./HapticSpeaker
```

For the bass version:

```bash
swiftc -O HapticBass.swift -o HapticBass
```

```bash
./HapticBass
```

On first run, macOS needs permission to capture audio. Turn on your terminal app in
**System Settings → Privacy & Security → Screen & System Audio Recording**, then quit and reopen the terminal.

## Controls

| Key | Action |
| --- | --- |
| ↑ ↓ | Pick a setting |
| ← → | Change it |
| space | Pause |
| r | Reset |
| q | Quit |

## Privacy

Audio is analyzed in memory as it plays. It isn't saved or sent anywhere.

## Caveats

The motor is driven through `MultitouchSupport`, a private Apple framework. Any macOS update may break it.
Use at your own risk.

## Credits

The way the motor is driven comes from [nospeaker](https://github.com/os6/nospeaker) by Cody Collier (MIT License).
See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
