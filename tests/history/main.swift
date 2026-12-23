// Run on a Mac via scripts/run-tests.sh (compiles this with Sources/Parley/History.swift).
import Foundation

var failed = 0
func expect(_ condition: Bool, _ name: String) {
    if !condition {
        failed += 1
        print("FAIL \(name)")
    }
}

let defaults = UserDefaults(suiteName: "parley-history-test-\(UUID().uuidString)")!
let store = HistoryStore(defaults: defaults)
let start = Date(timeIntervalSince1970: 1_700_000_000)

for i in 1...12 {
    store.record(target: "t1", prompt: "prompt \(i)", reply: "reply \(i)", spokenBlocks: ["reply \(i)"],
                 at: start.addingTimeInterval(Double(i)))
}
store.record(target: "t2", prompt: "other", reply: "other reply", spokenBlocks: [], at: start.addingTimeInterval(99))

let t1 = store.entries(for: "t1")
expect(t1.count == 10, "keeps last 10 per target (got \(t1.count))")
expect(t1.first?.prompt == "prompt 12", "newest first")
expect(t1.last?.prompt == "prompt 3", "oldest two dropped (got \(t1.last?.prompt ?? "none"))")
expect(store.entries(for: "t2").count == 1, "other target untouched")
expect(store.all.count == 11, "all entries across targets")

// Persistence: a fresh store over the same defaults sees the same history.
let reopened = HistoryStore(defaults: defaults)
expect(reopened.entries(for: "t1").count == 10, "history survives reload")
expect(reopened.entries(for: "t1").first?.spokenBlocks == ["reply 12"], "spoken blocks persist")

print(failed == 0 ? "all history cases passed" : "\(failed) failed")
if failed > 0 { exit(1) }