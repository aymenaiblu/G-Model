import SwiftUI
import ImageIO

/// The Alignment tab: a split workspace (1–3 panes: images, 3D model with floating cameras, photos, calibration)
/// for reviewing cameras, looking through them, and marking tie points and control points; and the re-run actions.
struct AlignmentView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var st: AlignmentState
    @State private var page = 0

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if st.project == nil {
                VStack(spacing: 10) {
                    Image(systemName: "camera.metering.matrix").font(.system(size: 44)).foregroundStyle(.secondary)
                    Text("Open a run to see its cameras around the model, look through them, and fix photos that did not align.")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Open Run…") { st.choose(startingAt: app.runFolder?.deletingLastPathComponent()) }
                        Button("Place Photos on a Model…") { st.openStandalone() }
                    }
                    if let e = st.error { Text(e).font(.caption).foregroundStyle(.red).frame(maxWidth: 520) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if page == 0 {
                workspaceBar
                Divider()
                HSplitView {
                    ForEach(0..<st.paneCount, id: \.self) { i in
                        PaneView(index: i).frame(minWidth: 260)
                    }
                }
                .id(st.paneCount)
                if st.mode != .navigate {
                    Divider()
                    PointStrip()
                }
            } else {
                RerunPanel()
            }
        }
        .onAppear {
            // Show the last reconstruction straight away (its photos, cameras and model).
            if st.project == nil, !app.running, let r = app.runFolder { st.open(r) }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Menu {
                Button("Open Run…") { st.choose(startingAt: app.runFolder?.deletingLastPathComponent()) }
                if let r = app.runFolder { Button("Use Last Run") { st.open(r) } }
                Divider()
                Button("Place Photos on a Model…") { st.openStandalone() }
            } label: {
                Label(st.project.map { $0.kind == .standalone ? ($0.modelFile?.lastPathComponent ?? "Model") : $0.runFolder.lastPathComponent } ?? "Open", systemImage: "folder")
            }
            .frame(maxWidth: 260)
            if st.project != nil {
                if st.reviewing { ProgressView().controlSize(.small) }
                Text("\(st.displayCameras().count) cameras · \(st.images.count) photos" + (st.isColmap ? " · \(st.unregistered) not registered" : "")
                     + (st.project?.kind == .objectCapture ? " · Object Capture" : (st.project?.kind == .standalone ? " · model without a run" : " · COLMAP")))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if st.running {
                ProgressView(value: st.progress).frame(width: 140)
                Text(st.currentStep).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Button("Cancel") { st.cancel() }.controlSize(.small)
            }
            Spacer()
            if st.project != nil {
                Picker("", selection: $page) {
                    Text("Workspace").tag(0)
                    Text("Re-run").tag(1)
                }
                .pickerStyle(.segmented)
                .frame(width: 220)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var workspaceBar: some View {
        HStack(spacing: 12) {
            Picker("Panes", selection: $st.paneCount) {
                Image(systemName: "rectangle").tag(1)
                Image(systemName: "rectangle.split.2x1").tag(2)
                Image(systemName: "rectangle.split.3x1").tag(3)
            }
            .pickerStyle(.segmented)
            .frame(width: 130)
            .help("Split the screen into one, two or three panes")
            Picker("", selection: $st.mode) {
                ForEach(AlignmentState.WorkMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .frame(width: 270)
            .help("Navigate, mark tie points between two photos, or control points between the model and a photo")
            Spacer()
            if let e = st.error {
                Label(e, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange).lineLimit(2)
                Button { st.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

// MARK: - Panes

struct PaneView: View {
    @EnvironmentObject var st: AlignmentState
    let index: Int

    private var kind: Binding<AlignmentState.PaneKind> {
        Binding(get: { index < st.paneKinds.count ? st.paneKinds[index] : .images },
                set: { v in
                    while st.paneKinds.count <= index { st.paneKinds.append(.images) }
                    st.paneKinds[index] = v
                })
    }

    /// Only one pane can show the 3D model (it is a single SceneKit view).
    private var modelShownElsewhere: Bool {
        (0..<st.paneCount).contains { $0 != index && $0 < st.paneKinds.count && st.paneKinds[$0] == .model && $0 < index }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("", selection: kind) {
                    ForEach(AlignmentState.PaneKind.allCases) { Label($0.rawValue, systemImage: $0.icon).tag($0) }
                }
                .labelsHidden()
                .frame(width: 170)
                Spacer()
            }
            .padding(6)
            Divider()
            switch kind.wrappedValue {
            case .images: ImagesPane()
            case .model:
                if modelShownElsewhere {
                    Text("The 3D model is already shown in another pane.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else { ModelPane() }
            case .photo: TieImagePane(selection: $st.leftImage)
            case .photo2: TieImagePane(selection: $st.rightImage)
            case .calibration: CalibrationPane()
            }
        }
    }
}

struct ImagesPane: View {
    @EnvironmentObject var st: AlignmentState

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("", selection: $st.imageFilter) {
                    Text("All").tag(0); Text("With camera").tag(1); Text("Without").tag(2)
                }
                .pickerStyle(.segmented)
                Picker("", selection: $st.imageSort) {
                    Text("Name").tag(0); Text("Most points").tag(1); Text("Largest error").tag(2)
                }
                .frame(width: 120)
            }
            .labelsHidden()
            .padding(6)
            List(st.listedImages, selection: Binding(get: { st.leftImage }, set: { if let n = $0 { st.select(n) } })) { im in
                ImageRow(im: im).tag(im.name)
            }
            .listStyle(.inset)
        }
    }
}

struct ImageRow: View {
    @EnvironmentObject var st: AlignmentState
    let im: Alignment.ImageInfo

    var body: some View {
        let pose = st.pose(for: im.name)
        HStack(spacing: 8) {
            Toggle("", isOn: Binding(get: { !st.excluded.contains(im.name) },
                                     set: { on in if on { st.excluded.remove(im.name) } else { st.excluded.insert(im.name) } }))
                .labelsHidden()
                .help("Untick to leave this photo out of a re-run")
            if let t = st.thumbs[im.name] {
                Image(nsImage: t).resizable().aspectRatio(contentMode: .fill).frame(width: 64, height: 44).clipped().cornerRadius(4)
            } else {
                RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.2)).frame(width: 64, height: 44)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(im.name).font(.caption.bold()).lineLimit(1).truncationMode(.middle)
                Group {
                    if let p = pose {
                        switch p.source {
                        case .colmap:
                            Text("\((p.observations ?? im.observations).formatted()) points" + (p.meanError.map { String(format: " · %.2f px", $0) } ?? "")
                                 + ((p.model ?? 0) > 0 ? " · model \((p.model ?? 0) + 1)" : ""))
                        case .objectCapture: Text("Object Capture camera")
                        case .manual: Text("Placed by \(st.controlPointsIn(im.name).count) control points" + (st.pnpInfo[im.name].map { String(format: " · RMS %.1f px", $0.rms) } ?? ""))
                        }
                    } else {
                        Text(st.isColmap ? "Not registered" : "No camera yet")
                    }
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: pose == nil ? "xmark.circle" : (pose?.source == .manual ? "scope" : "checkmark.circle.fill"))
                .foregroundStyle(pose == nil ? Color.red : (pose?.source == .manual ? Color.orange : Color.green))
        }
    }
}

struct ModelPane: View {
    @EnvironmentObject var st: AlignmentState
    @State private var photo: NSImage?

    /// The selected photo as stored (no EXIF rotation), matching the camera.
    private func loadPhoto() async {
        photo = nil
        guard let n = st.leftImage, let u = st.project?.input.images.first(where: { $0.lastPathComponent == n }) else { return }
        let img: NSImage? = await Task.detached(priority: .userInitiated) {
            guard let src = CGImageSourceCreateWithURL(u as CFURL, nil),
                  let t = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                        kCGImageSourceThumbnailMaxPixelSize: 2400,
                                                                        kCGImageSourceCreateThumbnailWithTransform: false] as CFDictionary) else { return nil }
            return NSImage(cgImage: t, size: NSSize(width: t.width, height: t.height))
        }.value
        photo = img
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("", selection: Binding(get: { st.displayChoice }, set: { st.displayChoice = $0; st.loadDisplay() })) {
                    ForEach(st.availableDisplays) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .frame(width: 130)
                Toggle("Photos", isOn: Binding(get: { st.showPhotos }, set: { st.showPhotos = $0; st.refreshCameraNodes() }))
                    .toggleStyle(.button).controlSize(.small)
                if st.project?.input.rig != nil {
                    Toggle("One per 360 shot", isOn: Binding(get: { st.onePer360Shot }, set: { st.onePer360Shot = $0; st.refreshCameraNodes() }))
                        .toggleStyle(.button).controlSize(.small)
                        .help("Show one camera per 360 shot (its first view) instead of all \(Panorama360.layout.count) views")
                }
                Slider(value: Binding(get: { st.cameraSize }, set: { st.cameraSize = $0; st.refreshCameraNodes() }), in: 0.3...3)
                    .frame(width: 70).help("Camera size")
                Button(st.lookThrough ? "Exit Camera" : "Look Through") { st.toggleLookThrough() }
                    .controlSize(.small)
                    .disabled(st.pose(for: st.leftImage) == nil)
                    .help("See the model from the selected photo's camera")
                ColorPicker("", selection: Binding(get: { st.background }, set: { st.background = $0; st.applyBackground() }))
                    .labelsHidden().help("Background colour")
                Spacer()
            }
            .padding(6)
            ZStack {
                if st.lookThrough, let pose = st.pose(for: st.leftImage) {
                    let aspect = CGFloat(pose.intrinsics.width) / CGFloat(max(1, pose.intrinsics.height))
                    ZStack {
                        ModelSceneHost(controller: st.scene3D)
                        if let img = photo {
                            Image(nsImage: img).resizable().opacity(st.blend).allowsHitTesting(false)
                        }
                    }
                    .aspectRatio(aspect, contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
                } else {
                    ModelSceneHost(controller: st.scene3D)
                }
                if st.loadingModel { ProgressView("Loading model…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8)) }
            }
            if st.lookThrough {
                HStack {
                    Text("Model").font(.caption)
                    Slider(value: $st.blend, in: 0...1)
                    Text("Photo").font(.caption)
                    Text("\(Int(st.blend * 100)) %").font(.caption).monospacedDigit().frame(width: 40)
                }
                .padding(.horizontal, 10).padding(.vertical, 4)
                Text("Drag the slider to blend the photo with the model. Lens distortion and principal-point offset are ignored here, so edges can differ slightly.")
                    .font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.bottom, 4)
            } else if !st.sceneMessage.isEmpty {
                Text(st.sceneMessage).font(.caption).foregroundStyle(.secondary).padding(4)
            }
        }
        .task(id: st.leftImage) { await loadPhoto() }
    }
}

struct CalibrationPane: View {
    @EnvironmentObject var st: AlignmentState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if st.calibrationGroups.isEmpty {
                    Text(st.isColmap ? "No cameras were read." : "Calibration is reported for COLMAP runs. Object Capture does not report its intrinsics; G-Model estimates them from EXIF.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(st.calibrationGroups) { g in
                    let K = g.intrinsics
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Camera \(g.id) · \(K.model) · \(g.images.count) photo\(g.images.count == 1 ? "" : "s")").font(.headline)
                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 2) {
                            GridRow { Text("Image size").foregroundStyle(.secondary); Text("\(K.width) × \(K.height) px") }
                            GridRow { Text("Focal length").foregroundStyle(.secondary); Text(String(format: "%.1f px (≈ %.1f mm, 35 mm equivalent)", K.fx, K.focal35)) }
                            if abs(K.fx - K.fy) > 0.01 { GridRow { Text("Focal y").foregroundStyle(.secondary); Text(String(format: "%.1f px", K.fy)) } }
                            GridRow { Text("Principal point").foregroundStyle(.secondary); Text(String(format: "%.1f, %.1f px (centre %.0f, %.0f)", K.cx, K.cy, Double(K.width) / 2, Double(K.height) / 2)) }
                            GridRow { Text("Distortion").foregroundStyle(.secondary); Text(K.distortion.isEmpty ? "none" : K.distortion.map { String(format: "%.5f", $0) }.joined(separator: ", ")) }
                            GridRow { Text("Field of view").foregroundStyle(.secondary); Text(String(format: "%.1f° vertical", K.verticalFOVDegrees)) }
                            if let first = g.images.first, let u = st.project?.input.images.first(where: { $0.lastPathComponent == first }),
                               let e = CameraIntrinsics.fromEXIF(u), e.known {
                                GridRow { Text("EXIF").foregroundStyle(.secondary); Text(String(format: "≈ %.1f mm (35 mm equivalent)", e.0.focal35)) }
                            }
                        }
                        .font(.caption)
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
                }
                if st.isColmap {
                    Text("To refine focal length, principal point and distortion for all cameras, use Re-run › Refine camera calibration.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(10)
        }
    }
}

/// Tie points or control points of the current mode, under the panes.
struct PointStrip: View {
    @EnvironmentObject var st: AlignmentState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if st.mode == .tiePoints {
                Text("Show two photos (Photo and Second photo panes) and click the same feature in both. Mark 6–8 points spread over each photo that did not join the model.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button { st.addTie() } label: { Label("New tie point", systemImage: "plus") }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(st.ties) { t in
                                Button { st.selectedTie = t.id } label: { Text("\(t.name) · \(t.marks.count)").font(.caption.monospacedDigit()) }
                                    .buttonStyle(.bordered)
                                    .tint(st.selectedTie == t.id ? Theme.accent : (t.marks.count >= 2 ? .green : .orange))
                                    .contextMenu { Button("Delete \(t.name)") { st.deleteTie(t.id) } }
                            }
                        }
                    }
                }
            } else {
                Text("Click a sharp feature on the 3D model (a corner, an opening edge), then the same feature in the photo. With 6 or more, G-Model places the photo at once (look through it to check), and Re-run › Register adds it to the COLMAP model.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button { st.addControlPoint() } label: { Label("New control point", systemImage: "plus") }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(st.controlPoints) { cp in
                                let photo = st.leftImage ?? ""
                                let r = st.residual(cp, in: photo)
                                Button { st.selectedCP = cp.id } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: cp.point == nil ? "cube" : "cube.fill")
                                        Text(cp.name)
                                        Text("\(cp.marks.count) photo\(cp.marks.count == 1 ? "" : "s")").foregroundStyle(.secondary)
                                        if let r { Text(String(format: "%.1f px", r)).foregroundStyle(r > 8 ? Color.orange : Color.secondary) }
                                    }
                                    .font(.caption.monospacedDigit())
                                }
                                .buttonStyle(.bordered)
                                .tint(st.selectedCP == cp.id ? Theme.accent : nil)
                                .contextMenu {
                                    Button("Delete \(cp.name)") { st.deleteControlPoint(cp.id) }
                                    if let n = st.leftImage, cp.marks[n] != nil {
                                        Button("Remove its mark in \(n)") {
                                            if let i = st.controlPoints.firstIndex(where: { $0.id == cp.id }) { st.controlPoints[i].marks[n] = nil; st.updatePlacements() }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if let n = st.leftImage, let r = st.pnpInfo[n] {
                        Text(String(format: "%@ placed: RMS %.1f px, focal %.0f px", n, r.rms, r.focal)).font(.caption).foregroundStyle(.secondary)
                    } else if let n = st.leftImage, st.pose(for: n) == nil {
                        Text("\(st.controlPointsIn(n).count) of 6 control points in \(n)").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(8)
    }
}

// MARK: - Photo pane

struct TieImagePane: View {
    @EnvironmentObject var st: AlignmentState
    @Binding var selection: String?
    @State private var zoom = 1.0
    @State private var image: CGImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("", selection: $selection) {
                    Text("Choose a photo").tag(String?.none)
                    ForEach(st.images) { im in
                        Text((st.pose(for: im.name) == nil ? "✕ " : "✓ ") + im.name).tag(String?.some(im.name))
                    }
                }
                .labelsHidden()
                Slider(value: $zoom, in: 1...8).frame(width: 90)
                Text(String(format: "%.0f×", zoom)).font(.caption).monospacedDigit().frame(width: 26)
            }
            .padding(.horizontal, 6)
            GeometryReader { geo in
                if let img = image, let info = st.info(selection), info.width > 0 {
                    let fit = min(geo.size.width / Double(info.width), geo.size.height / Double(info.height)) * zoom
                    let w = Double(info.width) * fit, h = Double(info.height) * fit
                    let pose = st.pose(for: info.name)
                    ScrollView([.horizontal, .vertical]) {
                        ZStack(alignment: .topLeading) {
                            Image(decorative: img, scale: 1).resizable().interpolation(.high).frame(width: w, height: h)
                            ForEach(st.ties) { t in
                                if let p = t.marks[info.name] {
                                    PointMarker(label: t.name, color: t.id == st.selectedTie ? .yellow : .cyan).position(x: p.x * fit, y: p.y * fit)
                                }
                            }
                            ForEach(st.controlPoints) { cp in
                                if let m = cp.marks[info.name] {
                                    PointMarker(label: cp.name, color: cp.id == st.selectedCP ? .yellow : .orange).position(x: m[0] * fit, y: m[1] * fit)
                                }
                                // where the camera sees the control point's model position (a check of the click)
                                if let X = cp.point, let pose, let u = pose.project(X) {
                                    Circle().stroke(Color.green, lineWidth: 1.5).frame(width: 10, height: 10)
                                        .position(x: u.x * fit, y: u.y * fit)
                                }
                            }
                        }
                        .frame(width: w, height: h)
                        .contentShape(Rectangle())
                        .onTapGesture { loc in st.clickPhoto(info.name, at: CGPoint(x: loc.x / fit, y: loc.y / fit)) }
                    }
                } else {
                    Text(selection == nil ? "Choose a photo, or click a camera in the 3D model." : "Loading…").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(Color.black.opacity(0.85))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            if let info = st.info(selection) {
                let p = st.pose(for: info.name)
                Text(p == nil ? "No camera" : "\(p!.source.rawValue) camera" + (p!.observations.map { " · \($0) points" } ?? "") + " · green circles: model points seen by this camera")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.bottom, 4)
            }
        }
        .task(id: selection) { await load() }
    }

    /// Stored pixels without applying EXIF rotation: that is how COLMAP sees the image, so clicks map exactly.
    private func load() async {
        image = nil
        guard let info = st.info(selection) else { return }
        let url = info.url
        let img: CGImage? = await Task.detached(priority: .userInitiated) {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                         kCGImageSourceThumbnailMaxPixelSize: 3200,
                                         kCGImageSourceCreateThumbnailWithTransform: false]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        }.value
        image = img
    }
}

struct PointMarker: View {
    let label: String
    let color: Color
    var body: some View {
        ZStack {
            Circle().stroke(color, lineWidth: 2).frame(width: 18, height: 18)
            Rectangle().fill(color).frame(width: 1, height: 26)
            Rectangle().fill(color).frame(width: 26, height: 1)
            Text(label).font(.caption2.bold()).foregroundStyle(.white).padding(2)
                .background(Color.black.opacity(0.6)).offset(x: 20, y: -14)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Re-run actions

struct RerunPanel: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var st: AlignmentState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                PanelSection(title: "Settings for the re-run") {
                    HStack {
                        Picker("Quality", selection: $st.options.quality) {
                            ForEach(Quality.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .frame(width: 220)
                        Toggle("Dense cloud and mesh", isOn: $st.options.makeDense)
                        Toggle("Mesh", isOn: $st.options.makeMesh).disabled(!st.options.makeDense)
                    }
                    Text("Each re-run writes a new align_<date> folder next to the original run. The original is not changed.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let e = st.error {
                    Label(e, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                engineSection
                Divider()
                let oc = !st.isColmap
                action("1. Review and re-run", "Untick images in the Images pane (blurred, wrong building, people in front) and run again without them" + (oc ? " (Object Capture)." : "."),
                       "Re-run without \(st.excluded.count) image\(st.excluded.count == 1 ? "" : "s")",
                       blocked: st.excluded.isEmpty ? "Untick the images to leave out in the Images pane (Workspace), then click again." : nil) {
                    st.run(.rerun(excluded: st.excluded))
                }
                action("2. Automatic re-alignment", oc ? "Runs Object Capture again on all photos, treated as unordered and with the most sensitive feature detection. Try this when photos did not align."
                                                    : "Matches every pair again with guided matching and registers images with relaxed thresholds. Try this first when images did not register.",
                       "Run automatic re-alignment", blocked: nil) {
                    st.run(.relaxed)
                }
                PanelSection(title: "3. Add photos to the model", subtitle: oc ? "New photos (another visit, a phone, a drone) are added to these photos and Object Capture builds the model again."
                                                                              : "New photos (another visit, a phone, a drone) are matched against the existing images and registered into the existing model, which keeps its cameras.") {
                    HStack {
                        Button("Choose Photos…") { st.choosePhotos() }
                        Text(st.newPhotos.isEmpty ? "none chosen" : "\(st.newPhotos.count) photos").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Add and re-run") {
                            if st.newPhotos.isEmpty { st.choosePhotos() }
                            if !st.newPhotos.isEmpty { st.run(.addPhotos(st.newPhotos)) }
                        }
                        .disabled(st.running)
                    }
                }
                if oc {
                    PanelSection(title: "4–6. Tie points, control-point registration, calibration",
                                 subtitle: "These work on a COLMAP model, which Object Capture does not expose. Align these same photos with COLMAP (a new align_ run, opened here when it finishes), then use 4–6. Needs COLMAP on this Mac.") {
                        Button("Align these photos with COLMAP") { st.run(.colmapAlign) }.disabled(st.running)
                    }
                } else {
                    action("4. Re-align with manual tie points", "Uses the tie points marked in the Workspace (\(st.usableTies.count) marked in 2 or more photos) as exact matches, then rebuilds the model with relaxed thresholds. Experimental: 6 or more well-spread tie points per bridging photo work best.",
                           "Re-align with \(st.usableTies.count) tie points",
                           blocked: st.usableTies.count < 3 ? "Mark at least 3 tie points, each in 2 or more photos (Workspace › Tie points: photo ↔ photo), then click again." : nil) {
                        st.run(.tiePoints(st.usableTies.map { t in t.marks.map { ColmapDB.Mark(image: $0.key, x: Double($0.value.x), y: Double($0.value.y)) } }))
                    }
                    action("5. Register photos with control points", "Photos that COLMAP could not place, each with 6 or more control points (a feature clicked on the model and in the photo). Each control point is linked to the nearest sparse 3D point and its keypoints, and COLMAP continues the existing model. Ready: \(st.photosReadyToRegister.isEmpty ? "none" : st.photosReadyToRegister.joined(separator: ", ")).",
                           "Register \(st.photosReadyToRegister.count) photo\(st.photosReadyToRegister.count == 1 ? "" : "s")",
                           blocked: st.photosReadyToRegister.isEmpty ? "Click 6 or more control points in a photo that has no camera (Workspace › Control points: model ↔ photo), then click again." : nil) {
                        st.registerWithControlPoints()
                    }
                    action("6. Refine camera calibration", "Bundle adjustment of the existing model that also refines each camera's focal length, principal point and lens distortion. Compare the reprojection error before and after in the report.",
                           "Refine calibration", blocked: nil) {
                        st.run(.refineCalibration)
                    }
                }
                Divider()
                if st.running || !st.steps.isEmpty {
                    PanelSection(title: st.running ? "Running…" : "Last run") {
                        if st.running {
                            HStack { ProgressView(value: st.progress); Button("Cancel") { st.cancel() } }
                        }
                        ForEach(st.steps) { s in
                            HStack {
                                Image(systemName: s.status == .done ? "checkmark.circle.fill" : (s.status == .failed ? "xmark.octagon.fill" : (s.status == .running ? "circle.dotted" : "minus.circle")))
                                    .foregroundStyle(s.status == .done ? Color.green : (s.status == .failed ? Color.red : Color.secondary))
                                Text(s.name).font(.callout)
                                Spacer()
                                if s.seconds > 0 { Text(RunReport.duration(s.seconds)).font(.caption).monospacedDigit().foregroundStyle(.secondary) }
                            }
                        }
                        if let last = st.log.last { Text(last).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2) }
                    }
                }
                if let r = st.lastResult {
                    PanelSection(title: "Result") {
                        Text("Registered images: \(r.imagesRegistered.map { "\($0)" } ?? "—") of \(r.imagesTotal)").font(.callout)
                        ForEach(r.notes, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                        HStack {
                            if let p = r.densePLY ?? r.sparsePLY { Button("Open cloud in Model tab") { app.openInViewer(.cloud(URL(fileURLWithPath: p))) } }
                            if let p = r.meshOBJ { Button("Open mesh in Model tab") { app.openInViewer(.mesh(URL(fileURLWithPath: p))) } }
                            if let f = st.lastRun {
                                Button(st.reportWriting ? "Writing report…" : "Open Report") { st.openReport() }.disabled(st.reportWriting)
                                Button("Word Report") { st.openWordReport() }.disabled(st.reportWriting)
                                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([f]) }
                                Button("Review this run") { st.open(f) }
                            }
                        }
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var engineSection: some View {
        if let p = st.project {
            switch p.kind {
            case .colmap:
                Text("COLMAP run: \(st.registeredMain) of \(st.images.count) photos registered in the main model.").font(.callout)
            case .objectCapture:
                PanelSection(title: "Object Capture run", subtitle: p.posesMissing ? "This run was made before G-Model saved its cameras. Compute Cameras estimates them in a new session and fits them onto this model; if the fit is not close enough, G-Model rebuilds the run so model and cameras come from one session." : "\(st.cameras.poses.count) cameras from Object Capture.") {
                    HStack {
                        Button(p.posesMissing ? "Compute Cameras" : "Compute Cameras Again") { st.computeCameras() }.disabled(st.running)
                        Button("Rebuild with Object Capture") { st.run(.rebuild) }.disabled(st.running)
                            .help("Object Capture again on the same photos: a new model with its cameras, in a new align_ run")
                    }
                }
            case .standalone:
                PanelSection(title: "Model without a G-Model run", subtitle: "Re-runs 1–3 build a new model from these photos with Object Capture; 4–6 need a COLMAP alignment of the photos.") {
                    Button("Align these photos with COLMAP") { st.run(.colmapAlign) }.disabled(st.running)
                }
            }
        }
    }

    /// Every button stays clickable: when something is missing, the click says what to do.
    private func action(_ title: String, _ text: String, _ button: String, blocked: String?, run: @escaping () -> Void) -> some View {
        PanelSection(title: title, subtitle: text) {
            Button(button) {
                if let b = blocked { st.error = b } else { st.error = nil; run() }
            }
            .disabled(st.running)
        }
    }
}
