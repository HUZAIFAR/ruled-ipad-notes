import AVFoundation

/// The audio files recordings are kept in.
///
/// New recordings are AAC in an ADTS stream (`.aac`). Each fraction of a
/// second in one is complete as soon as it is written, so a recording cut
/// short by a crash, a memory kill or a flat battery plays up to that moment.
/// An `.m4a` can't be played at all until its index is written, at the very
/// end. Recordings made before are `.m4a` files, and stay as they are.
enum RecordingFile {
    static let newFileExtension = "aac"

    static func isStream(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == newFileExtension
    }

    /// The recording's length, or nil if it can't be played. Reads the file,
    /// so it never runs on the main thread.
    static func playableDuration(of url: URL) async -> TimeInterval? {
        let seconds: TimeInterval
        if isStream(url) {
            // A stream doesn't say how long it is, and players only guess
            // from its first moments. AVAudioFile counts what is there, and
            // stops at a torn end.
            guard let file = try? AVAudioFile(forReading: url),
                  file.processingFormat.sampleRate > 0 else { return nil }
            seconds = Double(file.length) / file.processingFormat.sampleRate
        } else {
            let asset = AVURLAsset(url: url)
            guard (try? await asset.load(.isPlayable)) == true,
                  let duration = try? await asset.load(.duration) else { return nil }
            seconds = duration.seconds
        }
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    /// Removes a new recording's file if nothing was ever written to it. A
    /// stream has no header, so any audio at all makes it longer than that.
    @discardableResult
    static func removeIfEmpty(_ url: URL) -> Bool {
        guard isStream(url),
              let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int,
              size == 0 else { return false }
        return (try? FileManager.default.removeItem(at: url)) != nil
    }
}

/// Looks after a file while it is being recorded: every few seconds it has the
/// audio written so far moved from memory to storage, so that even a sudden
/// power loss costs only those seconds, and it notices when the file stops
/// growing (storage is full, say).
final class RecordingWatch {
    private static let queue = DispatchQueue(label: "ruled.recording.watch", qos: .utility)
    /// Checks in a row without new audio before `onStall` is called.
    private static let stallChecks = 3

    private let file: FileHandle
    private let timer: DispatchSourceTimer

    /// `onStall` is called on the main thread, once per stall. Nil if the
    /// file can't be opened.
    init?(url: URL, interval: TimeInterval = 5, onStall: @escaping () -> Void) {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        self.file = file
        timer = DispatchSource.makeTimerSource(queue: Self.queue)
        var size: UInt64 = 0
        var idleChecks = 0
        timer.setEventHandler {
            fsync(file.fileDescriptor)
            let now = (try? file.seekToEnd()) ?? size
            idleChecks = now > size ? 0 : idleChecks + 1
            size = now
            if idleChecks == Self.stallChecks { DispatchQueue.main.async(execute: onStall) }
        }
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(1))
        timer.activate()
    }

    /// Stops watching, after one last move to storage.
    func stop() {
        timer.cancel()
        Self.queue.async { [file] in fsync(file.fileDescriptor) }
    }

    deinit { timer.cancel() }
}
