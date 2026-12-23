import Foundation

/// Splits a long take into chunks a transcriber accepts (≤30 s), cutting in
/// the quietest 100 ms of each window's last third so words stay whole.
/// Pure: no audio I/O, so `tests/chunks` can exercise it directly.
enum TakeChunker {
    static let maxSeconds: Double = 30

    /// The take in order, each chunk at most `maxSeconds` long, with no
    /// sample dropped or repeated: joining the chunks reproduces `samples`.
    static func split(_ samples: [Float], rate: Double, maxSeconds: Double = TakeChunker.maxSeconds) -> [[Float]] {
        guard rate > 0, maxSeconds > 0, !samples.isEmpty else { return [] }
        let window = Int((maxSeconds * rate).rounded())
        guard window > 0 else { return [samples] }
        if samples.count <= window { return [samples] }
        var chunks: [[Float]] = []
        var start = 0
        while samples.count - start > window {
            let cut = quietestCut(in: samples, from: start, window: window, rate: rate)
            chunks.append(Array(samples[start..<cut]))
            start = cut
        }
        chunks.append(Array(samples[start...]))
        return chunks
    }

    /// Cut at the middle of the quietest 100 ms window starting in the last
    /// third of `window` (from `start`); falls back to the window's end
    /// when the window is too small to hold a quiet window there.
    private static func quietestCut(in samples: [Float], from start: Int, window: Int, rate: Double) -> Int {
        let quiet = max(1, Int((0.1 * rate).rounded()))
        let lastThird = start + window - window / 3
        let lastStart = start + window - quiet
        guard lastThird <= lastStart else { return start + window }
        let step = max(1, Int((0.01 * rate).rounded()))
        var bestStart = lastThird
        var bestEnergy: Double = .infinity
        var candidate = lastThird
        while candidate <= lastStart {
            var energy: Double = 0
            for i in candidate..<(candidate + quiet) {
                let v = Double(samples[i])
                energy += v * v
            }
            if energy < bestEnergy {
                bestEnergy = energy
                bestStart = candidate
            }
            candidate += step
        }
        return min(max(bestStart + quiet / 2, start + 1), start + window)
    }
}