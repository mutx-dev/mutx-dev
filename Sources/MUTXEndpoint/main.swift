import Darwin
import EndpointSecurity
import Foundation
import MUTXSystem
import os

// MUTX's Endpoint Security client. It only observes: NOTIFY events, never AUTH, so it can't block or slow any file
// operation. It copies a few fields out of each message, folds them into per-folder and per-agent totals, and once
// a minute appends one compact record per user to `EndpointSpool.live`. Nothing leaves the Mac.

let log = Logger(subsystem: "dev.mutx.desktop.endpoint", category: "endpoint")

final class Monitor: @unchecked Sendable {
    /// Everything below runs on this queue; the Endpoint Security handler only copies and enqueues.
    private let queue = DispatchQueue(label: "dev.mutx.desktop.endpoint")
    private var aggregator = EndpointAggregator(start: Date())
    private var processes: [Int32: EndpointProcess] = [:]
    private var charged: [Int32: EndpointResponsible] = [:]
    private var timer: DispatchSourceTimer?
    private var pruned = Date.distantPast
    private let spool = EndpointSpool.live
    private lazy var attribution = EndpointAttribution { [unowned self] pid in self.process(pid) }

    static let events: [es_event_type_t] = [
        ES_EVENT_TYPE_NOTIFY_CREATE, ES_EVENT_TYPE_NOTIFY_WRITE, ES_EVENT_TYPE_NOTIFY_CLOSE,
        ES_EVENT_TYPE_NOTIFY_RENAME, ES_EVENT_TYPE_NOTIFY_UNLINK, ES_EVENT_TYPE_NOTIFY_TRUNCATE,
        ES_EVENT_TYPE_NOTIFY_CLONE,
        // Process lifetimes, so writes are charged to the right process tree without asking libproc each time.
        ES_EVENT_TYPE_NOTIFY_FORK, ES_EVENT_TYPE_NOTIFY_EXEC, ES_EVENT_TYPE_NOTIFY_EXIT,
    ]

    func start() -> Bool {
        var client: OpaquePointer?
        let result = es_new_client(&client) { [self] _, message in receive(message) }
        guard result == ES_NEW_CLIENT_RESULT_SUCCESS, let client else {
            log.error("es_new_client failed: \(result.rawValue, privacy: .public)")
            return false
        }
        mute(client)
        guard es_subscribe(client, Self.events, UInt32(Self.events.count)) == ES_RETURN_SUCCESS else {
            log.error("es_subscribe failed")
            es_delete_client(client)
            return false
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 60, repeating: 60, leeway: .seconds(5))
        timer.setEventHandler { [self] in flush() }
        timer.resume()
        self.timer = timer
        return true
    }

    /// Own writes, system paths and system daemons never reach the handler.
    private func mute(_ client: OpaquePointer) {
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        if status == KERN_SUCCESS { es_mute_process(client, &token) }
        for path in EndpointMutes.targets { es_mute_path(client, path, ES_MUTE_PATH_TYPE_TARGET_PREFIX) }
        for path in EndpointMutes.processes { es_mute_path(client, path, ES_MUTE_PATH_TYPE_PREFIX) }
    }

    /// Runs on Endpoint Security's queue. The message is only valid during this call, so copy and leave.
    private func receive(_ message: UnsafePointer<es_message_t>) {
        let process = message.pointee.process.pointee
        // audit_token_t holds pid in val[5] and the effective uid in val[1] (see audit_token_to_pid in libbsm).
        let pid = Int32(bitPattern: process.audit_token.val.5)
        let uid = process.audit_token.val.1
        let me = EndpointProcess(pid: pid, parent: process.ppid, executable: Self.path(process.executable))
        let event = message.pointee.event
        var file: EndpointEvent?
        switch message.pointee.event_type {
        case ES_EVENT_TYPE_NOTIFY_FORK:
            let child = event.fork.child.pointee
            let record = EndpointProcess(
                pid: Int32(bitPattern: child.audit_token.val.5), parent: pid,
                executable: Self.path(child.executable))
            queue.async { [self] in remember(record) }
        case ES_EVENT_TYPE_NOTIFY_EXEC:
            let target = event.exec.target.pointee
            let executable = Self.path(target.executable)
            let record = EndpointProcess(
                pid: Int32(bitPattern: target.audit_token.val.5), parent: target.ppid, executable: executable,
                script: Self.script(message, executable: executable))
            queue.async { [self] in remember(record) }
        case ES_EVENT_TYPE_NOTIFY_EXIT:
            queue.async { [self] in
                processes[pid] = nil
                charged[pid] = nil
            }
        case ES_EVENT_TYPE_NOTIFY_CREATE:
            let create = event.create
            if create.destination_type == ES_DESTINATION_TYPE_EXISTING_FILE {
                file = Self.event(.create, create.destination.existing_file, pid: pid, uid: uid)
            } else {
                let path =
                    Self.path(create.destination.new_path.dir) + "/"
                    + Self.string(create.destination.new_path.filename)
                file = EndpointEvent(kind: .create, pid: pid, uid: uid, path: path)
            }
        case ES_EVENT_TYPE_NOTIFY_WRITE:
            file = Self.event(.write, event.write.target, pid: pid, uid: uid)
        case ES_EVENT_TYPE_NOTIFY_CLOSE:
            if event.close.modified { file = Self.event(.close, event.close.target, pid: pid, uid: uid) }
        case ES_EVENT_TYPE_NOTIFY_TRUNCATE:
            file = Self.event(.truncate, event.truncate.target, pid: pid, uid: uid)
        case ES_EVENT_TYPE_NOTIFY_UNLINK:
            file = Self.event(.unlink, event.unlink.target, pid: pid, uid: uid)
        case ES_EVENT_TYPE_NOTIFY_RENAME:
            let rename = event.rename
            let source = rename.source.pointee
            let destination =
                rename.destination_type == ES_DESTINATION_TYPE_EXISTING_FILE
                ? Self.path(rename.destination.existing_file)
                : Self.path(rename.destination.new_path.dir) + "/"
                    + Self.string(rename.destination.new_path.filename)
            file = EndpointEvent(
                kind: .rename, pid: pid, uid: uid, path: destination, source: Self.path(rename.source),
                device: Int64(source.stat.st_dev), inode: source.stat.st_ino,
                allocated: Int64(source.stat.st_blocks) * 512, links: Int(source.stat.st_nlink),
                isDirectory: source.stat.st_mode & S_IFMT == S_IFDIR)
        case ES_EVENT_TYPE_NOTIFY_CLONE:
            let clone = event.clone
            file = EndpointEvent(
                kind: .clone, pid: pid, uid: uid,
                path: Self.path(clone.target_dir) + "/" + Self.string(clone.target_name),
                source: Self.path(clone.source))
        default:
            break
        }
        guard let file else { return }
        queue.async { [self] in
            if processes[pid] == nil { processes[pid] = me }
            let responsible = charged[pid] ?? attribution.responsible(for: pid)
            charged[pid] = responsible
            aggregator.add(file, charged: responsible)
        }
    }

    private func remember(_ record: EndpointProcess) {
        processes[record.pid] = record
        // A new program or a new child changes who this pid's writes belong to.
        charged[record.pid] = nil
    }

    /// From the events seen so far, or from libproc for processes that started before the extension.
    private func process(_ pid: Int32) -> EndpointProcess? {
        if let known = processes[pid] { return known }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let executable =
            proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0
            ? String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self) : ""
        let record = EndpointProcess(pid: pid, parent: Int32(info.pbi_ppid), executable: executable)
        processes[pid] = record
        return record
    }

    private func flush() {
        let now = Date()
        for record in aggregator.flush(end: now) {
            do { try spool.write(record) } catch {
                log.error("Couldn’t write a record: \(error.localizedDescription, privacy: .public)")
            }
        }
        if now.timeIntervalSince(pruned) > 3600 {
            spool.prune(now: now)
            pruned = now
        }
        if processes.count > 65_536 {
            processes = [:]
            charged = [:]
        }
    }

    /// Writes what is pending before the extension stops.
    func stop() { queue.sync { flush() } }

    private static let interpreters: Set<String> = ["node", "bun", "deno", "python", "python3", "ruby"]

    /// The script an interpreter runs, from `argv[1]`, so `node …/claude-code/cli.js` names Claude Code.
    private static func script(_ message: UnsafePointer<es_message_t>, executable: String) -> String? {
        guard interpreters.contains((executable as NSString).lastPathComponent),
            let offset = MemoryLayout<es_message_t>.offset(of: \es_message_t.event)
        else { return nil }
        // The argument accessors read past the struct into the message, so they need a pointer into it.
        let exec = (UnsafeRawPointer(message) + offset).assumingMemoryBound(to: es_event_exec_t.self)
        guard es_exec_arg_count(exec) > 1 else { return nil }
        return string(es_exec_arg(exec, 1))
    }

    private static func event(
        _ kind: EndpointEvent.Kind, _ file: UnsafeMutablePointer<es_file_t>, pid: Int32, uid: UInt32
    ) -> EndpointEvent {
        let info = file.pointee.stat
        return EndpointEvent(
            kind: kind, pid: pid, uid: uid, path: path(file), device: Int64(info.st_dev), inode: info.st_ino,
            allocated: Int64(info.st_blocks) * 512, links: Int(info.st_nlink),
            isDirectory: info.st_mode & S_IFMT == S_IFDIR)
    }

    private static func path(_ file: UnsafeMutablePointer<es_file_t>) -> String { string(file.pointee.path) }

    private static func string(_ token: es_string_token_t) -> String {
        guard token.length > 0, let data = token.data else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: data, count: token.length), as: UTF8.self)
    }
}

let monitor = Monitor()
guard monitor.start() else { exit(1) }
signal(SIGTERM, SIG_IGN)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
termination.setEventHandler {
    monitor.stop()
    exit(0)
}
termination.resume()
dispatchMain()
