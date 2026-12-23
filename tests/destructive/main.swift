// swiftc Sources/Parley/Destructive.swift tests/destructive/main.swift -o /tmp/destructive && /tmp/destructive
func check(_ ok: Bool, _ what: String) { if !ok { fatalError(what) } }

let destructive: [(String, String)] = [
    ("delete build", "rm -rf build"),
    ("stop container 101", "pct stop 101"),
    ("destroy VM 300", "qm destroy 300"),
    ("take down a Docker Compose stack", "docker compose down"),
    ("restart the nginx service", "systemctl restart nginx"),
    ("send a delete request", "curl -X DELETE http://x/api"),
    ("", "rm -rf /tmp/x"), // older hook: no summary, command decides
    ("", "ssh proxmox 'pct stop 101'"),
]
for (summary, command) in destructive {
    check(Destructive.isDestructive(summary: summary, command: command), "should be destructive: \(summary) / \(command)")
}

let safe: [(String, String)] = [
    ("run git diff on AdGuardHome.yaml", "git diff --stat network/adguard/AdGuardHome.yaml"),
    ("run cat on AdGuardHome.yaml in container 103", "pct exec 103 -- cat /opt/AdGuardHome/AdGuardHome.yaml"),
    ("run backup", "vzdump 101"),
    ("write hosts", "Write /etc/hosts"),
]
for (summary, command) in safe {
    check(!Destructive.isDestructive(summary: summary, command: command), "should be safe: \(summary) / \(command)")
}
print("destructive ok")