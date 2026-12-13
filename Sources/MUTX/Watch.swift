import CoreServices
import Foundation
import MUTXCore

/// Coalesce the events, then let Git decide whether the snapshot actually changed.
final class Watch {
    private final class Handler {
        let callback: @Sendable ([String], [String]) -> Void
        init(_ callback: @escaping @Sendable ([String], [String]) -> Void) { self.callback = callback }
    }

    private let stream: FSEventStreamRef

    convenience init?(
        files: WatchedFiles, since: FSEventStreamEventId = now, changed: @escaping @Sendable () -> Void
    ) {
        self.init(paths: files.paths, since: since) { paths, _ in
            Task {
                if await files.affectsPreview(paths) { changed() }
            }
        }
    }

    /// Events from this moment on.
    static let now = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)

    /// The marker to pass as `since` later to hear, all at once, what changed while nothing was watching.
    static var mark: FSEventStreamEventId { FSEventsGetCurrentEventId() }

    init?(
        paths: [String], since: FSEventStreamEventId = now,
        onEvents: @escaping @Sendable ([String], [String]) -> Void
    ) {
        guard !paths.isEmpty else { return nil }
        let handler = Handler(onEvents)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(handler).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                return UnsafeRawPointer(Unmanaged<Handler>.fromOpaque(info).retain().toOpaque())
            },
            release: { info in
                if let info { Unmanaged<Handler>.fromOpaque(info).release() }
            },
            copyDescription: nil
        )
        let flags =
            kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagIgnoreSelf
            | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
        let stream = withExtendedLifetime(handler) {
            FSEventStreamCreate(
                nil,
                { _, info, count, eventPaths, eventFlags, _ in
                    guard let info else { return }
                    let handler = Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue()
                    if (0..<count).contains(where: {
                        eventFlags[$0]
                            & UInt32(
                                kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged
                                    | kFSEventStreamEventFlagEventIdsWrapped)
                            != 0
                    }) {
                        handler.callback([], [])
                    } else {
                        let paths = Unmanaged<NSArray>.fromOpaque(eventPaths).takeUnretainedValue()
                        let names = paths as? [String] ?? []
                        let renamed = UInt32(
                            kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemRenamed)
                        let moves = names.indices.compactMap { i in
                            eventFlags[i] & renamed == renamed ? names[i] : nil
                        }
                        handler.callback(names, moves)
                    }
                },
                &context, paths as CFArray, since, 0.7,
                FSEventStreamCreateFlags(flags)
            )
        }
        guard let stream else { return nil }
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
