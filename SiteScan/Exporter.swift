import Foundation
import SceneKit
import UIKit
import simd

struct ExportResult {
    let summary: ScanSummary
    let files: [URL]
}

private struct PLYVertex {
    var x: Float
    var y: Float
    var z: Float
    var r: UInt8
    var g: UInt8
    var b: UInt8
    var a: UInt8
}

enum Exporter {

    /// Merges all chunks into world space and writes the scan folder.
    /// Call on a background queue.
    static func export(chunks: [MeshChunk], lengths: [Float], areas: [Float],
                       thumbnail: UIImage?, frames: [KeyFrame] = []) throws -> ExportResult {

        // 1. Merge into world space.
        var positions: [SIMD3<Float>] = []
        var colors: [SIMD4<Float>] = []
        var faces: [UInt32] = []
        for chunk in chunks where !chunk.faces.isEmpty {
            let base = UInt32(positions.count)
            for i in 0..<chunk.positions.count {
                positions.append(MeshProcessor.worldPoint(chunk.transform, chunk.positions[i]))
                colors.append(chunk.colors[i])
            }
            for idx in chunk.faces { faces.append(base + idx) }
        }
        guard !positions.isEmpty, !faces.isEmpty else {
            throw NSError(domain: "SiteScan", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "The scan has no geometry yet."])
        }

        // 2. Folder
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd_HHmmss"
        let id = "Scan-" + df.string(from: Date())
        let folder = try ScanStorage.folder(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // 3. Metrics
        var lo = positions[0]
        var hi = positions[0]
        for p in positions {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        let size = hi - lo
        let live = MeshProcessor.liveMetrics(chunks)

        let summary = ScanSummary(
            id: id, date: Date(),
            triangles: faces.count / 3, vertices: positions.count,
            width: size.x, depth: size.z, height: size.y,
            floorArea: live.floorArea, ceilingHeight: live.ceilingHeight,
            lengths: lengths, areas: areas
        )

        var files: [URL] = []

        // 4. Binary PLY with vertex colours (also what the in-app viewer reads)
        let plyURL = folder.appendingPathComponent("scan.ply")
        try writePLY(positions: positions, colors: colors, faces: faces, to: plyURL)
        files.append(plyURL)

        // 5. OBJ with vertex colours
        let objURL = folder.appendingPathComponent("scan.obj")
        try writeOBJ(positions: positions, colors: colors, faces: faces, to: objURL)
        files.append(objURL)

        // 5b. XYZ point cloud (opens in CloudCompare and MeshLab)
        let xyzURL = folder.appendingPathComponent("scan.xyz")
        try writeXYZ(positions: positions, colors: colors, to: xyzURL)
        files.append(xyzURL)

        // 5c. Photo texture (best effort: the scan is still fine without it)
        try? Texturer.build(positions: positions, colors: colors, faces: faces, frames: frames, folder: folder)

        try? DensePoints.build(frames: frames, folder: folder)
        try? DepthMesh.build(frames: frames, folder: folder)

        // 6. USDZ (best effort; skipped for very large scans to avoid running out of memory)
        if faces.count / 3 <= 400_000,
           let geometry = GeometryBuilder.colour(positions: positions, colors: colors, faces: faces) {
            let scene = SCNScene()
            scene.rootNode.addChildNode(SCNNode(geometry: geometry))
            let usdzURL = folder.appendingPathComponent("scan.usdz")
            if scene.write(to: usdzURL, options: nil, delegate: nil, progressHandler: nil) {
                files.append(usdzURL)
            }
        }

        // 7. Floor plan
        if let plan = PlanRenderer.render(chunks: chunks, summary: summary),
           let png = plan.pngData() {
            let planURL = folder.appendingPathComponent("plan.png")
            try png.write(to: planURL, options: .atomic)
            files.append(planURL)
        }

        // 8. Thumbnail
        if let thumb = thumbnail {
            let small = resized(thumb, maxSide: 480)
            if let jpg = small.jpegData(compressionQuality: 0.7) {
                try jpg.write(to: folder.appendingPathComponent("thumb.jpg"), options: .atomic)
            }
        }

        // 9. Summary files
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(summary).write(to: folder.appendingPathComponent("summary.json"), options: .atomic)

        let textURL = folder.appendingPathComponent("summary.txt")
        try summaryText(summary).write(to: textURL, atomically: true, encoding: .utf8)
        files.append(textURL)

        return ExportResult(summary: summary, files: files)
    }

    // MARK: Summary text

    static func summaryText(_ s: ScanSummary) -> String {
        func m(_ v: Float) -> String { String(format: "%.2f m", v) }
        var t = "SiteScan summary\n"
        t += "Scan: \(s.id)\n"
        t += "Bounding box: \(m(s.width)) x \(m(s.depth)) on the floor, \(m(s.height)) high\n"
        t += "Floor area (from LiDAR floor surfaces): \(String(format: "%.1f", s.floorArea)) m2\n"
        if let h = s.ceilingHeight { t += "Ceiling height: \(m(h))\n" }
        t += "Vertices: \(s.vertices)   Triangles: \(s.triangles)\n"
        if !s.lengths.isEmpty {
            t += "Lengths:\n"
            for (i, v) in s.lengths.enumerated() { t += "  \(i + 1). \(m(v))\n" }
        }
        if !s.areas.isEmpty {
            t += "Areas:\n"
            for (i, v) in s.areas.enumerated() { t += "  \(i + 1). \(String(format: "%.2f", v)) m2\n" }
        }
        t += "Accuracy: typically within 1 to 2 cm at close range. Not survey grade.\n"
        return t
    }

    // MARK: PLY

    static func writePLY(positions: [SIMD3<Float>], colors: [SIMD4<Float>],
                         faces: [UInt32], to url: URL) throws {
        let triCount = faces.count / 3
        var header = "ply\nformat binary_little_endian 1.0\ncomment SiteScan metres Y up\n"
        header += "element vertex \(positions.count)\n"
        header += "property float x\nproperty float y\nproperty float z\n"
        header += "property uchar red\nproperty uchar green\nproperty uchar blue\nproperty uchar alpha\n"
        header += "element face \(triCount)\nproperty list uchar int vertex_indices\nend_header\n"

        var data = Data(header.utf8)

        var verts: [PLYVertex] = []
        verts.reserveCapacity(positions.count)
        for i in 0..<positions.count {
            let p = positions[i]
            let c = colors[i]
            verts.append(PLYVertex(x: p.x, y: p.y, z: p.z,
                                   r: byte(c.x), g: byte(c.y), b: byte(c.z), a: 255))
        }
        verts.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }

        var faceBytes: [UInt8] = []
        faceBytes.reserveCapacity(triCount * 13)
        var t = 0
        while t + 2 < faces.count {
            faceBytes.append(3)
            for k in 0..<3 {
                let v = faces[t + k]
                faceBytes.append(UInt8(v & 0xFF))
                faceBytes.append(UInt8((v >> 8) & 0xFF))
                faceBytes.append(UInt8((v >> 16) & 0xFF))
                faceBytes.append(UInt8((v >> 24) & 0xFF))
            }
            t += 3
        }
        data.append(contentsOf: faceBytes)
        try data.write(to: url, options: .atomic)
    }

    private static func byte(_ v: Float) -> UInt8 {
        UInt8(max(0, min(255, (v * 255).rounded())))
    }

    // MARK: XYZ

    static func writeXYZ(positions: [SIMD3<Float>], colors: [SIMD4<Float>], to url: URL) throws {
        var text = ""
        text.reserveCapacity(positions.count * 32)
        for i in 0..<positions.count {
            let p = positions[i]
            let c = colors[i]
            text += "\(p.x) \(p.y) \(p.z) \(byte(c.x)) \(byte(c.y)) \(byte(c.z))\n"
        }
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: OBJ

    static func writeOBJ(positions: [SIMD3<Float>], colors: [SIMD4<Float>],
                         faces: [UInt32], to url: URL) throws {
        var text = "# SiteScan export (metres, Y up). Vertex colours as r g b after xyz.\n"
        text.reserveCapacity(positions.count * 40 + faces.count * 8)
        for i in 0..<positions.count {
            let p = positions[i]
            let c = colors[i]
            text += "v \(p.x) \(p.y) \(p.z) \(c.x) \(c.y) \(c.z)\n"
        }
        var t = 0
        while t + 2 < faces.count {
            text += "f \(faces[t] + 1) \(faces[t + 1] + 1) \(faces[t + 2] + 1)\n"
            t += 3
        }
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: Helpers

    private static func resized(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > maxSide else { return image }
        let scale = maxSide / longest
        let newSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: newSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}
