import AppKit
import Darwin
import Foundation
import SwiftUI
import VaultyCore

extension VaultyAppInteractionSelfTest {
    @MainActor
    static func testDashboardWidgetPersistence() throws {
        let suiteName = "VaultyDashboardSelfTest.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw InteractionTestError.failed("could not create isolated dashboard defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let key = "widget-canvas"
        let layout = DashboardLayoutModel(defaults: defaults, key: key, legacyKey: "legacy-order")
        try checkApp(
            Set(layout.order) == Set(DashboardWidgetKind.allCases),
            "dashboard did not start with every widget"
        )

        layout.move(.localTools, toColumn: 2, row: 10)
        var tools = layout.placement(for: .localTools)
        try checkApp(tools.column == 2 && tools.row == 10, "dashboard widget did not move to an exact slot")

        layout.resize(.localTools, width: 4, height: 3)
        tools = layout.placement(for: .localTools)
        try checkApp(tools.width == 4 && tools.height == 3, "dashboard widget did not resize")
        try checkApp(tools.column == 0, "wide widget was not clamped inside the canvas")
        try checkApp(!hasDashboardOverlap(layout.placements), "dashboard collision resolution left overlapping widgets")

        let beforeCycle = layout.placement(for: .intention).span
        layout.cycleSize(of: .intention)
        try checkApp(
            layout.placement(for: .intention).span != beforeCycle,
            "dashboard resize handle cycle did not change size"
        )
        try checkApp(!hasDashboardOverlap(layout.placements), "size cycling created an overlap")

        let restored = DashboardLayoutModel(defaults: defaults, key: key, legacyKey: "legacy-order")
        try checkApp(
            restored.placement(for: .localTools) == tools,
            "dashboard position and size did not persist"
        )

        defaults.set(
            [DashboardWidgetKind.rhythm.rawValue, DashboardWidgetKind.localTools.rawValue, DashboardWidgetKind.intention.rawValue],
            forKey: "legacy-order"
        )
        let migrated = DashboardLayoutModel(
            defaults: defaults,
            key: "migrated-widget-canvas",
            legacyKey: "legacy-order"
        )
        try checkApp(migrated.order.first == .localTools, "legacy widget order did not migrate")
        try checkApp(!hasDashboardOverlap(migrated.placements), "migrated dashboard contains overlaps")

        struct OldLayout: Encodable {
            let version = 3
            let placements: [DashboardWidgetPlacement]
        }
        var oldPlacements = DashboardWidgetKind.allCases
            .filter { $0 != .filesFolders }.map(\.defaultPlacement)
        if let index = oldPlacements.firstIndex(where: { $0.kind == .learningGuide }) {
            oldPlacements[index].column = 0
            oldPlacements[index].row = 7
        }
        defaults.set(try JSONEncoder().encode(OldLayout(placements: oldPlacements)), forKey: "before-files-section")
        let withFiles = DashboardLayoutModel(defaults: defaults, key: "before-files-section", legacyKey: "unused")
        for placement in oldPlacements {
            try checkApp(withFiles.placement(for: placement.kind) == placement, "adding Files & Folders moved an existing widget")
        }
        try checkApp(withFiles.order.contains(.filesFolders), "existing layouts did not gain Files & Folders")
        try checkApp(!hasDashboardOverlap(withFiles.placements), "Files & Folders overlaps existing widgets")
        withFiles.move(.filesFolders, toColumn: 2, row: 12)
        let reloadedFiles = DashboardLayoutModel(defaults: defaults, key: "before-files-section", legacyKey: "unused")
        try checkApp(reloadedFiles.placement(for: .filesFolders) == withFiles.placement(for: .filesFolders), "Files & Folders position did not persist")
        print("PASS: Files & Folders migrates without moving existing widgets and persists its position")
        var retired = DashboardWidgetKind.rhythm.defaultPlacement
        retired.row = 30
        defaults.set(try JSONEncoder().encode(OldLayout(placements: layout.placements + [retired])), forKey: "retired-rhythm-layout")
        let withoutRhythm = DashboardLayoutModel(defaults: defaults, key: "retired-rhythm-layout", legacyKey: "unused")
        try checkApp(!withoutRhythm.order.contains(.rhythm) && !migrated.order.contains(.rhythm), "Rhythm survived saved-layout migration")
        try checkApp(withoutRhythm.placement(for: .localTools) == tools, "removing Rhythm reset other widget positions")
        try checkApp(!DashboardWidgetKind.allCases.contains(.rhythm), "Rhythm remains available after Reset")
        print("PASS: Rhythm removed from saved/default/legacy layouts without resetting other widgets")
        let oldShortForm = DashboardWidgetKind.shortFormProtection.defaultPlacement
        defaults.set(try JSONEncoder().encode(OldLayout(placements: layout.placements + [oldShortForm])), forKey: "combined-protection-layout")
        let combined = DashboardLayoutModel(defaults: defaults, key: "combined-protection-layout", legacyKey: "unused")
        try checkApp(!combined.order.contains(.shortFormProtection), "standalone short-form card survived migration")
        try checkApp(combined.placement(for: .youtubeProtection) == layout.placement(for: .youtubeProtection), "combining blockers moved YouTube")
        try checkApp(combined.placement(for: .localTools) == tools, "combining blockers reset other widgets")
        try checkApp(!DashboardWidgetKind.allCases.contains(.shortFormProtection), "standalone short-form card returned after Reset")
        print("PASS: short-form protection merged without resetting saved widget positions")

        restored.reset()
        try checkApp(
            restored.placements == DashboardWidgetKind.allCases.map(\.defaultPlacement),
            "dashboard reset did not restore default positions and sizes"
        )
        try testAutoGrowingToolsLayout()
    }

    @MainActor
    static func testAutoGrowingToolsLayout() throws {
        let suite = "VaultyToolsLayout.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw InteractionTestError.failed("could not create isolated Tools layouts")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let layout = DashboardLayoutModel(defaults: defaults)
        let saved = layout.placements
        let savedTools = layout.placement(for: .localTools)
        let tallRows = DashboardLayoutModel.maximumRows + 1
        let tall = DashboardPlacementEngine.presenting(saved, toolsRows: tallRows)
        let tallTools = tall.first { $0.kind == .localTools }
        try checkApp(tallTools?.height == tallRows && tallTools?.row == savedTools.row && tallTools?.column == savedTools.column,
                     "Tools height capped or changed the widget's anchor")
        try checkApp(tall.first { $0.kind == .filesFolders }?.row == savedTools.row + tallRows,
                     "Tools did not push the widget in its path below the new rows")
        try checkApp(tall.first { $0.kind == .learningGuide } == layout.placement(for: .learningGuide),
                     "Tools growth displaced a nonintersecting widget")
        try checkApp(!hasDashboardOverlap(tall), "Tools growth left overlapping placements")
        try checkApp(DashboardPlacementEngine.presenting(saved, toolsRows: 1) == saved,
                     "Tools did not shrink back to the saved canvas")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tools = LocalToolsManager(
            catalog: LocalToolCatalog(fileURL: directory.appendingPathComponent("tools.json")),
            defaults: [], supervisorExecutableURL: nil, startsStatusTimer: false, opensWhenReady: false,
            portProbe: { ports, completion in completion(Dictionary(uniqueKeysWithValues: ports.map { ($0, false) })) },
            openURL: { _ in false }
        )
        let canvasWidth: CGFloat = 760
        var toolsIdealHeight: CGFloat = 0
        var frames: [DashboardWidgetKind: CGRect] = [:]
        let root = ScrollView {
            DashboardWidgetCanvas(model: layout, reduceMotion: true) { kind in
                Group {
                    if kind == .localTools { LocalToolsWidget().environmentObject(tools) }
                    else { Color.clear }
                }
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(key: ToolsTestFramesKey.self, value: [kind: proxy.frame(in: .named("tools-test"))])
                    }
                }
            }
            .coordinateSpace(name: "tools-test")
            .onPreferenceChange(LocalToolsHeightKey.self) { toolsIdealHeight = $0 }
            .onPreferenceChange(ToolsTestFramesKey.self) { frames = $0 }
        }
        .environment(\.vaultyMaterialSnapshot, true)
        .frame(width: canvasWidth, height: 600)
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(x: 0, y: 0, width: canvasWidth, height: 600)

        func waitForLayout(_ predicate: () -> Bool) -> Bool {
            waitUntil(timeout: 2) {
                host.layoutSubtreeIfNeeded()
                return predicate()
            }
        }
        func addTool(_ index: Int) throws {
            try tools.add(LocalToolDefinition(
                name: "Fixture tool \(index)", detail: "Never launched", workingDirectory: directory.path,
                executablePath: "/usr/bin/true", arguments: [],
                links: [LocalToolLink(name: "Fixture", urlString: "http://127.0.0.1:19000")], expectedPorts: [19000]
            ))
        }
        func canvasFitsTools() -> Bool {
            guard let card = frames[.localTools], let neighbour = frames[.filesFolders] else { return false }
            return card.height + 1 >= toolsIdealHeight && neighbour.minY >= card.maxY
        }

        try checkApp(waitForLayout { toolsIdealHeight > 0 && canvasFitsTools() }, "empty Tools card did not lay out")
        let emptyHeight = toolsIdealHeight
        try addTool(1)
        try checkApp(waitForLayout { toolsIdealHeight > emptyHeight && canvasFitsTools() }, "first tool tile did not fit")
        let oneTile = toolsIdealHeight
        try addTool(2)
        try checkApp(waitForLayout { toolsIdealHeight > oneTile + 80 && canvasFitsTools() },
                     "second tile did not occupy its own row in the narrow Tools card")
        for index in 3...10 { try addTool(index) }
        try checkApp(waitForLayout { DashboardCanvasLayout.rows(fitting: toolsIdealHeight) > 4 && canvasFitsTools() },
                     "many tools did not expand the hosted canvas beyond four rows")
        let narrowHeight = toolsIdealHeight
        try checkApp(layout.placements == saved, "auto-growing Tools rewrote saved placements")
        func countScrollViews(in view: NSView) -> Int {
            view.subviews.reduce(view is NSScrollView ? 1 : 0) { $0 + countScrollViews(in: $1) }
        }
        try checkApp(countScrollViews(in: host) == 1, "Tools introduced a scroll view inside the dashboard scroller")

        layout.resize(.localTools, width: 4, height: savedTools.height)
        try checkApp(waitForLayout { toolsIdealHeight < narrowHeight * 0.7 && canvasFitsTools() },
                     "wide Tools card did not pack more than one tile per row")
        layout.isEditing = true
        for runtime in tools.tools { try tools.remove(runtime) }
        try checkApp(waitForLayout {
            abs(toolsIdealHeight - emptyHeight) < 1 && canvasFitsTools()
                && frames[.localTools]?.height == DashboardCanvasLayout.rect(for: savedTools, columnWidth: 1).height
        }, "removing tools did not return the arranged card to its saved height")
        print("PASS: Tools tiles wrap at narrow and wide sizes, expand the dashboard beyond four rows without overlap or nested scrolling, and shrink without changing saved geometry")
    }

    static func hasDashboardOverlap(_ placements: [DashboardWidgetPlacement]) -> Bool {
        for leftIndex in placements.indices {
            for rightIndex in placements.indices where rightIndex > leftIndex {
                let left = placements[leftIndex]
                let right = placements[rightIndex]
                let overlaps = left.column < right.column + right.width
                    && left.column + left.width > right.column
                    && left.row < right.row + right.height
                    && left.row + left.height > right.row
                if overlaps { return true }
            }
        }
        return false
    }

}

private struct ToolsTestFramesKey: PreferenceKey {
    static let defaultValue: [DashboardWidgetKind: CGRect] = [:]

    static func reduce(value: inout [DashboardWidgetKind: CGRect], nextValue: () -> [DashboardWidgetKind: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}
