import Foundation

/// Pitch of a whole recorded voice (a separated vocal track), for writing a song's notes. Probabilistic YIN (pYIN,
/// Mauch & Dixon 2014): every dip of the YIN curve becomes a pitch candidate with a probability, and a hidden Markov
/// model picks the most likely path through the candidates (and through "not singing") for the whole song at once.
///
/// Unlike the live `PitchPipeline` (one threshold, strict confidence, so the cursor never jumps), this keeps quiet,
/// breathy and fast singing: a frame is sung when the path says so, not when one frame alone is certain.
/// Offline only (needs the whole track); 16 kHz mono in, 100 frames per second out.
public enum SongPitchTracker {
    public struct Configuration: Sendable, Equatable {
        public var sampleRate = 16_000.0
        /// Analysis frame (samples); the YIN window is half of it.
        public var frameLength = 1024
        /// 160 samples at 16 kHz = 100 frames per second.
        public var hop = 160
        /// C2 ... C6, like the live pitch range.
        public var minFrequency = 65.406
        public var maxFrequency = 1_046.5
        /// Pitch states per semitone (10 = 10 cents).
        public var binsPerSemitone = 10
        /// YIN thresholds tried per frame and the beta(2, 18) prior over them (pYIN defaults).
        public var thresholds = 100
        public var betaA = 2
        public var betaB = 18
        /// Earlier (higher-pitched) dips are preferred among those under a threshold.
        public var boltzmann = 2.0
        /// Weight given to the deepest dip when no dip goes under a threshold.
        public var noTroughProbability = 0.01
        /// Fastest pitch change the path may make, in octaves per second.
        public var maxOctavesPerSecond = 35.92
        /// Chance per frame of switching between singing and not singing.
        public var switchProbability = 0.01
        /// Frames quieter than this (dB below full scale) are not singing: separated vocals keep faint leftovers of
        /// the music between lines, and those must never become notes.
        public var silenceDBFS = -70.0
        /// The track is tracked in pieces of this many seconds so memory stays flat on long songs; `seamSeconds` of
        /// each piece's edges overlap the next and are thrown away, well beyond how far the path's memory reaches.
        public var pieceSeconds = 120.0
        public var seamSeconds = 3.0

        public init() {}

        var framesPerSecond: Double { sampleRate / Double(hop) }
        var window: Int { frameLength / 2 }
        var minPeriod: Int { max(1, Int((sampleRate / maxFrequency).rounded(.down))) }
        var maxPeriod: Int { min(Int((sampleRate / minFrequency).rounded(.up)), frameLength - window - 1) }
        var pitchBins: Int { Int((12 * Double(binsPerSemitone) * log2(maxFrequency / minFrequency)).rounded(.down)) + 1 }
        var minMIDI: Double { 69 + 12 * log2(minFrequency / 440) }
    }

    public struct Result: Sendable {
        /// Fractional MIDI per frame (0 = not sung), at `configuration.framesPerSecond`, starting at 0 s.
        public var track: PitchTrack
        /// How likely each frame holds a pitch at all (before the path is chosen), 0...1.
        public var voicedProbability: [Float]
    }

    /// Runs the whole track. `progress` gets 0...1 now and then (from the calling thread).
    public static func track(
        _ samples: [Float], configuration: Configuration = Configuration(), progress: ((Double) -> Void)? = nil
    ) -> Result {
        let c = configuration
        let total = samples.isEmpty ? 0 : 1 + samples.count / c.hop
        guard total > 0, c.maxPeriod > c.minPeriod + 2 else {
            return Result(track: PitchTrack(frameRate: c.framesPerSecond, start: 0, midi: []), voicedProbability: [])
        }
        var midi = [Float](repeating: 0, count: total)
        var voicedProbability = [Float](repeating: 0, count: total)
        let piece = max(1, Int(c.pieceSeconds * c.framesPerSecond))
        let seam = max(0, Int(c.seamSeconds * c.framesPerSecond))
        var keepStart = 0
        while keepStart < total {
            let keepEnd = min(total, keepStart + piece)
            let from = max(0, keepStart - seam), to = min(total, keepEnd + seam)
            let run = run(samples, frames: from..<to, configuration: c) { inside in
                progress?((Double(keepStart) + inside * Double(keepEnd - keepStart)) / Double(total))
            }
            for f in keepStart..<keepEnd {
                midi[f] = run.midi[f - from]
                voicedProbability[f] = run.voiced[f - from]
            }
            keepStart = keepEnd
        }
        progress?(1)
        return Result(
            track: PitchTrack(frameRate: c.framesPerSecond, start: 0, midi: midi), voicedProbability: voicedProbability
        )
    }

    /// One piece of the track, with `frames` as indices into the whole song (so piece edges read real audio).
    private static func run(
        _ samples: [Float], frames range: Range<Int>, configuration c: Configuration, progress: (Double) -> Void
    ) -> (midi: [Float], voiced: [Float]) {
        let frames = range.count
        let bins = c.pitchBins
        let thresholds = (1...c.thresholds).map { Double($0) / Double(c.thresholds) }
        let betaProbs = betaProbabilities(thresholds: c.thresholds, a: c.betaA, b: c.betaB)
        let path = Viterbi(bins: bins, configuration: c, frames: frames)
        var voicedProbability = [Float](repeating: 0, count: frames)
        var frame = [Float](repeating: 0, count: c.frameLength)
        var yin = [Double](repeating: 0, count: c.maxPeriod + 1)
        var observation = [Double](repeating: 0, count: bins)
        let silence = pow(10, c.silenceDBFS / 10) // mean square
        let half = c.frameLength / 2

        for index in 0..<frames {
            // Centred frame, zero padded at the song's edges.
            let start = (range.lowerBound + index) * c.hop - half
            for k in 0..<c.frameLength {
                let s = start + k
                frame[k] = (s >= 0 && s < samples.count) ? samples[s] : 0
            }
            for b in 0..<bins { observation[b] = 0 }
            var energy = 0.0
            for k in 0..<c.frameLength { energy += Double(frame[k] * frame[k]) }
            if energy / Double(c.frameLength) >= silence {
                difference(frame, window: c.window, maxPeriod: c.maxPeriod, into: &yin)
                candidates(
                    yin, configuration: c, thresholds: thresholds, betaProbs: betaProbs, bins: bins, into: &observation
                )
            }
            var voiced = 0.0
            for b in 0..<bins { voiced += observation[b] }
            voiced = min(1, max(0, voiced))
            voicedProbability[index] = Float(voiced)
            path.step(voiced: observation, unvoiced: (1 - voiced) / Double(bins))
            if index % 1_000 == 0 { progress(Double(index) / Double(frames)) }
        }
        let states = path.finish()
        var midi = [Float](repeating: 0, count: frames)
        for (i, state) in states.enumerated() where state < bins {
            midi[i] = Float(c.minMIDI + Double(state) / Double(c.binsPerSemitone))
        }
        return (midi, voicedProbability)
    }

    // MARK: - YIN

    /// Cumulative mean normalised difference d'(τ) for τ = 0...maxPeriod (d'(0) = 1).
    public static func difference(_ x: [Float], window w: Int, maxPeriod: Int, into out: inout [Double]) {
        x.withUnsafeBufferPointer { p in
            out[0] = 1
            var running = 0.0
            for tau in 1...maxPeriod {
                var sum: Float = 0
                for k in 1...w {
                    let d = p[k] - p[k + tau]
                    sum += d * d
                }
                let value = Double(sum)
                running += value
                out[tau] = running > 0 ? value * Double(tau) / running : 1
            }
        }
    }

    /// Spreads the probability of every dip of `yin` over the pitch bins (pYIN's observation).
    static func candidates(
        _ yin: [Double], configuration c: Configuration, thresholds: [Double], betaProbs: [Double], bins: Int,
        into observation: inout [Double]
    ) {
        let lo = c.minPeriod, hi = c.maxPeriod
        // Dips (local minima) of d' over the allowed periods, in order of period.
        var troughs: [Int] = []
        for tau in lo...hi {
            let v = yin[tau]
            let previous = tau > lo ? yin[tau - 1] : .infinity
            let next = tau < hi ? yin[tau + 1] : v
            if tau == lo {
                if v < yin[tau + 1] { troughs.append(tau) }
            } else if v < previous && v <= next {
                troughs.append(tau)
            }
        }
        guard !troughs.isEmpty else { return }
        var probs = [Double](repeating: 0, count: troughs.count)
        let lambda = c.boltzmann
        for (k, threshold) in thresholds.enumerated() {
            var below = 0
            for tau in troughs where yin[tau] < threshold { below += 1 }
            guard below > 0 else { continue }
            let norm = (1 - exp(-lambda)) / (1 - exp(-lambda * Double(below)))
            var rank = 0
            for (i, tau) in troughs.enumerated() where yin[tau] < threshold {
                probs[i] += norm * exp(-lambda * Double(rank)) * betaProbs[k]
                rank += 1
            }
        }
        // The deepest dip also takes a little of the thresholds nothing went under.
        var deepest = 0
        for i in 1..<troughs.count where yin[troughs[i]] < yin[troughs[deepest]] { deepest = i }
        var unclaimed = 0.0
        for (k, threshold) in thresholds.enumerated() where !(yin[troughs[deepest]] < threshold) { unclaimed += betaProbs[k] }
        probs[deepest] += c.noTroughProbability * unclaimed

        let perOctave = 12 * Double(c.binsPerSemitone)
        for (i, tau) in troughs.enumerated() where probs[i] > 0 {
            // Parabolic refinement of the dip.
            var shift = 0.0
            if tau > 0 && tau < yin.count - 1 {
                let a = yin[tau + 1] + yin[tau - 1] - 2 * yin[tau]
                let b = (yin[tau + 1] - yin[tau - 1]) / 2
                if abs(b) < abs(a) { shift = -b / a }
            }
            let frequency = c.sampleRate / (Double(tau) + shift)
            let bin = Int((perOctave * log2(frequency / c.minFrequency)).rounded())
            observation[min(bins - 1, max(0, bin))] += probs[i]
        }
    }

    /// P(threshold bin k) under a beta(a, b) prior: CDF differences on k / n (integer a, b).
    public static func betaProbabilities(thresholds n: Int, a: Int, b: Int) -> [Double] {
        func cdf(_ x: Double) -> Double {
            if x <= 0 { return 0 }
            if x >= 1 { return 1 }
            // I_x(a, b) = Σ_{j=a}^{a+b-1} C(a+b-1, j) x^j (1-x)^(a+b-1-j)
            let m = a + b - 1
            var total = 0.0
            var binomial = 1.0 // C(m, 0)
            for j in 0...m {
                if j > 0 { binomial *= Double(m - j + 1) / Double(j) }
                if j >= a { total += binomial * pow(x, Double(j)) * pow(1 - x, Double(m - j)) }
            }
            return total
        }
        // Rounding can leave a difference a hair below zero; a probability never is.
        return (1...n).map { max(0, cdf(Double($0) / Double(n)) - cdf(Double($0 - 1) / Double(n))) }
    }

    // MARK: - Path

    /// Online Viterbi over `bins` sung pitch states plus `bins` unsung states; back pointers kept per frame.
    final class Viterbi {
        let bins: Int
        let reach: Int
        let logTransition: [Double] // [from bin][offset], offset = to - from + reach
        let logStay: Double
        let logSwitch: Double
        var delta: [Double]
        /// Per frame and state, where the path came from: the low 7 bits hold the previous bin as an offset
        /// (previous - current + reach), bit 7 says the previous state was an unsung one. One byte per state keeps
        /// a long song's path small.
        var back: [UInt8]
        var frame = 0
        private var mixedVoiced: [Double]
        private var mixedUnvoiced: [Double]
        private var fromVoiced: [UInt16]
        private var fromUnvoiced: [UInt16]

        init(bins: Int, configuration c: Configuration, frames: Int) {
            self.bins = bins
            let semitonesPerFrame = (c.maxOctavesPerSecond * 12 / c.framesPerSecond).rounded()
            let width = Int(semitonesPerFrame) * c.binsPerSemitone + 1
            // The offset has to fit in 7 bits, so the path can move at most 63 bins per frame.
            reach = min(63, width / 2)
            // Triangle window over the reachable bins, each row normalised over the bins that exist.
            let span = 2 * reach + 1
            var table = [Double](repeating: -.infinity, count: bins * span)
            for from in 0..<bins {
                var total = 0.0
                for offset in -reach...reach where from + offset >= 0 && from + offset < bins {
                    total += 1 - Double(abs(offset)) / Double(reach + 1)
                }
                for offset in -reach...reach where from + offset >= 0 && from + offset < bins {
                    table[from * span + offset + reach] = log((1 - Double(abs(offset)) / Double(reach + 1)) / total)
                }
            }
            logTransition = table
            logStay = log(1 - c.switchProbability)
            logSwitch = log(c.switchProbability)
            delta = [Double](repeating: -log(Double(2 * bins)), count: 2 * bins)
            back = []
            back.reserveCapacity(frames * 2 * bins)
            mixedVoiced = [Double](repeating: 0, count: bins)
            mixedUnvoiced = [Double](repeating: 0, count: bins)
            fromVoiced = [UInt16](repeating: 0, count: bins)
            fromUnvoiced = [UInt16](repeating: 0, count: bins)
        }

        private static func logOf(_ p: Double) -> Double { log(p + 1e-30) }

        func step(voiced: [Double], unvoiced: Double) {
            let logUnvoiced = Self.logOf(unvoiced)
            if frame == 0 {
                for b in 0..<bins {
                    delta[b] += Self.logOf(voiced[b])
                    delta[bins + b] += logUnvoiced
                }
                back.append(contentsOf: repeatElement(0, count: 2 * bins))
                frame = 1
                return
            }
            // Best way into "sung, bin i" and "unsung, bin i" before the pitch move.
            for i in 0..<bins {
                let stayV = delta[i] + logStay, switchToV = delta[bins + i] + logSwitch
                if stayV >= switchToV { mixedVoiced[i] = stayV; fromVoiced[i] = UInt16(i) } else { mixedVoiced[i] = switchToV; fromVoiced[i] = UInt16(bins + i) }
                let stayU = delta[bins + i] + logStay, switchToU = delta[i] + logSwitch
                if stayU >= switchToU { mixedUnvoiced[i] = stayU; fromUnvoiced[i] = UInt16(bins + i) } else { mixedUnvoiced[i] = switchToU; fromUnvoiced[i] = UInt16(i) }
            }
            let span = 2 * reach + 1
            var next = delta
            let base = back.count
            back.append(contentsOf: repeatElement(0, count: 2 * bins))
            for j in 0..<bins {
                var bestV = -Double.infinity, bestU = -Double.infinity
                var argV = 0, argU = 0
                let lower = max(0, j - reach), upper = min(bins - 1, j + reach)
                for i in lower...upper {
                    let t = logTransition[i * span + (j - i) + reach]
                    let v = mixedVoiced[i] + t
                    if v > bestV { bestV = v; argV = i }
                    let u = mixedUnvoiced[i] + t
                    if u > bestU { bestU = u; argU = i }
                }
                next[j] = bestV + Self.logOf(voiced[j])
                next[bins + j] = bestU + logUnvoiced
                back[base + j] = Self.pack(previous: Int(fromVoiced[argV]), bin: argV, at: j, bins: bins, reach: reach)
                back[base + bins + j] = Self.pack(previous: Int(fromUnvoiced[argU]), bin: argU, at: j, bins: bins, reach: reach)
            }
            // Keep numbers small (only differences matter).
            var top = -Double.infinity
            for v in next where v > top { top = v }
            if top.isFinite { for k in 0..<next.count { next[k] -= top } }
            delta = next
            frame += 1
        }

        static func pack(previous: Int, bin: Int, at j: Int, bins: Int, reach: Int) -> UInt8 {
            UInt8(bin - j + reach) | (previous >= bins ? 0x80 : 0)
        }

        /// The most likely state per frame.
        func finish() -> [Int] {
            guard frame > 0 else { return [] }
            var state = 0
            for k in 1..<delta.count where delta[k] > delta[state] { state = k }
            var states = [Int](repeating: 0, count: frame)
            for f in stride(from: frame - 1, through: 0, by: -1) {
                states[f] = state
                if f > 0 {
                    let value = back[f * 2 * bins + state]
                    let bin = (state % bins) + Int(value & 0x7F) - reach
                    state = bin + ((value & 0x80) != 0 ? bins : 0)
                }
            }
            return states
        }
    }
}
