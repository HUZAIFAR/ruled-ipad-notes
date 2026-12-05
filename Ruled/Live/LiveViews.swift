import SwiftUI

/// Toolbar button: shows whether this note is shared (and getting through) and opens the Live panel.
struct LiveButton: View {
    @ObservedObject private var live = LiveShareService.shared
    @State private var showPanel = false

    var body: some View {
        Button { showPanel = true } label: {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 18, weight: .regular))
                .frame(width: 38, height: 38)
                .overlay(alignment: .topTrailing) {
                    if let color = indicatorColor {
                        Circle()
                            .fill(color)
                            .frame(width: 9, height: 9)
                            .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
                            .offset(x: -3, y: 6)
                    }
                }
        }
        .popover(isPresented: $showPanel, arrowEdge: .top) {
            LivePanel()
                .presentationCompactAdaptation(.popover)
        }
        .accessibilityLabel("Live to Mac")
        .accessibilityValue(accessibilityStatus)
    }

    private var indicatorColor: Color? {
        switch live.indicator {
        case .off: return nil
        case .upToDate: return .green
        case .sending: return .blue
        case .problem: return .orange
        }
    }

    private var accessibilityStatus: String {
        guard let session = live.currentSession?.title else { return "Offline" }
        switch live.indicator {
        case .off, .upToDate: return "Shared with \(session), up to date"
        case .sending: return "Shared with \(session), sending"
        case .problem: return live.lastError ?? "Shared with \(session), needs attention"
        }
    }
}

/// Pick which Claude session sees this note (or keep it offline), connect a
/// Mac, and see whether pages are getting there.
struct LivePanel: View {
    @ObservedObject private var live = LiveShareService.shared
    @Environment(\.openURL) private var openURL
    @State private var showAll = false
    private static let shortList = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Live to Mac")
                    .font(.headline)
                Text("Share this note with a Claude Code session on your Mac as you write, or keep it offline.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            content
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { live.panelDidAppear() }
        .onDisappear { live.panelDidDisappear() }
    }

    @ViewBuilder
    private var content: some View {
        if live.localNetworkDenied {
            VStack(alignment: .leading, spacing: 8) {
                Label("Allow Local Network", systemImage: "wifi.exclamationmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                Text("Ruled needs Local Network access to find your Mac. Turn it on in Settings › Ruled.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .font(.subheadline.weight(.semibold))
            }
        } else if let name = live.pairingWith {
            HStack(spacing: 12) {
                ProgressView()
                VStack(alignment: .leading, spacing: 2) {
                    Text("Click Allow on \(name)")
                        .font(.subheadline.weight(.semibold))
                    Text("Your Mac is asking whether this iPad may send notes.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button("Cancel") { live.cancelPairing() }
                    .font(.subheadline)
            }
        } else if let paired = live.paired {
            VStack(alignment: .leading, spacing: 14) {
                sessionPicker
                status
                macFooter(paired)
            }
        } else {
            macList
        }
    }

    // MARK: Sessions

    /// The current session first if it's an older one the Mac didn't list.
    private var sessions: [ClaudeSession] {
        var list = live.claudeSessions
        if let current = live.currentSession, !list.contains(where: { $0.id == current.id }) {
            list.insert(current, at: 0)
        }
        return list
    }

    private var sessionPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Share this note with")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            VStack(spacing: 0) {
                row("Off", detail: "Stays on this iPad", selected: live.currentSession == nil) {
                    live.share(with: nil)
                }
                let all = sessions
                let shown = showAll ? all : Array(all.prefix(Self.shortList))
                if showAll && all.count > Self.shortList {
                    ScrollView {
                        VStack(spacing: 0) { sessionRows(shown) }
                    }
                    .frame(height: 300)
                } else {
                    sessionRows(shown)
                }
                sessionListFooter(total: all.count)
            }
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemBackground)))
        }
    }

    @ViewBuilder
    private func sessionRows(_ list: [ClaudeSession]) -> some View {
        ForEach(list) { session in
            Divider().padding(.leading, 14)
            row(session.title, detail: detail(for: session), selected: live.currentSession?.id == session.id) {
                live.share(with: session)
            }
        }
    }

    @ViewBuilder
    private func sessionListFooter(total: Int) -> some View {
        switch live.sessionList {
        case .loading, .idle:
            Divider().padding(.leading, 14)
            HStack(spacing: 10) {
                ProgressView()
                Text("Loading your Claude sessions…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        case .failed(let message):
            Divider().padding(.leading, 14)
            HStack(spacing: 10) {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Try Again") { live.refreshSessions() }
                    .font(.footnote.weight(.semibold))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        case .loaded:
            if total == 0 {
                Divider().padding(.leading, 14)
                Text("No Claude Code sessions from the last 30 days on this Mac. Start one, then open this again.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            } else if total > Self.shortList {
                Divider().padding(.leading, 14)
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showAll.toggle() }
                } label: {
                    Text(showAll ? "Show Fewer" : "Show All \(total) Sessions")
                        .font(.subheadline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .frame(height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }
        }
    }

    private func detail(for session: ClaudeSession) -> String {
        var parts: [String] = []
        if !session.project.isEmpty, session.project != session.title { parts.append(session.project) }
        if let date = session.lastActive {
            parts.append(Self.relative.localizedString(for: date, relativeTo: Date()))
        }
        return parts.joined(separator: " · ")
    }

    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    private func row(_ title: String, detail: String?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.subheadline.weight(selected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let detail, !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var status: some View {
        if let session = live.currentSession {
            VStack(alignment: .leading, spacing: 6) {
                Group {
                    if let error = live.lastError {
                        Label(error, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.orange)
                    } else if live.isSending {
                        Label(live.pagesLeft > 1 ? "Sending \(live.pagesLeft) pages…" : "Sending…",
                              systemImage: "arrow.up.circle")
                            .foregroundStyle(.secondary)
                    } else if let sent = live.lastSent {
                        Label {
                            Text("Up to date · ") + Text(sent, style: .relative) + Text(" ago")
                        } icon: {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                        .foregroundStyle(.secondary)
                    } else {
                        Label("Connecting…", systemImage: "circle.dotted")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
                Text("In “\(session.title)” in Claude, ask “check my work”.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func macFooter(_ paired: LiveShareService.PairedMac) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "laptopcomputer")
                .foregroundStyle(.secondary)
            Text(paired.name)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            Menu {
                Button("Forget This Mac", role: .destructive) { live.forgetMac() }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 17))
                    .frame(width: 30, height: 30)
            }
            .accessibilityLabel("Mac options")
        }
    }

    // MARK: Connecting a Mac

    private var macList: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect your Mac")
                .font(.subheadline.weight(.semibold))
            if live.macs.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Looking for Macs running Ruled Live…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text("Start Ruled Live on your Mac. The iPad and the Mac need to be on the same Wi‑Fi. Until then, notes stay on this iPad.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(live.macs) { mac in
                    HStack(spacing: 12) {
                        Image(systemName: "laptopcomputer")
                            .foregroundStyle(.secondary)
                            .frame(width: 34)
                        Text(mac.name)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Button("Connect") { live.connect(to: mac) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
            }
            if let error = live.pairingError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
