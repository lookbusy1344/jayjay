import JayJayCore
import SwiftUI

enum DAGRowSelectionAccent: Equatable {
    case selected
    case compareSource
    case contextTarget

    var color: Color {
        switch self {
            case .selected: .accentColor
            case .compareSource: .orange
            case .contextTarget: .secondary
        }
    }
}

enum DAGRowOutlineState: Equatable {
    case armed
    case hoverTarget
    case refusedTarget
}

enum DAGRowRebaseState: Equatable {
    case none
    case sourceArmed
    case sourceDragging
    case candidate
    case hoverTarget(previewText: String?)
}

/// Drop-target state for a bookmark/@ chip drag or a file/diff-edit move drag.
enum DAGRowDropState: Equatable {
    case none
    /// `previewText` is nil until the hover-preview delay elapses, then "Move … here?".
    case hoverTarget(previewText: String?)
    case moveTarget(isRefused: Bool)
}

struct DAGRowViewModel {
    let entry: GraphEntry
    let layout: DAGLayout
    let geometry: DAGGeometry
    let colorScheme: ColorScheme
    let isActivePane: Bool
    private(set) var selectionAccent: DAGRowSelectionAccent?
    let rebaseState: DAGRowRebaseState
    let dropState: DAGRowDropState
    let bisectDimmed: Bool
    let bisectCandidate: Bool
    let bisectBadge: BisectVerdict?
    let activeLane: DagLaneSpan?
    let laneEndBlink: Bool

    var row: DagRowShape? {
        layout.row(for: entry.change.commitId.id)
    }

    /// Nil when no lane is highlighted, which leaves every line at full strength.
    var laneEmphasis: DAGLaneEmphasis? {
        DAGLaneEmphasis(
            span: activeLane,
            rowIndex: layout.rowIndex(for: entry.change.commitId.id),
            nodeColumn: Int(row?.nodeColumn ?? 0)
        )
    }

    /// Synthetic `(elided revisions)` bands owned by this row, in `jj log`'s emission order. Never
    /// selectable or independently addressable — Rust never gives one a real commit id.
    var elisionBands: [DagElisionBand] {
        row?.elisionsAfter ?? []
    }

    init(
        entry: GraphEntry,
        layout: DAGLayout,
        geometry: DAGGeometry,
        selectedId: String?,
        selectedIds: [String] = [],
        compareFromId: String?,
        rebaseDrag: DAGRebaseDragState?,
        rebasePreviewText: String?,
        bookmarkDrag: BookmarkDragState?,
        bookmarkPreviewText: String?,
        moveDrag: MoveToChangeDragState? = nil,
        colorScheme: ColorScheme,
        isActivePane: Bool = true,
        bisect: BisectDAGState? = nil,
        activeLane: DagLaneSpan? = nil,
        laneEndBlink: Bool = false
    ) {
        self.entry = entry
        self.layout = layout
        self.geometry = geometry
        self.colorScheme = colorScheme
        self.isActivePane = isActivePane
        self.activeLane = activeLane
        self.laneEndBlink = laneEndBlink
        let commitId = entry.change.commitId.id
        bisectDimmed = bisect.map { $0.isEvaluating && !$0.focusedCommitIds.contains(commitId) } ?? false
        bisectCandidate = bisect?.candidateCommitId == commitId
        bisectBadge = bisect?.marks[commitId]

        let rowId = entry.change.selectionRevision
        let isSelected = selectedIds.contains(rowId) || (selectedIds.isEmpty && selectedId == rowId)
        let isCompareSource = compareFromId.map(entry.change.matchesRevision) == true
            && (selectedIds.isEmpty || selectedIds.contains(rowId))
        if isCompareSource {
            selectionAccent = .compareSource
        } else if isSelected {
            selectionAccent = .selected
        } else {
            selectionAccent = nil
        }

        rebaseState = Self.rebaseState(
            commitId: entry.change.commitId.id,
            rebaseDrag: rebaseDrag,
            rebasePreviewText: rebasePreviewText
        )
        dropState = Self.dropState(
            commitId: entry.change.commitId.id,
            bookmarkDrag: bookmarkDrag,
            bookmarkPreviewText: bookmarkPreviewText,
            moveDrag: moveDrag
        )
    }

    private static func rebaseState(
        commitId: String,
        rebaseDrag: DAGRebaseDragState?,
        rebasePreviewText: String?
    ) -> DAGRowRebaseState {
        if rebaseDrag?.sourceCommitId == commitId {
            switch rebaseDrag?.phase {
                case .armed?: return .sourceArmed
                case .dragging?: return .sourceDragging
                default: return .none
            }
        }
        guard rebaseDrag != nil else { return .none }
        if rebaseDrag?.hoveredCommitId == commitId {
            return .hoverTarget(previewText: rebasePreviewText)
        }
        return .candidate
    }

    private static func dropState(
        commitId: String,
        bookmarkDrag: BookmarkDragState?,
        bookmarkPreviewText: String?,
        moveDrag: MoveToChangeDragState?
    ) -> DAGRowDropState {
        if let bookmarkDrag, bookmarkDrag.hoveredCommitId == commitId {
            return .hoverTarget(previewText: bookmarkPreviewText)
        }
        if let moveDrag, moveDrag.hoveredCommitId == commitId {
            return .moveTarget(isRefused: moveDrag.isRefused)
        }
        return .none
    }

    var change: ChangeInfo {
        entry.change
    }

    /// Row-local so a hover does not re-run every row's body through the graph view.
    func contextTargeted(_ isTarget: Bool) -> Self {
        guard isTarget, selectionAccent == nil else { return self }
        var copy = self
        copy.selectionAccent = .contextTarget
        return copy
    }

    var isSelectionHighlighted: Bool {
        selectionAccent == .selected || selectionAccent == .compareSource
    }

    var graphWidth: CGFloat {
        geometry.graphWidth(forColumnCount: graphColumnCount)
    }

    /// True when this row's native lanes run past the gutter budget, so the graph column draws an overflow marker at its trailing edge.
    var isGraphClipped: Bool {
        geometry.isClipped(forColumnCount: graphColumnCount)
    }

    private var graphColumnCount: Int {
        Int(row?.graphColumnCount ?? 1)
    }

    var descriptionLine: String? {
        let line = change.description.components(separatedBy: "\n").first ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var accessibilitySummary: String {
        var parts = [change.changeId.id]
        if change.isWorkingCopy {
            parts.append(Localized.Repo.workingCopyLabel)
        }
        if change.hasConflict {
            parts.append(Localized.Repo.conflictBadge)
        }
        if change.isDivergent {
            parts.append(Localized.Repo.divergentBadge)
        }
        parts.append(contentsOf: change.bookmarks.map { Localized.Repo.bookmarkLabel(name: $0) })
        parts.append(contentsOf: change.tags.map { Localized.Repo.tagLabel(name: $0) })
        parts.append(descriptionLine ?? Localized.Repo.noDescription)
        parts.append(change.author.name)
        if !elisionBands.isEmpty {
            parts.append(Localized.Repo.elidedRevisions)
        }
        if isGraphClipped {
            parts.append(Localized.Repo.graphContinuesBeyondTheSidebar)
        }
        return parts.joined(separator: ", ")
    }

    var rowBackground: AnyShapeStyle {
        if isHoverDropTarget {
            let tint = isRefusedDropTarget ? Color.red : Color.accentColor
            return AnyShapeStyle(tint.opacity(colorScheme == .dark ? 0.18 : 0.10))
        }
        if isRebaseArmed {
            return AnyShapeStyle(Color.accentColor.opacity(colorScheme == .dark ? 0.14 : 0.08))
        }
        switch selectionAccent {
            case .selected?:
                let opacity = colorScheme == .dark ? 0.12 : 0.07
                let strength = isActivePane ? opacity * 2 : opacity
                return AnyShapeStyle(Color.accentColor.opacity(laneEndBlink ? strength * 0.3 : strength))
            case .compareSource?:
                return AnyShapeStyle(Color.orange.opacity(colorScheme == .dark ? 0.15 : 0.08))
            case .contextTarget?:
                return AnyShapeStyle(Color.secondary.opacity(colorScheme == .dark ? 0.12 : 0.06))
            case nil:
                return AnyShapeStyle(.clear)
        }
    }

    var leadingAccentColor: Color? {
        if isRefusedDropTarget {
            return .red
        }
        if isHoverDropTarget || bisectCandidate {
            return .accentColor
        }
        return selectionAccent?.color
    }

    var outlineState: DAGRowOutlineState? {
        if isRefusedDropTarget {
            return .refusedTarget
        }
        if isHoverDropTarget {
            return .hoverTarget
        }
        if isRebaseArmed {
            return .armed
        }
        return nil
    }

    var isRebaseSource: Bool {
        switch rebaseState {
            case .sourceArmed, .sourceDragging:
                true
            default:
                false
        }
    }

    var isRebaseArmed: Bool {
        if case .sourceArmed = rebaseState {
            return true
        }
        return false
    }

    var isRebaseDragging: Bool {
        if case .sourceDragging = rebaseState {
            return true
        }
        return false
    }

    var isRebaseCandidate: Bool {
        switch rebaseState {
            case .candidate, .hoverTarget:
                true
            default:
                false
        }
    }

    var isRebaseHoverTarget: Bool {
        if case .hoverTarget = rebaseState {
            return true
        }
        return false
    }

    /// Highlighted drop target for a rebase, bookmark/@, or move drag.
    var isHoverDropTarget: Bool {
        if case .hoverTarget = rebaseState {
            return true
        }
        return dropState != .none
    }

    var isRefusedDropTarget: Bool {
        dropState == .moveTarget(isRefused: true)
    }

    /// A move target's hint already names Escape.
    var showsEscapeChip: Bool {
        if case .moveTarget = dropState {
            return false
        }
        return true
    }

    var showsReturnHint: Bool {
        if case let .hoverTarget(previewText) = rebaseState {
            return previewText != nil
        }
        if case let .hoverTarget(previewText) = dropState {
            return previewText != nil
        }
        return false
    }

    var dragTargetText: String? {
        switch rebaseState {
            case let .hoverTarget(previewText):
                return previewText ?? Localized.Repo.releaseToRebaseHere
            case .sourceArmed:
                return Localized.Repo.dragToChooseANewParent
            default:
                break
        }
        switch dropState {
            case let .hoverTarget(previewText):
                return previewText ?? Localized.Repo.releaseToMoveHere
            case .moveTarget:
                return Localized.Repo.escToCancel
            case .none:
                return nil
        }
    }

    var scale: CGFloat {
        isRebaseArmed ? 1.01 : 1
    }

    var opacity: Double {
        if isRebaseDragging {
            return 0.56
        }
        return bisectDimmed ? 0.4 : 1
    }
}
