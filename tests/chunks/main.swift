// Run on a Mac via scripts/run-tests.sh (compiles this with Sources/Parley/Chunks.swift).
import Foundation

var failed = 0
func expect(_ condition: Bool, _ name: String) {
    if !condition {
        failed += 1
        print("FAIL \(name)")
    }
}

let rate = 8_000.0

/// Segments of loud (alternating ±0.8) and quiet (silence) audio.
func build(_ segments: [(seconds: Double, level: Double)]) -> [Float] {
    var out: [Float] = []
    for (seconds, level) in segments {
        let count = Int(seconds * rate)
        for i in 0..<count {
            out.append(level == 0 ? 0 : (i % 2 == 0 ? Float(level) : -Float(level)))
        }
    }
    return out
}

func joined(_ chunks: [[Float]]) -> [Float] { chunks.flatMap { $0 } }

// A short take is one chunk, untouched.
let short = build([(seconds: 5, level: 0.8)])
let shortChunks = TakeChunker.split(short, rate: rate)
expect(shortChunks.count == 1, "short take is one chunk")
expect(joined(shortChunks) == short, "short take unchanged")

// Exactly 30 s still fits in one chunk.
let exact = build([(seconds: 30, level: 0.8)])
expect(TakeChunker.split(exact, rate: rate).count == 1, "30 s take is one chunk")

// A 40 s take with a silent gap at 25 s cuts in the last third, near the gap.
let gapped = build([(seconds: 25, level: 0.8), (seconds: 0.1, level: 0), (seconds: 14.9, level: 0.8)])
let gappedChunks = TakeChunker.split(gapped, rate: rate)
expect(gappedChunks.count == 2, "40 s take is two chunks")
if gappedChunks.count == 2 {
    let firstSeconds = Double(gappedChunks[0].count) / rate
    expect(firstSeconds >= 20 && firstSeconds <= 30, "first chunk within last third (got \(firstSeconds)s)")
    expect(abs(firstSeconds - 25.05) <= 0.15, "cut near the quiet gap (got \(firstSeconds)s)")
}
expect(joined(gappedChunks) == gapped, "40 s chunks preserve every sample")

// Between two quiet places in the last third, the quieter one wins.
let twoGaps = build([
    (seconds: 21, level: 0.8), (seconds: 0.1, level: 0.1), (seconds: 5.9, level: 0.8),
    (seconds: 0.1, level: 0), (seconds: 12.9, level: 0.8),
])
let twoChunks = TakeChunker.split(twoGaps, rate: rate)
expect(twoChunks.count == 2, "two-gap take is two chunks")
if twoChunks.count == 2 {
    let firstSeconds = Double(twoChunks[0].count) / rate
    expect(abs(firstSeconds - 27.05) <= 0.15, "quietest gap chosen (got \(firstSeconds)s)")
}

// A loud 65 s take splits into three chunks, each within the limit.
let long = build([(seconds: 65, level: 0.8)])
let longChunks = TakeChunker.split(long, rate: rate)
expect(longChunks.count == 3, "65 s take is three chunks")
expect(longChunks.allSatisfy { Double($0.count) / rate <= 30 }, "every chunk within 30 s")
expect(joined(longChunks) == long, "65 s chunks preserve every sample")

// Empty input has no chunks.
expect(TakeChunker.split([], rate: rate).isEmpty, "empty take has no chunks")

print(failed == 0 ? "all chunk cases passed" : "\(failed) failed")
if failed > 0 { exit(1) }