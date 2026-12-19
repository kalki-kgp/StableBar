import AppKit
import SwiftUI

/// What a click on the bar stage picks.
enum BarStageClick: Equatable {
    /// A widget; `extending` when ⌘ or ⇧ adds it to the selection or takes it out.
    case widget(String, extending: Bool)
    case group(String)
    case bar
}

/// A group's pill on the bar stage: the unit it is, its widgets and its frame with the group's padding.
struct StagePill: Equatable {
    let id: String
    let group: String
    let position: WidgetPosition
    let members: [String]
    let frame: CGRect
}

/// Where things are on Settings' bar stage, and what a click or a drag over a point there means.
struct BarStageLayout {
    /// The band above the screen where the pills' handles hang.
    static let handleBand: CGFloat = 22
    /// The band along the stage's bottom where a drag picks a position by its label.
    static let zoneBand: CGFloat = 18

    enum Hit: Equatable {
        case handle(StagePill)
        case widget(String)
        case pill(StagePill)
        case nothing
    }

    typealias Target = GroupDragStateMachine.Target

    /// The widgets drawn on the stage, in bar order.
    let widgets: [WidgetConfiguration]
    let groups: [String: WidgetGroupConfiguration]
    let frames: [String: CGRect]
    let size: CGSize
    let positions: [WidgetPosition]
    let pills: [StagePill]

    init(look: Configuration, hasNotch: Bool, frames: [String: CGRect], size: CGSize) {
        let shown = look.widgets.filter { frames[$0.id] != nil }
        let groups = look.groups
        self.frames = frames
        self.size = size
        self.groups = groups
        widgets = shown
        positions = WidgetPlacement.positions(widgets: look.widgets, hasNotchedDisplay: hasNotch)
        pills = WidgetPosition.allCases.flatMap { position in
            BarUnit.make(widgets: shown.filter { $0.position == position }, groups: groups)
        }.compactMap { unit in
            guard let group = unit.widgets[0].group else { return nil }
            let bounds = unit.widgets.compactMap { frames[$0.id] }.reduce(CGRect.null) { $0.union($1) }
            return StagePill(id: unit.id, group: group, position: unit.position, members: unit.widgets.map(\.id),
                             frame: Self.padded(bounds, by: groups[group]?.style))
        }
    }

    /// Whether `other`, of the same configuration, puts everything where this layout does.
    func draws(like other: BarStageLayout) -> Bool { size == other.size && frames == other.frames }

    /// `bounds` with a group's padding around it.
    static func padded(_ bounds: CGRect, by style: WidgetStyle?) -> CGRect {
        guard let style, !bounds.isNull else { return bounds }
        let leading = style.paddingLeading ?? style.paddingHorizontal ?? 0
        let trailing = style.paddingTrailing ?? style.paddingHorizontal ?? 0
        let top = style.paddingTop ?? style.paddingVertical ?? 0
        let bottom = style.paddingBottom ?? style.paddingVertical ?? 0
        return CGRect(x: bounds.minX - leading, y: bounds.minY - top, width: bounds.width + leading + trailing, height: bounds.height + top + bottom)
    }

    /// The span of the bar's widgets, or where the bar would be without any.
    var bar: CGRect {
        let bounds = frames.values.reduce(CGRect.null) { $0.union($1) }
        return bounds.isNull ? CGRect(x: 0, y: Self.handleBand, width: size.width, height: 28) : bounds
    }

    /// A position's label along the stage's bottom, the positions side by side.
    func region(for position: WidgetPosition) -> CGRect {
        let width = size.width / CGFloat(max(positions.count, 1))
        return CGRect(x: CGFloat(positions.firstIndex(of: position) ?? 0) * width, y: size.height - Self.zoneBand,
                      width: width, height: Self.zoneBand)
    }

    /// The units of a position, around their widgets and their groups' padding.
    func zone(for position: WidgetPosition) -> CGRect? {
        let bounds = units(in: position, moving: []).compactMap(bounds(of:)).reduce(CGRect.null) { $0.union($1) }
        return bounds.isNull ? nil : bounds.insetBy(dx: -5, dy: -4)
    }

    /// The handles hang in the band above each pill, which takes their clicks and drags.
    func handleZone(of pill: StagePill) -> CGRect {
        CGRect(x: pill.frame.minX, y: pill.frame.minY - Self.handleBand, width: pill.frame.width, height: Self.handleBand - 1)
    }

    func hit(_ point: CGPoint) -> Hit {
        if let pill = pills.first(where: { handleZone(of: $0).contains(point) }) { return .handle(pill) }
        if let widget = widgets.first(where: { frames[$0.id]?.contains(point) == true }) { return .widget(widget.id) }
        if let pill = pills.first(where: { $0.frame.insetBy(dx: -2, dy: -2).contains(point) }) { return .pill(pill) }
        return .nothing
    }

    /// The pill the pointer is at or near: magnetic, it answers from its handle above to a little below it.
    func pill(near point: CGPoint) -> StagePill? {
        pills.first { pill in
            CGRect(x: pill.frame.minX - 3, y: pill.frame.minY - Self.handleBand, width: pill.frame.width + 6,
                   height: pill.frame.height + Self.handleBand + 12).contains(point)
        }
    }

    /// What a drag of `subject` over `point` aims at.
    func target(for subject: GroupDragStateMachine.Subject, at point: CGPoint) -> Target {
        guard CGRect(origin: .zero, size: size).contains(point) else { return .outside }
        let inZones = point.y >= size.height - Self.zoneBand
        let moving = moving(subject)
        switch subject {
        case let .group(id, _):
            if !inZones, let pill = pill(near: point), pill.group != id {
                return .groupMergeTarget(groupID: pill.group, position: pill.position)
            }
        case let .widget(id, _, _):
            if !inZones, let pill = pill(near: point), pill.members != [id] {
                let before = pill.members.first { $0 != id && (frames[$0]?.midX ?? 0) > point.x }
                return .groupSlot(groupID: pill.group, position: pill.position, before: before)
            }
            if !inZones, let other = widgets.first(where: { $0.id != id && $0.group == nil && $0.content != .spacer && column($0.id, contains: point) }),
               let frame = frames[other.id], abs(point.x - frame.midX) <= frame.width / 4 {
                return .widgetCenter(id: other.id, standalone: true, group: nil)
            }
        }
        let position = position(at: point, moving: moving)
        let before = units(in: position, moving: moving).first { bounds(of: $0).map { point.x < $0.midX } ?? false }?.widgets[0].id
        return .positionSlot(position: position, before: before)
    }

    /// The widgets that move with `subject`: the dragged widget, or every widget of the dragged pill.
    func moving(_ subject: GroupDragStateMachine.Subject) -> Set<String> {
        switch subject {
        case let .widget(id, _, _): [id]
        case let .group(id, position): Set(widgets.filter { $0.group == id && $0.position == position }.map(\.id))
        }
    }

    /// Where a drop on `target` lands, drawn as a bar between the units or the members of a pill.
    func insertion(for target: Target, moving: Set<String>) -> CGRect? {
        switch target {
        case let .positionSlot(position, before):
            let units = units(in: position, moving: moving)
            let x: CGFloat = if let before, let unit = units.first(where: { $0.widgets[0].id == before }), let bounds = bounds(of: unit) {
                bounds.minX - 4
            } else if let last = units.last, let bounds = bounds(of: last) {
                bounds.maxX + 4
            } else {
                region(for: position).midX
            }
            return CGRect(x: x - 1.5, y: bar.minY - 1, width: 3, height: bar.height + 2)
        case let .groupSlot(group, position, before):
            guard let pill = pills.first(where: { $0.group == group && $0.position == position }) else { return nil }
            let members = pill.members.filter { !moving.contains($0) }.compactMap { id in frames[id].map { (id, $0) } }
            let x: CGFloat
            if let index = members.firstIndex(where: { $0.0 == before }) {
                x = index > 0 ? (members[index - 1].1.maxX + members[index].1.minX) / 2 : members[index].1.minX - 2
            } else if let last = members.last {
                x = last.1.maxX + 2
            } else {
                x = pill.frame.midX
            }
            return CGRect(x: x - 1.5, y: pill.frame.minY + 3, width: 3, height: max(pill.frame.height - 6, 10))
        default:
            return nil
        }
    }

    private func units(in position: WidgetPosition, moving: Set<String>) -> [BarUnit] {
        BarUnit.make(widgets: widgets.filter { $0.position == position && !moving.contains($0.id) }, groups: groups)
    }

    private func bounds(of unit: BarUnit) -> CGRect? {
        let bounds = unit.widgets.compactMap { frames[$0.id] }.reduce(CGRect.null) { $0.union($1) }
        guard !bounds.isNull else { return nil }
        return unit.widgets[0].group.map { Self.padded(bounds, by: groups[$0]?.style) } ?? bounds
    }

    /// Whether `point` is over the widget or in line with it, above or just below.
    private func column(_ id: String, contains point: CGPoint) -> Bool {
        guard let frame = frames[id] else { return false }
        return (frame.minX...frame.maxX).contains(point.x) && (frame.minY - Self.handleBand...frame.maxY + 12).contains(point.y)
    }

    private func position(at point: CGPoint, moving: Set<String>) -> WidgetPosition {
        if point.y >= size.height - Self.zoneBand {
            return positions.first { (region(for: $0).minX..<region(for: $0).maxX).contains(point.x) } ?? positions.last ?? .right
        }
        if let over = widgets.first(where: { !moving.contains($0.id) && column($0.id, contains: point) }) { return over.position }
        var spans: [WidgetPosition: ClosedRange<CGFloat>] = [:]
        for position in positions {
            let bounds = units(in: position, moving: moving).compactMap(bounds(of:)).reduce(CGRect.null) { $0.union($1) }
            let middle = region(for: position).midX
            spans[position] = bounds.isNull ? middle...middle : bounds.minX...bounds.maxX
        }
        return WidgetPlacement.position(at: point.x, in: spans) ?? .right
    }
}

/// Settings' picture of the bar, which edits it in place: click a widget or a pill's handle to select it, drag widgets
/// into, out of and between pills, and turn on X-Ray to see why each pill holds what it does.
struct BarPreview: View {
    static let height: CGFloat = 104

    let store: BarStore
    let kind: ScreenKind
    let names: [String: String]
    /// The widgets selected; `selected` is the one the inspector shows.
    let selection: Set<String>
    let selected: String?
    var selectedGroup: String?
    let provenance: GroupProvenance
    var xray = false
    let session: WidgetDragSession
    let drag: GroupDragController
    let click: (BarStageClick) -> Void
    var rename: (String) -> Void = { _ in }
    let subject: (WidgetDragSession.Payload) -> GroupDragStateMachine.Subject?
    let perform: (GroupDragStateMachine.DropAction, GroupDragStateMachine.Subject) -> Void
    var groupSelection: () -> Void = {}
    var clearSelection: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let look = store.configuration?.onScreen(kind)
        let inputs = BarStageInputs()
        GeometryReader { geometry in
            let band = BarStageLayout.handleBand
            let screen = kind.display
            let bar = look?.bar
            let width = geometry.size.width
            let notch = bar?.notch(on: screen).map { $0.upperBound - $0.lowerBound }
            let display = BarDisplay(id: screen.id, isBuiltIn: screen.isBuiltIn, isMain: screen.isMain,
                                     notch: notch.map { (width - $0) / 2...(width + $0) / 2 }, isPortrait: screen.isPortrait)
            let height = store.configuration?.barGeometry(for: display).layoutHeight ?? 0
            let screenHeight = geometry.size.height - band
            VStack(spacing: 0) {
                Color.clear.frame(height: band)
                ZStack(alignment: .top) {
                    SampleWallpaper()
                    BarView(store: store, display: display, preview: true)
                        .allowsHitTesting(false)
                        .padding(.top, min(bar.map { $0.position == .top ? $0.top(menuBar: kind.screens.first?.menuBarHeight ?? 0) : 0 } ?? 0,
                                           max(0, screenHeight - height)))
                    if let notch {
                        UnevenRoundedRectangle(bottomLeadingRadius: 11, bottomTrailingRadius: 11)
                            .fill(.black)
                            .frame(width: notch, height: kind.screens.first?.safeAreaInsets.top ?? 30)
                            .allowsHitTesting(false)
                    }
                }
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 6, topTrailingRadius: 6))
            }
            .overlayPreferenceValue(BarAnchorPreference.self) { anchors in
                GeometryReader { proxy in
                    if let look {
                        let frames = anchors.widgets.mapValues { proxy[$0.bounds] }
                        let layout = BarStageLayout(look: look, hasNotch: display.notch != nil, frames: frames, size: proxy.size)
                        let titles = Dictionary(uniqueKeysWithValues: look.groups.keys.map { ($0, WidgetGroupConfiguration.title(of: $0, in: look.groups)) })
                        BarPreviewInteraction(inputs: inputs, session: session, layout: layout, names: names, titles: titles, click: click, rename: rename,
                                              subject: subject, drag: drag, perform: perform) {
                            BarStageOverlay(layout: layout, look: look, names: names, titles: titles, provenance: provenance,
                                            selection: selection, selected: selected, selectedGroup: selectedGroup, xray: xray,
                                            drag: drag, click: click)
                        }
                    }
                }
            }
        }
        .frame(height: Self.height)
        .background(SettingsPalette.bezel)
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).pixelBorder(SettingsPalette.groupBorder))
        .overlay(alignment: .bottom) {
            if selection.count >= 2 {
                SelectionDock(count: selection.count, group: groupSelection, clear: clearSelection)
                    .padding(.bottom, 7)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.32, dampingFraction: 0.8), value: selection.count >= 2)
        .animation(.easeOut(duration: 0.15), value: xray)
        .help("Click a widget or a pill’s handle to edit it. Drag widgets onto each other to group them, or out of a pill to take them out.")
    }
}

/// What the stage draws over the bar: outlines, the pills' handles, X-Ray's tags and the cues of a drag.
private struct BarStageOverlay: View {
    let layout: BarStageLayout
    let look: Configuration
    let names: [String: String]
    let titles: [String: String]
    let provenance: GroupProvenance
    let selection: Set<String>
    let selected: String?
    let selectedGroup: String?
    let xray: Bool
    let drag: GroupDragController
    let click: (BarStageClick) -> Void
    @State private var hoveredWidget: String?
    @State private var hoveredPill: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var motion: Animation { reduceMotion ? .easeOut(duration: 0.12) : .snappy(duration: 0.2) }

    var body: some View {
        let subject = drag.subject
        let selectedPillGroup = layout.widgets.first { $0.id == selected }?.group
        ZStack(alignment: .topLeading) {
            if xray, subject == nil {
                ForEach(layout.positions, id: \.self) { position in
                    if let zone = layout.zone(for: position) { zoneBox(zone) }
                }
                // Each position's name along the stage's bottom, under its outline.
                StageLabelRow {
                    ForEach(layout.positions, id: \.self) { position in
                        if let zone = layout.zone(for: position) { Tag(text: position.title).stageLabel(at: zone.midX) }
                    }
                }
                .frame(width: layout.size.width, height: BarStageLayout.zoneBand)
                .offset(y: layout.size.height - BarStageLayout.zoneBand)
            }
            ForEach(layout.pills, id: \.id) { pill in
                let shown = xray || selectedGroup == pill.group || hoveredPill == pill.id || selectedPillGroup == pill.group
                rim(pill, selected: selectedGroup == pill.group).opacity(shown && subject == nil ? 1 : 0)
            }
            ForEach(layout.widgets) { widget in
                if let frame = layout.frames[widget.id] { outline(widget, frame: frame) }
            }
            if xray, subject == nil {
                // Under the bar, a second row takes the tags of widgets too close together to share one.
                let top = layout.bar.maxY + 1
                let rows = layout.size.height - BarStageLayout.zoneBand - top >= 2 * Tag.height + 2 ? 2 : 1
                StageLabelRow(rows: rows, rowHeight: Tag.height + 2) {
                    ForEach(layout.widgets) { widget in
                        if let frame = layout.frames[widget.id], let tag = provenance.memberships[widget.id]?.tag(joinedRule: widget.joinedRule) {
                            Tag(text: tag).stageLabel(at: frame.midX)
                        }
                    }
                }
                .frame(width: layout.size.width, height: CGFloat(rows) * (Tag.height + 2))
                .offset(y: top)
            }
            StageLabelRow(resolvesOverlaps: xray) {
                ForEach(layout.pills, id: \.id) { pill in
                    let shown = xray || selectedGroup == pill.group || hoveredPill == pill.id || selectedPillGroup == pill.group
                    handle(pill, selected: selectedGroup == pill.group)
                        .opacity(shown && subject == nil ? 1 : 0)
                        .offset(y: shown && subject == nil || reduceMotion ? 0 : 4)
                        .stageLabel(at: pill.frame.midX)
                }
            }
            .frame(width: layout.size.width, height: 17)
            .offset(y: (layout.pills.map(\.frame.minY).min() ?? BarStageLayout.handleBand) - 19.5)
            if let subject { DragCues(layout: layout, look: look, titles: titles, subject: subject, target: drag.hover, dwell: drag.dwellState) }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            var widget: String?
            var pill: String?
            if case let .active(point) = phase {
                widget = layout.widgets.first { layout.frames[$0.id]?.contains(point) == true }?.id
                pill = layout.pill(near: point)?.id
            }
            if widget != hoveredWidget { hoveredWidget = widget }
            if pill != hoveredPill { withAnimation(motion) { hoveredPill = pill } }
        }
        .animation(motion, value: selectedGroup)
        .animation(motion, value: subject == nil)
    }

    private func zoneBox(_ zone: CGRect) -> some View {
        RoundedRectangle(cornerRadius: 6).pixelBorder(.white.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        .frame(width: zone.width, height: zone.height)
        .position(x: zone.midX, y: zone.midY)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The pill's outline, in its origin's color, or the accent when it's the group being edited.
    private func rim(_ pill: StagePill, selected: Bool) -> some View {
        let origin = GroupOrigin(provenance.groups[pill.group])
        let radius = (look.groups[pill.group]?.style.cornerRadius ?? 0) + 3
        let style = selected ? StrokeStyle(lineWidth: 2) : StrokeStyle(lineWidth: 1.5, dash: origin.dashed ? [4, 3] : [])
        return RoundedRectangle(cornerRadius: radius)
            .pixelBorder(selected ? Color.accentColor : origin.tint.opacity(xray ? 0.95 : 0.7), style: style)
            .padding(-3)
            .frame(width: pill.frame.width, height: pill.frame.height)
            .position(x: pill.frame.midX, y: pill.frame.midY)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityLabel("\(title(of: pill)) group")
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { click(.group(pill.group)) }
    }

    private func handle(_ pill: StagePill, selected: Bool) -> some View {
        PillHandle(title: title(of: pill), origin: GroupOrigin(provenance.groups[pill.group]), selected: selected)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// The group's name, with the position of the pill for a group that has one in several.
    private func title(of pill: StagePill) -> String {
        let title = titles[pill.group] ?? friendly(pill.group)
        return layout.pills.filter { $0.group == pill.group }.count > 1 ? "\(title) · \(pill.position.title)" : title
    }

    private func outline(_ widget: WidgetConfiguration, frame: CGRect) -> some View {
        let id = widget.id
        let chosen = id == selected || selection.contains(id)
        let radius = resolveStyle([look.defaults, look.roleStyle(widget.role), widget.style]).cornerRadius ?? 0
        return RoundedRectangle(cornerRadius: radius + 3)
            .pixelBorder(chosen ? Color.accentColor : .white.opacity(id == hoveredWidget && drag.subject == nil ? 0.65 : 0),
                         style: StrokeStyle(lineWidth: chosen ? 2 : 1, dash: chosen ? [] : [3, 2]))
            .padding(-3)
            .frame(width: frame.width, height: frame.height)
            .position(x: frame.midX, y: frame.midY)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityLabel(names[id] ?? id)
            .accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { click(.widget(id, extending: false)) }
    }
}

/// A pill's handle: a tab above it with a dot in its origin's color and the group's name.
private struct PillHandle: View {
    let title: String
    let origin: GroupOrigin
    let selected: Bool

    var body: some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: 5, bottomLeadingRadius: 3, bottomTrailingRadius: 3, topTrailingRadius: 5)
        HStack(spacing: 4) {
            if selected {
                Circle().fill(.white).frame(width: 6, height: 6)
            } else {
                GroupOriginDot(origin: origin, size: 6)
            }
            Text(title).font(.system(size: 10, weight: .semibold)).lineLimit(1)
        }
        .padding(.horizontal, 7)
        .frame(height: 17)
        .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .background(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(SettingsPalette.group), in: shape)
        .overlay(shape.pixelBorder(selected ? .clear : origin.tint.opacity(0.55)))
        .shadow(color: .black.opacity(0.18), radius: 1.5, y: 0.5)
        .fixedSize()
    }
}

/// A small label on the wallpaper, readable on any picture.
private struct Tag: View {
    static let height: CGFloat = 13

    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 8.5, weight: .medium, design: .monospaced))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 4)
            .frame(height: Self.height)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 3))
            .fixedSize()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// What a drop would do, drawn as the pointer moves: the slot it lands in, the pill it joins, the widget it fuses with.
private struct DragCues: View {
    let layout: BarStageLayout
    let look: Configuration
    let titles: [String: String]
    let subject: GroupDragStateMachine.Subject
    let target: GroupDragStateMachine.Target?
    let dwell: GroupDragStateMachine.Dwell
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let moving = layout.moving(subject)
        let ready = dwell == .ready
        ZStack(alignment: .topLeading) {
            // The lifted item leaves a recess where it was.
            ForEach(Array(moving), id: \.self) { id in
                if let frame = layout.frames[id] {
                    RoundedRectangle(cornerRadius: 6).fill(SettingsPalette.stage.opacity(0.6))
                        .frame(width: frame.width + 2, height: frame.height + 2)
                        .position(x: frame.midX, y: frame.midY)
                }
            }
            switch target {
            case let .groupSlot(group, position, _)?:
                if let pill = layout.pills.first(where: { $0.group == group && $0.position == position }) {
                    let joining = sourceGroup != group
                    glow(pill.frame, radius: look.groups[group]?.style.cornerRadius ?? 0, strong: joining)
                    if joining { badge("Join “\(titles[group] ?? friendly(group))”", above: pill.frame) }
                }
            case let .widgetCenter(id, true, nil)?:
                if let frame = layout.frames[id] {
                    Capsule()
                        .fill(Color.accentColor.opacity(ready ? 0.16 : 0.05))
                        .overlay(Capsule().pixelBorder(Color.accentColor.opacity(ready ? 1 : 0.5), width: ready ? 2 : 1))
                        .frame(width: frame.width + 12, height: frame.height + 8)
                        .scaleEffect(ready && !reduceMotion ? 1.04 : 1)
                        .position(x: frame.midX, y: frame.midY)
                    if ready { badge("+ Group", above: frame.insetBy(dx: 0, dy: -4)) }
                }
            case let .groupMergeTarget(group, position)?:
                if let pill = layout.pills.first(where: { $0.group == group && $0.position == position }) {
                    glow(pill.frame, radius: look.groups[group]?.style.cornerRadius ?? 0, strong: ready)
                    if ready { badge("Merge into “\(titles[group] ?? friendly(group))”", above: pill.frame) }
                }
            case let .positionSlot(position, _)?:
                if case let .widget(_, source?, _) = subject {
                    badge("Break out of “\(titles[source] ?? friendly(source))”", above: layout.bar, x: insertionX ?? layout.region(for: position).midX)
                }
            default:
                EmptyView()
            }
            if let target, let bar = layout.insertion(for: target, moving: moving) {
                Capsule().fill(Color.accentColor)
                    .frame(width: bar.width, height: bar.height)
                    .shadow(color: Color.accentColor.opacity(0.6), radius: 3)
                    .position(x: bar.midX, y: bar.midY)
                    .transition(.opacity)
            }
            ForEach(layout.positions, id: \.self) { position in
                let region = layout.region(for: position)
                let chosen = target.flatMap(position(of:)) == position
                Text(position.title)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(chosen ? Color.accentColor : .secondary)
                    .frame(width: region.width - 4, height: region.height - 2)
                    .background(chosen ? Color.accentColor.opacity(0.15) : SettingsPalette.group.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
                    .position(x: region.midX, y: region.midY)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.26, dampingFraction: 0.72), value: target)
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.3, dampingFraction: 0.55), value: dwell)
        .accessibilityHidden(true)
    }

    private var sourceGroup: String? {
        if case let .widget(_, source, _) = subject { source } else { nil }
    }

    private var insertionX: CGFloat? {
        target.flatMap { layout.insertion(for: $0, moving: layout.moving(subject))?.midX }
    }

    private func position(of target: GroupDragStateMachine.Target) -> WidgetPosition? {
        switch target {
        case let .positionSlot(position, _), let .groupSlot(_, position, _), let .groupMergeTarget(_, position): position
        case let .widgetCenter(id, _, _): layout.widgets.first { $0.id == id }?.position
        case .outside: nil
        }
    }

    /// The pill a drop goes into, swelling a little and glowing.
    private func glow(_ frame: CGRect, radius: Double, strong: Bool) -> some View {
        RoundedRectangle(cornerRadius: radius + 4)
            .fill(Color.accentColor.opacity(strong ? 0.14 : 0.06))
            .overlay(RoundedRectangle(cornerRadius: radius + 4).pixelBorder(Color.accentColor.opacity(strong ? 1 : 0.55), width: strong ? 2 : 1))
            .frame(width: frame.width + 8, height: frame.height + 8)
            .scaleEffect(strong && !reduceMotion ? 1.03 : 1)
            .position(x: frame.midX, y: frame.midY)
    }

    private func badge(_ text: String, above frame: CGRect, x: CGFloat? = nil) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .frame(height: 17)
            .background(Color.accentColor, in: Capsule())
            .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
            .fixedSize()
            .position(x: min(max(x ?? frame.midX, 70), layout.size.width - 70), y: max(frame.minY - 11, 9))
            .transition(reduceMotion ? .opacity : .scale(scale: 0.8).combined(with: .opacity))
    }
}

/// The x a label of the stage belongs at, such as the middle of its widget.
private struct StageLabelAnchor: LayoutValueKey {
    static let defaultValue: CGFloat = 0
}

private extension View {
    func stageLabel(at x: CGFloat) -> some View { layoutValue(key: StageLabelAnchor.self, value: x) }
}

/// Lays labels out across the stage, each centered on its anchor and inside the stage. With `resolvesOverlaps`, a label
/// that would cover the one before it takes the next row, or, past the last row, moves along the row it overlaps least.
private struct StageLabelRow: Layout {
    var rows = 1
    var rowHeight: CGFloat = 0
    var resolvesOverlaps = true
    var spacing: CGFloat = 3

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let order = subviews.indices.sorted { subviews[$0][StageLabelAnchor.self] < subviews[$1][StageLabelAnchor.self] }
        func clamped(_ x: CGFloat, _ width: CGFloat) -> CGFloat { min(max(x, bounds.minX + 2), max(bounds.maxX - 2 - width, bounds.minX + 2)) }
        var placed: [[(index: Int, x: CGFloat)]] = Array(repeating: [], count: max(rows, 1))
        for index in order {
            let width = sizes[index].width
            let x = clamped(bounds.minX + subviews[index][StageLabelAnchor.self] - width / 2, width)
            guard resolvesOverlaps else {
                placed[0].append((index, x))
                continue
            }
            let ends = placed.map { row in row.last.map { $0.x + sizes[$0.index].width + spacing } ?? -.infinity }
            if let row = ends.firstIndex(where: { $0 <= x }) {
                placed[row].append((index, x))
            } else {
                let row = ends.indices.min { ends[$0] < ends[$1] }!
                placed[row].append((index, ends[row]))
            }
        }
        for (row, labels) in placed.enumerated() {
            // Labels pushed past the trailing edge push back the ones before them.
            var limit = bounds.maxX - 2
            var xs = labels.map(\.x)
            for position in labels.indices.reversed() where resolvesOverlaps {
                xs[position] = max(min(xs[position], limit - sizes[labels[position].index].width), bounds.minX + 2)
                limit = xs[position] - spacing
            }
            for (position, label) in labels.enumerated() {
                subviews[label.index].place(at: CGPoint(x: xs[position], y: bounds.minY + CGFloat(row) * rowHeight),
                                            anchor: .topLeading, proposal: ProposedViewSize(sizes[label.index]))
            }
        }
    }
}

/// X-Ray's key to the pills' outlines.
struct StageLegend: View {
    var body: some View {
        HStack(spacing: 9) {
            item(GroupOrigin(.user), "Your group")
            item(GroupOrigin(.theme(themeID: "", themeName: "", customized: false)), "Theme rule")
            item(GroupOrigin(.themeCatchAll(themeID: "", themeName: "", customized: false)), "Catch-all")
        }
        .font(.system(size: 9.5, weight: .medium))
        .padding(.horizontal, 7)
        .frame(height: 18)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().pixelBorder(SettingsPalette.groupBorder))
        .allowsHitTesting(false)
    }

    private func item(_ origin: GroupOrigin, _ title: String) -> some View {
        HStack(spacing: 4) {
            GroupOriginDot(origin: origin, size: 7)
            Text(title)
        }
    }
}

/// Springs up while several widgets are selected, to group them.
private struct SelectionDock: View {
    let count: Int
    let group: () -> Void
    let clear: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("\(count) widgets selected").font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary).fixedSize()
            Button(action: group) {
                HStack(spacing: 5) {
                    Image(systemName: WidgetGrouping.symbol)
                    Text("Group Together")
                    Text("⌘G").foregroundStyle(.white.opacity(0.7))
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            Button(action: clear) {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Clear the selection")
            .accessibilityLabel("Clear the selection")
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: 30)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().pixelBorder(SettingsPalette.groupBorder))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
    }
}

/// Stands for one pass of `BarPreview.body`. A new one means anything the stage's overlay draws may have changed; with
/// the same one, only the widgets' frames can have.
final class BarStageInputs {}

private struct BarPreviewInteraction<Content: View>: NSViewRepresentable {
    let inputs: BarStageInputs
    let session: WidgetDragSession
    let layout: BarStageLayout
    let names: [String: String]
    let titles: [String: String]
    let click: (BarStageClick) -> Void
    let rename: (String) -> Void
    let subject: (WidgetDragSession.Payload) -> GroupDragStateMachine.Subject?
    let drag: GroupDragController
    let perform: (GroupDragStateMachine.DropAction, GroupDragStateMachine.Subject) -> Void
    @ViewBuilder let content: () -> Content

    func makeNSView(context: Context) -> BarPreviewInteractionView {
        let view = BarPreviewInteractionView(rootView: AnyView(content()))
        view.registerForDraggedTypes([WidgetDragSourceView.pasteboardType])
        view.inputs = inputs
        view.layout = layout
        return view
    }

    func updateNSView(_ view: BarPreviewInteractionView, context: Context) {
        if view.inputs !== inputs || view.layout?.draws(like: layout) != true { view.rootView = AnyView(content()) }
        view.inputs = inputs
        view.session = session
        view.layout = layout
        view.names = names
        view.titles = titles
        view.click = click
        view.rename = rename
        view.subject = subject
        view.drag = drag
        view.perform = perform
    }
}

final class BarPreviewInteractionView: WidgetDragSourceView {
    var inputs: BarStageInputs?
    var session: WidgetDragSession?
    var layout: BarStageLayout?
    var names: [String: String] = [:]
    var titles: [String: String] = [:]
    var click: (BarStageClick) -> Void = { _ in }
    var rename: (String) -> Void = { _ in }
    var subject: (WidgetDragSession.Payload) -> GroupDragStateMachine.Subject? = { _ in nil }
    var drag: GroupDragController?
    var perform: (GroupDragStateMachine.DropAction, GroupDragStateMachine.Subject) -> Void = { _, _ in }
    /// What the mouse went down on: a widget, or a pill whose first widget stands for it.
    private var pressed: (widget: String, group: String?, frame: CGRect)?
    override var isFlipped: Bool { true }
    override var dragSession: WidgetDragSession? { session }
    override var dragWidgetID: String? { pressed?.widget }
    override var dragGroupID: String? { pressed?.group }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if let event = NSApp?.currentEvent, ![NSEvent.EventType.leftMouseDown, .leftMouseUp, .leftMouseDragged].contains(event.type) {
            return hit
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        let point = convert(event.locationInWindow, from: nil)
        let extending = !event.modifierFlags.intersection([.command, .shift]).isEmpty
        switch layout?.hit(point) ?? .nothing {
        case let .handle(pill), let .pill(pill):
            pressed = (pill.members[0], pill.group, pill.frame)
            name = titles[pill.group] ?? friendly(pill.group)
            if event.clickCount == 2 { rename(pill.group) } else { click(.group(pill.group)) }
        case let .widget(id):
            pressed = (id, nil, layout?.frames[id] ?? .zero)
            name = names[id] ?? id
            click(.widget(id, extending: extending))
        case .nothing:
            pressed = nil
            click(.bar)
        }
    }

    override func dragImage() -> NSImage { liftedSnapshot() ?? dragChip() }

    override func beginWidgetDrag(with item: NSDraggingItem, event: NSEvent) {
        // The lifted image starts where the item sits, so it picks up rather than appearing at the pointer.
        if let pressed, pressed.frame != .zero {
            let size = item.draggingFrame.size
            item.draggingFrame = NSRect(x: pressed.frame.midX - size.width / 2, y: pressed.frame.midY - size.height / 2,
                                        width: size.width, height: size.height)
        }
        super.beginWidgetDrag(with: item, event: event)
    }

    /// The pressed widget or pill as the window draws it, a little larger, with a shadow.
    private func liftedSnapshot() -> NSImage? {
        guard let pressed, pressed.frame != .zero, let content = window?.contentView else { return nil }
        let rect = convert(pressed.frame.insetBy(dx: -2, dy: -2), to: content).integral
        guard rect.width > 0, rect.height > 0, let snapshot = content.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        content.cacheDisplay(in: rect, to: snapshot)
        guard let cgImage = snapshot.cgImage else { return nil }
        let tile = NSImage(cgImage: cgImage, size: rect.size)
        let lift = BarEditDragSourceView.lift
        return NSImage(size: NSSize(width: rect.width * lift + 16, height: rect.height * lift + 16), flipped: false) { bounds in
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 6
            shadow.shadowOffset = NSSize(width: 0, height: -2)
            shadow.shadowColor = .black.withAlphaComponent(0.3)
            shadow.set()
            tile.draw(in: bounds.insetBy(dx: 8, dy: 8))
            return true
        }
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let payload = acceptedPayload(sender), hover(sender, payload: payload) else { return [] }
        return .move
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        guard let sender, let payload = acceptedPayload(sender) else { return }
        drag?.hovered(.outside, payload: payload) { nil }
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { acceptedPayload(sender) != nil }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let payload = acceptedPayload(sender), let session, let drag, hover(sender, payload: payload) else { return false }
        let drop = drag.drop(payload)
        session.end(payload)
        guard let drop else { return false }
        perform(drop.action, drop.subject)
        return true
    }

    /// Tells the drag where `sender` points; false when it carries nothing the stage knows.
    @discardableResult
    func hover(_ sender: any NSDraggingInfo, payload: WidgetDragSession.Payload) -> Bool {
        guard let layout, let drag, let subject = subject(payload) else { return false }
        let target = layout.target(for: subject, at: convert(sender.draggingLocation, from: nil))
        drag.hovered(target, payload: payload) { subject }
        return true
    }

    private func acceptedPayload(_ sender: any NSDraggingInfo) -> WidgetDragSession.Payload? {
        guard let source = sender.draggingSource as? WidgetDragSourceView,
              let data = sender.draggingPasteboard.data(forType: Self.pasteboardType) else { return nil }
        return session?.payload(from: data, source: source.dragSession)
    }
}
