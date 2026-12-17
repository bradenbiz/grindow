import SwiftUI

/// The main grid configuration view where users arrange their Spaces in a 2D grid,
/// rename Spaces, switch to any Space, or add new regular Desktops.
struct GridConfigView: View {
    @ObservedObject var spaceManager: SpaceManager
    @ObservedObject var spaceGrid: SpaceGrid
    @ObservedObject var settings: AppSettings

    @State private var draggedSpace: UInt64?
    @State private var hoveredCell: GridPosition?
    @State private var renamingSpaceID: UInt64?
    @State private var renameText: String = ""

    var body: some View {
        VStack(spacing: 16) {
            headerSection
            if spaceManager.displays.count > 1 {
                Picker("Display", selection: Binding(
                    get: { spaceManager.selectedDisplayID },
                    set: { spaceManager.selectDisplay($0) }
                )) {
                    ForEach(spaceManager.displays) { display in
                        Text(display.name).tag(display.id)
                    }
                }
                .frame(maxWidth: 280)
            }
            gridDimensionControls
            gridView
            if let error = spaceManager.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            legendSection
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(minWidth: 540, minHeight: 480)
        .alert(
            "Rename Space",
            isPresented: Binding(
                get: { renamingSpaceID != nil },
                set: { if !$0 { renamingSpaceID = nil } }
            )
        ) {
            TextField("Name", text: $renameText)
            Button("Save") { commitRename() }
            Button("Cancel", role: .cancel) {
                renamingSpaceID = nil
                renameText = ""
            }
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(spacing: 4) {
            Text("Space Grid Layout")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Drag Spaces to arrange your 2D grid. Double-click to switch, right-click to rename.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Dimension Controls

    private var gridDimensionControls: some View {
        HStack(spacing: 14) {
            HStack(spacing: 6) {
                Text("Rows")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Stepper("\(settings.gridRows)", value: $settings.gridRows, in: 1...6)
                    .frame(width: 72)
            }

            HStack(spacing: 6) {
                Text("Columns")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Stepper("\(settings.gridColumns)", value: $settings.gridColumns, in: 1...9)
                    .frame(width: 72)
            }

            Spacer()

            Button(action: { spaceManager.addDesktop() }) {
                HStack(spacing: 5) {
                    if spaceManager.isAddingDesktop {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "plus")
                    }
                    Text("New Desktop")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(spaceManager.isAddingDesktop)

            Button("Auto-Arrange") {
                autoArrangeSpaces()
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - Grid

    private var gridView: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 6) {
                ForEach(0..<spaceGrid.rows, id: \.self) { row in
                    HStack(spacing: 6) {
                        ForEach(0..<spaceGrid.columns, id: \.self) { col in
                            gridCell(row: row, col: col)
                        }
                    }
                }
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func gridCell(row: Int, col: Int) -> some View {
        let position = GridPosition(row: row, column: col)
        let spaceID = spaceGrid.spaceID(at: position)
        let isCurrentSpace = spaceID != nil && spaceID == spaceManager.activeSpaceID
        let spaceInfo = spaceID.flatMap { id in spaceManager.spaces.first(where: { $0.id == id }) }
        let isHovered = hoveredCell == position

        return ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(cellBackgroundColor(isCurrentSpace: isCurrentSpace, hasSpace: spaceID != nil, isHovered: isHovered))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            borderColor(isCurrentSpace: isCurrentSpace, isHovered: isHovered, hasSpace: spaceID != nil),
                            style: spaceID != nil || isHovered
                                ? StrokeStyle(lineWidth: isCurrentSpace || isHovered ? 2 : 1)
                                : StrokeStyle(lineWidth: 1, dash: [4, 3])
                        )
                )

            if let info = spaceInfo {
                VStack(spacing: 5) {
                    Image(systemName: info.type == .fullscreen ? "arrow.up.left.and.arrow.down.right" : "desktopcomputer")
                        .font(.system(size: info.type == .fullscreen ? 15 : 18, weight: .medium))
                        .foregroundStyle(isCurrentSpace ? Color.white : (info.type == .fullscreen ? Color.accentColor : Color.primary))

                    Text(info.label)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .truncationMode(.tail)
                        .foregroundStyle(isCurrentSpace ? Color.white : Color.primary)
                        .padding(.horizontal, 4)

                    Text(subtitle(for: info))
                        .font(.system(size: 10))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .foregroundStyle(isCurrentSpace ? Color.white.opacity(0.78) : Color.secondary)
                }
            } else {
                Button(action: { spaceManager.addDesktop() }) {
                    VStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("Empty")
                            .font(.caption2)
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .buttonStyle(.plain)
                .disabled(spaceManager.isAddingDesktop)
                .help("Click to create a new Desktop, or drop a Space here")
            }
        }
        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 68, maxHeight: .infinity)
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onTapGesture(count: 2) {
            if let id = spaceID {
                spaceManager.switchToSpace(id: id)
            }
        }
        .onDrop(of: [.plainText], isTargeted: Binding(
            get: { hoveredCell == position },
            set: { if $0 { hoveredCell = position } else if hoveredCell == position { hoveredCell = nil } }
        )) { providers in
            handleDrop(providers: providers, at: position)
        }
        .onDrag {
            if let id = spaceID {
                draggedSpace = id
                return NSItemProvider(object: "\(id)" as NSString)
            }
            return NSItemProvider()
        }
        .contextMenu {
            if let id = spaceID {
                Button("Switch to Space") {
                    spaceManager.switchToSpace(id: id)
                }
                Divider()
                Button("Rename…") { beginRename(spaceID: id) }
                if settings.customName(forSpaceID: id) != nil {
                    Button("Reset to Default Name") {
                        settings.setCustomName(nil, forSpaceID: id)
                        spaceManager.refreshSpaces()
                        spaceManager.onChange?()
                    }
                }
            } else {
                Button("New Desktop") {
                    spaceManager.addDesktop()
                }
            }
        }
        .help(spaceInfo?.label ?? "Empty slot (\(row + 1), \(col + 1))")
    }

    private func subtitle(for info: SpaceInfo) -> String {
        if info.type == .fullscreen { return "Full Screen" }
        return settings.customName(forSpaceID: info.id) != nil ? "Desktop \(info.number)" : "Desktop"
    }

    private func beginRename(spaceID: UInt64) {
        renameText = settings.customName(forSpaceID: spaceID)
            ?? spaceManager.spaces.first(where: { $0.id == spaceID })?.label
            ?? ""
        renamingSpaceID = spaceID
    }

    private func commitRename() {
        guard let id = renamingSpaceID else { return }
        settings.setCustomName(renameText, forSpaceID: id)
        renamingSpaceID = nil
        renameText = ""
        spaceManager.refreshSpaces()
        spaceManager.onChange?()
    }

    private func cellBackgroundColor(isCurrentSpace: Bool, hasSpace: Bool, isHovered: Bool) -> Color {
        if isCurrentSpace { return Color.accentColor }
        if isHovered { return Color.accentColor.opacity(0.18) }
        if hasSpace { return Color(nsColor: .controlColor) }
        return Color.primary.opacity(0.02)
    }

    private func borderColor(isCurrentSpace: Bool, isHovered: Bool, hasSpace: Bool) -> Color {
        if isCurrentSpace || isHovered { return Color.accentColor }
        return Color.primary.opacity(hasSpace ? 0.14 : 0.10)
    }

    // MARK: - Legend

    private var legendSection: some View {
        HStack(spacing: 16) {
            legendItem(color: .accentColor, label: "Active Space")
            legendItem(color: Color(nsColor: .controlColor), label: "Assigned Space")
            legendItem(color: Color(nsColor: .controlBackgroundColor), label: "Empty Slot")

            Spacer()

            Text("\(spaceManager.spaces.count) spaces on display")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func legendItem(color: Color, label: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 3)
                .fill(color)
                .frame(width: 11, height: 11)
                .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.primary.opacity(0.2)))
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Actions

    private func autoArrangeSpaces() {
        let spaceIDs = spaceManager.spaces.map { $0.id }
        spaceGrid.arrange(spaceIDs: spaceIDs, rows: settings.gridRows, columns: settings.gridColumns)
        let activeID = spaceManager.getActiveSpaceID()
        spaceGrid.updateCurrentPosition(forSpaceID: activeID)
        settings.saveLayout(spaceGrid.grid, for: spaceManager.selectedDisplayID, autoArrange: true)
        spaceManager.onChange?()
    }

    private func handleDrop(providers: [NSItemProvider], at position: GridPosition) -> Bool {
        guard let provider = providers.first else { return false }
        let displayID = spaceManager.selectedDisplayID
        provider.loadItem(forTypeIdentifier: "public.plain-text", options: nil) { item, _ in
            guard let data = item as? Data,
                  let text = String(data: data, encoding: .utf8),
                  let sourceID = UInt64(text) else { return }

            DispatchQueue.main.async {
                guard spaceManager.selectedDisplayID == displayID else { return }
                for r in 0..<spaceGrid.rows {
                    for c in 0..<spaceGrid.columns {
                        let pos = GridPosition(row: r, column: c)
                        if spaceGrid.spaceID(at: pos) == sourceID {
                            spaceGrid.moveSpace(from: pos, to: position)
                            settings.saveLayout(spaceGrid.grid, for: spaceManager.selectedDisplayID)
                            spaceManager.onChange?()
                            return
                        }
                    }
                }
            }
        }
        return true
    }
}
