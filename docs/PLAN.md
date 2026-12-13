# PitchLane plan

Each step ends with the standard finish (see `CLAUDE.md`): `swift test`, release IPA build, git commit,
report the build number, on-phone test checklist.

## 0. Project setup (done)

SPM package (`PitchLaneCore`, `PitchLane`, tests), xtool config, Info.plist, AppLog + Logs screen,
settings JSON persistence, placeholder home (Play / Library / Tuner / Settings), build/version display.

## 1. Pitch engine (done)

Goal: a trustworthy real-time pitch reading from the microphone: accurate, fast, stable.

### Design

```
mic -> AVAudioEngine input tap (audio thread, ~1024 frames)
    -> AudioCaptureRing (lock-free SPSC, drop + count on overflow)       [app]
    -> analysis serial queue (woken by a DispatchSource, never the audio thread)
    -> PitchPipeline                                                     [Core]
         StreamingResampler  44.1/48 kHz -> 16 kHz (6th-order Butterworth LPF @ 5.5 kHz + linear interp)
         sliding 492-sample window (30.75 ms), hop 160 samples (10 ms => 100 frames/s)
         PitchDetector (YIN)  -> Hz, confidence = 1 - CMNDF(tau), RMS
         PitchStabilizer      -> gate, confidence, octave guard, 5-frame median
         PitchFrame           -> Hz, MIDI (Double), nearest note name, cents, confidence, RMS/dBFS
    -> main actor (batched per drain) -> Tuner UI, debug overlay
    -> PitchSessionStats -> AppLog summaries (no audio)
```

**Why YIN over MPM:** both are time-domain and suit monophonic voice. YIN's absolute-threshold rule
("first dip below 0.15") is what keeps it off sub-octaves for harmonic-rich signals, its CMNDF value gives a
calibrated confidence for free, and it is simple to make fast with plain pointer loops. MPM's advantage
(fewer octave-up errors on very bright timbres) is covered by the stabilizer's octave guard.

**Detector details (prototyped in Python before porting, numbers from that prototype):**
- Range: configurable, default C2-C6 (65.4-1046.5 Hz). At 16 kHz: lags 15...246, window W = 246.
- Difference function with 4 parallel accumulators over `UnsafeBufferPointer` (O(W x maxLag) ~ 60k MACs/frame).
- Threshold search starts at lag 2, below the range: a periodic dip shorter than the minimum lag means the
  pitch is above range (e.g. whistling at 2 kHz) and is reported as such, not folded to a sub-octave.
- Parabolic interpolation on the raw difference function (worst sine error 0.5 c vs 3.9 c on CMNDF).
- Prototype results: sines C2-C6 at 44.1/48 kHz within 0.5 c; saw/square within 4 c, no octave errors;
  white noise confidence <= 0.30; 300 Hz-lowpassed "fan" noise <= 0.78 (so the voiced threshold is 0.85).

**Stabilizer (in this order):**
1. RMS noise gate, default -50 dBFS.
2. Above-range dip -> unvoiced (`outOfRange`).
3. Confidence < 0.85 -> unvoiced (`lowConfidence`).
4. Octave guard: a jump of >= 9 semitones from the current median is held back (`pendingJump`, unvoiced)
   until 3 consecutive frames agree within 1.5 semitones; then the history is replaced and it is accepted.
5. 5-frame median of accepted MIDI values (adds ~20 ms lag; removes single-frame spikes).
6. 3 unvoiced frames in a row clear the history, so a new note after a gap starts fresh.
When unsure the frame is unvoiced, so the cursor hides instead of jumping.

**Latency budget:** window centre is ~15 ms old when analysed, the median adds ~20 ms, plus I/O buffering.
Measured and compensated in step 4.

### Deliverables
- Core: `NoteNaming` (accidental always on the note: F♯4 / B♭3, sharps-or-flats setting), `PitchMath`,
  `Biquad`, `StreamingResampler`, `PitchDetector`, `PitchStabilizer`, `PitchPipeline`, `PitchHistory` +
  `PitchGraphScale` (5 s graph), `PitchSessionStats` (log summaries), settings `accidentals`.
- Tests at 44.1 and 48 kHz: sine sweep C2-C6 (+/-5 c), saw/square (no octave errors), 5 Hz vibrato,
  silence + white noise + fan-like noise (unvoiced), whistle above range (unvoiced), octave glide up and down,
  stabilizer unit tests, resampler response + chunking invariance, speed test.
- App: `AudioInput` (session `.playAndRecord` / `.measurement`, tap, permission, interruptions, route and
  engine-configuration changes, media-services reset), `PitchAnalyzer` (ring buffer + serial queue),
  Tuner screen (note, Hz, cents needle, confidence bar, level meter, 5 s scrolling graph), debug overlay
  (analysis time/frame, frames/s, dropped buffers), sharps/flats in Settings.
- Phone checklist: sing a slow scale, hold a note with vibrato, whistle, stay silent near a fan or TV,
  then paste the Logs.

## 2. Song format + importers (done)

- Core `Song` / `SongNote` (start s, duration s, MIDI pitch, syllable, golden, freestyle, slide + glide length),
  line breaks, tempo segments (click grid), optional backing audio file, offset ms. Forgiving JSON decoding.
- `UltraStarImporter`: #TITLE #ARTIST #MP3/#AUDIO #BPM (comma decimals) #GAP (ms) #RELATIVE; `:` `*` `F` `R` `G`
  `-` `E`, duets (player 1); beat = 60 / (BPM x 4) s; pitch 0 = C4; `~` = continuation slide; UTF-8 / UTF-16 BOM /
  Windows-1252 (Latin-1); CRLF. Errors carry the line number.
- `MIDIFile` (SMF type 0/1): running status, sysex/meta, tempo map, SMPTE division, track list with note counts,
  channels, range, lyrics, drums flag, suggested melody; chord collapse (same start -> highest) + skyline overlaps.
  Errors carry the byte offset.
- `BuiltInSongs`: scales, arpeggios, intervals, long-note holds, sirens and three original melodies
  ("Morning Lane", "Paper Boats", "Lantern Steps"), each Easy / Normal / Hard.
- `SongLibraryStore`: one folder per imported song (song.json + original + backing.<ext>).
- App: Library (search, swipe delete, detail sheet with range/length/notes), Files import incl. backing audio,
  MIDI melody-track picker.

## 3. Note lane + scoring (done)

Goal: the game screen (landscape), Trombone Champ style, scored fairly at 120 fps.

### Design

**One master clock.** `GameClock` (Core) maps host time (`CACurrentMediaTime`) to song time:
start -> song time runs from -3 s (countdown, notes already scrolling in); pause freezes it; resume holds it for a
3-2-1 countdown, then continues. Every frame reads `songTime(at: now)`; nothing counts frames.

**Pitch frames onto the song clock.** Pitch frames carry stream time (samples since capture start).
`StreamClockMapper` keeps `offset = min(arrival host time - stream time)` (the least-delayed delivery), creeping up
slowly so it adapts, and resets when the stream restarts. Frame song time = clock(stream time + offset) minus a
fixed 20 ms for the stabiliser's median lag (step 4 adds measured latency calibration).

**Scoring (`ScoreKeeper`, Core, unit-tested).** For every frame inside a scored note (after a short attack grace of
min(60 ms, 20% of the note)): error = sung - target in cents, target following slides. Octave-agnostic (default ON)
folds the error into +/-600 c. On pitch when |error| <= tolerance (Easy 100, Normal 50, Hard 25 c). Unvoiced frames
count as off pitch. At the note's end: fraction on pitch -> Perfect >= 90%, Great >= 75%, Good >= 50%, Meh >= 25%,
else Miss. Points = rating base (100/80/50/20/0) x length factor (duration / 0.5 s, clamped 0.5...4) x 2 for golden x
multiplier. Perfect/Great/Good extend the combo, Meh/Miss reset it; multiplier = 1 + combo / 10, max 4.
Accuracy = weighted mean of note fractions; grade S >= 95%, A >= 85%, B >= 70%, C >= 55%, D >= 40%, else F.
`PersonalBests` (JSON) keeps the best score per song + difficulty.

**Lane geometry (`LaneViewport`, Core).** Vertical range = song range +/- 3 semitones, at least 12. Songs wider than
~2 octaves (26 semitones with margin) get a 26-semitone window that pans: its target centre is the middle of the notes
within [-1 s, +4 s] of the playhead, smoothed exponentially (time constant 0.6 s) so it glides, never jumps.
`NoteIndex` finds visible notes by binary search.

**Rendering (app).** `TimelineView(.animation)` + one `Canvas`: semitone lines (labelled C lines), playhead at 20%
of the width, ~4.5 s of notes to the right. Notes are round-capped strokes from `x(start)` to `x(end)`; slides are
curves from the previous pitch; golden notes gold with a glow; freestyle dashed; past notes tinted by rating;
lyrics under notes; optional note names (accidental on each note). Sung pitch: glowing dot on the playhead plus a
fading 0.4 s trail, hidden when unvoiced, folded to the octave of the nearby notes when octave-agnostic. Rating
pop-ups float above finished notes. HUD (score, combo, multiplier) is SwiftUI and only changes when a note ends.
Game fps measured by `FrameRateMeter` and shown in the debug overlay.

**Flow.** Library -> detail sheet -> Sing (difficulty, octave-agnostic, click track, note names) -> landscape game:
countdown, pause (button or app backgrounding / audio interruption), resume with countdown, restart, quit ->
results: score, grade, accuracy, longest combo, rating counts, replay graph of the sung pitch over the notes,
personal best.

**Click track.** Toggle; clicks scheduled ~0.5 s ahead on an `AVAudioPlayerNode` at exact host times from the song's
tempo grid (2.5 kHz blip, above the pitch range so the mic doesn't score it). Headphones recommended.

### Phone checklist
Play a built-in on each difficulty; notes scroll smoothly at 120 fps (debug overlay); dot tracks your voice and hides
when silent; slides/golden/lyrics look right; a wide MIDI import pans smoothly; pause/resume/restart/quit; results +
personal best persist; click track in time.

## 4. Guide tone + backing track + latency (done)

### Design
- **Shared engine.** Mic tap, click player, guide `AVAudioSourceNode`, backing player -> `AVAudioUnitTimePitch`
  -> main mixer, all in `AudioInput`'s single `AVAudioEngine`. `.measurement` mode keeps AGC/echo processing off;
  the engine logs `isVoiceProcessingEnabled` at every start.
- **Master clock.** The guide source node renders on every output cycle and publishes (sample time, host time)
  atomically. `SongTimebase` runs the game clock in output-render seconds; the lane draws the song time being
  *heard* (render time - output latency). The guide renders from the same anchor on the render thread; the
  backing (via time-pitch, latency compensated) and clicks are scheduled at the host time of their render time,
  so audio and visuals share one clock and cannot drift.
- **Mic timing.** The input tap's `AVAudioTime` gives the capture host time of each buffer; frames map to
  `songTime(render(capture - input latency) - output latency) - per-route correction - 20 ms median lag`.
- **Guide tone.** Core `GuideToneRenderer`: fundamental + soft 2nd/3rd harmonics, raised-cosine 30 ms attack /
  60 ms release, legato across gaps < 40 ms, glides on slides, 3 ms gain smoothing (no clicks on pause/volume).
  Off by default on Hard; toggle + volume in the song sheet, Settings and the pause menu.
- **Backing track.** Attached audio plays with `Song.offsetMs` (notes later = positive) through time-pitch at rate 1.
- **Latency.** Starts from `AVAudioSession` input/output latency. Settings > Latency: 4 count-in + 8 beeps;
  clap or sing "ta" on each (or stay silent on the speaker: the mic hears the beeps). Core `LatencyCalibrator`
  finds each onset (rising crossing of local floor + 12 dB), median offset + spread; save per route
  (speaker / wired / Bluetooth / other) and nudge in 5 ms steps.
- **Warnings.** Speaker: headphones work best (leak into the mic can score as your voice). Bluetooth: delay,
  calibrate.

### Phone checklist
Speaker, wired headphones, Bluetooth earbuds: calibrate each, play a song with guide tone (and one with backing
audio), check notes, guide and backing stay together over a whole song, pause/resume re-syncs, route warnings.

## 5. Range test + practice + settings (done)

### Design
- **Range test.** `RangeTestFlow` (Core): "sing your lowest comfortable note" -> hold 1 s (`NoteHoldDetector`: run
  within 0.7 semitone, short dropouts bridged) -> stop singing 0.6 s -> highest note -> saved as `VocalRange` in
  settings and shown on the home screen. The high note must be at least 5 semitones above the low one.
- **Auto-transpose.** `SongTransposer`: fit check, best shift in +/-24 semitones (fewest notes outside the range,
  then smallest move, whole octaves preferred on ties), `Song.transposed(by:)`. The song sheet has a Key section:
  range readout, "Fit to my range", octave/semitone steps, audio preview (guide tone on the first notes). The shift is
  remembered per song and applied at play time. Scoring is octave-agnostic by default, so a shift changes the lane
  and the guide tone, not what counts as correct.
- **Practice.** `PracticeOptions`: speed 50-100% (`GameClock.rate`: the guide renders at that rate, the backing goes
  through the time-pitch unit, clicks and lane follow the clock), loop a section (phrase pickers; `GameClock.seek`
  wraps exactly when the audio reaches the loop end; each pass is scored on its own and shown as "Pass N"),
  no-fail. Practice runs are saved to history but never count toward personal bests.
- **Fail / no-fail.** New `HealthMeter` energy bar: Perfect/Great/Good top it up, Meh/Miss drain it; at zero the
  song ends ("out of energy"). Settings > "Songs can be failed" turns it off globally; practice no-fail and loops
  never fail.
- **Hold drill.** `HoldDrill` (Core): one long note (a set note or any note, 5-15 s). The first 0.8 s isn't scored;
  steadiness = 100 at <= 3 cents RMS wobble falling to 0 at 35 cents, times the voiced fraction; also reports max swing,
  drift (cents/s) and the centre vs the target.
- **Instrument mode.** `PitchDetectorConfiguration.instrument` (40 Hz-2 kHz, 50 ms window) selected in Settings;
  detector range and graphs follow.
- **Stats.** `GameHistory` (JSON, newest 1000 runs): per-song history, accuracy trend (full-speed completed runs),
  moving average and improvement vs the previous five runs; drawn with a Canvas chart.
- **Settings.** Difficulty, octave-agnostic, failing, click track, note names + sharps/flats, labels on notes,
  guide/backing volume, noise gate (dBFS), instrument mode, latency, show FPS, debug overlay, and Reset data
  (settings / range / scores / latency / imported songs / everything, each confirmed).

### Phone checklist
Range test (sing low, high), range card on home, a song outside your range (suggestion + preview), practice at 70%
with a loop, no-fail, hold drill, instrument mode with your instrument, stats after a few runs, each reset.

## 6. Final review (done)

- Full code review (correctness, audio-thread safety, concurrency warnings), dead code, naming.
- Performance pass at 120 Hz (frame time, memory, battery), log volume check.
- Accessibility (Dynamic Type on menus, contrast), empty/error states, permission-denied flows.
- Re-verify Info.plist keys, no hardcoded bundle ID, no raw audio in logs, release build with zero warnings.
- Full on-phone regression checklist; tag the release.

### What the review fixed
Five parallel reviews (audio, pitch engine, UI, data, privacy). Fixed: engine restarts pause the game (engine-stop
listeners) and never reuse a stale output anchor; resume waits for audio; stuck interrupted/failed states recover;
practice-speed guide timing; backing format after media reset; coalesced restarts. Pitch: below-range notes unvoiced,
NaN-safe resampler, subharmonic check + confidence hysteresis for breathy voices, pitch latency 25 ms. Data:
`SongLimits` (no traps on huge GAP/BPM/pitch), click-track cap, corrupt JSON quarantined instead of overwritten,
lenient decoding of history/bests/latency/settings, safe song folders, atomic backing replace, MIDI legato lyrics and
chord fixes, temp-file cleanup. UI: permission/failed states with Settings links and scrolling, pause/results Dynamic
Type, alerts from the song sheet, MIDI picker vs alert, preview lifetime, VoiceOver values. Privacy: mic off on results
and idle calibration, playback-only key preview (no mic prompt), logs cleared by Erase everything / Logs > Clear,
os_log mirror private, local-only clipboard, Privacy section in Settings.

### Not done (needs a device to verify)
- Backing scheduling upstream of the time-pitch unit at practice speed (may start late at 50%; check the log line
  "Backing scheduled" against what you hear).
- Loop wrap: ~100 ms of guide/backing silence and an unscored tail on each pass.
- Lane text rendering per frame (watch the FPS badge on lyric-dense songs); 120 Hz from `TimelineView(.animation)`.

## 7. Videos + flashier game screen (done)

### Videos (Photos and Files)
- Library **+** menu: "Song or Video from Files…" (now accepts .mov/.mp4/.m4v) and "Video from Photos…"
  (`PhotosPicker`, no photo-library permission needed). Song sheet: "Attach Audio or Video from Files…" and
  "Attach Video from Photos…".
- **Backing audio:** a video attached to a song (or picked with a .txt/MIDI of the same name) is stored as
  `video.<ext>` and its soundtrack is exported to AAC as `backing.m4a` (`VideoTools.extractAudio`).
- **Video behind the lane:** `Song.videoFile`; `VideoBackdrop` plays it muted under a dark veil and keeps it on the
  song clock with Core `VideoSyncPolicy` (hold during countdown/pause, seek on > 250 ms drift, ±6 % rate nudge
  above 35 ms). Setting: "Song videos behind the lane" (`AppSettings.showVideo`, default on).
- **Notes from vocals:** a video picked on its own becomes a new song (`SongSource.video`): its audio is decoded
  (`AVAssetReader`, 48 kHz mono float) through `PitchPipeline` into Core `MelodyTranscriber` (median-tracked
  notes, gap bridging, 4-frame confirmed pitch changes, 0.1 s minimum, same-pitch merge, line breaks at 1.2 s
  silences). Progress card with Cancel. Rough on full mixes; best with one voice.

### Flashier game screen
- Gradient lane (or the dimmed video), scrolling beat lines, a hit-zone column that brightens with the multiplier.
- Glowing notes with a glossy highlight; the active note pulses, its lyric turns gold.
- Core `ParticleField` (fixed pool, allocation-free, positions from birth): a comet tail of sparks while on pitch,
  bursts on Great/Perfect, golden showers on golden notes, confetti on the results screen.
- Comet-tail cursor with a pulsing ring when on pitch; pop-ups with points; "25 COMBO!" and "×3" flashes
  (`ComboMilestone`); popping countdown; HUD combo with flame and bouncing multiplier badge.
- Results: grade spins in with a glow, the score counts up, confetti for S/A or a new best.

### Phone checklist
Import a video from Photos (progress card, new song "From video", plays with its video); attach a video to an
UltraStar song (video behind the lane, its sound as backing, in sync after pause/resume and with a practice loop);
turn videos off in Settings; a game at 120 fps with sparks, bursts, combo flash; results confetti.

## 8. Voice search + lyrics by song name (done)

- **Voice search** (Library toolbar mic, and the mic in Find Lyrics): Apple speech recognition with
  `requiresOnDeviceRecognition` only (refuses rather than sending audio to a server when the language has no
  on-device model). Mic samples come from `PitchAnalyzer`'s drain queue via `AudioInput.setSampleSink` (the audio-thread
  tap is unchanged). Stops after ~1.4 s of silence. Core `VoiceQuery` strips "play/sing/please…" and fuzzy-matches the
  library (accents, one-letter mishearings); a clear match opens the song, otherwise the words fill the search field.
- **Find Lyrics Online** (song sheet, imported songs): search LRCLIB (`lrclib.net/api/search?q=`, free/open, synced LRC);
  Genius has no lyrics API. Core `LRCParser` (time tags, offset, enhanced word times), `LyricsSearch` (URL, lenient
  decode, synced-first ranking by duration), `LyricAligner` (line words onto the notes that start in the line; word times
  win; automatic offset −12…12 s for videos with a different intro; plain lyrics spread over phrases). Credit stored in
  `Song.lyricsCredit`. Only the typed/spoken song name is sent; this is the app's only network request.

### Phone checklist
Library mic: say "play Major Scale" (opens it), say a nonsense name (fills search); deny speech permission (message);
song made from a video: Find Lyrics Online, pick a timed result (words on the notes, line breaks, shift message);
a words-only result; airplane mode (clear error).

## 9. Lyrics by listening + voice/music slider (done)

- **Time lyrics by listening** (song sheet > Lyrics, toggle on by default when the song has audio): on-device speech
  recognition (`SongListener`: 16 kHz mono, 30 s pieces, `requiresOnDeviceRecognition`, the lyric words as
  contextual hints) on the voice stem if the song is separated, else the full backing. Core `LyricListenMatcher`
  aligns heard words to lyric words (DP: exact 2, near miss 1), interpolates the rest, and the timed lines go through
  `LyricAligner`. Used when ≥ 3 words and ≥ 25 % (timed lyrics) / 12 % (plain) match; otherwise falls back.
  Works for LRCLIB results and for **Type or Paste Lyrics…** (plain or LRC; nothing goes online).
- **Voice and music slider** (song sheet > Voice and music, and the pause menu): **Separate Voice and Music** writes
  AAC stems `stem-vocals.m4a` / `stem-music.m4a`. The game plays both on two sample-locked players into a stem mixer →
  time-pitch; "Singer's voice" and "Music" sliders (`AppSettings.voiceStemVolume` 0.3 / `musicStemVolume` 1.0).
  Replacing the backing audio deletes stale stems. (Separation was stereo centre extraction here and in step 17;
  step 22 replaced it with a trained network, which also handles mono.)

### Phone checklist
Separate a song (progress card, then sliders); in a game, pause and move both sliders; "Just the music";
remove the separation. Lyrics: paste plain lyrics with listening on (message says how many words were heard); turn
listening off (spread over phrases).

## 10. Japanese songs with romaji lyrics (done)

- Lane shows Japanese lyrics as **Romaji** (default), **Romaji + Japanese** (original in small type under each note) or
  **Japanese** (Settings > Play, or the song's details, which also preview the first line).
- Core: `Kana` (script checks, katakana → hiragana, morae), `Romaji` (Hepburn: きょ kyo, しゃ sha, っ doubles the next
  consonant, ー repeats the vowel, ん n, small-vowel combos fa/ti/she/wi/va), `JapaneseRomanizer` (per-note romaji for a
  line from tokenizer words: kanji readings with okurigana matched off, a word spread over several notes shared out by
  morae, standalone は/へ/を as wa/e/o, っ across notes), `JapaneseLyrics` (morae for fitting and listening),
  Shift-JIS detection in `TextDecoding` (needs ≥ 2 kana so accented Latin stays Windows-1252).
- App: `JapaneseText` uses the system Japanese tokenizer (`CFStringTokenizer`, Latin transcription → hiragana) for
  kanji readings; the display is computed once per game (`LyricDisplay`).
- Lyrics: Japanese lyrics (LRCLIB or pasted) are fitted one mora per note; listening uses the ja-JP on-device
  recogniser and matches heard morae to lyric morae. Romaji titles are searchable by typing or voice.

### Phone checklist
Import a Japanese UltraStar or MIDI file (Shift-JIS too): lyrics in romaji on the lane, particles as wa/e/o; switch to
Romaji + Japanese and Japanese; a kanji line (readings); a song made from a video + Japanese lyrics from Find Lyrics
Online, with listening on; search "sakura" for a さくら title.

## 11. Korean + Chinese lyrics, game-style menus (done)

- **Korean:** Core `Hangul` (Revised Romanization from the syllable blocks, with liaison, nasalization and ㄹ rules
  across notes). **Chinese:** pinyin with tone marks from the system tokenizer (word-level, so polyphones usually read
  right), falling back to the system Han → Latin transform; Core `ChineseRomanizer` puts one reading on each character.
  `LyricScript` (Core) detects Japanese / Korean / Chinese per song; the display setting is now "Japanese, Korean &
  Chinese lyrics" (`AppSettings.romanizedLyrics`, stored under the old key). Lyrics are fitted one syllable/character
  per note; listening uses the ko-KR / zh-CN on-device recognisers. Romanized titles are searchable.
- **Game-style menus** (no emoji, SF Symbols only): `GameBackdrop` (gradient, slow colour blooms, drifting music
  symbols; still with Reduce Motion), `ChunkyButtonStyle` (glossy button on a darker edge that presses down),
  `GameTile`, `GradeBadge`, `NeonTitle`, `PlayerCard` (level ring, XP, day streak, best grade from Core
  `PlayerProgress`). Home: title, player card, big PLAY, tiles; best-grade badges on Library rows; chunky
  Sing / Resume / Again / Done buttons.

### Phone checklist
A Korean song (romanization, e.g. 사랑해 sa-rang-hae), a Chinese song (pinyin with tones); Romanized + original;
home screen look and Reduce Motion; level/streak after a run; grade badges in the Library.

## 12. Words by listening, saved transcripts (done)

- A video **or audio file** picked on its own becomes a song: notes from the singing (`MelodyTranscriber`), then
  (Settings > "Write lyrics for new songs by listening", default on) its words by on-device speech recognition.
- Every listen is saved as `transcript.json` in the song folder (Core `SongTranscript`: language, source voice/mix,
  each word's start and length). Words go on the notes they were heard over (`SongTranscript.lyricLines` →
  `LyricAligner`, word times win); Japanese/Korean/Chinese words are split into morae/syllables/characters first.
- Song sheet > **Words by listening**: Write Lyrics by Listening / Use Heard Words / **Edit Heard Words…** (each line
  with its time and length; corrected words share the line's span) / **Listen Again** (redo), with a language picker
  (Automatic picks the song's script, else the phone's language). Timing other lyrics by listening reuses the saved
  words. New backing audio deletes stale transcripts.

### Phone checklist
Import an mp3 alone (notes, then words; progress shows both stages); open the song: Heard N words; Edit Heard Words,
fix a line, Save (lane updates); Listen Again in another language; Settings toggle off → new imports skip words.

## 13. Public-domain sample songs (done)

- The exercises (scales, arpeggios, intervals, long notes, sirens) are gone. "Sample Songs" in the Library: Twinkle,
  Twinkle, Little Star; Happy Birthday to You; Ode to Joy (Schiller's German words); Jingle Bells; Mary Had a Little
  Lamb; Row, Row, Row Your Boat; Are You Sleeping. Each is written once in `BuiltInSongs` and played slower (Easy) or
  faster with held-vowel slides (Hard). The three PitchLane originals stay.

## 14. Split first, then listen and write notes from the voice (done)

- Uploads: soundtrack → **separate voice and music** (`StemMaker`) → **notes from the voice only** (`VocalAnalysis`:
  pitch frames outside sung phrases are dropped, so instruments never become notes) → save (video, backing, stems) →
  **words from the voice**. Write Lyrics by Listening / Listen Again separate first when needed. Uploaded songs get
  "Rewrite Notes from the Voice".
- Recognition upgrade: Core `VocalPrep` (voice band 100 Hz–4.5 kHz, sung-phrase detection, per-phrase levelling,
  silence between phrases) → iOS 26 long-form `SpeechTranscriber` (word times on the song's timeline; its language
  model is installed by iOS) → fallback: the classic on-device recogniser phrase by phrase, stitched back by each
  phrase's start time.

## 15. Upgrade pass (done)

- **Language detection:** "Automatic" now tries the phone's language, English, Japanese, Chinese, Korean and Spanish
  recognisers on the longest sung phrases and keeps the most confident one that actually hears words; the result is
  saved with the heard words. Settings > "Language of new songs" (detect, or a fixed language).
- **Look:** game backdrop and chunky buttons on Tuner, Range test, Hold drill, Calibration, lyrics and voice sheets;
  Practice is a tile grid (Range test, Hold drill, Tuner, Calibrate); Stats starts with the player card and shows grade
  badges; the song sheet has a header with best grade, length, range and video/stems/lyrics icons.
- **Haptics** (Settings > "Vibrate on hits and combos"): light tap on perfect notes, heavy on combo milestones,
  success/warning at the end of a run.

## 16. Better listening (done)

- **Voice focus** (Core `VoiceFocus`): after `VocalPrep`, the singer's pitch is tracked (`PitchPipeline`) and, where it
  is known, only that pitch's harmonics are kept (between them -14 dB, below the fundamental -14 dB); consonants and
  unclear frames pass unchanged. Removes the chords, bass and drums the stem separation leaves in the voice.
- **Two passes, best per phrase** (Core `HeardWordPicker`): the long-form recogniser listens to the focused voice and
  to the plain voice; each sung phrase keeps the pass that heard more words, more confidently
  (`.transcriptionConfidence`). Phrases neither pass heard are retried on their own with the classic recogniser
  (focused, then plain). Words over silence, duplicates and a recogniser stuck repeating one word are dropped.
- **Hints:** the long-form recogniser gets the lyrics (or the title) as contextual strings (`AnalysisContext`).
- **Smarter lyric matching:** distinctive words count more than fillers ("tomorrow" 3, "the" 1), and sound-alike
  spellings match ("write"/"right", "tomorow"). Heard words keep the recogniser's confidence in `transcript.json`.
- Language detection listens to the focused voice.

## 17. Separator that follows the singer; no humming (done)

- **Two-pass separation** (`StemMaker`): pass 1 was the plain centre extraction, nothing written, its voice kept at
  16 kHz for Core `VocalGuide` (sung phrases + the singer's pitch); pass 2 was `StemSeparator(guide:)`, which kept the
  mask only on the singer's own harmonics. It helped, but the thing it guided was still guessing from stereo
  placement — **replaced in step 22** by a trained network, and both types deleted. Song sheet: Separate Again.
- **Notes only where words are sung** (Core `SungNoteFilter`, Settings > "Notes only where words are sung", default
  on): when heard words are put on a song PitchLane wrote from a recording (`SongSource.video`), phrases with no
  words are left out and hummed lead-ins/tails over 1 s from the words are trimmed. Never applied to imported note
  files or built-ins, nor when no words were heard. Rewrite Notes from the Voice (with the setting off) restores them.

## 18. General upgrades (done)

- **Badges** (Core `Achievements`, worked out from `history.json`, nothing new stored): 15 badges (first song, 10/50
  finished, A, S, 25/100 combo, Hard, 5 songs, every sample song, 3/7-day streaks, practice, another key, song of the
  day). Stats shows the grid (locked ones say how to earn them); the results screen shows badges the run earned.
- **Toughest line** (Core `LineReport`): per-line accuracy of a full run; the results screen names the weakest line
  (3+ notes, under 85 %) and "Practice this line" starts a no-fail loop around it at 80 % speed (same difficulty
  and key; the old game screen closes before the new one opens).
- **Library:** favourites (swipe right or long-press a song; a Favourites section on top; `AppSettings.favoriteSongs`,
  built-ins as `builtin.<kind>`), and sorting your songs by title, recently played, most played or best score
  (Core `LibrarySort`, `AppSettings.librarySort`).
- **Song of the day** (Core `DailySong`): one built-in a day (steps 7 through the list, so never twice running), a
  Home card to play it, +50 XP for the first finish each day (`PlayerProgress`).

## 19. Game screen look (done)

- Lane: stage background with two slow glows (still with Reduce Motion), piano-roll rows (black-key semitones
  darker), a semitone ruler on the playhead, shaded notes with a dark outline (golden ones glint), the past dimmed
  behind the playhead and new notes fading in on the right, a "sing here" marker at the next note's pitch, shadowed
  rating pop-ups, and a song progress bar along the top.
- **Karaoke strip** under the lane (Core `KaraokeLines`): the line being sung, each word lighting up as it is sung
  with a gold wipe through the current one, and the next line (or the original script) underneath. Words are no
  longer drawn on the notes.
- Title card (song, artist, difficulty) during the start countdown; the countdown has a draining ring.
- HUD: glass score card with the grade so far and a glowing energy bar; the combo pill glows with the multiplier;
  glass pause button.

## 20. Word predictor (done)

- **Core `WordPredictor`**: an on-device statistical model (noisy channel + word-sequence model, decoded per line with
  Viterbi) that picks the most likely sung words from what the recogniser heard. Candidates per heard word, or two or
  three run together: the word, the recogniser's alternatives, what repeats of the line heard there, past corrections,
  words to know, sound-alike known words. Scores: pronunciation (sound key, spelling, recogniser confidence as
  log-odds), previous words (learned word/word-pair counts plus the rest of the song, leaving the line itself out),
  repeats (lines alike in words or tune vote), speed (syllables against notes sung and time), habits and words to know.
  A line changes only when the new reading wins by a margin; low-confidence words change more easily.
- **Core `WordModel`** (`word-model.json`): words to know, word/word-pair counts from lyrics the user adds and lines
  they correct (around each change only), and the recogniser's habits (heard → intended) from corrections and from
  lyrics matched against what was heard (`LyricListenMatcher.Result.misheard`). Size-capped, lenient decoding.
- **Recogniser alternatives**: `SFTranscriptionSegment.alternativeSubstrings`, `SpeechTranscriber.Result.alternatives`
  (aligned with Core `WordAlignment` / `HeardWordPicker.attachAlternatives`) and the other listening pass
  (`HeardWordPicker.withAlternatives`) are kept on each `HeardWord.alternatives`. Words to know are also recogniser
  hints. `SongTranscript.rawWords` keeps what was heard so "Improve Words" can predict again later.
- UI: Settings > Word predictor (toggle, Words to Know, learned counts, Forget What It Learned); song sheet "Improve
  Words" and the number of words fixed.

## 21. Notes from the sung words (done)

- Songs made from a recording get **one bar per sung word**, at the pitch the singer sings it (Core `WordNotes` over the
  separated voice's `PitchTrack`): steady words are one note carrying the word; melismas split into "~" notes that
  glide; words with no clear pitch borrow the nearest sung pitch, then a neighbour's, so no lyric is left without a bar.
- The voice's pitch is analysed with the notes (`VocalAnalysis.analyze`) and saved as `voice-pitch.json` (MIDI × 100),
  dropped when the voice track or backing changes. Older songs analyse it the first time words are put on notes.
- Used by listening (upload, Listen Again), Use Heard Words, Edit Heard Words, Improve Words, Rewrite Notes from the
  Voice, and lyrics timed by listening (each lyric word gets its bar). With "Notes only where words are sung" off,
  earlier notes outside the words are kept. Imported note files and built-ins are unchanged.
- **Fix (build 18):** a song where recognition heard only a few words no longer ends up with only those few notes.
  `WordNotes.song` measures how much of the singing the words cover (`coverage`); below 60 % (or with "Notes only
  where words are sung" off) the voice's own melody (`WordNotes.melody`) fills every sung part without words. The
  saved voice pitch now holds sung phrases only (`PitchTrack.sungOnly`; older tracks are analysed again), and the old
  placement path only leaves out wordless phrases when the words account for most of the song.

## 22. A trained voice split, and pitch over a whole recording (done)

The one thing that made the app not work: uploads whose singing was never found, so the lane showed lyrics with no
bar to sing, or notes that followed the backing track. Measured on the MUSDB18 test songs (6 songs that come with
their true isolated vocals), the old pipeline separated **nothing** (−1.8 dB voice over mix, i.e. no better than the
raw song) and pitched **7 %** of sung moments correctly. Both halves were broken, and fixing either alone barely
moved it.

- **Core `VoiceModel`** — Open-Unmix (Stöter, Uhlich, Liutkus & Mitsufuji 2019; MIT weights, `umx` vocals) ported to
  plain Swift over Core's `FFT`: 4096-point STFT, fc1 + tanh, three bidirectional LSTM layers, skip connection,
  fc2 + ReLU, fc3, then the mix's own phase for the rebuild, so voice + music still add back to the mix exactly.
  Weights ride along as the resource `voice-model.bin` (fp16, 18 MB, written by `scripts/make-voice-model.py` by
  hand), so **nothing is downloaded** and the app's only network call is still LRCLIB. `VoiceModel.Stream` runs a song
  10 s at a time with 1 s of context and a 0.25 s fade, so memory stays flat and seams can't click. Mono is fine: the
  model listens for a voice rather than for whatever sits in the middle of the stereo picture.
  `Step22VoiceModelTests` pins the mask against **golden values from the Python original**.
- **Core `SongPitchTracker`** — offline pYIN (Mauch & Dixon 2014) for a whole recorded voice: every dip of the YIN
  curve becomes a candidate with a probability, and a Viterbi pass picks the best path through candidates and "not
  singing" across the track (10 bins/semitone, gate −70 dBFS, 120 s pieces read with real audio at the seams). The
  live `PitchPipeline` stays what it is — a mic tracker, deliberately strict — and is no longer used for recordings.
- **Wired in:** `StemMaker` is one pass through the model (`Failure.noModel` replaces `.mono`); `VocalAnalysis` tracks
  the separated voice with `SongPitchTracker` and gates it with `VocalPrep.segments`; `PitchTrack.version` /
  `isCurrent` make every `voice-pitch.json` written before this analyse again, so old songs are not left on old pitch.
- **Deleted:** `StemSeparator`, `VocalGuide` and their tests. Centre extraction was measurably doing nothing.
- **Only sung parts become notes:** `VocalPrep.Configuration.sungNotes` gates the separated voice 12 dB below its
  own loud parts instead of the recognition path's generous 30 dB. Swept over six separated songs, 30 → 12 dB barely
  touches the share of each lyric line's time that carries a note (0.647 → 0.639, worst song unchanged) and takes
  notes left in the instrumental intros from 2.3 s to 0.4 s a song. The recognition path keeps the 30 dB default: a
  mumbled word is still a word.
- **`VoiceFocus.pitchTrack` now uses `SongPitchTracker`** too. Focusing on harmonics of a pitch the live tracker got
  wrong took the voice out along with the backing, which is the opposite of the point.
- **Numbers** (MUSDB18 test, mean): voice over mix −1.8 → **+4.6 dB**; sung moments pitched correctly 7 % → **49 %**.
  End to end through the shipped Swift code on six of the user's own songs, against their `.lrc` lines: lyric lines
  that get a note **0.880 → 0.984** (worst song 0.519 → 0.904), notes left in the instrumental intro **15.8 → 0.3**.
  The whole split-and-pitch runs at about 0.12× real time here, so roughly 20 s for a 3-minute song.

### Phone checklist
Separate a song that used to come out humming along with the music, then Rewrite Notes from the Voice; play it and
check a bar sits under the singing all the way through. Try a mono recording (it used to be refused). On an older
song, Separate Again then Rewrite Notes from the Voice.
