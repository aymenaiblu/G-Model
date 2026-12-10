import Foundation
import SwiftUI
import AppKit

enum EngineChoice: String, CaseIterable, Identifiable {
    case both = "Both (compare)"
    case colmap = "COLMAP + OpenMVS"
    case objectCapture = "Apple Object Capture"
    var id: String { rawValue }
    var engines: [Engine] {
        switch self {
        case .both: return [.colmapOpenMVS, .objectCapture]
        case .colmap: return [.colmapOpenMVS]
        case .objectCapture: return [.objectCapture]
        }
    }
}

enum ViewerItem: Equatable {
    case cloud(URL)
    case mesh(URL)
    var url: URL { switch self { case .cloud(let u), .mesh(let u): return u } }
    var label: String {
        switch self {
        case .cloud(let u): return "Point cloud · \(u.lastPathComponent)"
        case .mesh(let u): return "Mesh · \(u.lastPathComponent)"
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    // Input and options
    @Published var input: InputSet?
    /// 360° photos found in the chosen folder (converted to perspective views before reconstruction).
    @Published var pano: Panorama360.Survey?
    @Published var convert360 = true
    @Published var inputError: String?
    @Published var choice: EngineChoice = .both
    @Published var options = RunOptions()
    @Published var outputParent: URL?

    // Run state
    @Published var running = false
    @Published var steps: [StepRecord] = []
    @Published var log: [String] = []
    @Published var progress: Double = 0
    @Published var currentEngine: String = ""
    @Published var results: [EngineResult] = []
    @Published var runError: String?
    /// The latest reconstruction (remembered between launches, so the Alignment tab can open it straight away).
    @Published var runFolder: URL? = UserDefaults.standard.string(forKey: "lastRunFolder").map { URL(fileURLWithPath: $0) }
        .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } {
        didSet { if let f = runFolder { UserDefaults.standard.set(f.path, forKey: "lastRunFolder") } }
    }

    // Viewer
    @Published var viewerItem: ViewerItem?
    @Published var selectedTab = 0

    // Tools
    @Published var toolStatus: [Tool: URL] = [:]

    private var cancelFlag: CancelFlag?

    init() {
        refreshTools()
    }

    var availableOutputs: [ViewerItem] {
        var items: [ViewerItem] = []
        for r in results {
            if let p = r.densePLY { items.append(.cloud(URL(fileURLWithPath: p))) }
            if let p = r.sparsePLY { items.append(.cloud(URL(fileURLWithPath: p))) }
            if let p = r.meshOBJ { items.append(.mesh(URL(fileURLWithPath: p))) }
            if let p = r.meshUSDZ { items.append(.mesh(URL(fileURLWithPath: p))) }
        }
        return items
    }

    var colmapReady: Bool {
        let needed: [Tool] = options.makeDense
            ? (options.makeMesh ? [.colmap, .interfaceCOLMAP, .densify, .reconstructMesh, .textureMesh] : [.colmap, .interfaceCOLMAP, .densify])
            : [.colmap]
        return needed.allSatisfy { toolStatus[$0] != nil }
    }

    func refreshTools() {
        Task.detached {
            var found: [Tool: URL] = [:]
            for t in Tool.allCases { if let u = ToolLocator.locate(t) { found[t] = u } }
            await MainActor.run { self.toolStatus = found }
        }
    }

    // MARK: Input

    func chooseInput() {
        let p = NSOpenPanel()
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.message = "Choose a G-Frames output folder (or any folder of photos)"
        p.prompt = "Choose"
        if p.runModal() == .OK, let u = p.url { load(u) }
    }

    func load(_ url: URL) {
        do {
            let set = try InputSet.scan(url)
            input = set
            pano = set.rig == nil ? Panorama360.survey(set.images) : nil
            inputError = nil
            outputParent = set.imagesFolder.deletingLastPathComponent()
            results = []
            steps = []
            runFolder = nil
        } catch {
            input = nil
            inputError = error.localizedDescription
        }
    }

    func chooseOutput() {
        let p = NSOpenPanel()
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        p.prompt = "Choose"
        if let o = outputParent { p.directoryURL = o }
        if p.runModal() == .OK, let u = p.url { outputParent = u }
    }

    // MARK: Run

    func start() {
        guard let input, let parent = outputParent, !running else { return }
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd_HHmm"
        let base = input.imagesFolder.deletingLastPathComponent().lastPathComponent
        let folder = parent.appendingPathComponent("\(base)_gmodel", isDirectory: true)
            .appendingPathComponent("run_\(stamp.string(from: Date()))", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            runError = error.localizedDescription
            return
        }
        runFolder = folder
        running = true
        runError = nil
        results = []
        steps = []
        log = []
        progress = 0
        let flag = CancelFlag()
        cancelFlag = flag
        let engines = choice.engines
        let options = self.options
        let pano = convert360 ? self.pano : nil
        let tools = toolStatus.reduce(into: [String: String]()) { $0[$1.key.rawValue] = $1.value.path }
        let app = self

        Task.detached(priority: .userInitiated) {
            var results: [EngineResult] = []
            var errors: [String] = []
            var input = input
            if let pano {
                // 360° photos → 16 perspective views per shot with masks, in the run folder.
                let ctx = PipelineContext(
                    cancel: flag,
                    log: { line in Task { @MainActor in app.appendLog(line) } },
                    step: { name, status, secs, note in
                        Task { @MainActor in app.updateStep(engine: "360° views", name: name, status: status, seconds: secs, note: note) }
                    },
                    progress: { f in Task { @MainActor in app.progress = min(1, max(0, f)) / Double(engines.count) } })
                do {
                    await MainActor.run { app.currentEngine = "360° views" }
                    _ = try Panorama360.prepare(input.images, survey: pano, out: folder.appendingPathComponent("views360", isDirectory: true), ctx: ctx)
                    input = try InputSet.scan(folder.appendingPathComponent("views360", isDirectory: true))
                } catch {
                    let message = (error as? GModelError).map { e -> String in if case .cancelled = e { return "Cancelled" }; return e.localizedDescription } ?? error.localizedDescription
                    let original = input
                    await MainActor.run {
                        app.finish(results: [], errors: ["360° views: \(message)"], folder: folder, input: original, options: options, tools: tools)
                    }
                    return
                }
            }
            let summary360 = pano.map { p in
                "\(p.summary) → \(Panorama360.layout.count) views of \(Int(Panorama360.fov))° per shot (\(input.images.count) views), \(Int(Panorama360.nadirMaskDegrees))° around straight down masked; \(input.rig?.calibration ?? "")"
            }
            for (i, engine) in engines.enumerated() {
                await MainActor.run { app.currentEngine = engine.rawValue }
                let ctx = PipelineContext(
                    cancel: flag,
                    log: { line in Task { @MainActor in app.appendLog(line) } },
                    step: { name, status, secs, note in
                        Task { @MainActor in app.updateStep(engine: engine.rawValue, name: name, status: status, seconds: secs, note: note) }
                    },
                    progress: { f in
                        Task { @MainActor in app.progress = (Double(i) + min(1, max(0, f))) / Double(engines.count) }
                    })
                do {
                    let r: EngineResult
                    switch engine {
                    case .colmapOpenMVS: r = try await ColmapOpenMVS.run(input: input, out: folder, options: options, ctx: ctx)
                    case .objectCapture: r = try await ObjectCapture.run(input: input, out: folder, options: options, ctx: ctx)
                    }
                    var r360 = r
                    if let summary360 { r360.settings["360 photos"] = summary360 }
                    results.append(r360)
                    let snapshot = results
                    await MainActor.run { app.results = snapshot }
                } catch {
                    if let ge = error as? GModelError, case .cancelled = ge { errors.append("Cancelled"); break }
                    errors.append("\(engine.rawValue): \(error.localizedDescription)")
                    ctx.log("ERROR: \(error.localizedDescription)")
                }
            }
            let finalResults = results
            let finalErrors = errors
            let finalInput = input
            await MainActor.run {
                app.finish(results: finalResults, errors: finalErrors, folder: folder, input: finalInput, options: options, tools: tools)
            }
        }
    }

    func cancel() {
        cancelFlag?.cancel()
    }

    private func appendLog(_ line: String) {
        log.append(line)
        if log.count > 4000 { log.removeFirst(log.count - 3000) }
    }

    private func updateStep(engine: String, name: String, status: StepStatus, seconds: Double, note: String) {
        if let i = steps.firstIndex(where: { $0.engine == engine && $0.name == name }) {
            steps[i].status = status
            if seconds > 0 { steps[i].seconds = seconds }
            if !note.isEmpty { steps[i].note = note }
        } else {
            steps.append(StepRecord(engine: engine, name: name, status: status, seconds: seconds, note: note))
        }
    }

    private func finish(results: [EngineResult], errors: [String], folder: URL, input: InputSet,
                        options: RunOptions, tools: [String: String]) {
        self.results = results
        running = false
        progress = 1
        currentEngine = ""
        if !errors.isEmpty { runError = errors.joined(separator: "\n") }
        let report = RunReport(created: ISO8601DateFormatter().string(from: Date()),
                               inputFolder: input.root.path, images: input.images.count, masks: input.maskCount,
                               fromGFrames: input.fromGFrames, sourceVideo: input.sourceVideo,
                               quality: options.quality.rawValue, matcher: options.matcher.rawValue,
                               engines: results, steps: steps, tools: tools, errors: errors)
        try? report.write(to: folder)
        reportWriting = true
        Task {
            await MethodReport.writeRunReport(report, folder: folder, input: input)
            self.reportWriting = false
        }
        if let first = availableOutputs.first {
            viewerItem = first
        }
    }

    func revealRun() {
        guard let f = runFolder else { return }
        NSWorkspace.shared.activateFileViewerSelecting([f])
    }

    @Published var reportWriting = false

    /// Opens the PDF method report (or the text report while the PDF is being written).
    func openReport() {
        guard let folder = runFolder else { return }
        let pdf = folder.appendingPathComponent("report.pdf")
        NSWorkspace.shared.open(FileManager.default.fileExists(atPath: pdf.path) ? pdf : folder.appendingPathComponent("report.txt"))
    }

    /// Opens the Word version of the method report (in Word or Pages).
    func openWordReport() {
        guard let folder = runFolder else { return }
        let docx = folder.appendingPathComponent("report.docx")
        if FileManager.default.fileExists(atPath: docx.path) { NSWorkspace.shared.open(docx) }
    }

    func openInViewer(_ item: ViewerItem) {
        viewerItem = item
        selectedTab = 1
    }

    func chooseViewerFile() {
        let p = NSOpenPanel()
        p.allowedContentTypes = []
        p.allowsOtherFileTypes = true
        p.message = "Open a PLY point cloud, or an OBJ / USDZ mesh"
        if p.runModal() == .OK, let u = p.url {
            viewerItem = u.pathExtension.lowercased() == "ply" && (PLY.headerCounts(u)?.faces ?? 0) == 0 ? .cloud(u) : .mesh(u)
        }
    }
}
