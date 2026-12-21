import AVFoundation
import SwiftUI

/// Fast-changing recording/playback times. Only the views that display them
/// observe this, so the editor and toolbar (which observe the controller)
/// don't re-render several times a second while audio is running.
final class AudioNotesClock: ObservableObject {
    @Published fileprivate(set) var recordingElapsed: TimeInterval = 0
    @Published fileprivate(set) var playbackTime: TimeInterval = 0
}

/// Records and plays back lecture/voice notes attached to a note while writing.
final class AudioNotesController: NSObject, ObservableObject, AVAudioPlayerDelegate, AVAudioRecorderDelegate {
    let noteID: UUID
    let store: LibraryStore

    @Published private(set) var recordings: [AudioRecording] = []
    /// A recording is in progress, paused or not.
    @Published private(set) var isRecording = false
    @Published private(set) var isPaused = false
    @Published private(set) var playingID: UUID?
    @Published private(set) var playbackDuration: TimeInterval = 0
    @Published var errorMessage: String?
    /// Recordings whose file can't be played (e.g. an .m4a an earlier version
    /// was killed while writing). Kept in memory only; files are never deleted.
    @Published private(set) var unplayableIDs: Set<UUID> = []
    /// Recordings whose file is gone (a delete was cut short, say).
    @Published private(set) var missingIDs: Set<UUID> = []
    /// The index entry of the recording in progress (written when recording starts).
    @Published private(set) var activeRecordingID: UUID?
    /// Playback paused by the user, an interruption or unplugged headphones.
    @Published private(set) var isPlaybackPaused = false
    /// Shown in the editor until tapped when a recording stopped on its own
    /// (phone call, Siri, audio services reset, encoder failure).
    @Published private(set) var notice: String?
    /// The recording the panel is asking about before deleting it.
    @Published var confirmingDelete: AudioRecording?
    /// A copy of a recording's file, named after it, in the share sheet.
    @Published var sharing: SharedRecording?
    let clock = AudioNotesClock()
    private var recordingElapsed: TimeInterval {
        get { clock.recordingElapsed }
        set { clock.recordingElapsed = newValue }
    }
    private var playbackTime: TimeInterval {
        get { clock.playbackTime }
        set { clock.playbackTime = newValue }
    }

    /// Whether the editor shows the audio status pill.
    var showsStatusPill: Bool { isRecording || notice != nil }

    func clearNotice() {
        notice = nil
    }

    /// Ends a recording the user didn't stop and tells them, and that Record
    /// continues it: a promise that it continues by itself might not be kept.
    /// `finishedOK` is the recorder's own verdict when it has one. The notice
    /// starts out from that and is corrected once the file has been checked.
    private func stopRecordingUnexpectedly(_ reason: String, finishedOK: Bool = true, releasesSession: Bool = true) {
        guard isRecording else { return }
        let active = recordings.first(where: { $0.id == activeRecordingID })
        let title = active?.title
        func text(_ outcome: (String) -> String) -> String {
            [reason, title.map(outcome), "Tap Record to continue."].compactMap { $0 }.joined(separator: " ")
        }
        var shown = text { finishedOK ? "“\($0)” is saved." : "“\($0)” may be incomplete." }
        endRecording(releasesSession: releasesSession) { [weak self] playable in
            guard let self, let title else { return }
            if playable {
                if self.notice == shown { self.notice = text { "“\($0)” is saved." } }
            } else if self.notice == shown {
                self.notice = text { "“\($0)” couldn’t be saved properly and may not play." }
            } else {
                // Dismissed, or recording again: only the problem is news.
                self.notice = "“\(title)” couldn’t be saved properly and may not play."
            }
        }
        if let active, !recordings.contains(where: { $0.id == active.id }) {
            shown = "\(reason) Tap Record to continue." // it held no audio, so it's gone
        }
        lecture?.cutShort = Date()
        notice = shown
    }

    private var recorder: AVAudioRecorder?
    private var watch: RecordingWatch?
    private var activeFileName: String?
    /// The lecture being recorded, or last cut short: one file, or several
    /// parts ("<title> (part 2)") when something closed the file before the
    /// user stopped, as a closed file can't be added to.
    private struct Lecture {
        let id = UUID()
        var title: String
        /// Parts started so far.
        var parts = 0
        /// How long the parts already closed are.
        var closedDuration: TimeInterval = 0
        /// When something other than the user ended it. Record carries on
        /// with it for a while after.
        var cutShort: Date?
    }
    private var lecture: Lecture?
    /// How long after a lecture was cut short Record still continues it.
    private static let continueWindow: TimeInterval = 60 * 60

    /// When an interruption ended a recording that may resume by itself. Nil
    /// once it has, or can't, or the user has done something else.
    private var interruptedAt: Date?
    /// The longest interruption after which the microphone comes back on
    /// without a tap: later, the user may no longer expect it.
    private static let resumeWindow: TimeInterval = 5 * 60
    /// Keeps the app running for the end of a short interruption (a declined
    /// call) while the iPad is locked.
    private var resumeTask: UIBackgroundTaskIdentifier = .invalid
    private var player: AVAudioPlayer?
    private var timer: Timer?
    /// Kept here because the app's own state still says "background" when it
    /// is told that it is about to come back.
    private var isInBackground = false
    private var isRequestingPermission = false
    /// Counts saves of the list, so only the latest one's outcome matters.
    private var indexSaves = 0
    /// Saves of the list that have failed in a row.
    private var failedIndexSaves = 0
    /// Each note's latest controller. An earlier one that is still finishing
    /// up holds an older list and must not save it over the newer one's.
    private static var current: [UUID: ObjectIdentifier] = [:]
    private var isCurrent: Bool { Self.current[noteID] == ObjectIdentifier(self) }
    private var isKeepingScreenAwake = false
    /// The controller that last activated the app's audio session. Only it
    /// may deactivate it: a note that closes late must not cut off the
    /// recording of the note opened after it, and one that used no audio has
    /// nothing to deactivate.
    private static var sessionOwner: ObjectIdentifier?

    init(noteID: UUID, store: LibraryStore) {
        self.noteID = noteID
        self.store = store
        super.init()
        Self.current[noteID] = ObjectIdentifier(self)
        recordings = store.loadAudioRecordings(for: noteID)
        recoverUnfinishedRecordings()
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleInterruption(_:)),
                       name: AVAudioSession.interruptionNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleRouteChange(_:)),
                       name: AVAudioSession.routeChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleMediaReset(_:)),
                       name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleBackground(_:)),
                       name: UIApplication.didEnterBackgroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleForeground(_:)),
                       name: UIApplication.willEnterForegroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleTerminate(_:)),
                       name: UIApplication.willTerminateNotification, object: nil)
    }

    @objc private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        let options = AVAudioSession.InterruptionOptions(
            rawValue: (info[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0)
        let reason = (info[AVAudioSessionInterruptionReasonKey] as? UInt)
            .flatMap(AVAudioSession.InterruptionReason.init(rawValue:)) ?? .default
        DispatchQueue.main.async { [weak self] in
            switch type {
            case .began: self?.interruptionBegan(reason)
            case .ended: self?.interruptionEnded(shouldResume: options.contains(.shouldResume))
            @unknown default: break
            }
        }
    }

    /// Something took the audio session, and the system has already paused the
    /// recorder and the player. Playback stays where it is. A recording's file
    /// is closed: one the user had paused stays paused, a running one ends.
    private func interruptionBegan(_ reason: AVAudioSession.InterruptionReason) {
        if playingID != nil { pausePlayback() }
        guard isRecording else { return }
        guard !isPaused else {
            finishPart()
            return
        }
        switch reason {
        case .builtInMicMuted:
            stopRecordingUnexpectedly("Recording stopped: closing the cover turns the microphone off.")
        case .routeDisconnected:
            stopRecordingUnexpectedly("Recording stopped: the microphone was disconnected.")
        default:
            // The system has deactivated the session itself. Doing it again
            // could keep the end of the interruption from being reported.
            stopRecordingUnexpectedly("Recording was interrupted by a call or another app.",
                                      releasesSession: reason != .default)
        }
        // Only a call, Siri, an alarm or another app's audio is something the
        // recording can pick up after by itself.
        guard reason == .default else { return }
        interruptedAt = Date()
        resumeTask = UIApplication.shared.beginBackgroundTask(withName: "Ruled resuming a recording") { [weak self] in
            self?.endResumeTask()
        }
    }

    private func interruptionEnded(shouldResume: Bool) {
        guard let began = interruptedAt else { return }
        guard shouldResume, (0...Self.resumeWindow).contains(Date().timeIntervalSince(began)) else {
            cancelAutomaticResume()
            return
        }
        resumeRecording(interruptedAt: began, attemptsLeft: 3)
    }

    /// Carries on with the lecture an interruption cut short, in a new part.
    /// Starting can fail while the other audio is still winding down, so it is
    /// tried a few times. If it never works, the notice already says to tap Record.
    private func resumeRecording(interruptedAt began: Date, attemptsLeft: Int) {
        guard interruptedAt == began, !isRecording, !isRequestingPermission else { return }
        if startPart() {
            cancelAutomaticResume()
            let resumed = "Recording resumed after an interruption."
            notice = resumed
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                if self?.notice == resumed { self?.notice = nil }
            }
            return
        }
        errorMessage = nil // the user didn't ask for this attempt
        guard attemptsLeft > 1 else {
            cancelAutomaticResume()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.resumeRecording(interruptedAt: began, attemptsLeft: attemptsLeft - 1)
        }
    }

    /// The microphone won't start by itself any more.
    private func cancelAutomaticResume() {
        guard interruptedAt != nil else { return }
        interruptedAt = nil
        endResumeTask()
        if !isRecording, playingID == nil { deactivateSession() }
    }

    private func endResumeTask() {
        guard resumeTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(resumeTask)
        resumeTask = .invalid
    }

    /// Headphones unplugged: recording carries on with the built-in mic;
    /// playback pauses instead of suddenly playing out loud.
    @objc private func handleRouteChange(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.playingID != nil else { return }
            self.pausePlayback()
        }
    }

    @objc private func handleMediaReset(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isRequestingPermission = false
            if self.isPaused {
                self.finishPart()
            } else {
                self.stopRecordingUnexpectedly("Recording stopped because the audio system restarted.")
            }
            if self.playingID != nil { self.stopPlayback() }
        }
    }

    /// Recording keeps going in the background and with the screen locked
    /// (UIBackgroundModes: audio), so a lecture isn't cut off. Playback pauses:
    /// there are no lock-screen controls to pause it from. A paused recording's
    /// file is closed: the app may be suspended now, and what a recorder does
    /// after that isn't certain. Resume carries on in a new part.
    @objc private func handleBackground(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isInBackground = true
            self.isRequestingPermission = false
            if self.playingID != nil {
                self.pausePlayback()
                self.deactivateSession()
            }
            if self.isPaused {
                self.finishPart()
                self.deactivateSession()
            }
            self.stopTimer()  // nothing on screen to update; resumed in the foreground
        }
    }

    @objc private func handleForeground(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isInBackground = false
            // Back in Ruled with a resume still pending: the end of the call
            // may be reported just now, but don't surprise the user later.
            if let began = self.interruptedAt {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self, self.interruptedAt == began, !self.isRecording else { return }
                    self.cancelAutomaticResume()
                }
            }
            guard self.isRecording, !self.isPaused else { return }
            self.updateRecordingElapsed()
            self.startTimer()
        }
    }

    /// The system is ending the app (it was running in the background, e.g.
    /// recording): finish the file so it stays playable.
    @objc private func handleTerminate(_ note: Notification) {
        if isRecording { stopRecording() }
    }

    private func keepScreenAwake(_ awake: Bool) {
        guard awake != isKeepingScreenAwake else { return }
        isKeepingScreenAwake = awake
        if awake { ScreenAwake.hold() } else { ScreenAwake.release() } // an export may be holding it too
    }

    private func activateSession(_ category: AVAudioSession.Category,
                                 options: AVAudioSession.CategoryOptions = []) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(category, mode: .default, options: options)
        Self.sessionOwner = ObjectIdentifier(self)
        try session.setActive(true)
    }

    private func deactivateSession() {
        guard Self.sessionOwner == ObjectIdentifier(self) else { return }
        Self.sessionOwner = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Normally the editor stops recording/playback when the note closes; this
    /// is the safety net if the controller goes away first. The recorder and
    /// player delegates are cleared so no callback can reach a freed object.
    deinit {
        NotificationCenter.default.removeObserver(self)
        stopTimer()
        endResumeTask()
        recorder?.delegate = nil
        if isRecording, let recorder, let i = recordings.firstIndex(where: { $0.id == activeRecordingID }) {
            recordings[i].duration = max(recorder.currentTime, recordingElapsed - (lecture?.closedDuration ?? 0))
            recorder.stop()
            failedIndexSaves = 1 // so that it's saved below
        } else {
            recorder?.stop()
        }
        // Not through `saveIndex`: nothing may refer to self from here on.
        if failedIndexSaves > 0, isCurrent { store.saveAudioRecordings(recordings, for: noteID) }
        if isCurrent { Self.current[noteID] = nil }
        watch?.stop()
        if isKeepingScreenAwake {
            DispatchQueue.main.async { ScreenAwake.release() }
        }
        player?.delegate = nil
        player?.stop()
        deactivateSession()
    }

    // MARK: Index entries

    private static let audioExtensions: Set<String> = ["m4a", "aac", "caf", "wav", "mp4"]

    /// Recordings reach audio.json when they START (duration 0) so a crash or
    /// jetsam kill mid-lecture can't orphan the file. On load, adopt audio files
    /// that aren't indexed at all, and measure entries that never got a
    /// duration and say what became of them.
    private func recoverUnfinishedRecordings() {
        let folder = store.audioFolderURL(for: noteID)
        let indexed = Set(recordings.map(\.fileName))
        let keys: [URLResourceKey] = [.creationDateKey, .fileSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                                  options: [.skipsHiddenFiles])) ?? []
        var adopted: [AudioRecording] = []
        var seen = Set(indexed.map { $0.lowercased() })
        for url in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = url.lastPathComponent
            guard Self.audioExtensions.contains(url.pathExtension.lowercased()),
                  !seen.contains(name.lowercased()), SafeFileName.isValid(name) else { continue }
            seen.insert(name.lowercased())
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard (values?.fileSize ?? 0) > 0 else { continue }
            let title = nextRecordingTitle(extra: adopted.count) + " (recovered)"
            adopted.append(AudioRecording(title: title, fileName: name,
                                          created: values?.creationDate ?? Date(), duration: 0))
        }
        if !adopted.isEmpty {
            recordings.append(contentsOf: adopted)
            recordings.sort { $0.created > $1.created }
            // While audio.json is protected (unreadable) nothing can be written:
            // the files show in memory only, and are adopted again (never
            // duplicated on disk) the next time the note opens.
            if !store.unreadableLayers(for: noteID).contains(.audio) {
                saveIndex()
            }
        }
        missingIDs = Set(recordings.filter {
            SafeFileName.url(in: folder, $0.fileName).map { !FileManager.default.fileExists(atPath: $0.path) } ?? false
        }.map(\.id))
        for rec in recordings where !(rec.duration.isFinite && rec.duration > 0) && !missingIDs.contains(rec.id) {
            let isAdopted = !indexed.contains(rec.fileName)
            measure(rec) { [weak self] playable in
                self?.tellAboutCutShort(rec.id, playable: playable, isAdopted: isAdopted)
            }
        }
    }

    /// Tells the user about a recording Ruled was closed in the middle of. One
    /// that plays has its length now and isn't found again; one that doesn't
    /// is measured each time the note opens, so it is only mentioned once.
    private func tellAboutCutShort(_ id: UUID, playable: Bool, isAdopted: Bool) {
        guard let rec = recordings.first(where: { $0.id == id }) else { return }
        let line: String
        if playable {
            guard !isAdopted else { return }
            line = "“\(rec.title)” was cut short when Ruled closed. The \(rec.formattedDuration) recorded by then is saved."
        } else {
            let key = "audio.toldUnplayable"
            var told = UserDefaults.standard.stringArray(forKey: key) ?? []
            guard !told.contains(rec.fileName) else { return }
            told.append(rec.fileName)
            UserDefaults.standard.set(told, forKey: key)
            line = "“\(rec.title)” was cut short when Ruled closed and can’t be played. Its file is kept."
        }
        cutShortLines.append(line)
        notice = cutShortLines.joined(separator: " ")
    }
    private var cutShortLines: [String] = []

    /// Reads the real duration off the main thread; marks files that can't play.
    /// `completion` (main thread) says whether the file plays and has audio.
    private func measure(_ rec: AudioRecording, completion: ((Bool) -> Void)? = nil) {
        guard let url = SafeFileName.url(in: store.audioFolderURL(for: noteID), rec.fileName) else {
            unplayableIDs.insert(rec.id)
            completion?(false)
            return
        }
        let id = rec.id
        Task { [weak self] in
            let seconds = await RecordingFile.playableDuration(of: url)
            await MainActor.run {
                guard let self, id != self.activeRecordingID else { return }
                defer { completion?(seconds != nil) }
                if let seconds {
                    self.unplayableIDs.remove(id)
                    if let i = self.recordings.firstIndex(where: { $0.id == id }) {
                        self.recordings[i].duration = seconds
                        self.saveIndex()
                    }
                } else {
                    self.unplayableIDs.insert(id)
                }
            }
        }
    }

    /// Fills in the duration of the in-progress index entry (or adds one if the
    /// entry is somehow gone) and saves the index.
    private func finishIndexEntry(fileName: String, duration: TimeInterval) {
        if let i = recordings.firstIndex(where: { $0.fileName == fileName }) {
            recordings[i].duration = duration
        } else {
            recordings.insert(AudioRecording(title: nextRecordingTitle(), fileName: fileName,
                                             created: Date(), duration: duration), at: 0)
        }
        activeRecordingID = nil
        saveIndex()
    }

    /// Saves the list, and tries again until it reaches disk. Only the first
    /// failure is reported: the alert says Ruled keeps trying.
    private func saveIndex() {
        guard isCurrent else { return }
        indexSaves += 1
        let save = indexSaves
        store.saveAudioRecordings(recordings, for: noteID, reportsFailure: failedIndexSaves == 0) { [weak self] saved in
            guard let self, save == self.indexSaves else { return }
            guard !saved else {
                self.failedIndexSaves = 0
                return
            }
            self.failedIndexSaves += 1
            let wait = min(30, pow(2, Double(self.failedIndexSaves)))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self, save == self.indexSaves else { return }
                self.saveIndex()
            }
        }
    }

    private func nextRecordingTitle(extra: Int = 0) -> String {
        let existing = Set(recordings.map(\.title))
        // A lecture counts once, however many parts it has.
        var n = Set(recordings.map { $0.lectureID ?? $0.id }).count + 1 + extra
        while existing.contains("Recording \(n)") { n += 1 }
        return "Recording \(n)"
    }

    func toggleRecord() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    /// Pausing leaves the file open, so resuming adds to it: what's in it is
    /// already safe, and plays. While paused nothing keeps the screen on.
    func pauseOrResumeRecording() {
        guard isRecording else { return }
        if isPaused {
            resumePausedRecording()
        } else {
            recorder?.pause()
            watch?.stop()
            watch = nil
            isPaused = true
            stopTimer()
            keepScreenAwake(false)
        }
    }

    private func resumePausedRecording() {
        errorMessage = nil
        if let recorder {
            try? activateSession(.playAndRecord, options: [.defaultToSpeaker])
            if recorder.record() {
                recordingIsRunning(recorder)
                return
            }
            finishPart() // it can't carry on: the audio session was taken, say
        }
        if !startPart() {
            stopRecordingUnexpectedly("Recording couldn’t resume. What was recorded before is saved.")
            errorMessage = nil
        }
    }

    func startRecording() {
        guard !isRecording, !isRequestingPermission else { return }
        cancelAutomaticResume()
        errorMessage = nil
        isRequestingPermission = true
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self, self.isRequestingPermission else { return }
                self.isRequestingPermission = false
                guard granted else {
                    self.errorMessage = "Allow Microphone access in Settings › Ruled to record audio notes."
                    return
                }
                self.stopPlayback()
                if let cutShort = self.lecture?.cutShort,
                   (0...Self.continueWindow).contains(Date().timeIntervalSince(cutShort)) {
                    self.startPart()
                } else {
                    self.lecture = Lecture(title: self.nextRecordingTitle())
                    self.startPart()
                }
            }
        }
    }

    /// Starts the lecture's next file. Returns whether recording started
    /// (failures set `errorMessage`).
    @discardableResult
    private func startPart() -> Bool {
        guard recorder == nil, let lecture else { return false }
        do {
            try activateSession(.playAndRecord, options: [.defaultToSpeaker])
        } catch {
            deactivateSession()
            errorMessage = "Couldn’t start recording: a call or another app is using the audio."
            return false
        }

        let folder = store.audioFolderURL(for: noteID)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The extension decides the container the recorder writes.
        let fileName = "\(UUID().uuidString).\(RecordingFile.newFileExtension)"
        let url = folder.appendingPathComponent(fileName)

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44100.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        do {
            let rec = try AVAudioRecorder(url: url, settings: settings)
            rec.delegate = self
            guard rec.record() else {
                RecordingFile.removeIfEmpty(url)
                deactivateSession()
                errorMessage = "Couldn’t start recording."
                return false
            }
            recorder = rec
            activeFileName = fileName
            notice = nil
            let part = lecture.parts + 1
            let entry = AudioRecording(title: part == 1 ? lecture.title : "\(lecture.title) (part \(part))",
                                       fileName: fileName, created: Date(), duration: 0,
                                       lectureID: lecture.id, part: part)
            self.lecture?.parts = part
            self.lecture?.cutShort = nil
            recordings.insert(entry, at: 0)
            activeRecordingID = entry.id
            saveIndex()
            isRecording = true
            recordingElapsed = lecture.closedDuration
            recordingIsRunning(rec)
            return true
        } catch {
            deactivateSession()
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// `recorder` has just started or carried on.
    private func recordingIsRunning(_ recorder: AVAudioRecorder) {
        isPaused = false
        watch = RecordingWatch(url: recorder.url) { [weak self, weak recorder] in self?.recordingStalled(recorder) }
        keepScreenAwake(true)
        startTimer()
    }

    /// The file being recorded has stopped growing.
    private func recordingStalled(_ stalled: AVAudioRecorder?) {
        guard isRecording, !isPaused, let recorder, recorder === stalled else { return }
        if recorder.isRecording {
            notice = "New audio isn’t being saved. This \(ThisDevice.name)’s storage may be full."
        } else {
            stopRecordingUnexpectedly("Recording stopped.")
        }
    }

    /// The user is done with this lecture (or the note is closing).
    func stopRecording() {
        endRecording()
        lecture = nil
    }

    /// `onMeasured` is as for `finishPart`.
    private func endRecording(releasesSession: Bool = true, onMeasured: ((Bool) -> Void)? = nil) {
        isRequestingPermission = false
        cancelAutomaticResume()  // an interruption's own stop allows it again afterwards
        guard isRecording else { return }
        isRecording = false
        isPaused = false
        stopTimer()
        keepScreenAwake(false)
        finishPart(onMeasured: onMeasured)
        if releasesSession { deactivateSession() }
        recordingElapsed = 0
    }

    /// Closes the file being recorded, if one is open, and saves its length.
    /// `onMeasured` is called with whether the finished file plays, once its
    /// real length has been read back (that length replaces the live count,
    /// which can be stale after time in the background or an interruption).
    private func finishPart(onMeasured: ((Bool) -> Void)? = nil) {
        guard let recorder, let fileName = activeFileName else { return }
        let duration = max(recorder.currentTime, recordingElapsed - (lecture?.closedDuration ?? 0))
        recorder.delegate = nil
        recorder.stop()
        self.recorder = nil
        watch?.stop()
        watch = nil
        activeFileName = nil
        if RecordingFile.removeIfEmpty(recorder.url) {
            // Closed before any audio arrived: there is nothing to list.
            recordings.removeAll { $0.fileName == fileName }
            activeRecordingID = nil
            lecture?.parts -= 1
            saveIndex()
            return
        }
        lecture?.closedDuration += duration
        finishIndexEntry(fileName: fileName, duration: duration)
        if let entry = recordings.first(where: { $0.fileName == fileName }) {
            measure(entry, completion: onMeasured)
        } else {
            onMeasured?(false)
        }
    }

    /// Plays a recording, or pauses/resumes the one already loaded.
    func togglePlayback(_ recording: AudioRecording) {
        isRequestingPermission = false
        if playingID == recording.id {
            if isPlaybackPaused { resumePlayback() } else { pausePlayback() }
            return
        }
        if playingID != nil { stopPlayback(releasesSession: false) }
        // Never end a recording as a side effect of tapping Play.
        guard !isRecording else { return }
        cancelAutomaticResume()
        errorMessage = nil
        guard let url = SafeFileName.url(in: store.audioFolderURL(for: noteID), recording.fileName) else {
            deactivateSession()
            errorMessage = "Couldn’t play this recording."
            return
        }
        do {
            try activateSession(.playback)
        } catch {
            deactivateSession()
            errorMessage = "Couldn’t play now: a call or another app is using the audio."
            return
        }
        guard let p = try? AVAudioPlayer(contentsOf: url) else {
            deactivateSession()
            errorMessage = "Couldn’t play this recording."
            return
        }
        p.delegate = self
        guard p.play() else {
            deactivateSession()
            errorMessage = "Couldn’t play this recording."
            return
        }
        player = p
        playingID = recording.id
        isPlaybackPaused = false
        // The player only estimates a stream's length, by a few per cent.
        playbackDuration = RecordingFile.isStream(url) && recording.duration > 0
            ? recording.duration : max(p.duration, recording.duration)
        playbackTime = 0
        startTimer()
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        // A stream asked for its very end starts over instead.
        let last = player.url.map(RecordingFile.isStream) == true ? playbackDuration - 0.2 : player.duration
        player.currentTime = max(0, min(time, last))
        playbackTime = player.currentTime
    }

    func pausePlayback() {
        guard let player, playingID != nil, !isPlaybackPaused else { return }
        player.pause()
        playbackTime = player.currentTime
        isPlaybackPaused = true
        if !isRecording { stopTimer() }
    }

    func resumePlayback() {
        guard let player, playingID != nil, isPlaybackPaused, !isRecording else { return }
        cancelAutomaticResume()
        try? activateSession(.playback)
        guard player.play() else {
            errorMessage = "Couldn’t play this recording."
            return
        }
        isPlaybackPaused = false
        startTimer()
    }

    func stopPlayback(releasesSession: Bool = true) {
        player?.stop()
        player = nil
        playingID = nil
        isPlaybackPaused = false
        playbackTime = 0
        playbackDuration = 0
        if !isRecording {
            stopTimer()
            if releasesSession { deactivateSession() }
        }
    }

    /// The note's list of recordings couldn't be read, so it isn't saved over
    /// and nothing can be deleted: any file may be one it lists. New
    /// recordings are safe, and are found again by their files.
    var isListReadOnly: Bool { store.unreadableLayers(for: noteID).contains(.audio) }

    /// The user chose to start the unreadable list over: save what's shown.
    func saveListStartedFresh() {
        guard !isListReadOnly, !recordings.isEmpty else { return }
        saveIndex()
        objectWillChange.send() // `isListReadOnly` has changed
    }

    func delete(_ recording: AudioRecording) {
        guard recording.id != activeRecordingID else { return }
        guard !isListReadOnly else {
            errorMessage = "“\(recording.title)” can’t be deleted while this note’s list of recordings can’t be read."
            return
        }
        if playingID == recording.id { stopPlayback() }
        unplayableIDs.remove(recording.id)
        recordings.removeAll { $0.id == recording.id }
        store.deleteAudioFile(recording.fileName, for: noteID)
        saveIndex()
    }

    /// Puts a copy of the file, named after the recording, in the share sheet.
    /// Also for one that can't be played: other software may repair it.
    func share(_ recording: AudioRecording) {
        guard recording.id != activeRecordingID,
              let url = SafeFileName.url(in: store.audioFolderURL(for: noteID), recording.fileName) else { return }
        errorMessage = nil
        Task { @MainActor [weak self] in
            let copy = await SharedRecording.make(from: url, title: recording.title)
            guard let self else { return }
            self.sharing = copy
            if copy == nil { self.errorMessage = "Couldn’t make a copy of this recording to share." }
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self, weak player] in
            guard let self, player === self.player else { return }
            // A lecture in several parts plays through.
            let next = self.recordings.first { $0.id == self.playingID }.flatMap { finished in
                self.recordings.nextPart(after: finished) {
                    !self.unplayableIDs.contains($0.id) && !self.missingIDs.contains($0.id)
                }
            }
            if let next { self.togglePlayback(next) } else { self.stopPlayback() }
        }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        DispatchQueue.main.async { [weak self, weak player] in
            guard let self, let player, player === self.player else { return }
            self.stopPlayback()
            self.errorMessage = "Couldn’t play this recording."
        }
    }

    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self, weak recorder] in
            // After a user stop, isRecording is already false and this is a no-op;
            // a late callback from an earlier recorder is ignored.
            guard let self, let recorder, recorder === self.recorder else { return }
            self.stopRecordingUnexpectedly(flag ? "Recording stopped." : "Recording ended unexpectedly.",
                                           finishedOK: flag)
        }
    }

    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        DispatchQueue.main.async { [weak self, weak recorder] in
            guard let self, let recorder, recorder === self.recorder else { return }
            self.stopRecordingUnexpectedly("Recording stopped: the audio couldn’t be encoded.", finishedOK: false)
        }
    }

    /// Runs in the common run-loop mode so times keep updating while the
    /// canvas is scrolling. Recording time is published once per second (it's
    /// shown in whole seconds); playback time every tick for the slider.
    private func startTimer() {
        stopTimer()
        // Nothing to update behind a locked screen; the foreground starts it.
        guard !isInBackground else { return }
        let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.isRecording, !self.isPaused {
                self.updateRecordingElapsed()
            } else if let p = self.player, p.isPlaying {
                self.playbackTime = p.currentTime
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Counts the whole lecture, not just the part being recorded.
    private func updateRecordingElapsed() {
        guard let recorder else { return }
        let now = (lecture?.closedDuration ?? 0) + recorder.currentTime
        if Int(now) != Int(recordingElapsed) { recordingElapsed = now }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}

/// Shows how long the current recording has been running.
private struct RecordingElapsedText: View {
    @ObservedObject var clock: AudioNotesClock

    var body: some View {
        Text(AudioNotesClock.format(clock.recordingElapsed))
    }
}

private struct PlaybackSlider: View {
    let audio: AudioNotesController
    @ObservedObject var clock: AudioNotesClock
    let duration: TimeInterval

    var body: some View {
        Slider(value: Binding(get: { min(clock.playbackTime, duration) }, set: { audio.seek(to: $0) }),
               in: 0...duration)
    }
}

extension AudioNotesClock {
    static func format(_ t: TimeInterval) -> String {
        let total = t.isFinite ? max(0, Int(t)) : 0
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

/// The capsule over the canvas while recording ("Recording audio 12:34") or
/// while a recording is paused.
/// Tapping it opens the audio panel.
struct AudioStatusPill: View {
    @ObservedObject var audio: AudioNotesController
    let onTap: () -> Void

    var body: some View {
        Button {
            audio.clearNotice()
            onTap()
        } label: {
            HStack(spacing: 6) {
                if audio.isRecording {
                    if audio.isPaused {
                        Image(systemName: "pause.fill")
                    } else {
                        Circle().fill(Color.white).frame(width: 8, height: 8)
                    }
                    if let notice = audio.notice {
                        Text(notice)
                            .lineLimit(4)
                            .multilineTextAlignment(.leading)
                    } else {
                        Text(audio.isPaused ? "Recording paused" : "Recording audio")
                    }
                    RecordingElapsedText(clock: audio.clock)
                        .monospacedDigit()
                    if audio.notice == nil { Text("· Tap to view") }
                } else if let notice = audio.notice {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(notice)
                        .lineLimit(4)
                        .multilineTextAlignment(.leading)
                }
            }
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(audio.isRecording && !audio.isPaused ? Color.red : Color.orange))
            .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityHint(audio.isRecording && audio.notice == nil ? "Opens audio notes" : "Dismisses this message and opens audio notes")
    }
}

struct AudioNotesPanel: View {
    @ObservedObject var audio: AudioNotesController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Audio Notes")
                    .font(.headline)
                Spacer()
                if audio.isRecording {
                    if audio.isPaused {
                        Text("Recording paused")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                    RecordingElapsedText(clock: audio.clock)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(audio.isPaused ? Color.orange : Color.red)
                }
            }

            // Record controls
            HStack(spacing: 10) {
                Button { audio.toggleRecord() } label: {
                    Label(audio.isRecording ? "Stop" : "Record",
                          systemImage: audio.isRecording ? "stop.fill" : "mic.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.borderedProminent)
                .tint(audio.isRecording ? .red : .accentColor)

                if audio.isRecording {
                    Button { audio.pauseOrResumeRecording() } label: {
                        Image(systemName: audio.isPaused ? "play.fill" : "pause.fill")
                            .frame(width: 36, height: 34)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel(audio.isPaused ? "Resume Recording" : "Pause Recording")
                }
            }

            if let notice = audio.notice {
                Text(notice)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error = audio.errorMessage {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if audio.isListReadOnly {
                Text("This note’s list of recordings couldn’t be read. Recordings play and new ones are kept, but none can be deleted for now.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            if audio.recordings.isEmpty {
                Text("No recordings yet. Tap Record to capture audio while you take notes.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(audio.recordings.byLecture) { rec in
                            let playing = audio.playingID == rec.id
                            let inProgress = audio.activeRecordingID == rec.id
                            let missing = audio.missingIDs.contains(rec.id)
                            let unplayable = missing || audio.unplayableIDs.contains(rec.id)
                            VStack(spacing: 6) {
                                HStack(spacing: 10) {
                                    let showPause = playing && !audio.isPlaybackPaused
                                    Button { audio.togglePlayback(rec) } label: {
                                        Image(systemName: showPause ? "pause.circle.fill" : "play.circle.fill")
                                            .font(.system(size: 26))
                                            .foregroundStyle(Color.accentColor)
                                            .frame(width: 44, height: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(showPause ? "Pause \(rec.title)" : "Play \(rec.title)")
                                    .disabled(audio.isRecording || inProgress || unplayable)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(rec.title)
                                            .font(.subheadline.weight(.medium))
                                            .lineLimit(2)
                                        Group {
                                            if inProgress {
                                                Text(audio.isPaused ? "Paused" : "Recording now…")
                                            } else if missing {
                                                Text("This recording’s file is missing")
                                            } else if unplayable {
                                                Text("This recording was interrupted and can’t be played")
                                            } else {
                                                Text("\(rec.formattedDuration) · \(rec.created.formatted(.dateTime.month(.abbreviated).day().hour().minute()))")
                                            }
                                        }
                                        .font(.caption)
                                        .foregroundStyle(unplayable ? Color.orange : Color.secondary)
                                    }
                                    Spacer(minLength: 0)
                                    Button { audio.share(rec) } label: {
                                        Image(systemName: "square.and.arrow.up")
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                            .frame(width: 44, height: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Share \(rec.title)")
                                    .disabled(inProgress || missing)
                                    Button(role: .destructive) { audio.confirmingDelete = rec } label: {
                                        Image(systemName: "trash")
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                            .frame(width: 44, height: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Delete \(rec.title)")
                                    .disabled(inProgress || audio.isListReadOnly)
                                }

                                if playing && audio.playbackDuration > 0 {
                                    PlaybackSlider(audio: audio, clock: audio.clock, duration: audio.playbackDuration)
                                }
                            }
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .secondarySystemBackground)))
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .padding(18)
        .frame(minWidth: 280, idealWidth: 340, maxWidth: 380)
        .sheet(item: $audio.sharing) { shared in
            ShareSheet(url: shared.url)
                .presentationDetents([.medium, .large])
        }
        .alert("Delete this recording?",
               isPresented: Binding(get: { audio.confirmingDelete != nil },
                                    set: { if !$0 { audio.confirmingDelete = nil } }),
               presenting: audio.confirmingDelete) { rec in
            Button("Cancel", role: .cancel) {}
            Button("Delete Recording", role: .destructive) { audio.delete(rec) }
        } message: { rec in
            Text("“\(rec.title)” is deleted from this \(ThisDevice.name) for good. You can’t undo this.")
        }
    }
}
