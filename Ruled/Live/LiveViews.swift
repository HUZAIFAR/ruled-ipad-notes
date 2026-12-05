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
        guard let session = live.currentSession else { return "Offline" }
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
    @State private var naming = false
    @State private var newName = ""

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
        .frame(width: 360)
        .onAppear { live.startBrowsing() }
        .alert("New Session", isPresented: $naming) {
            TextField("Math, CS…", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Share") { live.addSession(named: newName) }
        } message: {
            Text("Name it after the Claude session that should see this note.")
        }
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
                ForEach(live.sessions, id: \.self) { name in
                    Divider().padding(.leading, 14)
                    row(name, detail: nil, selected: live.currentSession == name) {
                        live.share(with: name)
                    }
                    .contextMenu {
                        Button("Remove from List", role: .destructive) { live.removeSession(name) }
                            .disabled(live.currentSession == name)
                    }
                }
                Divider().padding(.leading, 14)
                Button {
                    newName = ""
                    naming = true
                } label: {
                    Label("New Session…", systemImage: "plus")
                        .font(.subheadline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .frame(height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemBackground)))
        }
    }

    private func row(_ title: String, detail: String?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.subheadline.weight(selected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                    if let detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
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
            .frame(minHeight: 44)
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
                Text("In your \(session) session, ask Claude to “check my work”.")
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
