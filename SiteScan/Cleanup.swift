import SwiftUI
import SceneKit
import simd

/// Crop a scan to a box and drop small floating pieces. Works on the saved scan.ply.
enum Cleanup {
    struct Bounds {
        var lo: SIMD3<Float>
        var hi: SIMD3<Float>
    }

    static func bounds(of positions: [SIMD3<Float>]) -> Bounds? {
        guard var lo = positions.first else { return nil }
        var hi = lo
        for p in positions { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        return Bounds(lo: lo, hi: hi)
    }

    /// Returns the new triangle count. Everything outside `box` goes; with `removeFloaters`, pieces that
    /// are tiny compared with the main model (under 3 percent of it, or under 50 triangles) go too.
    @discardableResult
    static func apply(id: String, box: Bounds, removeFloaters: Bool) throws -> ScanSummary {
        let folder = try ScanStorage.folder(for: id)
        let mesh = try PLYReader.load(url: folder.appendingPathComponent("scan.ply"))
        let pos = mesh.positions

        func inside(_ i: UInt32) -> Bool {
            let p = pos[Int(i)]
            return p.x >= box.lo.x && p.x <= box.hi.x && p.y >= box.lo.y && p.y <= box.hi.y &&
                   p.z >= box.lo.z && p.z <= box.hi.z
        }
        var tris: [(UInt32, UInt32, UInt32)] = []
        var t = 0
        while t + 2 < mesh.faces.count {
            let a = mesh.faces[t], b = mesh.faces[t + 1], c = mesh.faces[t + 2]
            if inside(a) && inside(b) && inside(c) { tris.append((a, b, c)) }
            t += 3
        }

        if removeFloaters && !tris.isEmpty {
            var parent = [Int32](repeating: -1, count: pos.count)   // -1: its own root
            func find(_ x: Int) -> Int {
                var r = x
                while parent[r] >= 0 { r = Int(parent[r]) }
                var c = x
                while parent[c] >= 0 { let n = Int(parent[c]); parent[c] = Int32(r); c = n }
                return r
            }
            func union(_ a: Int, _ b: Int) {
                let ra = find(a), rb = find(b)
                if ra != rb { parent[rb] = Int32(ra) }
            }
            for f in tris { union(Int(f.0), Int(f.1)); union(Int(f.1), Int(f.2)) }
            var counts: [Int: Int] = [:]
            for f in tris { counts[find(Int(f.0)), default: 0] += 1 }
            let biggest = counts.values.max() ?? 0
            let limit = max(50, Int(Double(biggest) * 0.03))
            tris = tris.filter { (counts[find(Int($0.0))] ?? 0) >= limit }
        }
        guard !tris.isEmpty else {
            throw NSError(domain: "SiteScan", code: 5,
                          userInfo: [NSLocalizedDescriptionKey: "That would remove the whole scan. Make the box bigger."])
        }

        var remap = [Int32](repeating: -1, count: pos.count)
        var newPos: [SIMD3<Float>] = []
        var newCol: [SIMD4<Float>] = []
        var newFaces: [UInt32] = []
        newFaces.reserveCapacity(tris.count * 3)
        func map(_ v: UInt32) -> UInt32 {
            let i = Int(v)
            if remap[i] < 0 {
                remap[i] = Int32(newPos.count)
                newPos.append(pos[i])
                newCol.append(mesh.colors[i])
            }
            return UInt32(remap[i])
        }
        for f in tris { newFaces.append(map(f.0)); newFaces.append(map(f.1)); newFaces.append(map(f.2)) }

        try Exporter.writePLY(positions: newPos, colors: newCol, faces: newFaces,
                              to: folder.appendingPathComponent("scan.ply"))
        try Exporter.writeOBJ(positions: newPos, colors: newCol, faces: newFaces,
                              to: folder.appendingPathComponent("scan.obj"))
        try Exporter.writeXYZ(positions: newPos, colors: newCol, to: folder.appendingPathComponent("scan.xyz"))
        // These two were made from the old, uncropped scan, so they would be wrong now.
        DensePoints.crop(folder: folder, lo: box.lo, hi: box.hi)
        Texturer.remove(from: folder)
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("scan.usdz"))
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("plan.png"))

        var s = ScanStorage.load(id: id) ?? ScanSummary(id: id, date: Date(), triangles: 0, vertices: 0, width: 0,
                                                       depth: 0, height: 0, floorArea: 0, ceilingHeight: nil,
                                                       lengths: [], areas: [])
        if let b = bounds(of: newPos) {
            s.width = b.hi.x - b.lo.x
            s.height = b.hi.y - b.lo.y
            s.depth = b.hi.z - b.lo.z
        }
        s.triangles = newFaces.count / 3
        s.vertices = newPos.count
        ScanStorage.write(s)
        return s
    }
}

struct CleanupView: View {
    let summary: ScanSummary
    let onDone: () -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = ViewerModel()
    @State private var b: Cleanup.Bounds?
    @State private var lo = SIMD3<Float>(repeating: 0)
    @State private var hi = SIMD3<Float>(repeating: 0)
    @State private var floaters = true
    @State private var working = false
    @State private var error: String?

    var body: some View {
        NavigationView {
            ZStack {
                SceneContainer(scene: model.scene).ignoresSafeArea()
                if model.loading || b == nil { ProgressView("Loading scan") }
                VStack {
                    Spacer()
                    panel
                }
                .padding()
            }
            .navigationTitle("Crop and clean")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { Button("Cancel") { dismiss() } }
            }
        }
        .navigationViewStyle(.stack)
        .onAppear { load() }
    }

    @ViewBuilder
    private var panel: some View {
        if let bb = b {
            VStack(spacing: 6) {
                Text("The yellow box is what you keep. Everything outside it is deleted.")
                    .font(.caption).foregroundColor(.secondary)
                axis("Left / right", 0, bb)
                axis("Floor / top", 1, bb)
                axis("Front / back", 2, bb)
                Toggle("Remove small floating pieces", isOn: $floaters).font(.footnote)
                if let e = error { Text(e).font(.caption).foregroundColor(.orange) }
                HStack {
                    Button("Reset box") { lo = bb.lo; hi = bb.hi; moveBox() }.buttonStyle(.bordered)
                    Spacer()
                    if working {
                        ProgressView()
                    } else {
                        Button("Apply") { apply(bb) }.buttonStyle(.borderedProminent)
                    }
                }
                Text("Applying changes the saved scan and removes its photo texture and floor plan. It cannot be undone.")
                    .font(.caption2).foregroundColor(.secondary)
            }
            .padding(12)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private func axis(_ title: String, _ i: Int, _ bb: Cleanup.Bounds) -> some View {
        let range = bb.lo[i]...max(bb.hi[i], bb.lo[i] + 0.01)
        return HStack(spacing: 8) {
            Text(title).font(.caption).frame(width: 78, alignment: .leading)
            VStack(spacing: 0) {
                Slider(value: Binding(get: { lo[i] }, set: { lo[i] = min($0, hi[i]); moveBox() }), in: range)
                Slider(value: Binding(get: { hi[i] }, set: { hi[i] = max($0, lo[i]); moveBox() }), in: range)
            }
            Text(String(format: "%.2f m", hi[i] - lo[i])).font(.caption.monospacedDigit()).frame(width: 56)
        }
    }

    private func load() {
        model.load(summary)
        DispatchQueue.global(qos: .userInitiated).async {
            guard let folder = try? ScanStorage.folder(for: summary.id),
                  let mesh = try? PLYReader.load(url: folder.appendingPathComponent("scan.ply")),
                  let bb = Cleanup.bounds(of: mesh.positions) else { return }
            DispatchQueue.main.async {
                b = bb; lo = bb.lo; hi = bb.hi
                moveBox()
            }
        }
    }

    private func moveBox() {
        guard let scene = model.scene else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { moveBox() }
            return
        }
        let node: SCNNode
        if let n = scene.rootNode.childNode(withName: "cropbox", recursively: false) {
            node = n
        } else {
            let box = SCNBox(width: 1, height: 1, length: 1, chamferRadius: 0)
            let m = SCNMaterial()
            m.diffuse.contents = UIColor.yellow
            m.lightingModel = .constant
            m.fillMode = .lines
            m.readsFromDepthBuffer = false
            box.materials = [m]
            node = SCNNode(geometry: box)
            node.name = "cropbox"
            node.renderingOrder = 100
            scene.rootNode.addChildNode(node)
        }
        if let box = node.geometry as? SCNBox {
            box.width = CGFloat(max(0.001, hi.x - lo.x))
            box.height = CGFloat(max(0.001, hi.y - lo.y))
            box.length = CGFloat(max(0.001, hi.z - lo.z))
        }
        node.simdPosition = (lo + hi) / 2
    }

    private func apply(_ bb: Cleanup.Bounds) {
        working = true
        error = nil
        let box = Cleanup.Bounds(lo: lo, hi: hi)
        let id = summary.id
        let removeFloaters = floaters
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try Cleanup.apply(id: id, box: box, removeFloaters: removeFloaters)
                DispatchQueue.main.async { working = false; onDone(); dismiss() }
            } catch {
                DispatchQueue.main.async { working = false; self.error = error.localizedDescription }
            }
        }
    }
}
