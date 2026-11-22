import SwiftUI

struct LocalToolsWidget: View {
    @EnvironmentObject private var manager: LocalToolsManager


    var body: some View {
        GlassCard(cornerRadius: 24, tint: Tideglass.signal) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("TOOLS")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .tracking(1.6)
                            .foregroundStyle(Tideglass.signal)
                        Text("Start and own local workspaces")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Tideglass.muted)
                    }
                    Spacer()
                    Button {
                        manager.isPresentingAddTool = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(GlassButtonStyle(tint: Tideglass.signal))
                    .help("Add local tool")
                    .accessibilityLabel("Add local tool")
                    .accessibilityIdentifier("add-local-tool")

                    Button {
                        manager.isPresentingManager = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .buttonStyle(GlassButtonStyle(tint: Tideglass.muted))
                    .help("Manage local tools")
                    .accessibilityLabel("Manage local tools")
                    .accessibilityIdentifier("manage-local-tools")
                }

                CaffeinateControl(controller: manager.caffeinate)
                Divider().overlay(Tideglass.line)
                DictationControl(controller: manager.dictation)
                Divider().overlay(Tideglass.line)


                if manager.tools.isEmpty {
                    Text("Add a command, local link, and expected port.")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Tideglass.muted)
                } else {
                    LocalToolTileGrid {
                        ForEach(manager.tools) { runtime in
                            LocalToolCompactRow(runtime: runtime)
                                .padding(12)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                .background(Tideglass.line, in: RoundedRectangle(cornerRadius: 14))
                        }
                    }
                }
            }
            .padding(18)
            // Measure at the widget's actual width, independently of the height
            // the dashboard currently assigns. Never compress away tool rows.
            .fixedSize(horizontal: false, vertical: true)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: LocalToolsHeightKey.self, value: proxy.size.height)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }

        .sheet(isPresented: $manager.isPresentingManager) {
            LocalToolsManagerView()
                .environmentObject(manager)
        }
        .sheet(isPresented: $manager.isPresentingAddTool) {
            AddLocalToolView()
                .environmentObject(manager)
        }
    }
}

struct LocalToolsHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Measure every tile up front, so the outer dashboard can scroll to the very
/// last row. A row grows to fit its tallest tile (including status/actions).
private struct LocalToolTileGrid: Layout {
    private static let spacing: CGFloat = 12
    private static let minimumTileWidth: CGFloat = 270

    private static func columnCount(for width: CGFloat) -> Int {
        max(1, Int((width + spacing) / (minimumTileWidth + spacing)))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let proposedWidth = proposal.width ?? Self.minimumTileWidth
        let width = proposedWidth.isFinite ? max(0, proposedWidth) : Self.minimumTileWidth
        let grid = metrics(width: width, subviews: subviews)
        let height = grid.heights.reduce(0, +) + CGFloat(max(0, grid.heights.count - 1)) * Self.spacing
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let grid = metrics(width: bounds.width, subviews: subviews)
        var y = bounds.minY
        for (row, height) in grid.heights.enumerated() {
            for column in 0..<min(grid.columns, subviews.count - row * grid.columns) {
                subviews[row * grid.columns + column].place(
                    at: CGPoint(x: bounds.minX + CGFloat(column) * (grid.tileWidth + Self.spacing), y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: grid.tileWidth, height: height)
                )
            }
            y += height + Self.spacing
        }
    }

    private func metrics(width: CGFloat, subviews: Subviews) -> (columns: Int, tileWidth: CGFloat, heights: [CGFloat]) {
        let columns = Self.columnCount(for: width)
        let tileWidth = max(0, (width - CGFloat(columns - 1) * Self.spacing) / CGFloat(columns))
        let tileProposal = ProposedViewSize(width: tileWidth, height: nil)
        let heights = stride(from: 0, to: subviews.count, by: columns).map { start in
            (start..<min(start + columns, subviews.count)).map {
                subviews[$0].sizeThatFits(tileProposal).height
            }.max() ?? 0
        }
        return (columns, tileWidth, heights)
    }
}
