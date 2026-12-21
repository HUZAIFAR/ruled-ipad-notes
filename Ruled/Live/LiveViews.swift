import SwiftUI

private extension Color {
    /// Small text on the panel. The system's secondary colour is too faint for it.
    static let liveDetail = Color(uiColor: .label).opacity(0.68)
    /// Orange dark enough to read as small text on white.
    static let liveWarning = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? .systemOrange : UIColor(red: 0.70, green: 0.33, blue: 0, alpha: 1)
    })
}

/// Pick which agent (Claude Code, Gemini Antigravity, or Codex) and session
/// sees this note, connect a Mac, and see whether pages are getting there.
struct LivePanel: View {
    /// At most this wide, and narrower when the window is: a popover can't be wider
    /// than its window. The toolbar passes 300 in Slide Over and narrow Split View,
    /// because inside a popover the size class doesn't tell.
    var width: CGFloat = 400
    @ObservedObject private var live = LiveShareService.shared
    @Environment(\.openURL) private var openURL
    @AppStorage("live.selectedProvider") private var storedProvider: String = AgentProvider.claude.rawValue
    @State private var selectedProvider: AgentProvider = .claude
    @State private var showAll = false
    @State private var code = ""
    @State private var confirmForget = false
    @State private var confirmTurnOff = false
    @Environment(\.dismiss) private var dismiss
    @FocusState private var codeFocused: Bool
    private static let shortList = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if live.consent == .given {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Live to Computer")
                        .font(.headline)
                    Text("Share this note with Claude Code, Antigravity, or Codex on your Mac or Windows PC as you write.")
                        .font(.footnote)
                        .foregroundStyle(Color.liveDetail)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                content
            } else {
                LiveConsentView { agreed in if !agreed { dismiss() } }
                turnOff
            }
        }
        .padding(width < 360 ? 16 : 20)
        .frame(idealWidth: width, maxWidth: width)
        // Solid, so the note behind a see-through popover can't wash the text out.
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .onAppear {
            if let current = live.currentSession {
                selectedProvider = current.provider
            } else if let saved = AgentProvider(rawValue: storedProvider) {
                selectedProvider = saved
            }
            live.panelDidAppear()
        }
        .onDisappear { live.panelDidDisappear() }
        .alert("Turn off Live to Computer?", isPresented: $confirmTurnOff) {
            Button("Turn Off", role: .destructive) { live.withdrawConsent() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Ruled stops sending notes and looking for your computer, and every note goes back to Off. Pages already sent stay on the computer.")
        }
    }

    @ViewBuilder
    private var content: some View {
        if live.localNetworkDenied {
            VStack(alignment: .leading, spacing: 8) {
                Label("Allow Local Network", systemImage: "wifi.exclamationmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.liveWarning)
                Text("Ruled needs Local Network access to find your Mac. Turn it on in Settings › Ruled.")
                    .font(.footnote)
                    .foregroundStyle(Color.liveDetail)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .font(.subheadline.weight(.semibold))
                turnOff
                turnOffLive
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
                LivePrivacyLink()
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                macList
                turnOff
                turnOffLive
            }
        }
    }

    /// Takes the consent back. With a computer connected it's under ••• instead.
    private var turnOffLive: some View {
        HStack(spacing: 16) {
            Button("Turn Off Live to Computer…") { confirmTurnOff = true }
                .font(.footnote)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            LivePrivacyLink()
        }
    }

    /// Off for this note where the session list, with its own Off row, isn't shown
    /// or doesn't have the note's session.
    @ViewBuilder
    private var turnOff: some View {
        if let session = live.currentSession ?? live.waitingSession {
            VStack(alignment: .leading, spacing: 2) {
                Text(turnOffReason(session))
                    .font(.footnote)
                    .foregroundStyle(Color.liveDetail)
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

    private func turnOffReason(_ session: ClaudeSession) -> String {
        if live.currentSession != nil { return "This note is shared with “\(session.title)”." }
        if live.consent != .given {
            return "This note was shared with “\(session.title)”. It isn’t being sent unless you continue."
        }
        return "This note was shared with “\(session.title)” on a computer that isn’t connected now, so it isn’t being sent. Connecting that computer again carries on. If Ruled Live was reinstalled on it, pick a session again."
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
                .foregroundStyle(Color.liveDetail)
                .textCase(.uppercase)
            VStack(spacing: 0) {
                if let current = live.currentSession, current.provider != selectedProvider {
                    Text("Currently sharing with “\(current.title)” on \(current.provider.label).")
                        .font(.caption)
                        .foregroundStyle(Color.liveDetail)
                        .padding(.horizontal, 14)
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                row("Off", detail: "Stays on this \(ThisDevice.name)", selected: live.currentSession == nil) {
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
                    .foregroundStyle(Color.liveDetail)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        case .failed(let message):
            Divider().padding(.leading, 14)
            HStack(spacing: 10) {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(Color.liveWarning)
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
                        .foregroundStyle(Color.liveWarning)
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
                        .foregroundStyle(Color.liveDetail)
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
                            .foregroundStyle(Color.liveDetail)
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
                            .foregroundStyle(Color.liveWarning)
                    } else if live.isSending {
                        Label(live.pagesLeft > 1 ? "Sending \(live.pagesLeft) pages…" : "Sending…",
                              systemImage: "arrow.up.circle")
                            .foregroundStyle(Color.liveDetail)
                    } else if let sent = live.lastSent {
                        Label {
                            Text("Up to date · ") + Text(sent, style: .relative) + Text(" ago")
                        } icon: {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                        .foregroundStyle(Color.liveDetail)
                    } else {
                        Label("Connecting…", systemImage: "circle.dotted")
                            .foregroundStyle(Color.liveDetail)
                    }
                }
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
                Text("In “\(session.title)” in \(session.provider.label), ask “check my work”.")
                    .font(.footnote)
                    .foregroundStyle(Color.liveDetail)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func macFooter(_ paired: LiveShareService.PairedMac) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "laptopcomputer")
                .foregroundStyle(Color.liveDetail)
            Text(paired.name)
                .font(.footnote)
                .foregroundStyle(Color.liveDetail)
                .lineLimit(1)
            Spacer(minLength: 8)
            Menu {
                Button("Forget This Mac", role: .destructive) { confirmForget = true }
                Button("Turn Off Live to Computer…", role: .destructive) { confirmTurnOff = true }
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
            Text("This \(ThisDevice.name) stops sending notes to it. To connect again, you’ll need the security code it shows.")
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
                    Text("\(mac.name) is showing a 6-digit code. It changes every day; this \(ThisDevice.name) only needs it once.")
                        .font(.footnote)
                        .foregroundStyle(Color.liveDetail)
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
                        Text("Checking…").font(.footnote).foregroundStyle(Color.liveDetail)
                    }
                } else if let message {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(Color.liveWarning)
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
                .foregroundStyle(Color.liveDetail)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(live.otherMacs) { mac in
                HStack(spacing: 12) {
                    Image(systemName: "laptopcomputer")
                        .foregroundStyle(Color.liveDetail)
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
                        .foregroundStyle(Color.liveDetail)
                }
                Text("Install and start the Ruled Live companion on your Mac or Windows PC on the same Wi‑Fi. Until then, notes stay on this \(ThisDevice.name).")
                    .font(.footnote)
                    .foregroundStyle(Color.liveDetail)
                    .fixedSize(horizontal: false, vertical: true)
                Link(destination: LiveShareService.companionRepoURL) {
                    Label("Get Ruled Live for Mac & Windows", systemImage: "arrow.down.circle")
                        .font(.footnote.weight(.semibold))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
            } else {
                ForEach(live.macs) { mac in
                    HStack(spacing: 12) {
                        Image(systemName: "laptopcomputer")
                            .foregroundStyle(Color.liveDetail)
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
                    .foregroundStyle(Color.liveWarning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The way to the privacy policy from the consent question and the Live panel.
struct LivePrivacyLink: View {
    var body: some View {
        Link("Privacy Policy", destination: RuledLinks.privacyPolicy)
            .font(.footnote)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }
}

/// Asked once, before Ruled looks for a computer or sends anything: where shared
/// notes go, and which AI assistants can read them there. Raise
/// `LiveShareService.consentVersion` if what it says changes in substance.
struct LiveConsentView: View {
    /// After the answer is stored: whether the user agreed.
    let onAnswer: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Share notes with your computer?")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            point("laptopcomputer", "Notes you share go over your local network to Ruled Live, the companion on your own Mac or PC. It gets the note’s pages (handwriting, typed text, pictures and PDF pages), its title and your \(ThisDevice.name)’s name.")
            point("sparkles", "AI assistants you run on that computer can read them: Claude Code (Anthropic), Codex (OpenAI) and Antigravity (Google). They may send them to those companies, under those companies’ own terms and privacy policies.")
            point("hand.raised", "Ruled doesn’t send your notes anywhere else. You choose which notes to share. You can turn a note Off, or turn off Live to Computer in the Live panel, at any time. Pages already sent stay on the computer until you delete them there.")
            LivePrivacyLink()
            HStack(spacing: 12) {
                Button { answer(false) } label: {
                    Text("Not Now").frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.bordered)
                Button { answer(true) } label: {
                    Text("Continue").frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func point(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(Color.accentColor)
                .frame(width: 24)
                .accessibilityHidden(true)
            Text(text)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func answer(_ agreed: Bool) {
        if agreed {
            LiveShareService.shared.giveConsent()
        } else {
            LiveShareService.shared.declineConsent()
        }
        onAnswer(agreed)
    }

    /// As a sheet over the editor. Not while something else is on screen: the Live
    /// panel asks the same question whenever it's opened.
    @MainActor
    static func present(over editor: UIViewController) {
        guard let root = editor.viewIfLoaded?.window?.rootViewController, root.presentedViewController == nil else { return }
        let sheet = UIHostingController(rootView: AnyView(EmptyView()))
        sheet.rootView = AnyView(
            ScrollView {  // for a small window or very large text
                LiveConsentView { [weak sheet] _ in sheet?.dismiss(animated: true) }
                    .padding(24)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(idealWidth: 440, maxWidth: 440)
        )
        sheet.modalPresentationStyle = .formSheet
        sheet.isModalInPresentation = true  // it needs an answer
        sheet.sizingOptions = .preferredContentSize
        root.present(sheet, animated: true)
    }
}
