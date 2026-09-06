import Foundation
import JayJayCore

private struct RepoRebaseResult {
    let preferredRev: String
    let moved: Bool
    let hadConflicts: Bool
    let operationId: String?
}

extension RepoViewModel {
    func rebase(request: DAGRebaseRequest) {
        // The confirmation can stay open across a refresh; never rebase commits it did not show.
        let shown = Set(graphEntries.map(\.change.commitId.id))
        guard ([request.sourceCommitId, request.destCommitId] + request.selectionCommitIds).allSatisfy(shown.contains) else {
            error = Localized.Repo.rebaseCancelledTheChangesMovedWhile
            return
        }
        rebase(request.command)
    }

    func rebase(_ command: RepoRebaseCommand) {
        cancelGraphLoadForMutation()
        lastInternalMutationAt = Date()
        isRefreshingInFlight = true
        error = nil

        runRepoTask { repo in
            try Self.performRebase(repo: repo, command: command)
        } onSuccess: { viewModel, result in
            viewModel.successActionSignal += 1
            viewModel.refresh(selecting: result.preferredRev, snapshotWorkingCopy: false)
            viewModel.actionNotice = RepoActionNotice(
                message: command.feedbackMessage(moved: result.moved, hadConflicts: result.hadConflicts),
                undoOperationId: result.moved ? result.operationId : nil
            )
        } onFailure: { viewModel, error in
            viewModel.isLoading = false
            viewModel.isRefreshingInFlight = false
            viewModel.resumePendingBackgroundRefresh(afterFailure: true)
            viewModel.present(error: error)
        }
    }

    private static func performRebase(repo: JayJayRepo, command: RepoRebaseCommand) throws -> RepoRebaseResult {
        let tracked = try trackingOperation(repo: repo) { repo -> (preferredRev: String, rebasedRevset: String) in
            if command.selectionRevs.isEmpty {
                let rebased = try repo.rebase(rev: command.sourceRev, dest: command.destRev, mode: command.mode)
                return (rebased, command.mode == .branch ? "(\(command.destRev))..\(rebased)" : rebased)
            }
            let source = try repo.showSummary(rev: command.sourceRev).info
            let rebasedChangeIds = try command.selectionRevs.map { try repo.showSummary(rev: $0).info.changeId.id }
            try repo.rebaseMany(revs: command.selectionRevs, dest: command.destRev)
            return (source.changeId.id, rebasedChangeIds.joined(separator: " | "))
        }
        let (preferredRev, rebasedRevset) = tracked.result
        // A rebase of changes already in place records no operation.
        let moved = tracked.operationId != nil
        try repo.refreshWorkingCopy()
        let hadConflicts = try moved && repo.log(revset: rebasedRevset).contains(where: \.hasConflict)
        return RepoRebaseResult(
            preferredRev: preferredRev,
            moved: moved,
            hadConflicts: hadConflicts,
            operationId: tracked.operationId
        )
    }
}
