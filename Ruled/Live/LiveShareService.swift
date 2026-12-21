import Network
import PencilKit
import SwiftUI
import UIKit

/// The note open in the editor, as Live sends it.
struct LiveSnapshot {
    let noteID: UUID
    let title: String
    let style: PaperStyle
    var paperColor: PaperColor = .white
    let drawing: PKDrawing
    let pageCount: Int
    /// 1-based.
    let currentPage: Int
    let editedAt: Date
    var pdfURL: URL? = nil
    var pdfPageMap: [Int?]? = nil
    var textBoxes: [PageTextBox] = []
    var pageImages: [PageImage] = []
    var cachedImages: [UUID: CGImage] = [:]
    var overlayVersion: Int = 0
    /// As on screen: pass none while they're hidden.
    var stickies: [StickyNote] = []
    var tapes: [TapeStrip] = []
    let ink = SharedPageInk()
}

/// Where Live gets the open note from: the editor.
@MainActor
protocol LiveNoteSource: AnyObject {
    var liveNoteID: UUID { get }
    /// nil while the note can't be captured (in the middle of a box drag);
    /// Live tries again a moment later.
    func liveSnapshot() -> LiveSnapshot?
}

/// Which coding agent owns a Live-to-Mac session.
enum AgentProvider: String, Codable, CaseIterable, Identifiable, Hashable {
    case claude
    case antigravity
    case codex

    var id: String { rawValue }

    var label: String {
        switch self {
        case .claude: return "Claude Code"
        case .antigravity: return "Antigravity"
        case .codex: return "Codex"
        }
    }

    var shortLabel: String {
        switch self {
        case .claude: return "Claude"
        case .antigravity: return "Antigravity"
        case .codex: return "Codex"
        }
    }

    var symbol: String {
        switch self {
        case .claude: return "sparkles"
        case .antigravity: return "atom"
        case .codex: return "terminal"
        }
    }

    var accentColor: Color {
        switch self {
        case .claude: return Color(red: 0.85, green: 0.42, blue: 0.24)
        case .antigravity: return Color(red: 0.22, green: 0.48, blue: 0.94)
        case .codex: return Color(red: 0.14, green: 0.62, blue: 0.46)
        }
    }
}

/// An eligible agent session on the Mac (Claude Code, Gemini Antigravity, or Codex).
struct ClaudeSession: Codable, Identifiable, Equatable, Hashable {
    let id: String
    var provider: AgentProvider = .claude
    var title: String
    var project: String
    var lastActive: Date?

    enum CodingKeys: String, CodingKey {
        case id, provider, title, project, lastActive
    }

    init(id: String, provider: AgentProvider = .claude, title: String, project: String, lastActive: Date? = nil) {
        self.id = id
        self.provider = provider
        self.title = title
        self.project = project
        self.lastActive = lastActive
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        provider = (try? c.decodeIfPresent(AgentProvider.self, forKey: .provider)) ?? .claude
        title = try c.decode(String.self, forKey: .title)
        project = try c.decodeIfPresent(String.self, forKey: .project) ?? ""
        lastActive = try c.decodeIfPresent(Date.self, forKey: .lastActive)
    }
}

extension ClaudeSession {
    private static let isoFormatter = ISO8601DateFormatter()

    init?(fields: [String: Any]) {
        guard let id = fields["id"] as? String, UUID(uuidString: id) != nil,
              let title = (fields["title"] as? String)?.clipped(bytes: 400) else { return nil }
        self.id = id
        self.provider = (fields["provider"] as? String).flatMap(AgentProvider.init(rawValue:)) ?? .claude
        self.title = title
        project = (fields["project"] as? String)?.clipped(bytes: 400) ?? ""
        lastActive = (fields["lastActive"] as? String).flatMap { Self.isoFormatter.date(from: $0) }
    }
}

/// A note's session and the computer that session is on. Saved as the session
/// plus one more key, which versions that don't know it ignore.
private struct LiveLink: Codable, Equatable {
    /// For a link saved before computers were recorded, with none connected now.
    static let unknownComputer = "unknown"

    var session: ClaudeSession
    /// The computer's certificate (SHA-256). Anything on the network can claim a
    /// computer's id or name, but not its certificate.
    var computer: String?

    private enum CodingKeys: String, CodingKey { case computer }

    init(session: ClaudeSession, computer: String) {
        self.session = session
        self.computer = computer
    }

    init(from decoder: Decoder) throws {
        session = try ClaudeSession(from: decoder)
        computer = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(String.self, forKey: .computer)
    }

    func encode(to encoder: Encoder) throws {
        try session.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(computer, forKey: .computer)
    }
}

/// What the Mac's note.json reports about the iPad.
enum LiveState: String {
    /// Ruled is open on this note.
    case writing
    /// Ruled went to the background (say, to ask Claude): the pages are complete.
    case away
    /// The note was closed.
    case closed
    /// Sharing was turned off for the note: this is the last copy.
    case stopped
}

/// Sends a note to Ruled Live on a Mac on the same network, so one of your
/// Claude Code sessions there can read it while you write. Each note is shared
/// with a Claude session or stays offline. The page on screen goes first, then
/// any other page that changed.
@MainActor
final class LiveShareService: ObservableObject {
    static let shared = LiveShareService()
    /// Public companion repo URL shown to users installing Ruled Live on macOS or Windows.
    static let companionRepoURL = URL(string: "https://github.com/HUZAIFAR/ruled-ipad-notes")!
    /// The simulator looks for test receivers only, so tests never touch the real one.
    #if targetEnvironment(simulator)
    static let serviceType = "_ruledlive-dev._tcp"
    #else
    static let serviceType = "_ruledlive._tcp"
    #endif
    static let protocolVersion = 2

    struct Mac: Identifiable, Equatable {
        let id: String
        /// From the Bonjour advert, which anyone on the network can send: shown
        /// only for Macs not connected yet.
        let name: String
        /// Every advert with this id: the same Mac on each network interface, or
        /// something else claiming its id. Connecting tries each in turn until one
        /// shows the pinned certificate.
        let endpoints: [NWEndpoint]
    }

    /// Adverts tried when connecting a Mac for the first time.
    private static let maxEndpoints = 4
    /// Adverts tried at once for the paired Mac, and how long to keep trying more,
    /// so a flood of fake ones can neither hide the real one nor stall a send for long.
    private static let advertsAtOnce = 8
    private static let searchTime: TimeInterval = 20
    /// Macs listed at most.
    private static let maxListed = 20

    struct PairedMac: Codable, Equatable {
        let id: String
        var name: String
        /// SHA-256 of the Mac's TLS certificate, pinned when this iPad connected with the code.
        var certificate: String?
        /// The name of the advert it was last reached through, tried first next time.
        var service: String?
    }

    /// Connecting a Mac with its security code.
    enum Pairing: Equatable {
        /// Asking the Mac to show its code.
        case asking(Mac)
        /// Waiting for the code shown on the Mac (with a message after a wrong one).
        case enterCode(Mac, message: String?)
        /// Checking the code.
        case checking(Mac)
    }

    /// The user's answer to LiveConsentView: notes may go to their own computer,
    /// where AI assistants can read them. Until it's `given`, nothing is sent and
    /// no computer is looked for.
    enum Consent { case notAsked, declined, given }

    /// Raise it when LiveConsentView says something new that needs a new answer.
    private static let consentVersion = 1

    enum Indicator { case off, upToDate, sending, problem }

    enum SessionList: Equatable {
        case idle, loading, loaded
        case failed(String)
    }

    /// All eligible Mac sessions (Claude Code, Antigravity, Codex), most recent first per provider.
    @Published private(set) var claudeSessions: [ClaudeSession] = []

    func sessions(for provider: AgentProvider) -> [ClaudeSession] {
        claudeSessions.filter { $0.provider == provider }
    }
    /// Providers reported by the connected computer receiver (older receivers only list Claude).
    @Published private(set) var supportedProviders: Set<AgentProvider> = [.claude]
    @Published private(set) var sessionList: SessionList = .idle
    /// The Claude session the open note is shared with, or nil when it stays on this iPad.
    @Published private(set) var currentSession: ClaudeSession?
    /// The session chosen for the open note on a computer that isn't the paired one.
    /// Nothing is sent to it, but the choice stands until it's turned off.
    @Published private(set) var waitingSession: ClaudeSession?
    @Published private(set) var consent: Consent = .notAsked
    @Published private(set) var paired: PairedMac?
    @Published private(set) var macs: [Mac] = []
    @Published private(set) var localNetworkDenied = false
    @Published private(set) var pairing: Pairing? {
        didSet { if (oldValue == nil) != (pairing == nil) { updateBrowsing() } }
    }
    @Published private(set) var pairingError: String?
    @Published private(set) var isSending = false
    @Published private(set) var pagesLeft = 0
    @Published private(set) var lastSent: Date?
    @Published private(set) var lastError: String?

    private weak var source: LiveNoteSource?
    /// The session each note is shared with on the paired Mac, by note id. Notes
    /// kept offline, or shared with a session on another computer, have none.
    @Published private(set) var noteSessions: [String: ClaudeSession] = [:]
    /// Every note's choice, whichever computer it was made for. Connecting another
    /// computer never sends it a note that was shared with the last one.
    private var links: [String: LiveLink]
    private var sessionsTask: Task<Void, Never>?
    /// Live panels on screen. After a rotation a new one can appear before the old
    /// one has gone, so they're counted.
    private var panels = 0
    /// The Live panel is open, so keep the session list fresh.
    private var panelOpen: Bool { panels > 0 }
    private var inBackground = false
    private var browser: NWBrowser?
    /// Starts browsing again a little after the browser failed.
    private var browserRestart: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?
    /// Tries again when the note couldn't be captured just now.
    private var captureRetry: Task<Void, Never>?
    /// The note the running pass is for.
    private var syncingNote: UUID?
    private var pairingTask: Task<Void, Never>?
    /// The certificate the Mac showed when asked for its code; checking the code must reach the same Mac.
    private var pairingCertificate: String?
    /// The advert that answered when asked for the code, tried first for the code itself.
    private var pairingEndpoint: NWEndpoint?
    private var debounceTask: Task<Void, Never>?
    private var heartbeat: Timer?
    /// A sync of the open note waiting to run, and the state to report.
    private var currentRequest: LiveState?
    /// Last passes owed for notes that were closed or stopped sharing.
    private var finalJobs: [Job] = []
    private var firstUnsentChange: Date?
    /// Fingerprints from the last pass and what they were worked out from.
    /// Working them out reads every stroke of the note, so a pass where the
    /// ink hasn't changed (a heartbeat, turning a page) reuses them.
    private var fingerprintCache: (key: FingerprintKey, fingerprints: [Int: String])?

    private struct FingerprintKey: Equatable {
        let noteID: UUID
        /// Moves on every change to the ink.
        let editedAt: Date
        let pageCount: Int
        let style: PaperStyle
        let paperColor: PaperColor
        let pdfPageMap: [Int?]?
        let overlayVersion: Int
        /// The overlays themselves too: not every edit moves overlayVersion.
        let textBoxes: [PageTextBox]
        let pageImages: [PageImage]
        /// Images loaded for display (only those are drawn).
        let drawnImages: Set<UUID>
        let stickies: [StickyNote]
        let tapes: [TapeStrip]

        init(_ snapshot: LiveSnapshot) {
            noteID = snapshot.noteID
            editedAt = snapshot.editedAt
            pageCount = snapshot.pageCount
            style = snapshot.style
            paperColor = snapshot.paperColor
            pdfPageMap = snapshot.pdfPageMap
            overlayVersion = snapshot.overlayVersion
            textBoxes = snapshot.textBoxes
            pageImages = snapshot.pageImages
            drawnImages = Set(snapshot.cachedImages.keys)
            stickies = snapshot.stickies
            tapes = snapshot.tapes
        }
    }
    /// The page on screen, drawn while leaving the app: by the time the Mac answers,
    /// Ruled may be in the background and unable to draw it.
    private var leavingPage: (key: FingerprintKey, page: Int, png: Task<Data?, Never>)?
    /// Goes up each time the app enters the background.
    private var timesInBackground = 0
    private var retryDelay: TimeInterval = 2
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private let defaults = UserDefaults.standard

    private struct Job {
        let snapshot: LiveSnapshot
        let session: ClaudeSession
        /// The certificate of the computer the session is on.
        let computer: String
        let state: LiveState
    }

    private enum Keys {
        static let noteSessions = "live.noteClaudeSessions"
        static let paired = "live.pairedMac"
        /// The consentVersion agreed to, or 0 for "Not Now".
        static let consent = "live.consent"
        static let deviceID = "live.deviceID"
    }

    private static let timestamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        return formatter
    }()

    private init() {
        links = defaults.data(forKey: Keys.noteSessions)
            .flatMap { try? JSONDecoder().decode([String: LiveLink].self, from: $0) } ?? [:]
        let mac = defaults.data(forKey: Keys.paired)
            .flatMap { try? JSONDecoder().decode(PairedMac.self, from: $0) }
        // Links from before computers were recorded belong to the one connected now.
        for note in links.keys where links[note]?.computer == nil {
            links[note]?.computer = mac?.certificate ?? LiveLink.unknownComputer
        }
        if let version = defaults.object(forKey: Keys.consent) as? Int {
            consent = version == 0 ? .declined : version >= Self.consentVersion ? .given : .notAsked
        }
        if let mac, LiveKeychain.token(for: mac.id) != nil { paired = mac }
        linksChanged()
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appWillResignActive() }
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appDidBecomeActive() }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.inBackground = true
                self?.timesInBackground += 1
                self?.updateBrowsing()
            }
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.inBackground = false
                self?.updateBrowsing()
            }
        }
    }

    // MARK: Status for the toolbar and panel

    /// The open note is shared and there's a Mac to send it to.
    private var isSharing: Bool { source != nil && currentSession != nil && paired != nil }

    /// The paired Mac isn't on this network right now.
    var pairedMacMissing: Bool {
        guard let paired else { return false }
        return !macs.contains { $0.id == paired.id }
    }

    /// Macs on this network other than the paired one.
    var otherMacs: [Mac] { macs.filter { $0.id != paired?.id } }

    var indicator: Indicator {
        guard currentSession != nil else {
            // Not being sent is what's expected here, unless it waits for the
            // consent question or the Mac has just turned this iPad away.
            let unexpected = pairingError != nil || (consent == .notAsked && paired != nil)
            return waitingSession != nil && unexpected ? .problem : .off
        }
        if paired == nil || localNetworkDenied || lastError != nil { return .problem }
        if isSending || lastSent == nil { return .sending }
        return .upToDate
    }

    // MARK: Consent

    func giveConsent() {
        guard consent != .given else { return }
        consent = .given
        defaults.set(Self.consentVersion, forKey: Keys.consent)
        linksChanged()
        resetStatus()
        updateBrowsing()
        refreshSessions()
        if currentSession != nil {
            startHeartbeat()
            requestSync()
        }
    }

    /// "Not Now". Notes shared before the question keep their session, but nothing is sent.
    func declineConsent() {
        guard consent != .given else { return }
        consent = .declined
        defaults.set(0, forKey: Keys.consent)
    }

    /// Takes the consent back: everything stops at once, without a last word to the
    /// computer, and every note goes back to Off.
    func withdrawConsent() {
        consent = .declined
        defaults.set(0, forKey: Keys.consent)
        stopSending()
        stopHeartbeat()
        cancelPairing()
        pairingError = nil
        links = [:]
        saveLinks()
        linksChanged()
        resetStatus()
        claudeSessions = []
        sessionList = .idle
        macs = []
        updateBrowsing()
    }

    /// A note shared before Live asked for consent is open: ask now, so sharing
    /// doesn't just stop without a word.
    private func askAboutOpenNote() {
        guard consent == .notAsked, paired != nil, waitingSession != nil else { return }
        Task { [weak self] in
            // Whatever the note shows on opening goes first.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, self.consent == .notAsked, self.waitingSession != nil,
                  let editor = self.source as? UIViewController else { return }
            LiveConsentView.present(over: editor)
        }
    }

    // MARK: The open note

    func attach(_ source: LiveNoteSource) {
        self.source = source
        linksChanged()
        if currentSession != nil {
            // Closed a moment ago and open again: its next pass covers the last one.
            finalJobs.removeAll { $0.snapshot.noteID == source.liveNoteID }
        }
        resetStatus()
        updateBrowsing()
        askAboutOpenNote()
        guard currentSession != nil else { return }
        startHeartbeat()
        requestSync()
    }

    func detach(_ source: LiveNoteSource) {
        guard self.source === source else { return }
        if let session = currentSession, let computer = paired?.certificate, let snapshot = source.liveSnapshot() {
            finalJobs.append(Job(snapshot: snapshot, session: session, computer: computer, state: .closed))
        }
        self.source = nil
        linksChanged()
        currentRequest = nil
        debounceTask?.cancel()
        stopHeartbeat()
        pump()
        updateBrowsing()
    }

    /// Shares the open note with a Claude session, or keeps it on this iPad (nil).
    /// Off works with no computer paired too.
    func share(with session: ClaudeSession?) {
        guard let source else { return }
        let previous = currentSession
        guard session?.id != previous?.id || session?.provider != previous?.provider || waitingSession != nil else { return }
        // Pages still on their way go no further, not even to finish the pass.
        finalJobs.removeAll { $0.snapshot.noteID == source.liveNoteID }
        if syncingNote == source.liveNoteID { syncTask?.cancel() }
        let note = source.liveNoteID.uuidString
        if let session {
            guard let computer = paired?.certificate else { return }
            links[note] = LiveLink(session: session, computer: computer)
        } else {
            if let previous, let computer = paired?.certificate, let snapshot = source.liveSnapshot() {
                // Mark the Mac's copy as the last one, so Claude doesn't take it as live.
                finalJobs.append(Job(snapshot: snapshot, session: previous, computer: computer, state: .stopped))
            }
            links[note] = nil
        }
        saveLinks()
        linksChanged()
        resetStatus()
        if session != nil {
            startHeartbeat()
            requestSync()
        } else {
            currentRequest = nil
            debounceTask?.cancel()
            stopHeartbeat()
            pump()
        }
        updateBrowsing()
    }

    /// The status starts afresh for the note, or the session, chosen now.
    private func resetStatus() {
        isSending = false
        pagesLeft = 0
        lastSent = nil
        lastError = nil
        retryDelay = 2
    }

    /// The status in the toolbar and panel is the open note's. A pass still running
    /// for the note before it, or a closed note's last one, leaves it alone.
    private func showsStatus(_ job: Job) -> Bool {
        job.state == .writing && isPaired(with: job.computer)
            && source?.liveNoteID == job.snapshot.noteID && currentSession?.id == job.session.id
    }

    private func saveLinks() {
        if let data = try? JSONEncoder().encode(links) {
            defaults.set(data, forKey: Keys.noteSessions)
        }
    }

    /// Works out again which notes are shared, after a choice was made, the paired
    /// Mac changed or the consent did.
    private func linksChanged() {
        var active: [String: ClaudeSession] = [:]
        if consent == .given, let computer = paired?.certificate {
            active = links.filter { $0.value.computer == computer }.mapValues(\.session)
        }
        if noteSessions != active { noteSessions = active }
        let note = source?.liveNoteID.uuidString
        let current = note.flatMap { active[$0] }
        if currentSession != current { currentSession = current }
        let waiting = current == nil ? note.flatMap { links[$0]?.session } : nil
        if waitingSession != waiting { waitingSession = waiting }
    }

    // MARK: The Mac's Claude sessions

    func panelDidAppear() {
        panels += 1
        updateBrowsing()
        refreshSessions()
    }

    func panelDidDisappear() {
        panels = max(0, panels - 1)
        updateBrowsing()
    }

    /// Asks the Mac for its Claude Code sessions.
    func refreshSessions() {
        guard consent == .given, let paired, let token = LiveKeychain.token(for: paired.id) else { return }
        guard let pin = paired.certificate else {
            forget(message: "Connect \(paired.name) again with the security code it shows.")
            return
        }
        guard let mac = macs.first(where: { $0.id == paired.id }) else {
            if claudeSessions.isEmpty { sessionList = .failed("Looking for \(paired.name)…") }
            return
        }
        if claudeSessions.isEmpty { sessionList = .loading }
        // One request at a time, so this task is always the current one when it
        // ends. After a cancelled one, the list is asked for again (see its end).
        guard sessionsTask == nil else { return }
        sessionsTask = Task { [weak self] in
            do {
                guard let self else { return }
                let connection = try await self.openPinned(mac, pin: pin, timeout: 6)
                defer { connection.close() }
                let reply = try await connection.request(
                    // `maxReply`: older receivers ignore it, newer ones list more sessions.
                    ["type": "sessions", "protocol": Self.protocolVersion, "token": token,
                     "maxReply": LiveConnection.maxReply], timeout: 10)
                if self.isPaired(with: pin), !Task.isCancelled {
                    switch reply.type {
                    case "sessions":
                        let list = (reply.fields["sessions"] as? [[String: Any]] ?? []).compactMap(ClaudeSession.init(fields:))
                        let rawProviders = reply.fields["providers"] as? [String] ?? ["claude"]
                        self.supportedProviders = Set(rawProviders.compactMap(AgentProvider.init(rawValue:)))
                        self.claudeSessions = list
                        self.sessionList = .loaded
                        self.refreshTitles(from: list)
                    case "unauthorized":
                        self.forget(message: "\(paired.name) needs its security code again. Connect again.")
                    default:
                        self.sessionList = .failed(reply.text("message") ?? "\(mac.name) couldn’t list its sessions.")
                    }
                }
            } catch {
                if let self, self.isPaired(with: pin), !Task.isCancelled {
                    self.sessionList = .failed(self.describe(error, mac: mac.name))
                }
            }
            self?.sessionsTask = nil
            // Cancelled for another computer, which may be connected already.
            if Task.isCancelled { self?.refreshSessions() }
        }
    }

    /// A session renamed or reclassified on the computer updates here too.
    private func refreshTitles(from list: [ClaudeSession]) {
        var changed = false
        for (note, session) in noteSessions {
            if let fresh = list.first(where: { $0.id == session.id }),
               fresh.title != session.title || fresh.provider != session.provider {
                links[note]?.session.title = fresh.title
                links[note]?.session.provider = fresh.provider
                changed = true
            }
        }
        if changed {
            saveLinks()
            linksChanged()
        }
        if let current = currentSession, let fresh = list.first(where: { $0.id == current.id }), fresh != current {
            currentSession = fresh
        }
    }

    /// Ink, a page, the title or the page style changed. Sends after a short
    /// pause in writing, and at least every few seconds while writing goes on.
    func noteDidChange() {
        guard isSharing else { return }
        let now = Date()
        if firstUnsentChange == nil { firstUnsentChange = now }
        let waiting = now.timeIntervalSince(firstUnsentChange ?? now)
        schedule(after: waiting > 4 ? 0 : 0.8)
    }

    // MARK: Sending

    private func schedule(after delay: TimeInterval) {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled else { return }
            self?.requestSync()
        }
    }

    func requestSync(_ state: LiveState = .writing) {
        guard isSharing else { return }
        currentRequest = state
        pump()
    }

    /// How long a closed note's last pages may hold up the note that's open now.
    private static let closingPassLimit: TimeInterval = 15

    /// Whether a long upload stops early for something else that's waiting. The
    /// open note's next pass carries on where this one stopped, the page on screen
    /// first again. A closed note has no next pass, so its pages get a while longer.
    private func givesWay(_ job: Job, started: Date) -> Bool {
        guard currentRequest != nil || !finalJobs.isEmpty else { return false }
        if job.state == .writing || job.state == .away || source?.liveNoteID == job.snapshot.noteID { return true }
        return Date().timeIntervalSince(started) > Self.closingPassLimit
    }

    /// Starts the next pass if none is running. One pass at a time.
    private func pump() {
        guard syncTask == nil else { return }
        let job: Job
        if !finalJobs.isEmpty {
            job = finalJobs.removeFirst()
        } else if let requested = currentRequest, let source, let session = currentSession,
                  let computer = paired?.certificate {
            guard let snapshot = source.liveSnapshot() else {
                // One wait at a time, however often this is asked for meanwhile.
                if captureRetry == nil {
                    captureRetry = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        self?.captureRetry = nil
                        self?.pump()
                    }
                }
                return
            }
            currentRequest = nil
            firstUnsentChange = nil
            job = Job(snapshot: snapshot, session: session, computer: computer, state: requested)
        } else {
            currentRequest = nil
            endBackgroundTask()
            updateBrowsing()  // nothing owed: browsing may stop
            return
        }
        syncingNote = job.snapshot.noteID
        syncTask = Task { [weak self] in
            await self?.send(job)
            self?.syncTask = nil
            self?.syncingNote = nil
            self?.pump()
        }
    }

    private func isPaired(with certificate: String) -> Bool { paired?.certificate == certificate }

    private func send(_ job: Job) async {
        let snapshot = job.snapshot
        let pin = job.computer
        // Another computer may have been connected since the job was queued.
        guard let paired, isPaired(with: pin), let token = LiveKeychain.token(for: paired.id) else { return }
        guard let mac = macs.first(where: { $0.id == paired.id }) else {
            if showsStatus(job) {
                lastError = "Looking for \(paired.name)…"
                retryLater()
            }
            return
        }
        let started = Date()
        if showsStatus(job) { isSending = true }
        defer {
            if showsStatus(job) {
                isSending = false
                pagesLeft = 0
            }
        }
        var opened: LiveConnection?
        defer { opened?.close() }
        do {
            let connection = try await openPinned(mac, pin: pin, timeout: 6)
            opened = connection
            guard isPaired(with: pin), !Task.isCancelled else { return }
            let hello = try await connection.request([
                "type": "hello", "protocol": Self.protocolVersion, "token": token,
                "noteId": snapshot.noteID.uuidString, "title": Self.sentTitle(snapshot.title),
                "sessionId": job.session.id, "sessionTitle": Self.sentTitle(job.session.title),
                "sessionProvider": job.session.provider.rawValue,
            ], timeout: 10)
            guard isPaired(with: pin), !Task.isCancelled else { return }
            switch hello.type {
            case "ready":
                // The name the Mac gives over the pinned connection, not the advert's.
                adoptName(hello.string("receiverName"), for: paired.id)
            case "unauthorized":
                forget(message: "\(paired.name) needs its security code again. Connect again.")
                return
            default:
                throw LiveError.refused(hello.text("message") ?? "\(paired.name) didn't accept the note.")
            }
            if job.state == .stopped {
                // Only that this is the last copy: "Off" sends no more pages.
                try await commit(job, state: .stopped, over: connection)
                return
            }
            let stored = hello.fields["pages"] as? [String: String] ?? [:]
            let drawing = snapshot.drawing, pageCount = snapshot.pageCount, style = snapshot.style
            let paperColor = snapshot.paperColor, pdfPageMap = snapshot.pdfPageMap
            let textBoxes = snapshot.textBoxes, pageImages = snapshot.pageImages
            let stickies = snapshot.stickies, tapes = snapshot.tapes
            let key = FingerprintKey(snapshot)
            let drawnImages = key.drawnImages
            let fingerprints: [Int: String]
            if let cached = fingerprintCache, cached.key == key {
                fingerprints = cached.fingerprints
            } else {
                fingerprints = await Task.detached(priority: .userInitiated) {
                    LivePages.fingerprints(of: drawing, pageCount: pageCount, style: style,
                                           paperColor: paperColor, pdfPageMap: pdfPageMap,
                                           textBoxes: textBoxes, pageImages: pageImages,
                                           drawnImages: drawnImages, stickies: stickies, tapes: tapes)
                }.value
                fingerprintCache = (key, fingerprints)
            }
            var queue = LivePages.sendOrder(pageCount: pageCount, current: snapshot.currentPage)
                .filter { stored[String($0)] != fingerprints[$0] }
            if showsStatus(job) { pagesLeft = queue.count }

            // A page that can't be drawn now stays in the queue, so the note isn't
            // called complete; it goes when Ruled is open again.
            if let page = queue.first, page == snapshot.currentPage,
               try await sendPage(page, of: snapshot, key: key, fingerprint: fingerprints[page] ?? "0", over: connection) {
                queue.removeFirst()
                if showsStatus(job) { pagesLeft = queue.count }
            }
            // "Away" and "closed" tell the computer the pages are complete, so say
            // so only once they are. Until then, and if this pass ends early, the
            // note counts as still being written and goes stale by itself.
            try await commit(job, state: queue.isEmpty ? job.state : .writing, over: connection)
            if showsStatus(job) {
                lastSent = Date()
                lastError = nil
            }

            var sentMore = false
            while let page = queue.first {
                if givesWay(job, started: started) || Task.isCancelled || !isPaired(with: pin) { break }
                guard try await sendPage(page, of: snapshot, key: key, fingerprint: fingerprints[page] ?? "0",
                                         over: connection) else { break }
                queue.removeFirst()
                if showsStatus(job) { pagesLeft = queue.count }
                sentMore = true
            }
            if sentMore {
                try await commit(job, state: queue.isEmpty ? job.state : .writing, over: connection)
                if showsStatus(job) { lastSent = Date() }
            }
            retryDelay = 2
        } catch {
            guard !Task.isCancelled, showsStatus(job) else { return }
            lastError = describe(error, mac: mac.name)
            retryLater()
        }
    }

    /// A connection to `mac` that has shown the pinned certificate. The adverts it
    /// was last reached through go first, then all the others, several at a time and
    /// in a different order each time, so fake adverts claiming the Mac's id can't
    /// hide the real one. When none works, the error is "not that Mac" only if every
    /// advert that answered had the wrong certificate; otherwise it's why the others
    /// couldn't be reached.
    private func openPinned(_ mac: Mac, pin: String, timeout: TimeInterval,
                            preferred: NWEndpoint? = nil) async throws -> LiveConnection {
        guard consent == .given else { throw LiveError.closed }
        let known = mac.endpoints.filter { endpoint in
            endpoint == preferred || Self.serviceName(endpoint).map { $0 == paired?.service } == true
        }.prefix(Self.advertsAtOnce)
        let others = mac.endpoints.filter { !known.contains($0) }.shuffled()
        var batches = known.isEmpty ? [] : [Array(known)]
        batches += stride(from: 0, to: others.count, by: Self.advertsAtOnce).map {
            Array(others[$0..<min($0 + Self.advertsAtOnce, others.count)])
        }
        let started = Date()
        var failure: Error?
        for batch in batches where Date().timeIntervalSince(started) < Self.searchTime {
            let (found, failures) = await Self.firstPinned(batch, pin: pin, timeout: timeout)
            if let found {
                if let name = Self.serviceName(found.endpoint), isPaired(with: pin), paired?.service != name {
                    paired?.service = name
                    savePaired()
                }
                return found.connection
            }
            try Task.checkCancellation()
            for error in failures {
                if case .notThatMac? = error as? LiveError, failure != nil { continue }
                failure = error
            }
        }
        throw failure ?? LiveError.closed
    }

    /// Tries several adverts at once. The first to show the pinned certificate wins;
    /// nothing is sent to the others.
    private nonisolated static func firstPinned(_ endpoints: [NWEndpoint], pin: String, timeout: TimeInterval) async
        -> (found: (connection: LiveConnection, endpoint: NWEndpoint)?, failures: [Error]) {
        await withTaskGroup(of: (LiveConnection, NWEndpoint, Error?).self) { group in
            for endpoint in endpoints {
                group.addTask {
                    let connection = LiveConnection(to: endpoint, pin: pin)
                    do {
                        try await connection.open(timeout: timeout)
                        return (connection, endpoint, nil)
                    } catch {
                        connection.close()
                        return (connection, endpoint, error)
                    }
                }
            }
            var found: (connection: LiveConnection, endpoint: NWEndpoint)?
            var failures: [Error] = []
            for await (connection, endpoint, error) in group {
                if let error {
                    failures.append(error)
                } else if found == nil {
                    found = (connection, endpoint)
                    group.cancelAll()
                } else {
                    connection.close()
                }
            }
            return (found, failures)
        }
    }

    private nonisolated static func serviceName(_ endpoint: NWEndpoint) -> String? {
        guard case let .service(name, _, _, _) = endpoint else { return nil }
        return name
    }

    /// Takes the paired Mac's name from what it says over a pinned connection.
    private func adoptName(_ name: String?, for macID: String) {
        guard let name = Self.computerName(name), paired?.id == macID, paired?.name != name else { return }
        paired?.name = name
        savePaired()
    }

    /// A computer's name as it's shown: one short line, or nil when there's nothing in it.
    private static func computerName(_ name: String?) -> String? {
        let name = name?.clipped(bytes: 200).trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? nil : String(name.prefix(60))
    }

    /// Draws a page, or returns nil in the background: iOS keeps background apps off
    /// the GPU, which draws the ink, so the page could come out without any and the
    /// Mac would keep it as if it were right.
    private func render(_ page: Int, of snapshot: LiveSnapshot) async -> Data? {
        guard !inBackground else { return nil }
        let before = timesInBackground
        let drawing = snapshot.drawing, ink = snapshot.ink, style = snapshot.style
        let paperColor = snapshot.paperColor
        let pdfURL = snapshot.pdfURL
        let textBoxes = snapshot.textBoxes
        let pageImages = snapshot.pageImages
        let cachedImages = snapshot.cachedImages
        let stickies = snapshot.stickies, tapes = snapshot.tapes
        let idx = page - 1
        let pdfPageIndex: Int? = (pdfURL != nil && snapshot.pdfPageMap != nil && idx >= 0 && idx < snapshot.pdfPageMap!.count) ? snapshot.pdfPageMap![idx] : nil
        let png: Data = await Task.detached(priority: .userInitiated) {
            NoteExporter.pagePNG(idx, of: drawing, style: style, paperColor: paperColor,
                                 pdfURL: pdfURL, pdfPageIndex: pdfPageIndex,
                                 textBoxes: textBoxes, pageImages: pageImages,
                                 cachedImages: cachedImages, stickies: stickies, tapes: tapes,
                                 ink: ink.of(drawing))
        }.value
        return timesInBackground == before ? png : nil
    }

    /// Sends a page, and returns false when it can't be drawn now.
    private func sendPage(_ page: Int, of snapshot: LiveSnapshot, key: FingerprintKey, fingerprint: String,
                          over connection: LiveConnection) async throws -> Bool {
        var drawn: Data?
        if let ready = leavingPage, ready.page == page, ready.key == key { drawn = await ready.png.value }
        if drawn == nil { drawn = await render(page, of: snapshot) }
        guard let png = drawn else { return false }
        let reply = try await connection.request(["type": "page", "index": page, "fingerprint": fingerprint],
                                                 payload: png, timeout: LivePages.uploadTimeout(bytes: png.count))
        guard reply.type == "ok" else {
            throw LiveError.refused(reply.text("message") ?? "The Mac couldn't save page \(page).")
        }
        return true
    }

    /// Draws the page on screen now if the Mac may not have it yet.
    private func drawLeavingPage() {
        guard let snapshot = source?.liveSnapshot() else { return }
        let key = FingerprintKey(snapshot)
        if fingerprintCache?.key == key, lastSent != nil, lastError == nil, !isSending { return }
        let page = snapshot.currentPage
        leavingPage = (key, page, Task { [weak self] in await self?.render(page, of: snapshot) })
    }

    /// A title as it's sent. The Mac takes only a 4 KB greeting from a connection it
    /// doesn't know yet, and both titles are in it. It keeps 200 characters at most.
    private static func sentTitle(_ title: String) -> String { title.clipped(bytes: 600) }

    private func commit(_ job: Job, state: LiveState, over connection: LiveConnection) async throws {
        let snapshot = job.snapshot
        let reply = try await connection.request([
            "type": "commit", "title": Self.sentTitle(snapshot.title),
            "sessionId": job.session.id, "sessionTitle": Self.sentTitle(job.session.title),
            "sessionProvider": job.session.provider.rawValue,
            "pageCount": snapshot.pageCount, "currentPage": snapshot.currentPage,
            "paperStyle": snapshot.style.rawValue, "state": state.rawValue,
            "editedAt": Self.timestamp.string(from: snapshot.editedAt),
        ], timeout: 10)
        guard reply.type == "ok" else {
            throw LiveError.refused(reply.text("message") ?? "The Mac couldn't save the note.")
        }
    }

    private func retryLater() {
        guard isSharing, UIApplication.shared.applicationState == .active else { return }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 60)
        schedule(after: delay)
    }

    private func describe(_ error: Error, mac: String) -> String {
        if case .refused(let message)? = error as? LiveError { return message }
        if case .notThatMac? = error as? LiveError { return notThatMac(mac) }
        if let network = error as? NWError {
            if Self.isPolicyDenied(network) {
                localNetworkDenied = true
                return "Ruled isn't allowed on the local network."
            }
            if case .tls = network { return notThatMac(mac) }
        }
        return "Can't reach \(mac). Check it's awake and on the same Wi‑Fi."
    }

    /// Forgetting and connecting again is what an impostor would want, so it's only
    /// suggested for the one case that needs it.
    private func notThatMac(_ mac: String) -> String {
        "Something on this network says it’s \(mac) but isn’t the computer you connected, so nothing was sent. "
            + "Only if you reinstalled Ruled Live on it: choose Forget This Mac under ••• and connect again with its code."
    }

    // MARK: App in the background

    private func appWillResignActive() {
        guard paired != nil, isSharing || syncTask != nil || !finalJobs.isEmpty else { return }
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
        if isSharing {
            drawLeavingPage()
            requestSync(.away)
        } else {
            pump()
        }
    }

    private func appDidBecomeActive() {
        leavingPage = nil
        guard isSharing else { return }
        retryDelay = 2
        requestSync(.writing)
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// While a shared note is open, check in now and then so the Mac can tell
    /// an idle iPad from one that stopped sending.
    private func startHeartbeat() {
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 45, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // While sends fail, retryLater() paces the next try; don't add more.
                guard let self, self.syncTask == nil, self.lastError == nil,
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

    /// Look for Macs only while something needs them: the panel is open, the open
    /// note is shared, a Mac is being connected, or a send is still owed (the last
    /// pass after closing a note or leaving the app needs the Mac's address).
    /// Never in the background once those sends are done.
    private var needsBrowsing: Bool {
        guard consent == .given else { return false }
        let owed = syncTask != nil || !finalJobs.isEmpty || currentRequest != nil
        return owed || (!inBackground && (panelOpen || isSharing || pairing != nil))
    }

    private func updateBrowsing() {
        if needsBrowsing {
            startBrowsing()
        } else {
            stopBrowsing()
        }
    }

    /// The last Macs found stay listed while not browsing: their addresses are
    /// looked up again on connecting, and browsing again refreshes the list.
    private func startBrowsing() {
        guard browser == nil, browserRestart == nil else { return }
        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        // This network only: with no domain given, wide-area ones are searched too.
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: "local."), using: parameters)
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }  // a stopped browser
                self.browserStateChanged(state)
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                self.browseResultsChanged(results)
            }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    private func stopBrowsing() {
        browserRestart?.cancel()
        browserRestart = nil
        browser?.cancel()
        browser = nil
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
            browserRestart = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self, !Task.isCancelled else { return }
                self.browserRestart = nil
                self.updateBrowsing()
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
        // The same Mac shows up once per network interface, and anything on the
        // network can advertise its id too: keep every advert, in a stable order.
        var adverts: [String: [(name: String, endpoint: NWEndpoint)]] = [:]
        for result in results {
            guard case let .service(name, _, _, _) = result.endpoint else { continue }
            var id = name, display = name
            if case let .bonjour(txt) = result.metadata {
                if let value = txt["id"], !value.isEmpty { id = value }
                if let value = txt["name"], !value.isEmpty { display = value }
            }
            display = Self.computerName(display) ?? "Computer"
            adverts[id, default: []].append((display, result.endpoint))
        }
        var found: [Mac] = adverts.map { id, list in
            let sorted = list.sorted { "\($0.endpoint)" < "\($1.endpoint)" }
            return Mac(id: id, name: sorted[0].name, endpoints: sorted.map(\.endpoint))
        }
        found.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if found.count > Self.maxListed {  // a flood of adverts can't bury the panel, or hide the paired Mac
            found = found.filter { $0.id == paired?.id } + found.filter { $0.id != paired?.id }.prefix(Self.maxListed)
        }
        let wasMissing = pairedMacMissing
        macs = found
        if !found.isEmpty { localNetworkDenied = false }
        // The paired Mac keeps the name it gave over a pinned connection: an advert's
        // name could come from anyone.
        guard let paired, found.contains(where: { $0.id == paired.id }) else { return }
        if panelOpen, sessionList != .loaded { refreshSessions() }
        // The Mac just came back: send what it missed. Only on coming back, and
        // without resetting retryDelay, so a Mac that keeps failing still backs off.
        if wasMissing, lastError != nil, syncTask == nil {
            requestSync()
        }
    }

    // MARK: Pairing

    /// Stops everything on its way to the paired Mac, now. The tasks clear
    /// themselves as they end, so nothing new starts beside them.
    private func stopSending() {
        currentRequest = nil
        finalJobs.removeAll()
        debounceTask?.cancel()
        firstUnsentChange = nil
        syncTask?.cancel()
        sessionsTask?.cancel()
    }

    /// Step 1: the Mac shows its security code (a new one every day, and after each use).
    func connect(to mac: Mac) {
        guard consent == .given else { return }
        pairingTask?.cancel()
        pairingError = nil
        pairingCertificate = nil
        pairingEndpoint = nil
        pairing = .asking(mac)
        let request = pairRequest(code: nil)
        pairingTask = Task { [weak self] in
            var opened: LiveConnection?
            defer { opened?.close() }
            do {
                // First contact: nothing is pinned yet, so take the first advert that answers.
                var lastError: Error = LiveError.closed
                for endpoint in mac.endpoints.prefix(Self.maxEndpoints) {
                    let connection = LiveConnection(to: endpoint, pin: nil)
                    do {
                        try await connection.open(timeout: 8)
                        opened = connection
                        self?.pairingEndpoint = endpoint
                        break
                    } catch {
                        connection.close()
                        lastError = error
                        if Task.isCancelled { break }
                    }
                }
                guard let connection = opened else { throw lastError }
                let reply = try await connection.request(request, timeout: 10)
                guard let self, !Task.isCancelled else { return }
                self.pairingCertificate = connection.certificate
                switch reply.type {
                case "code-needed":
                    self.pairing = .enterCode(mac, message: self.codeNotShown(reply, mac: mac))
                case "denied":
                    self.pairing = nil
                    self.pairingError = reply.text("reason") ?? "\(mac.name) refused."
                default:
                    self.pairing = nil
                    self.pairingError = reply.text("message") ?? "\(mac.name) couldn’t connect."
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.pairing = nil
                self.pairingError = "Couldn’t reach \(mac.name). Check Ruled Live is running on it and both are on the same Wi‑Fi."
            }
        }
    }

    /// Step 2: the code typed on the iPad. It must reach the same Mac that showed it.
    func submitCode(_ code: String) {
        guard case let .enterCode(mac, _) = pairing, let pin = pairingCertificate else { return }
        pairing = .checking(mac)
        let request = pairRequest(code: code)
        pairingTask = Task { [weak self] in
            do {
                guard let self else { return }
                let connection = try await self.openPinned(mac, pin: pin, timeout: 8, preferred: self.pairingEndpoint)
                defer { connection.close() }
                let reply = try await connection.request(request, timeout: 15)
                guard !Task.isCancelled else { return }
                switch reply.type {
                case "paired":
                    guard let token = reply.string("token"), token.count == 64 else { throw LiveError.badReply }
                    self.finishPairing(with: mac, token: token, certificate: pin, name: reply.string("receiverName"))
                case "denied":
                    let message = reply.text("reason") ?? "That code isn’t right."
                    if (reply.fields["triesLeft"] as? Int ?? 0) > 0 {
                        self.pairing = .enterCode(mac, message: message)
                    } else {
                        self.pairing = nil
                        self.pairingError = message
                    }
                default:
                    self.pairing = .enterCode(mac, message: reply.text("message") ?? "\(mac.name) couldn’t check the code.")
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.pairing = .enterCode(mac, message: self.describe(error, mac: mac.name))
            }
        }
    }

    /// Asks the Mac to show its code again (after the dialog was closed), and says
    /// so when it can't: connecting is locked, or it showed the code moments ago.
    func showCodeAgain() {
        guard case let .enterCode(mac, _) = pairing, let pin = pairingCertificate else { return }
        pairingTask?.cancel()
        let request = pairRequest(code: nil)
        pairingTask = Task { [weak self] in
            do {
                guard let self else { return }
                let connection = try await self.openPinned(mac, pin: pin, timeout: 8, preferred: self.pairingEndpoint)
                defer { connection.close() }
                let reply = try await connection.request(request, timeout: 10)
                guard !Task.isCancelled, case .enterCode = self.pairing else { return }
                switch reply.type {
                case "code-needed":
                    self.pairing = .enterCode(mac, message: self.codeNotShown(reply, mac: mac))
                case "denied":
                    self.pairing = nil
                    self.pairingError = reply.text("reason") ?? "\(mac.name) refused."
                default:
                    self.pairing = .enterCode(mac, message: reply.text("message") ?? "\(mac.name) couldn’t show its code.")
                }
            } catch {
                guard let self, !Task.isCancelled, case .enterCode = self.pairing else { return }
                self.pairing = .enterCode(mac, message: self.describe(error, mac: mac.name))
            }
        }
    }

    /// What to say when the Mac didn't open a code dialog for this request (it
    /// shows one at most every minute). Older receivers don't say; nil then.
    private func codeNotShown(_ reply: LiveReply, mac: Mac) -> String? {
        guard (reply.fields["shown"] as? Bool) == false else { return nil }
        // Nothing has proved who it is yet, so the number can be anything.
        let wait = min(max(1, reply.fields["retryAfter"] as? Int ?? 60), 24 * 60 * 60)
        let time = wait < 90 ? "\(wait) seconds" : "\((wait + 59) / 60) minutes"
        return "\(mac.name) showed its code moments ago. Look for it there, or tap Show the Code Again in \(time)."
    }

    func cancelPairing() {
        pairingTask?.cancel()
        pairingTask = nil
        pairing = nil
    }

    private func pairRequest(code: String?) -> [String: Any] {
        var request: [String: Any] = [
            "type": "pair", "protocol": Self.protocolVersion,
            "deviceName": UIDevice.current.name, "deviceId": deviceID,
        ]
        if let code { request["code"] = code }
        return request
    }

    private func finishPairing(with mac: Mac, token: String, certificate: String, name: String?) {
        guard LiveKeychain.save(token, for: mac.id) else {
            pairing = nil
            pairingError = "This \(ThisDevice.name) couldn’t store its key for \(mac.name), so it isn’t connected. Try again."
            // Connecting the same Mac again replaced the old key, on the Mac too.
            if paired?.id == mac.id { forget(message: pairingError) }
            return
        }
        if let previous = paired, previous.id != mac.id { LiveKeychain.delete(previous.id) }
        stopSending()
        saveLinks()  // with their computers, before the paired one changes
        paired = PairedMac(id: mac.id, name: Self.computerName(name) ?? mac.name, certificate: certificate)
        savePaired()
        linksChanged()
        pairing = nil
        pairingError = nil
        resetStatus()
        claudeSessions = []
        sessionList = .idle
        refreshSessions()
        if currentSession != nil {
            startHeartbeat()
            requestSync()
        }
        updateBrowsing()
    }

    func forgetMac() {
        forget(message: nil)
    }

    private func forget(message: String?) {
        if let paired { LiveKeychain.delete(paired.id) }
        claudeSessions = []
        sessionList = .idle
        stopSending()
        saveLinks()  // with their computers, before the paired one changes
        paired = nil
        savePaired()
        linksChanged()
        resetStatus()
        pairingError = message
        updateBrowsing()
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
