import SwiftUI
import MapKit

/// Georeference: an Apple Maps pin (location, height, heading) and optional ground control points.
struct GeoPanel: View {
    @EnvironmentObject var ws: WorkspaceState
    @State private var position: MapCameraPosition = .automatic
    @State private var query = ""
    @State private var searching = false
    @State private var searchError: String?

    var body: some View {
        if let g = ws.geo {
            content(g)
        } else {
            PanelSection(title: "Georeference", subtitle: "Place the model on the Earth: pin its origin on Apple Maps and give the direction of its Y axis, or click ground control points on the model and give their latitude and longitude (3 or more; best from a GNSS survey or a GIS layer).") {
                Button { ws.enableGeoreference(); centreOnOrigin() } label: { Label("Georeference this model", systemImage: "globe.europe.africa") }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private struct Pin: Identifiable {
        var id: String
        var name: String
        var coordinate: CLLocationCoordinate2D
        var origin: Bool
    }

    private func pins(_ g: Georeference) -> [Pin] {
        var p = [Pin(id: "origin", name: "Origin", coordinate: CLLocationCoordinate2D(latitude: g.origin.lat, longitude: g.origin.lon), origin: true)]
        for c in g.controlPoints {
            if let la = c.lat, let lo = c.lon {
                p.append(Pin(id: c.id.uuidString, name: c.name, coordinate: CLLocationCoordinate2D(latitude: la, longitude: lo), origin: false))
            }
        }
        return p
    }

    private func centreOnOrigin() {
        guard let g = ws.geo else { return }
        position = .region(MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: g.origin.lat, longitude: g.origin.lon),
                                              latitudinalMeters: 350, longitudinalMeters: 350))
    }

    @ViewBuilder private func content(_ g: Georeference) -> some View {
        PanelSection(title: "Map", subtitle: "Click the map to place the \(ws.mapTarget == nil ? "origin pin" : "selected control point").") {
            HStack {
                TextField("Search a place", text: $query).onSubmit { search() }
                Button("Find") { search() }.disabled(query.isEmpty || searching)
            }
            if let e = searchError { Text(e).font(.caption).foregroundStyle(.red) }
            MapReader { proxy in
                Map(position: $position) {
                    ForEach(pins(g)) { p in
                        Marker(p.name, coordinate: p.coordinate).tint(p.origin ? Color.red : Color.blue)
                    }
                }
                .mapStyle(.hybrid)
                .onTapGesture { pt in
                    if let c = proxy.convert(pt, from: .local) { ws.mapClicked(lat: c.latitude, lon: c.longitude) }
                }
            }
            .frame(height: 260)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .onAppear { centreOnOrigin() }
            Picker("Map click sets", selection: $ws.mapTarget) {
                Text("Origin pin").tag(UUID?.none)
                ForEach(g.controlPoints) { c in Text(c.name).tag(UUID?.some(c.id)) }
            }
        }
        Divider()
        PanelSection(title: "Origin pin", subtitle: "The model origin (0, 0, 0) sits at the pin. Heading: direction of the model's +Y axis, clockwise from north (90 = east).") {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    Text("Latitude")
                    TextField("", value: Binding(get: { g.origin.lat }, set: { ws.setPin(lat: $0) }), format: .number.precision(.fractionLength(0...8)))
                }
                GridRow {
                    Text("Longitude")
                    TextField("", value: Binding(get: { g.origin.lon }, set: { ws.setPin(lon: $0) }), format: .number.precision(.fractionLength(0...8)))
                }
                GridRow {
                    Text("Height (m)")
                    TextField("", value: Binding(get: { g.origin.h }, set: { ws.setPin(h: $0) }), format: .number.precision(.fractionLength(0...3)))
                }
                GridRow {
                    Text("Heading (°)")
                    TextField("", value: Binding(get: { g.headingDegrees }, set: { ws.setPin(heading: $0) }), format: .number.precision(.fractionLength(0...3)))
                        .disabled(g.method == .controlPoints)
                }
            }
            let u = Geo.utm(lat: g.origin.lat, lon: g.origin.lon)
            Text(String(format: "UTM %@: E %.2f  N %.2f", u.label, u.easting, u.northing)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            if g.method == .pin && !ws.metres {
                Label("A pin assumes the model is in metres. Set the scale in Measure first, or use control points.", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        Divider()
        PanelSection(title: "Control points", subtitle: "Pick a point on the model, then enter or click its latitude and longitude. 3+ points fit scale, rotation and position (2+ with Keep level).") {
            Toggle("Keep level (fit plan position, rotation and scale only)", isOn: Binding(get: { g.keepLevel }, set: { ws.setKeepLevel($0) }))
            ForEach(g.controlPoints) { c in ControlPointRow(cp: c) }
            Button { ws.addControlPoint() } label: { Label("Add control point", systemImage: "plus") }
            if let m = ws.fitMessage {
                Text(m).font(.caption).foregroundStyle(g.method == .controlPoints ? Color.secondary : Color.orange).fixedSize(horizontal: false, vertical: true)
            }
            if g.method == .controlPoints {
                Button { ws.applyGeoreferenceToModel() } label: { Label("Apply to model (metres, X east, Y north)", systemImage: "checkmark.seal") }
                    .help("Scales and turns the model with the fitted transform, so the model's own coordinates become local east-north-up metres.")
            }
        }
        Divider()
        Button(role: .destructive) { ws.removeGeoreference() } label: { Label("Remove georeference", systemImage: "trash") }
    }

    private func search() {
        guard !query.isEmpty else { return }
        searching = true
        searchError = nil
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = query
        MKLocalSearch(request: req).start { resp, err in
            Task { @MainActor in
                searching = false
                if let item = resp?.mapItems.first {
                    position = .region(MKCoordinateRegion(center: item.placemark.coordinate, latitudinalMeters: 500, longitudinalMeters: 500))
                } else {
                    searchError = err?.localizedDescription ?? "No place found."
                }
            }
        }
    }
}

struct ControlPointRow: View {
    @EnvironmentObject var ws: WorkspaceState
    let cp: Georeference.ControlPoint

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Toggle("", isOn: Binding(get: { cp.use }, set: { var c = cp; c.use = $0; ws.updateControlPoint(c) })).labelsHidden()
                TextField("Name", text: Binding(get: { cp.name }, set: { var c = cp; c.name = $0; ws.updateControlPoint(c) }))
                    .textFieldStyle(.plain).font(.callout.bold())
                Spacer()
                if let r = cp.residual { Text(String(format: "±%.3f m", r)).font(.caption).monospacedDigit().foregroundStyle(r > 0.1 ? Color.orange : Color.secondary) }
                Button { ws.deleteControlPoint(cp.id) } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
            }
            HStack {
                Button(cp.model == nil ? "Pick on model" : "Re-pick") { ws.mapTarget = cp.id; ws.tool = .controlPoint(cp.id) }
                    .controlSize(.small)
                if let p = cp.modelPoint {
                    let w = ws.world(p)
                    Text(String(format: "%.2f, %.2f, %.2f", w.x, w.y, w.z)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                } else {
                    Text("no model point").font(.caption).foregroundStyle(.orange)
                }
            }
            HStack(spacing: 4) {
                TextField("lat", value: Binding(get: { cp.lat }, set: { var c = cp; c.lat = $0; ws.updateControlPoint(c) }),
                          format: .number.precision(.fractionLength(0...8)))
                TextField("lon", value: Binding(get: { cp.lon }, set: { var c = cp; c.lon = $0; ws.updateControlPoint(c) }),
                          format: .number.precision(.fractionLength(0...8)))
                TextField("h", value: Binding(get: { cp.h }, set: { var c = cp; c.h = $0; ws.updateControlPoint(c) }),
                          format: .number.precision(.fractionLength(0...3)))
                    .frame(width: 60)
            }
            .font(.caption)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(ws.mapTarget == cp.id ? Color.blue.opacity(0.12) : Color.secondary.opacity(0.06)))
        .onTapGesture { ws.mapTarget = cp.id }
    }
}
