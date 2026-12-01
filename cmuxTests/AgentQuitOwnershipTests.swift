import CmuxFoundation
import CmuxSidebar
import Darwin
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

@Suite struct AgentQuitOwnershipTests {
    @Test func processGenerationAndAppAncestryAreBothRequired() {
        let owner = AgentPIDProcessIdentity(pid: 20, startSeconds: 1, startMicroseconds: 2)
        let shell = AgentPIDProcessIdentity(pid: 19, startSeconds: 1, startMicroseconds: 1)
        let owned = AgentQuitProcessOwnership(appPID: 18) { pid in
            if pid == owner.pid { return (owner, shell.pid) }
            if pid == shell.pid { return (shell, 18) }
            return nil
        }
        #expect(owned.isOwned(owner))
        #expect(!owned.isOwned(AgentPIDProcessIdentity(pid: owner.pid, startSeconds: 2, startMicroseconds: 0)))
        let foreign = AgentQuitProcessOwnership(appPID: 18) { pid in pid == owner.pid ? (owner, 1) : nil }
        #expect(!foreign.isOwned(owner))
        #expect(!AgentQuitProcessOwnership(appPID: 18, snapshot: { _ in nil }).isOwned(owner))
    }

    @MainActor
    @Test func localTerminalDefersQuitWithoutAnyCachedAgentEvidence() {
        let previousApp = AppDelegate.shared
        let app = AppDelegate()
        defer { AppDelegate.shared = previousApp }
        let manager = TabManager(autoWelcomeIfNeeded: false)
        defer { manager.finalizeAllWorkspacesForWindowClose() }
        app.tabManager = manager
        #expect(app.hasLocalTerminalSurfacesForQuit)
        #expect(app.quitAgentTerminationScopes(index: .empty).isEmpty)
        #expect(app.quitAgentTerminationScopes(index: .unavailable).isEmpty)
    }

    @MainActor
    @Test func backgroundConversationSurvivesHigherPriorityStatusAndDockTransfer() throws {
        let previousApp = AppDelegate.shared
        let app = AppDelegate()
        defer { AppDelegate.shared = previousApp }
        let manager = TabManager(autoWelcomeIfNeeded: false)
        defer { manager.finalizeAllWorkspacesForWindowClose() }
        app.tabManager = manager
        let workspace = manager.addWorkspace(select: false, autoWelcomeIfNeeded: false)
        let first = try #require(workspace.focusedPanelId)
        let panel = try #require(workspace.newTerminalSplit(from: first, orientation: .horizontal, focus: false))
        workspace.applyProgramStatus(.init(state: .working, app: "cargo"), panelId: first)
        workspace.applyProgramStatus(.init(state: .blocked, app: "omp"), panelId: panel.id)
        workspace.setAgentLifecycle(key: "omp", panelId: panel.id, lifecycle: .running)
        #expect(!app.hasWorkingConversationsForQuit(), "Native blocked supersedes its stale hook; a build is not a conversation")

        workspace.applyProgramStatus(.init(state: .working, id: "child"), panelId: panel.id)
        #expect(app.hasWorkingConversationsForQuit(), "Working child inherits OMP identity despite its blocked parent")
        let dock = try #require(workspace.dockSplit)
        let pane = try #require(dock.bonsplitController.allPaneIds.first)
        let transfer = try #require(workspace.detachSurface(panelId: panel.id))
        _ = try #require(dock.attachDetachedSurface(transfer, inPane: pane, focus: false))
        #expect(app.hasWorkingConversationsForQuit())
        dock.applyProgramStatus(.init(state: .done, id: "child"), panelId: panel.id)
        #expect(!app.hasWorkingConversationsForQuit(), "Use the dock's current report, not the entry-time snapshot")

        workspace.setAgentLifecycle(key: "codex", panelId: first, lifecycle: .backgroundWorkPending)
        #expect(app.hasWorkingConversationsForQuit())
        workspace.setAgentLifecycle(key: "codex", panelId: first, lifecycle: .needsInput)
        #expect(!app.hasWorkingConversationsForQuit())
    }
}
