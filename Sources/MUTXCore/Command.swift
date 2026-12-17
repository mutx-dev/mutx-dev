import Darwin
import Foundation

/// How urgently MUTX works. Only what a person started and is waiting for runs at user-initiated: a cleanup scan they
/// asked for or are watching, its review, the run itself, Put Back and Empty Trash. Scheduled, unattended and resident
/// work, and re-checks of figures already on screen, stay at utility or background, so MUTX stays out of the way.
/// The Git, lsof and Bollard processes a task starts run at its class too: on a busy Mac each took 30 to 60 times as
/// long at utility.
extension TaskPriority {
    package static let attended = TaskPriority.userInitiated
    package static let unattended = TaskPriority.utility

    /// The current task's priority under that rule: attended stays attended, background stays background, and
    /// anything between runs unattended.
    package static var caller: TaskPriority {
        let priority = Task.currentPriority
        return priority >= .attended ? .attended : priority <= .background ? .background : .unattended
    }
}

extension DispatchQoS.QoSClass {
    /// The class of `TaskPriority.caller`, for blocking work moved off the cooperative pool.
    package static var caller: Self {
        switch TaskPriority.caller {
        case .attended: .userInitiated
        case .background: .background
        default: .utility
        }
    }
}

struct CommandResult: Sendable {
    let status: Int32
    let out: Data
    let err: Data
    let truncated: Bool
}

enum Command {
    static func run(
        _ executable: String, _ arguments: [String], in directory: URL,
        environment: [String: String], input: Data? = nil, timeout: TimeInterval = 30,
        limit: Int = 8 * 1024 * 1024, onOutput: (@Sendable (Data) -> Void)? = nil
    ) async throws -> CommandResult {
        try Task.checkCancellation()
        let fd = kqueue()
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let queue = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let qos = DispatchQoS.QoSClass.caller
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let result: CommandResult = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: qos).async {
                    continuation.resume(
                        with: Result {
                            try execute(
                                executable, arguments, directory, environment, input ?? Data(),
                                timeout, max(0, limit), onOutput, queue.fileDescriptor,
                                qos == .userInitiated ? nil : qos.rawValue)
                        })
                }
            }
            try Task.checkCancellation()
            return result
        } onCancel: {
            try? watch(queue.fileDescriptor, 0, EVFILT_USER, UInt32(NOTE_TRIGGER))
        }
    }

    private static func watch(_ queue: Int32, _ id: Int32, _ filter: Int32, _ options: UInt32 = 0) throws {
        var change = kevent64_s(
            ident: UInt64(id), filter: Int16(filter), flags: UInt16(EV_ADD),
            fflags: options, data: 0, udata: 0, ext: (0, 0))
        while kevent64(queue, &change, 1, nil, 0, 0, nil) < 0 {
            if errno != EINTR { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
    }

    private static func spawn(
        _ executable: String, _ arguments: [String], _ directory: URL,
        _ environment: [String: String], _ handles: [FileHandle], _ qos: qos_class_t?
    ) throws -> pid_t {
        func check(_ code: Int32) throws {
            if code != 0 { throw Failure("Could not run \(executable). \(String(cString: strerror(code)))") }
        }
        let args = [executable] + arguments
        let env = environment.map { "\($0.key)=\($0.value)" }
        if (args + env + [directory.path]).contains(where: { $0.utf8.contains(0) })
            || environment.keys.contains(where: { $0.isEmpty || $0.contains("=") })
        {
            try check(EINVAL)
        }
        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        if #available(macOS 26, *) {
            try check(posix_spawn_file_actions_addchdir(&actions, directory.path))
        } else {
            try check(posix_spawn_file_actions_addchdir_np(&actions, directory.path))
        }
        for (index, handle) in handles.enumerated() {
            try check(posix_spawn_file_actions_adddup2(&actions, handle.fileDescriptor, Int32(index)))
        }
        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        // Dispatch workers block signals that should still reach the child.
        let flags =
            POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP
            | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        try check(posix_spawnattr_setflags(&attributes, Int16(flags)))
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        // Without a class the child would run at the default, above the survey that started it. Only utility and
        // background can be set: at user-initiated the child inherits this thread's class.
        if let qos { try check(posix_spawnattr_set_qos_class_np(&attributes, qos)) }
        var signals: sigset_t = 0
        try check(posix_spawnattr_setsigmask(&attributes, &signals))
        sigfillset(&signals)
        try check(posix_spawnattr_setsigdefault(&attributes, &signals))
        var argv = args.map { strdup($0) } + [nil]
        var envp = env.map { strdup($0) } + [nil]
        defer { for pointer in argv + envp { free(pointer) } }
        if argv.dropLast().contains(nil) || envp.dropLast().contains(nil) { try check(ENOMEM) }
        var pid: pid_t = 0
        try check(posix_spawn(&pid, executable, &actions, &attributes, &argv, &envp))
        return pid
    }

    // On a busy Mac, system pipes may shrink to 512 bytes and report
    // EVFILT_WRITE while full. One-way local sockets provide backpressure.
    private static func channel() throws -> (FileHandle, FileHandle) {
        var ends: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        let reader = FileHandle(fileDescriptor: ends[0], closeOnDealloc: true)
        let writer = FileHandle(fileDescriptor: ends[1], closeOnDealloc: true)
        guard shutdown(ends[0], SHUT_WR) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        return (reader, writer)
    }

    private static func execute(
        _ executable: String, _ arguments: [String], _ directory: URL, _ environment: [String: String],
        _ input: Data, _ timeout: TimeInterval, _ limit: Int, _ onOutput: (@Sendable (Data) -> Void)?,
        _ queue: Int32, _ qos: qos_class_t?
    ) throws -> CommandResult {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let (stdin, writer) = try channel()
        let (out, stdout) = try channel()
        let (err, stderr) = try channel()
        let child = [stdin, stdout, stderr]
        let pid = try spawn(executable, arguments, directory, environment, child, qos)
        func reap() throws -> Int32 {
            // The shell can exit with helpers still in its process group. Stop them
            // while the unreaped group leader still reserves this PID.
            kill(-pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 {
                if errno != EINTR { throw POSIXError(.init(rawValue: errno) ?? .ECHILD) }
            }
            let signal = status & 0x7f
            return signal == 0 ? (status >> 8) & 0xff : 128 + signal
        }
        var finished = false
        defer {
            if !finished { _ = try? reap() }
        }
        for handle in child { try handle.close() }
        let stdoutFD = out.fileDescriptor
        var readers = [stdoutFD: out, err.fileDescriptor: err]
        for fd in readers.keys { try watch(queue, fd, EVFILT_READ) }
        if input.isEmpty {
            try writer.close()
        } else {
            let fd = writer.fileDescriptor
            guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            try watch(queue, fd, EVFILT_WRITE)
        }

        // A very short command may already be a zombie by the time we register.
        var exited = false
        do { try watch(queue, pid, EVFILT_PROC, NOTE_EXIT) } catch POSIXError.ESRCH { exited = true }
        var output = Data(), errors = Data(), truncated = false, offset = 0
        var events = [kevent64_s](repeating: kevent64_s(), count: 5)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let remaining = min(deadline - ProcessInfo.processInfo.systemUptime, 86_400)
            guard remaining > 0 else { throw Failure("\(executable) timed out after \(timeout) seconds.") }
            // After exit, take one last snapshot. Descendants can hold the pipes open indefinitely.
            let finalDrain = exited
            var wait =
                finalDrain
                ? timespec()
                : timespec(
                    tv_sec: Int(remaining), tv_nsec: Int(remaining.truncatingRemainder(dividingBy: 1) * 1e9))
            let count = kevent64(queue, nil, 0, &events, Int32(events.count), 0, &wait)
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            for event in events.prefix(Int(count)) {
                let fd = Int32(event.ident)
                switch Int32(event.filter) {
                case EVFILT_USER: throw CancellationError()
                case EVFILT_PROC: exited = true
                case EVFILT_WRITE:
                    // Read errno inside the closure: releasing the buffer afterwards may overwrite it.
                    let (written, code) = input.withUnsafeBytes { bytes in
                        let written = Darwin.write(fd, bytes.baseAddress! + offset, input.count - offset)
                        return (written, written < 0 ? errno : 0)
                    }
                    if written > 0 {
                        offset += written
                    } else if written < 0 && code != EPIPE && code != EAGAIN && code != EINTR {
                        throw POSIXError(.init(rawValue: code) ?? .EIO)
                    }
                    if offset == input.count || code == EPIPE { try writer.close() }
                default:
                    if event.data == 0 {
                        try readers.removeValue(forKey: fd)?.close()
                        continue
                    }
                    var pending = Int(event.data)
                    while pending > 0 {
                        let count = Darwin.read(fd, &buffer, min(pending, buffer.count))
                        if count < 0 {
                            if errno == EINTR { continue }
                            throw POSIXError(.init(rawValue: errno) ?? .EIO)
                        }
                        if count == 0 { break }
                        pending -= count
                        onOutput?(Data(buffer.prefix(count)))
                        let keep = min(count, limit - output.count - errors.count)
                        if keep < count { truncated = true }
                        if keep == 0 { continue }
                        if fd == stdoutFD {
                            output.append(buffer, count: keep)
                        } else {
                            errors.append(buffer, count: keep)
                        }
                    }
                }
            }
            if finalDrain { break }
        }
        finished = true
        return try CommandResult(status: reap(), out: output, err: errors, truncated: truncated)
    }
}
