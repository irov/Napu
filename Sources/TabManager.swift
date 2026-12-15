import Foundation

enum SplitAxis: Codable, Equatable, Sendable {
    case sideBySide, stacked
}

enum SplitDirection: String, CaseIterable {
    case left = "Left", right = "Right", above = "Above", below = "Below"

    var axis: SplitAxis { self == .left || self == .right ? .sideBySide : .stacked }
    var comesFirst: Bool { self == .left || self == .above }
}

indirect enum WorkspaceLayout: Codable, Equatable, Sendable {
    case group(UUID)
    case split(id: UUID, axis: SplitAxis, fraction: Double, first: WorkspaceLayout, second: WorkspaceLayout)

    var groupIDs: [UUID] {
        switch self {
        case .group(let id): [id]
        case .split(_, _, _, let first, let second): first.groupIDs + second.groupIDs
        }
    }

    func replacing(_ group: UUID, with replacement: WorkspaceLayout?) -> WorkspaceLayout? {
        switch self {
        case .group(let id): return id == group ? replacement : self
        case .split(let id, let axis, let fraction, let first, let second):
            let left = first.replacing(group, with: replacement)
            let right = second.replacing(group, with: replacement)
            guard let left, let right else { return left ?? right }
            return .split(id: id, axis: axis, fraction: fraction, first: left, second: right)
        }
    }

    func resizing(_ split: UUID, to newFraction: Double) -> WorkspaceLayout {
        switch self {
        case .group: return self
        case .split(let id, let axis, let fraction, let first, let second):
            if id == split { return .split(id: id, axis: axis, fraction: newFraction, first: first, second: second) }
            return .split(id: id, axis: axis, fraction: fraction,
                          first: first.resizing(split, to: newFraction), second: second.resizing(split, to: newFraction))
        }
    }
}

struct TabGroup: Codable, Equatable, Sendable {
    let id: UUID
    var tabs: [UUID] = []
    var selected: UUID?
}

struct WorkspaceWindow: Codable, Equatable, Sendable {
    let id: UUID
    var layout: WorkspaceLayout
    var activeGroup: UUID
}

struct WorkspaceState: Codable, Equatable, Sendable {
    let layout: WorkspaceLayout
    let groups: [TabGroup]
    let activeGroup: UUID
    // Older sessions contain only the first window. All documents still belong to one recovery manifest.
    var otherWindows: [WorkspaceWindow]? = nil
}

@MainActor
final class TabManager {
    private var models: [UUID: DocumentModel] = [:]
    private var groups: [UUID: TabGroup]
    private(set) var windows: [WorkspaceWindow]
    private(set) var activeGroupID: UUID {
        didSet {
            if let index = windowIndex(containing: activeGroupID) { windows[index].activeGroup = activeGroupID }
        }
    }

    init() {
        let id = UUID()
        groups = [id: TabGroup(id: id)]
        windows = [WorkspaceWindow(id: UUID(), layout: .group(id), activeGroup: id)]
        activeGroupID = id
    }

    private func windowIndex(containing group: UUID) -> Int? {
        windows.firstIndex { $0.layout.groupIDs.contains(group) }
    }

    func window(containing group: UUID) -> WorkspaceWindow? {
        windowIndex(containing: group).map { windows[$0] }
    }

    var activeWindow: WorkspaceWindow { window(containing: activeGroupID) ?? windows[0] }
    var layout: WorkspaceLayout { activeWindow.layout }
    var groupIDs: [UUID] { windows.flatMap { $0.layout.groupIDs } }
    var documents: [DocumentModel] { groupIDs.flatMap { documents(in: $0) } }

    /// The layout on screen. A group without a live tab, such as one just split off and not filled yet, is not shown:
    /// it would be an empty pane with no tab to close.
    var visibleLayout: WorkspaceLayout { visibleLayout(in: activeWindow) }

    func visibleLayout(in window: WorkspaceWindow) -> WorkspaceLayout {
        let layout = window.layout
        var shown = layout
        for id in layout.groupIDs where !(groups[id]?.tabs.contains { models[$0] != nil } ?? false) {
            if let remainder = shown.replacing(id, with: nil) { shown = remainder }
        }
        return shown
    }

    var activeID: UUID? { groups[activeGroupID].flatMap(liveSelection(in:)) }
    var active: DocumentModel? { activeID.flatMap { models[$0] } }
    var workspace: WorkspaceState {
        WorkspaceState(layout: windows[0].layout, groups: groupIDs.compactMap { groups[$0] }, activeGroup: windows[0].activeGroup,
                       otherWindows: windows.count > 1 ? Array(windows.dropFirst()) : nil)
    }

    func group(_ id: UUID) -> TabGroup? {
        guard var group = groups[id] else { return nil }
        group.selected = liveSelection(in: group)
        group.tabs = group.tabs.filter { models[$0] != nil }
        return group
    }

    private func liveSelection(in group: TabGroup) -> UUID? {
        if let selected = group.selected, models[selected] != nil { return selected }
        return group.tabs.first { models[$0] != nil }
    }

    func group(containing tab: UUID) -> UUID? { groups.values.first { $0.tabs.contains(tab) }?.id }
    func document(_ id: UUID) -> DocumentModel? { models[id] }
    func documents(in group: UUID) -> [DocumentModel] { (groups[group]?.tabs ?? []).compactMap { models[$0] } }

    func add(_ document: DocumentModel, activate: Bool = true, to groupID: UUID? = nil) {
        guard models[document.id] == nil else { return }
        let id = groupID.flatMap { groups[$0]?.id } ?? activeGroupID
        models[document.id] = document
        groups[id]?.tabs.append(document.id)
        if activate || groups[id]?.selected == nil { groups[id]?.selected = document.id }
        if activate { activeGroupID = id }
    }

    func activate(_ id: UUID) {
        guard models[id] != nil, let group = group(containing: id) else { return }
        activeGroupID = group
        groups[group]?.selected = id
    }

    /// Shows `tab` in its group without making that group the active one.
    func select(_ tab: UUID) {
        guard models[tab] != nil, let group = group(containing: tab) else { return }
        groups[group]?.selected = tab
    }

    func activate(group id: UUID) {
        guard groups[id] != nil else { return }
        activeGroupID = id
    }

    func activate(relative offset: Int) {
        guard let group = group(activeGroupID), let index = group.tabs.firstIndex(where: { $0 == group.selected }) else { return }
        let count = group.tabs.count
        groups[group.id]?.selected = group.tabs[(index + offset % count + count) % count]
    }

    func remove(_ id: UUID) {
        guard let group = group(containing: id) else { return }
        models.removeValue(forKey: id)
        remove(id, from: group)
    }

    func move(_ tab: UUID, to destination: UUID, before target: UUID? = nil, keepingSource: Bool = false) {
        guard tab != target, models[tab] != nil, let source = group(containing: tab), var receiving = groups[destination] else { return }
        if source == destination {
            receiving.tabs.removeAll { $0 == tab }
        } else {
            remove(tab, from: source, collapsingEmptyGroup: !keepingSource)
            receiving.selected = tab
            activeGroupID = destination
        }
        let index = receiving.tabs.firstIndex(where: { $0 == target }) ?? receiving.tabs.count
        receiving.tabs.insert(tab, at: index)
        groups[destination] = receiving
    }

    /// Reuse the live model so a torn-off tab keeps its undo stack, file watcher and pending CLI waits.
    func detach(_ tab: UUID) -> UUID? {
        guard let source = group(containing: tab), models[tab] != nil else { return nil }
        let group = UUID()
        let window = WorkspaceWindow(id: UUID(), layout: .group(group), activeGroup: group)
        // Pulling the only tab out of an unsplit window should still produce two usable windows.
        if let index = windowIndex(containing: source), windows[index].layout == .group(source), groups[source]?.tabs.count == 1 {
            add(DocumentModel(), activate: false, to: source)
        }
        windows.append(window)
        groups[group] = TabGroup(id: group)
        move(tab, to: group)
        return window.id
    }

    /// A CLI layout replaces only the arrangement of its destination window.
    func gather(into target: UUID) {
        guard let index = windowIndex(containing: target), var receiving = groups[target] else { return }
        for id in windows[index].layout.groupIDs where id != target {
            receiving.tabs += groups.removeValue(forKey: id)?.tabs ?? []
        }
        groups[target] = receiving
        windows[index].layout = .group(target)
        activeGroupID = target
    }

    /// Adds an empty group beside `target`. `share` is the part of the space `target` keeps.
    func split(_ target: UUID, toward direction: SplitDirection, share: Double = 0.5) -> UUID? {
        guard let index = windowIndex(containing: target), share.isFinite else { return nil }
        let id = UUID()
        let first = WorkspaceLayout.group(direction.comesFirst ? id : target)
        let second = WorkspaceLayout.group(direction.comesFirst ? target : id)
        let fraction = min(1, max(0, direction.comesFirst ? 1 - share : share))
        let split = WorkspaceLayout.split(id: UUID(), axis: direction.axis, fraction: fraction, first: first, second: second)
        guard let layout = windows[index].layout.replacing(target, with: split) else { return nil }
        windows[index].layout = layout
        groups[id] = TabGroup(id: id)
        return id
    }

    func resize(_ split: UUID, to fraction: Double) {
        guard fraction.isFinite else { return }
        for index in windows.indices {
            windows[index].layout = windows[index].layout.resizing(split, to: min(1, max(0, fraction)))
        }
    }

    func restore(_ saved: WorkspaceState?, active preferred: UUID?, keeping local: UUID? = nil) {
        defer {
            if let selected = local ?? preferred, models[selected] != nil { activate(selected) }
            if activeID == nil, let available = layout.groupIDs.first(where: { group($0)?.selected != nil }) { activeGroupID = available }
        }
        guard let saved else { return }
        let first = WorkspaceWindow(id: windows[0].id, layout: saved.layout, activeGroup: saved.activeGroup)
        let savedWindows = [first] + (saved.otherWindows ?? [])
        guard Set(savedWindows.map(\.id)).count == savedWindows.count else { return }
        let ids = savedWindows.flatMap { $0.layout.groupIDs }
        guard Set(ids).count == ids.count, Set(saved.groups.map(\.id)).count == saved.groups.count else { return }
        let savedGroups = Dictionary(uniqueKeysWithValues: saved.groups.map { ($0.id, $0) })
        let existing = documents.map(\.id)
        var used: Set<UUID> = []
        var restoredGroups: [UUID: TabGroup] = [:]
        // A missing file removes its empty group, and only that window if it was the last group there.
        var restoredWindows: [WorkspaceWindow] = []
        for var window in savedWindows {
            var layout: WorkspaceLayout? = window.layout
            for id in window.layout.groupIDs {
                var group = savedGroups[id] ?? TabGroup(id: id)
                group.tabs = group.tabs.filter { models[$0] != nil && used.insert($0).inserted }
                if group.tabs.isEmpty {
                    layout = layout?.replacing(id, with: nil)
                } else {
                    if !group.tabs.contains(where: { $0 == group.selected }) { group.selected = group.tabs.first }
                    restoredGroups[id] = group
                }
            }
            guard let layout, let fallback = layout.groupIDs.first else { continue }
            window.layout = layout
            if !layout.groupIDs.contains(window.activeGroup) { window.activeGroup = fallback }
            restoredWindows.append(window)
        }
        guard !restoredWindows.isEmpty else { return }
        groups = restoredGroups
        windows = restoredWindows
        activeGroupID = windows[0].activeGroup
        let unassigned = existing.filter { !used.contains($0) }
        groups[activeGroupID]?.tabs.append(contentsOf: unassigned)
    }

    /// A group whose last tab goes leaves the layout unless `collapsingEmptyGroup` is false; the active group then moves
    /// to one that is shown.
    private func remove(_ tab: UUID, from id: UUID, collapsingEmptyGroup: Bool = true) {
        guard var group = groups[id], let index = group.tabs.firstIndex(of: tab) else { return }
        group.tabs.remove(at: index)
        if group.tabs.isEmpty, collapsingEmptyGroup, let index = windowIndex(containing: id),
           windows.count > 1 || windows[index].layout != .group(id) {
            let previous = windows[index]
            groups.removeValue(forKey: id)
            if let remainder = previous.layout.replacing(id, with: nil) {
                windows[index].layout = remainder
                if previous.activeGroup == id {
                    let remaining = remainder.groupIDs
                    let place = min(previous.layout.groupIDs.firstIndex(of: id) ?? 0, remaining.count - 1)
                    let shown = Set(visibleLayout(in: windows[index]).groupIDs)
                    let nearest = remaining[place...] + remaining[..<place].reversed()
                    windows[index].activeGroup = nearest.first(where: shown.contains) ?? remaining[place]
                }
            } else {
                windows.remove(at: index)
            }
            if activeGroupID == id { activeGroupID = windows[min(index, windows.count - 1)].activeGroup }
        } else if collapsingEmptyGroup, !group.tabs.contains(where: { models[$0] != nil }), activeGroupID == id,
                  let shown = visibleLayout.groupIDs.first(where: { $0 != id }) {
            groups[id] = TabGroup(id: id, tabs: group.tabs, selected: nil)
            activeGroupID = shown
            return
        } else {
            if group.selected == tab { group.selected = group.tabs.isEmpty ? nil : group.tabs[min(index, group.tabs.count - 1)] }
            groups[id] = group
        }
    }
}

/// Groups for a `napu` request, split off first and filled with files afterwards by `DocumentManager`.
extension TabManager {
    struct LayoutTarget {
        let group: UUID
        let paths: [String]
        let select: String?
    }

    /// Flags from the command line: each set after the first goes into a new group beside the previous set's group.
    /// A run of the same direction shares its space equally, so `a --right b --right c` makes three equal columns.
    func layoutTargets(_ sets: [OpenRequest.Set], in group: UUID) -> [LayoutTarget] {
        var previous = group
        return sets.enumerated().map { index, set in
            var target = previous
            if let direction = set.direction {
                // Splits still to come in this run, this one included; the group being split keeps one part of them plus one.
                let remaining = sets[index...].prefix { $0.direction == direction }.count
                target = split(previous, toward: direction, share: 1 / Double(remaining + 1)) ?? previous
            }
            previous = target
            return LayoutTarget(group: target, paths: set.paths, select: nil)
        }
    }

    /// Builds a layout in `group`. All groups of one level are split off first, then each is filled or split further,
    /// so nested columns and rows come out as written.
    func layoutTargets(_ layout: OpenLayout, in group: UUID) -> [LayoutTarget] {
        switch layout {
        case .group(let paths, let select):
            return [LayoutTarget(group: group, paths: paths, select: select)]
        case .split(let axis, let children, let sizes):
            var groups = [group]
            for index in 1..<children.count {
                let tail = sizes[(index - 1)...]
                let scale = tail.max() ?? 1
                let share = (sizes[index - 1] / scale) / tail.reduce(0) { $0 + $1 / scale }
                guard let next = split(groups[index - 1], toward: axis == .sideBySide ? .right : .below, share: share) else { break }
                groups.append(next)
            }
            return zip(children, groups).flatMap { layoutTargets($0.0, in: $0.1) }
        }
    }
}
