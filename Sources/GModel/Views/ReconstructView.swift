import SwiftUI

struct ReconstructView: View {
    @EnvironmentObject var app: AppState
    @State private var showLog = false
    @AppStorage(PointBudget.sampledKey) private var sampledPoints = 0

    private var sampledCloudNote: String {
        var t = "Sampled evenly from the textured mesh, coloured from its texture: more points give a denser cloud, not more detail than the mesh holds. COLMAP + OpenMVS gives a native dense cloud with no fixed size."
        if sampledPoints >= 20_000_000 { t += " Needs " + PointBudget.memoryNote(sampledPoints) + "." }
        return t
    }

    var body: some View {
        HSplitView {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 10) {
                        Image(nsImage: NSApp.applicationIconImage)
                            .resizable()
                            .frame(width: 40, height: 40)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("G-Model").font(.title3.weight(.semibold))
                            Text(Credit.line).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                        }
                    }
                    inputBox
                    engineBox
                    outputsBox
                    runBox
                }
                .padding(16)
            }
            .frame(minWidth: 360, idealWidth: 400, maxWidth: 460)

            VStack(alignment: .leading, spacing: 0) {
                progressHeader
                Divider()
                if showLog {
                    logView
                } else {
                    stepsAndResults
                }
            }
            .frame(minWidth: 460)
        }
    }

    // MARK: Left column

    private var inputBox: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button("Choose Folder…") { app.chooseInput() }.disabled(app.running)
                    Spacer()
                }
                if let i = app.input {
                    Text(i.imagesFolder.path).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    Label("\(i.images.count) images", systemImage: "photo.stack")
                    if i.maskCount > 0 {
                        Label("\(i.maskCount) masks (people and overlays excluded)", systemImage: "person.crop.rectangle.badge.xmark")
                    }
                    if i.fromGFrames {
                        Label("G-Frames set\(i.segments > 1 ? " · \(i.segments) segments" : "")\(i.pinhole != nil ? " · 360° views" : "")", systemImage: "film.stack")
                    }
                    if let p = app.pano {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(p.summary, systemImage: "pano")
                            Toggle("Convert to perspective views (\(Panorama360.layout.count) per shot, \(p.shots * Panorama360.layout.count) in all)", isOn: $app.convert360)
                                .disabled(app.running)
                            Text("Each 360 shot becomes \(Panorama360.layout.count) ordinary 90° views (around, up and down); the area under the camera (hand, stick, tripod) is masked. With COLMAP the views of a shot are aligned together as one rig. COLMAP is recommended for 360 photos.")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            if p.shots < i.images.count {
                                Text("\(i.images.count - p.shots) other images in the folder are not 360 photos and are left out when converting.")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.accent.opacity(0.08)))
                    }
                } else if let e = app.inputError {
                    Text(e).foregroundStyle(.red).font(.callout)
                } else {
                    Text("Choose a G-Frames output folder (it contains images/ and masks/), any folder of photos, or a folder of 360° photos (equirectangular, or dual-fisheye such as Insta360 .insp).")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: { Label("Images", systemImage: "1.circle.fill") }
    }

    private var engineBox: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Engine", selection: $app.choice) {
                    ForEach(EngineChoice.allCases) { Text($0.rawValue).tag($0) }
                }
                Group {
                    switch app.choice {
                    case .both:
                        Text("Runs both on the same images into separate folders and writes a side-by-side comparison report.")
                    case .colmap:
                        Text("Your own COLMAP and OpenMVS builds. Open source: every step and parameter is recorded. Dense step runs on the CPU and can take a long time.")
                    case .objectCapture:
                        Text("Apple's photogrammetry on the M4 GPU. Fast, but closed: internal steps are not observable.")
                    }
                }
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Picker("Quality", selection: $app.options.quality) {
                    ForEach(Quality.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                if app.choice != .objectCapture {
                    Picker("Matching", selection: $app.options.matcher) {
                        ForEach(MatcherChoice.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if !app.colmapReady {
                        Label("Some COLMAP / OpenMVS tools were not found. Open G-Model › Settings to locate them.", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if app.choice != .colmap && !ObjectCapture.isSupported {
                    Label("Object Capture is not supported on this Mac.", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        } label: { Label("Engine", systemImage: "2.circle.fill") }
        .disabled(app.running)
    }

    private var outputsBox: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Dense coloured point cloud (PLY)", isOn: $app.options.makeDense)
                if app.choice != .colmap && app.options.makeDense {
                    Picker("Object Capture cloud", selection: $sampledPoints) {
                        Text("By quality (\(PointBudget.label(PointBudget.sampledCloud(for: app.options.quality))))").tag(0)
                        ForEach(PointBudget.sampledChoices, id: \.self) { n in Text(PointBudget.label(n)).tag(n) }
                    }
                    .frame(maxWidth: 360)
                    Text(verbatim: sampledCloudNote)
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Toggle("Textured mesh (OBJ\(app.choice != .colmap ? " + USDZ" : ""))", isOn: $app.options.makeMesh)
                    .disabled(!app.options.makeDense && app.choice == .colmap)
                if app.choice != .objectCapture {
                    Toggle("Refine mesh before texturing (slow)", isOn: $app.options.refineMesh)
                        .disabled(!app.options.makeMesh)
                }
                if (app.input?.maskCount ?? 0) > 0 {
                    Toggle("Use masks", isOn: $app.options.useMasks)
                    if app.choice != .objectCapture {
                        Toggle("Also exclude masked pixels from the dense cloud", isOn: $app.options.maskDense)
                            .disabled(!app.options.useMasks)
                    }
                }
                Divider()
                HStack {
                    Text("Save to").foregroundStyle(.secondary)
                    Text(app.outputParent?.path ?? "—").lineLimit(1).truncationMode(.middle).font(.caption)
                    Spacer()
                    Button("Change…") { app.chooseOutput() }
                }
            }
        } label: { Label("Outputs", systemImage: "3.circle.fill") }
        .disabled(app.running)
    }

    private var runBox: some View {
        HStack {
            if app.running {
                Button(role: .cancel) { app.cancel() } label: { Label("Cancel", systemImage: "stop.fill") }
                    .controlSize(.large)
            } else {
                Button { app.start() } label: {
                    Label("Build 3D Model", systemImage: "cube.transparent").frame(minWidth: 180)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(app.input == nil || (app.choice == .colmap && !app.colmapReady))
            }
            Spacer()
        }
    }

    // MARK: Right column

    private var progressHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(app.running ? "Working · \(app.currentEngine)" : (app.results.isEmpty ? "Ready" : "Finished"))
                    .font(.headline)
                Spacer()
                Picker("", selection: $showLog) {
                    Text("Steps").tag(false)
                    Text("Log").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 160)
                .labelsHidden()
            }
            if app.running || app.progress > 0 { ProgressView(value: app.progress) }
            if let e = app.runError {
                Text(e).font(.caption).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
    }

    private var stepsAndResults: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !app.steps.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(app.steps) { s in
                            HStack(spacing: 8) {
                                icon(s.status).frame(width: 16)
                                Text(s.name)
                                Text(s.engine).font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                if s.seconds > 0 { Text(RunReport.duration(s.seconds)).font(.caption).monospacedDigit().foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
                ForEach(app.results, id: \.engine) { r in resultCard(r) }
                if !app.results.isEmpty, !app.running {
                    HStack {
                        Button(app.reportWriting ? "Writing report…" : "Open Report") { app.openReport() }.disabled(app.reportWriting)
                        Button("Word Report") { app.openWordReport() }.disabled(app.reportWriting)
                            .help("The same report as a Word document (report.docx in the run folder)")
                        Button("Show in Finder") { app.revealRun() }
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func icon(_ s: StepStatus) -> some View {
        switch s {
        case .pending: Image(systemName: "circle").foregroundStyle(.secondary)
        case .running: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case .skipped: Image(systemName: "minus.circle").foregroundStyle(.orange)
        }
    }

    private func resultCard(_ r: EngineResult) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                    row("Registered images", r.imagesRegistered.map { "\($0) / \(r.imagesTotal)" })
                    row("Sparse points", r.sparsePoints?.formatted())
                    row("Reprojection error", r.meanReprojectionErrorPx.map { String(format: "%.3f px", $0) })
                    row("Dense points", r.densePoints?.formatted())
                    row("Mesh faces", r.meshFaces?.formatted())
                    row("Time", RunReport.duration(r.seconds))
                }
                ForEach(r.notes, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                HStack {
                    if let p = r.densePLY { Button("View cloud") { app.openInViewer(.cloud(URL(fileURLWithPath: p))) } }
                    else if let p = r.sparsePLY { Button("View sparse cloud") { app.openInViewer(.cloud(URL(fileURLWithPath: p))) } }
                    if let p = r.meshOBJ ?? r.meshUSDZ { Button("View mesh") { app.openInViewer(.mesh(URL(fileURLWithPath: p))) } }
                }
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: { Text(r.engine).font(.headline) }
    }

    @ViewBuilder
    private func row(_ k: String, _ v: String?) -> some View {
        if let v {
            GridRow {
                Text(k).foregroundStyle(.secondary)
                Text(v).monospacedDigit()
            }
        }
    }

    private var logView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(app.log.enumerated()), id: \.offset) { i, line in
                        Text(line).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).id(i)
                    }
                }
                .padding(10)
            }
            .onChange(of: app.log.count) {
                if let last = app.log.indices.last { proxy.scrollTo(last, anchor: .bottom) }
            }
        }
    }
}
