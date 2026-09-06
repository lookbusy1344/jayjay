import Foundation
@testable import JayJay
import JayJayCore
import XCTest

@MainActor
final class RepoViewModelRefreshTests: RepoViewModelTestCase {
    func testRenameCompletionWaitsForEditingAndRechecksSelection() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        try await snapshotAnEdit(viewModel, file: "editing.txt")
        let full = try XCTUnwrap(viewModel.selectedChange)
        let provisional = ChangeDetail(info: full.info, diff: full.diff, renamesPending: true)

        viewModel.setBackgroundRefreshSuspended(true)
        viewModel.applySingleSelectedChange(provisional)
        try await waitUntil("rename detection finishes") { viewModel.pendingRenamesCommitId == nil }
        XCTAssertEqual(viewModel.selectedChange?.renamesPending, true)
        viewModel.setBackgroundRefreshSuspended(false)
        XCTAssertEqual(viewModel.selectedChange?.renamesPending, false)

        viewModel.setBackgroundRefreshSuspended(true)
        viewModel.applySingleSelectedChange(provisional)
        try await waitUntil("rename detection finishes again") { viewModel.pendingRenamesCommitId == nil }
        viewModel.select(changeId: "root()")
        viewModel.setBackgroundRefreshSuspended(false)
        XCTAssertEqual(viewModel.selectedChange?.renamesPending, true)
    }

    func testAbandonLinesSupersedesAnOlderRefresh() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        let fileURL = URL(fileURLWithPath: viewModel.repoPath).appending(path: "lines.txt")
        try "remove me\nkeep me\n".write(to: fileURL, atomically: true, encoding: .utf8)
        viewModel.refresh()
        try await waitUntil("the initial refresh finishes") { !viewModel.isRefreshingInFlight }
        let before = try XCTUnwrap(viewModel.selectedChange)
        let hunk = try viewModel.repo.showFile(rev: "@", path: "lines.txt")

        // A snapshot carrying the pre-abandon generation, delivered after the abandon's own refresh completes.
        let staleContext = RepoGraphRefreshContext(
            generation: viewModel.graphRefreshGeneration,
            preferredCommitId: nil,
            preferredRev: nil,
            revset: viewModel.revset,
            isAutoTriggered: true
        )
        let staleSnapshot = snapshot(entries: viewModel.graphEntries, isComplete: true)

        let successSignal = viewModel.successActionSignal
        viewModel.applyDiffSelection(
            rev: before.info.changeId.id,
            destination: .removeFromSource,
            selections: [DiffEditFileSelection(
                path: hunk.path,
                oldPath: hunk.oldPath,
                oldContent: hunk.oldContent,
                newContent: hunk.newContent,
                hunkType: hunk.hunkType,
                lineRanges: [DiffEditRange(startLine: 1, endLine: 1)]
            )],
            message: "",
            ignoreWhitespace: false
        )
        try await waitUntil("the line is abandoned") { viewModel.successActionSignal > successSignal }
        try await waitUntil("the abandon's refresh finishes") { !viewModel.isRefreshingInFlight }
        let after = try XCTUnwrap(viewModel.selectedChange)
        XCTAssertNotEqual(after.info.commitId, before.info.commitId)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "keep me\n")

        viewModel.applyLogGraphEvent(.snapshot(snapshot: staleSnapshot), context: staleContext)

        XCTAssertEqual(viewModel.selectedChange?.info.commitId, after.info.commitId)
        XCTAssertFalse(viewModel.isRefreshingInFlight)
        XCTAssertNil(viewModel.error)
    }

    func testObserverAppliesSnapshotsOnMainActorUsingCoreLayout() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        let entries = try viewModel.repo.logGraph(revset: "all()")
        let coreLayout = JayJayCore.DagLayout(rows: [], logicalColumnCount: 7, widestElisionBandCount: 0)
        let firstSnapshot = LogGraphSnapshot(
            entries: [],
            layout: .init(rows: [], logicalColumnCount: 3, widestElisionBandCount: 0),
            loadedRows: 0,
            isComplete: false
        )
        let finalSnapshot = LogGraphSnapshot(
            entries: entries,
            layout: coreLayout,
            loadedRows: UInt32(entries.count),
            isComplete: true
        )
        let applied = expectation(description: "snapshot applied")
        applied.expectedFulfillmentCount = 2
        let observer = MainActorLogGraphObserver { event in
            MainActor.preconditionIsolated()
            guard case let .snapshot(received) = event else { return }
            viewModel.applyGraphSnapshot(received, preferredCommitId: nil, preferredRev: nil)
            applied.fulfill()
        }

        await Task.detached {
            observer.onEvent(event: .snapshot(snapshot: firstSnapshot))
            observer.onEvent(event: .snapshot(snapshot: finalSnapshot))
        }.value
        await fulfillment(of: [applied], timeout: 1)

        XCTAssertEqual(viewModel.graphEntries, entries)
        XCTAssertEqual(viewModel.dagLayout.logicalColumnCount, 7)
        XCTAssertTrue(viewModel.dagLayout.rows.isEmpty)
    }

    func testObserverDrainsAnEventQueuedImmediatelyBeforeRelease() async {
        let delivered = expectation(description: "queued event delivered")

        do {
            let observer = MainActorLogGraphObserver { event in
                guard case .finished = event else { return }
                delivered.fulfill()
            }
            await Task.detached {
                observer.onEvent(event: .finished)
            }.value
        }

        await fulfillment(of: [delivered], timeout: 1)
    }

    func testFirstSnapshotRestoresSelectionByCommitIdAndLaterSnapshotKeepsIt() throws {
        let viewModel = try XCTUnwrap(viewModel)
        let entries = try viewModel.repo.logGraph(revset: "all()")
        let selected = try XCTUnwrap(entries.last)
        viewModel.selectedChangeId = selected.change.selectionRevision

        viewModel.applyGraphSnapshot(
            snapshot(entries: entries, isComplete: false),
            preferredCommitId: selected.change.commitId.id,
            preferredRev: selected.change.selectionRevision
        )
        XCTAssertEqual(viewModel.selectedChangeId, selected.change.selectionRevision)

        let selectionAfterFirstSnapshot = viewModel.selectedChangeId
        viewModel.applyGraphSnapshot(
            snapshot(entries: entries, isComplete: true),
            preferredCommitId: entries[0].change.commitId.id,
            preferredRev: entries[0].change.selectionRevision
        )
        XCTAssertEqual(viewModel.selectedChangeId, selectionAfterFirstSnapshot)
    }

    func testContinueLoadingKeepsThePublishedPrefixWhileTheSessionResumes() throws {
        let viewModel = try XCTUnwrap(viewModel)
        let entries = [
            GraphEntry(change: mockChangeInfo(changeId: "c-2", commitId: "222"), edges: []),
            GraphEntry(change: mockChangeInfo(changeId: "c-1", commitId: "111"), edges: [])
        ]
        viewModel.applyGraphSnapshot(
            snapshot(entries: entries, isComplete: false),
            preferredCommitId: nil,
            preferredRev: nil
        )
        viewModel.graphPaused = true
        viewModel.graphLoadToken = JayJayGraphLoadToken()

        viewModel.continueLoading()

        XCTAssertEqual(viewModel.graphEntries, entries)
        XCTAssertFalse(viewModel.graphPaused)
        XCTAssertTrue(viewModel.isRefreshingInFlight)
    }

    func testCancelingRefreshTaskLatchesCoreGraphToken() async throws {
        let repo = BlockingGraphRepo()
        let viewModel = RepoViewModel(
            path: "/tmp",
            repo: repo,
            primaryRoot: "/tmp",
            workingCopyIsLarge: false
        )

        viewModel.refresh(snapshotWorkingCopy: false)
        try await waitUntil("the graph session starts") { repo.hasStarted }
        let token = try XCTUnwrap(viewModel.graphLoadToken)

        viewModel.refreshTask?.cancel()
        try await waitUntil("the core token is canceled") { token.isCanceled() }
        repo.finish()
    }

    func testStartingNewRefreshCancelsPreviousCoreGraphToken() async throws {
        let repo = BlockingGraphRepo()
        let viewModel = RepoViewModel(
            path: "/tmp",
            repo: repo,
            primaryRoot: "/tmp",
            workingCopyIsLarge: false
        )

        viewModel.refresh(snapshotWorkingCopy: false)
        try await waitUntil("the first graph session starts") { repo.requestCount == 1 }
        let firstToken = try XCTUnwrap(viewModel.graphLoadToken)

        viewModel.refresh(snapshotWorkingCopy: false)
        XCTAssertTrue(firstToken.isCanceled())

        repo.finish(count: 2)
    }

    func testPausedSessionContinuesWithoutStartingAnotherRequest() async throws {
        let repo = BlockingGraphRepo(events: [.paused])
        let viewModel = RepoViewModel(
            path: "/tmp",
            repo: repo,
            primaryRoot: "/tmp",
            workingCopyIsLarge: false
        )

        viewModel.refresh(snapshotWorkingCopy: false)
        try await waitUntil("the graph session pauses") { viewModel.graphPaused }
        let initialRequest = try XCTUnwrap(repo.requests.first)
        XCTAssertEqual(repo.ancillaryLoadCount, 1)

        viewModel.continueLoading()

        XCTAssertEqual(repo.requestCount, 1)
        XCTAssertEqual(viewModel.graphRowCeiling, initialRequest.rowCeiling * 2)
        XCTAssertEqual(repo.ancillaryLoadCount, 1)
        XCTAssertFalse(viewModel.graphPaused)
        XCTAssertTrue(viewModel.isRefreshingInFlight)
    }

    func testExpiredFirstResultBudgetShowsSlowStateUntilSnapshotArrives() throws {
        let viewModel = try XCTUnwrap(viewModel)
        let generation: UInt64 = 7
        viewModel.graphRefreshGeneration = generation
        let context = RepoGraphRefreshContext(
            generation: generation,
            preferredCommitId: nil,
            preferredRev: nil,
            revset: "all()",
            isAutoTriggered: false
        )

        viewModel.applyLogGraphEvent(
            .progress(
                consumedRows: 0,
                materializedRows: 0,
                elapsedMs: 10000,
                firstResultBudgetExpired: true
            ),
            context: context
        )
        XCTAssertTrue(viewModel.graphLoadSlow)

        viewModel.applyLogGraphEvent(
            .snapshot(snapshot: snapshot(entries: [], isComplete: false)),
            context: context
        )
        XCTAssertFalse(viewModel.graphLoadSlow)
    }

    func testRefreshAppliesGraphEntriesAndTheirLayoutTogether() async throws {
        let viewModel = try XCTUnwrap(viewModel)

        viewModel.refresh()
        for _ in 0 ..< 200 where viewModel.isRefreshingInFlight {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(
            viewModel.dagLayout.rows.map(\.commitId),
            viewModel.graphEntries.map(\.change.commitId.id)
        )
    }

    func testWorkingCopyChangeWaitsForEditingAndDefersAnInFlightResult() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        viewModel.refresh()
        try await waitUntil("the refresh finishes") { !viewModel.isRefreshingInFlight }
        XCTAssertTrue(viewModel.selectedChange?.info.isWorkingCopy == true)

        try "refresh me\n".write(
            to: URL(fileURLWithPath: viewModel.repoPath).appending(path: "late-edit.txt"),
            atomically: true,
            encoding: .utf8
        )
        viewModel.setBackgroundRefreshSuspended(true)
        viewModel.lastInternalMutationAt = Date()
        viewModel.handleWorkingCopyChange()
        XCTAssertFalse(viewModel.isRefreshingInFlight)
        XCTAssertEqual(viewModel.pendingBackgroundRefresh, .reload)

        viewModel.setBackgroundRefreshSuspended(false)
        XCTAssertTrue(viewModel.isRefreshingInFlight)
        viewModel.setBackgroundRefreshSuspended(true)

        try await waitUntil("the refresh finishes") { !viewModel.isRefreshingInFlight }
        XCTAssertEqual(viewModel.pendingBackgroundRefresh, .reload)
        XCTAssertFalse(viewModel.selectedChange?.diff.contains { $0.path == "late-edit.txt" } == true)

        viewModel.setBackgroundRefreshSuspended(false)
        XCTAssertTrue(viewModel.isRefreshingInFlight)
        try await waitUntil("the refresh finishes") { !viewModel.isRefreshingInFlight }
        XCTAssertNil(viewModel.error)
        XCTAssertTrue(viewModel.selectedChange?.diff.contains { $0.path == "late-edit.txt" } == true)
    }

    func testOperationEventIsDroppedOnlyWhileTheRepoIsAtHead() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        try await snapshotAnEdit(viewModel, file: "echo.txt")

        viewModel.handleOperationChange()
        XCTAssertFalse(viewModel.isRefreshingInFlight)
        XCTAssertNil(viewModel.pendingBackgroundRefresh)

        viewModel.isRefreshingInFlight = true
        viewModel.handleOperationChange()
        viewModel.isRefreshingInFlight = false
        viewModel.resumePendingBackgroundRefresh()
        XCTAssertFalse(viewModel.isRefreshingInFlight)
        XCTAssertNil(viewModel.pendingBackgroundRefresh)

        try "from elsewhere\n".write(
            to: URL(fileURLWithPath: viewModel.repoPath).appending(path: "external.txt"),
            atomically: true,
            encoding: .utf8
        )
        try JayJayRepo.open(path: viewModel.repoPath).refreshWorkingCopy()
        viewModel.lastInternalMutationAt = Date()
        viewModel.handleOperationChange()
        XCTAssertTrue(viewModel.isRefreshingInFlight)
        try await waitUntil("the refresh finishes") { !viewModel.isRefreshingInFlight }
        XCTAssertTrue(viewModel.selectedChange?.diff.contains { $0.path == "external.txt" } == true)
    }

    func testFailedReloadRetainsPendingOperationEvenAtHead() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        try await snapshotAnEdit(viewModel, file: "before.txt")

        for suspended in [false, true] {
            let file = "after-\(suspended).txt"
            try "new snapshot\n".write(
                to: URL(fileURLWithPath: viewModel.repoPath).appending(path: file),
                atomically: true,
                encoding: .utf8
            )
            viewModel.isRefreshingInFlight = true
            try viewModel.repo.refreshWorkingCopy()
            XCTAssertTrue(try viewModel.repo.isAtOperationHead())
            XCTAssertFalse(viewModel.selectedChange?.diff.contains { $0.path == file } == true)
            viewModel.handleOperationChange()
            viewModel.lastInternalMutationAt = Date()
            viewModel.setBackgroundRefreshSuspended(suspended)

            viewModel.applyRefreshFailure(TestRefreshError.failed, presence: viewModel.repo.workspacePresence())

            if suspended {
                XCTAssertFalse(viewModel.isRefreshingInFlight)
                XCTAssertEqual(viewModel.pendingBackgroundRefresh, .reload)
                viewModel.setBackgroundRefreshSuspended(false)
            }
            XCTAssertTrue(viewModel.isRefreshingInFlight)
            try await waitUntil("the retry finishes") { !viewModel.isRefreshingInFlight }
            XCTAssertTrue(viewModel.selectedChange?.diff.contains { $0.path == file } == true)
            XCTAssertNotNil(viewModel.error)
            XCTAssertNil(viewModel.pendingBackgroundRefresh)
        }

        viewModel.applyRefreshFailure(TestRefreshError.failed, presence: .exists)
        XCTAssertFalse(viewModel.isRefreshingInFlight)
    }

    func testFailedGraphStillShowsTheNewOperation() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        try runJj(["bookmark", "create", "doomed", "-r", "@"], in: viewModel.repoPath)
        viewModel.refresh()
        try await waitUntil("the initial refresh finishes") { !viewModel.isRefreshingInFlight }
        viewModel.applyFilter("doomed", selecting: "@")
        try await waitUntil("the filtered refresh finishes") { !viewModel.isRefreshingInFlight }
        XCTAssertNil(viewModel.error)

        try runJj(["bookmark", "delete", "doomed"], in: viewModel.repoPath)
        let operationId = try runJj(["op", "log", "-n1", "--no-graph", "-T", "id"], in: viewModel.repoPath)
        viewModel.refresh()
        try await waitUntil("the failed refresh finishes") { !viewModel.isRefreshingInFlight }

        XCTAssertNotNil(viewModel.error)
        XCTAssertEqual(viewModel.recentOperations?.entries.first?.id.id, operationId)
        XCTAssertEqual(viewModel.undoState?.operationId, operationId)
    }

    func testQueuedWorkingCopyAndOperationEventsShareOneRefresh() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        try await snapshotAnEdit(viewModel, file: "before.txt")

        for operationFirst in [false, true] {
            let file = "queued-\(operationFirst).txt"
            try "queued edit\n".write(
                to: URL(fileURLWithPath: viewModel.repoPath).appending(path: file),
                atomically: true,
                encoding: .utf8
            )
            try JayJayRepo.open(path: viewModel.repoPath).refreshWorkingCopy()
            XCTAssertFalse(try viewModel.repo.isAtOperationHead())
            viewModel.isRefreshingInFlight = true
            if operationFirst {
                viewModel.handleOperationChange()
                viewModel.handleWorkingCopyChange()
            } else {
                viewModel.handleWorkingCopyChange()
                viewModel.handleOperationChange()
            }
            viewModel.isRefreshingInFlight = false
            viewModel.resumePendingBackgroundRefresh()

            XCTAssertTrue(viewModel.isRefreshingInFlight)
            XCTAssertNil(viewModel.pendingBackgroundRefresh)
            try await waitUntil("the queued refresh finishes") { !viewModel.isRefreshingInFlight }
            XCTAssertTrue(viewModel.selectedChange?.diff.contains { $0.path == file } == true)
        }
    }

    func testSelectionChangedDuringARefreshSurvivesIt() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        viewModel.refresh()
        viewModel.selectedChangeIds = ["first", "second"]
        viewModel.selectedChangeId = "second"

        try await waitUntil("the refresh finishes") { !viewModel.isRefreshingInFlight }

        XCTAssertFalse(viewModel.graphEntries.isEmpty)
        XCTAssertEqual(viewModel.selectedChangeIds, ["first", "second"])
    }

    func testSelectionMadeAfterTheFirstPaintSurvivesTheSnapshotPass() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        viewModel.refresh(selecting: "@")
        try await waitUntil("the first paint lands") { !viewModel.graphEntries.isEmpty }
        viewModel.selectedChangeIds = ["first", "second"]
        viewModel.selectedChangeId = "second"

        try await waitUntil("the refresh finishes") { !viewModel.isRefreshingInFlight }

        XCTAssertEqual(viewModel.selectedChangeIds, ["first", "second"])
    }

    func testBackgroundRefreshIsSilentAndKeepsACompareUntilAnEndIsRewritten() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        let root = URL(fileURLWithPath: viewModel.repoPath)
        for name in ["first", "second"] {
            try "\(name)\n".write(to: root.appending(path: "\(name).txt"), atomically: true, encoding: .utf8)
            try runJj(["commit", "-m", name], in: viewModel.repoPath)
        }
        viewModel.refresh()
        XCTAssertFalse(viewModel.isRefreshingSilently)
        try await waitUntil("the refresh finishes") { !viewModel.isRefreshingInFlight }
        let first = try XCTUnwrap(viewModel.changes.first { $0.description.hasPrefix("first") })
        let second = try XCTUnwrap(viewModel.changes.first { $0.description.hasPrefix("second") })
        viewModel.compareWith(from: first.selectionRevision, to: second.selectionRevision)
        try await waitUntil("the compare loads") { viewModel.comparison?.fromId == first.commitId.id }
        let comparison = viewModel.comparison
        let workingCopy = viewModel.changes.first { $0.isWorkingCopy }?.commitId.id

        try "edit\n".write(to: root.appending(path: "edit.txt"), atomically: true, encoding: .utf8)
        viewModel.handleWorkingCopyChange()
        XCTAssertTrue(viewModel.isRefreshingInFlight)
        XCTAssertTrue(viewModel.isRefreshingSilently)
        try await waitUntil("the background refresh finishes") { !viewModel.isRefreshingInFlight }
        XCTAssertNotEqual(viewModel.changes.first { $0.isWorkingCopy }?.commitId.id, workingCopy)
        XCTAssertEqual(viewModel.comparison, comparison)

        try runJj(["describe", "-r", second.changeId.id, "-m", "second rewritten"], in: viewModel.repoPath)
        viewModel.handleOperationChange()
        XCTAssertTrue(viewModel.isRefreshingInFlight)
        try await waitUntil("the background refresh finishes") { !viewModel.isRefreshingInFlight }
        XCTAssertNil(viewModel.comparison)
    }

    func testBackgroundRefreshKeepsACompareAgainstAParentOutsideTheGraph() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        try runJj(["new", "root()", "-m", "side"], in: viewModel.repoPath)
        try runJj(["new", "@", "root()+ ~ @", "-m", "merge"], in: viewModel.repoPath)
        viewModel.revsetFilter = RevsetFilterState(revset: "@", previous: nil, recent: [])
        viewModel.refresh()
        try await waitUntil("the refresh finishes") { !viewModel.isRefreshingInFlight }
        let merge = try XCTUnwrap(viewModel.changes.first)
        let parent = try XCTUnwrap(merge.parents.first)
        viewModel.compareWith(from: parent, to: merge.selectionRevision)
        try await waitUntil("the compare loads") { viewModel.selectedChange?.info.commitId.id == merge.commitId.id }
        let comparison = viewModel.comparison

        try runJj(["new", "root()", "--no-edit", "-m", "unrelated"], in: viewModel.repoPath)
        viewModel.handleOperationChange()
        try await waitUntil("the background refresh finishes") { !viewModel.isRefreshingInFlight }
        XCTAssertEqual(viewModel.comparison, comparison)
    }

    func testBackgroundRefreshDropsACompareAgainstABookmark() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        let root = URL(fileURLWithPath: viewModel.repoPath)
        try "first\n".write(to: root.appending(path: "first.txt"), atomically: true, encoding: .utf8)
        try runJj(["commit", "-m", "first"], in: viewModel.repoPath)
        try runJj(["bookmark", "create", "mark", "-r", "@-"], in: viewModel.repoPath)
        viewModel.refresh()
        try await waitUntil("the refresh finishes") { !viewModel.isRefreshingInFlight }
        let first = try XCTUnwrap(viewModel.changes.first { $0.description.hasPrefix("first") })
        viewModel.compareWith(from: "\"mark\"", to: first.selectionRevision)
        try await waitUntil("the compare loads") { viewModel.comparison?.fromId == first.commitId.id }

        try "edit\n".write(to: root.appending(path: "edit.txt"), atomically: true, encoding: .utf8)
        viewModel.handleWorkingCopyChange()
        try await waitUntil("the background refresh finishes") { !viewModel.isRefreshingInFlight }
        XCTAssertNil(viewModel.comparison)
    }

    func testWorkingCopyEventIsNeverTakenForOurSnapshotEcho() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        try await snapshotAnEdit(viewModel, file: "echo.txt")

        viewModel.handleWorkingCopyChange()
        XCTAssertTrue(viewModel.isRefreshingInFlight)
        try await waitUntil("the refresh finishes") { !viewModel.isRefreshingInFlight }
    }

    private func snapshotAnEdit(_ viewModel: RepoViewModel, file: String) async throws {
        try "snapshot me\n".write(
            to: URL(fileURLWithPath: viewModel.repoPath).appending(path: file),
            atomically: true,
            encoding: .utf8
        )
        viewModel.refresh()
        try await waitUntil("the refresh finishes") { !viewModel.isRefreshingInFlight }
        XCTAssertTrue(viewModel.selectedChange?.diff.contains { $0.path == file } == true)
    }

    func testCancelledFailureProbeCannotOverwriteNewerRefreshState() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        let probe = BlockingWorkspacePresenceProbe()
        viewModel.isLoading = true
        viewModel.isRefreshingInFlight = true

        let staleRefresh = viewModel.startRepoTask { [viewModel] in
            let presence = probe.run()
            await viewModel.applyRefreshFailure(TestRefreshError.failed, presence: presence)
        }
        while !probe.hasStarted {
            await Task.yield()
        }

        staleRefresh.cancel()
        viewModel.isLoading = false
        viewModel.isRefreshingInFlight = false
        viewModel.error = "newer refresh"
        probe.finish()
        await staleRefresh.value

        XCTAssertFalse(viewModel.workspaceVanished)
        XCTAssertEqual(viewModel.error, "newer refresh")
    }

    func testFirstLoadWaitFollowsASupersedingRefresh() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        viewModel.refreshTask = Task { @MainActor in viewModel.refresh(selecting: "@") }

        await viewModel.waitForFirstLoad()

        XCTAssertTrue(viewModel.hasFinishedFirstLoad)
        XCTAssertFalse(viewModel.graphEntries.isEmpty)
        XCTAssertFalse(viewModel.workspaces.isEmpty)
    }

    func testFirstLoadWaitEndsWhenShutdownCancelsTheRefresh() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        viewModel.refresh(selecting: "@")
        viewModel.beginShutdown()

        await viewModel.waitForFirstLoad()

        XCTAssertFalse(viewModel.hasFinishedFirstLoad)
    }

    func testBackgroundSnapshotFailureWarnsUntilASnapshotSucceeds() async throws {
        let viewModel = try XCTUnwrap(viewModel)
        viewModel.refresh()
        try await waitUntil("the initial refresh finishes") { !viewModel.isRefreshingInFlight }
        let directory = URL(fileURLWithPath: viewModel.repoPath).appending(path: "unreadable")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o111])
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }

        viewModel.refresh(isAutoTriggered: true)
        try await waitUntil("the background refresh fails") { !viewModel.isRefreshingInFlight }
        XCTAssertNil(viewModel.error)
        XCTAssertNotNil(viewModel.backgroundSnapshotError)
        XCTAssertEqual(viewModel.info, viewModel.backgroundSnapshotError)

        viewModel.refresh()
        try await waitUntil("the manual refresh fails") { !viewModel.isRefreshingInFlight }
        XCTAssertNotNil(viewModel.error)
        XCTAssertNotNil(viewModel.backgroundSnapshotError)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        viewModel.refresh(isAutoTriggered: true)
        try await waitUntil("the background refresh succeeds") { !viewModel.isRefreshingInFlight }
        XCTAssertNil(viewModel.backgroundSnapshotError)
    }

    private func snapshot(entries: [GraphEntry], isComplete: Bool) -> LogGraphSnapshot {
        LogGraphSnapshot(
            entries: entries,
            layout: computeDagLayout(entries: entries, syntheticElidedNodes: true),
            loadedRows: UInt32(entries.count),
            isComplete: isComplete
        )
    }
}

private enum TestRefreshError: Error {
    case failed
}

private final class BlockingWorkspacePresenceProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var started = false

    var hasStarted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return started
    }

    func run() -> WorkspacePresence {
        lock.lock()
        started = true
        lock.unlock()
        release.wait()
        return .gone
    }

    func finish() {
        release.signal()
    }
}

private final class BlockingGraphRepo: JayJayRepo, @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private let events: [LogGraphEvent]?
    private var recordedRequests: [LogGraphRequest] = []
    private var recordedAncillaryLoadCount = 0

    init(events: [LogGraphEvent]? = nil) {
        self.events = events
        super.init(noHandle: .init())
    }

    required init(unsafeFromHandle handle: UInt64) {
        events = nil
        super.init(unsafeFromHandle: handle)
    }

    var hasStarted: Bool {
        requestCount > 0
    }

    var requestCount: Int {
        lock.withLock { recordedRequests.count }
    }

    var requests: [LogGraphRequest] {
        lock.withLock { recordedRequests }
    }

    var ancillaryLoadCount: Int {
        lock.withLock { recordedAncillaryLoadCount }
    }

    override func refreshWorkingCopy() throws {}
    override func hasUnignoredWorkingCopyPaths(paths _: [String]) throws -> Bool {
        false
    }

    override func listBookmarks() throws -> [BookmarkInfo] {
        lock.withLock { recordedAncillaryLoadCount += 1 }
        return []
    }

    override func revsetVocabulary(bookmarks _: [BookmarkInfo]) -> RevsetVocabulary {
        RevsetVocabulary(aliases: [], bookmarks: [], tags: [], workspaces: [])
    }

    override func workspaceList() throws -> [WorkspaceInfo] {
        []
    }

    override func prHostName() -> String? {
        nil
    }

    override func fixUnavailableReason() -> String? {
        nil
    }

    override func bisectState() -> BisectState? {
        nil
    }

    override func diffStats(rev: String) throws -> DiffStats {
        DiffStats(filesChanged: 0, insertions: 0, deletions: 0)
    }

    override func currentOperationDescription() -> String {
        ""
    }

    override func showSummary(rev: String) throws -> ChangeDetail {
        throw TestRefreshError.failed
    }

    override func showSummaryDeferringRenames(rev: String) throws -> ChangeDetail {
        try showSummary(rev: rev)
    }

    override func sshState() -> ConnectionState {
        .connected
    }

    override func isRemote() -> Bool {
        false
    }

    override func repositoryContext() throws -> RepositoryContext {
        let bookmarks = try listBookmarks()
        return try RepositoryContext(
            bookmarks: bookmarks,
            tags: [],
            vocabulary: revsetVocabulary(bookmarks: bookmarks),
            workspaces: workspaceList(),
            trunkName: "main",
            prHostName: prHostName(),
            hasWebRemote: false,
            uploadTitle: nil,
            gerritUpdateTitle: nil,
            fixUnavailableReason: fixUnavailableReason(),
            workingCopyStats: diffStats(rev: "@"),
            operation: currentOperationDescription(),
            undo: UndoState(operationId: "", undoDescription: nil, redoDescription: nil),
            operations: .entries([]),
            bisectState: bisectState()
        )
    }

    override func startLogGraph(
        request: LogGraphRequest,
        token _: JayJayGraphLoadToken,
        observer: LogGraphObserver
    ) {
        lock.withLock { recordedRequests.append(request) }
        if let events {
            events.forEach { observer.onEvent(event: $0) }
            return
        }
        release.wait()
    }

    func finish(count: Int = 1) {
        for _ in 0 ..< count {
            release.signal()
        }
    }
}
