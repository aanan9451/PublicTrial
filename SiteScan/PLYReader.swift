import Foundation
import SceneKit
import simd

/// Reads the exact binary PLY layout that Exporter.writePLY produces.
/// Anything else is rejected, which also keeps a damaged or foreign file from crashing the app.
enum PLYReader {

    struct Mesh {
        var positions: [SIMD3<Float>]
        var colors: [SIMD4<Float>]
        var faces: [UInt32]
    }

    static func load(url: URL) throws -> Mesh {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)

        guard let marker = "end_header\n".data(using: .utf8),
              let range = data.range(of: marker, options: [], in: 0..<min(data.count, 2048)),
              let header = String(data: data.subdata(in: 0..<range.upperBound), encoding: .utf8)
        else { throw fail("Not a SiteScan PLY file") }

        guard header.contains("format binary_little_endian 1.0") else { throw fail("Unsupported PLY format") }

        var vertexCount = 0
        var faceCount = 0
        for line in header.split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.count == 3, parts[0] == "element" {
                if parts[1] == "vertex" { vertexCount = Int(parts[2]) ?? 0 }
                if parts[1] == "face" { faceCount = Int(parts[2]) ?? 0 }
            }
        }
        guard vertexCount > 0, faceCount > 0, vertexCount < 20_000_000, faceCount < 40_000_000 else {
            throw fail("Empty or oversized PLY file")
        }

        let start = range.upperBound
        let vertexBytes = vertexCount * 16
        let faceBytes = faceCount * 13
        guard data.count >= start + vertexBytes + faceBytes else { throw fail("PLY file is truncated") }

        var positions = [SIMD3<Float>]()
        var colors = [SIMD4<Float>]()
        var faces = [UInt32]()
        positions.reserveCapacity(vertexCount)
        colors.reserveCapacity(vertexCount)
        faces.reserveCapacity(faceCount * 3)

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for i in 0..<vertexCount {
                let o = start + i * 16
                let x = raw.loadUnaligned(fromByteOffset: o, as: Float.self)
                let y = raw.loadUnaligned(fromByteOffset: o + 4, as: Float.self)
                let z = raw.loadUnaligned(fromByteOffset: o + 8, as: Float.self)
                let r = Float(raw[o + 12]) / 255
                let g = Float(raw[o + 13]) / 255
                let b = Float(raw[o + 14]) / 255
                positions.append(SIMD3<Float>(x, y, z))
                colors.append(SIMD4<Float>(r, g, b, 1))
            }
            let fstart = start + vertexBytes
            for f in 0..<faceCount {
                let o = fstart + f * 13
                guard raw[o] == 3 else { continue }
                for k in 0..<3 {
                    let q = o + 1 + k * 4
                    var v: UInt32 = UInt32(raw[q])
                    v |= UInt32(raw[q + 1]) << 8
                    v |= UInt32(raw[q + 2]) << 16
                    v |= UInt32(raw[q + 3]) << 24
                    faces.append(v)
                }
            }
        }

        // Drop any triangle that points outside the vertex list.
        var safe = [UInt32]()
        safe.reserveCapacity(faces.count)
        var t = 0
        while t + 2 < faces.count {
            let a = faces[t], b = faces[t + 1], c = faces[t + 2]
            if Int(a) < vertexCount && Int(b) < vertexCount && Int(c) < vertexCount {
                safe.append(a); safe.append(b); safe.append(c)
            }
            t += 3
        }
        guard !safe.isEmpty else { throw fail("PLY file has no valid triangles") }
        return Mesh(positions: positions, colors: colors, faces: safe)
    }

    private static func fail(_ text: String) -> NSError {
        NSError(domain: "SiteScan", code: 2, userInfo: [NSLocalizedDescriptionKey: text])
    }
}
