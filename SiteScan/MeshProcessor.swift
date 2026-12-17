import ARKit
import SceneKit
import UIKit
import simd

/// Owns the scan data. Every read and write of `chunks` happens on `queue`,
/// so the UI thread never waits for mesh work.
final class MeshProcessor {

    private let queue = DispatchQueue(label: "sitescan.mesh", qos: .userInitiated)
    private var chunks: [UUID: MeshChunk] = [:]

    // MARK: Public API

    func reset() {
        queue.async { self.chunks.removeAll() }
    }

    func remove(_ ids: [UUID]) {
        queue.async {
            for id in ids { self.chunks.removeValue(forKey: id) }
        }
    }

    /// Copies the given anchors, colours them from `frame`, and returns new geometry.
    func process(anchors: [ARMeshAnchor], frame: ARFrame, style: DisplayStyle,
                 completion: @escaping ([ChunkUpdate], LiveMetrics) -> Void) {
        queue.async {
            let sampler = FrameSampler(frame: frame)
            var updates: [ChunkUpdate] = []
            for anchor in anchors {
                let chunk = MeshProcessor.read(anchor, previous: self.chunks[anchor.identifier])
                if let s = sampler { MeshProcessor.colourise(chunk, sampler: s) }
                self.chunks[anchor.identifier] = chunk
                updates.append(ChunkUpdate(id: anchor.identifier,
                                           transform: chunk.transform,
                                           geometry: MeshProcessor.makeGeometry(chunk, style: style)))
            }
            let live = MeshProcessor.liveMetrics(Array(self.chunks.values))
            DispatchQueue.main.async { completion(updates, live) }
        }
    }

    /// Rebuilds geometry for every chunk, for example after the display style changes.
    func rebuildAll(style: DisplayStyle, completion: @escaping ([ChunkUpdate]) -> Void) {
        queue.async {
            var updates: [ChunkUpdate] = []
            for (id, chunk) in self.chunks {
                updates.append(ChunkUpdate(id: id, transform: chunk.transform,
                                           geometry: MeshProcessor.makeGeometry(chunk, style: style)))
            }
            DispatchQueue.main.async { completion(updates) }
        }
    }

    /// Exports the whole scan on the processing queue.
    func export(lengths: [Float], areas: [Float], thumbnail: UIImage?, frames: [KeyFrame] = [],
                completion: @escaping (Result<ExportResult, Error>) -> Void) {
        queue.async {
            let list = Array(self.chunks.values)
            let result = Result { try Exporter.export(chunks: list, lengths: lengths,
                                                      areas: areas, thumbnail: thumbnail, frames: frames) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    // MARK: Reading ARKit geometry

    private static func read(_ anchor: ARMeshAnchor, previous: MeshChunk?) -> MeshChunk {
        let g = anchor.geometry
        let chunk = MeshChunk(transform: anchor.transform)

        let vb = g.vertices
        let n = vb.count
        chunk.positions.reserveCapacity(n)
        let vbase = vb.buffer.contents()
        for i in 0..<n {
            let p = vbase.advanced(by: vb.offset + vb.stride * i).assumingMemoryBound(to: Float.self)
            chunk.positions.append(SIMD3<Float>(p[0], p[1], p[2]))
        }

        let nb = g.normals
        chunk.normals.reserveCapacity(n)
        let nbase = nb.buffer.contents()
        let normalCount = nb.count
        for i in 0..<n {
            if i < normalCount {
                let p = nbase.advanced(by: nb.offset + nb.stride * i).assumingMemoryBound(to: Float.self)
                chunk.normals.append(SIMD3<Float>(p[0], p[1], p[2]))
            } else {
                chunk.normals.append(SIMD3<Float>(0, 1, 0))
            }
        }

        let fb = g.faces
        let fbase = fb.buffer.contents()
        let per = fb.indexCountPerPrimitive
        let bpi = fb.bytesPerIndex
        var classBase: UnsafeMutableRawPointer? = nil
        var classStride = 1
        var classOffset = 0
        var classCount = 0
        if let cb = g.classification {
            classBase = cb.buffer.contents()
            classStride = cb.stride
            classOffset = cb.offset
            classCount = cb.count
        }

        if per == 3 && bpi == 4 {
            chunk.faces.reserveCapacity(fb.count * 3)
            chunk.classes.reserveCapacity(fb.count)
            for f in 0..<fb.count {
                let ip = fbase.advanced(by: f * 3 * bpi).assumingMemoryBound(to: UInt32.self)
                let a = ip[0], b = ip[1], c = ip[2]
                guard Int(a) < n, Int(b) < n, Int(c) < n else { continue }
                chunk.faces.append(a)
                chunk.faces.append(b)
                chunk.faces.append(c)
                var cls: UInt8 = 0
                if let base = classBase, f < classCount {
                    cls = base.advanced(by: classOffset + classStride * f)
                        .assumingMemoryBound(to: UInt8.self).pointee
                }
                chunk.classes.append(cls)
            }
        }

        // Colours: start grey, then carry over what we already knew about this area.
        chunk.colors = [SIMD4<Float>](repeating: SIMD4<Float>(0.6, 0.6, 0.6, 1), count: n)
        chunk.scores = [Float](repeating: 0, count: n)
        if let old = previous, !old.positions.isEmpty {
            transferColours(from: old, to: chunk)
        }
        return chunk
    }

    // MARK: Colour carry-over (ARKit re-meshes, so vertex indices change)

    private static let cell: Float = 0.04

    private static func key(_ x: Int32, _ y: Int32, _ z: Int32) -> Int64 {
        let mask: Int64 = 0x1FFFFF
        let kx: Int64 = (Int64(x) & mask) << 42
        let ky: Int64 = (Int64(y) & mask) << 21
        let kz: Int64 = Int64(z) & mask
        return kx | ky | kz
    }

    private static func transferColours(from old: MeshChunk, to new: MeshChunk) {
        var grid = [Int64: Int32](minimumCapacity: old.positions.count)
        for i in 0..<old.positions.count {
            let p = old.positions[i]
            let k = key(Int32(floor(p.x / cell)), Int32(floor(p.y / cell)), Int32(floor(p.z / cell)))
            grid[k] = Int32(i)
        }
        let maxDist2: Float = 0.03 * 0.03
        for i in 0..<new.positions.count {
            let p = new.positions[i]
            let cx = Int32(floor(p.x / cell))
            let cy = Int32(floor(p.y / cell))
            let cz = Int32(floor(p.z / cell))
            var bestIndex = -1
            var bestDist = maxDist2
            search: for dx in Int32(-1)...Int32(1) {
                for dy in Int32(-1)...Int32(1) {
                    for dz in Int32(-1)...Int32(1) {
                        if let j = grid[key(cx + dx, cy + dy, cz + dz)] {
                            let d = simd_distance_squared(old.positions[Int(j)], p)
                            if d < bestDist {
                                bestDist = d
                                bestIndex = Int(j)
                                if d < 0.0001 { break search }
                            }
                        }
                    }
                }
            }
            if bestIndex >= 0 {
                new.colors[i] = old.colors[bestIndex]
                new.scores[i] = old.scores[bestIndex] * 0.95
            }
        }
    }

    // MARK: Colouring from the camera

    private static func colourise(_ chunk: MeshChunk, sampler: FrameSampler) {
        let t = chunk.transform
        for i in 0..<chunk.positions.count {
            let p = chunk.positions[i]
            let w4 = t * SIMD4<Float>(p.x, p.y, p.z, 1)
            let nl = chunk.normals[i]
            let n4 = t * SIMD4<Float>(nl.x, nl.y, nl.z, 0)
            let world = SIMD3<Float>(w4.x, w4.y, w4.z)
            let normal = simd_normalize(SIMD3<Float>(n4.x, n4.y, n4.z))
            if let s = sampler.sample(world: world, normal: normal), s.score > chunk.scores[i] * 1.1 {
                chunk.colors[i] = SIMD4<Float>(s.color.x, s.color.y, s.color.z, 1)
                chunk.scores[i] = s.score
            }
        }
    }

    // MARK: Display geometry

    private static let classColours: [UIColor] = [
        UIColor(white: 0.6, alpha: 0.8),                       // none
        UIColor(red: 0.30, green: 0.55, blue: 1.00, alpha: 0.9), // wall
        UIColor(red: 0.30, green: 0.85, blue: 0.40, alpha: 0.9), // floor
        UIColor(red: 0.70, green: 0.45, blue: 0.95, alpha: 0.9), // ceiling
        UIColor(red: 1.00, green: 0.60, blue: 0.20, alpha: 0.9), // table
        UIColor(red: 1.00, green: 0.35, blue: 0.35, alpha: 0.9), // seat
        UIColor(red: 0.30, green: 0.90, blue: 0.95, alpha: 0.9), // window
        UIColor(red: 1.00, green: 0.90, blue: 0.30, alpha: 0.9)  // door
    ]

    static func makeGeometry(_ c: MeshChunk, style: DisplayStyle) -> SCNGeometry? {
        guard !c.faces.isEmpty, !c.positions.isEmpty else { return nil }
        switch style {
        case .colour:
            return GeometryBuilder.colour(positions: c.positions, colors: c.colors, faces: c.faces)

        case .wire:
            let element = SCNGeometryElement(indices: c.faces, primitiveType: .triangles)
            let geometry = SCNGeometry(sources: [GeometryBuilder.vertexSource(c.positions)], elements: [element])
            let material = SCNMaterial()
            material.diffuse.contents = UIColor(red: 0.25, green: 0.85, blue: 1.0, alpha: 1)
            material.lightingModel = .constant
            material.fillMode = .lines
            material.isDoubleSided = true
            geometry.materials = [material]
            return geometry

        case .surfaces:
            var groups = [[UInt32]](repeating: [], count: 8)
            for f in 0..<c.triangleCount {
                let cls = Int(min(c.classes[f], 7))
                groups[cls].append(c.faces[f * 3])
                groups[cls].append(c.faces[f * 3 + 1])
                groups[cls].append(c.faces[f * 3 + 2])
            }
            var elements: [SCNGeometryElement] = []
            var materials: [SCNMaterial] = []
            for cls in 0..<8 where !groups[cls].isEmpty {
                elements.append(SCNGeometryElement(indices: groups[cls], primitiveType: .triangles))
                let m = SCNMaterial()
                m.diffuse.contents = classColours[cls]
                m.lightingModel = .constant
                m.isDoubleSided = true
                materials.append(m)
            }
            guard !elements.isEmpty else { return nil }
            let geometry = SCNGeometry(sources: [GeometryBuilder.vertexSource(c.positions)], elements: elements)
            geometry.materials = materials
            return geometry
        }
    }

    // MARK: Metrics

    static func liveMetrics(_ chunks: [MeshChunk]) -> LiveMetrics {
        var metrics = LiveMetrics()
        var floorYs: [Float] = []
        var ceilingYs: [Float] = []

        for chunk in chunks {
            let tris = chunk.triangleCount
            metrics.triangles += tris
            let t = chunk.transform
            for f in 0..<tris {
                let cls = chunk.classes[f]
                if cls != 2 && cls != 3 { continue }
                let p0 = worldPoint(t, chunk.positions[Int(chunk.faces[f * 3])])
                let p1 = worldPoint(t, chunk.positions[Int(chunk.faces[f * 3 + 1])])
                let p2 = worldPoint(t, chunk.positions[Int(chunk.faces[f * 3 + 2])])
                let y = (p0.y + p1.y + p2.y) / 3
                if cls == 2 {
                    let area = 0.5 * abs((p1.x - p0.x) * (p2.z - p0.z) - (p2.x - p0.x) * (p1.z - p0.z))
                    metrics.floorArea += area
                    floorYs.append(y)
                } else {
                    ceilingYs.append(y)
                }
            }
        }

        if floorYs.count > 20 && ceilingYs.count > 20 {
            floorYs.sort()
            ceilingYs.sort()
            let floorY = floorYs[floorYs.count / 2]
            let ceilingY = ceilingYs[ceilingYs.count / 2]
            if ceilingY > floorY { metrics.ceilingHeight = ceilingY - floorY }
        }
        return metrics
    }

    static func worldPoint(_ t: simd_float4x4, _ p: SIMD3<Float>) -> SIMD3<Float> {
        let w = t * SIMD4<Float>(p.x, p.y, p.z, 1)
        return SIMD3<Float>(w.x, w.y, w.z)
    }
}
