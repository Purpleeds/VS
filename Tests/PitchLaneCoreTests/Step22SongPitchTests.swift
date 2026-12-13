import XCTest
import PitchLaneCore

/// Step 22: pitch of a whole separated vocal track (pYIN), used to write a song's notes.
final class SongPitchTrackerTests: XCTestCase {
    private let rate = 16_000.0

    private func track(_ samples: [Float], _ change: ((inout SongPitchTracker.Configuration) -> Void)? = nil) -> SongPitchTracker.Result {
        var configuration = SongPitchTracker.Configuration()
        change?(&configuration)
        return SongPitchTracker.track(samples, configuration: configuration)
    }

    /// The MIDI of the sung frames in the middle of the track (the edges hold the path's warm-up).
    private func middle(_ result: SongPitchTracker.Result, from: Double = 0.3, to: Double = 0.9) -> [Double] {
        let frames = result.track.midi
        let lower = Int(Double(frames.count) * from), upper = Int(Double(frames.count) * to)
        return frames[lower..<upper].filter { $0 > 0 }.map(Double.init)
    }

    func testHoldsASteadyNoteInTune() {
        let result = track(SignalFactory.tone(.sawtooth, midi: 57, duration: 2, sampleRate: rate))
        let sung = middle(result)
        XCTAssertGreaterThan(Double(sung.count) / (0.6 * Double(result.track.midi.count)), 0.95)
        for midi in sung { XCTAssertEqual(midi, 57, accuracy: 0.2) }
        XCTAssertEqual(result.track.frameRate, 100, accuracy: 1e-9)
        XCTAssertEqual(result.track.midi.count, result.voicedProbability.count)
        XCTAssertGreaterThan(result.voicedProbability[result.voicedProbability.count / 2], 0.5)
    }

    func testFindsEveryNoteOfAScale() {
        // Eight notes, a quarter of a second each, as a singer would run up a scale.
        let steps: [Double] = [60, 62, 64, 65, 67, 69, 71, 72]
        let samples = SignalFactory.tone(.sawtooth, duration: 2, sampleRate: rate) { time in
            steps[min(steps.count - 1, Int(time / 0.25))]
        }
        let result = track(samples)
        for (index, expected) in steps.enumerated() {
            // The middle 60 % of each step, so note changes aren't counted.
            let from = 0.25 * Double(index) + 0.05, to = from + 0.15
            let sung = result.track.voiced(from: from, to: to)
            XCTAssertGreaterThan(sung.count, 10, "step \(expected)")
            let median = sung.map(\.midi).sorted()[sung.count / 2]
            XCTAssertEqual(median, expected, accuracy: 0.25, "step \(expected)")
        }
    }

    func testFollowsAGlide() {
        let samples = SignalFactory.tone(.sawtooth, duration: 2, sampleRate: rate) { 60 + 7 * $0 / 2 }
        let result = track(samples)
        for time in stride(from: 0.4, to: 1.8, by: 0.2) {
            let sung = result.track.voiced(from: time, to: time + 0.05)
            XCTAssertFalse(sung.isEmpty, "at \(time) s")
            XCTAssertEqual(sung.map(\.midi).reduce(0, +) / Double(sung.count), 60 + 7 * time / 2, accuracy: 0.6, "at \(time) s")
        }
    }

    func testQuietAndSilentPartsAreNotSung() {
        XCTAssertTrue(track([Float](repeating: 0, count: 16_000)).track.isEmpty)
        // Leftover music in a separated voice track sits far below the singing; it must not become notes.
        let faint = SignalFactory.tone(.sawtooth, midi: 50, duration: 1, sampleRate: rate, amplitude: 0.0001)
        XCTAssertTrue(track(faint).track.isEmpty)
        XCTAssertFalse(track(faint) { $0.silenceDBFS = -120 }.track.isEmpty)
    }

    func testGapsBetweenPhrasesStaySilent() {
        let phrase = SignalFactory.tone(.sawtooth, midi: 64, duration: 0.8, sampleRate: rate)
        let gap = [Float](repeating: 0, count: Int(rate * 0.8))
        let result = track(phrase + gap + phrase)
        XCTAssertGreaterThan(result.track.voiced(from: 0.2, to: 0.7).count, 40)
        XCTAssertTrue(result.track.voiced(from: 1.0, to: 1.4).isEmpty)
        XCTAssertGreaterThan(result.track.voiced(from: 1.9, to: 2.3).count, 30)
    }

    func testBreathyAndNoisySingingIsStillFound() {
        // A sung note under broadband noise at a similar level: the live pipeline gives up on this, the song
        // tracker should not, because the whole path is weighed at once.
        let note = SignalFactory.tone(.sawtooth, midi: 62, duration: 2, sampleRate: rate, amplitude: 0.1)
        let noise = SignalFactory.whiteNoise(duration: 2, sampleRate: rate, sigma: 0.02)
        let mixed = zip(note, noise).map { $0 + $1 }
        let sung = middle(track(mixed))
        XCTAssertGreaterThan(Double(sung.count) / (0.6 * 200), 0.9)
        let median = sung.sorted()[sung.count / 2]
        XCTAssertEqual(median, 62, accuracy: 0.3)
    }

    func testLongTracksAreCutIntoPiecesWithoutChangingTheAnswer() {
        let samples = SignalFactory.tone(.sawtooth, duration: 6, sampleRate: rate) { 60 + 5 * sin(2 * Double.pi * $0 / 6) }
        let whole = track(samples) { $0.pieceSeconds = 600 }
        let pieces = track(samples) { $0.pieceSeconds = 1; $0.seamSeconds = 1 }
        XCTAssertEqual(whole.track.midi.count, pieces.track.midi.count)
        var same = 0
        for (a, b) in zip(whole.track.midi, pieces.track.midi) where abs(a - b) < 0.2 { same += 1 }
        XCTAssertGreaterThan(Double(same) / Double(whole.track.midi.count), 0.98)
    }

    func testEmptyAndTinyInput() {
        XCTAssertTrue(SongPitchTracker.track([]).track.midi.isEmpty)
        XCTAssertTrue(SongPitchTracker.track([0, 0.5, -0.5]).track.midi.count <= 1)
    }

    func testProgressRunsFromStartToFinish() {
        var values: [Double] = []
        _ = SongPitchTracker.track(
            SignalFactory.tone(.sawtooth, midi: 60, duration: 3, sampleRate: rate),
            configuration: { var c = SongPitchTracker.Configuration(); c.pieceSeconds = 1; return c }()
        ) { values.append($0) }
        XCTAssertEqual(values.last, 1)
        XCTAssertEqual(values, values.sorted())
        XCTAssertGreaterThan(values.count, 2)
    }

    func testThresholdPriorIsAProperDistribution() {
        let probabilities = SongPitchTracker.betaProbabilities(thresholds: 100, a: 2, b: 18)
        XCTAssertEqual(probabilities.count, 100)
        XCTAssertEqual(probabilities.reduce(0, +), 1, accuracy: 1e-9)
        for value in probabilities { XCTAssertGreaterThanOrEqual(value, 0) }
        // Beta(2, 18) puts most of its weight on small thresholds.
        XCTAssertGreaterThan(probabilities[0..<20].reduce(0, +), 0.9)
    }

    func testDifferenceFunctionDipsAtThePeriod() {
        let samples = SignalFactory.sine(frequency: 200, duration: 0.1, sampleRate: rate)
        var out = [Double](repeating: 0, count: 161)
        SongPitchTracker.difference(samples, window: 512, maxPeriod: 160, into: &out)
        XCTAssertEqual(out[0], 1, accuracy: 1e-9)
        let period = Int((rate / 200).rounded()) // 80 samples
        var best = 1
        for tau in 2...160 where out[tau] < out[best] { best = tau }
        XCTAssertEqual(best, period, accuracy: 1)
        XCTAssertLessThan(out[period], 0.1)
    }

    func testAVoiceOverLeftoverBassKeepsTheVoice() {
        // A sung line over quiet bass the separator left behind, at frequencies that are not the voice's own
        // harmonics (a note the voice is a harmonic of could fairly be heard as the lower note).
        let voice = SignalFactory.tone(.sawtooth, duration: 2, sampleRate: rate, amplitude: 0.25) { 67 + ($0 < 1 ? 0 : 2) }
        let bass = zip(
            SignalFactory.tone(.sine, midi: 39, duration: 2, sampleRate: rate, amplitude: 0.03),
            SignalFactory.tone(.sine, midi: 46, duration: 2, sampleRate: rate, amplitude: 0.03)
        ).map { $0 + $1 }
        let result = track(zip(voice, bass).map { $0 + $1 })
        let first = result.track.voiced(from: 0.3, to: 0.9).map(\.midi)
        let second = result.track.voiced(from: 1.3, to: 1.9).map(\.midi)
        XCTAssertGreaterThan(first.count, 40)
        XCTAssertGreaterThan(second.count, 40)
        XCTAssertEqual(first.sorted()[first.count / 2], 67, accuracy: 0.3)
        XCTAssertEqual(second.sorted()[second.count / 2], 69, accuracy: 0.3)
    }
}
