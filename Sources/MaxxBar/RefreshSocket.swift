import Darwin
import Foundation

/// The line protocol of MaxxBar's local refresh socket (`refresh.sock` in Application Support/MaxxBar).
///
/// A client connects, sends one line (`refresh` or `status`) and reads one JSON line back. MaxxBar closes the
/// connection after the reply. The socket is a Unix domain socket with mode 0600, so only the signed-in user can
/// use it: no TCP port, no firewall prompt and no token to protect.
enum RefreshSocketProtocol {
    enum Command: Equatable {
        /// Run the Claude-only forced refresh (trigger `.manual`, so every gate applies), write the usage feed, reply.
        case refresh
        /// Reply with the current reading without asking the endpoint.
        case status
        case unknown
    }

    /// A reading at most this old counts as fresh after a `refresh`.
    static let freshEnough: TimeInterval = 120
    static let unknownCommandLine = #"{"ok":false,"error":"unknown command"}"# + "\n"
    static let timeoutLine = #"{"ok":false,"error":"timed out"}"# + "\n"
    static let maxCommandBytes = 64

    static func parse(_ line: String) -> Command {
        switch line.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "refresh": return .refresh
        case "status": return .status
        default: return .unknown
        }
    }

    /// The reply for both commands. All fields are always present; `null` means unknown or not applicable.
    struct Reply: Equatable {
        /// For `refresh`: a Claude reading exists and is at most `freshEnough` old. For `status`: a reading exists.
        var ok: Bool
        var checkedAt: Date?
        var ageSeconds: Int?
        /// "endpoint", "statusline" or "cache".
        var source: String?
        /// Why no new request was made (cooldown, the 60 second gap, the hourly limit), when that is the case.
        var skipped: String?
        var error: String?

        /// One JSON line, keys in a fixed order, ending in a newline.
        func jsonLine() -> String {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            let fields: [(String, String)] = [
                ("ok", ok ? "true" : "false"),
                ("checkedAt", Self.quote(checkedAt.map(iso.string(from:)))),
                ("ageSeconds", ageSeconds.map(String.init) ?? "null"),
                ("source", Self.quote(source)),
                ("skipped", Self.quote(skipped)),
                ("error", Self.quote(error))
            ]
            return "{" + fields.map { "\"\($0.0)\":\($0.1)" }.joined(separator: ",") + "}\n"
        }

        private static func quote(_ value: String?) -> String {
            guard let value else { return "null" }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else { return "null" }
            return text
        }
    }

    /// Builds a reply from what MaxxBar knows about the Claude reading. `requireFresh` is true after a `refresh`.
    static func reply(
        checkedAt: Date?, source: String?, skipped: String?, error: String?, now: Date, requireFresh: Bool
    ) -> Reply {
        let age = checkedAt.map { max(Int(now.timeIntervalSince($0)), 0) }
        let knownSources: Set<String> = ["endpoint", "statusline", "cache"]
        let fresh = age.map { TimeInterval($0) <= freshEnough } ?? false
        return Reply(
            ok: checkedAt != nil && (!requireFresh || fresh),
            checkedAt: checkedAt,
            ageSeconds: age,
            source: source.flatMap { knownSources.contains($0) ? $0 : nil },
            skipped: skipped.map(clip),
            error: error.map(clip)
        )
    }

    /// Messages are short and never contain tokens; clip them anyway so a reply stays one small line.
    private static func clip(_ text: String) -> String {
        let single = text.replacingOccurrences(of: "\n", with: " ")
        return single.count > 240 ? String(single.prefix(240)) : single
    }
}

/// Serves `RefreshSocketProtocol` on a Unix domain socket, one client at a time.
///
/// The handler blocks until it has a reply or the deadline (15 seconds after the connection) passes; it runs on
/// the server's own thread, never on the main thread, so it may wait for the main actor.
final class RefreshSocketServer: @unchecked Sendable {
    typealias Handler = @Sendable (_ command: RefreshSocketProtocol.Command, _ deadline: Date) -> RefreshSocketProtocol.Reply

    /// Each request has this long, from connect to reply.
    static let defaultRequestTimeout: TimeInterval = 15

    static var defaultPath: String {
        NSHomeDirectory() + "/Library/Application Support/MaxxBar/refresh.sock"
    }

    let path: String
    let requestTimeout: TimeInterval
    private let handler: Handler
    private let lock = NSLock()
    private var listener: Int32 = -1
    private var stopped = false

    init(
        path: String = RefreshSocketServer.defaultPath,
        requestTimeout: TimeInterval = RefreshSocketServer.defaultRequestTimeout,
        handler: @escaping Handler
    ) {
        self.path = path
        self.requestTimeout = requestTimeout
        self.handler = handler
    }

    /// Removes any old socket file, creates a new one with mode 0600 and starts serving. False when the socket
    /// could not be created (for example a path longer than a Unix socket allows).
    @discardableResult
    func start() -> Bool {
        var address = sockaddr_un()
        let maxPath = MemoryLayout.size(ofValue: address.sun_path)
        let pathBytes = Array(path.utf8)
        guard pathBytes.count < maxPath else { return false }

        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true
        )
        unlink(path)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)

        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: pathBytes + [0])
        }
        // A restrictive umask means the file never exists with wider permissions, even for an instant.
        let previousMask = umask(0o177)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(previousMask)
        guard bound == 0, chmod(path, 0o600) == 0, listen(descriptor, 8) == 0 else {
            close(descriptor)
            unlink(path)
            return false
        }

        lock.lock()
        listener = descriptor
        stopped = false
        lock.unlock()
        let thread = Thread { [self] in acceptLoop(descriptor) }
        thread.name = "MaxxBar refresh socket"
        thread.qualityOfService = .utility
        thread.start()
        return true
    }

    func stop() {
        lock.lock()
        stopped = true
        let descriptor = listener
        listener = -1
        lock.unlock()
        if descriptor >= 0 {
            shutdown(descriptor, SHUT_RDWR)
            close(descriptor)
        }
        unlink(path)
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func acceptLoop(_ descriptor: Int32) {
        while !isStopped {
            let client = accept(descriptor, nil, nil)
            if client < 0 {
                if isStopped || errno == EBADF || errno == EINVAL { return }
                if errno != EINTR { usleep(100_000) }
                continue
            }
            serve(client)
            close(client)
        }
    }

    private func serve(_ client: Int32) {
        var noSigPipe: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let deadline = Date().addingTimeInterval(requestTimeout)
        guard let line = Self.readLine(from: client, until: deadline) else {
            Self.write(RefreshSocketProtocol.timeoutLine, to: client)
            return
        }
        let command = RefreshSocketProtocol.parse(line)
        guard command != .unknown else {
            Self.write(RefreshSocketProtocol.unknownCommandLine, to: client)
            return
        }
        let reply = handler(command, deadline)
        Self.write(reply.jsonLine(), to: client)
    }

    /// Reads up to the first newline (or the end of input). Nil on timeout or when nothing arrived.
    /// A line longer than `maxCommandBytes` comes back truncated, which parses as an unknown command.
    private static func readLine(from client: Int32, until deadline: Date) -> String? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 128)
        while data.count <= RefreshSocketProtocol.maxCommandBytes, !data.contains(10) {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            var descriptor = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(min(remaining * 1_000, 15_000)))
            if ready < 0 { if errno == EINTR { continue }; return nil }
            if ready == 0 { continue }
            let count = read(client, &buffer, buffer.count)
            if count < 0 { if errno == EINTR { continue }; return nil }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }
        guard !data.isEmpty else { return nil }
        let line = data.prefix(while: { $0 != 10 })
        return String(decoding: line, as: UTF8.self)
    }

    private static func write(_ text: String, to client: Int32) {
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }
            if written < 0 { if errno == EINTR { continue }; return }
            offset += written
        }
    }
}
