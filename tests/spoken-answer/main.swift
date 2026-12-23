// Run on a Mac via scripts/run-tests.sh (compiles this with Sources/Parley/SpokenAnswer.swift).
import Foundation
let cases: [(String, SpokenAnswer?)] = [
    ("Approve it.", .approve), ("Approve or deny? Approve.", .approve), ("Or deny? Approve.", nil),
    ("Deny. Deny.", .deny), ("Approve.", .approve), ("Yes.", nil), ("No.", .deny),
    ("Don't approve that.", nil), ("Do not approve", nil), ("Approve. No, deny.", nil),
    ("I approve, please.", .approve), ("Cancel it", .deny), ("approve or deny", nil), ("Uh, approved!", .approve),
]
var failed = 0
for (text, want) in cases {
    let got = SpokenAnswer.classify(text)
    if got != want { failed += 1; print("FAIL \(text): got \(String(describing: got)) want \(String(describing: want))") }
}
print(failed == 0 ? "all \(cases.count) passed" : "\(failed) failed")
if failed > 0 { exit(1) }
