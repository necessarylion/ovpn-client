import AppKit
import OVPNShared
import SwiftUI
import UniformTypeIdentifiers

/// A plain window over `AppState.logLines`, for when a connection fails and the menu's
/// one-line detail is not enough.
@MainActor
final class LogWindowController: NSWindowController {
    private let state: AppState

    init(state: AppState) {
        self.state = state

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 460),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Connection Log"
        window.minSize = NSSize(width: 480, height: 300)
        window.center()
        window.contentViewController = NSHostingController(rootView: LogView(state: state))
        // Closing the window must not deallocate it, or reopening from the menu crashes.
        window.isReleasedWhenClosed = false

        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("LogWindowController is not loaded from a nib")
    }

    func show() {
        // The real buffer lives in the helper, so pull it in: the window is usually opened
        // after something already went wrong.
        state.requestRecentLog()
        // Without a Dock icon the window would come up behind whatever the user was doing.
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
struct LogView: View {
    @ObservedObject var state: AppState

    @State private var autoScroll = true
    @State private var filter = ""

    /// The buffer is trimmed from the front once it passes 800 lines, so a row's position is
    /// not a durable identity on its own.
    private struct Row: Identifiable {
        let id: String
        let line: LogLine
    }

    private var rows: [Row] {
        let needle = filter.trimmingCharacters(in: .whitespaces)
        return state.logLines.enumerated().compactMap { index, line in
            if !needle.isEmpty, line.text.range(of: needle, options: .caseInsensitive) == nil {
                return nil
            }
            return Row(id: "\(line.timestamp.timeIntervalSince1970)-\(index)-\(line.text)", line: line)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            content
        }
        .frame(minWidth: 480, minHeight: 300)
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button("Copy All", action: copyAll)
                .disabled(state.logLines.isEmpty)
            Button("Save…", action: save)
                .disabled(state.logLines.isEmpty)
            Toggle("Auto-scroll", isOn: $autoScroll)
                .toggleStyle(.checkbox)

            Spacer(minLength: 8)

            TextField("Filter", text: $filter)
                .textFieldStyle(.roundedBorder)
                .frame(width: 170)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var content: some View {
        if state.logLines.isEmpty {
            placeholder("No log output yet.")
        } else if rows.isEmpty {
            placeholder("No lines match the filter.")
        } else {
            ScrollViewReader { proxy in
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(rows) { row in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(Formatters.logTime(row.line.timestamp))
                                    .foregroundStyle(.secondary)
                                Text(row.line.text)
                            }
                            .id(row.id)
                        }
                    }
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    // OpenVPN prints long option and route lines; wrapping them shreds the
                    // timestamp gutter, so the stack keeps its natural width and scrolls sideways.
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                .background(Color(nsColor: .textBackgroundColor))
                .onAppear { scrollToNewest(proxy) }
                .onChange(of: rows.count) { _ in scrollToNewest(proxy) }
                .onChange(of: autoScroll) { _ in scrollToNewest(proxy) }
            }
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
    }

    private func scrollToNewest(_ proxy: ScrollViewProxy) {
        guard autoScroll, let last = rows.last else { return }
        proxy.scrollTo(last.id, anchor: .bottom)
    }

    // MARK: - Actions

    private func logText() -> String {
        state.logLines
            .map { "\(Formatters.logTime($0.timestamp))  \($0.text)" }
            .joined(separator: "\n")
    }

    private func copyAll() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(logText(), forType: .string)
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "ovpn-client-log.txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            try (logText() + "\n").write(to: url, atomically: true, encoding: .utf8)
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Could not save the log"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }
}
