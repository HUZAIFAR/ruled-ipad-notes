import SwiftUI

/// Toolbar button: shows whether Live is on (and working) and opens its panel.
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
        switch live.indicator {
        case .off: return "Off"
        case .upToDate: return "Up to date"
        case .sending: return "Sending"
        case .problem: return live.lastError ?? "Needs attention"
        }
    }
}

/// Turn Live on, pick and connect a Mac, and see whether pages are getting there.
struct LivePanel: View {
    @ObservedObject private var live = LiveShareService.shared
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Toggle(isOn: $live.isEnabled) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Live to Mac")
                        .font(.headline)
                    Text("Sends the note you’re writing to your Mac, so Claude Code can read it.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(.green)

            if live.isEnabled {
                Divider()
                content
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear { live.startBrowsing() }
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
            pairedView(paired)
        } else {
            macList
        }
    }

    private func pairedView(_ paired: LiveShareService.PairedMac) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 22))
                    .foregroundStyle(.secondary)
                    .frame(width: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(paired.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    status
                }
                Spacer(minLength: 8)
                Menu {
                    Button("Forget This Mac", role: .destructive) { live.forgetMac() }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 18))
                        .frame(width: 32, height: 32)
                }
                .accessibilityLabel("More")
            }
            Text("In Claude, ask “check my work”. Claude reads the newest page straight from your Mac.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var status: some View {
        Group {
            if let error = live.lastError {
                Text(error).foregroundStyle(.orange)
            } else if live.isSending {
                Text(live.pagesLeft > 1 ? "Sending \(live.pagesLeft) pages…" : "Sending…")
                    .foregroundStyle(.secondary)
            } else if let sent = live.lastSent {
                (Text("Up to date · ") + Text(sent, style: .relative) + Text(" ago"))
                    .foregroundStyle(.secondary)
            } else {
                Text("Connecting…").foregroundStyle(.secondary)
            }
        }
        .font(.footnote)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var macList: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose your Mac")
                .font(.subheadline.weight(.semibold))
            if live.macs.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Looking for Macs running Ruled Live…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text("Start Ruled Live on your Mac. The iPad and the Mac need to be on the same Wi‑Fi.")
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
