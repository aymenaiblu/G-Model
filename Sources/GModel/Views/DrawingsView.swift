import SwiftUI
import simd

/// Plans & Sections: plan cuts and section lines A–A′ with what lies below or beyond shown faded, zoom and pan,
/// dimensions, levels and notes in mm, cm or m, and exports to PDF (at scale), PNG, DXF and SVG.
struct DrawingsView: View {
    @EnvironmentObject var d: DrawingState
    @State private var pdfScale = 50
    @State private var pdfPaper = 1

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HSplitView {
                inspector.frame(minWidth: 270, idealWidth: 300, maxWidth: 360)
                ZStack(alignment: .top) {
                    DrawingCanvasHost(controller: d.canvas)
                    if d.cut != nil { tools.padding(.top, 10) }
                    if d.loading || d.working {
                        ProgressView().controlSize(.small).padding(8).background(.regularMaterial, in: Capsule())
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing).padding(12)
                    }
                }
                .frame(minWidth: 500)
            }
            Divider()
            statusBar
        }
    }

    // MARK: Toolbar: source, cuts, view, export

    private var toolbar: some View {
        HStack(spacing: 8) {
            Menu {
                Button("Open File…") { d.choose() }
                Text("Or use Model › Send to Plans & Sections").font(.caption)
            } label: { Label(d.sourceName.isEmpty ? "Open" : d.sourceName, systemImage: "folder") }
                .frame(maxWidth: 200)
            Divider().frame(height: 18)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(d.cuts) { c in
                        Button { d.select(c.id) } label: {
                            Label(c.name, systemImage: c.kind == .plan ? "square.split.bottomrightquarter" : "line.diagonal")
                                .font(.callout)
                        }
                        .buttonStyle(.bordered)
                        .tint(d.current == c.id ? Theme.accent : nil)
                        .contextMenu { Button("Delete \(c.name)") { d.deleteCut(c.id) } }
                    }
                    Button { d.addPlan() } label: { Image(systemName: "plus") }.help("New plan cut").disabled(d.P.isEmpty)
                }
            }
            Spacer()
            Button { d.canvas.fit() } label: { Label("Fit", systemImage: "arrow.up.left.and.arrow.down.right") }
                .help("Fit the whole drawing in the window").disabled(d.cut == nil)
            Button { d.canvas.zoomCentered(1 / 1.4) } label: { Image(systemName: "minus.magnifyingglass") }.disabled(d.cut == nil)
            Text("\(Int((d.canvas.scale / max(d.canvas.fitScale, 1e-9)) * 100)) %").font(.caption).monospacedDigit().frame(width: 48)
            Button { d.canvas.zoomCentered(1.4) } label: { Image(systemName: "plus.magnifyingglass") }.disabled(d.cut == nil)
            Menu {
                Section("PDF at scale") {
                    Picker("Paper", selection: $pdfPaper) {
                        ForEach(0..<DrawingExport.papers.count, id: \.self) { Text(DrawingExport.papers[$0].0).tag($0) }
                    }
                    Picker("Scale", selection: $pdfScale) {
                        Text("Fit to page").tag(0)
                        ForEach(DrawingExport.scales, id: \.self) { Text("1:\($0)").tag($0) }
                    }
                    Button("Export PDF…") { d.exportPDF(denominator: pdfScale == 0 || !d.isMetric ? nil : pdfScale, paper: DrawingExport.papers[pdfPaper].1) }
                }
                Button("Export PNG Image…") { d.exportPNG() }
                Button("Export DXF (AutoCAD, ArchiCAD)…") { d.exportDXF() }
                Button("Export SVG…") { d.exportSVG() }
            } label: { Label("Export", systemImage: "square.and.arrow.up") }
                .frame(width: 110)
                .disabled(d.cut == nil)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    /// Floating tool palette over the canvas (like a CAD tool bar).
    private var tools: some View {
        HStack(spacing: 2) {
            ForEach(DrawTool.allCases) { t in
                if t != .sectionLine || d.cut?.kind == .plan {
                    Button { d.tool = t } label: {
                        VStack(spacing: 2) {
                            Image(systemName: t.icon).font(.system(size: 14))
                            Text(t == .select ? "Select" : t.rawValue).font(.system(size: 9))
                        }
                        .frame(width: 62, height: 40)
                        .background(RoundedRectangle(cornerRadius: 8).fill(d.tool == t ? Theme.accent : Color.clear))
                        .foregroundStyle(d.tool == t ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                    .help(t.hint)
                }
            }
        }
        .padding(4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            Text(d.tool.hint).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            if let c = d.cursor, let cut = d.cut {
                Text(cut.kind == .plan ? "X \(d.length(c.x))  Y \(d.length(c.y))" : "from A \(d.length(c.x))  level \(d.level(c.y))")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(d.status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Text(Credit.line).font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    // MARK: Inspector

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if d.P.isEmpty {
                    PanelSection(title: "Plans & Sections", subtitle: "Open a point cloud or mesh here, or in the Model tab level, scale and clean the model first and choose Send to Plans & Sections.") {
                        Button("Open File…") { d.choose() }
                        if let e = d.error { Text(e).font(.caption).foregroundStyle(.red) }
                    }
                } else {
                    cutSection
                    Divider()
                    viewSection
                    Divider()
                    unitsSection
                    Divider()
                    annotationSection
                    if !d.fromModelTab {
                        Divider()
                        orientationSection
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var cutSection: some View {
        if let c = d.cut {
            let lo = Double(d.bmin.z), hi = Double(d.bmax.z)
            PanelSection(title: c.kind == .plan ? "Plan cut" : "Section \(c.name)",
                         subtitle: c.kind == .plan ? "Everything below the cut, down to the depth, is shown faded. Draw section lines here with the Section line tool."
                                                   : "Looks across the line from \(c.name.prefix(1)) to \(c.name.prefix(1))′; what lies beyond, up to the depth, is shown faded.") {
                if c.kind == .plan {
                    Text("Cut height \(d.level(c.height))").font(.callout)
                    Slider(value: Binding(get: { c.height }, set: { v in d.updateCut { $0.height = v } }), in: lo...max(hi, lo + 1e-6))
                }
                Text("Depth \(d.length(c.depth))").font(.callout)
                Slider(value: Binding(get: { c.depth }, set: { v in d.updateCut { $0.depth = v } }), in: (d.extent * 0.005)...max(d.extent * 1.5, 1e-3))
                Text("Cut thickness \(d.length(c.thickness))").font(.callout)
                Slider(value: Binding(get: { c.thickness }, set: { v in d.updateCut { $0.thickness = v } }), in: (d.extent * 0.0005)...max(d.extent * 0.05, 1e-4))
                if c.kind == .section {
                    HStack {
                        Button { d.updateCut { $0.flip.toggle() } } label: { Label("Flip direction", systemImage: "arrow.left.arrow.right") }
                        Text("Length \(d.length(c.length))").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var viewSection: some View {
        PanelSection(title: "View") {
            Picker("Colour beyond", selection: $d.style.colour) {
                ForEach(SectionColour.allCases) { Text($0.rawValue).tag($0) }
            }
            HStack { Text("Opacity").font(.callout); Slider(value: $d.style.opacity, in: 0.05...1) }
            Picker("Point size", selection: $d.style.pointSize) { Text("1 px").tag(1); Text("2 px").tag(2); Text("3 px").tag(3) }
                .pickerStyle(.segmented)
            Picker("Paper", selection: $d.style.darkPaper) { Text("Dark").tag(true); Text("White").tag(false) }
                .pickerStyle(.segmented)
            Toggle("Show what lies beyond / below", isOn: $d.showBeyond)
            Toggle("Show cut points", isOn: $d.showCutPoints)
            Toggle("Show traced outline", isOn: $d.showOutline)
            Toggle("Grid", isOn: $d.showGrid)
            Toggle("Key plan on sections", isOn: $d.showKeyPlan)
            HStack { Text("Text size").font(.callout); Slider(value: $d.textSize, in: 8...20) }
        }
    }

    private var unitsSection: some View {
        PanelSection(title: "Units and scale", subtitle: d.isMetric ? nil : "Not scaled yet: set the scale with the Set scale tool (two points and a known length), or send a scaled model from the Model tab.") {
            Picker("Units", selection: $d.unit) { ForEach(LengthUnit.allCases) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented)
            Stepper("Decimals: \(d.decimals)", value: $d.decimals, in: 0...4)
            Toggle("Show unit after values", isOn: $d.showUnit)
            Toggle("Snap to the cut", isOn: $d.snap)
            if d.calibration != nil {
                HStack {
                    TextField("real length", text: $d.calibrationLength).frame(width: 90)
                    Text(d.unit.rawValue)
                    Button("Set Scale") { d.applyCalibration() }
                }
            }
        }
    }

    private var annotationSection: some View {
        PanelSection(title: "Notes and dimensions", subtitle: "Use the tools on the drawing. Select one to edit it; Delete on the keyboard removes it.") {
            if let a = d.annotation(d.selected) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(a.kind.rawValue).font(.callout.bold())
                    if a.kind == .text {
                        TextField("Note", text: Binding(get: { a.text }, set: { v in d.updateAnnotation(a.id) { $0.text = v } }), axis: .vertical)
                            .lineLimit(1...4)
                    }
                    Button(role: .destructive) { d.deleteSelected() } label: { Label("Delete", systemImage: "trash") }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.accent.opacity(0.1)))
            }
            if let c = d.cut, !c.annotations.isEmpty {
                ForEach(c.annotations) { a in
                    Button { d.selected = a.id } label: {
                        HStack {
                            Image(systemName: icon(a.kind))
                            Text(label(a)).lineLimit(1)
                            Spacer()
                        }
                        .font(.caption)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 2)
                    .background(d.selected == a.id ? Theme.accent.opacity(0.15) : Color.clear)
                }
            }
        }
    }

    private func icon(_ k: DrawingAnnotation.Kind) -> String {
        switch k {
        case .dimension: return "ruler"
        case .horizontal: return "arrow.left.and.right"
        case .vertical: return "arrow.up.and.down"
        case .level: return "arrowtriangle.down"
        case .text: return "text.bubble"
        }
    }

    private func label(_ a: DrawingAnnotation) -> String {
        let p = a.p
        switch a.kind {
        case .dimension: return p.count == 2 ? d.length(simd_length(p[1] - p[0])) : ""
        case .horizontal: return p.count == 2 ? d.length(abs(p[1].x - p[0].x)) : ""
        case .vertical: return p.count == 2 ? d.length(abs(p[1].y - p[0].y)) : ""
        case .level: return d.level(d.cut?.kind == .plan ? a.offset : (p.first?.y ?? 0))
        case .text: return a.text
        }
    }

    private var orientationSection: some View {
        PanelSection(title: "Orientation", subtitle: d.levelInfo) {
            HStack {
                Button("Auto-level") { d.autoLevel() }
                Button("X 90°") { d.rotate90(axis: 0) }
                Button("Y 90°") { d.rotate90(axis: 1) }
                Button("Z 90°") { d.rotate90(axis: 2) }
            }
            .controlSize(.small)
            Text("For full control (levelling on 3 points, georeference, cleaning), use the Model tab and Send to Plans & Sections.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
