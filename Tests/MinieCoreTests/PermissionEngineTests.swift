import Foundation
import Testing
@testable import MinieCore

@Suite struct PermissionEngineTests {
    let engine = PermissionEngine()

    func request(_ effects: ToolEffects, tool: String = "tool", arguments: String = "{}") -> PermissionRequest {
        PermissionRequest(sessionID: SessionID(), taskID: TaskID(), toolName: tool, effects: effects, normalizedArguments: arguments, summary: "s", allowedLifetimes: GrantLifetime.allCases)
    }

    @Test func workspaceReadsAreAllowedAndOutsideReadsAsk() {
        let policy = SessionPolicy(workspaceRoots: ["/work/project"])
        let inside = request(ToolEffects(effects: .localRead, paths: ["/work/project/src/a.swift"]))
        let outside = request(ToolEffects(effects: .localRead, paths: ["/work/projectile/a.swift"]))
        #expect(engine.evaluate(inside, policy: policy, grants: []) == .allow(grant: nil))
        #expect(engine.evaluate(outside, policy: policy, grants: []) == .ask)
    }

    @Test func offlineForbidsNetworkAndPrivilegedEvenWithGrant() {
        let policy = SessionPolicy(offline: true)
        let fetch = request(ToolEffects(effects: .externalRetrieval, hosts: ["example.com"]))
        let grant = PermissionGrant(toolName: "*", effects: [.externalRetrieval, .privilegedExecution], hostScopes: ["*"], lifetime: .session)
        guard case .deny = engine.evaluate(fetch, policy: policy, grants: [grant]) else { Issue.record("expected deny"); return }
        guard case .deny = engine.evaluate(request(.unknown()), policy: policy, grants: [grant]) else { Issue.record("expected deny"); return }
    }

    @Test func readOnlyForbidsMutationAndShell() {
        let policy = SessionPolicy(readOnly: true)
        let grant = PermissionGrant(toolName: "*", effects: [.localMutation, .privilegedExecution], pathScopes: ["/"], lifetime: .session)
        let write = request(ToolEffects(effects: .localMutation, paths: ["/tmp/x"]))
        guard case .deny = engine.evaluate(write, policy: policy, grants: [grant]) else { Issue.record("expected deny"); return }
        guard case .deny = engine.evaluate(request(ToolEffects(effects: .privilegedExecution)), policy: policy, grants: [grant]) else {
            Issue.record("expected deny"); return
        }
    }

    @Test func searchOnlyAllowsProviderAndDeniesOtherHosts() {
        let policy = SessionPolicy(network: .searchOnly, searchProviderHost: "api.search.test")
        let search = request(ToolEffects(effects: .externalRetrieval, hosts: ["api.search.test"]))
        let page = request(ToolEffects(effects: .externalRetrieval, hosts: ["example.com"]))
        #expect(engine.evaluate(search, policy: policy, grants: []) == .allow(grant: nil))
        guard case .deny = engine.evaluate(page, policy: policy, grants: []) else { Issue.record("expected deny"); return }
    }

    @Test func approvedDomainsDenyOutsiders() {
        let policy = SessionPolicy(network: .approvedDomainsOnly(["*.apple.com"]))
        #expect(engine.evaluate(request(ToolEffects(effects: .externalRetrieval, hosts: ["developer.apple.com"])), policy: policy, grants: []) == .allow(grant: nil))
        guard case .deny = engine.evaluate(request(ToolEffects(effects: .externalRetrieval, hosts: ["apple.com.evil.test"])), policy: policy, grants: []) else {
            Issue.record("expected deny"); return
        }
    }

    @Test func askByDefaultForNetwork() {
        let policy = SessionPolicy(network: .askBeforeAccess)
        #expect(engine.evaluate(request(ToolEffects(effects: .externalRetrieval, hosts: ["example.com"])), policy: policy, grants: []) == .ask)
    }

    @Test func grantsBindToolEffectsScopeAndArguments() {
        let policy = SessionPolicy()
        let write = request(ToolEffects(effects: .localMutation, paths: ["/repo/a.txt"]), tool: "files.write", arguments: "A")
        let narrow = PermissionGrant.covering(write, lifetime: .session)
        #expect(engine.evaluate(write, policy: policy, grants: [narrow]) == .allow(grant: narrow.id))

        let otherArguments = request(ToolEffects(effects: .localMutation, paths: ["/repo/a.txt"]), tool: "files.write", arguments: "B")
        #expect(engine.evaluate(otherArguments, policy: policy, grants: [narrow]) == .ask)

        let broader = request(ToolEffects(effects: [.localMutation, .destructive], paths: ["/repo/a.txt"]), tool: "files.write", arguments: "A")
        #expect(engine.evaluate(broader, policy: policy, grants: [narrow]) == .ask)

        let otherTool = request(ToolEffects(effects: .localMutation, paths: ["/repo/a.txt"]), tool: "shell", arguments: "A")
        #expect(engine.evaluate(otherTool, policy: policy, grants: [narrow]) == .ask)
    }

    @Test func pathScopeIsComponentWise() {
        #expect(PathScope.contains("/a/b", "/a/b/c"))
        #expect(PathScope.contains("/a/b", "/a/b"))
        #expect(!PathScope.contains("/a/b", "/a/bc"))
        #expect(!PathScope.contains("/a/b", "/a/b/../../etc"))
    }

    @Test func platformDenialComesFirst() {
        let grant = PermissionGrant(toolName: "*", effects: .localRead, pathScopes: ["/"], lifetime: .session)
        let read = request(ToolEffects(effects: .localRead, paths: ["/x"]))
        guard case .deny(let failure) = engine.evaluate(read, policy: SessionPolicy(), grants: [grant], platformDenial: "TCC") else {
            Issue.record("expected deny"); return
        }
        #expect(failure.code == .permissionDenied)
    }

    @Test func sessionReadGrantsCoverTheFolderButNotWrites() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "minie-scope-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let policy = SessionPolicy()
        let read = request(ToolEffects(effects: .localRead, paths: [folder + "/a.txt"]), tool: "files.read", arguments: "a")
        let grant = PermissionGrant.covering(read, lifetime: .session)
        #expect(grant.pathScopes == [CanonicalPath.standardized(folder)])
        let sibling = request(ToolEffects(effects: .localRead, paths: [folder + "/b.txt"]), tool: "files.search", arguments: "b")
        #expect(engine.evaluate(sibling, policy: policy, grants: [grant]) == .allow(grant: grant.id))
        let elsewhere = request(ToolEffects(effects: .localRead, paths: ["/etc/hosts"]), tool: "files.read", arguments: "c")
        #expect(engine.evaluate(elsewhere, policy: policy, grants: [grant]) == .ask)
        let write = request(ToolEffects(effects: .localMutation, paths: [folder + "/a.txt"]), tool: "text.replace", arguments: "d")
        #expect(engine.evaluate(write, policy: policy, grants: [grant]) == .ask)
        // "Once" stays exact.
        #expect(PermissionGrant.covering(read, lifetime: .once).exactArguments == "a")
    }
}
