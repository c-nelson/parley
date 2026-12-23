import Foundation

/// Whether a permission prompt is destructive enough that a spoken "approve"
/// must not answer it — the menu button is required instead. Decided from
/// the hook's plain `summary`, falling back to the raw `command` for older
/// hooks. A false positive only costs a button press, so the patterns err
/// toward blocking approval.
enum Destructive {
    static func isDestructive(summary: String, command: String) -> Bool {
        let text = summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? command : summary
        let lower = text.lowercased()
        let patterns = [
            #"\b(delete|destroy|remove|wipe|shred|format|drop|truncate)\b"#,
            #"\b(stop|start|reboot|restart|shutdown|poweroff|suspend)\b"#,
            #"\btake down\b"#,
            #"\brm\s+-\S*r"#,
            #"\b(docker\s+compose\s+down|docker\s+(stop|rm))\b"#,
            #"\b(pct|qm)\s+(stop|start|destroy|reboot|shutdown|restore)\b"#,
            #"\bsend a delete request\b"#,
            #"-x\s+delete\b"#,
        ]
        return patterns.contains {
            lower.range(of: $0, options: .regularExpression) != nil
        }
    }
}