import Darwin
import Foundation
import MUTXSystem

// MUTX's optional root helper, started by launchd on demand once the user approves it in Login Items. It answers
// only MUTX's own code signature, and every request is decided by `SystemHelperService` from what it finds on disk.
// It exits a minute after its last connection closes; launchd starts it again for the next one.

final class Listener: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var connections = 0
    private var generation = 0

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // The kernel checks the client's signature on every message, not only now, so a process can't swap code in.
        connection.setCodeSigningRequirement(SystemNames.clientRequirement())
        let uid = connection.effectiveUserIdentifier
        connection.exportedInterface = NSXPCInterface(with: SystemHelperXPC.self)
        connection.exportedObject = SystemHelperService(client: uid, administrator: Self.administrator(uid))
        connection.invalidationHandler = { [self] in closed() }
        lock.withLock {
            connections += 1
            generation += 1
        }
        connection.resume()
        return true
    }

    func idle() {
        let current = lock.withLock { generation }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { [self] in
            if lock.withLock({ connections == 0 && generation == current }) { exit(0) }
        }
    }

    private func closed() {
        lock.withLock { connections -= 1 }
        idle()
    }

    /// True when `uid` is in the admin group, the same people who could approve the helper.
    static func administrator(_ uid: uid_t) -> Bool {
        guard uid != 0 else { return true }
        guard let user = getpwuid(uid) else { return false }
        var groups = [Int32](repeating: 0, count: 256)
        var count = Int32(groups.count)
        _ = getgrouplist(user.pointee.pw_name, Int32(bitPattern: user.pointee.pw_gid), &groups, &count)
        if groups.prefix(Int(max(0, min(count, Int32(groups.count))))).contains(80) { return true }
        // getgrouplist can stop early on macOS; the group's own member list covers the rest.
        guard let admin = getgrgid(80), var member = admin.pointee.gr_mem else { return false }
        while let name = member.pointee {
            if strcmp(name, user.pointee.pw_name) == 0 { return true }
            member += 1
        }
        return false
    }
}

let delegate = Listener()
// Versions before 3.4 moved approved items into a holding folder. Nothing puts them back any more.
SystemRemoval.clearHoldingFolder(SystemRoots())
let listener = NSXPCListener(machServiceName: SystemNames.helper(of: SystemNames.app))
listener.delegate = delegate
listener.resume()
delegate.idle()
dispatchMain()
