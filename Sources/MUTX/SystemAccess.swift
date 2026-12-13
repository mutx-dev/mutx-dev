import AppKit
import MUTXCore
import MUTXSystem
import Observation
import ServiceManagement
import SwiftUI
import SystemExtensions

/// MUTX's optional privileged parts: the root helper, in every build, and the Endpoint Security extension, only in
/// builds made with an Endpoint Security provisioning profile. Both stay off until the person turns them on.
@Observable @MainActor
final class SystemAccess {
    enum Endpoint: Equatable {
        /// This build doesn't contain the extension.
        case unavailable
        case off, waiting, on
        case failed(String)
    }

    private(set) var helper = SMAppService.Status.notRegistered
    private(set) var endpoint = Endpoint.off
    /// What the extension saw in the last day, such as "Claude Code wrote 38 GB in /private/tmp".
    private(set) var growth: [EndpointGrowth] = []
    var problem: String?

    private static let endpointKey = "endpointSecurity"
    private var request: ExtensionRequest?

    nonisolated static var app: String { Bundle.main.bundleIdentifier ?? SystemNames.debugApp }
    nonisolated static var endpointIdentifier: String { SystemNames.endpoint(of: app) }

    /// True only in builds made with ES_PROFILE, which embed the extension.
    nonisolated static var hasEndpoint: Bool {
        let path = "Contents/Library/SystemExtensions/\(endpointIdentifier).systemextension"
        return FileManager.default.fileExists(atPath: Bundle.main.bundleURL.appending(path: path).path)
    }

    func refresh() async {
        // A status read is a synchronous XPC call; keep it off the main actor.
        helper = await Task.detached(priority: .utility) { SystemHelperClient.service.status }.value
        if !Self.hasEndpoint {
            endpoint = .unavailable
        } else if case .failed = endpoint {
        } else if endpoint != .waiting {
            endpoint = UserDefaults.standard.bool(forKey: Self.endpointKey) ? .on : .off
        }
        if endpoint == .on {
            let uid = getuid()
            let since = Date().addingTimeInterval(-86400)
            growth = await Task.detached(priority: .utility) {
                EndpointGrowth.summarize(
                    EndpointSpool.live.records(of: uid, since: since), home: NSHomeDirectory(),
                    temporary: StorageLocation.physical(URL(filePath: NSTemporaryDirectory())).path)
            }.value
        }
    }

    func setHelper(_ enabled: Bool) async {
        problem = nil
        let service = SystemHelperClient.service
        do {
            if enabled {
                if service.status != .enabled && service.status != .requiresApproval { try service.register() }
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            } else if service.status != .notRegistered {
                // Held items whose grace ran out go now; the rest wait in the holding folder until it's back on.
                let grace = TidyPolicy.load().graceHours
                _ = await TidyJournal.shared.purge(graceHours: grace, now: Date(), heldOnly: true)
                try await service.unregister()
            }
        } catch {
            problem = "System areas: \(error.localizedDescription)"
        }
        await refresh()
    }

    /// Installs or removes the extension. macOS asks the person to allow it in Privacy & Security.
    func setEndpoint(_ enabled: Bool) {
        guard Self.hasEndpoint else { return }
        problem = nil
        endpoint = .waiting
        let request =
            enabled
            ? OSSystemExtensionRequest.activationRequest(
                forExtensionWithIdentifier: Self.endpointIdentifier, queue: .main)
            : OSSystemExtensionRequest.deactivationRequest(
                forExtensionWithIdentifier: Self.endpointIdentifier, queue: .main)
        let delegate = ExtensionRequest { [weak self] result in
            Task { @MainActor in self?.finish(enabled, result) }
        }
        request.delegate = delegate
        self.request = delegate
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    private func finish(_ enabled: Bool, _ result: Result<Bool, any Error>) {
        switch result {
        case .success(let waiting):
            UserDefaults.standard.set(enabled, forKey: Self.endpointKey)
            endpoint = waiting ? .waiting : enabled ? .on : .off
            if waiting { SystemAccess.openPrivacySettings() }
        case .failure(let error):
            endpoint = .failed(error.localizedDescription)
            problem = "Endpoint Security: \(error.localizedDescription)"
        }
        if case .success(true) = result { return }
        request = nil
    }

    static func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Reports an extension request's outcome: `true` while macOS waits for the person's approval.
private final class ExtensionRequest: NSObject, OSSystemExtensionRequestDelegate, @unchecked Sendable {
    let report: @Sendable (Result<Bool, any Error>) -> Void

    init(_ report: @escaping @Sendable (Result<Bool, any Error>) -> Void) { self.report = report }

    func request(
        _ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction { .replace }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) { report(.success(true)) }

    func request(
        _ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result
    ) {
        report(.success(false))
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: any Error) {
        report(.failure(error))
    }
}

/// Settings and onboarding rows for the privileged parts.
struct SystemAccessRows: View {
    @State private var access = SystemAccess()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PermissionRow(
                icon: "internaldrive", title: "Measure and tidy system areas",
                detail:
                    "A small helper measures system caches, logs and simulator files, and moves old installers, Xcode copies and caches you approve into a holding folder you can undo.",
                without: "Without it, system folders stay unmeasured and untouched.",
                state: state(access.helper) { await access.setHelper($0) }
            ) { SMAppService.openSystemSettingsLoginItems() }
            if access.endpoint != .unavailable {
                PermissionRow(
                    icon: "waveform.path.ecg", title: "See which agent writes what",
                    detail: access.growth.first.map { $0.sentence + " in the last day." }
                        ?? "Endpoint Security shows how much each agent wrote, and where, as it happens.",
                    without: "Without it, MUTX sees only folder sizes.",
                    state: endpointState
                ) { SystemAccess.openPrivacySettings() }
            }
            if let problem = access.problem {
                Text(problem).font(.callout).foregroundStyle(Ink.negative)
            }
        }
        .task {
            while !Task.isCancelled {
                await access.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private var endpointState: PermissionRow.State {
        switch access.endpoint {
        case .unavailable: .unavailable("Not in this build")
        case .waiting: .action("Allow in System Settings")
        case .failed: .toggle(Binding(get: { false }, set: { access.setEndpoint($0) }))
        case .on, .off:
            .toggle(Binding(get: { access.endpoint == .on }, set: { access.setEndpoint($0) }))
        }
    }

    private func state(_ status: SMAppService.Status, set: @escaping (Bool) async -> Void)
        -> PermissionRow.State
    {
        switch status {
        case .requiresApproval: .action("Approve in Login Items")
        case .notFound: .unavailable("Not in this build")
        default: .toggle(Binding(get: { status == .enabled }, set: { on in Task { await set(on) } }))
        }
    }
}
