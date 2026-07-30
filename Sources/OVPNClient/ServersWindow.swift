import AppKit
import OVPNShared
import SwiftUI
import UniformTypeIdentifiers

/// Hosts the "Manage Servers" window: the drop target for `.ovpn` files and the list of
/// everything already imported.
@MainActor
final class ServersWindowController: NSWindowController {
    init(state: AppState) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Servers"
        window.minSize = NSSize(width: 460, height: 420)
        // The menu reopens this same controller, so closing must not tear the window down.
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(
            rootView: ServersView(state: state, store: state.store)
        )
        window.setContentSize(NSSize(width: 520, height: 560))
        window.center()

        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ServersWindowController is not loaded from a nib")
    }

    func show() {
        // An accessory app has no Dock icon to click, so without activating first the window
        // appears behind whatever the user was doing.
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Root view

@MainActor
struct ServersView: View {
    @ObservedObject var state: AppState
    @ObservedObject var store: ProfileStore

    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            dropZone
                .padding(16)

            Divider()

            profileList

            Divider()

            footer
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
    }

    // MARK: Drop zone

    private var dropZone: some View {
        VStack(spacing: 6) {
            Image(systemName: "arrow.down.doc")
                .font(.system(size: 28, weight: .light))
                .foregroundColor(isDropTargeted ? .accentColor : .secondary)
            Text("Drop .ovpn files here")
                .font(.headline)
            Text("or click to choose a file")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 130)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isDropTargeted
                      ? Color.accentColor.opacity(0.12)
                      : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.45),
                    style: StrokeStyle(lineWidth: 2, dash: [6])
                )
        )
        .contentShape(Rectangle())
        .onTapGesture { chooseFiles() }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            importDropped(providers)
            return true
        }
        .accessibilityLabel("Add OpenVPN profiles")
    }

    /// Finder hands a dragged file over as the URL's data representation rather than an
    /// `NSURL`, so every provider has to be resolved asynchronously. They are collected into
    /// one batch because `AppState.importProfiles` reports the whole outcome in a single alert.
    private func importDropped(_ providers: [NSItemProvider]) {
        let identifier = UTType.fileURL.identifier
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []

        for provider in providers where provider.hasItemConformingToTypeIdentifier(identifier) {
            group.enter()
            provider.loadItem(forTypeIdentifier: identifier, options: nil) { item, _ in
                defer { group.leave() }
                // Which of these arrives depends on the source of the drag: Finder sends the
                // URL's data representation, but other apps hand over an NSURL directly.
                let url: URL? = switch item {
                case let data as Data: URL(dataRepresentation: data, relativeTo: nil)
                case let url as URL: url
                case let string as String: URL(string: string)
                default: nil
                }
                guard let url, url.isFileURL else { return }
                lock.lock()
                urls.append(url)
                lock.unlock()
            }
        }

        let state = state
        group.notify(queue: .main) {
            let resolved = urls
            guard !resolved.isEmpty else { return }
            Task { @MainActor in state.importProfiles(from: resolved) }
        }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = ["ovpn", "conf", "cfg"].compactMap {
            UTType(filenameExtension: $0)
        }
        // Some providers ship profiles with an unexpected extension; ProfileStore validates
        // the file anyway, so do not let the panel be the thing that blocks the user.
        panel.allowsOtherFileTypes = true
        panel.prompt = "Add"

        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        state.importProfiles(from: panel.urls)
    }

    // MARK: Profiles

    @ViewBuilder
    private var profileList: some View {
        if store.profiles.isEmpty {
            VStack {
                Spacer()
                Text("No servers yet — drop an .ovpn file above to add one.")
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(store.profiles) { profile in
                    ProfileRow(state: state, profile: profile)
                }
            }
            .listStyle(.inset)
        }
    }

    // MARK: Footer

    @ViewBuilder
    private var footer: some View {
        switch state.availability {
        case .ready(let openvpnVersion):
            HStack {
                Text(openvpnVersion)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
            }

        // Reaching the helper is a short retry loop, so this state offers no button — there
        // is nothing to fix yet and prompting to install would be premature.
        case .connecting:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(helperExplanation)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer(minLength: 0)
            }

        case .notInstalled, .needsUpdate:
            HStack(spacing: 12) {
                Text(helperExplanation)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(state.isInstallingHelper ? "Installing…" : "Set Up Helper") {
                    state.installHelper()
                }
                .disabled(state.isInstallingHelper)
            }
        }
    }

    private var helperExplanation: String {
        switch state.availability {
        case .connecting:
            return "Starting up — waiting for the background helper."
        case .notInstalled:
            return "OpenVPN needs a background helper before you can connect."
        case .needsUpdate:
            return "The installed background helper is from an older version of this app."
        case .ready:
            return ""
        }
    }
}

// MARK: - One row

@MainActor
private struct ProfileRow: View {
    @ObservedObject var state: AppState
    let profile: Profile

    @State private var isEditingName = false
    @State private var draftName = ""
    @State private var renameError: String?
    @State private var isHovering = false
    @FocusState private var isNameFieldFocused: Bool

    /// True only for the profile the helper is currently working on.
    private var isActive: Bool {
        state.status.profileID == profile.id && state.status.state != .disconnected
    }

    private var indicatorColor: Color {
        switch state.status.state {
        case .connected: return .green
        case .failed: return .red
        default: return .orange
        }
    }

    private var canDisconnect: Bool {
        isActive && (state.status.state == .connected || state.status.state.isBusy)
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                if isEditingName {
                    nameField
                } else {
                    Text(profile.name)
                        .font(.headline)
                        .lineLimit(1)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { beginRename() }
                }
                if let summary = profile.remoteSummary {
                    Text(summary)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            // Without the extra priority the text field only wins half of the free space.
            .layoutPriority(isEditingName ? 1 : 0)

            renameButton

            Spacer(minLength: 8)

            if isActive {
                HStack(spacing: 5) {
                    Circle()
                        .fill(indicatorColor)
                        .frame(width: 8, height: 8)
                    Text(state.status.state.displayName)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            if canDisconnect {
                Button("Disconnect") { state.disconnect() }
            } else {
                Button("Connect") { state.connect(to: profile) }
            }
        }
        .padding(.vertical, 4)
        .onHover { isHovering = $0 }
        .contextMenu {
            Button("Connect") { state.connect(to: profile) }
            Button("Rename…") { beginRename() }
            if profile.savesPassword {
                Button("Clear Saved Password") { state.store.setPassword(nil, for: profile) }
            }
            Divider()
            Button("Delete", role: .destructive) { confirmDelete() }
        }
    }

    // MARK: Renaming

    private var nameField: some View {
        VStack(alignment: .leading, spacing: 2) {
            TextField("Name", text: $draftName)
                .textFieldStyle(.roundedBorder)
                .font(.headline)
                .focused($isNameFieldFocused)
                .onSubmit { commitRename() }
                .onExitCommand { cancelRename() }
                .onChange(of: draftName) { _ in renameError = nil }
                .onChange(of: isNameFieldFocused) { focused in
                    if !focused { commitRename() }
                }
                .onAppear {
                    isNameFieldFocused = true
                    // SwiftUI cannot select a text field's contents, and the field editor only
                    // becomes first responder after this update lands.
                    DispatchQueue.main.async {
                        (NSApp.keyWindow?.firstResponder as? NSTextView)?.selectAll(nil)
                    }
                }

            if let renameError {
                Text(renameError)
                    .font(.caption)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Kept in the layout even when hidden so the row does not shift on hover.
    private var renameButton: some View {
        Button {
            beginRename()
        } label: {
            Image(systemName: "pencil")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help("Rename")
        .accessibilityLabel("Rename \(profile.name)")
        .opacity(isHovering && !isEditingName ? 1 : 0)
        .disabled(!isHovering || isEditingName)
    }

    private func beginRename() {
        draftName = profile.name
        renameError = nil
        isEditingName = true
    }

    private func cancelRename() {
        isEditingName = false
        renameError = nil
    }

    private func commitRename() {
        guard isEditingName else { return }

        if draftName.trimmingCharacters(in: .whitespacesAndNewlines) == profile.name {
            isEditingName = false
            return
        }

        do {
            try state.store.rename(profile, to: draftName)
            isEditingName = false
        } catch {
            // Staying in edit mode with the reason on screen beats silently discarding the typing.
            renameError = error.localizedDescription
            isNameFieldFocused = true
        }
    }

    private func confirmDelete() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete '\(profile.name)'?"
        alert.informativeText = """
        The profile file is removed from this Mac, along with any password saved for it in \
        your Keychain. Your original .ovpn file is not touched.
        """
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        state.delete(profile)
    }
}
