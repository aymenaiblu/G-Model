import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// G-Model colour: palm green (#2E6B4E), from the date palms of the Ghadames oasis gardens.
/// Each app in the project uses the same Ghadames mark on its own colour.
enum Theme {
    static let accent = Color(red: 0x2E / 255.0, green: 0x6B / 255.0, blue: 0x4E / 255.0)
}

/// Light or dark appearance chosen in the app (View › Appearance), independent of the system setting.
enum AppAppearance: String, CaseIterable, Identifiable {
    case system = "Match System", light = "Light", dark = "Dark"
    var id: String { rawValue }
    var scheme: ColorScheme? { self == .light ? .light : (self == .dark ? .dark : nil) }
    var icon: String { self == .light ? "sun.max" : (self == .dark ? "moon" : "circle.lefthalf.filled") }

    static var current: AppAppearance { AppAppearance(rawValue: UserDefaults.standard.string(forKey: "appAppearance") ?? "") ?? .system }

    /// Applies to every window, sheet and open panel.
    @MainActor static func apply(_ a: AppAppearance) {
        switch a {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

/// Author credit shown in every app built for this research.
enum Credit {
    static let line = "Developed by Aymen Aiblu"
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        AppAppearance.apply(AppAppearance.current)
        NSApp.activate()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct GModelApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var app = AppState()
    @StateObject private var workspace = WorkspaceState()
    @StateObject private var alignment = AlignmentState()
    @StateObject private var drawings = DrawingState()
    @AppStorage("appAppearance") private var appearance = AppAppearance.system.rawValue

    var body: some Scene {
        WindowGroup("G-Model") {
            ContentView()
                .environmentObject(app)
                .environmentObject(workspace)
                .environmentObject(alignment)
                .environmentObject(drawings)
                .tint(Theme.accent)
                .frame(minWidth: 1100, minHeight: 700)
                .preferredColorScheme((AppAppearance(rawValue: appearance) ?? .system).scheme)
                .onChange(of: appearance) { _, v in AppAppearance.apply(AppAppearance(rawValue: v) ?? .system) }
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Image Folder…") { app.chooseInput() }
                    .keyboardShortcut("o", modifiers: .command)
                Button("Open Model…") { app.selectedTab = 1; workspace.choose() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .saveItem) {
                Button("Save Model Edits") { workspace.saveSidecar() }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(workspace.model == nil)
                Button("Export Model…") { app.selectedTab = 1; workspace.chooseExportFolder() }
                    .disabled(workspace.model == nil)
            }
            CommandGroup(replacing: .undoRedo) {
                Button("Undo Model Edit") { workspace.undo() }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!workspace.canUndo)
                Button("Redo Model Edit") { workspace.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!workspace.canRedo)
            }
            CommandGroup(after: .toolbar) {
                Picker("Appearance", selection: $appearance) {
                    ForEach(AppAppearance.allCases) { Text($0.rawValue).tag($0.rawValue) }
                }
                Divider()
                ForEach(ViewPreset.allCases) { p in
                    Button("\(p.rawValue) View") { app.selectedTab = 1; workspace.setView(p) }
                        .keyboardShortcut(KeyEquivalent(Character(String(ViewPreset.allCases.firstIndex(of: p)! + 1))), modifiers: .command)
                }
                Divider()
                Toggle("Orthographic", isOn: $workspace.orthographic)
                Toggle("Axes", isOn: $workspace.showAxes)
                Toggle("Grid", isOn: $workspace.showGrid)
            }
        }
        Settings {
            SettingsView()
                .environmentObject(app)
                .tint(Theme.accent)
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var ws: WorkspaceState

    var body: some View {
        TabView(selection: $app.selectedTab) {
            ReconstructView()
                .tabItem { Label("Reconstruct", systemImage: "cube.transparent") }
                .tag(0)
            ModelView()
                .tabItem { Label("Model", systemImage: "rotate.3d") }
                .tag(1)
            AlignmentView()
                .tabItem { Label("Alignment", systemImage: "point.3.connected.trianglepath.dotted") }
                .tag(2)
            DrawingsView()
                .tabItem { Label("Plans & Sections", systemImage: "square.split.diagonal.2x2") }
                .tag(3)
        }
        .padding(.top, 4)
        .overlay(alignment: .topTrailing) {
            AppearanceButton().padding(.top, 8).padding(.trailing, 12)
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let u = urls.first, !app.running else { return false }
            let modelTypes: Set<String> = ["obj", "ply", "usdz", "usd", "usdc", "usda", "stl", "dae", "abc", "scn", "e57", "pts", "xyz", "rcs", "rcp"]
            if modelTypes.contains(u.pathExtension.lowercased()) {
                app.selectedTab = 1
                ws.open(u)
            } else {
                app.load(u)
                app.selectedTab = 0
            }
            return true
        }
    }
}

/// Light / dark / system switch, always visible at the top right of the window.
struct AppearanceButton: View {
    @AppStorage("appAppearance") private var appearance = AppAppearance.system.rawValue
    var body: some View {
        Menu {
            Picker("Appearance", selection: $appearance) {
                ForEach(AppAppearance.allCases) { Label($0.rawValue, systemImage: $0.icon).tag($0.rawValue) }
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: (AppAppearance(rawValue: appearance) ?? .system).icon)
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Appearance: light, dark, or match the system")
    }
}

struct SettingsView: View {
    @EnvironmentObject var app: AppState
    @AppStorage(PointBudget.sampledKey) private var sampledPoints = 0
    @AppStorage(PointBudget.loadKey) private var loadPoints = PointBudget.defaultLoad
    @AppStorage(PointBudget.displayKey) private var displayPoints = PointBudget.defaultDisplay
    @AppStorage(PointBudget.drawingKey) private var drawingPoints = PointBudget.defaultDrawings

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Command-line tools").font(.headline)
            Text("G-Model drives your own COLMAP and OpenMVS builds. They are found automatically; set a path by hand if one is missing.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                ForEach(Tool.allCases) { t in
                    GridRow {
                        Image(systemName: app.toolStatus[t] != nil ? "checkmark.circle.fill" : "xmark.circle")
                            .foregroundStyle(app.toolStatus[t] != nil ? .green : .red)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(t.rawValue)
                            Text(app.toolStatus[t]?.path ?? "not found").font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        .frame(width: 330, alignment: .leading)
                        Button("Choose…") { choose(t) }
                        Button("Reset") { ToolLocator.setOverride(t, nil); app.refreshTools() }
                            .disabled(ToolLocator.override(t) == nil)
                    }
                }
            }
            HStack {
                Button("Search Again") { app.refreshTools() }
                Spacer()
                Text("RefineMesh is optional.").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            pointClouds
        }
        .padding(20)
        .frame(width: 600)
    }

    private var pointClouds: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Point clouds").font(.headline)
            Text("No limit is fixed: raise these for large models if the Mac has the memory (roughly 40 bytes per point while G-Model works on a cloud).")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Picker("Cloud sampled from an Object Capture mesh", selection: $sampledPoints) {
                Text("By quality (1 / 3 / 6 million)").tag(0)
                ForEach(PointBudget.sampledChoices, id: \.self) { n in Text(PointBudget.label(n)).tag(n) }
            }
            Picker("Largest cloud to load when a file is opened", selection: $loadPoints) {
                ForEach(PointBudget.loadChoices, id: \.self) { n in Text(PointBudget.label(n)).tag(n) }
                Text("Every point").tag(0)
            }
            Picker("Points drawn in the 3D views", selection: $displayPoints) {
                ForEach(PointBudget.displayChoices, id: \.self) { n in Text(PointBudget.label(n)).tag(n) }
            }
            Picker("Points used for plans and sections", selection: $drawingPoints) {
                ForEach(PointBudget.drawingChoices, id: \.self) { n in Text(PointBudget.label(n)).tag(n) }
            }
            Text("The 3D views thin only what they draw; measurements, edits and exports keep every loaded point. A larger loading limit applies to files opened afterwards.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func choose(_ t: Tool) {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = false
        p.treatsFilePackagesAsDirectories = true
        p.message = "Locate the \(t.rawValue) executable (\(t.package))"
        if p.runModal() == .OK, let u = p.url {
            ToolLocator.setOverride(t, u)
            app.refreshTools()
        }
    }
}
