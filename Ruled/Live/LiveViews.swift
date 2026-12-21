import SwiftUI

/// Toolbar button: shows whether this note is shared (and getting through) and opens the Live panel.
struct LiveButton: View {
    @ObservedObject private var live = LiveShareService.shared
    @Environment(\.horizontalSizeClass) private var sizeClass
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
            // A popover can't be wider than its window: in Slide Over and narrow
            // Split View (compact width) the panel narrows to fit.
            LivePanel(width: sizeClass == .compact ? 300 : 400)
                .presentationCompactAdaptation(.popover)
        }
        .accessibilityLabel("Live to Computer")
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
        guard let session = live.currentSession else { return "Offline" }
        let name = "\(session.title) (\(session.provider.label))"
        switch live.indicator {
        case .off, .upToDate: return "Shared with \(name), up to date"
        case .sending: return "Shared with \(name), sending"
        case .problem: return live.lastError ?? "Shared with \(name), needs attention"
        }
    }
}

/// Pick which agent (Claude Code, Gemini Antigravity, or Codex) and session
/// sees this note, connect a Mac, and see whether pages are getting there.
struct LivePanel: View {
    /// At most this wide; LiveButton passes less when the window is narrow.
    var width: CGFloat = 400
    @ObservedObject private var live = LiveShareService.shared
    @Environment(\.openURL) private var openURL
    @AppStorage("live.selectedProvider") private var storedProvider: String = AgentProvider.claude.rawValue
    @State private var selectedProvider: AgentProvider = .claude
    @State private var showAll = false
    @State private var code = ""
    @State private var confirmForget = false
    @FocusState private var codeFocused: Bool
    private static let shortList = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Live to Computer")
                    .font(.headline)
                Text("Share this note with Claude Code, Antigravity, or Codex on your Mac or Windows PC as you write.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            content
        }
        .padding(width < 360 ? 16 : 20)
        .frame(width: width)
        .onAppear {
            if let current = live.currentSession {
                selectedProvider = current.provider
            } else if let saved = AgentProvider(rawValue: storedProvider) {
                selectedProvider = saved
            }
            live.panelDidAppear()
        }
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
                turnOff
            }
        } else if let pairing = live.pairing {
            pairingView(pairing)
        } else if let paired = live.paired {
            VStack(alignment: .leading, spacing: 12) {
                if live.pairedMacMissing, !live.otherMacs.isEmpty {
                    otherMacs(missing: paired.name)
                }
                if live.waitingSession != nil { turnOff }
                providerPicker
                sessionPicker
                status
                macFooter(paired)
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                macList
                turnOff
            }
        }
    }

    /// Off for this note where the session list, with its own Off row, isn't shown
    /// or doesn't have the note's session.
    @ViewBuilder
    private var turnOff: some View {
        if let session = live.currentSession ?? live.waitingSession {
            VStack(alignment: .leading, spacing: 2) {
                Text(live.currentSession != nil
                     ? "This note is shared with “\(session.title)”."
                     : "This note was shared with “\(session.title)” on a computer that isn’t connected now, so it isn’t being sent. Connecting that computer again carries on.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Turn Off for This Note") { live.share(with: nil) }
                    .font(.footnote.weight(.semibold))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemBackground)))
        }
    }

    // MARK: Provider Switcher

    private var providerPicker: some View {
        HStack(spacing: 6) {
            ForEach(AgentProvider.allCases) { provider in
                let active = selectedProvider == provider
                let count = live.sessions(for: provider).count
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        selectedProvider = provider
                        storedProvider = provider.rawValue
                        showAll = false
                    }
                } label: {
                    VStack(spacing: 3) {
                        HStack(spacing: 4) {
                            Image(systemName: provider.symbol)
                                .font(.system(size: 12, weight: .semibold))
                            Text(provider.shortLabel)
                                .font(.system(size: 12.5, weight: .semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        if case .loaded = live.sessionList {
                            Text(count == 1 ? "1 session" : "\(count)")
                                .font(.system(size: 10.5).monospacedDigit())
                                .opacity(active ? 0.9 : 0.6)
                        }
                    }
                    .foregroundStyle(active ? Color.white : Color.primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(active ? provider.accentColor : Color(uiColor: .secondarySystemBackground))
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(provider.label)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
    }

    // MARK: Sessions

    private var sessions: [ClaudeSession] {
        var list = live.sessions(for: selectedProvider)
        if let current = live.currentSession,
           current.provider == selectedProvider,
           !list.contains(where: { $0.id == current.id }) {
            list.insert(current, at: 0)
        }
        return list
    }

    private var sessionPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(selectedProvider.label) sessions")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            VStack(spacing: 0) {
                if let current = live.currentSession, current.provider != selectedProvider {
                    Text("Currently sharing with “\(current.title)” on \(current.provider.label).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 14)
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                row("Off", detail: "Stays on this iPad", selected: live.currentSession == nil) {
                    live.share(with: nil)
                }
                let all = sessions
                let shown = showAll ? all : Array(all.prefix(Self.shortList))
                if showAll && all.count > Self.shortList {
                    ScrollView {
                        VStack(spacing: 0) { sessionRows(shown) }
                    }
                    .frame(height: 280)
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
                Text("Loading sessions from your computer…")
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
            if !live.supportedProviders.contains(selectedProvider) {
                Divider().padding(.leading, 14)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Update Ruled Live on your computer (re-run mac/install.sh or windows\\install.ps1) to list \(selectedProvider.label) sessions.")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Refresh") { live.refreshSessions() }
                        .font(.footnote.weight(.semibold))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            } else if total == 0 {
                Divider().padding(.leading, 14)
                VStack(alignment: .leading, spacing: 6) {
                    Text("No recent \(selectedProvider.label) sessions from the last 30 days on this computer. Start one, then tap Refresh.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Refresh") { live.refreshSessions() }
                        .font(.footnote.weight(.semibold))
                }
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
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var status: some View {
        if let session = live.currentSession {
            VStack(alignment: .leading, spacing: 5) {
                Group {
                    if let error = live.lastError, live.sessionList != .failed(error) {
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
                Text("In “\(session.title)” in \(session.provider.label), ask “check my work”.")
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
                Button("Forget This Mac", role: .destructive) { confirmForget = true }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 17))
                    .frame(width: 30, height: 30)
            }
            .accessibilityLabel("Mac options")
        }
        .alert("Forget \(paired.name)?", isPresented: $confirmForget) {
            Button("Forget This Mac", role: .destructive) { live.forgetMac() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This iPad stops sending notes to it. To connect again, you’ll need the security code it shows.")
        }
    }

    // MARK: Connecting a Mac

    @ViewBuilder
    private func pairingView(_ pairing: LiveShareService.Pairing) -> some View {
        switch pairing {
        case .asking(let mac):
            HStack(spacing: 12) {
                ProgressView()
                Text("Asking \(mac.name) for its security code…")
                    .font(.subheadline)
                Spacer(minLength: 8)
                Button("Cancel") { live.cancelPairing() }
                    .font(.subheadline)
            }
        case .enterCode(let mac, _), .checking(let mac):
            let checking: Bool = { if case .checking = pairing { return true } else { return false } }()
            let message: String? = { if case .enterCode(_, let text) = pairing { return text } else { return nil } }()
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Enter the security code")
                        .font(.subheadline.weight(.semibold))
                    Text("\(mac.name) is showing a 6-digit code. It changes every day; this iPad only needs it once.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                TextField("000000", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .font(.system(size: 30, weight: .semibold, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemBackground)))
                    .focused($codeFocused)
                    .disabled(checking)
                    .onChange(of: code) { _, typed in
                        let digits = String(typed.filter { $0.isASCII && $0.isNumber }.prefix(6))
                        if digits != typed { code = digits }
                        if digits.count == 6, !checking { live.submitCode(digits) }
                    }
                    .onAppear {
                        code = ""
                        codeFocused = true
                    }
                if checking {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Checking…").font(.footnote).foregroundStyle(.secondary)
                    }
                } else if let message {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .onAppear { code = "" }
                        .onChange(of: message) { _, _ in code = "" }
                }
                HStack {
                    Button("Show the Code Again") { live.showCodeAgain() }
                        .font(.footnote)
                        .disabled(checking)
                    Spacer()
                    Button("Cancel") { live.cancelPairing() }
                        .font(.footnote)
                }
            }
        }
    }

    private func otherMacs(missing name: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(name) isn’t on this network. Connect another Mac:")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(live.otherMacs) { mac in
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
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.orange.opacity(0.08)))
    }

    private var macList: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect your computer")
                .font(.subheadline.weight(.semibold))
            if live.macs.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Looking for computers running Ruled Live…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text("Install and start the Ruled Live companion on your Mac or Windows PC on the same Wi‑Fi. Until then, notes stay on this iPad.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Link(destination: LiveShareService.companionRepoURL) {
                    Label("Get Ruled Live for Mac & Windows", systemImage: "arrow.down.circle")
                        .font(.footnote.weight(.semibold))
                }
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
