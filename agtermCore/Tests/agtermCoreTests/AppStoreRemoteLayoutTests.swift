import Foundation
import Testing
@testable import agtermCore

@MainActor
struct AppStoreRemoteLayoutTests {
    let originA = UUID()
    let originB = UUID()
    let lines = RecordingAttachLines()

    let origin = RemoteBinding.Origin(host: "origin", endpoint: ControlZmxEndpoint(executable: "/a/zmx", socketDirectory: "/tmp/z"),
                                      sessionName: "work")

    private func attached() throws -> (AppStore, Session) {
        let store = makeStore()
        let workspace = store.addWorkspace(name: "work")
        let session = try #require(store.addSession(toWorkspace: workspace.id, cwd: "/tmp", remoteHost: "origin"))
        store.toggleSplit(session.id)
        session.surface = SpySurface()
        session.splitSurface = SpySurface()
        store.bindRemote(RemoteBinding(remoteSessionID: "origin", daemonsByLocalPane: [
            session.paneIdentity: ZmxSupport.daemonName(for: originA),
            try #require(session.splitPaneIdentity): ZmxSupport.daemonName(for: originB),
        ], presentationVersion: 1, origin: origin), forSession: session.id)
        return (store, session)
    }

    private func attachedAlone(headless: Bool = false) throws -> (AppStore, Session) {
        let store = makeStore()
        let workspace = store.addWorkspace(name: "work")
        let session = try #require(store.addSession(toWorkspace: workspace.id, cwd: "/tmp", remoteHost: "origin"))
        session.surface = SpySurface()
        store.bindRemote(RemoteBinding(remoteSessionID: "origin", daemonsByLocalPane: [
            session.paneIdentity: ZmxSupport.daemonName(for: originA),
        ], presentationVersion: 1, origin: origin, originHeadless: headless), forSession: session.id)
        return (store, session)
    }

    private func scratchLayout(_ scratch: UUID?, shown: Bool?) -> PresentationLayout {
        PresentationLayout(panes: [originA], primary: originA, shown: false, scratch: scratch, scratchShown: shown)
    }

    @Test func layoutReordersOnlyExistingReplicasAndKeepsFocusOnItsPane() throws {
        let (store, session) = try attached()
        let primary = session.paneIdentity
        let split = try #require(session.splitPaneIdentity)
        session.splitFocused = false
        session.splitRatio = 0.35
        let layout = PresentationLayout(panes: [originB, originA], primary: originB, axis: "horizontal", shown: false)

        #expect(store.applyRemoteLayout(layout, forSession: session.id, attach: lines).isEmpty)

        #expect(session.paneIdentity == split)
        #expect(session.splitPaneIdentity == primary)
        #expect(session.splitFocused)
        #expect(session.splitRatio == 0.35)
        #expect(session.splitAxis == .topBottom)
        #expect(!session.isSplit)
        #expect(session.hasSplit)
        let removal = PresentationLayout(panes: [originB], primary: originB, shown: false)
        #expect(store.applyRemoteLayout(removal, forSession: session.id, attach: lines) == [primary])
    }

    // regression: only a mounted pane realizes, so a split its origin restarted while hidden could never be shown again
    @Test func aSplitReattachedWhileHiddenShowsWithItsOrigin() throws {
        let (store, session) = try attached()
        func layout(shown: Bool) -> PresentationLayout {
            PresentationLayout(panes: [originA, originB], primary: originA, axis: "vertical", shown: shown)
        }
        session.splitFocused = false
        _ = store.applyRemoteLayout(layout(shown: false), forSession: session.id, attach: lines)
        #expect(!session.isSplit)
        let reattached = SpySurface()
        reattached.isRealized = false
        session.splitSurface = reattached

        _ = store.applyRemoteLayout(layout(shown: true), forSession: session.id, attach: lines)
        #expect(session.isSplit)

        _ = store.applyRemoteLayout(layout(shown: false), forSession: session.id, attach: lines)
        #expect(session.isSplit)
    }

    @Test(arguments: [false, true]) func onlyAMacOriginStartsAListedPaneAgain(headless: Bool) throws {
        let (store, session) = try attachedAlone(headless: headless)
        store.applyRemoteLayout(PresentationLayout(panes: [originA], primary: originA, shown: false), forSession: session.id, attach: lines)

        #expect(session.remotePresentation?.originMayStart(local: session.paneIdentity) == !headless)
    }

    @Test func onlyASplitAskedForHereTakesTheLeadAndTheFocus() throws {
        let alone = PresentationLayout(panes: [originA], primary: originA, shown: false)
        let split = PresentationLayout(panes: [originA, originB], primary: originA, axis: "vertical", shown: true)
        let requests: [(led: Bool, make: (AppStore, UUID) -> Void)] = [
            (true, { $0.expectSplit(forSession: $1) }),
            (true, { $0.expectSplit(forSession: $1); $0.expectSplit(forSession: $1); $0.dropExpectedSplit(forSession: $1) }),
            (false, { _, _ in }),
            (false, { $0.expectSplit(forSession: $1); $0.dropExpectedSplit(forSession: $1) }),
            (false, {
                $0.expectSplit(forSession: $1)
                $0.setRemoteConnection(.failed("gone"), forSession: $1)
                $0.setRemoteConnection(.connected, forSession: $1)
            }),
        ]
        for request in requests {
            let (store, session) = try attachedAlone()
            store.setRemoteConnection(.connected, forSession: session.id)
            store.applyRemoteLayout(alone, forSession: session.id, attach: lines)
            request.make(store, session.id)

            store.applyRemoteLayout(split, forSession: session.id, attach: lines)

            #expect(lines.paneClaims.last == request.led)
            #expect(session.splitFocused == request.led)
            #expect(session.remotePresentation?.splitRequested == false)
        }
    }

    @Test(arguments: [false, true]) func aPaneClosedHereComesBackOnlyForARequestTheOriginCarriedOut(primary: Bool) throws {
        let (store, session) = try attached()
        store.setRemoteConnection(.connected, forSession: session.id)
        let layout = PresentationLayout(panes: [originA, originB], primary: originA, axis: "vertical", shown: true)
        store.applyRemoteLayout(layout, forSession: session.id, attach: lines)
        let closed = primary ? originA : originB
        if primary { _ = store.closePrimaryPane(session.id) } else { store.closeSplit(session.id) }
        let kept = session.paneIdentity

        store.expectSplit(forSession: session.id)
        store.applyRemoteLayout(layout, forSession: session.id, attach: lines)
        store.dropExpectedSplit(forSession: session.id)
        store.applyRemoteLayout(layout, forSession: session.id, attach: lines)
        #expect(!session.hasSplit, "a refused request brought it back")

        var hidden = layout
        hidden.shown = false
        store.expectSplit(forSession: session.id)
        store.applyRemoteLayout(hidden, forSession: session.id, attach: lines)
        #expect(store.grantExpectedSplit(forSession: session.id) == nil)
        store.applyRemoteLayout(layout, forSession: session.id, attach: lines, now: Date().addingTimeInterval(60))
        #expect(!session.hasSplit, "an old request brought it back")
        store.applyRemoteStatus(PresentationStatus(status: .blocked, blink: false, color: nil, shape: nil, pane: .identity(closed), changedAt: nil),
                                forSession: session.id)
        #expect(session.remotePresentation?.statusOwnerUnknown == true)

        store.expectSplit(forSession: session.id)
        let again = try #require(store.grantExpectedSplit(forSession: session.id))
        store.applyRemoteLayout(again, forSession: session.id, attach: lines)

        let returned = try #require(primary ? session.paneIdentity : session.splitPaneIdentity)
        #expect(session.isSplit)
        #expect((primary ? session.splitPaneIdentity : session.paneIdentity) == kept)
        #expect(session.splitFocused == !primary)
        #expect(lines.panes.map(\.daemon) == [ZmxSupport.daemonName(for: closed)])
        #expect(lines.paneClaims == [true])
        let binding = try #require(session.remotePresentation?.binding)
        #expect(binding.localPane(forRemote: closed) == returned)
        #expect(binding.daemonsByPane.count == 2)
        #expect(session.remotePresentation?.statusOwnerUnknown == false)
        #expect(session.agentIndicator.statusPane == (primary ? .left : .right))
    }

    @Test func aClosedReplicaIsNeverRecreated() throws {
        let (store, session) = try attached()
        store.closeSplit(session.id)
        let layout = PresentationLayout(panes: [originA, originB], primary: originA, axis: "horizontal", shown: true)

        #expect(store.applyRemoteLayout(layout, forSession: session.id, attach: lines).isEmpty)

        #expect(!session.hasSplit)
        #expect(session.splitPaneIdentity == nil)
        #expect(session.splitSurface == nil)
    }

    @Test(arguments: [false, true])
    func aLocalSplitIsNeitherReorderedNorHidden(pending: Bool) throws {
        let (store, session) = try attached()
        store.closeSplit(session.id)
        store.toggleSplit(session.id)
        if !pending { session.splitSurface = SpySurface() }
        let local = session.splitPaneIdentity
        let primary = session.paneIdentity
        let layout = PresentationLayout(panes: [originB, originA], primary: originB, axis: "horizontal", shown: false)

        #expect(store.applyRemoteLayout(layout, forSession: session.id, attach: lines).isEmpty)

        #expect(session.splitPaneIdentity == local)
        #expect(session.paneIdentity == primary)
        #expect(session.isSplit)
        #expect(session.splitAxis == .leftRight)
        let removed = PresentationLayout(panes: [originB], primary: originB, shown: false)
        _ = store.applyRemoteLayout(removed, forSession: session.id, attach: lines)
        #expect(store.canCloseRemovedRemotePane(primary, forSession: session.id) == !pending)
        #expect(!store.canCloseRemovedRemotePane(try #require(local), forSession: session.id))
    }

    // regression: two rows of one origin session shared the origin's scratch UUID as their lead and reconnect key
    @Test func twoRowsOfOneOriginSessionKeyTheirScratchesApart() throws {
        let store = makeStore()
        let workspace = store.addWorkspace(name: "work")
        let rows = try (0..<2).map { _ in
            let row = try #require(store.addSession(toWorkspace: workspace.id, cwd: "/tmp", remoteHost: "origin"))
            row.surface = SpySurface()
            store.bindRemote(RemoteBinding(remoteSessionID: "origin", daemonsByLocalPane: [
                row.paneIdentity: ZmxSupport.daemonName(for: originA),
            ], presentationVersion: 1, origin: origin), forSession: row.id)
            return row
        }
        let scratch = UUID()

        for row in rows { _ = store.applyRemoteLayout(scratchLayout(scratch, shown: true), forSession: row.id, attach: lines) }

        let clients = rows.compactMap(\.scratchClientIdentity)
        #expect(clients.count == 2)
        #expect(Set(clients).count == 2)
        #expect(!clients.contains(scratch))
        #expect(rows.map(\.originScratch) == [scratch, scratch])
        #expect(rows.map { $0.paneIdentity(for: StatusPane.scratch) } == clients)
        #expect(rows.map { $0.paneToken(for: .scratch) } == clients.map(\.uuidString))
        #expect(zip(rows, clients).allSatisfy { $0.paneRole(forToken: $1.uuidString) == .scratch })
        #expect(lines.scratchLocals == clients)
        #expect(lines.scratches == [ZmxSupport.daemonName(for: scratch), ZmxSupport.daemonName(for: scratch)])
    }

    @Test func anOlderOriginLeavesTheScratchOfThisMac() throws {
        let (store, session) = try attachedAlone()
        session.scratchSurface = SpySurface()
        store.toggleScratch(session.id)

        _ = store.applyRemoteLayout(scratchLayout(nil, shown: nil), forSession: session.id, attach: lines)

        #expect(session.scratchSurface != nil)
        #expect(session.scratchActive)
        #expect(!session.scratchFollowsOrigin)
        #expect(session.originScratch == nil)
        #expect(session.remoteHost(for: .scratch) == nil)
    }
}
