import CryptoKit
import Foundation
import Network
import Security

/// What can go wrong talking to the Mac.
enum LiveError: LocalizedError {
    case timedOut
    case closed
    case badReply
    case refused(String)
    /// The Mac's certificate isn't the one this iPad pinned.
    case notThatMac

    var errorDescription: String? {
        switch self {
        case .timedOut: return "The Mac took too long to answer."
        case .closed: return "The connection to the Mac closed."
        case .badReply: return "The Mac sent something Ruled doesn't understand."
        case .notThatMac: return "That isn't the Mac this iPad connected to."
        case .refused(let message): return message
        }
    }
}

/// A reply from the Mac (its JSON header).
struct LiveReply {
    let fields: [String: Any]
    var type: String { fields["type"] as? String ?? "" }
    func string(_ key: String) -> String? { fields[key] as? String }
}

/// One TLS connection to Ruled Live on a Mac. Every message, both ways, is
/// [u32 header length][u32 payload length][JSON header][payload], big-endian.
///
/// The Mac's certificate is pinned: `pin` is the SHA-256 of the certificate this
/// iPad saw when it connected to the Mac, and any other certificate is refused,
/// so nothing else on the network can pose as the Mac and collect the key.
/// With no pin yet (first contact), the certificate is accepted and recorded.
final class LiveConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "app.ruled.live.connection")
    private let lock = NSLock()
    private var timedOut = false
    private let seen: Seen

    /// The certificate the Mac presented (SHA-256, hex), once the connection is open.
    var certificate: String? { seen.value }

    init(to endpoint: NWEndpoint, pin: String?) {
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        let seen = Seen()
        self.seen = seen
        sec_protocol_options_set_verify_block(security, { _, trust, complete in
            let serverTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate],
                  let leaf = chain.first else {
                complete(false)
                return
            }
            let fingerprint = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
                .map { String(format: "%02x", $0) }.joined()
            seen.value = fingerprint
            if let pin, pin != fingerprint {
                seen.rejected = true
                seen.onReject?()  // stop now rather than let the connection keep retrying
                complete(false)
            } else {
                complete(true)
            }
        }, DispatchQueue(label: "app.ruled.live.tls"))
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 6
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = false
        let connection = NWConnection(to: endpoint, using: parameters)
        self.connection = connection
        seen.onReject = { [weak connection] in connection?.cancel() }
    }

    deinit { connection.cancel() }

    func close() { connection.cancel() }

    /// Connects, failing quickly when the Mac can't be reached.
    func open(timeout: TimeInterval) async throws {
        do {
            try await connect(timeout: timeout)
        } catch {
            throw seen.rejected ? LiveError.notThatMac : error
        }
    }

    private func connect(timeout: TimeInterval) async throws {
        try await withTimeout(timeout) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let once = Once(continuation)
                self.connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: once.resume(.success(()))
                    case .waiting(let error), .failed(let error): once.resume(.failure(error))
                    case .cancelled: once.resume(.failure(LiveError.closed))
                    default: break
                    }
                }
                self.connection.start(queue: self.queue)
            }
        }
    }

    /// Sends one message and waits for the Mac's answer.
    func request(_ header: [String: Any], payload: Data = Data(), timeout: TimeInterval) async throws -> LiveReply {
        let message = try Self.frame(header, payload: payload)
        return try await withTimeout(timeout) {
            try await self.send(message)
            let prefix = try await self.receive(exactly: 8)
            let headerLength = Int(prefix.bigEndianUInt32(at: 0))
            let payloadLength = Int(prefix.bigEndianUInt32(at: 4))
            guard headerLength > 0, headerLength <= 64 * 1024, payloadLength <= 1 << 20 else {
                throw LiveError.badReply
            }
            let body = try await self.receive(exactly: headerLength)
            if payloadLength > 0 { _ = try await self.receive(exactly: payloadLength) }
            guard let fields = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
                  fields["type"] is String else { throw LiveError.badReply }
            return LiveReply(fields: fields)
        }
    }

    static func frame(_ header: [String: Any], payload: Data) throws -> Data {
        let body = try JSONSerialization.data(withJSONObject: header)
        var data = Data(capacity: 8 + body.count + payload.count)
        data.appendBigEndian(UInt32(body.count))
        data.appendBigEndian(UInt32(payload.count))
        data.append(body)
        data.append(payload)
        return data
    }

    // MARK: Pieces

    /// Cancelling the connection ends any send or receive still waiting, so a
    /// timeout or a cancelled task never leaves a call hanging.
    private func withTimeout<T>(_ seconds: TimeInterval, _ work: () async throws -> T) async throws -> T {
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.timedOut = true
            self.lock.unlock()
            self.connection.cancel()
        }
        queue.asyncAfter(deadline: .now() + seconds, execute: watchdog)
        defer { watchdog.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await work()
            } onCancel: { [connection] in
                connection.cancel()
            }
        } catch {
            throw lock.withLock({ timedOut }) ? LiveError.timedOut : error
        }
    }

    private func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private func receive(exactly count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let data, data.count == count {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: error ?? LiveError.closed)
                }
            }
        }
    }
}

/// What the TLS handshake saw: the certificate's fingerprint, and whether it was refused.
private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    private var refused = false
    var onReject: (() -> Void)?

    var value: String? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }

    var rejected: Bool {
        get { lock.lock(); defer { lock.unlock() }; return refused }
        set { lock.lock(); refused = newValue; lock.unlock() }
    }
}

/// Resumes a continuation at most once, whichever callback gets there first.
private final class Once<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<T, Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }
}

private extension Data {
    mutating func appendBigEndian(_ value: UInt32) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    func bigEndianUInt32(at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for i in 0..<4 { value = value << 8 | UInt32(self[startIndex + offset + i]) }
        return value
    }
}

/// The token a Mac gave this iPad, kept in the Keychain (one per Mac).
enum LiveKeychain {
    private static let service = "app.ruled.live"

    static func token(for mac: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: mac,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ token: String, for mac: String) {
        delete(mac)
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: mac,
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status != errSecSuccess {
            NSLog("LiveKeychain.save failed: %d", status)
        }
    }

    static func delete(_ mac: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: mac,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
