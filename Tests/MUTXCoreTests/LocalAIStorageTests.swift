import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct LocalAIStorageTests {
    @discardableResult
    private func payload(_ fixture: TidyFixture, _ path: String) throws -> URL {
        let url = try fixture.file("home/" + path)
        try Data(repeating: 7, count: 2 << 20).write(to: url)
        return url
    }

    @Test func modelReportsSeparateDownloadsFromChatDataAndCountLinksOnce() async throws {
        let fixture = try TidyFixture()
        let llama = "Library/Caches/llama.cpp"
        let jan = "Library/Application Support/Jan/data/llamacpp/models/org/model"
        let gpt = "Library/Application Support/nomic.ai/GPT4All"
        let hub = ".cache/huggingface/hub/models--org--name"
        try payload(fixture, llama + "/weights.gguf")
        try payload(fixture, jan + "/weights.gguf")
        try payload(fixture, hub + "/blobs/weights")
        let model = try payload(fixture, gpt + "/model.GGUF")
        try FileManager.default.linkItem(at: model, to: fixture.home.appending(path: gpt + "/other.gguf"))
        try payload(fixture, gpt + "/chats.db")
        try payload(fixture, gpt + "/folder.gguf/profile")
        try payload(fixture, "Library/Application Support/Jan/data/threads/private/messages.jsonl")

        let models = try await AreaReportRule.localModels.findings(in: fixture.context())
        let expected = [llama, jan, hub, gpt + "/model.GGUF"].map { fixture.home.appending(path: $0).path }
        #expect(models.compactMap(\.path).sorted() == expected.sorted())
        #expect(models.allSatisfy { $0.action == .trash && $0.bytes >= AreaReportRule.minimum })
        #expect(models.first { $0.owner == "Hugging Face" }?.detail.contains("hf cache ls") == true)
    }

    @Test func agentDataIsOnlyReportedAndAVMInUseStaysPut() async throws {
        let fixture = try TidyFixture()
        let locations = [
            ".cursor/chats": "Cursor CLI",
            ".pi/agent/sessions": "Pi",
            ".openclaw/sandboxes": "OpenClaw",
            "Library/Application Support/Claude/local-agent-mode-sessions": "Claude Cowork",
            "Library/Application Support/Claude/vm_bundles/runtime": "Claude",
            "Library/Application Support/com.apple.container": "Apple container",
            "Library/Application Support/rancher-desktop/lima": "Rancher Desktop",
            ".local/share/containers/podman/machine": "Podman",
        ]
        var expected = [String: String]()
        for (root, owner) in locations {
            try payload(fixture, root + "/private-session/data")
            expected[fixture.home.appending(path: root).path] = owner
        }
        let disk = fixture.home.appending(path: ".local/share/containers/podman/machine/private-session/data")
        let handle = try FileHandle(forWritingTo: disk)
        let capacity: UInt64 = 64 << 20
        try handle.truncate(atOffset: capacity)
        try handle.close()
        let holder = Liveness.Holder(pid: 42, name: "Podman", path: disk.path)
        let rules = [AreaReportRule.virtualMachines, AreaReportRule.agentData]
        var policy = fixture.policy
        policy.automatic = true
        for rule in rules {
            policy.modes[rule.id] = .automatic
            #expect(policy.mode(for: rule) == .review)
        }
        let context = fixture.context(
            liveness: Liveness(holders: [holder], programs: ["Podman"], complete: true), policy: policy)
        let survey = await TidyEngine.survey(context, rules: rules, seconds: 15, saveSnapshot: false)
        #expect(survey.outcomes.allSatisfy { $0.problem == nil })
        #expect(survey.findings.compactMap(\.path).sorted() == expected.keys.sorted())
        // VM disks can go in a reviewed MOAB; agent data is only ever reported.
        #expect(survey.candidates.allSatisfy { $0.rule == AreaReportRule.virtualMachines.id })
        let podman = try #require(survey.findings.first { $0.owner == "Podman" })
        #expect(podman.bytes < Int64(capacity))
        for item in survey.findings {
            let path = try #require(item.path)
            #expect(item.owner == expected[path])
            #expect(!item.title.contains("private-session") && !item.detail.contains("private-session"))
            let vm = item.rule == AreaReportRule.virtualMachines.id
            #expect(item.action == (vm ? .trash : .report) && item.bytes >= AreaReportRule.minimum)
            let rule = try #require(rules.first { $0.id == item.rule })
            if vm && item.owner != "Podman" {
                try await rule.revalidate(item, in: context)
            } else {
                await #expect(throws: Failure.self) { try await rule.revalidate(item, in: context) }
            }
        }
    }

    @Test func reportsSkipLinkedAncestorsLinkedRootsAndProtectedAreas() async throws {
        let fixture = try TidyFixture()
        let outside = try fixture.folder("home/other")
        try payload(fixture, "other/chats/conversation")
        try FileManager.default.createSymbolicLink(
            at: fixture.home.appending(path: ".cursor"), withDestinationURL: outside)
        let openclaw = try fixture.folder("home/.openclaw")
        try FileManager.default.createSymbolicLink(
            at: openclaw.appending(path: "sandboxes"), withDestinationURL: outside)
        try payload(fixture, ".pi/agent/sessions/history")
        _ = try fixture.file("home/.pi/agent/.mutx-keep")
        let protected = try payload(
            fixture, "Library/Application Support/Claude/local-agent-mode-sessions/chat")
        var policy = fixture.policy
        policy.protected = [protected.path]
        let findings = try await AreaReportRule.agentData.findings(in: fixture.context(policy: policy))
        #expect(findings.isEmpty)
    }
}
