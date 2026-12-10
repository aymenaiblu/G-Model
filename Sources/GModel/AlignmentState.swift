import Foundation
import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct TiePoint: Identifiable, Equatable {
    var id = UUID()
    var name: String
    var marks: [String: CGPoint] = [:]      // image name → pixel position (COLMAP convention: top-left corner is 0,0)
}

/// State of the Alignment tab.
@MainActor
final class AlignmentState: ObservableObject {
    @Published var project: Alignment.Project?
    @Published var images: [Alignment.ImageInfo] = []
    @Published var excluded: Set<String> = []
    @Published var ties: [TiePoint] = []
    @Published var selectedTie: UUID?
    @Published var leftImage: String?
    @Published var rightImage: String?
    @Published var newPhotos: [URL] = []
    @Published var options = RunOptions()

    @Published var reviewing = false
    @Published var running = false
    @Published var steps: [StepRecord] = []
    @Published var log: [String] = []
    @Published var progress = 0.0
    @Published var error: String?
    @Published var lastResult: EngineResult?
    @Published var lastRun: URL?
    @Published var reportWriting = false
    @Published var computingCameras = false
    /// Name of the step running now (shown in the header while anything runs).
    var currentStep: String { steps.last { $0.status == .running }?.name ?? (running ? "Starting…" : "") }

    // Cameras workspace (split panes)
    enum PaneKind: String, CaseIterable, Identifiable {
        case images = "Images", model = "3D model", photo = "Photo", photo2 = "Second photo", calibration = "Calibration"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .images: return "photo.stack"
            case .model: return "cube"
            case .photo: return "photo"
            case .photo2: return "photo.on.rectangle"
            case .calibration: return "camera.aperture"
            }
        }
    }
    enum WorkMode: String, CaseIterable, Identifiable {
        case navigate = "Navigate", tiePoints = "Tie points: photo ↔ photo", controlPoints = "Control points: model ↔ photo"
        var id: String { rawValue }
    }
    enum DisplayChoice: String, CaseIterable, Identifiable {
        case dense = "Dense cloud", mesh = "Mesh", sparse = "Sparse points", file = "Model file"
        var id: String { rawValue }
    }
    struct ControlPoint: Identifiable, Codable, Equatable {
        var id = UUID()
        var name: String
        var xyz: [Double]?                  // model point, in the model's file (COLMAP) frame
        var marks: [String: [Double]] = [:] // photo name → [x, y] pixel
        var point: SIMD3<Double>? { xyz.map { SIMD3($0[0], $0[1], $0[2]) } }
    }
    struct ManualCameras: Codable {
        var app = "\(AppInfo.name) — \(AppInfo.credit)"
        var controlPoints: [ControlPoint]
        var placed: [CameraPose]
    }

    @Published var paneCount = 3
    @Published var paneKinds: [PaneKind] = [.images, .model, .photo]
    @Published var mode: WorkMode = .navigate
    @Published var cameras = SceneCameras()
    @Published var placed: [String: CameraPose] = [:]
    @Published var controlPoints: [ControlPoint] = []
    @Published var selectedCP: UUID?
    @Published var lookThrough = false
    @Published var blend = 0.5
    @Published var showPhotos = true
    /// 360 runs: show one camera (the first view) per 360 shot in the 3D view instead of all 16 views.
    @Published var onePer360Shot = true
    @Published var cameraSize = 1.0
    @Published var displayChoice: DisplayChoice = .dense
    @Published var loadingModel = false
    @Published var sceneMessage = ""
    @Published var imageFilter = 0          // 0 all, 1 registered, 2 not registered
    @Published var imageSort = 0            // 0 name, 1 points, 2 error
    @Published var background = Color(nsColor: NSColor(calibratedWhite: 0.11, alpha: 1))
    @Published var pnpInfo: [String: CameraPnP.Result] = [:]
    let scene3D = ModelSceneController()
    var displayModel: ModelData?
    var displayPlacement = Similarity()
    var thumbs: [String: NSImage] = [:]
    var sceneExtent = 1.0

    func openReport() {
        guard let f = lastRun else { return }
        let pdf = f.appendingPathComponent("report.pdf")
        NSWorkspace.shared.open(FileManager.default.fileExists(atPath: pdf.path) ? pdf : f.appendingPathComponent("report.txt"))
    }

    /// Opens the Word version of the method report (in Word or Pages).
    func openWordReport() {
        guard let f = lastRun else { return }
        let docx = f.appendingPathComponent("report.docx")
        if FileManager.default.fileExists(atPath: docx.path) { NSWorkspace.shared.open(docx) }
    }
    private var cancelFlag: CancelFlag?

    var registeredMain: Int { images.filter { $0.model == 0 }.count }
    var registeredOther: Int { images.filter { ($0.model ?? 0) > 0 }.count }
    var unregistered: Int { images.filter { $0.model == nil }.count }
    var usableTies: [TiePoint] { ties.filter { $0.marks.count >= 2 } }

    func info(_ name: String?) -> Alignment.ImageInfo? { name.flatMap { n in images.first { $0.name == n } } }

    // MARK: Project

    func choose(startingAt: URL?) {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = true
        p.message = "Choose a G-Model run folder, or any model from a run (for example object_capture/model_obj/…obj): G-Model finds its photos and cameras"
        p.prompt = "Open"
        p.directoryURL = startingAt
        if p.runModal() == .OK, let u = p.url { open(u) }
    }

    /// Opens a run folder, or a file or folder inside a run; a model made elsewhere asks for its photos.
    func open(_ url: URL) {
        var isDir: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        if Alignment.locateRun(url) == nil && !isDir.boolValue {
            openStandalone(model: url)
            return
        }
        do {
            if let loc = Alignment.locateRun(url) {
                project = try Alignment.open(loc.folder, prefer: loc.prefer)
            } else {
                project = try Alignment.open(url)
            }
            error = nil
            images = []
            excluded = []
            ties = []
            selectedTie = nil
            leftImage = nil
            rightImage = nil
            lastResult = nil
            resetWorkspace()
            review()
            loadScene()
            if project?.posesMissing == true { computeCameras() }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Object Capture runs made before cameras were saved: estimates them once and registers them onto the model.
    func computeCameras() {
        guard let p = project, p.kind == .objectCapture, !running else { return }
        guard let model = Alignment.objectCaptureModel(p) else {
            error = "The run's model (object_capture/model_obj) was not found."
            return
        }
        running = true
        computingCameras = true
        error = nil
        steps = []
        log = []
        progress = 0
        sceneMessage = "Computing the cameras of this Object Capture run (made before G-Model saved them). This runs once; it takes a few minutes."
        let (ctx, flag) = context(engine: "Cameras")
        cancelFlag = flag
        Task.detached(priority: .userInitiated) {
            do {
                let r = try await ObjectCapture.computeCameras(input: p.input, model: model, work: p.work, ctx: ctx)
                await MainActor.run {
                    self.running = false
                    self.computingCameras = false
                    if r.registered {
                        self.project?.posesMissing = false
                        self.loadScene()
                        self.review()
                        self.sceneMessage = r.note
                    } else {
                        // Not reliable enough: rebuild with Object Capture so model and cameras come from one session.
                        self.sceneMessage = r.note + " Rebuilding the run with Object Capture so the model and its cameras come from the same session (a new align_ run, opened here when it finishes)."
                        self.run(.rebuild)
                    }
                }
            } catch {
                await MainActor.run {
                    self.running = false
                    self.computingCameras = false
                    self.sceneMessage = ""
                    self.error = "Cameras could not be computed: \(error.localizedDescription)"
                }
            }
        }
    }

    private func context(engine: String) -> (PipelineContext, CancelFlag) {
        let flag = CancelFlag()
        let ctx = PipelineContext(
            cancel: flag,
            log: { line in Task { @MainActor in self.appendLog(line) } },
            step: { name, status, secs, note in Task { @MainActor in self.updateStep(engine: engine, name: name, status: status, seconds: secs, note: note) } },
            progress: { f in Task { @MainActor in self.progress = min(1, max(0, f)) } })
        return (ctx, flag)
    }

    private func appendLog(_ line: String) {
        log.append(line)
        if log.count > 3000 { log.removeFirst(log.count - 2000) }
    }

    private func updateStep(engine: String, name: String, status: StepStatus, seconds: Double, note: String) {
        if let i = steps.firstIndex(where: { $0.name == name }) {
            steps[i].status = status
            if seconds > 0 { steps[i].seconds = seconds }
            if !note.isEmpty { steps[i].note = note }
        } else {
            steps.append(StepRecord(engine: engine, name: name, status: status, seconds: seconds, note: note))
        }
    }

    func review() {
        guard let p = project else { return }
        reviewing = true
        let (ctx, _) = context(engine: "Review")
        Task.detached(priority: .userInitiated) {
            do {
                let list = try await Alignment.review(p, ctx: ctx)
                await MainActor.run {
                    self.images = list
                    self.reviewing = false
                    if self.leftImage == nil { self.leftImage = list.first { $0.model == 0 }?.name }
                    if self.rightImage == nil { self.rightImage = (list.first { $0.model == nil } ?? list.first { ($0.model ?? 0) > 0 })?.name }
                }
            } catch {
                await MainActor.run { self.reviewing = false; self.error = error.localizedDescription }
            }
        }
    }

    // MARK: Tie points

    func addTie() {
        let t = TiePoint(name: "T\(ties.count + 1)")
        ties.append(t)
        selectedTie = t.id
    }

    func deleteTie(_ id: UUID) {
        ties.removeAll { $0.id == id }
        if selectedTie == id { selectedTie = ties.last?.id }
    }

    /// Click in an image: sets the selected tie point's position there (creates a tie point if none is selected).
    func mark(image: String, at p: CGPoint) {
        if selectedTie == nil || !ties.contains(where: { $0.id == selectedTie }) { addTie() }
        guard let i = ties.firstIndex(where: { $0.id == selectedTie }) else { return }
        ties[i].marks[image] = p
    }

    func removeMark(image: String, tie: UUID) {
        if let i = ties.firstIndex(where: { $0.id == tie }) { ties[i].marks[image] = nil }
    }

    /// Next tie point: keeps the same two images, ready for the next feature.
    func nextTie() { addTie() }

    func choosePhotos() {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = false
        p.allowsMultipleSelection = true
        p.allowedContentTypes = [.jpeg, .png, .tiff, .heic]
        p.message = "Choose photos to add to the model"
        if p.runModal() == .OK { newPhotos = p.urls }
    }

    // MARK: Run

    func run(_ action: Alignment.Action) {
        guard let p = project, !running else { return }
        running = true
        error = nil
        steps = []
        log = []
        progress = 0
        lastResult = nil
        let (ctx, flag) = context(engine: "Alignment")
        cancelFlag = flag
        let options = self.options
        let tools = Tool.allCases.reduce(into: [String: String]()) { d, t in if let u = ToolLocator.locate(t) { d[t.rawValue] = u.path } }
        Task.detached(priority: .userInitiated) {
            do {
                let (result, folder) = try await Alignment.run(action, project: p, options: options, ctx: ctx)
                await MainActor.run {
                    self.running = false
                    self.lastResult = result
                    self.lastRun = folder
                    let report = RunReport(created: ISO8601DateFormatter().string(from: Date()), inputFolder: p.input.root.path,
                                           images: result.imagesTotal, masks: p.input.maskCount, fromGFrames: p.input.fromGFrames,
                                           sourceVideo: p.input.sourceVideo, quality: options.quality.rawValue,
                                           matcher: result.settings["matcher"] ?? "from the original run",
                                           engines: [result], steps: self.steps, tools: tools, errors: [])
                    try? report.write(to: folder)
                    let previous = (try? Data(contentsOf: p.runFolder.appendingPathComponent("report.json")))
                        .flatMap { try? JSONDecoder().decode(RunReport.self, from: $0) }
                    self.reportWriting = true
                    Task { @MainActor in
                        await MethodReport.writeRunReport(report, folder: folder, input: p.input, previous: previous, action: action.title)
                        self.reportWriting = false
                    }
                    // Show the new run straight away (its photos, cameras and model).
                    let keepResult = result
                    self.open(folder)
                    self.lastResult = keepResult
                    self.lastRun = folder
                }
            } catch {
                await MainActor.run {
                    self.running = false
                    self.error = error.localizedDescription
                }
            }
        }
    }

    func cancel() { cancelFlag?.cancel() }
}
