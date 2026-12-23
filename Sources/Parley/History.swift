import Foundation

/// One completed turn: what was said to a target and what came back spoken.
/// `spokenBlocks` are the exact directed blocks enqueued for speech, so
/// re-hearing re-speaks them as heard.
struct HistoryEntry: Codable, Identifiable, Equatable {
    let id: UUID
    let target: String
    let prompt: String
    let reply: String
    let spokenBlocks: [String]
    let timestamp: Date
}

/// Per-target history of the last 10 turns, persisted to UserDefaults so
/// it survives a restart. Best-effort: recording is a small JSON write
/// done after a turn ends, never inside the poll loop.
final class HistoryStore {
    static let maxPerTarget = 10
    private let defaults: UserDefaults
    private let key = "turnHistory"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// Every entry, newest first.
    var all: [HistoryEntry] { load().sorted { $0.timestamp > $1.timestamp } }

    func entries(for target: String) -> [HistoryEntry] {
        all.filter { $0.target == target }
    }

    func record(target: String, prompt: String, reply: String, spokenBlocks: [String], at date: Date = Date()) {
        var entries = load()
        entries.append(
            HistoryEntry(id: UUID(), target: target, prompt: prompt, reply: reply, spokenBlocks: spokenBlocks, timestamp: date)
        )
        // Keep the newest `maxPerTarget` for this target (array order is
        // record order); other targets are untouched.
        let forTarget = entries.filter { $0.target == target }
        if forTarget.count > Self.maxPerTarget {
            let excess = Set(forTarget.dropLast(Self.maxPerTarget).map(\.id))
            entries.removeAll { excess.contains($0.id) }
        }
        save(entries)
    }

    private func load() -> [HistoryEntry] {
        guard let data = defaults.data(forKey: key),
            let decoded = try? JSONDecoder().decode([HistoryEntry].self, from: data)
        else { return [] }
        return decoded
    }

    private func save(_ entries: [HistoryEntry]) {
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: key)
        }
    }
}