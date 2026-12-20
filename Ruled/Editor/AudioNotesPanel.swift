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
    @Published private(set) var isRecording = false
    @Published private(set) var isPaused = false
    @Published private(set) var playingID: UUID?
    @Published private(set) var playbackDuration: TimeInterval = 0
    @Published var errorMessage: String?
    /// Recordings whose file can't be played (e.g. the app was killed before the
    /// recorder could finish the file). Kept in memory only; files are never deleted.
    @Published private(set) var unplayableIDs: Set<UUID> = []
    /// The index entry of the recording in progress (written when recording starts).
    @Published private(set) var activeRecordingID: UUID?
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
    var showsStatusPill: Bool { isRecording }

    private var recorder: AVAudioRecorder?
    private var activeFileName: String?
    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var isRequestingPermission = false
    /// The app's idle-timer setting before recording kept the screen awake.
    private var idleTimerWasDisabled: Bool?

    init(noteID: UUID, store: LibraryStore) {
        self.noteID = noteID
        self.store = store
        super.init()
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
              let type = AVAudioSession.InterruptionType(rawValue: raw),
              type == .began else { return }
        DispatchQueue.main.async {
            if self.isRecording { self.stopRecording() }
            if self.playingID != nil { self.stopPlayback() }
        }
    }

    @objc private func handleRouteChange(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
        DispatchQueue.main.async {
            if self.playingID != nil { self.stopPlayback() }
        }
    }

    @objc private func handleMediaReset(_ note: Notification) {
        DispatchQueue.main.async {
            self.isRequestingPermission = false
            if self.isRecording { self.stopRecording() }
            if self.playingID != nil { self.stopPlayback() }
        }
    }

    /// Recording keeps going in the background and with the screen locked
    /// (UIBackgroundModes: audio), so a lecture isn't cut off. Playback stops:
    /// there are no lock-screen controls to pause it from.
    @objc private func handleBackground(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isRequestingPermission = false
            if self.playingID != nil { self.stopPlayback() }
            self.stopTimer()  // nothing on screen to update; resumed in the foreground
        }
    }

    @objc private func handleForeground(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRecording else { return }
            if let rec = self.recorder { self.recordingElapsed = rec.currentTime }
            self.startTimer()
        }
    }

    /// The system is ending the app (it was running in the background, e.g.
    /// recording): finish the file so it stays playable.
    @objc private func handleTerminate(_ note: Notification) {
        if isRecording { stopRecording() }
    }

    private func keepScreenAwake(_ awake: Bool) {
        if awake {
            if idleTimerWasDisabled == nil { idleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled }
            UIApplication.shared.isIdleTimerDisabled = true
        } else if let previous = idleTimerWasDisabled {
            UIApplication.shared.isIdleTimerDisabled = previous
            idleTimerWasDisabled = nil
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        stopTimer()
        if isRecording, let recorder, let fileName = activeFileName {
            let duration = max(recorder.currentTime, recordingElapsed)
            recorder.delegate = nil
            recorder.stop()
            finishIndexEntry(fileName: fileName, duration: duration)
            if let previous = idleTimerWasDisabled {
                DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = previous }
            }
        } else {
            recorder?.delegate = nil
            recorder?.stop()
        }
        player?.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: Index entries

    private static let audioExtensions: Set<String> = ["m4a", "aac", "caf", "wav", "mp4"]

    /// Recordings reach audio.json when they START (duration 0) so a crash or
    /// jetsam kill mid-lecture can't orphan the file. On load, adopt audio files
    /// that aren't indexed at all and measure entries that never got a duration.
    private func recoverUnfinishedRecordings() {
        let folder = store.audioFolderURL(for: noteID)
        let indexed = Set(recordings.map(\.fileName))
        let keys: [URLResourceKey] = [.creationDateKey, .fileSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                                  options: [.skipsHiddenFiles])) ?? []
        var adopted: [AudioRecording] = []
        for url in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = url.lastPathComponent
            guard Self.audioExtensions.contains(url.pathExtension.lowercased()),
                  !indexed.contains(name), SafeFileName.isValid(name) else { continue }
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard (values?.fileSize ?? 0) > 0 else { continue }
            let title = nextRecordingTitle(extra: adopted.count) + " (recovered)"
            adopted.append(AudioRecording(title: title, fileName: name,
                                          created: values?.creationDate ?? Date(), duration: 0))
        }
        if !adopted.isEmpty {
            recordings.append(contentsOf: adopted)
            recordings.sort { $0.created > $1.created }
            store.saveAudioRecordings(recordings, for: noteID)
        }
        for rec in recordings where !(rec.duration.isFinite && rec.duration > 0) {
            measure(rec)
        }
    }

    /// Reads the real duration off the main thread; marks files that can't play.
    private func measure(_ rec: AudioRecording) {
        guard let url = SafeFileName.url(in: store.audioFolderURL(for: noteID), rec.fileName) else {
            unplayableIDs.insert(rec.id)
            return
        }
        let id = rec.id
        Task { [weak self] in
            let asset = AVURLAsset(url: url)
            let playable = (try? await asset.load(.isPlayable)) ?? false
            let seconds = playable ? ((try? await asset.load(.duration))?.seconds ?? 0) : 0
            await MainActor.run {
                guard let self, id != self.activeRecordingID else { return }
                if playable, seconds.isFinite, seconds > 0 {
                    self.unplayableIDs.remove(id)
                    if let i = self.recordings.firstIndex(where: { $0.id == id }) {
                        self.recordings[i].duration = seconds
                        self.store.saveAudioRecordings(self.recordings, for: self.noteID)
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
        store.saveAudioRecordings(recordings, for: noteID)
    }

    private func nextRecordingTitle(extra: Int = 0) -> String {
        let existing = Set(recordings.map(\.title))
        var n = recordings.count + 1 + extra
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

    func pauseOrResumeRecording() {
        guard isRecording, let recorder else { return }
        if isPaused {
            recorder.record()
            isPaused = false
        } else {
            recorder.pause()
            isPaused = true
        }
    }

    func startRecording() {
        guard !isRecording, !isRequestingPermission else { return }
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
                self.beginRecordingSession()
            }
        }
    }

    private func beginRecordingSession() {
        guard !isRecording else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try session.setActive(true)
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        let folder = store.audioFolderURL(for: noteID)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fileName = "\(UUID().uuidString).m4a"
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
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                errorMessage = "Couldn’t start recording."
                return
            }
            recorder = rec
            activeFileName = fileName
            let entry = AudioRecording(title: nextRecordingTitle(), fileName: fileName, created: Date(), duration: 0)
            recordings.insert(entry, at: 0)
            activeRecordingID = entry.id
            store.saveAudioRecordings(recordings, for: noteID)
            isRecording = true
            isPaused = false
            recordingElapsed = 0
            keepScreenAwake(true)
            startTimer()
        } catch {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            errorMessage = error.localizedDescription
        }
    }

    func stopRecording() {
        isRequestingPermission = false
        guard isRecording, let recorder, let fileName = activeFileName else { return }
        let duration = max(recorder.currentTime, recordingElapsed)
        recorder.stop()
        self.recorder = nil
        activeFileName = nil
        isRecording = false
        isPaused = false
        stopTimer()
        keepScreenAwake(false)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        finishIndexEntry(fileName: fileName, duration: duration)
        recordingElapsed = 0
    }

    func togglePlayback(_ recording: AudioRecording) {
        isRequestingPermission = false
        if playingID == recording.id {
            stopPlayback()
            return
        }
        // Never end a recording as a side effect of tapping Play.
        guard !isRecording else { return }
        errorMessage = nil
        guard let url = SafeFileName.url(in: store.audioFolderURL(for: noteID), recording.fileName) else {
            errorMessage = "Couldn’t play this recording."
            return
        }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            guard p.play() else {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                errorMessage = "Couldn’t play this recording."
                return
            }
            player = p
            playingID = recording.id
            playbackDuration = max(p.duration, recording.duration)
            playbackTime = 0
            startTimer()
        } catch {
            errorMessage = "Couldn’t play this recording."
        }
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        player.currentTime = min(max(0, time), player.duration)
        playbackTime = player.currentTime
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playingID = nil
        playbackTime = 0
        playbackDuration = 0
        if !isRecording {
            stopTimer()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func delete(_ recording: AudioRecording) {
        guard recording.id != activeRecordingID else { return }
        if playingID == recording.id { stopPlayback() }
        unplayableIDs.remove(recording.id)
        recordings.removeAll { $0.id == recording.id }
        store.deleteAudioFile(recording.fileName, for: noteID)
        store.saveAudioRecordings(recordings, for: noteID)
    }

    func rename(_ recording: AudioRecording, to newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = recordings.firstIndex(where: { $0.id == recording.id }) else { return }
        recordings[i].title = trimmed
        store.saveAudioRecordings(recordings, for: noteID)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { self.stopPlayback() }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        DispatchQueue.main.async {
            self.stopPlayback()
            self.errorMessage = "Couldn’t play this recording."
        }
    }

    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        DispatchQueue.main.async {
            if self.isRecording {
                self.stopRecording()
            }
            if !flag {
                self.errorMessage = "Recording ended unexpectedly."
            }
        }
    }

    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        DispatchQueue.main.async {
            if self.isRecording { self.stopRecording() }
            self.errorMessage = "Recording encountered an encoding error."
        }
    }

    /// Runs in the common run-loop mode so times keep updating while the
    /// canvas is scrolling. Recording time is published once per second (it's
    /// shown in whole seconds); playback time every tick for the slider.
    private func startTimer() {
        stopTimer()
        let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.isRecording, !self.isPaused, let rec = self.recorder {
                let now = rec.currentTime
                if Int(now) != Int(self.recordingElapsed) { self.recordingElapsed = now }
            } else if let p = self.player, p.isPlaying {
                self.playbackTime = p.currentTime
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}

/// Toolbar button & popover for lecture audio recording/playback.
struct AudioNotesButton: View {
    @ObservedObject var audio: AudioNotesController
    @State private var showPanel = false

    var body: some View {
        Button { showPanel = true } label: {
            Image(systemName: audio.isRecording ? "waveform" : "mic")
                .font(.system(size: 17, weight: audio.isRecording ? .semibold : .regular))
                .foregroundStyle(audio.isRecording ? Color.red : Color.accentColor)
                .frame(width: 34, height: 36)
                .overlay(alignment: .topTrailing) {
                    if audio.isRecording {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 8, height: 8)
                            .offset(x: -2, y: 6)
                    } else if !audio.recordings.isEmpty {
                        Text("\(audio.recordings.count)")
                            .font(.system(size: 9, weight: .bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor))
                            .offset(x: 2, y: 2)
                    }
                }
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showPanel, arrowEdge: .top) {
            AudioNotesPanel(audio: audio)
                .presentationCompactAdaptation(.popover)
        }
        .accessibilityLabel(audio.isRecording ? "Recording audio note" : "Audio notes")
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

/// The capsule over the canvas while recording ("Recording audio 12:34").
/// Tapping it opens the audio panel.
struct AudioStatusPill: View {
    @ObservedObject var audio: AudioNotesController
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                Circle().fill(Color.white).frame(width: 8, height: 8)
                Text("Recording audio")
                    .font(.system(size: 13.5, weight: .semibold))
                RecordingElapsedText(clock: audio.clock)
                    .font(.system(size: 13.5, weight: .semibold).monospacedDigit())
                Text("· Tap to view")
                    .font(.system(size: 13.5, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(Color.red))
            .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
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
                    RecordingElapsedText(clock: audio.clock)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.red)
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
                    .accessibilityLabel(audio.isPaused ? "Resume" : "Pause")
                }
            }

            if let error = audio.errorMessage {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.orange)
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
                        ForEach(audio.recordings) { rec in
                            let playing = audio.playingID == rec.id
                            let inProgress = audio.activeRecordingID == rec.id
                            let unplayable = audio.unplayableIDs.contains(rec.id)
                            VStack(spacing: 6) {
                                HStack(spacing: 10) {
                                    Button { audio.togglePlayback(rec) } label: {
                                        Image(systemName: playing ? "stop.circle.fill" : "play.circle.fill")
                                            .font(.system(size: 26))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(audio.isRecording || inProgress || unplayable)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(rec.title)
                                            .font(.subheadline.weight(.medium))
                                            .lineLimit(1)
                                        Group {
                                            if inProgress {
                                                Text("Recording now…")
                                            } else if unplayable {
                                                Text("This recording was interrupted and can’t be played")
                                            } else {
                                                Text("\(rec.formattedDuration) · \(rec.created.formatted(.dateTime.month(.abbreviated).day().hour().minute()))")
                                            }
                                        }
                                        .font(.caption)
                                        .foregroundStyle(unplayable ? Color.orange : Color.secondary)
                                    }
                                    Spacer()
                                    Button(role: .destructive) { audio.delete(rec) } label: {
                                        Image(systemName: "trash")
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(inProgress)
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
    }
}
