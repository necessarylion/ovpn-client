import AppKit
import Combine
import OVPNShared

/// The menu bar item: one click shows connection state and the list of servers.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let state: AppState
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private var cancellables: Set<AnyCancellable> = []

    /// Runs only while the menu is open, to keep the duration and traffic lines ticking.
    private var openMenuTimer: Timer?

    var onShowServers: (() -> Void)?
    var onShowLog: (() -> Void)?
    var onAddProfile: (() -> Void)?

    init(state: AppState) {
        self.state = state
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        menu.delegate = self
        statusItem.menu = menu
        statusItem.button?.imagePosition = .imageLeading

        state.$status
            .combineLatest(state.$availability)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in self?.refreshButton() }
            .store(in: &cancellables)

        refreshButton()
    }

    // MARK: - Status item appearance

    private func refreshButton() {
        guard let button = statusItem.button else { return }

        let symbol: String
        switch state.status.state {
        case .connected:
            symbol = "lock.shield.fill"
        case .failed:
            symbol = "exclamationmark.shield"
        case .disconnected:
            symbol = "lock.open"
        default:
            symbol = "arrow.triangle.2.circlepath"
        }

        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "VPN status")
        image?.isTemplate = true
        button.image = image

        // A dot next to the icon makes "connected" readable at a glance without taking the
        // space a full server name would.
        if state.status.state == .connected {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 9, weight: .bold),
                .foregroundColor: NSColor.systemGreen,
                .baselineOffset: 1,
            ]
            button.attributedTitle = NSAttributedString(string: " ●", attributes: attributes)
        } else {
            button.attributedTitle = NSAttributedString(string: "")
        }

        button.toolTip = tooltipText()
    }

    private func tooltipText() -> String {
        switch state.availability {
        case .notInstalled:
            return "OVPN Client — helper not installed yet"
        case .needsUpdate:
            return "OVPN Client — helper needs updating"
        case .connecting:
            return "OVPN Client — starting up"
        case .ready:
            break
        }

        var parts = [state.status.state.displayName]
        if let name = activeProfileName, state.status.state != .disconnected {
            parts.append(name)
        }
        if let since = state.status.connectedSince {
            parts.append(Formatters.duration(since: since))
        }
        return parts.joined(separator: " — ")
    }

    // MARK: - Menu

    func menuWillOpen(_ menu: NSMenu) {
        rebuild()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshLiveItems() }
        }
        // The menu tracks events outside the default run loop mode.
        RunLoop.main.add(timer, forMode: .common)
        openMenuTimer = timer
    }

    func menuDidClose(_ menu: NSMenu) {
        openMenuTimer?.invalidate()
        openMenuTimer = nil
    }

    private enum ItemTag: Int {
        case statusHeader = 1
        case detailLine = 2
        case trafficLine = 3
    }

    private func refreshLiveItems() {
        let status = state.status
        menu.item(withTag: ItemTag.statusHeader.rawValue)?.title = headerTitle()
        if let detail = menu.item(withTag: ItemTag.detailLine.rawValue) {
            let title = detailTitle()
            detail.isHidden = title == nil
            detail.title = title ?? ""
            detail.attributedTitle = secondaryText(detail.title)
        }
        if let traffic = menu.item(withTag: ItemTag.trafficLine.rawValue) {
            traffic.isHidden = status.state != .connected
            traffic.title = trafficTitle()
            traffic.attributedTitle = secondaryText(traffic.title)
        }
    }

    private func headerTitle() -> String {
        switch state.availability {
        case .notInstalled:
            return "Helper not installed"
        case .needsUpdate:
            return "Helper needs updating"
        case .connecting:
            return "Starting up…"
        case .ready:
            break
        }

        let status = state.status
        guard let name = activeProfileName, status.state != .disconnected else {
            return status.state.displayName
        }
        return "\(status.state.displayName) — \(name)"
    }

    /// `status.profileName` is a snapshot taken when the connection started, so it goes stale
    /// if the server is renamed mid-connection. Prefer the profile's current name and fall
    /// back to the snapshot only if the profile has since been deleted.
    private var activeProfileName: String? {
        state.activeProfile?.name ?? state.status.profileName
    }

    private func detailTitle() -> String? {
        let status = state.status
        if status.state == .connected {
            var parts: [String] = []
            if let ip = status.localIP { parts.append(ip) }
            if let since = status.connectedSince { parts.append(Formatters.duration(since: since)) }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
        if let detail = status.detail, !detail.isEmpty {
            return detail
        }
        return nil
    }

    private func trafficTitle() -> String {
        let status = state.status
        return "↓ \(Formatters.bytes(status.bytesIn))    ↑ \(Formatters.bytes(status.bytesOut))"
    }

    private func rebuild() {
        menu.removeAllItems()

        // Status block
        let header = NSMenuItem(title: headerTitle(), action: nil, keyEquivalent: "")
        header.tag = ItemTag.statusHeader.rawValue
        header.isEnabled = false
        menu.addItem(header)

        let detail = NSMenuItem(title: detailTitle() ?? "", action: nil, keyEquivalent: "")
        detail.tag = ItemTag.detailLine.rawValue
        detail.isEnabled = false
        detail.isHidden = detailTitle() == nil
        detail.attributedTitle = secondaryText(detailTitle() ?? "")
        menu.addItem(detail)

        let traffic = NSMenuItem(title: trafficTitle(), action: nil, keyEquivalent: "")
        traffic.tag = ItemTag.trafficLine.rawValue
        traffic.isEnabled = false
        traffic.isHidden = state.status.state != .connected
        traffic.attributedTitle = secondaryText(trafficTitle())
        menu.addItem(traffic)

        menu.addItem(.separator())

        switch state.availability {
        case .notInstalled, .needsUpdate:
            let install = NSMenuItem(
                title: state.isInstallingHelper ? "Installing helper…" : "Set Up Helper…",
                action: #selector(installHelper),
                keyEquivalent: ""
            )
            install.target = self
            install.isEnabled = !state.isInstallingHelper
            menu.addItem(install)
            menu.addItem(.separator())

        case .connecting, .ready:
            if state.status.state == .connected || state.status.state.isBusy {
                let disconnect = NSMenuItem(
                    title: state.status.state == .connected ? "Disconnect" : "Cancel",
                    action: #selector(disconnect),
                    keyEquivalent: "d"
                )
                disconnect.target = self
                menu.addItem(disconnect)
                menu.addItem(.separator())
            }
        }

        // Servers
        if state.store.profiles.isEmpty {
            let empty = NSMenuItem(title: "No servers yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)

            let hint = NSMenuItem(title: "Drag a .ovpn file into the window", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            hint.attributedTitle = secondaryText("Drag a .ovpn file into the window")
            menu.addItem(hint)
        } else {
            let label = NSMenuItem(title: "Servers", action: nil, keyEquivalent: "")
            label.isEnabled = false
            label.attributedTitle = secondaryText("Servers")
            menu.addItem(label)

            for (index, profile) in state.store.profiles.enumerated() {
                let item = NSMenuItem(
                    title: profile.name,
                    action: #selector(connectToProfile(_:)),
                    keyEquivalent: index < 9 ? "\(index + 1)" : ""
                )
                item.target = self
                item.representedObject = profile.id
                item.toolTip = profile.remoteSummary
                if state.status.profileID == profile.id, state.status.state != .disconnected {
                    item.state = state.status.state == .connected ? .on : .mixed
                }
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        let add = NSMenuItem(title: "Add Profile…", action: #selector(addProfile), keyEquivalent: "o")
        add.target = self
        menu.addItem(add)

        let servers = NSMenuItem(title: "Manage Servers…", action: #selector(showServers), keyEquivalent: ",")
        servers.target = self
        menu.addItem(servers)

        let log = NSMenuItem(title: "Connection Log", action: #selector(showLog), keyEquivalent: "l")
        log.target = self
        menu.addItem(log)

        menu.addItem(.separator())

        let launch = NSMenuItem(title: "Open at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launch.target = self
        launch.state = LoginItem.isEnabled ? .on : .off
        menu.addItem(launch)

        let advanced = NSMenu()
        if case .ready(let openvpnVersion) = state.availability {
            let version = NSMenuItem(title: openvpnVersion, action: nil, keyEquivalent: "")
            version.isEnabled = false
            advanced.addItem(version)
            advanced.addItem(.separator())
        }
        let reinstall = NSMenuItem(title: "Reinstall Helper…", action: #selector(installHelper), keyEquivalent: "")
        reinstall.target = self
        advanced.addItem(reinstall)
        let remove = NSMenuItem(title: "Remove Helper…", action: #selector(uninstallHelper), keyEquivalent: "")
        remove.target = self
        advanced.addItem(remove)

        let advancedItem = NSMenuItem(title: "Advanced", action: nil, keyEquivalent: "")
        advancedItem.submenu = advanced
        menu.addItem(advancedItem)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit OVPN Client", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func secondaryText(_ text: String) -> NSAttributedString {
        NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )
    }

    // MARK: - Actions

    @objc private func connectToProfile(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let profile = state.store.profile(withID: id)
        else { return }
        state.connect(to: profile)
    }

    @objc private func disconnect() {
        state.disconnect()
    }

    @objc private func installHelper() {
        state.installHelper()
    }

    @objc private func uninstallHelper() {
        state.uninstallHelper()
    }

    @objc private func addProfile() {
        onAddProfile?()
    }

    @objc private func showServers() {
        onShowServers?()
    }

    @objc private func showLog() {
        onShowLog?()
    }

    @objc private func toggleLaunchAtLogin() {
        LoginItem.setEnabled(!LoginItem.isEnabled)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
