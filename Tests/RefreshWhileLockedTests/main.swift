import Darwin
import Foundation

// MARK: Sleep, display and lock: only a real system sleep pauses

var state = RefreshActivityState()
assert(state.mode == .full)

// Locking keeps the quota refresh running; the display going off and on at the lock screen changes nothing.
assert(state.apply(.locked) == .none && state.mode == .quotaOnly)
assert(state.apply(.displaySleep) == .none && state.mode == .quotaOnly)
assert(state.apply(.displayWake) == .none && state.mode == .quotaOnly) // the lock screen is not a return
assert(state.apply(.unlocked) == .resumeFull && state.mode == .full)

// Display off without a lock: quota only, and back to full when it wakes.
assert(state.apply(.displaySleep) == .none && state.mode == .quotaOnly)
assert(state.apply(.displayWake) == .resumeFull && state.mode == .full)

// Locked, display off, then unlocked while the display is still off: still quota only until it wakes.
_ = state.apply(.locked)
_ = state.apply(.displaySleep)
assert(state.apply(.unlocked) == .none && state.mode == .quotaOnly)
assert(state.apply(.displayWake) == .resumeFull && state.mode == .full)

// Repeated or out of order events are harmless.
assert(state.apply(.unlocked) == .none && state.mode == .full)
assert(state.apply(.displayWake) == .none && state.mode == .full)
_ = state.apply(.locked)
assert(state.apply(.locked) == .none && state.mode == .quotaOnly)
_ = state.apply(.unlocked)

// Only willSleep pauses. A wake gets one forced refresh: full when the screen is up, quota only when it is not.
assert(state.apply(.willSleep) == .none && state.mode == .paused)
assert(state.apply(.didWake) == .resumeFull && state.mode == .full)
_ = state.apply(.locked)
assert(state.apply(.willSleep) == .none && state.mode == .paused)
assert(state.apply(.didWake) == .quotaWake && state.mode == .quotaOnly)
assert(state.apply(.displayWake) == .none && state.mode == .quotaOnly)
assert(state.apply(.unlocked) == .resumeFull && state.mode == .full)
// Asleep while the display was already off: the wake is quota only, the display wake then resumes.
_ = state.apply(.displaySleep)
_ = state.apply(.willSleep)
assert(state.apply(.didWake) == .quotaWake && state.mode == .quotaOnly)
assert(state.apply(.displayWake) == .resumeFull && state.mode == .full)

// Lock and display sleep alone never pause.
for event in [RefreshActivityState.Event.locked, .displaySleep] {
    var fresh = RefreshActivityState()
    _ = fresh.apply(event)
    assert(fresh.mode == .quotaOnly && fresh.mode != .paused)
}
// Starting while the screen is already locked or dark.
assert(RefreshActivityState(displayAsleep: false, screenLocked: true).mode == .quotaOnly)
assert(RefreshActivityState(displayAsleep: true, screenLocked: false).mode == .quotaOnly)
assert(RefreshActivityState().mode == .full)

// MARK: Protocol

typealias Proto = RefreshSocketProtocol
assert(Proto.parse("refresh\n") == .refresh && Proto.parse("refresh\r\n") == .refresh && Proto.parse("status") == .status)
assert(Proto.parse("  status \n") == .status)
for bad in ["", "\n", "REFRESH", "refresh now", "refresh;status", "stat", "quit\n", String(repeating: "x", count: 500)] {
    assert(Proto.parse(bad) == .unknown, bad)
}
assert(Proto.unknownCommandLine == "{\"ok\":false,\"error\":\"unknown command\"}\n")

let now = Date(timeIntervalSince1970: 1_800_000_000)
func object(_ reply: Proto.Reply) -> [String: Any] {
    let line = reply.jsonLine()
    assert(line.hasSuffix("\n") && line.filter { $0 == "\n" }.count == 1)
    return try! JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
}

// A fresh reading after a refresh.
var reply = Proto.reply(checkedAt: now.addingTimeInterval(-5), source: "endpoint", skipped: nil, error: nil, now: now, requireFresh: true)
assert(reply.ok && reply.ageSeconds == 5 && reply.source == "endpoint")
var json = object(reply)
assert(json["ok"] as? Bool == true && json["ageSeconds"] as? Int == 5 && json["source"] as? String == "endpoint")
assert(json["checkedAt"] as? String == "2027-01-15T07:59:55Z", "\(json["checkedAt"] ?? "nil")")
assert(json["skipped"] is NSNull && json["error"] is NSNull)
assert(Set(json.keys) == ["ok", "checkedAt", "ageSeconds", "source", "skipped", "error"])
// Keys appear in the documented order.
let line = reply.jsonLine()
let order = ["\"ok\"", "\"checkedAt\"", "\"ageSeconds\"", "\"source\"", "\"skipped\"", "\"error\""].map { line.range(of: $0)!.lowerBound }
assert(order == order.sorted())

// An old reading is not ok after a refresh (skipped by a cooldown), but a status just reports it.
reply = Proto.reply(checkedAt: now.addingTimeInterval(-600), source: "cache", skipped: "Rate limited, next try at 4:10 PM",
                    error: nil, now: now, requireFresh: true)
assert(!reply.ok && reply.ageSeconds == 600 && reply.skipped == "Rate limited, next try at 4:10 PM")
reply = Proto.reply(checkedAt: now.addingTimeInterval(-600), source: "cache", skipped: nil, error: nil, now: now, requireFresh: false)
assert(reply.ok && reply.ageSeconds == 600)
// Skipped by the 60 second gap with a fresh reading is still ok, and says why.
reply = Proto.reply(checkedAt: now.addingTimeInterval(-20), source: "endpoint", skipped: "Checked 20s ago", error: nil, now: now, requireFresh: true)
assert(reply.ok && reply.skipped == "Checked 20s ago")
// The edge of "fresh".
assert(Proto.reply(checkedAt: now.addingTimeInterval(-120), source: nil, skipped: nil, error: nil, now: now, requireFresh: true).ok)
assert(!Proto.reply(checkedAt: now.addingTimeInterval(-121), source: nil, skipped: nil, error: nil, now: now, requireFresh: true).ok)
// No reading at all, an unknown source, a clock step backwards, and long or odd text.
reply = Proto.reply(checkedAt: nil, source: nil, skipped: nil, error: "Claude Code is signed out.", now: now, requireFresh: false)
assert(!reply.ok && reply.ageSeconds == nil && reply.checkedAt == nil)
json = object(reply)
assert(json["checkedAt"] is NSNull && json["ageSeconds"] is NSNull && json["error"] as? String == "Claude Code is signed out.")
assert(Proto.reply(checkedAt: now, source: "bogus", skipped: nil, error: nil, now: now, requireFresh: false).source == nil)
assert(Proto.reply(checkedAt: now.addingTimeInterval(30), source: nil, skipped: nil, error: nil, now: now, requireFresh: true).ageSeconds == 0)
reply = Proto.reply(checkedAt: now, source: nil, skipped: String(repeating: "a", count: 1_000), error: "line one\nline \"two\" / three", now: now, requireFresh: false)
assert(reply.skipped!.count == 240 && !reply.error!.contains("\n"))
json = object(reply)
assert(json["error"] as? String == "line one line \"two\" / three")
for source in ["endpoint", "statusline", "cache"] {
    assert(Proto.reply(checkedAt: now, source: source, skipped: nil, error: nil, now: now, requireFresh: false).source == source)
}

// MARK: The socket server

let directory = URL(fileURLWithPath: "/tmp").appendingPathComponent("mxb-\(UUID().uuidString.prefix(8))")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
let socketPath = directory.appendingPathComponent("refresh.sock").path

/// Connects, sends `text` (nil sends nothing), reads until the server closes. Nil when connecting fails.
func ask(_ text: String?, path: String = socketPath, timeout: TimeInterval = 5, closeWrite: Bool = false) -> String? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    defer { close(fd) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard connected == 0 else { return nil }
    var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    if let text { _ = text.withCString { send(fd, $0, strlen($0), 0) } }
    if closeWrite { shutdown(fd, SHUT_WR) }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 512)
    while true {
        let count = read(fd, &buffer, buffer.count)
        if count <= 0 { break }
        data.append(contentsOf: buffer[0..<count])
    }
    return String(decoding: data, as: UTF8.self)
}

final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var commands: [Proto.Command] = []
    private(set) var deadlines: [Date] = []
    private var running = 0
    private(set) var maxRunning = 0
    func enter(_ command: Proto.Command, _ deadline: Date) {
        lock.lock(); commands.append(command); deadlines.append(deadline); running += 1; maxRunning = max(maxRunning, running); lock.unlock()
    }
    func leave() { lock.lock(); running -= 1; lock.unlock() }
}
let recorder = Recorder()
let handlerDelay = 0.3
let server = RefreshSocketServer(path: socketPath, requestTimeout: 15) { command, deadline in
    recorder.enter(command, deadline)
    defer { recorder.leave() }
    Thread.sleep(forTimeInterval: handlerDelay)
    return Proto.reply(checkedAt: Date(), source: "endpoint", skipped: command == .status ? "status" : nil, error: nil,
                       now: Date(), requireFresh: command == .refresh)
}

// A stale file left by a crashed run is replaced.
try Data("stale".utf8).write(to: URL(fileURLWithPath: socketPath))
assert(server.start())
var info = stat()
assert(stat(socketPath, &info) == 0 && (info.st_mode & S_IFMT) == S_IFSOCK)
assert(info.st_mode & 0o777 == 0o600, String(info.st_mode & 0o777, radix: 8))

let refreshed = ask("refresh\n")!
json = try JSONSerialization.jsonObject(with: Data(refreshed.utf8)) as! [String: Any]
assert(json["ok"] as? Bool == true && json["source"] as? String == "endpoint" && json["ageSeconds"] as? Int == 0)
let status = ask("status\n")!
json = try JSONSerialization.jsonObject(with: Data(status.utf8)) as! [String: Any]
assert(json["skipped"] as? String == "status")
assert(recorder.commands == [.refresh, .status])
// The deadline handed to the handler is 15 seconds after the connection.
let remaining = recorder.deadlines[0].timeIntervalSinceNow
assert(remaining > -2 && remaining < 15, "\(remaining)")

// A request with no trailing newline (the client closed its side) still works.
assert(ask("status", closeWrite: true)!.contains("\"ok\":true") && recorder.commands.count == 3)

// Unknown commands are ignored with the documented reply and never reach the handler.
assert(ask("bogus\n") == "{\"ok\":false,\"error\":\"unknown command\"}\n")
assert(ask("refresh please\n") == "{\"ok\":false,\"error\":\"unknown command\"}\n")
assert(ask(String(repeating: "x", count: 400) + "\n") == "{\"ok\":false,\"error\":\"unknown command\"}\n")
assert(recorder.commands.count == 3)

// The hand-trigger script talks to the same socket: JSON on stdout, exit 0 on ok and 1 otherwise.
if let root = ProcessInfo.processInfo.environment["MAXXBAR_ROOT"] {
    func runScript(_ arguments: [String], socket: String) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: root + "/Scripts/maxxbar-refresh")
        process.arguments = arguments
        process.environment = ["MAXXBAR_REFRESH_SOCKET": socket, "PATH": "/usr/bin:/bin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try! process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
    let viaScript = runScript([], socket: socketPath)
    assert(viaScript.status == 0 && viaScript.output.contains("\"ok\":true"), viaScript.output)
    assert(runScript(["status"], socket: socketPath).output.contains("\"skipped\":\"status\""))
    assert(runScript(["nonsense"], socket: socketPath).status == 64)
    let missing = runScript([], socket: directory.path + "/nothing.sock")
    assert(missing.status == 2 && missing.output.contains("not running"))
    let failing = RefreshSocketServer(path: directory.appendingPathComponent("failing.sock").path) { _, _ in
        Proto.Reply(ok: false, error: "rate limited")
    }
    assert(failing.start())
    let notOK = runScript([], socket: failing.path)
    assert(notOK.status == 1 && notOK.output.contains("rate limited"))
    failing.stop()
} else {
    print("MAXXBAR_ROOT not set: skipped the script checks")
}

// Two clients at once are served one at a time, in full.
let group = DispatchGroup()
let replies = Recorder2()
final class Recorder2: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var values: [String] = []
    func add(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
}
let started = Date()
for _ in 0..<3 {
    group.enter()
    DispatchQueue.global().async { replies.add(ask("refresh\n") ?? "none"); group.leave() }
}
group.wait()
assert(replies.values.count == 3 && replies.values.allSatisfy { $0.contains("\"ok\":true") })
assert(recorder.maxRunning == 1, "handlers overlapped: \(recorder.maxRunning)")
assert(Date().timeIntervalSince(started) >= handlerDelay * 3 - 0.05)

// A client that connects and says nothing gets a timeout reply, and the server keeps working.
let quiet = RefreshSocketServer(path: directory.appendingPathComponent("quiet.sock").path, requestTimeout: 1) { _, _ in
    Proto.Reply(ok: true)
}
assert(quiet.start())
let silentStart = Date()
assert(ask(nil, path: quiet.path) == "{\"ok\":false,\"error\":\"timed out\"}\n")
assert(Date().timeIntervalSince(silentStart) < 3)
assert(ask("status\n", path: quiet.path)!.contains("\"ok\":true"))
quiet.stop()

// Stopping removes the socket, and a new server can start on the same path.
server.stop()
assert(!FileManager.default.fileExists(atPath: socketPath) && ask("status\n") == nil)
let again = RefreshSocketServer(path: socketPath) { _, _ in Proto.Reply(ok: true) }
assert(again.start() && ask("status\n")!.contains("\"ok\":true"))
// Starting a second server on the same path takes the path over (the app removes and recreates it on launch).
let takeover = RefreshSocketServer(path: socketPath) { _, _ in Proto.Reply(ok: false, error: "takeover") }
assert(takeover.start() && ask("status\n")!.contains("takeover"))
takeover.stop()
again.stop()

// A path too long for a Unix socket fails cleanly instead of crashing.
let tooLong = RefreshSocketServer(path: directory.path + "/" + String(repeating: "a", count: 120) + ".sock") { _, _ in Proto.Reply(ok: true) }
assert(!tooLong.start())

print("Refresh while locked checks passed")
