import Foundation
import SQLite3

/// Minimal access to a COLMAP database (SQLite): image list, and injection of manual tie points.
/// The tie-point injection mirrors validation/alignment/ties.py, tested with pycolmap on a synthetic scene
/// split into two groups with no automatic matches: 6 or more tie points joined the groups into one model.
final class ColmapDB {
    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    static let maxImageID: Int64 = 2147483647

    init(_ url: URL) throws {
        if sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) != SQLITE_OK {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close(db)
            db = nil
            throw GModelError.unsupported("Could not open the COLMAP database: \(msg)")
        }
    }

    deinit { sqlite3_close(db) }

    private func fail(_ what: String) -> GModelError {
        .unsupported("COLMAP database \(what): \(db.map { String(cString: sqlite3_errmsg($0)) } ?? "")")
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let s = st else { throw fail("query failed") }
        return s
    }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw fail("command failed") }
    }

    func imageCount() -> Int {
        guard let st = try? prepare("SELECT COUNT(*) FROM images") else { return 0 }
        defer { sqlite3_finalize(st) }
        return sqlite3_step(st) == SQLITE_ROW ? Int(sqlite3_column_int64(st, 0)) : 0
    }

    func images() -> [(id: Int64, name: String)] {
        guard let st = try? prepare("SELECT image_id, name FROM images ORDER BY image_id") else { return [] }
        defer { sqlite3_finalize(st) }
        var out: [(Int64, String)] = []
        while sqlite3_step(st) == SQLITE_ROW {
            let id = sqlite3_column_int64(st, 0)
            let name = sqlite3_column_text(st, 1).map { String(cString: $0) } ?? ""
            out.append((id, name))
        }
        return out
    }

    static func pairID(_ a: Int64, _ b: Int64) -> Int64 {
        a < b ? a * maxImageID + b : b * maxImageID + a
    }

    private func blob(_ st: OpaquePointer, _ col: Int32) -> Data {
        let n = Int(sqlite3_column_bytes(st, col))
        guard n > 0, let p = sqlite3_column_blob(st, col) else { return Data() }
        return Data(bytes: p, count: n)
    }

    private func bind(_ st: OpaquePointer, _ i: Int32, _ d: Data) {
        _ = d.withUnsafeBytes { raw in
            sqlite3_bind_blob(st, i, raw.baseAddress, Int32(d.count), ColmapDB.transient)
        }
    }

    /// One manual tie point: the same physical feature marked in two or more images (pixel coordinates).
    struct Mark: Codable, Hashable {
        var image: String
        var x: Double
        var y: Double
        /// An existing keypoint to re-use instead of adding one (control points must reach the keypoint
        /// that already carries the 3D point, or the mapper cannot use the link).
        var keypoint: Int? = nil
    }

    /// The database camera of an image: its intrinsics and whether the focal length came from EXIF.
    func camera(forImage name: String) -> (CameraIntrinsics, prior: Bool)? {
        guard let st = try? prepare("SELECT c.model, c.width, c.height, c.params, c.prior_focal_length FROM images i JOIN cameras c ON i.camera_id = c.camera_id WHERE i.name = ?") else { return nil }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, name, -1, ColmapDB.transient)
        guard sqlite3_step(st) == SQLITE_ROW else { return nil }
        let model = Int(sqlite3_column_int64(st, 0))
        let w = Int(sqlite3_column_int64(st, 1)), h = Int(sqlite3_column_int64(st, 2))
        let d = blob(st, 3)
        let prior = sqlite3_column_int64(st, 4) != 0
        let params: [Double] = d.withUnsafeBytes { raw in (0..<(d.count / 8)).map { raw.loadUnaligned(fromByteOffset: $0 * 8, as: Double.self) } }
        guard let pc = CameraIntrinsics.paramCount[model] else { return nil }
        return (CameraIntrinsics(model: pc.0, width: w, height: h, params: params), prior)
    }

    /// Appends one keypoint per mark (identity shape, zero descriptor) and writes every pairwise correspondence
    /// to `matches` and to the verified `two_view_geometries` inliers. Returns the number of image pairs touched.
    @discardableResult
    func inject(ties: [[Mark]]) throws -> Int {
        let ids = Dictionary(images().map { ($0.name, $0.id) }, uniquingKeysWith: { a, _ in a })
        var base: [Int64: Int] = [:]
        var newPoints: [Int64: [SIMD2<Float>]] = [:]
        var marks: [[(Int64, UInt32)]] = []
        for tie in ties {
            var row: [(Int64, UInt32)] = []
            for m in tie {
                guard let iid = ids[m.image] else { throw GModelError.unsupported("Image \(m.image) is not in the COLMAP database.") }
                if let kp = m.keypoint {
                    row.append((iid, UInt32(kp)))
                    continue
                }
                if base[iid] == nil {
                    let st = try prepare("SELECT rows FROM keypoints WHERE image_id = ?")
                    sqlite3_bind_int64(st, 1, iid)
                    base[iid] = sqlite3_step(st) == SQLITE_ROW ? Int(sqlite3_column_int64(st, 0)) : 0
                    sqlite3_finalize(st)
                    newPoints[iid] = []
                }
                let k = base[iid]! + newPoints[iid]!.count
                row.append((iid, UInt32(k)))
                newPoints[iid]!.append(SIMD2(Float(m.x), Float(m.y)))
            }
            marks.append(row)
        }
        try exec("BEGIN TRANSACTION")
        do {
            for (iid, pts) in newPoints {
                // Keypoints: append rows of `cols` floats (COLMAP 4: x, y, a11, a12, a21, a22).
                var rows = 0, cols = 6
                var data = Data()
                let st = try prepare("SELECT rows, cols, data FROM keypoints WHERE image_id = ?")
                sqlite3_bind_int64(st, 1, iid)
                if sqlite3_step(st) == SQLITE_ROW {
                    rows = Int(sqlite3_column_int64(st, 0))
                    cols = max(2, Int(sqlite3_column_int64(st, 1)))
                    data = blob(st, 2)
                }
                sqlite3_finalize(st)
                for p in pts {
                    var r = [Float](repeating: 0, count: cols)
                    r[0] = p.x
                    r[1] = p.y
                    if cols >= 6 { r[2] = 1; r[5] = 1 } else if cols == 4 { r[2] = 1 }
                    r.withUnsafeBytes { data.append(contentsOf: $0) }
                }
                let ins = try prepare("INSERT OR REPLACE INTO keypoints (image_id, rows, cols, data) VALUES (?, ?, ?, ?)")
                sqlite3_bind_int64(ins, 1, iid)
                sqlite3_bind_int64(ins, 2, Int64(rows + pts.count))
                sqlite3_bind_int64(ins, 3, Int64(cols))
                bind(ins, 4, data)
                guard sqlite3_step(ins) == SQLITE_DONE else { sqlite3_finalize(ins); throw fail("keypoint write failed") }
                sqlite3_finalize(ins)

                // Descriptors: append zero rows so keypoint and descriptor counts stay equal.
                let ds = try prepare("SELECT rows, cols, data FROM descriptors WHERE image_id = ?")
                sqlite3_bind_int64(ds, 1, iid)
                if sqlite3_step(ds) == SQLITE_ROW {
                    let drows = Int(sqlite3_column_int64(ds, 0)), dcols = Int(sqlite3_column_int64(ds, 1))
                    var ddata = blob(ds, 2)
                    sqlite3_finalize(ds)
                    ddata.append(Data(count: pts.count * dcols))
                    let up = try prepare("UPDATE descriptors SET rows = ?, data = ? WHERE image_id = ?")
                    sqlite3_bind_int64(up, 1, Int64(drows + pts.count))
                    bind(up, 2, ddata)
                    sqlite3_bind_int64(up, 3, iid)
                    guard sqlite3_step(up) == SQLITE_DONE else { sqlite3_finalize(up); throw fail("descriptor write failed") }
                    sqlite3_finalize(up)
                } else {
                    sqlite3_finalize(ds)
                }
            }

            // Pairwise correspondences.
            var pairs: [Int64: [UInt32]] = [:]
            for row in marks {
                for i in 0..<row.count {
                    for j in (i + 1)..<row.count {
                        var (a, ka) = row[i]
                        var (b, kb) = row[j]
                        if a == b { continue }
                        if a > b { swap(&a, &b); swap(&ka, &kb) }
                        pairs[ColmapDB.pairID(a, b), default: []] += [ka, kb]
                    }
                }
            }
            for (pid, flat) in pairs {
                let count = flat.count / 2
                let add = flat.withUnsafeBytes { Data($0) }
                // matches
                let sm = try prepare("SELECT rows, data FROM matches WHERE pair_id = ?")
                sqlite3_bind_int64(sm, 1, pid)
                if sqlite3_step(sm) == SQLITE_ROW {
                    let r = Int(sqlite3_column_int64(sm, 0))
                    var d = blob(sm, 1)
                    sqlite3_finalize(sm)
                    d.append(add)
                    let up = try prepare("UPDATE matches SET rows = ?, cols = 2, data = ? WHERE pair_id = ?")
                    sqlite3_bind_int64(up, 1, Int64(r + count))
                    bind(up, 2, d)
                    sqlite3_bind_int64(up, 3, pid)
                    guard sqlite3_step(up) == SQLITE_DONE else { sqlite3_finalize(up); throw fail("match write failed") }
                    sqlite3_finalize(up)
                } else {
                    sqlite3_finalize(sm)
                    let ins = try prepare("INSERT INTO matches (pair_id, rows, cols, data) VALUES (?, ?, 2, ?)")
                    sqlite3_bind_int64(ins, 1, pid)
                    sqlite3_bind_int64(ins, 2, Int64(count))
                    bind(ins, 3, add)
                    guard sqlite3_step(ins) == SQLITE_DONE else { sqlite3_finalize(ins); throw fail("match write failed") }
                    sqlite3_finalize(ins)
                }
                // verified geometry: append to existing inliers, or create an uncalibrated (config 3) entry
                let sg = try prepare("SELECT rows, data FROM two_view_geometries WHERE pair_id = ?")
                sqlite3_bind_int64(sg, 1, pid)
                var existing: (Int, Data)?
                if sqlite3_step(sg) == SQLITE_ROW {
                    let r = Int(sqlite3_column_int64(sg, 0))
                    if r > 0 { existing = (r, blob(sg, 1)) }
                }
                sqlite3_finalize(sg)
                if let ex = existing {
                    let r = ex.0
                    var d = ex.1
                    d.append(add)
                    let up = try prepare("UPDATE two_view_geometries SET rows = ?, cols = 2, data = ? WHERE pair_id = ?")
                    sqlite3_bind_int64(up, 1, Int64(r + count))
                    bind(up, 2, d)
                    sqlite3_bind_int64(up, 3, pid)
                    guard sqlite3_step(up) == SQLITE_DONE else { sqlite3_finalize(up); throw fail("geometry write failed") }
                    sqlite3_finalize(up)
                } else {
                    let ins = try prepare("INSERT OR REPLACE INTO two_view_geometries (pair_id, rows, cols, data, config) VALUES (?, ?, 2, ?, 3)")
                    sqlite3_bind_int64(ins, 1, pid)
                    sqlite3_bind_int64(ins, 2, Int64(count))
                    bind(ins, 3, add)
                    guard sqlite3_step(ins) == SQLITE_DONE else { sqlite3_finalize(ins); throw fail("geometry write failed") }
                    sqlite3_finalize(ins)
                }
            }
            try exec("COMMIT")
            return pairs.count
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
}
