import CoreServices
import Foundation
import MUTXCore

/// Coalesce the events, then let Git decide whether the snapshot actually changed.
final class Watch {
    private final class Handler {
        let callback: @Sendable ([String]) -> Void
        init(_ callback: @escaping @Sendable ([String]) -> Void) { self.callback = callback }
    }

    private let stream: FSEventStreamRef

    init?(files: WatchedFiles, changed: @escaping @Sendable () -> Void) {
        let handler = Handler { paths in
            Task {
                if await files.affectsPreview(paths) { changed() }
            }
        }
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
        let paths = files.paths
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
                                kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged)
                            != 0
                    }) {
                        handler.callback([])
                    } else {
                        let paths = Unmanaged<NSArray>.fromOpaque(eventPaths).takeUnretainedValue()
                        handler.callback(paths as? [String] ?? [])
                    }
                },
                &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.7,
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
