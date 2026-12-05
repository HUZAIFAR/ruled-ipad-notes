import Network
import PencilKit
import SwiftUI
import UIKit

/// The note open in the editor, as Live sends it.
struct LiveSnapshot {
    let noteID: UUID
    let title: String
    let style: PaperStyle
    let drawing: PKDrawing
    let pageCount: Int
    /// 1-based.
    let currentPage: Int
    let editedAt: Date
}

/// Where Live gets the open note from: the editor.
@MainActor
protocol LiveNoteSource: AnyObject {
    /// nil while the note can't be captured (in the middle of a box drag);
    /// Live tries again a moment later.
    func liveSnapshot() -> LiveSnapshot?
}

/// What the Mac's note.json reports about the iPad.
enum LiveState: String {
    /// Ruled is open on this note.
    case writing
    /// Ruled went to the background (say, to ask Claude): the pages are complete.
    case away
    /// The note was closed.
    case closed
}

/// Sends the open note to Ruled Live on a Mac on the same network, so Claude
/// Code there can read it while you write. The page on screen goes first, then
/// any other page that changed. Whether Live is on, the paired Mac and its
/// token are remembered across launches.
@MainActor
final class LiveShareService: ObservableObject {
    static let shared = LiveShareService()
    static let serviceType = "_ruledlive._tcp"
    static let protocolVersion = 1

    struct Mac: Identifiable, Equatable {
        let id: String
        let name: String
        let endpoint: NWEndpoint
    }

    struct PairedMac: Codable, Equatable {
        let id: String
        var name: String
    }

    enum Indicator { case off, upToDate, sending, problem }

    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Keys.enabled)
            if isEnabled {
                startBrowsing()
                startHeartbeat()
                requestSync()
            } else {
                currentRequest = nil
                debounceTask?.cancel()
                syncTask?.cancel()
                stopHeartbeat()
                lastError = nil
            }
        }
    }
    @Published private(set) var paired: PairedMac?
    @Published private(set) var macs: [Mac] = []
    @Published private(set) var localNetworkDenied = false
    @Published private(set) var pairingWith: String?
    @Published private(set) var pairingError: String?
    @Published private(set) var isSending = false
    @Published private(set) var pagesLeft = 0
    @Published private(set) var lastSent: Date?
    @Published private(set) var lastError: String?

    private weak var source: LiveNoteSource?
    private var browser: NWBrowser?
    private var syncTask: Task<Void, Never>?
    private var pairingTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var heartbeat: Timer?
    /// A sync of the open note waiting to run, and the state to report.
    private var currentRequest: LiveState?
    /// Notes just closed, still owed a final "closed" pass.
    private var closedQueue: [LiveSnapshot] = []
    private var firstUnsentChange: Date?
    private var retryDelay: TimeInterval = 2
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private let defaults = UserDefaults.standard

    private enum Keys {
        static let enabled = "live.enabled"
        static let paired = "live.pairedMac"
        static let deviceID = "live.deviceID"
    }

    private static let timestamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        return formatter
    }()

    private init() {
        isEnabled = defaults.bool(forKey: Keys.enabled)
        if let data = defaults.data(forKey: Keys.paired),
           let mac = try? JSONDecoder().decode(PairedMac.self, from: data),
           LiveKeychain.token(for: mac.id) != nil {
            paired = mac
        }
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appWillResignActive() }
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appDidBecomeActive() }
        }
    }

    // MARK: Status for the toolbar and panel

    var indicator: Indicator {
        guard isEnabled else { return .off }
        if paired == nil || localNetworkDenied || lastError != nil { return .problem }
        if isSending || lastSent == nil { return .sending }
        return .upToDate
    }

    // MARK: The open note

    func attach(_ source: LiveNoteSource) {
        self.source = source
        lastSent = nil
        lastError = nil
        retryDelay = 2
        guard isEnabled else { return }
        startBrowsing()
        startHeartbeat()
        requestSync()
    }

    func detach(_ source: LiveNoteSource) {
        guard self.source === source else { return }
        if isEnabled, paired != nil, let snapshot = source.liveSnapshot() {
            closedQueue.append(snapshot)
        }
        self.source = nil
        currentRequest = nil
        debounceTask?.cancel()
        stopHeartbeat()
        pump()
    }

    /// Ink, a page, the title or the page style changed. Sends after a short
    /// pause in writing, and at least every few seconds while writing goes on.
    func noteDidChange() {
        guard isEnabled, paired != nil, source != nil else { return }
        let now = Date()
        if firstUnsentChange == nil { firstUnsentChange = now }
        let waiting = now.timeIntervalSince(firstUnsentChange ?? now)
        schedule(after: waiting > 4 ? 0 : 0.8)
    }

    // MARK: Sending

    private func schedule(after delay: TimeInterval, state: LiveState = .writing) {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled else { return }
            self?.requestSync(state)
        }
    }

    func requestSync(_ state: LiveState = .writing) {
        guard isEnabled, paired != nil, source != nil else { return }
        currentRequest = state
        pump()
    }

    /// Something else is waiting: a long upload stops early and the next pass
    /// carries on, the page on screen first again.
    private var hasNewerWork: Bool { currentRequest != nil || !closedQueue.isEmpty }

    /// Starts the next pass if none is running. One pass at a time.
    private func pump() {
        guard syncTask == nil else { return }
        let snapshot: LiveSnapshot
        let state: LiveState
        if !closedQueue.isEmpty {
            snapshot = closedQueue.removeFirst()
            state = .closed
        } else if let requested = currentRequest, let source {
            guard let captured = source.liveSnapshot() else {
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    self?.pump()
                }
                return
            }
            currentRequest = nil
            firstUnsentChange = nil
            snapshot = captured
            state = requested
        } else {
            currentRequest = nil
            endBackgroundTask()
            return
        }
        syncTask = Task { [weak self] in
            await self?.send(snapshot, state: state)
            self?.syncTask = nil
            self?.pump()
        }
    }

    private func send(_ snapshot: LiveSnapshot, state: LiveState) async {
        guard let paired, let token = LiveKeychain.token(for: paired.id) else { return }
        guard let mac = macs.first(where: { $0.id == paired.id }) else {
            lastError = "Looking for \(paired.name)…"
            if state == .writing { retryLater() }
            return
        }
        isSending = true
        defer {
            isSending = false
            pagesLeft = 0
        }
        let connection = LiveConnection(to: mac.endpoint)
        defer { connection.close() }
        do {
            try await connection.open(timeout: 6)
            let hello = try await connection.request([
                "type": "hello", "protocol": Self.protocolVersion, "token": token,
                "noteId": snapshot.noteID.uuidString, "title": snapshot.title,
            ], timeout: 10)
            switch hello.type {
            case "ready":
                break
            case "unauthorized":
                forget(message: "\(paired.name) no longer accepts this iPad. Connect again.")
                return
            default:
                throw LiveError.refused(hello.string("message") ?? "\(paired.name) didn't accept the note.")
            }
            let stored = hello.fields["pages"] as? [String: String] ?? [:]
            let drawing = snapshot.drawing, pageCount = snapshot.pageCount, style = snapshot.style
            let fingerprints = await Task.detached(priority: .userInitiated) {
                LivePages.fingerprints(of: drawing, pageCount: pageCount, style: style)
            }.value
            var queue = LivePages.sendOrder(pageCount: pageCount, current: snapshot.currentPage)
                .filter { stored[String($0)] != fingerprints[$0] }
            pagesLeft = queue.count

            // The page on screen first, and tell the Mac straight away so it's
            // readable while the other pages follow.
            if queue.first == snapshot.currentPage {
                let page = queue.removeFirst()
                try await sendPage(page, of: snapshot, fingerprint: fingerprints[page] ?? "0", over: connection)
                pagesLeft = queue.count
            }
            try await commit(snapshot, state: state, over: connection)
            lastSent = Date()
            lastError = nil

            var sentMore = false
            for page in queue {
                if hasNewerWork || Task.isCancelled { break }
                try await sendPage(page, of: snapshot, fingerprint: fingerprints[page] ?? "0", over: connection)
                pagesLeft -= 1
                sentMore = true
            }
            if sentMore {
                try await commit(snapshot, state: state, over: connection)
                lastSent = Date()
            }
            retryDelay = 2
        } catch {
            guard !Task.isCancelled else { return }
            lastError = describe(error, mac: mac.name)
            if state == .writing { retryLater() }
        }
    }

    private func sendPage(_ page: Int, of snapshot: LiveSnapshot, fingerprint: String,
                          over connection: LiveConnection) async throws {
        let drawing = snapshot.drawing, style = snapshot.style
        let png = await Task.detached(priority: .userInitiated) {
            NoteExporter.pagePNG(page - 1, of: drawing, style: style)
        }.value
        let reply = try await connection.request(["type": "page", "index": page, "fingerprint": fingerprint],
                                                 payload: png, timeout: 20)
        guard reply.type == "ok" else {
            throw LiveError.refused(reply.string("message") ?? "The Mac couldn't save page \(page).")
        }
    }

    private func commit(_ snapshot: LiveSnapshot, state: LiveState, over connection: LiveConnection) async throws {
        let reply = try await connection.request([
            "type": "commit", "title": snapshot.title, "pageCount": snapshot.pageCount,
            "currentPage": snapshot.currentPage, "paperStyle": snapshot.style.rawValue,
            "state": state.rawValue, "editedAt": Self.timestamp.string(from: snapshot.editedAt),
        ], timeout: 10)
        guard reply.type == "ok" else {
            throw LiveError.refused(reply.string("message") ?? "The Mac couldn't save the note.")
        }
    }

    private func retryLater() {
        guard source != nil, UIApplication.shared.applicationState == .active else { return }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 30)
        schedule(after: delay)
    }

    private func describe(_ error: Error, mac: String) -> String {
        if case .refused(let message)? = error as? LiveError { return message }
        if let network = error as? NWError, Self.isPolicyDenied(network) {
            localNetworkDenied = true
            return "Ruled isn't allowed on the local network."
        }
        return "Can't reach \(mac). Check it's awake and on the same Wi‑Fi."
    }

    // MARK: App in the background

    private func appWillResignActive() {
        guard isEnabled, paired != nil, source != nil || syncTask != nil || !closedQueue.isEmpty else { return }
        debounceTask?.cancel()
        if backgroundTask == .invalid {
            // A few seconds of background time to get the last stroke out, so
            // the page is current by the time you ask Claude about it.
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Ruled Live") { [weak self] in
                MainActor.assumeIsolated {
                    self?.syncTask?.cancel()
                    self?.endBackgroundTask()
                }
            }
        }
        if source != nil {
            requestSync(.away)
        } else {
            pump()
        }
    }

    private func appDidBecomeActive() {
        guard isEnabled, source != nil else { return }
        retryDelay = 2
        requestSync(.writing)
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// While a note is open, check in now and then so the Mac can tell an idle
    /// iPad from one that stopped sending.
    private func startHeartbeat() {
        guard source != nil else { return }
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 45, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.syncTask == nil,
                      UIApplication.shared.applicationState == .active else { return }
                self.requestSync()
            }
        }
    }

    private func stopHeartbeat() {
        heartbeat?.invalidate()
        heartbeat = nil
    }

    // MARK: Finding Macs

    func startBrowsing() {
        guard browser == nil else { return }
        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: parameters)
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.browserStateChanged(state) }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated { self?.browseResultsChanged(results) }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    private func browserStateChanged(_ state: NWBrowser.State) {
        switch state {
        case .ready:
            localNetworkDenied = false
        case .waiting(let error):
            localNetworkDenied = Self.isPolicyDenied(error)
        case .failed(let error):
            localNetworkDenied = Self.isPolicyDenied(error)
            browser?.cancel()
            browser = nil
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                self?.startBrowsing()
            }
        default:
            break
        }
    }

    private static func isPolicyDenied(_ error: NWError) -> Bool {
        if case .dns(let code) = error { return code == -65570 } // kDNSServiceErr_PolicyDenied
        return false
    }

    private func browseResultsChanged(_ results: Set<NWBrowser.Result>) {
        var found: [Mac] = []
        for result in results {
            guard case let .service(name, _, _, _) = result.endpoint else { continue }
            var id = name, display = name
            if case let .bonjour(txt) = result.metadata {
                if let value = txt["id"], !value.isEmpty { id = value }
                if let value = txt["name"], !value.isEmpty { display = value }
            }
            // The same Mac can show up once per network interface.
            if !found.contains(where: { $0.id == id }) {
                found.append(Mac(id: id, name: display, endpoint: result.endpoint))
            }
        }
        found.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        macs = found
        if !found.isEmpty { localNetworkDenied = false }
        guard let paired, let mac = found.first(where: { $0.id == paired.id }) else { return }
        if mac.name != paired.name {
            self.paired?.name = mac.name
            savePaired()
        }
        // The Mac just came back: send what it missed.
        if lastError != nil, syncTask == nil {
            retryDelay = 2
            requestSync()
        }
    }

    // MARK: Pairing

    func connect(to mac: Mac) {
        pairingTask?.cancel()
        pairingError = nil
        pairingWith = mac.name
        let request: [String: Any] = [
            "type": "pair", "protocol": Self.protocolVersion,
            "deviceName": UIDevice.current.name, "deviceId": deviceID,
        ]
        pairingTask = Task { [weak self] in
            let connection = LiveConnection(to: mac.endpoint)
            defer { connection.close() }
            do {
                try await connection.open(timeout: 8)
                // The Mac waits for someone to click Allow (up to two minutes).
                let reply = try await connection.request(request, timeout: 150)
                guard let self, !Task.isCancelled else { return }
                self.pairingWith = nil
                switch reply.type {
                case "paired":
                    guard let token = reply.string("token"), token.count == 64 else { throw LiveError.badReply }
                    LiveKeychain.save(token, for: mac.id)
                    self.paired = PairedMac(id: mac.id, name: reply.string("receiverName") ?? mac.name)
                    self.savePaired()
                    self.lastSent = nil
                    self.lastError = nil
                    if self.isEnabled { self.requestSync() } else { self.isEnabled = true }
                case "denied":
                    self.pairingError = reply.string("reason") ?? "It wasn’t allowed on \(mac.name)."
                default:
                    self.pairingError = reply.string("message") ?? "\(mac.name) couldn’t connect."
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.pairingWith = nil
                self.pairingError = "Couldn’t reach \(mac.name). Check Ruled Live is running on it and both are on the same Wi‑Fi."
            }
        }
    }

    func cancelPairing() {
        pairingTask?.cancel()
        pairingTask = nil
        pairingWith = nil
    }

    func forgetMac() {
        forget(message: nil)
    }

    private func forget(message: String?) {
        if let paired { LiveKeychain.delete(paired.id) }
        paired = nil
        savePaired()
        lastSent = nil
        lastError = nil
        pairingError = message
    }

    private func savePaired() {
        if let paired, let data = try? JSONEncoder().encode(paired) {
            defaults.set(data, forKey: Keys.paired)
        } else {
            defaults.removeObject(forKey: Keys.paired)
        }
    }

    private var deviceID: String {
        if let id = defaults.string(forKey: Keys.deviceID) { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: Keys.deviceID)
        return id
    }
}
