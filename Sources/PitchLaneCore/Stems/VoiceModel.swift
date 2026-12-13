import Foundation

/// Splits a song into the singer's voice and everything else with the Open-Unmix network
/// (Stöter, Uhlich, Liutkus & Mitsufuji 2019, MIT licensed weights), run here in plain Swift.
///
/// It reads a spectrogram of the mix, predicts how much of each time-frequency point is voice, and keeps that
/// much of it. The centre extraction this replaces only ever guessed from stereo placement, so drums, bass and
/// keys stayed in the "voice" along with the singing (and a mono recording could not be split at all); this was
/// trained to tell them apart, and on the MUSDB18 test songs it lifts the voice about 6 dB clear of the rest of
/// the mix where the old one left it buried.
///
/// The weights ship with the app (`voice-model.bin`, 18 MB of halves, written by `scripts/make-voice-model.py`),
/// so nothing is downloaded and separation works with no network at all.
public final class VoiceModel: Sendable {
    public enum Failure: Error, Equatable {
        case missingFile
        case unreadable(String)
    }

    /// What the network was built for; read from the file rather than assumed.
    public struct Shape: Sendable, Equatable {
        public var sampleRate: Double
        public var fftSize: Int
        public var hop: Int
        public var bins: Int
        public var maxBin: Int
        public var channels: Int
        public var hidden: Int
        public var lstmHidden: Int
        public var layers: Int
    }

    /// One direction of one recurrent layer.
    private struct Recurrent {
        var inputWeights: [Float]   // 4h x inputSize, row major
        var stateWeights: [Float]   // 4h x h
        var bias: [Float]           // 4h
        var inputSize: Int
    }

    public let shape: Shape
    private let inputMean: [Float], inputScale: [Float]
    private let outputMean: [Float], outputScale: [Float]
    private let fc1: [Float], bn1Scale: [Float], bn1Shift: [Float]
    private let recurrentLayers: [[Recurrent]] // [layer][direction]
    private let fc2: [Float], bn2Scale: [Float], bn2Shift: [Float]
    private let fc3: [Float], bn3Scale: [Float], bn3Shift: [Float]
    private let window: [Float]
    private let fft: FFT

    // MARK: - Loading

    /// The weights' file name inside the app.
    public static let fileName = "voice-model.bin"

    /// The model that ships with the app.
    public static func bundled() throws -> VoiceModel {
        guard let url = bundledURL() else { throw Failure.missingFile }
        return try VoiceModel(contentsOf: url)
    }

    /// Finds the weights next to the running executable. Deliberately not `Bundle.module`, which traps when the
    /// resource bundle is missing: a packager that forgets to copy it should surface as `Failure.missingFile`, not
    /// as a crash on the phone. Looks in the bundle root and its resources, then in any `.bundle` / `.resources`
    /// directory beside them, so it finds the file whether SwiftPM's bundle came along whole or the packager
    /// flattened it into the app.
    public static func bundledURL() -> URL? {
        let manager = FileManager.default
        var roots: [URL] = [Bundle.main.bundleURL]
        if let resources = Bundle.main.resourceURL { roots.append(resources) }
        var seen = Set<String>()
        for root in roots where seen.insert(root.path).inserted {
            let direct = root.appendingPathComponent(fileName)
            if manager.fileExists(atPath: direct.path) { return direct }
            let entries = (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for entry in entries where entry.pathExtension == "bundle" || entry.pathExtension == "resources" {
                for inside in [entry.appendingPathComponent(fileName),
                               entry.appendingPathComponent("Contents/Resources").appendingPathComponent(fileName)]
                where manager.fileExists(atPath: inside.path) {
                    return inside
                }
            }
        }
        return nil
    }

    public convenience init(contentsOf url: URL) throws {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { throw Failure.missingFile }
        try self.init(data)
    }

    public init(_ data: Data) throws {
        let headerSize = 8 + 9 * 4
        let bytes = [UInt8](data)
        guard bytes.count > headerSize, bytes.prefix(8).elementsEqual("PLVOICE1".utf8) else {
            throw Failure.unreadable("not a voice model")
        }
        var fields: [Int] = []
        for i in 0..<9 {
            let at = 8 + i * 4
            var value: UInt32 = 0
            for b in 0..<4 { value |= UInt32(bytes[at + b]) << (8 * b) }
            fields.append(Int(value))
        }
        shape = Shape(
            sampleRate: Double(fields[0]), fftSize: fields[1], hop: fields[2], bins: fields[3], maxBin: fields[4],
            channels: fields[5], hidden: fields[6], lstmHidden: fields[7], layers: fields[8]
        )
        let s = shape
        guard s.fftSize > 1, s.bins == s.fftSize / 2 + 1, s.maxBin > 0, s.maxBin <= s.bins, s.channels == 2,
              s.hidden > 0, s.lstmHidden > 0, s.layers > 0, s.hop > 0, s.sampleRate > 0
        else { throw Failure.unreadable("unexpected shape") }

        // Everything after the header is one long run of halves, in the order make-voice-model.py wrote them.
        var values = VoiceModel.halves(bytes[headerSize...])
        var cursor = 0
        func take(_ count: Int, _ what: String) throws -> [Float] {
            guard count >= 0, cursor + count <= values.count else { throw Failure.unreadable("\(what) is cut short") }
            defer { cursor += count }
            return Array(values[cursor..<(cursor + count)])
        }
        inputMean = try take(s.maxBin, "input mean")
        inputScale = try take(s.maxBin, "input scale")
        outputMean = try take(s.bins, "output mean")
        outputScale = try take(s.bins, "output scale")
        fc1 = try take(s.hidden * s.channels * s.maxBin, "first layer")
        bn1Scale = try take(s.hidden, "first scale")
        bn1Shift = try take(s.hidden, "first shift")
        var layers: [[Recurrent]] = []
        for layer in 0..<s.layers {
            var directions: [Recurrent] = []
            let inputSize = layer == 0 ? s.hidden : 2 * s.lstmHidden
            for _ in 0..<2 {
                directions.append(Recurrent(
                    inputWeights: try take(4 * s.lstmHidden * inputSize, "layer \(layer) input"),
                    stateWeights: try take(4 * s.lstmHidden * s.lstmHidden, "layer \(layer) state"),
                    bias: try take(4 * s.lstmHidden, "layer \(layer) bias"),
                    inputSize: inputSize
                ))
            }
            layers.append(directions)
        }
        recurrentLayers = layers
        fc2 = try take(s.hidden * 2 * s.hidden, "second layer")
        bn2Scale = try take(s.hidden, "second scale")
        bn2Shift = try take(s.hidden, "second shift")
        fc3 = try take(s.bins * s.channels * s.hidden, "third layer")
        bn3Scale = try take(s.bins * s.channels, "third scale")
        bn3Shift = try take(s.bins * s.channels, "third shift")
        guard cursor == values.count else { throw Failure.unreadable("\(values.count - cursor) numbers left over") }
        values = []
        // Periodic Hann, the window the weights were trained with (the converter checks it).
        window = (0..<s.fftSize).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(s.fftSize))) }
        fft = FFT(size: s.fftSize)
    }

    /// How many spectrogram frames a piece of this length has.
    public static func frameCount(length: Int, hop: Int) -> Int { 1 + max(0, length) / hop }

    /// The mix's magnitude spectrogram, `frames x channels x bins`, the network's input.
    public func magnitudes(left: [Float], right: [Float]) -> (values: [Float], frames: Int) {
        let s = shape
        let length = min(left.count, right.count)
        guard length > 0 else { return ([], 0) }
        let frames = VoiceModel.frameCount(length: length, hop: s.hop)
        var real = [Float](repeating: 0, count: s.fftSize), imag = real
        var values = [Float](repeating: 0, count: frames * s.channels * s.bins)
        for frame in 0..<frames {
            for channel in 0..<s.channels {
                let source = channel == 0 ? left : right
                let start = frame * s.hop - s.fftSize / 2
                for k in 0..<s.fftSize {
                    real[k] = source[reflect(start + k, count: length)] * window[k]
                    imag[k] = 0
                }
                transform(&real, &imag, forward: true)
                let base = (frame * s.channels + channel) * s.bins
                for bin in 0..<s.bins {
                    values[base + bin] = (real[bin] * real[bin] + imag[bin] * imag[bin]).squareRoot()
                }
            }
        }
        return (values, frames)
    }

    /// IEEE half-precision numbers as Float, without needing Float16 (which not every platform has).
    public static func halves(_ bytes: ArraySlice<UInt8>) -> [Float] {
        let values = Array(bytes)
        var out = [Float](repeating: 0, count: values.count / 2)
        for i in 0..<out.count {
            out[i] = half(UInt16(values[2 * i]) | (UInt16(values[2 * i + 1]) << 8))
        }
        return out
    }

    public static func half(_ bits: UInt16) -> Float {
        let sign: Float = (bits & 0x8000) == 0 ? 1 : -1
        let exponent = Int((bits >> 10) & 0x1F)
        let fraction = Float(bits & 0x3FF)
        if exponent == 0 { return sign * fraction * 5.960_464_5e-8 }   // subnormal, 2^-24 a step
        if exponent == 31 { return fraction == 0 ? sign * .infinity : .nan }
        return sign * (1 + fraction / 1024) * Float(exp2(Double(exponent - 15)))
    }

    // MARK: - One piece

    /// The singer's voice in `left`/`right`, which should be a piece of a song at `shape.sampleRate`.
    /// The whole piece is held in memory and read both forwards and backwards, so keep pieces short
    /// (`Stream` cuts a song up for you).
    public func voice(left: [Float], right: [Float]) -> (left: [Float], right: [Float]) {
        let s = shape
        let length = min(left.count, right.count)
        guard length > 0 else { return ([], []) }
        let frames = VoiceModel.frameCount(length: length, hop: s.hop)
        var realL = [Float](repeating: 0, count: s.fftSize), imagL = realL
        var realR = realL, imagR = realL
        var spectra = [Float](repeating: 0, count: frames * s.bins * 4)   // frame, bin, [reL, imL, reR, imR]
        var magnitude = [Float](repeating: 0, count: frames * s.channels * s.bins)
        for frame in 0..<frames {
            let start = frame * s.hop - s.fftSize / 2
            for k in 0..<s.fftSize {
                let index = reflect(start + k, count: length)
                realL[k] = left[index] * window[k]
                realR[k] = right[index] * window[k]
                imagL[k] = 0
                imagR[k] = 0
            }
            transform(&realL, &imagL, forward: true)
            transform(&realR, &imagR, forward: true)
            for bin in 0..<s.bins {
                let base = (frame * s.bins + bin) * 4
                spectra[base] = realL[bin]
                spectra[base + 1] = imagL[bin]
                spectra[base + 2] = realR[bin]
                spectra[base + 3] = imagR[bin]
                magnitude[(frame * s.channels) * s.bins + bin] =
                    (realL[bin] * realL[bin] + imagL[bin] * imagL[bin]).squareRoot()
                magnitude[(frame * s.channels + 1) * s.bins + bin] =
                    (realR[bin] * realR[bin] + imagR[bin] * imagR[bin]).squareRoot()
            }
        }
        let mask = predict(magnitude: magnitude, frames: frames)
        // Rebuild the voice from the mix's own spectrum, scaled by the mask.
        let padded = length + 2 * s.fftSize
        var voiceL = [Float](repeating: 0, count: padded), voiceR = voiceL
        var norm = [Float](repeating: 0, count: padded)
        for frame in 0..<frames {
            for k in 0..<s.fftSize { realL[k] = 0; imagL[k] = 0; realR[k] = 0; imagR[k] = 0 }
            for bin in 0..<s.bins {
                let base = (frame * s.bins + bin) * 4
                let gainL = mask[(frame * s.channels) * s.bins + bin]
                let gainR = mask[(frame * s.channels + 1) * s.bins + bin]
                realL[bin] = spectra[base] * gainL
                imagL[bin] = spectra[base + 1] * gainL
                realR[bin] = spectra[base + 2] * gainR
                imagR[bin] = spectra[base + 3] * gainR
                if bin > 0 && bin < s.bins - 1 {
                    realL[s.fftSize - bin] = realL[bin]
                    imagL[s.fftSize - bin] = -imagL[bin]
                    realR[s.fftSize - bin] = realR[bin]
                    imagR[s.fftSize - bin] = -imagR[bin]
                }
            }
            transform(&realL, &imagL, forward: false)
            transform(&realR, &imagR, forward: false)
            let offset = frame * s.hop - s.fftSize / 2 + s.fftSize
            for k in 0..<s.fftSize {
                let at = offset + k
                guard at >= 0, at < padded else { continue }
                voiceL[at] += realL[k] * window[k]
                voiceR[at] += realR[k] * window[k]
                norm[at] += window[k] * window[k]
            }
        }
        var outL = [Float](repeating: 0, count: length), outR = outL
        for i in 0..<length {
            let at = i + s.fftSize
            let scale: Float = norm[at] > 1e-8 ? 1 / norm[at] : 0
            outL[i] = voiceL[at] * scale
            outR[i] = voiceR[at] * scale
        }
        return (outL, outR)
    }

    /// How much of each time-frequency point is voice: `frames x channels x bins`, never below zero.
    public func predict(magnitude: [Float], frames: Int) -> [Float] {
        let s = shape
        let inputs = s.channels * s.maxBin
        var hidden = [Float](repeating: 0, count: frames * s.hidden)
        var scaled = [Float](repeating: 0, count: inputs)
        for frame in 0..<frames {
            for channel in 0..<s.channels {
                let source = (frame * s.channels + channel) * s.bins
                for bin in 0..<s.maxBin {
                    scaled[channel * s.maxBin + bin] = (magnitude[source + bin] + inputMean[bin]) * inputScale[bin]
                }
            }
            multiply(fc1, rows: s.hidden, columns: inputs, by: scaled, into: &hidden, at: frame * s.hidden)
            for h in 0..<s.hidden {
                hidden[frame * s.hidden + h] = tanhf(hidden[frame * s.hidden + h] * bn1Scale[h] + bn1Shift[h])
            }
        }
        // Three two-way recurrent layers over the whole piece.
        var state = hidden
        for layer in recurrentLayers {
            var next = [Float](repeating: 0, count: frames * 2 * s.lstmHidden)
            for (direction, recurrent) in layer.enumerated() {
                run(recurrent, over: state, frames: frames, backwards: direction == 1, into: &next,
                    stride: 2 * s.lstmHidden, offset: direction * s.lstmHidden)
            }
            state = next
        }
        // The skip connection back to the first layer, then the last two layers.
        var mask = [Float](repeating: 0, count: frames * s.channels * s.bins)
        var joined = [Float](repeating: 0, count: s.hidden + 2 * s.lstmHidden)
        var middle = [Float](repeating: 0, count: s.hidden)
        var wide = [Float](repeating: 0, count: s.channels * s.bins)
        for frame in 0..<frames {
            for h in 0..<s.hidden { joined[h] = hidden[frame * s.hidden + h] }
            for h in 0..<(2 * s.lstmHidden) { joined[s.hidden + h] = state[frame * 2 * s.lstmHidden + h] }
            multiply(fc2, rows: s.hidden, columns: joined.count, by: joined, into: &middle, at: 0)
            for h in 0..<s.hidden { middle[h] = max(0, middle[h] * bn2Scale[h] + bn2Shift[h]) }
            multiply(fc3, rows: s.channels * s.bins, columns: s.hidden, by: middle, into: &wide, at: 0)
            for channel in 0..<s.channels {
                for bin in 0..<s.bins {
                    let index = channel * s.bins + bin
                    let value = (wide[index] * bn3Scale[index] + bn3Shift[index]) * outputScale[bin] + outputMean[bin]
                    mask[(frame * s.channels + channel) * s.bins + bin] = max(0, value)
                }
            }
        }
        return mask
    }

    /// One direction of one recurrent layer over every frame.
    private func run(
        _ recurrent: Recurrent, over input: [Float], frames: Int, backwards: Bool, into out: inout [Float],
        stride: Int, offset: Int
    ) {
        let h = shape.lstmHidden
        var cell = [Float](repeating: 0, count: h)
        var state = [Float](repeating: 0, count: h)
        var gates = [Float](repeating: 0, count: 4 * h)
        var fromState = [Float](repeating: 0, count: 4 * h)
        var slice = [Float](repeating: 0, count: recurrent.inputSize)
        for step in 0..<frames {
            let frame = backwards ? frames - 1 - step : step
            for k in 0..<recurrent.inputSize { slice[k] = input[frame * recurrent.inputSize + k] }
            multiply(recurrent.inputWeights, rows: 4 * h, columns: recurrent.inputSize, by: slice, into: &gates, at: 0)
            multiply(recurrent.stateWeights, rows: 4 * h, columns: h, by: state, into: &fromState, at: 0)
            for g in 0..<(4 * h) { gates[g] += fromState[g] + recurrent.bias[g] }
            for k in 0..<h {
                let keep = sigmoid(gates[h + k])
                let take = sigmoid(gates[k]) * tanhf(gates[2 * h + k])
                cell[k] = keep * cell[k] + take
                state[k] = sigmoid(gates[3 * h + k]) * tanhf(cell[k])
                out[frame * stride + offset + k] = state[k]
            }
        }
    }

    private func transform(_ real: inout [Float], _ imag: inout [Float], forward: Bool) {
        real.withUnsafeMutableBufferPointer { r in
            imag.withUnsafeMutableBufferPointer { i in
                if forward {
                    fft.forward(real: r.baseAddress!, imag: i.baseAddress!)
                } else {
                    fft.inverse(real: r.baseAddress!, imag: i.baseAddress!)
                }
            }
        }
    }

    @inline(__always)
    private func sigmoid(_ x: Float) -> Float { 1 / (1 + expf(-x)) }

    /// out[at ..< at + rows] = weights (rows x columns, row major) times vector.
    private func multiply(
        _ weights: [Float], rows: Int, columns: Int, by vector: [Float], into out: inout [Float], at: Int
    ) {
        weights.withUnsafeBufferPointer { w in
            vector.withUnsafeBufferPointer { v in
                out.withUnsafeMutableBufferPointer { o in
                    let blocks = columns / 4
                    for row in 0..<rows {
                        let base = w.baseAddress! + row * columns
                        var sum = SIMD4<Float>(repeating: 0)
                        for block in 0..<blocks {
                            let at4 = block * 4
                            sum += SIMD4<Float>(base[at4], base[at4 + 1], base[at4 + 2], base[at4 + 3])
                                * SIMD4<Float>(v[at4], v[at4 + 1], v[at4 + 2], v[at4 + 3])
                        }
                        var total = sum.sum()
                        for k in (blocks * 4)..<columns { total += base[k] * v[k] }
                        o[at + row] = total
                    }
                }
            }
        }
    }

    /// Index into the piece, mirrored at its ends like the network's own padding.
    @inline(__always)
    private func reflect(_ index: Int, count: Int) -> Int {
        guard count > 1 else { return 0 }
        var i = index
        if i < 0 { i = -i }
        if i >= count { i = 2 * (count - 1) - i }
        return min(max(0, i), count - 1)
    }

    // MARK: - A whole song

    /// Feeds a song through the model a piece at a time: hand it blocks of samples, take finished voice and
    /// music out, then `finish()`. Memory stays flat however long the song is,
    /// and consecutive pieces are faded across so no seam can click.
    public final class Stream {
        public struct Output: Sendable, Equatable {
            public var vocalsLeft: [Float] = []
            public var vocalsRight: [Float] = []
            public var musicLeft: [Float] = []
            public var musicRight: [Float] = []

            public var count: Int { vocalsLeft.count }
        }

        private let model: VoiceModel
        private let step: Int      // samples each piece contributes
        private let context: Int   // samples of a neighbouring piece read for context
        private let fade: Int
        private var left: [Float] = []
        private var right: [Float] = []
        /// Index in the song of `left[0]`.
        private var bufferStart = 0
        /// Samples emitted so far.
        private var emitted = 0
        private var tailLeft: [Float] = []
        private var tailRight: [Float] = []

        /// `contextSeconds` of the neighbouring audio is read either side of a piece and thrown away, so the
        /// network does not start cold at a seam; the pieces are then faded across `fadeSeconds`.
        public init(model: VoiceModel, pieceSeconds: Double = 10, contextSeconds: Double = 1, fadeSeconds: Double = 0.25) {
            self.model = model
            let hop = model.shape.hop
            step = max(4, Int(pieceSeconds * model.shape.sampleRate) / hop) * hop
            context = max(1, Int(contextSeconds * model.shape.sampleRate) / hop) * hop
            fade = max(1, Int(fadeSeconds * model.shape.sampleRate) / hop) * hop
        }

        /// How far behind the input the output runs.
        public var latency: Int { 0 }

        public func process(left newLeft: [Float], right newRight: [Float]) -> Output {
            left.append(contentsOf: newLeft)
            right.append(contentsOf: newRight)
            return drain(finishing: false)
        }

        public func finish() -> Output {
            var output = drain(finishing: true)
            left = []
            right = []
            tailLeft = []
            tailRight = []
            if output.vocalsLeft.isEmpty {
                output.musicLeft = []
                output.musicRight = []
            }
            return output
        }

        private func drain(finishing: Bool) -> Output {
            var output = Output()
            while true {
                let pieceStart = emitted
                let wanted = pieceStart + step + fade + context - bufferStart
                let available = min(left.count, right.count)
                if !finishing && available < wanted { break }
                if finishing && available <= pieceStart - bufferStart { break }
                let from = max(0, pieceStart - context)
                let to = min(bufferStart + available, pieceStart + step + fade + context)
                guard to > pieceStart else { break }
                let voice = model.voice(
                    left: Array(left[(from - bufferStart)..<(to - bufferStart)]),
                    right: Array(right[(from - bufferStart)..<(to - bufferStart)])
                )
                let keepEnd = min(to, pieceStart + step)
                var pieceVocalsL = [Float](repeating: 0, count: keepEnd - pieceStart)
                var pieceVocalsR = pieceVocalsL
                for i in pieceStart..<keepEnd {
                    let k = i - from
                    var l = voice.left[k], r = voice.right[k]
                    let into = i - pieceStart
                    if into < tailLeft.count {
                        let gain = Float(into + 1) / Float(fade + 1)
                        l = tailLeft[into] * (1 - gain) + l * gain
                        r = tailRight[into] * (1 - gain) + r * gain
                    }
                    pieceVocalsL[into] = l
                    pieceVocalsR[into] = r
                }
                // What the next piece will fade in over.
                tailLeft = []
                tailRight = []
                if keepEnd < to {
                    let overlapEnd = min(to, keepEnd + fade)
                    for i in keepEnd..<overlapEnd {
                        tailLeft.append(voice.left[i - from])
                        tailRight.append(voice.right[i - from])
                    }
                }
                for i in pieceStart..<keepEnd {
                    let k = i - bufferStart
                    output.vocalsLeft.append(pieceVocalsL[i - pieceStart])
                    output.vocalsRight.append(pieceVocalsR[i - pieceStart])
                    output.musicLeft.append(left[k] - pieceVocalsL[i - pieceStart])
                    output.musicRight.append(right[k] - pieceVocalsR[i - pieceStart])
                }
                emitted = keepEnd
                // Drop samples no later piece will need.
                let keepFrom = max(0, emitted - context)
                if keepFrom > bufferStart {
                    left.removeFirst(keepFrom - bufferStart)
                    right.removeFirst(keepFrom - bufferStart)
                    bufferStart = keepFrom
                }
                if keepEnd >= to { break }
            }
            return output
        }
    }
}
