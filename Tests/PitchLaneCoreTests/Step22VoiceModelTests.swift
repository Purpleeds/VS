import XCTest
import PitchLaneCore

/// Step 22: the trained voice/music split that replaces centre extraction.
///
/// Running the network is heavy, and `swift test` also runs unencumbered by optimisation, so these tests use
/// fractions of a second of audio. What they are really guarding is that the weights are read in the right
/// order and the maths matches the model they came from: `testMaskMatchesTheModelItWasConvertedFrom` holds
/// numbers taken from the Python original, so any mistake in a layer, a layout or the half conversion shows up.
final class VoiceModelTests: XCTestCase {
    /// Loaded once: the file is 18 MB.
    private static let shared: VoiceModel? = try? VoiceModel.bundled()

    private func model() throws -> VoiceModel {
        try XCTUnwrap(VoiceModelTests.shared, "the bundled voice model should load")
    }

    /// The exact signal the Python reference was run on, so the numbers below can be compared.
    private func reference(_ count: Int = 8192) -> (left: [Float], right: [Float]) {
        var left = [Float](repeating: 0, count: count), right = left
        for i in 0..<count {
            left[i] = Float(0.3 * sin(2 * Double.pi * 220 * Double(i) / 44_100))
            right[i] = Float(0.2 * sin(2 * Double.pi * 330 * Double(i) / 44_100 + 0.5))
        }
        return (left, right)
    }

    func testShipsWithTheAppAndSaysWhatItIs() throws {
        let shape = try model().shape
        XCTAssertEqual(shape.sampleRate, 44_100)
        XCTAssertEqual(shape.fftSize, 4096)
        XCTAssertEqual(shape.hop, 1024)
        XCTAssertEqual(shape.bins, 2049)
        XCTAssertEqual(shape.maxBin, 1487)
        XCTAssertEqual(shape.channels, 2)
        XCTAssertEqual(shape.hidden, 512)
        XCTAssertEqual(shape.lstmHidden, 256)
        XCTAssertEqual(shape.layers, 3)
    }

    func testHalvesAreReadCorrectly() {
        XCTAssertEqual(VoiceModel.half(0x0000), 0)
        XCTAssertEqual(VoiceModel.half(0x3C00), 1)
        XCTAssertEqual(VoiceModel.half(0xBC00), -1)
        XCTAssertEqual(VoiceModel.half(0x4000), 2)
        XCTAssertEqual(VoiceModel.half(0x3555), 0.333_25, accuracy: 1e-5)
        XCTAssertEqual(VoiceModel.half(0x7BFF), 65_504)
        XCTAssertEqual(VoiceModel.half(0x0001), 5.960_464_5e-8, accuracy: 1e-14)
        XCTAssertEqual(VoiceModel.half(0x8000), 0)
        XCTAssertEqual(VoiceModel.half(0x7C00), .infinity)
        XCTAssertTrue(VoiceModel.half(0x7E00).isNaN)
        XCTAssertEqual(VoiceModel.halves([0x00, 0x3C, 0x00, 0xC0]), [1, -2])
        XCTAssertEqual(VoiceModel.halves([0x00]), [])
    }

    func testRubbishFilesAreRefusedRatherThanTrusted() {
        XCTAssertThrowsError(try VoiceModel(Data()))
        XCTAssertThrowsError(try VoiceModel(Data(repeating: 7, count: 500)))
        var short = Data("PLVOICE1".utf8)
        for value: UInt32 in [44_100, 4096, 1024, 2049, 1487, 2, 512, 256, 3] {
            withUnsafeBytes(of: value.littleEndian) { short.append(contentsOf: $0) }
        }
        short.append(contentsOf: [UInt8](repeating: 0, count: 64))
        XCTAssertThrowsError(try VoiceModel(short)) { error in
            guard case VoiceModel.Failure.unreadable = error else { return XCTFail("expected unreadable, got \(error)") }
        }
    }

    func testSpectrogramHasAFrameEveryHop() throws {
        let model = try model()
        XCTAssertEqual(VoiceModel.frameCount(length: 8192, hop: 1024), 9)
        XCTAssertEqual(VoiceModel.frameCount(length: 1, hop: 1024), 1)
        let signal = reference()
        let spectrogram = model.magnitudes(left: signal.left, right: signal.right)
        XCTAssertEqual(spectrogram.frames, 9)
        XCTAssertEqual(spectrogram.values.count, 9 * 2 * 2049)
        // A 220 Hz tone on the left: bin 220 / (44100 / 4096) is about 20.
        let frame = 4
        let left = Array(spectrogram.values[(frame * 2) * 2049..<((frame * 2) + 1) * 2049])
        let right = Array(spectrogram.values[((frame * 2) + 1) * 2049..<((frame * 2) + 2) * 2049])
        XCTAssertEqual(left.firstIndex(of: left.max()!), 20)
        XCTAssertEqual(right.firstIndex(of: right.max()!), 31)
        XCTAssertTrue(model.magnitudes(left: [], right: []).values.isEmpty)
    }

    /// Numbers from the Python model the weights came from, on the signal above.
    func testMaskMatchesTheModelItWasConvertedFrom() throws {
        let model = try model()
        let signal = reference()
        let spectrogram = model.magnitudes(left: signal.left, right: signal.right)
        let mask = model.predict(magnitude: spectrogram.values, frames: spectrogram.frames)
        XCTAssertEqual(mask.count, 9 * 2 * 2049)
        func value(frame: Int, channel: Int, bin: Int) -> Float { mask[(frame * 2 + channel) * 2049 + bin] }
        XCTAssertEqual(value(frame: 0, channel: 0, bin: 20), 0, accuracy: 1e-4)
        XCTAssertEqual(value(frame: 2, channel: 1, bin: 30), 0, accuracy: 1e-4)
        XCTAssertEqual(value(frame: 4, channel: 0, bin: 100), 0.225_711, accuracy: 2e-3)
        XCTAssertEqual(value(frame: 4, channel: 1, bin: 500), 0.548_569, accuracy: 2e-3)
        XCTAssertEqual(value(frame: 7, channel: 0, bin: 1000), 0.334_862, accuracy: 2e-3)
        XCTAssertEqual(mask.reduce(0, +) / Float(mask.count), 0.256_758, accuracy: 2e-3)
        for value in mask { XCTAssertGreaterThanOrEqual(value, 0) }
    }

    func testVoiceAndMusicAddBackUpToTheSong() throws {
        let model = try model()
        let signal = reference(11_025)
        let voice = model.voice(left: signal.left, right: signal.right)
        XCTAssertEqual(voice.left.count, 11_025)
        XCTAssertEqual(voice.right.count, 11_025)
        // The split is a gain on the song's own spectrum, so the voice can never be louder than the song.
        let voiceRMS = SignalFactory.rms(voice.left[0..<11_025])
        XCTAssertLessThan(voiceRMS, SignalFactory.rms(signal.left[0..<11_025]))
        XCTAssertTrue(voice.left.allSatisfy { $0.isFinite })
        let stream = VoiceModel.Stream(model: model, pieceSeconds: 0.1, contextSeconds: 0.05, fadeSeconds: 0.03)
        var output = stream.process(left: signal.left, right: signal.right)
        let last = stream.finish()
        output.vocalsLeft += last.vocalsLeft
        output.vocalsRight += last.vocalsRight
        output.musicLeft += last.musicLeft
        output.musicRight += last.musicRight
        XCTAssertEqual(output.vocalsLeft.count, 11_025)
        XCTAssertEqual(output.musicLeft.count, 11_025)
        for i in 0..<11_025 {
            XCTAssertEqual(output.vocalsLeft[i] + output.musicLeft[i], signal.left[i], accuracy: 1e-5)
            XCTAssertEqual(output.vocalsRight[i] + output.musicRight[i], signal.right[i], accuracy: 1e-5)
        }
    }

    func testStreamingGivesBackEverySampleItWasGiven() throws {
        let model = try model()
        let signal = reference(9_000)
        let stream = VoiceModel.Stream(model: model, pieceSeconds: 0.05, contextSeconds: 0.03, fadeSeconds: 0.02)
        var count = 0
        var index = 0
        while index < 9_000 {
            let end = min(9_000, index + 1_000)
            count += stream.process(left: Array(signal.left[index..<end]), right: Array(signal.right[index..<end])).count
            index = end
        }
        count += stream.finish().count
        XCTAssertEqual(count, 9_000)
        XCTAssertEqual(VoiceModel.Stream(model: model).finish().count, 0)
    }

    func testNothingInNothingOut() throws {
        let model = try model()
        let voice = model.voice(left: [], right: [])
        XCTAssertTrue(voice.left.isEmpty)
        XCTAssertTrue(voice.right.isEmpty)
        XCTAssertTrue(model.predict(magnitude: [], frames: 0).isEmpty)
    }
}
