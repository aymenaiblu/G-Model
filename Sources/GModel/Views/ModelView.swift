import SwiftUI
import SceneKit

/// The Model tab: view, level and rotate, cut and delete, measure, georeference and export a mesh or point cloud.
struct ModelView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var ws: WorkspaceState
    @EnvironmentObject var drawings: DrawingState
    @AppStorage("modelPanel") private var panel = "Orient"
    static let panels = ["Orient", "Edit", "Measure", "Geo", "Export"]

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HSplitView {
                viewport
                    .frame(minWidth: 480)
                inspector
                    .frame(minWidth: 300, idealWidth: 340, maxWidth: 420)
            }
            Divider()
            statusBar
        }
        .onAppear { openViewerItem() }
        .onChange(of: app.viewerItem) { openViewerItem() }
    }

    private func openViewerItem() {
        guard let item = app.viewerItem, item.url != ws.model?.source, !ws.loading else { return }
        ws.open(item.url)
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 10) {
            Menu {
                Button("Open File…") { ws.choose() }
                if !app.availableOutputs.isEmpty {
                    Divider()
                    ForEach(app.availableOutputs, id: \.url.path) { item in
                        Button(item.label) { app.viewerItem = item }
                    }
                }
            } label: {
                Label(ws.model?.source.lastPathComponent ?? "Open a model", systemImage: "folder")
            }
            .frame(maxWidth: 260)

            Divider().frame(height: 18)
            ForEach(ViewPreset.allCases) { p in
                Button { ws.setView(p) } label: { Text(p.rawValue).frame(minWidth: 34) }
                    .buttonStyle(.bordered)
                    .tint(ws.lastPreset == p ? Theme.accent : nil)
                    .help("\(p.rawValue) view")
            }
            Picker("", selection: $ws.orthographic) {
                Text("Perspective").tag(false)
                Text("Orthographic").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(width: 210)
            .help("Orthographic (parallel) projection keeps sizes true to scale, as in a drawing")
            Spacer()
            Menu {
                Picker("Background", selection: $ws.backdrop) {
                    ForEach(WorkspaceState.Backdrop.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Label("Background", systemImage: "circle.lefthalf.filled")
            }
            .frame(width: 130)
            .help("Background colour of the 3D view")
            if ws.backdrop == .custom {
                ColorPicker("", selection: $ws.backdropColor, supportsOpacity: false).labelsHidden().frame(width: 40)
            }
            Toggle("Axes", isOn: $ws.showAxes).toggleStyle(.button)
            Toggle("Grid", isOn: $ws.showGrid).toggleStyle(.button)
            Button { ws.undo() } label: { Image(systemName: "arrow.uturn.backward") }.disabled(!ws.canUndo).help("Undo (⌘Z)")
            Button { ws.redo() } label: { Image(systemName: "arrow.uturn.forward") }.disabled(!ws.canRedo).help("Redo (⇧⌘Z)")
            Button {
                ws.sendToDrawings(drawings) { app.selectedTab = 3 }
            } label: { Label("Plans & Sections", systemImage: "square.split.diagonal.2x2") }
                .disabled(ws.model == nil || ws.busy)
                .help("Send the levelled, scaled and cleaned model to Plans & Sections")
        }
        .disabled(ws.loading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    // MARK: Viewport

    private var viewport: some View {
        ZStack(alignment: .top) {
            ModelSceneHost(controller: ws.scene)
            if ws.model == nil && !ws.loading {
                VStack(spacing: 10) {
                    Image(systemName: "cube.transparent").font(.system(size: 44)).foregroundStyle(.secondary)
                    Text("Open a mesh (OBJ, PLY, USDZ, USD, STL, DAE) or a point cloud (PLY, E57, PTS, XYZ).").foregroundStyle(.secondary)
                    Button("Open File…") { ws.choose() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: NSColor(calibratedWhite: 0.11, alpha: 1)))
            }
            if ws.loading {
                ProgressView(ws.status).padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if ws.tool != .navigate {
                HStack(spacing: 10) {
                    Image(systemName: "hand.point.up.left").foregroundStyle(Theme.accent)
                    Text(ws.tool.prompt).font(.callout)
                    if (ws.tool == .path || ws.tool == .area) {
                        Button("Finish") { ws.finishPending() }
                            .keyboardShortcut(.return, modifiers: [])
                            .disabled(ws.pending.count < (ws.tool == .area ? 3 : 2))
                    }
                    if !ws.pending.isEmpty { Button("Undo Point") { ws.pending.removeLast(); ws.refreshOverlays() } }
                    Button("Done") { ws.tool = .navigate }.keyboardShortcut(.escape, modifiers: [])
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, 10)
            }
            if let e = ws.error {
                VStack {
                    Spacer()
                    HStack {
                        Label(e, systemImage: "exclamationmark.triangle").font(.callout)
                        Button("Dismiss") { ws.error = nil }
                    }
                    .padding(10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .padding(12)
                }
            }
        }
    }

    // MARK: Inspector

    private var inspector: some View {
        VStack(spacing: 0) {
            Picker("", selection: $panel) {
                ForEach(Self.panels, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch panel {
                    case "Edit": EditPanel()
                    case "Measure": MeasurePanel()
                    case "Geo": GeoPanel()
                    case "Export": ExportPanel()
                    default: OrientPanel()
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(ws.model == nil || ws.loading)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            if ws.busy { ProgressView().controlSize(.small) }
            Text(ws.status).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            Spacer()
            if let s = ws.stats {
                Text("\(ws.len(s.size.x)) × \(ws.len(s.size.y)) × \(ws.len(s.size.z))")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            Text(Credit.line).font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

/// Section header used in all panels.
struct PanelSection<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            if let s = subtitle { Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Orient

struct OrientPanel: View {
    @EnvironmentObject var ws: WorkspaceState
    @State private var customAxis = 2
    @State private var customDegrees = 0.0

    var body: some View {
        PanelSection(title: "Level", subtitle: "Put the floor or ground at Z = 0 with up along +Z.") {
            Button { ws.autoLevel() } label: { Label("Auto-level (largest floor/ground plane)", systemImage: "level") }
            Button { ws.tool = .levelPoints } label: { Label("Level from 3 points on the floor…", systemImage: "triangle") }
            Button { ws.autoSquare() } label: { Label("Square to the main walls", systemImage: "square.grid.3x3") }
            Button { ws.tool = .axisPoints } label: { Label("Align a wall with X (2 points)…", systemImage: "arrow.left.and.right") }
        }
        Divider()
        PanelSection(title: "Rotate", subtitle: "Turns the model about its centre. Red X, green Y and blue Z stay fixed.") {
            Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 6) {
                ForEach(0..<3, id: \.self) { axis in
                    GridRow {
                        Text(["X", "Y", "Z"][axis]).bold().foregroundStyle([Color.red, Color.green, Color.blue][axis])
                        ForEach([-90.0, -5, -1, 1, 5, 90], id: \.self) { d in
                            Button(d > 0 ? "+\(Int(d))°" : "\(Int(d))°") { ws.rotate(axis: axis, degrees: d) }
                                .controlSize(.small)
                        }
                    }
                }
            }
            HStack {
                Picker("", selection: $customAxis) {
                    Text("X").tag(0); Text("Y").tag(1); Text("Z").tag(2)
                }
                .pickerStyle(.segmented)
                .frame(width: 110)
                TextField("degrees", value: $customDegrees, format: .number.precision(.fractionLength(0...3)))
                    .frame(width: 70)
                Text("°")
                Button("Rotate") { ws.rotate(axis: customAxis, degrees: customDegrees) }.disabled(customDegrees == 0)
            }
        }
        Divider()
        PanelSection(title: "Position") {
            Button { ws.tool = .originPoint } label: { Label("Set origin at a picked point…", systemImage: "scope") }
            Button { ws.dropToGround() } label: { Label("Centre on origin, base at Z = 0", systemImage: "arrow.down.to.line") }
            Button(role: .destructive) { ws.resetPlacement() } label: { Label("Reset orientation and scale", systemImage: "arrow.counterclockwise") }
        }
        Divider()
        PanelSection(title: "Display") {
            if ws.model?.kind == .cloud {
                HStack { Text("Point size"); Slider(value: $ws.pointSize, in: 1...8) }
            } else {
                Toggle("Shaded (shows surface relief)", isOn: $ws.shaded)
                if ws.model?.hasTexture == true {
                    Toggle("Flip texture vertically", isOn: $ws.flipTextureV)
                        .help("Only if the photo texture looks scrambled")
                }
            }
        }
    }
}

// MARK: - Edit

struct EditPanel: View {
    @EnvironmentObject var ws: WorkspaceState

    var body: some View {
        PanelSection(title: "Lasso", subtitle: "Draw around unwanted parts (trees, people, neighbouring buildings). Everything inside the outline is affected, through the whole depth, so use the Top, Front or side views.") {
            Picker("Inside the lasso", selection: $ws.lassoKeep) {
                Text("Delete").tag(false)
                Text("Keep (delete outside)").tag(true)
            }
            .pickerStyle(.segmented)
            Button {
                ws.tool = ws.tool == .lasso ? .navigate : .lasso
            } label: {
                Label(ws.tool == .lasso ? "Stop lasso (orbit again)" : "Start lasso", systemImage: "lasso")
            }
            .buttonStyle(.borderedProminent)
        }
        Divider()
        PanelSection(title: "Crop box", subtitle: "Box in model coordinates (after levelling).") {
            Toggle("Show crop box", isOn: $ws.crop)
            if ws.crop {
                ForEach(0..<3, id: \.self) { k in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(["X", "Y", "Z"][k]): \(String(format: "%.2f", ws.cropLo[k])) to \(String(format: "%.2f", ws.cropHi[k])) \(ws.unit)")
                            .font(.caption).monospacedDigit()
                        Slider(value: Binding(get: { ws.cropLo[k] }, set: { ws.cropLo[k] = min($0, ws.cropHi[k]) }),
                               in: ws.cropRange.lo[k]...max(ws.cropRange.lo[k] + 1e-6, ws.cropRange.hi[k]))
                        Slider(value: Binding(get: { ws.cropHi[k] }, set: { ws.cropHi[k] = max($0, ws.cropLo[k]) }),
                               in: ws.cropRange.lo[k]...max(ws.cropRange.lo[k] + 1e-6, ws.cropRange.hi[k]))
                    }
                }
                HStack {
                    Button("Keep inside") { ws.applyCrop(keepInside: true) }
                    Button("Delete inside") { ws.applyCrop(keepInside: false) }
                }
            }
        }
        Divider()
        PanelSection(title: "Deleted parts") {
            Text(ws.deletedCount == 0 ? "Nothing deleted." : "\(ws.deletedCount.formatted()) \(ws.model?.kind == .mesh ? "vertices" : "points") deleted. Deleting never changes your original file.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("Undo") { ws.undo() }.disabled(!ws.canUndo)
                Button("Redo") { ws.redo() }.disabled(!ws.canRedo)
                Button("Restore all") { ws.restoreDeleted() }.disabled(ws.deletedCount == 0)
            }
            Button { ws.saveSidecar() } label: { Label("Save edits", systemImage: "square.and.arrow.down") }
                .help("Saves orientation, scale, deletions, measurements and georeference next to the model; they come back when you open it again.")
        }
    }
}

// MARK: - Measure

struct MeasurePanel: View {
    @EnvironmentObject var ws: WorkspaceState
    @State private var realLength: [UUID: Double] = [:]

    private func toolButton(_ t: WorkTool, _ title: String, _ icon: String) -> some View {
        Button { ws.tool = ws.tool == t ? .navigate : t } label: { Label(title, systemImage: icon).frame(maxWidth: .infinity) }
            .buttonStyle(.bordered)
            .tint(ws.tool == t ? Theme.accent : nil)
    }

    var body: some View {
        PanelSection(title: "Measure", subtitle: "Click on the model. Results follow every rotation and scale change.") {
            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow { toolButton(.point, "Point", "mappin"); toolButton(.distance, "Distance", "ruler") }
                GridRow { toolButton(.path, "Path", "point.topleft.down.to.point.bottomright.curvepath"); toolButton(.area, "Area", "skew") }
            }
        }
        Divider()
        PanelSection(title: "Scale", subtitle: ws.metres ? "The model is in metres; values are shown in the unit chosen below." : "Images alone give no real size. Measure a distance you know (a door, a tape on site) and type its real length below, or use control points in Geo.") {
            Toggle("The model is already in metres", isOn: $ws.metres)
            Picker("Show lengths in", selection: $ws.displayUnit) {
                ForEach(LengthUnit.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(!ws.metres)
        }
        if let s = ws.stats {
            Divider()
            PanelSection(title: "Model") {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                    row("Size X × Y", "\(ws.len(s.size.x)) × \(ws.len(s.size.y))")
                    row("Height (Z)", "\(ws.len(s.size.z))  (\(ws.len(s.minZ)) to \(ws.len(s.maxZ)))")
                    row("Plan box area", ws.areaText(s.size.x * s.size.y))
                    if let a = s.surfaceArea { row("Surface area", ws.areaText(a)) }
                    row(ws.model?.kind == .mesh ? "Vertices / faces" : "Points", ws.model?.kind == .mesh ? "\(s.vertices.formatted()) / \(s.faces.formatted())" : s.vertices.formatted())
                }
                .font(.callout)
            }
        }
        Divider()
        PanelSection(title: "Measurements") {
            if ws.measurements.isEmpty {
                Text("None yet.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(ws.measurements) { m in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        TextField("Name", text: Binding(get: { m.name }, set: { ws.rename(m.id, $0) }))
                            .textFieldStyle(.plain).font(.callout.bold())
                        Spacer()
                        Text(ws.shortLabel(m)).font(.callout).monospacedDigit()
                        Button { ws.deleteMeasurement(m.id) } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                    }
                    if ws.selectedMeasurement == m.id {
                        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 2) {
                            ForEach(Array(ws.lines(for: m).enumerated()), id: \.offset) { _, l in row(l.0, l.1) }
                        }
                        .font(.caption)
                        if m.kind == .distance || m.kind == .polyline {
                            HStack {
                                Text("Real length").font(.caption)
                                TextField("m", value: Binding(get: { realLength[m.id] }, set: { realLength[m.id] = $0 }),
                                          format: .number.precision(.fractionLength(0...4)))
                                    .frame(width: 80)
                                Text("m").font(.caption)
                                Button("Set scale") { if let v = realLength[m.id] { ws.setRealLength(m.id, metresValue: v) } }
                                    .disabled((realLength[m.id] ?? 0) <= 0)
                            }
                        }
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(ws.selectedMeasurement == m.id ? Theme.accent.opacity(0.12) : Color.secondary.opacity(0.06)))
                .contentShape(Rectangle())
                .onTapGesture { ws.selectedMeasurement = m.id }
            }
        }
    }

    @ViewBuilder private func row(_ a: String, _ b: String) -> some View {
        GridRow {
            Text(a).foregroundStyle(.secondary)
            Text(b).monospacedDigit().textSelection(.enabled)
        }
    }
}

// MARK: - Export

struct ExportPanel: View {
    @EnvironmentObject var ws: WorkspaceState

    var body: some View {
        PanelSection(title: "Formats", subtitle: "Written with the current orientation, scale and deletions. Your original file is not changed. A method report (PDF and HTML, with views, history, measurements and georeference) is always included.") {
            ForEach(ExportFormat.allCases) { f in
                let unavailable = f.meshOnly && ws.model?.kind != .mesh
                Toggle(isOn: Binding(get: { ws.formats.contains(f) && !unavailable },
                                     set: { on in if on { ws.formats.insert(f) } else { ws.formats.remove(f) } })) {
                    Text(f.rawValue).font(.callout)
                }
                .disabled(unavailable)
            }
        }
        Divider()
        PanelSection(title: "GLB for the web", subtitle: "GitHub's browser upload accepts files up to 25 MB. Textures are compressed first; the mesh is simplified only if it still does not fit.") {
            HStack {
                Text("Target size")
                Slider(value: $ws.glbBudgetMB, in: 5...24, step: 1)
                Text("\(Int(ws.glbBudgetMB)) MB").monospacedDigit().frame(width: 48)
            }
            Picker("Largest texture", selection: $ws.glbMaxTexture) {
                Text("4096 px").tag(4096); Text("2048 px").tag(2048); Text("1024 px").tag(1024)
            }
        }
        if ws.model?.kind == .mesh {
            Divider()
            PanelSection(title: "Point clouds from the mesh", subtitle: "E57 and XYZ sample the mesh surface evenly and take colours from the texture.") {
                Picker("Points", selection: $ws.cloudFromMeshPoints) {
                    Text("1 million").tag(1_000_000); Text("2 million").tag(2_000_000); Text("5 million").tag(5_000_000)
                }
            }
        }
        Divider()
        PanelSection(title: "Coordinates", subtitle: "Applies to PLY, E57, XYZ and DXF. GLB, OBJ, STL and USDZ stay in model coordinates; GLB carries the georeference for Cesium. Original file coordinates keep a scanner or survey file's own system (deletions apply, rotation and scale do not)." + (ws.geo == nil ? " UTM and east-north-up need a georeference (Geo)." : "")) {
            Picker("", selection: $ws.coordinates) {
                ForEach(CoordinateChoice.allCases) { c in
                    Text(c.rawValue).tag(c).foregroundStyle(c.needsGeoreference && ws.geo == nil ? Color.secondary : Color.primary)
                }
            }
            .labelsHidden()
            if !ws.metres { Label("The model is not scaled yet: exports are in model units.", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
        }
        Divider()
        HStack {
            Button { ws.chooseExportFolder() } label: { Label("Export…", systemImage: "square.and.arrow.up") }
                .buttonStyle(.borderedProminent)
                .disabled(ws.busy || ws.formats.isEmpty)
                .keyboardShortcut("e", modifiers: .command)
            if ws.lastExportFolder != nil && !ws.busy { Button("Show in Finder") { ws.revealExport() } }
            if let r = ws.lastReport, !ws.busy {
                Button("Open Report") { NSWorkspace.shared.open(r) }
                Button("Word Report") { NSWorkspace.shared.open(r.deletingPathExtension().appendingPathExtension("docx")) }
            }
        }
        if !ws.exportLog.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(ws.exportLog.enumerated()), id: \.offset) { _, l in
                    Text(l).font(.caption).foregroundStyle(l.hasPrefix("ERROR") ? Color.red : Color.secondary).textSelection(.enabled)
                }
            }
        }
    }
}
