import Foundation

/// Applies DNS servers pushed by the VPN server, and puts the old settings back afterwards.
///
/// OpenVPN normally does this from an `up` script, but the helper runs it with
/// `--script-security 1`, which forbids user-defined scripts so a dropped-in profile cannot
/// execute anything as root. With no `up` script there is nothing to set DNS, so instead we
/// read the pushed `dhcp-option DNS` values out of the OpenVPN log and apply them ourselves
/// with `networksetup`.
final class DNSManager {
    private struct Snapshot {
        var service: String
        var servers: [String]
        var searchDomains: [String]
    }

    private let networksetup = "/usr/sbin/networksetup"
    private var snapshots: [Snapshot] = []
    private var applied = false

    var isApplied: Bool { applied }

    /// Extracts `dhcp-option DNS` / `DOMAIN` values from a PUSH_REPLY log line.
    static func parsePushReply(_ line: String) -> (servers: [String], domains: [String])? {
        guard line.contains("PUSH_REPLY") else { return nil }
        guard let start = line.range(of: "PUSH_REPLY") else { return nil }

        var body = String(line[start.lowerBound...])
        if let quote = body.lastIndex(of: "'") { body = String(body[body.startIndex..<quote]) }

        var servers: [String] = []
        var domains: [String] = []
        for option in body.components(separatedBy: ",") {
            let tokens = option.trimmingCharacters(in: .whitespaces).split(separator: " ").map(String.init)
            guard tokens.count >= 3, tokens[0] == "dhcp-option" else { continue }
            switch tokens[1].uppercased() {
            case "DNS", "DNS6":
                servers.append(tokens[2])
            case "DOMAIN", "DOMAIN-SEARCH", "ADAPTER_DOMAIN_SUFFIX":
                domains.append(tokens[2])
            default:
                break
            }
        }
        guard !servers.isEmpty || !domains.isEmpty else { return nil }
        return (servers, domains)
    }

    func apply(servers: [String], domains: [String]) {
        guard !applied, !servers.isEmpty else { return }

        for service in activeServices() {
            snapshots.append(
                Snapshot(
                    service: service,
                    servers: currentValues(flag: "-getdnsservers", service: service),
                    searchDomains: currentValues(flag: "-getsearchdomains", service: service)
                )
            )
            Shell.run(networksetup, ["-setdnsservers", service] + servers)
            if !domains.isEmpty {
                Shell.run(networksetup, ["-setsearchdomains", service] + domains)
            }
        }

        applied = true
        flushCache()
        Log.info("Applied DNS \(servers.joined(separator: ", ")) to \(snapshots.count) network service(s)")
    }

    func restore() {
        guard applied else { return }
        for snapshot in snapshots {
            Shell.run(
                networksetup,
                ["-setdnsservers", snapshot.service] + (snapshot.servers.isEmpty ? ["empty"] : snapshot.servers)
            )
            Shell.run(
                networksetup,
                ["-setsearchdomains", snapshot.service]
                    + (snapshot.searchDomains.isEmpty ? ["empty"] : snapshot.searchDomains)
            )
        }
        Log.info("Restored DNS on \(snapshots.count) network service(s)")
        snapshots.removeAll()
        applied = false
        flushCache()
    }

    // MARK: - networksetup plumbing

    /// Enabled network services, in the order macOS prefers them. Disabled services are
    /// listed with a leading asterisk and are skipped.
    private func activeServices() -> [String] {
        let output = Shell.run(networksetup, ["-listallnetworkservices"])
        return output.stdout
            .components(separatedBy: "\n")
            .dropFirst()                                  // explanatory header line
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("*") }
    }

    private func currentValues(flag: String, service: String) -> [String] {
        let output = Shell.run(networksetup, [flag, service])
        let lines = output.stdout
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        // networksetup reports "There aren't any DNS Servers set on <service>." when unset.
        if lines.count == 1, lines[0].lowercased().contains("aren't any") { return [] }
        return lines
    }

    private func flushCache() {
        Shell.run("/usr/bin/dscacheutil", ["-flushcache"])
        Shell.run("/usr/bin/killall", ["-HUP", "mDNSResponder"])
    }
}
