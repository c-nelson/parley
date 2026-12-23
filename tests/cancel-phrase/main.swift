// Run on a Mac via scripts/run-tests.sh (compiles this with Sources/Parley/CancelPhrase.swift).
import Foundation

let cases: [(String, Bool)] = [
    // Every phrase, with case and punctuation variants.
    ("cancel", true), ("Cancel.", true), ("CANCEL!", true),
    ("scratch that", true), ("Scratch that.", true),
    ("start over", true), ("Start over!", true),
    ("never mind", true), ("Never mind.", true),
    ("forget it", true), ("Forget it!", true),
    // Repetitions of one phrase, and a sequence of phrases.
    ("cancel cancel", true), ("scratch that. scratch that.", true),
    ("never mind never mind", true), ("cancel, never mind", true),
    // Trailing phrase: a mid-thought correction discards the whole take.
    ("hello, scratch that", true), ("delete the file, scratch that", true),
    ("wait, never mind", true), ("run the tests, start over", true),
    ("please cancel", true), ("forget it, forget it", true),
    // Not a cancel: extra words, mid-sentence mentions, or a phrase alone
    // inside a real message.
    ("", false), ("cancel it", false), ("start over please", false),
    ("never mind, just do it", false), ("please cancel the meeting", false),
    ("forget it and do the other thing", false), ("scratch", false),
    ("start", false), ("cancel the tests", false), ("yes", false),
]
var failed = 0
for (text, want) in cases {
    let got = CancelPhrase.isCancel(text)
    if got != want {
        failed += 1
        print("FAIL \(text): got \(got) want \(want)")
    }
}
print(failed == 0 ? "all \(cases.count) passed" : "\(failed) failed")
if failed > 0 { exit(1) }