#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
awk '/^@MainActor$/ { getline; if ($0 ~ /^final class DockStripPanel/) exit; print "@MainActor"; print; next } { print }' \
    "$root/Sources/Dockside/DockStrip.swift" > "$temp/Check.swift"
cat >> "$temp/Check.swift" <<'SWIFT'

@MainActor
extension DockButtonHost {
    static func verifyReconnect() {
        let provider = "com.dhrlabs.dockstrip-check"
        let old = UUID().uuidString
        var buttons: [DockButton] = []
        var outbound: [(Notification.Name, [String: Any])] = []
        let host = DockButtonHost(isRunning: { $0 == provider }, postNotification: { outbound.append(($0, $1)) }) {
            buttons = $0
        }

        func send(_ suffix: String, _ info: [String: Any]) {
            var message = info
            message["protocol"] = 1
            host.receive(suffix, message)
        }
        func fields(_ session: String) -> [String: Any] {
            ["provider": provider, "providerSession": session, "buttonID": provider + ".show-desktop",
             "presentation": "desktopStrip", "label": "Show desktop", "tooltip": "Show desktop",
             "enabled": true, "toggled": false]
        }

        send("register", fields(old))
        let key = buttons[0].key
        host.setHostedButtons([key])
        host.invoke(key)
        let pending = Set(host.pendingRequests.keys)
        assert(pending.count == 1)
        let ackName = "com.dhrlabs.dockstrip.v1.hostAck"
        let invokeName = "com.dhrlabs.dockstrip.v1.invoke"
        assert(outbound.first { $0.0.rawValue == ackName }?.1["leaseSeconds"] as? Int == 10)
        host.ackShownButtons()
        assert(outbound.filter { $0.0.rawValue == ackName }.count == 2)
        send("register", fields(old))
        host.invoke(key)
        assert(Set(host.pendingRequests.keys) == pending, "register cleared click deduplication")
        assert(outbound.filter { $0.0.rawValue == invokeName }.count == 1)
        host.setHostedButtons([])
        outbound.removeAll()
        host.ackShownButtons()
        assert(outbound.isEmpty, "an unhosted button retained its lease")
        send("goodbye", ["provider": provider, "providerSession": old])
        send("discover", ["provider": provider, "providerSession": old])
        send("register", fields(old))
        assert(buttons.count == 1 && buttons[0].providerSession == old, "retired live session did not reconnect")

        let current = UUID().uuidString
        send("discover", ["provider": provider, "providerSession": current])
        send("register", fields(current))
        send("discover", ["provider": provider, "providerSession": old])
        send("register", fields(old))
        assert(host.providerSessions[provider] == current, "stale session replaced current session")
        assert(buttons.count == 1 && buttons[0].providerSession == current, "stale session replaced current button")
        print("Button reconnect, leases, stale sessions and same-session click deduplication passed")
    }
}

@main
struct ButtonReconnectCheck {
    @MainActor static func main() { DockButtonHost.verifyReconnect() }
}
SWIFT

swiftc -module-cache-path "$temp/modules" -parse-as-library "$temp/Check.swift" -o "$temp/check"
"$temp/check"
