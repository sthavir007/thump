# Thump

A system-wide EQ and bass booster for macOS that lives in the menu bar. Everything the Mac plays (Spotify, YouTube, Netflix, games) goes through it before it reaches the speakers.

- **Bass Booster**, made for MacBook speakers:
  - **Boost** lifts the real low end with a *dynamic* shelf. Quiet bass gets the full boost; loud bass gets less, so the speakers never fart or clip.
  - **Phantom** generates the 2nd, 3rd and 4th harmonics of the bass (Chebyshev waveshaping on an envelope-normalised low band). Your ear rebuilds the fundamental from them, so you "hear" bass notes the speakers physically can't play.
  - Content below what the speaker can move is filtered out to save headroom.
- **Modes:** Bass Boost, Cinema, Music, Dialogue, Night, Flat. Each mode remembers your own tweaks, and ↺ resets it.
- **10-band EQ:** drag the points on the curve. A live spectrum runs behind it.
- **Voice, Treble, Leveler** (compression: night mode, even volume) and **Width** (stereo widening; bass stays mono).
- **Loudness:** adds bass and treble as the volume goes down, because your ears lose those first.
- **Hold to compare:** hear the original while you hold it.
- **Speaker profiles:** the bass engine tunes itself to laptop speakers, headphones or external speakers (auto-detected; can be overridden).
- **Hotkeys:** ⌃⌥T opens the panel (handy when the icon is hidden behind the notch), ⌃⌥1–6 switch modes, ⌃⌥0 turns Thump on or off. A small HUD confirms.
- A brickwall limiter at −0.5 dBFS sits at the end, so boosting never clips.

## How it works

A Core Audio **process tap** (macOS 14.2+) captures all system audio except Thump's own and mutes the original. A private aggregate device pairs the tap with the current output device, and one IOProc runs the DSP and writes to the speakers. There's no driver and no virtual device to select. Turning Thump off destroys the tap, so audio goes back to its normal path (and if Thump ever crashes, audio falls back to normal by itself). It follows output-device changes and wakes from sleep.

It uses about 1% CPU, with 256-frame buffers.

## Build

```sh
./build.sh   # → ~/Applications/Thump.app, starts at login
```

Single file, `swiftc` only, no Xcode project. Requires macOS 26 on Apple Silicon. On first run, macOS asks for **System Audio Recording** permission, which Thump needs to process the audio.

Note: some DRM-protected streams may come through silent in a tap; turn Thump off for those.
