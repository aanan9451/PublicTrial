import ARKit
import CoreImage
import ImageIO
import SceneKit
import UIKit
import simd

/// One sharp camera picture kept while scanning, with where the camera was.
final class KeyFrame {
    let transform: simd_float4x4          // camera to world
    let fx: Float, fy: Float, cx: Float, cy: Float   // in pixels of the stored picture
    let width: Int, height: Int
    let jpeg: Data
    let depth: [Float]
    let conf: [UInt8]
    let dw: Int, dh: Int

    init(transform: simd_float4x4, fx: Float, fy: Float, cx: Float, cy: Float, width: Int, height: Int,
         jpeg: Data, depth: [Float], conf: [UInt8], dw: Int, dh: Int) {
        self.transform = transform
        self.fx = fx; self.fy = fy; self.cx = cx; self.cy = cy
        self.width = width; self.height = height
        self.jpeg = jpeg
        self.depth = depth; self.conf = conf; self.dw = dw; self.dh = dh
    }
}

/// Collects key frames while recording: a new one when the camera has moved or turned enough.
final class KeyFrameStore {
    static let maxFrames = 60
    private let queue = DispatchQueue(label: "sitescan.keyframes")
    private let ci = CIContext()
    private let lock = NSLock()
    private var frames: [KeyFrame] = []
    private var reserved = 0
    private var lastTransform: simd_float4x4?
    private var lastTime: TimeInterval = 0

    func reset() {
        queue.sync {
            lock.lock()
            frames = []
            reserved = 0
            lastTransform = nil
            lastTime = 0
            lock.unlock()
        }
    }

    func consider(_ frame: ARFrame) {
        guard case .normal = frame.camera.trackingState else { return }
        lock.lock()
        let ok = reserved < KeyFrameStore.maxFrames && frame.timestamp - lastTime > 0.35
        var moved = true
        if let last = lastTransform {
            let a = last.columns.3, b = frame.camera.transform.columns.3
            let dist = simd_distance(SIMD3<Float>(a.x, a.y, a.z), SIMD3<Float>(b.x, b.y, b.z))
            let f1 = SIMD3<Float>(last.columns.2.x, last.columns.2.y, last.columns.2.z)
            let f2 = SIMD3<Float>(frame.camera.transform.columns.2.x, frame.camera.transform.columns.2.y,
                                  frame.camera.transform.columns.2.z)
            moved = dist > 0.15 || simd_dot(f1, f2) < 0.94
        }
        if ok && moved {
            reserved += 1
            lastTime = frame.timestamp
            lastTransform = frame.camera.transform
        }
        let take = ok && moved
        lock.unlock()
        guard take else { return }

        let pixel = frame.capturedImage
        let k = frame.camera.intrinsics
        let res = frame.camera.imageResolution
        let transform = frame.camera.transform

        var depth: [Float] = []
        var conf: [UInt8] = []
        var dw = 0, dh = 0
        if let d = frame.sceneDepth?.depthMap {
            CVPixelBufferLockBaseAddress(d, .readOnly)
            dw = CVPixelBufferGetWidth(d)
            dh = CVPixelBufferGetHeight(d)
            let rowBytes = CVPixelBufferGetBytesPerRow(d)
            if let base = CVPixelBufferGetBaseAddress(d) {
                depth.reserveCapacity(dw * dh)
                for y in 0..<dh {
                    let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float32.self)
                    for x in 0..<dw { depth.append(row[x]) }
                }
            }
            CVPixelBufferUnlockBaseAddress(d, .readOnly)
            if let c = frame.sceneDepth?.confidenceMap {
                CVPixelBufferLockBaseAddress(c, .readOnly)
                if CVPixelBufferGetWidth(c) == dw, CVPixelBufferGetHeight(c) == dh,
                   let base = CVPixelBufferGetBaseAddress(c) {
                    let rb = CVPixelBufferGetBytesPerRow(c)
                    conf.reserveCapacity(dw * dh)
                    for y in 0..<dh {
                        let row = base.advanced(by: y * rb).assumingMemoryBound(to: UInt8.self)
                        for x in 0..<dw { conf.append(row[x]) }
                    }
                }
                CVPixelBufferUnlockBaseAddress(c, .readOnly)
            }
        }

        queue.async { [weak self] in
            guard let self = self else { return }
            let s = CGFloat(1024.0 / res.width)
            let image = CIImage(cvPixelBuffer: pixel).transformed(by: CGAffineTransform(scaleX: s, y: s))
            let options: [CIImageRepresentationOption: Any] = [
                CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.8
            ]
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let jpeg = self.ci.jpegRepresentation(of: image, colorSpace: space, options: options) else {
                self.lock.lock(); self.reserved -= 1; self.lock.unlock()
                return
            }
            let w = Int(image.extent.width.rounded()), h = Int(image.extent.height.rounded())
            let f = Float(s)
            let kf = KeyFrame(transform: transform,
                              fx: k.columns.0.x * f, fy: k.columns.1.y * f,
                              cx: k.columns.2.x * f, cy: k.columns.2.y * f,
                              width: w, height: h, jpeg: jpeg, depth: depth, conf: conf, dw: dw, dh: dh)
            self.lock.lock()
            self.frames.append(kf)
            self.lock.unlock()
        }
    }

    func snapshot() -> [KeyFrame] {
        queue.sync {
            lock.lock()
            defer { lock.unlock() }
            return frames
        }
    }
}

enum Texturer {
    static let flipKey = "sitescan.texflip"

    /// Gives every triangle the sharpest unobstructed key frame and writes textured.scn plus tex/frame-N.jpg.
    static func build(positions: [SIMD3<Float>], colors: [SIMD4<Float>], faces: [UInt32],
                      frames: [KeyFrame], folder: URL) throws {
        guard !frames.isEmpty, faces.count >= 3 else { return }
        let triCount = faces.count / 3
        let inv = frames.map { simd_inverse($0.transform) }
        let camPos = frames.map { SIMD3<Float>($0.transform.columns.3.x, $0.transform.columns.3.y, $0.transform.columns.3.z) }

        /// Pixel position and distance in front of the camera, or nil when behind it.
        func project(_ fi: Int, _ p: SIMD3<Float>) -> (u: Float, v: Float, z: Float)? {
            let c = inv[fi] * SIMD4<Float>(p.x, p.y, p.z, 1)
            let z = -c.z
            guard z > 0.1 else { return nil }
            let f = frames[fi]
            return (f.fx * c.x / z + f.cx, f.cy - f.fy * c.y / z, z)
        }

        var perFrame = [[Int]](repeating: [], count: frames.count)
        var fallback: [Int] = []
        var uvs = [[(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)]](repeating: [], count: frames.count)

        for t in 0..<triCount {
            let a = positions[Int(faces[t * 3])], b = positions[Int(faces[t * 3 + 1])], c = positions[Int(faces[t * 3 + 2])]
            let centre = (a + b + c) / 3
            let nRaw = simd_cross(b - a, c - a)
            let len = simd_length(nRaw)
            if len < 1e-9 { fallback.append(t); continue }
            let n = nRaw / len

            var cands: [(Float, Int)] = []
            for fi in 0..<frames.count {
                let v = camPos[fi] - centre
                let d = simd_length(v)
                guard d > 0.2, d < 4.5 else { continue }
                let cosA = abs(simd_dot(n, v / d))
                if cosA > 0.3 { cands.append((cosA / (d + 0.3), fi)) }
            }
            cands.sort { $0.0 > $1.0 }

            var chosen = -1
            var chosenUV: (SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)?
            for (_, fi) in cands.prefix(6) {
                let f = frames[fi]
                guard let pa = project(fi, a), let pb = project(fi, b), let pc = project(fi, c),
                      let pm = project(fi, centre) else { continue }
                let w = Float(f.width), h = Float(f.height)
                let pts = [pa, pb, pc, pm]
                if pts.contains(where: { $0.u < 2 || $0.v < 2 || $0.u > w - 2 || $0.v > h - 2 }) { continue }
                if f.dw > 0 && f.depth.count == f.dw * f.dh {
                    let x = min(f.dw - 1, max(0, Int(pm.u / w * Float(f.dw))))
                    let y = min(f.dh - 1, max(0, Int(pm.v / h * Float(f.dh))))
                    let seen = f.depth[y * f.dw + x]
                    if seen > 0 && abs(seen - pm.z) > 0.10 + 0.04 * pm.z { continue }   // something is in front
                }
                chosen = fi
                chosenUV = (SIMD2(pa.u / w, pa.v / h), SIMD2(pb.u / w, pb.v / h), SIMD2(pc.u / w, pc.v / h))
                break
            }
            if chosen >= 0, let uv = chosenUV {
                perFrame[chosen].append(t)
                uvs[chosen].append(uv)
            } else {
                fallback.append(t)
            }
        }

        let root = SCNNode()
        let texDir = folder.appendingPathComponent("tex", isDirectory: true)
        try? FileManager.default.removeItem(at: texDir)
        try FileManager.default.createDirectory(at: texDir, withIntermediateDirectories: true)

        for fi in 0..<frames.count where !perFrame[fi].isEmpty {
            var pos: [SIMD3<Float>] = []
            var tex: [CGPoint] = []
            pos.reserveCapacity(perFrame[fi].count * 3)
            for (k, t) in perFrame[fi].enumerated() {
                for j in 0..<3 { pos.append(positions[Int(faces[t * 3 + j])]) }
                let uv = uvs[fi][k]
                for q in [uv.0, uv.1, uv.2] { tex.append(CGPoint(x: CGFloat(q.x), y: CGFloat(q.y))) }
            }
            let idx = (0..<UInt32(pos.count)).map { $0 }
            let geometry = SCNGeometry(sources: [GeometryBuilder.vertexSource(pos), SCNGeometrySource(textureCoordinates: tex)],
                                       elements: [SCNGeometryElement(indices: idx, primitiveType: .triangles)])
            let m = SCNMaterial()
            m.name = "tex\(fi)"
            m.diffuse.contents = UIColor.white
            m.lightingModel = .constant
            m.isDoubleSided = true
            geometry.materials = [m]
            root.addChildNode(SCNNode(geometry: geometry))
            try frames[fi].jpeg.write(to: texDir.appendingPathComponent("frame-\(fi).jpg"), options: .atomic)
        }

        if !fallback.isEmpty {
            var f: [UInt32] = []
            f.reserveCapacity(fallback.count * 3)
            for t in fallback { f.append(faces[t * 3]); f.append(faces[t * 3 + 1]); f.append(faces[t * 3 + 2]) }
            if let g = GeometryBuilder.colour(positions: positions, colors: colors, faces: f) {
                root.addChildNode(SCNNode(geometry: g))
            }
        }

        let scene = SCNScene()
        scene.rootNode.addChildNode(root)
        let url = folder.appendingPathComponent("textured.scn")
        try? FileManager.default.removeItem(at: url)
        if !scene.write(to: url, options: nil, delegate: nil, progressHandler: nil) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Loads textured.scn and puts the saved pictures on it. Returns nil if there is no texture.
    static func load(folder: URL, file: String = "textured.scn") -> SCNNode? {
        let url = folder.appendingPathComponent(file)
        guard FileManager.default.fileExists(atPath: url.path),
              let scene = try? SCNScene(url: url, options: nil) else { return nil }
        let flip = UserDefaults.standard.bool(forKey: flipKey)
        var any = false
        scene.rootNode.enumerateHierarchy { node, _ in
            guard let g = node.geometry else { return }
            for m in g.materials {
                if let name = m.name, name.hasPrefix("tex"),
                   let img = UIImage(contentsOfFile: folder.appendingPathComponent("tex/frame-\(name.dropFirst(3)).jpg").path) {
                    m.diffuse.contents = img
                    m.diffuse.minificationFilter = .linear
                    m.diffuse.magnificationFilter = .linear
                    m.diffuse.mipFilter = .linear
                    m.diffuse.wrapS = .clamp
                    m.diffuse.wrapT = .clamp
                    if flip {
                        m.diffuse.contentsTransform = SCNMatrix4Mult(SCNMatrix4MakeScale(1, -1, 1),
                                                                     SCNMatrix4MakeTranslation(0, 1, 0))
                    }
                    any = true
                }
            }
        }
        guard any else { return nil }
        return scene.rootNode
    }

    static func remove(from folder: URL) {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("textured.scn"))
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("fine.scn"))
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("tex"))
    }
}

/// Dense coloured points from the LiDAR depth of every key frame (a few millimetres apart).
enum DensePoints {
    struct Point {
        var x: Float, y: Float, z: Float
        var r: UInt8, g: UInt8, b: UInt8, a: UInt8
    }

    static let maxPoints = 2_500_000
    static let voxel: Float = 0.006

    static func url(_ folder: URL) -> URL { folder.appendingPathComponent("dense.ply") }

    static func build(frames: [KeyFrame], folder: URL) throws {
        var points: [Point] = []
        var seen = Set<Int64>()
        for f in frames where f.dw > 0 && f.depth.count == f.dw * f.dh {
            if points.count >= maxPoints { break }
            guard let bitmap = decode(f.jpeg, width: f.width, height: f.height) else { continue }
            for y in 0..<f.dh {
                for x in 0..<f.dw {
                    let i = y * f.dw + x
                    let z = f.depth[i]
                    if !(z > 0.2 && z < 3.5) { continue }
                    if f.conf.count == f.depth.count && f.conf[i] < 1 { continue }
                    let u = (Float(x) + 0.5) / Float(f.dw) * Float(f.width)
                    let v = (Float(y) + 0.5) / Float(f.dh) * Float(f.height)
                    let cam = SIMD4<Float>((u - f.cx) / f.fx * z, -(v - f.cy) / f.fy * z, -z, 1)
                    let w = f.transform * cam
                    let key = (Int64(floor(w.x / voxel)) &* 73_856_093) ^ (Int64(floor(w.y / voxel)) &* 19_349_663)
                        ^ (Int64(floor(w.z / voxel)) &* 83_492_791)
                    if !seen.insert(key).inserted { continue }
                    let px = min(f.width - 1, max(0, Int(u))), py = min(f.height - 1, max(0, Int(v)))
                    let o = (py * f.width + px) * 4
                    points.append(Point(x: w.x, y: w.y, z: w.z, r: bitmap[o], g: bitmap[o + 1], b: bitmap[o + 2], a: 255))
                    if points.count >= maxPoints { break }
                }
                if points.count >= maxPoints { break }
            }
        }
        guard points.count > 1000 else { return }
        try write(points, to: url(folder))
    }

    private static func decode(_ jpeg: Data, width: Int, height: Int) -> [UInt8]? {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil), img.width == width, img.height == height,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let base = ctx.data else { return nil }
        return Array(UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
    }

    static func write(_ pts: [Point], to url: URL) throws {
        var data = Data("ply\nformat binary_little_endian 1.0\ncomment SiteScan dense points, metres Y up\nelement vertex \(pts.count)\nproperty float x\nproperty float y\nproperty float z\nproperty uchar red\nproperty uchar green\nproperty uchar blue\nproperty uchar alpha\nend_header\n".utf8)
        pts.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }
        try data.write(to: url, options: .atomic)
    }

    static func read(_ url: URL) -> [Point]? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let marker = "end_header\n".data(using: .utf8),
              let range = data.range(of: marker, options: [], in: 0..<min(data.count, 1024)),
              let header = String(data: data.subdata(in: 0..<range.upperBound), encoding: .utf8) else { return nil }
        var n = 0
        for line in header.split(separator: "\n") {
            let p = line.split(separator: " ")
            if p.count == 3, p[0] == "element", p[1] == "vertex" { n = Int(p[2]) ?? 0 }
        }
        let start = range.upperBound
        guard n > 0, n <= 5_000_000, data.count >= start + n * 16 else { return nil }
        var out = [Point](repeating: Point(x: 0, y: 0, z: 0, r: 0, g: 0, b: 0, a: 255), count: n)
        data.withUnsafeBytes { raw in
            out.withUnsafeMutableBytes { dst in
                memcpy(dst.baseAddress!, raw.baseAddress! + start, n * 16)
            }
        }
        return out
    }

    /// Scene node showing the points (round-ish dots that grow a little when you zoom in).
    static func node(_ pts: [Point]) -> SCNNode? {
        guard !pts.isEmpty else { return nil }
        let pos = pts.map { SIMD3<Float>($0.x, $0.y, $0.z) }
        let col = pts.map { SIMD4<Float>(Float($0.r) / 255, Float($0.g) / 255, Float($0.b) / 255, 1) }
        let idx = (0..<UInt32(pos.count)).map { $0 }
        let element = SCNGeometryElement(indices: idx, primitiveType: .point)
        element.pointSize = 0.006
        element.minimumPointScreenSpaceRadius = 1.5
        element.maximumPointScreenSpaceRadius = 5
        let g = SCNGeometry(sources: [GeometryBuilder.vertexSource(pos), GeometryBuilder.colorSource(col)], elements: [element])
        let m = SCNMaterial()
        m.diffuse.contents = UIColor.white
        m.lightingModel = .constant
        g.materials = [m]
        return SCNNode(geometry: g)
    }

    static func crop(folder: URL, lo: SIMD3<Float>, hi: SIMD3<Float>) {
        let u = url(folder)
        guard let pts = read(u) else { return }
        let kept = pts.filter { $0.x >= lo.x && $0.x <= hi.x && $0.y >= lo.y && $0.y <= hi.y && $0.z >= lo.z && $0.z <= hi.z }
        if kept.count > 1000 { try? write(kept, to: u) } else { try? FileManager.default.removeItem(at: u) }
    }
}

/// A fine mesh made straight from each key frame's LiDAR depth grid (a vertex every few millimetres),
/// with that frame's photo as its texture. Surface already covered by an earlier frame is skipped,
/// so the frames add up like layers without piling on top of each other.
enum DepthMesh {
    static let maxTriangles = 800_000
    static let voxel: Float = 0.008

    static func build(frames: [KeyFrame], folder: URL) throws {
        var seen = Set<Int64>()
        var total = 0
        let root = SCNNode()
        let texDir = folder.appendingPathComponent("tex", isDirectory: true)
        try FileManager.default.createDirectory(at: texDir, withIntermediateDirectories: true)

        for (fi, f) in frames.enumerated() where f.dw > 1 && f.depth.count == f.dw * f.dh {
            if total >= maxTriangles { break }
            var pos: [SIMD3<Float>] = []
            var tex: [CGPoint] = []

            func world(_ x: Int, _ y: Int) -> SIMD3<Float> {
                let z = f.depth[y * f.dw + x]
                let u = (Float(x) + 0.5) / Float(f.dw) * Float(f.width)
                let v = (Float(y) + 0.5) / Float(f.dh) * Float(f.height)
                let w = f.transform * SIMD4<Float>((u - f.cx) / f.fx * z, -(v - f.cy) / f.fy * z, -z, 1)
                return SIMD3<Float>(w.x, w.y, w.z)
            }
            func uv(_ x: Int, _ y: Int) -> CGPoint {
                CGPoint(x: CGFloat((Float(x) + 0.5) / Float(f.dw)), y: CGFloat((Float(y) + 0.5) / Float(f.dh)))
            }
            func good(_ x: Int, _ y: Int) -> Bool {
                let i = y * f.dw + x
                let z = f.depth[i]
                if !(z > 0.2 && z < 3.5) { return false }
                return f.conf.count != f.depth.count || f.conf[i] >= 1
            }

            for y in 0..<(f.dh - 1) {
                for x in 0..<(f.dw - 1) {
                    if total >= maxTriangles { break }
                    guard good(x, y), good(x + 1, y), good(x, y + 1), good(x + 1, y + 1) else { continue }
                    let z00 = f.depth[y * f.dw + x], z10 = f.depth[y * f.dw + x + 1]
                    let z01 = f.depth[(y + 1) * f.dw + x], z11 = f.depth[(y + 1) * f.dw + x + 1]
                    let zmin = min(min(z00, z10), min(z01, z11)), zmax = max(max(z00, z10), max(z01, z11))
                    if zmax - zmin > 0.015 + 0.03 * zmin { continue }          // a jump in depth: an edge, not a surface
                    let p00 = world(x, y), p10 = world(x + 1, y), p01 = world(x, y + 1), p11 = world(x + 1, y + 1)
                    let c = (p00 + p10 + p01 + p11) / 4
                    let key = (Int64(floor(c.x / voxel)) &* 73_856_093) ^ (Int64(floor(c.y / voxel)) &* 19_349_663)
                        ^ (Int64(floor(c.z / voxel)) &* 83_492_791)
                    if !seen.insert(key).inserted { continue }
                    pos.append(contentsOf: [p00, p10, p01, p10, p11, p01])
                    tex.append(contentsOf: [uv(x, y), uv(x + 1, y), uv(x, y + 1), uv(x + 1, y), uv(x + 1, y + 1), uv(x, y + 1)])
                    total += 2
                }
            }
            if pos.isEmpty { continue }
            let idx = (0..<UInt32(pos.count)).map { $0 }
            let g = SCNGeometry(sources: [GeometryBuilder.vertexSource(pos), SCNGeometrySource(textureCoordinates: tex)],
                                elements: [SCNGeometryElement(indices: idx, primitiveType: .triangles)])
            let m = SCNMaterial()
            m.name = "tex\(fi)"
            m.diffuse.contents = UIColor.white
            m.lightingModel = .constant
            m.isDoubleSided = true
            g.materials = [m]
            root.addChildNode(SCNNode(geometry: g))
            let jpg = texDir.appendingPathComponent("frame-\(fi).jpg")
            if !FileManager.default.fileExists(atPath: jpg.path) { try f.jpeg.write(to: jpg, options: .atomic) }
        }
        guard total > 1000 else { return }
        let scene = SCNScene()
        scene.rootNode.addChildNode(root)
        let url = folder.appendingPathComponent("fine.scn")
        try? FileManager.default.removeItem(at: url)
        if !scene.write(to: url, options: nil, delegate: nil, progressHandler: nil) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
