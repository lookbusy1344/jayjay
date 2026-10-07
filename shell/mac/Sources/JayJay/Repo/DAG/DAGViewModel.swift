import JayJayCore
import SwiftUI

struct DAGViewModel {
    let entries: [GraphEntry]
    let selectedId: String?
    let selectedIds: [String]
    let compareFromId: String?
    let rebaseDrag: DAGRebaseDragState?
    let bookmarkDrag: BookmarkDragState?
    var moveDrag: MoveToChangeDragState?
    let colorScheme: ColorScheme
    let layout: DAGLayout
    let capabilities: DAGSelectionCapabilities
    var isActivePane = true
    var bisect: BisectDAGState?
    let geometry: DAGGeometry
    let selectionGraph: DagSelectionGraph?
    let activeLane: DagLaneSpan?
    let laneEndBlink: Bool

    // Derived state built once per view model, not per row. macOS SwiftUI evaluates each row's
    // `.contextMenu` content eagerly on every body update, so any O(entries) work these lookups back
    // would otherwise run per visible row — quadratic on a large graph.
    private let changeByRevision: [String: ChangeInfo]
    private let selectedChanges: [ChangeInfo]

    init(
        entries: [GraphEntry],
        selectedId: String?,
        selectedIds: [String],
        compareFromId: String?,
        rebaseDrag: DAGRebaseDragState?,
        bookmarkDrag: BookmarkDragState?,
        moveDrag: MoveToChangeDragState? = nil,
        colorScheme: ColorScheme,
        layout: DAGLayout,
        capabilities: DAGSelectionCapabilities,
        geometry: DAGGeometry,
        isActivePane: Bool = true,
        bisect: BisectDAGState? = nil,
        selectionGraph: DagSelectionGraph? = nil,
        laneEndBlink: Bool = false
    ) {
        self.entries = entries
        self.selectedId = selectedId
        self.selectedIds = selectedIds
        self.compareFromId = compareFromId
        self.rebaseDrag = rebaseDrag
        self.bookmarkDrag = bookmarkDrag
        self.moveDrag = moveDrag
        self.colorScheme = colorScheme
        self.layout = layout
        self.capabilities = capabilities
        self.geometry = geometry
        self.isActivePane = isActivePane
        self.bisect = bisect
        self.selectionGraph = selectionGraph
        self.laneEndBlink = laneEndBlink

        // `matchesRevision` matches either id, so `change(for:)` becomes an O(1) lookup keyed by both,
        // keeping the first entry for a key to mirror the previous `first(where:)` scan.
        var lookup: [String: ChangeInfo] = [:]
        lookup.reserveCapacity(entries.count * 2)
        for entry in entries {
            let change = entry.change
            if lookup[change.commitId.id] == nil {
                lookup[change.commitId.id] = change
            }
            if lookup[change.changeId.id] == nil {
                lookup[change.changeId.id] = change
            }
        }
        changeByRevision = lookup

        let selectedIdSet = Set(selectedIds)
        selectedChanges = entries.map(\.change).filter { change in
            let revision = change.selectionRevision
            return selectedIdSet.contains(revision) || (selectedIds.isEmpty && selectedId == revision)
        }

        activeLane = if selectedIds.count <= 1, let selectionGraph,
                        let row = Self.rowIndex(of: selectedId, in: entries)
        {
            selectionGraph.laneSpan(row: UInt32(row))
        } else {
            nil
        }
    }

    var isEmpty: Bool {
        entries.isEmpty
    }

    var hasMultipleSelection: Bool {
        selectedIds.count > 1
    }

    var selectedRevisions: [String] {
        selectedChanges.map(\.selectionRevision)
    }

    var canAbandonSelection: Bool {
        capabilities.isAvailable(.abandon)
    }

    func canRebaseSelection(onto target: ChangeInfo) -> Bool {
        capabilities.canRebase(onto: target)
    }

    var mergeParentChoices: [MergeParentChoice] {
        capabilities.isAvailable(.merge) ? JayJayCore.mergeParentChoices(changes: selectedChanges) : []
    }

    func rowViewModel(
        for entry: GraphEntry,
        rebasePreviewText: String?,
        bookmarkPreviewText: String?
    ) -> DAGRowViewModel {
        DAGRowViewModel(
            entry: entry,
            layout: layout,
            geometry: geometry,
            selectedId: selectedId,
            selectedIds: selectedIds,
            compareFromId: compareFromId,
            rebaseDrag: rebaseDrag,
            rebasePreviewText: rebasePreviewText,
            bookmarkDrag: bookmarkDrag,
            bookmarkPreviewText: bookmarkPreviewText,
            moveDrag: moveDrag,
            colorScheme: colorScheme,
            isActivePane: isActivePane,
            bisect: bisect,
            activeLane: activeLane,
            laneEndBlink: laneEndBlink
        )
    }

    func shouldCancelRebaseDrag(for hoveredCommitId: String?) -> Bool {
        guard let hoveredCommitId else { return false }
        return !entries.contains(where: { $0.change.commitId.id == hoveredCommitId })
    }

    func selectedChangeId(afterMovingBy delta: Int) -> String? {
        Self.selectedChangeId(in: entries, selectedId: selectedId, selectionGraph: selectionGraph, afterMovingBy: delta)
    }

    func selectedChangeId(acrossLanesRightward rightward: Bool) -> String? {
        Self.selectedChangeId(
            in: entries,
            selectedId: selectedId,
            selectedIds: selectedIds,
            selectionGraph: selectionGraph,
            acrossLanesRightward: rightward
        )
    }

    /// Static so keyboard navigation resolves the next selection without building a whole view model
    /// (and its per-view-model precompute) on every arrow press.
    static func selectedChangeId(
        in entries: [GraphEntry],
        selectedId: String?,
        selectionGraph: DagSelectionGraph?,
        afterMovingBy delta: Int
    ) -> String? {
        guard !entries.isEmpty else { return nil }
        let currentIdx = rowIndex(of: selectedId, in: entries) ?? (delta > 0 ? -1 : entries.count)
        if let selectionGraph, entries.indices.contains(currentIdx) {
            let row = UInt32(currentIdx)
            let next = delta > 0 ? selectionGraph.laneParent(row: row) : selectionGraph.laneChild(row: row)
            return next.map { entries[Int($0)].change.selectionRevision }
        }
        let newIdx = max(0, min(entries.count - 1, currentIdx + delta))
        guard newIdx != currentIdx else { return nil }
        return entries[newIdx].change.selectionRevision
    }

    static func selectedChangeId(
        in entries: [GraphEntry],
        selectedId: String?,
        selectedIds: [String],
        selectionGraph: DagSelectionGraph?,
        acrossLanesRightward rightward: Bool
    ) -> String? {
        guard selectedIds.count <= 1, let selectionGraph, let idx = rowIndex(of: selectedId, in: entries) else { return nil }
        let row = UInt32(idx)
        let next = rightward ? selectionGraph.laneRight(row: row) : selectionGraph.laneLeft(row: row)
        return next.map { entries[Int($0)].change.selectionRevision }
    }

    private static func rowIndex(of selectedId: String?, in entries: [GraphEntry]) -> Int? {
        guard let selectedId else { return nil }
        return entries.firstIndex { $0.change.selectionRevision == selectedId }
    }

    func isSelected(_ change: ChangeInfo) -> Bool {
        let revision = change.selectionRevision
        return selectedIds.contains(revision) || (selectedIds.isEmpty && selectedId == revision)
    }

    func selectedRevision(for changeId: String) -> String {
        change(for: changeId)?.selectionRevision ?? changeId
    }

    func change(for changeId: String) -> ChangeInfo? {
        changeByRevision[changeId]
    }

    func elidedTargets(of change: ChangeInfo) -> [String] {
        layout.elidedTargets(of: change.commitId.id) { changeByRevision[$0]?.selectionRevision }
    }

    func bookmarkDiffRequest(from selectedId: String, to target: ChangeInfo) -> BookmarkDiffRequest? {
        guard let selectedChange = change(for: selectedId) else { return nil }
        return JayJayCore.bookmarkDiffRequest(base: selectedChange, head: target)
    }

    func scrollId(for rev: String) -> String {
        changeByRevision[rev]?.selectionRevision ?? rev
    }

    /// Other visible commits that share this change's id — the siblings of a divergent change. Empty unless `change` is divergent. Used to offer an interdiff between two versions of the same change so the user can see which is safer to abandon.
    func divergentSiblings(of change: ChangeInfo) -> [ChangeInfo] {
        guard change.isDivergent else { return [] }
        return entries
            .map(\.change)
            .filter { $0.changeId.id == change.changeId.id && $0.commitId.id != change.commitId.id }
    }

    static func selectionDelta(
        keyCode: UInt16,
        charactersIgnoringModifiers: String?,
        controlPressed: Bool
    ) -> Int? {
        switch keyCode {
            case KeyCode.downArrow:
                return 1
            case KeyCode.upArrow:
                return -1
            default:
                break
        }

        switch charactersIgnoringModifiers {
            case "j":
                return 1
            case "k":
                return -1
            case "n" where controlPressed:
                return 1
            case "p" where controlPressed:
                return -1
            default:
                return nil
        }
    }
}
