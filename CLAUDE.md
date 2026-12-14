# PitchLane

iOS singing game in the style of Trombone Champ. Notes scroll right-to-left on a pitch lane, a cursor
shows the pitch the player is singing in real time, and points are scored for matching it.
Roadmap: `docs/PLAN.md`.

## Environment (non-negotiable)

- Developer machine: **Windows PC, WSL Ubuntu, Linux Swift toolchain + xtool**. **No Mac, no Xcode.**
  Never suggest Xcode, `xcodebuild`, `.xcodeproj`, simulators, or anything that needs macOS.
- **Swift Package Manager only.** No CocoaPods, no Carthage.
- **No `Assets.xcassets`.** Colours are defined in code (`Theme.swift`). SF Symbols are fine.
- **App icon:** `Resources/AppIcon.png` (1024², opaque, square), drawn by `scripts/make-icon.py` (Pillow); edit the script
  and re-run it rather than editing the PNG. `xtool.yml` `iconPath` and the CI IPA workflow both copy it into the app root
  and set `CFBundleIconFile`.
- **No SwiftData**, and no other macros that xtool's OpenAppleMacros do not implement. Prefer plain
  `ObservableObject` / `@Published` over `@Observable`. When unsure whether a macro is supported, don't use it.
- **Persistence = Codable JSON files in Application Support** (`Application Support/PitchLane/...`), via
  `JSONFileStore` in Core. No SwiftData / Core Data / UserDefaults for real data.
- **Target iOS 26, iPhone only** (`UIDeviceFamily` = [1]).
- **Orientation:** the game screen is landscape (`.lockOrientation(.landscape)`); every other screen supports
  portrait and landscape. Info.plist allows portrait + both landscapes; `OrientationLock` narrows per screen.
- The phone is **not connected to WSL**. Debugging happens through AppLog (below), not a debugger or Console.app.
- The user installs with **iloader (Import IPA) using a free Apple ID**. **Never hardcode the bundle ID**;
  use `Bundle.main.bundleIdentifier`. `xtool.yml` deliberately has no `bundleID`.

## Targets

| Target | Kind | Rules |
|---|---|---|
| `PitchLaneCore` | library, **pure Swift, imports Foundation only** | DSP, song model, parsers, scoring, log file store, JSON persistence, `BuildInfo`, settings model. **Everything here gets unit tests.** No UIKit/SwiftUI/AVFoundation/os. |
| `PitchLane` | library product xtool packages as the app (SwiftUI, AVFoundation, os) | Thin: UI, audio I/O, glue. Logic that can be pure goes in Core. |
| `PitchLaneCoreTests` | tests | Must pass with `swift test` in WSL. |

- **Every file in `Sources/PitchLane` is wrapped in `#if canImport(SwiftUI)` ... `#endif`.** This keeps
  `swift test` (which builds all targets) working on Linux, where SwiftUI doesn't exist. xtool cross-compiles
  against the iOS SDK where it does. Keep this on every new app file.
- Core is Swift 6 language mode (strict concurrency). Types shared across threads must be `Sendable`.
- Audio-thread code must not allocate, lock, or log. Do DSP in Core on plain `[Float]`/buffers so it is testable.

## Commands

```bash
swift test                                  # Core unit tests (runs in WSL)
scripts/build-ipa.sh                        # test + bump build + release IPA + copy to Desktop
scripts/bump-build.sh                       # only bump CFBundleVersion, prints new number
xtool dev build --ipa -c release            # what build-ipa.sh runs
```

- **Release builds only** (`-c release`). No debug IPAs.
- IPA destination: `/mnt/c/Users/Purpl/Desktop/PitchLane.ipa` (overwrite). Override with `PITCHLANE_IPA_DEST`.
- **Fix ALL errors and ALL warnings.** `build-ipa.sh` fails the build if the log contains any `warning:` or `error:`.
- Info.plist (`Info.plist`, referenced by `xtool.yml`) must keep:
  `NSMicrophoneUsageDescription` = "PitchLane listens to your voice to show your pitch. Audio never leaves your phone."
  `NSSpeechRecognitionUsageDescription` = "PitchLane recognises the song name you say, on your phone. Your voice is never sent anywhere."
  and `CADisableMinimumFrameDurationOnPhone` = true (120 Hz).

## CI (GitHub Actions, `.github/workflows/ci.yml`)

Runs on every push and PR:
- **Core tests (Linux):** `swift test` in debug and release inside `swift:6.2-noble`, warnings are errors.
- **iOS compile check (macOS runner):** SwiftPM build for `arm64-apple-ios26.0` (what xtool does) plus an unsigned
  generic-device `xcodebuild`; any Swift warning fails the job. This runner is the only place Xcode tools are used;
  it is a compile check, not part of the user's workflow.
- **Build IPA (`.github/workflows/ipa.yml`, manual: Actions > Build IPA > Run workflow):** Linux `swift test`, then on
  macOS a SwiftPM release build for iOS, links the app target into `PitchLane.app`, adds the bundle keys xtool would add
  (bundle ID is a workflow input, default `dev.pitchlane.PitchLane`; never in code), zips an unsigned
  `PitchLane.ipa` and uploads it as the run's artifact. iloader signs it on import. It bumps `CFBundleVersion` and
  commits "Build N (CI)" back to the branch, so pull before building locally.
- The IPA can also be built locally in WSL with `scripts/build-ipa.sh` (xtool, copies to the Desktop).
- In a cloud session without a Swift toolchain, push and read the CI logs instead of guessing whether code compiles.

## Audio and pitch (step 1)

- `AudioInput` (app, `@MainActor`) is the single app-wide mic owner. Screens call `acquire("name")` /
  `release("name")`; the engine runs while any screen holds it and the app is in the foreground.
  Session: `.playAndRecord`, mode `.measurement` (no AGC), preferred 48 kHz / 5 ms I/O.
- Tap block (audio thread): copy channel 0 into `AudioCaptureRing` (lock-free SPSC) and poke a dispatch source.
  Nothing else: no allocation, locks, logging, Swift arrays or main-actor hops there.
- `PitchAnalyzer` drains the ring on its own serial queue into Core's `PitchPipeline`
  (resample to 16 kHz, YIN, stabiliser, 100 frames/s) and delivers batches to the main actor in order.
- Interruptions, route changes, engine configuration changes and media-services resets restart the engine
  and are logged. Mic permission denied shows an explanation + Settings link.
- Pitch defaults (Core): C2-C6, YIN threshold 0.15, gate -50 dBFS, confidence >= 0.85, 5-frame median,
  octave guard (>= 9 semitones needs 3 agreeing frames). When unsure, frames are unvoiced.
- Note names always carry their own accidental (F♯4, B♭3); sharps/flats is a setting.

## Songs and library (step 2)

- `Song` (Core) is the one song model: notes in seconds from the song/backing-audio start, MIDI pitch, syllable,
  golden, freestyle (unscored), `slidesFromPrevious` + `slideDuration` (nil = whole-note glide, e.g. sirens;
  UltraStar `~` = short glide), line breaks, tempo segments (click grid), backing audio file, `offsetMs`.
  Decoding is forgiving (new fields need defaults). `song.json` per imported song.
- Importers live in Core and must never trap on bad input: throw `SongImportError` with a line (text) or byte
  offset (binary). Every importer gets malformed-file tests (including random bytes).
- Imported songs: `Application Support/PitchLane/Songs/<uuid>/` with `song.json`, `original.<ext>`, `backing.<ext>`.
  Built-ins are generated in code (`BuiltInSongs`), never stored, and must be either written for PitchLane or in the
  public domain (melody and lyrics both out of copyright, e.g. Twinkle Twinkle, Ode to Joy with Schiller's words).
  Never add copyrighted or "free for non-commercial use" songs to the code; users import those themselves.

## Game (step 3)

- One master clock: `GameClock` (Core) maps `CACurrentMediaTime()` to song time (runs from -3 s during the
  countdown; pause freezes; resume holds for a 3-2-1). Render from `clock.songTime(at: now)` every frame;
  never count frames. Pitch frames map to song time via `StreamClockMapper` minus `GameSession.pitchLatency`.
- Scoring rules live only in Core `ScoreKeeper` (tolerance per difficulty, octave-agnostic default ON, ratings,
  golden x2, combo/multiplier, accuracy, grade) and are unit-tested; the app never re-implements them.
- The lane is `TimelineView(.animation)` + one `Canvas` (`LaneRenderer`). Inside the renderer: no `@Published`
  writes (dispatch them), no allocation-heavy work, use `NoteIndex` for visible notes. HUD values are published
  only when a note ends. Game fps goes to the debug overlay via `AudioDiagnostics.setGameFrameStats`.
- Canvas closures that touch main-actor state wrap their body in `MainActor.assumeIsolated`.
- Personal bests: `Application Support/PitchLane/personal-bests.json` (`ScoreStore`).
- Step 19: game-screen lyrics live in the karaoke strip under the lane (Core `KaraokeLines`, precomputed in
  `GameSession.karaoke`), not on the notes. Moving decoration in `LaneRenderer` (stage glow drift, pulses, glints)
  stops under Reduce Motion (`reduceMotion` parameter).

## Playback and latency (step 4)

- One `AVAudioEngine` (owned by `AudioInput`) for mic + playback: input tap, click player, guide
  `AVAudioSourceNode` (`GuideVoice` + Core `GuideToneRenderer`), backing `AVAudioPlayerNode` ->
  `AVAudioUnitTimePitch` (rate 1; practice speed later) -> main mixer. Session `.playAndRecord` / `.measurement`
  with `.defaultToSpeaker` + `.allowBluetoothA2DP`; voice processing (echo cancel / AGC) must stay off (logged).
- **Master clock = audio output timeline.** The guide voice's render callback publishes (sample time, host time)
  every cycle; `SongTimebase` runs the `GameClock` in output-render seconds. The lane shows what is heard:
  `songTime(render(now) - outputLatency)`. Guide, backing and clicks are placed on the same timeline; never
  start audio "now" or count frames.
- Mic frames carry exact capture times (tap `AVAudioTime` -> `PitchAnalyzer.CaptureAnchor`). Frame song time =
  `songTime(render(capture - inputLatency) - outputLatency) - correction - pitchLatency`.
- Latency = `AVAudioSession` input/output latency + per-route correction (calibration + nudge) stored in
  `Application Support/PitchLane/latency.json` (`LatencyStore`, keyed by `AudioRouteKind`: speaker / wired /
  Bluetooth / other). Calibration (Settings > Latency) measures clap/beep onsets with Core `LatencyCalibrator`.
- Render-thread rules: `GuideVoice` reads only atomics (`Synchronization.Atomic`, `WordPair`) and a renderer handed
  over by an atomic slot flip; `GuideToneRenderer.render` never allocates/locks/logs.
- Speaker route: warn that guide/backing leak into the mic. Bluetooth: warn about delay, suggest calibrating.

## Practice, range and stats (step 5)

- Home menu now: Play, Library, Tuner, **Practice** (range test, hold drill), **Stats**, Settings, plus the vocal-range
  card. A song's sheet holds Key (transpose + preview) and Practice (speed / loop / no-fail).
- Practice speed lives in `GameClock.rate` and `PracticeOptions`; never rescale song data. Loops use
  `GameClock.seek` (earlier host times keep the old mapping, so the display that lags the audio doesn't skip) and
  `SongTimebase.seek(toSongTime:whenRenderingSongTime:)`; frames sung before the seek belong to the previous pass.
- Practice runs (speed < 100%, loop, no-fail) and failed runs never set personal bests; they are recorded in
  `history.json` (`GameHistory`, via `ScoreStore.record`).
- The energy bar (`HealthMeter`) is Core and tested; fail can be disabled in Settings.
- Detection settings (instrument mode, noise gate) flow from `AppSettings.pipelineConfiguration()` through
  `AudioInput.setDetection`; graphs use `AudioInput.displayBounds`.
- Reset data goes through confirmation dialogs in Settings only.

## Robustness and privacy (step 6)

- `AudioInput.acquire(_:needsMic:)`: `needsMic: false` is playback only (`.playback` session, no input tap, no
  permission prompt); used by the key preview and the hold-drill reference tone. A mic client restarts the engine.
- Anything with a song clock registers `AudioInput.addEngineStopListener` and pauses/cancels there: a restarted engine
  has a new output timeline and has dropped scheduled audio. `GuideVoice.invalidateAnchor()` runs on every stop.
  Resume only succeeds while audio is `.running` (`GameSession.resume()` returns Bool).
- The mic is released on the results screen and outside an active calibration run; views release after `acquire`
  if their task was cancelled; `HomeView` calls `releaseAll` when the stack is empty.
- Song data stays inside `SongLimits` (importers throw, `song.json` decoding rejects); `clickTimes` is capped.
- App JSON stores load with `JSONFileStore.loadOrQuarantine()` (a corrupt file is moved to `*.corrupt-<time>.json`,
  newest two kept) and decode leniently (`lenient(_:forKey:)`, `Lossy<T>`); new fields need defaults.
- Song folders are named by app-generated ids only (`SongLibraryStore.isSafeFolderName`); the folder name wins over
  the id in `song.json`.
- os_log mirror is `.private`; the log file leaves the phone only via Copy All (local-only, expires) or Share.
  Erase everything also clears the logs; Logs has Clear.

## Videos and effects (step 7)

- Videos: `Song.videoFile` (`video.<ext>` in the song folder), its soundtrack exported to `backing.m4a`
  (`VideoTools`). Video frames are never analysed or uploaded; only audio is decoded, on device, for transcription.
- The video plays muted behind the lane (`VideoBackdrop`); all timing decisions come from Core `VideoSyncPolicy`
  using the backing's mapping (`songTime - offsetMs`). Never let the video drive the clock.
- `MelodyTranscriber` (Core) turns pitch frames into notes; for `SongSource.video` songs it now only fills the sung
  parts no word covers (step 22 writes the rest).
- Lane effects use Core `ParticleField` (fixed capacity, no per-frame allocation) and `ComboMilestone`; emit from
  `GameSession` (pitch frames / note results), draw in `LaneRenderer`. Gradients and palettes are `static let`.

## Voice search and lyrics (step 8)

- Voice search: `VoiceSearch` (Speech framework) with `requiresOnDeviceRecognition = true`, never server
  recognition. It gets mic samples through `AudioInput.setSampleSink` on the analysis queue; the tap block stays
  ring-only. Client name "voice-search"; it always releases on stop/cancel. Never log transcripts (log lengths only).
- The only network request in the app is `LyricsService.search` (LRCLIB, https, the query text and a generic
  `PitchLane/<version> (iOS)` User-Agent). Never add other network calls or send audio, songs or logs anywhere.
- Lyrics logic is Core and tested: `LRCParser`, `LyricsSearch`, `LyricAligner`, `VoiceQuery`. Fetched lyrics are only
  put on the user's own imported songs, at their request, and stay on the phone; built-ins stay original.

## Lyrics by listening and stems (step 9)

- `SongListener` (app) runs on-device speech recognition over a song file (never server); Core `LyricListenMatcher`
  turns heard words into word times. `StemMaker` (app) decodes, runs Core `VoiceModel` (step 22) and encodes AAC
  stems; the separator and FFT are pure Swift and tested. Don't log heard words or lyrics (counts only).
- `BackingTrack` plays either the full mix or `BackingStems` (voice + music) on two players scheduled at the same host
  time into one stem mixer; stems are invalidated whenever the backing audio changes (`SongLibraryStore`).

## Japanese, Korean and Chinese lyrics (steps 10-11)

- Romaji conversion is Core (`Kana`, `Romaji`, `JapaneseRomanizer`, `JapaneseLyrics`, tested). Kanji readings come only
  from the system tokenizer in the app (`JapaneseText`); never ship a dictionary. Song data keeps the original script;
  romaji is computed for display (`LyricDisplay`), never written into `song.json`.
- Japanese lyrics are fitted and matched as hiragana morae (one sung beat per note); Korean by Hangul syllable,
  Chinese by character (`LyricScript.units`). Korean romanization is Core (`Hangul`); Chinese pinyin comes from the
  system tokenizer/transform in the app (`ChineseText`). `LyricRomanizer` (app) chooses by `LyricScript.detect`.

## Words by listening (step 12)

- Heard words are a saved `SongTranscript` (`transcript.json`, via `SongLibraryStore`), never sent anywhere; reuse it
  instead of listening again, replace it on Listen Again, and delete it when the backing audio changes.
- Placement goes through `SongTranscript.lyricLines` + `LyricAligner` (word times), after `LyricRomanizer.units` for CJK.

## Split, then listen (step 14)

- Recognition and note writing for uploads always prefer the separated voice: `StemMaker` first, then `VocalAnalysis`
  (notes gated by `VocalPrep.segments`) and `SongListener` (`VocalPrep.prepare` → `SpeechTranscriber`, falling back
  to per-phrase `SFSpeechRecognizer`). Both stay on-device; only iOS's own speech model download touches the network.
- Step 16: `SongListener` runs Core `VoiceFocus` (harmonics of the sung pitch) after `VocalPrep`, recognises focused and
  plain voice, and keeps the better pass per phrase via Core `HeardWordPicker` (which also drops words over silence,
  duplicates and stuck repeats). Merging and matching rules stay in Core and tested; the app only runs recognisers.
- Step 17: `SungNoteFilter` (setting `onlySungNotes`) only ever removes notes from `SongSource.video` songs, only
  when heard words exist, and keeps at least 3 notes; never from UltraStar/MIDI imports or built-ins. (The guided
  centre extraction this step added was replaced in step 22.)

## Notes from words (step 21)

- For `SongSource.video` songs with words (heard or timed lyrics), notes are written by Core `WordNotes` from the words
  and the separated voice's `PitchTrack` (`voice-pitch.json` via `SongLibraryStore`, invalidated with stems/backing):
  every word gets a bar at the sung pitch. `LyricAligner` placement stays for UltraStar/MIDI songs.
- Always go through `WordNotes.song` (never `build` alone) so the melody fills sung parts the words don't cover; a few
  heard words must never empty a song.

## Voice split and pitch (step 22)

- **Splitting is Core `VoiceModel`**: Open-Unmix (MIT weights) reimplemented in plain Swift on Core's `FFT`, with the
  weights shipped as the resource `Sources/PitchLaneCore/Resources/voice-model.bin` (18 MB of halves, written by
  `scripts/make-voice-model.py`, which is run by hand and never by a build). **Nothing is downloaded**: the app's only
  network call is still LRCLIB. `StemMaker` runs it in one pass through `VoiceModel.Stream`; mono is fine.
  `VoiceModel` and `FFT` are `Sendable` (immutable state only) and the model is loaded once per process.
- `Step22VoiceModelTests` holds **golden values taken from the Python original**; if a change moves them the port is
  wrong, not the test. Never "fix" them to match new output.
- **A recorded voice's pitch is Core `SongPitchTracker`** (offline pYIN: candidates per frame, Viterbi over pitch and
  "not singing"), not the live `PitchPipeline`, which exists for the mic and is far too strict for a whole track.
  It runs in pieces so memory stays flat, and `VocalAnalysis` gates the result with `VocalPrep.segments`.
- `PitchTrack` carries `version`; a saved `voice-pitch.json` from an older tracker is analysed again rather than
  trusted (`PitchTrack.isCurrent`). Bump `PitchTrack.currentVersion` whenever the pitch source changes.
- Which parts of a separated voice become notes is `VocalPrep.Configuration.sungNotes` (12 dB below the voice's own
  loud parts); the recognition path keeps the generous 30 dB default, because a mumbled word is still a word. Both
  numbers came from a sweep, so change them by sweeping again.
- Measured on the MUSDB18 test songs, not guessed: voice/mix separation went −1.8 dB → +4.6 dB and the share of sung
  moments pitched correctly 7 % → 49 %. End to end on real songs, lyric lines that get a note went 0.88 → 0.98 and
  notes left in an instrumental intro 15.8 → 0.3 a song. Judge any change here by re-measuring, never by ear on one
  song.

## Word predictor (step 20)

- Word prediction is Core and tested: `WordPredictor` (model + Viterbi), `WordModel` (what it learned), `WordAlignment`,
  `Phonetics`. The app only collects recogniser alternatives, runs the predictor off the main thread
  (`LibraryModel.predict`) and applies learning one change at a time (`LibraryModel.learnWords`).
- `word-model.json` stays on the phone, is cleared by Erase everything, and is reset (words to know kept) by Forget What
  It Learned. Never log words, lyrics or the model's contents (counts only).
- Keep `SongTranscript.rawWords` (the recogniser's own words) separate from the predicted `words`; Improve Words
  re-predicts from the raw words.

## Badges, daily song, library order (step 18)

- Badges (`Achievements`), the song of the day (`DailySong`, built-ins only so past bonuses never change) and the
  Library order (`LibrarySort`) are Core and tested, derived from the history; don't store badge state separately.
  `LineReport` only judges full runs (not loop sections). Favourites live in `AppSettings.favoriteSongs`.

## Menu look (step 11)

- Menus use `GameUI.swift` (`GameBackdrop`, `ChunkyButtonStyle`, `GameTile`, `GradeBadge`, `NeonTitle`, `PlayerCard`).
  No emoji anywhere; SF Symbols only. Respect Reduce Motion. `PlayerProgress` (Core) owns level/XP/streak rules.

## Versioning

- `CFBundleShortVersionString` = marketing version; `CFBundleVersion` = integer build number.
- **Bump `CFBundleVersion` on every IPA build** (`scripts/bump-build.sh` does it; `build-ipa.sh` calls it).
  Commit the bumped Info.plist with the step.
- Version + build are shown in **Settings** and in the **debug overlay** (toggle in Settings), and the build
  number is in the corner of the home screen. Read them via `BuildInfo.current`, never hardcode.

## Logging (AppLog)

- `AppLog.info/warning/error/debug(_:category:)` writes timestamped lines to
  `Application Support/PitchLane/Logs/pitchlane.log` (cap ~1 MB; oldest half dropped when exceeded) and mirrors to os_log.
- At launch the current file rotates to `pitchlane.previous.log` (the previous session is kept) and AppLog logs
  whether the previous session ended cleanly. "Clean" = the app reached the background; the state file
  (`session.state`) flips to `running` again on return to foreground. Unclean = crash or killed in foreground.
- Settings > Logs shows previous + current session, with **Copy All** and **Share**.
- **Never log raw audio** (samples, buffers, waveforms). Log derived, low-rate facts only.
- Log lifecycle, navigation, permission results, audio route/config changes, errors, and anything useful to
  diagnose a problem without the device attached.
- Pure logic lives in Core's `LogFileStore` (tested); the os_log mirror lives in the app's `AppLog`.

## Definition of done: every step ends with

1. `swift test` passes.
2. IPA build (`scripts/build-ipa.sh`): zero errors, zero warnings, IPA copied to the Desktop.
3. `git commit` (include the bumped Info.plist).
4. Tell the user the **build number**.
5. Give a **short on-phone test checklist** for what the step changed.

If a toolchain is unavailable in the current environment (e.g. a cloud session without Swift/xtool), say so
plainly instead of claiming steps 1-2 passed.

## Style

- **The user prefers shorter text responses for easy reading.** Lead with the result, keep the detail to what they
  need to act on, and leave the rest for them to ask about.
- Don't add features outside the current step in `docs/PLAN.md`.
- Keep the home/menu screens as the navigation hub: Play, Library, Tuner, Settings (Logs lives under Settings).
- Colours only via `Theme`. SF Symbols for icons.
