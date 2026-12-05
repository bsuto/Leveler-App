# Leveler

A small Mac app that auto-levels the audio of a video (or audio) file and
writes a new file next to the original with " leveled" added
to the name. Video is copied through untouched; only the audio track is
replaced.

- Drop MP4 / MOV / WAV / M4A / MP3 / AIFF files on the window (or the Dock icon,
  or use ⌘O). Several files queue up and run one after another.
- Output: same container as the input (`Talk.mp4` → `Talk leveled.mp4`),
  AAC audio at 256 kbps stereo / 160 kbps mono. WAV/AIFF in → 24-bit WAV out.
- Multiple audio tracks are mixed to one before leveling.
- Settings (⌘,): target loudness and true-peak ceiling (default −16 LUFS /
  −1 dBTP, with presets), optional clean-up steps around the leveler
  (Voice Isolation, Mouth De-click, Breath Control; see below), optional
  Music Protection (see below), and where files are saved: next to the
  original, ask every time, or a fixed folder.

Pure AVFoundation + Accelerate, no ffmpeg. Distributed outside the App Store
(Developer ID, notarized, not sandboxed) with Sparkle for updates.

This branch (`main`) is the direct-download Mac build. The `App-Store` branch
is the App Store build: one sandboxed target for Mac, iPhone and iPad, without
Sparkle. The audio engine in `Leveler/Engine/` is the same on both.

## How the leveling works

Leveling here means four things:

1. **A slow, look-ahead gain rider**, not a compressor. Gain is flat within any
   10 ms window and glides over seconds. The level is tracked with a centered
   window of roughly 2–3 s, so the whole clip is analysed first.
2. **Speech-gated.** Pauses and room tone don't pull the gain up, so noise
   never pumps between sentences.
3. **A fast true-peak limiter** on top (5 ms look-ahead, 200 ms release).
4. **Nothing else** — no EQ, no compression, no noise reduction. (The
   optional clean-up steps are separate, off-by-default stages around the
   leveler; see below.)

It runs in two passes over the audio:

- **Pass 1 – analysis** (`FrameAnalyzer`, `GainCurve.swift`): the mixed audio
  is measured in 10 ms frames (plain RMS, K-weighted power for LUFS, and sample
  peak). Frames above −50 dBFS and within 15 dB of the local 3 s level count as
  speech. The speech level is tracked with a Gaussian-weighted mean (σ ≈ 0.9 s)
  over those frames; gaps are bridged by gliding between neighbouring speech.
  In a pause longer than those 3 s the "local level" is the pause's own, so a
  breath, a laugh or a "yeah" while someone else talks would count as quiet
  speech and pull the gain up to the maximum for the whole pause. The level is
  therefore also tracked from dense speech alone (at least 20 % of the frames
  within 6 s active, read only where 35 % of the neighbourhood is such
  speech, so inside a passage and not at its fringe) and carried across
  pauses, and the tracked level may not fall below it: sparse sound gets the
  gain of the speech either side, never more, while a quiet passage that is
  itself continuous speech is still lifted. On single-host tracks of a
  two-host recording this cut the time spent at the maximum boost from 2–35 %
  to 0–6 %, with the gain inside passages unchanged. Gain = target − tracked
  level, clamped to +24 / −30 dB and lightly smoothed.
  The curve is then shifted so the integrated loudness of the *limited*
  result lands on the target (the limiter is simulated at frame resolution).
- **Pass 2 – render** (`LevelingEngine`, `TruePeakLimiter`, `MediaWriter`):
  the gain is applied as linear ramps between frames, followed by a 4×
  oversampled look-ahead true-peak limiter (5 ms look-ahead, 200 ms release).
  The limiter's latency is trimmed so audio stays sample-aligned with the
  video. Video samples are passed through a single `AVAssetWriter` alongside
  the new AAC track, which keeps timing and AAC priming correct.

On a 95-minute recording the loudness range of the result comes out at 2.4 LU,
and the whole file processes in about six seconds in a Release build.

## Clean-up

All three are off by default. Voice Isolation and Mouth De-click run, in that
order, ahead of the analysis pass so the leveler measures what it will level.
Breath Control is the last gain stage, after the leveler:

- **Voice Isolation** (`VoiceIsolator`): Apple's AUSoundIsolation effect,
  0–100 % wet/dry. Slow, so its output is cached for the render pass.
- **Mouth De-click** (`MouthDeclicker`): removes lip smacks and saliva
  ticks. Works on a 256-point STFT (75 % overlap): every bin is compared with
  the mean log-magnitude of that bin over the surrounding ±20 ms, and a frame
  whose median excess across the detection band (2 kHz up, moved by the
  frequency skew) is above the sensitivity threshold is a click. In click
  frames the bins from 800 Hz up are clamped to the background + 3 dB and the
  frame is resynthesised, so only the click's excess over the steady spectrum
  is removed. The threshold rises with level, which keeps it off loud
  consonants. Sensitivity 0–10 (4 default), frequency skew −10…10, click
  widening 0–10 ms, and an "output clicks only" audition mode that writes the
  removed signal (= input − repaired) without leveling. Latency 26 ms,
  trimmed. Runs at a few hundred × realtime; it is deterministic, so it is
  simply run again in the render pass rather than cached.
- **Breath Control** (`BreathController`): finds breaths and turns them down.
  `BreathAnalyzer` measures each 10 ms frame with a 43 ms window: level,
  spectral flatness (200–6000 Hz), centroid, pitch-range autocorrelation
  (voicing), zero crossings and a 4–10 kHz / 0.1–1 kHz tilt. A frame is
  breath-like when it is above the room tone (5th percentile of the level
  over ±15 s), well below the speech level (95th percentile over ±5 s, but
  never less than the recording's 90th percentile − 3 dB, so a breath in a
  long pause is still measured against speech), unvoiced, flat, with a
  centroid of 0.5–3 kHz. Bright, hissy breaths (centroid 3–7.5 kHz) also
  count when they sit a further 8 dB down and are broadband (flatness above
  −7 dB, tilt below 6 dB), which is what separates them from an "s" or "sh".
  Runs of 60–110 ms (shorter at higher sensitivity) to 1.5 s are breaths,
  except short runs flanked by much louder sound on both sides, which are
  consonants inside words, and runs under 150 ms that are not well below
  speech, which are soft consonants or word tails.

  The order matters. Breaths are *found* on the audio as recorded, where
  they sit 20–40 dB below speech; after leveling (which can lift a quiet
  recording by 15–20 dB, and a pause by more) that contrast is largely gone.
  The leveler then analyses the audio as if the breaths were already removed,
  so it neither tracks a breath as quiet speech nor lifts it. Finally the
  *reduction* is worked out against the leveled level: *Target* mode brings
  the breath down to the target dBFS in the output (at most 24 dB), *Gain*
  mode by a fixed amount; in both cases never below the leveled room tone
  + 3 dB, so pauses stay continuous. 30 ms fades inside each breath, nothing
  outside it is touched. The leveler and breath gain curves are summed for
  the render. "Output breaths only" writes the breaths alone.

  On four 10-minute excerpts of two-host podcast recordings, at sensitivity
  70, this leaves roughly a third as many breaths above −40 dBFS in the
  leveled output as leaving breath control off.

## Music protection

Off by default. The leveler's speech gate is an energy gate (above −50 dBFS and
within 15 dB of the local 3 s level), so loud music counts as speech and is
leveled like it: a music bed that fades out is ridden back up as it fades, and
the fade is flattened. Music protection (`MusicDetector`, plus a mask argument
to `GainCurveBuilder.build`) keeps that from happening to passages that are
music and nothing else:

- **Detection.** Apple's built-in sound classifier (`SoundAnalysis`,
  `.version1`) is run on the audio as it is read from the source, before Voice
  Isolation or de-click change it, so there is no extra decode. Only its
  "music" and "speech" confidences are used. A window is *music-only* when music
  is confident and speech is not, so speech over a music bed is not protected
  and is leveled as usual. Gaps under 0.6 s inside music are bridged and music
  runs under 2 s are dropped, because a false positive on speech costs more
  than a miss. Sensitivity 0–100 (50 default) moves both confidence thresholds.
- **Leveling.** Music-only frames are left out of the level tracking and out
  of the local level the relative gate uses, so quiet speech next to loud music
  still counts as speech. Each music passage then gets one constant gain, so its
  fades and swells keep their shape: the gain that would bring its loud part
  (90th percentile) to the speech target, but never more than speech typically
  gets (the median over speech frames). Music is therefore not boosted past
  speech, and music mixed quieter than speech stays quieter. The speech gain is
  eased into that constant with a Gaussian (σ 1 s) around each passage, so
  entrances and exits are not stepped. The curve is still calibrated to the
  loudness target afterwards, including the music.
- **Fails safe.** If the classifier can't be created, doesn't have those two
  labels, or reports an error, the leveler runs exactly as it does with the
  option off.
- **Audition.** "Output music only" writes just the passages that were
  detected, without leveling, so you can hear what is being protected. It is
  overridden by the de-click and breath audition modes when those are on.
- **Limits.** Music is *held* at a constant level, not left at its original
  level relative to the speech around it, so a recording whose music is far
  louder than its speech will have the music turned down to the speech target.
  A wrongly protected stretch of speech is pulled toward the median gain until
  the passage ends; the audition mode is for checking that.

## Project notes

- Xcode 27 project, macOS 27 deployment target, Swift with approachable
  concurrency. Sources live in `Leveler/` as a synchronized folder; `Engine/`
  has no UI dependencies and can be compiled on its own for testing.
- The app is not sandboxed, so "next to the original" just works. The
  folder-permission code path in `JobQueue` only kicks in if the destination
  isn't writable (it would matter again if the sandbox were turned back on).
- `SettingSlider` in `SettingsView` is the shared labelled slider row.
- Icon: `swift Tools/make-icon.swift Leveler/Assets.xcassets/AppIcon.appiconset`
  regenerates the icon set (blue tile, white level bars).
- Debug builds run the DSP unoptimised and are roughly 50× slower than Release.
  Use Release to judge speed.

## Releases and updates

Updates ship through Sparkle (SPM, 2.6+). The feed is
`https://beardfm.app/leveler/appcast.xml`, kept in the beardfm.app site repo at
`site/static/leveler/appcast.xml`; DMGs live next to iPod Pro Max's at
`site/static/downloads/Leveler-<version>.dmg` (plus `Leveler.dmg` for the
latest). Update signatures use the EdDSA key in the login keychain, account
`leveler`; its public half is `SUPublicEDKey` in `Leveler/Info.plist`.

1. Bump `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` (Sparkle compares
   the latter) and optionally write `release-notes/<version>.html`.
2. `Tools/release.sh` builds, signs and packages `dist/Leveler <version>.dmg`.
   Add `--notarize` to notarize, and `--notarize --upload` to also sign the
   update, copy it into beardfm.app, add it to the appcast and deploy the site.
3. Commit the beardfm.app changes.

## License

MIT. See [LICENSE](LICENSE).
