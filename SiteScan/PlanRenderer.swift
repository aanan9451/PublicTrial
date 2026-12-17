import UIKit
import simd

/// Draws a top-down floor plan image from wall and floor surfaces.
/// The plan is rotated so the main walls are horizontal and vertical.
enum PlanRenderer {

    private struct Tri {
        var a: SIMD2<Float>
        var b: SIMD2<Float>
        var c: SIMD2<Float>
    }

    static func render(chunks: [MeshChunk], summary: ScanSummary) -> UIImage? {
        var walls: [Tri] = []
        var floors: [Tri] = []
        var sumS: Double = 0
        var sumC: Double = 0

        for chunk in chunks {
            let t = chunk.transform
            for f in 0..<chunk.triangleCount {
                let cls = chunk.classes[f]
                guard cls == 1 || cls == 2 else { continue }
                let p0 = MeshProcessor.worldPoint(t, chunk.positions[Int(chunk.faces[f * 3])])
                let p1 = MeshProcessor.worldPoint(t, chunk.positions[Int(chunk.faces[f * 3 + 1])])
                let p2 = MeshProcessor.worldPoint(t, chunk.positions[Int(chunk.faces[f * 3 + 2])])
                let tri = Tri(a: SIMD2<Float>(p0.x, p0.z), b: SIMD2<Float>(p1.x, p1.z), c: SIMD2<Float>(p2.x, p2.z))
                if cls == 2 {
                    floors.append(tri)
                } else {
                    walls.append(tri)
                    let n = simd_cross(p1 - p0, p2 - p0)
                    let len = simd_length(n)
                    if len > 1e-9 {
                        let theta = atan2(Double(n.z / len), Double(n.x / len))
                        let weight = Double(len) * 0.5
                        sumS += sin(4 * theta) * weight
                        sumC += cos(4 * theta) * weight
                    }
                }
            }
        }
        guard !walls.isEmpty else { return nil }

        // Rotate so the dominant wall direction is axis aligned.
        let rot = Float(atan2(sumS, sumC) / 4)
        let cr = cos(-rot)
        let sr = sin(-rot)
        func rotate(_ p: SIMD2<Float>) -> SIMD2<Float> {
            SIMD2<Float>(p.x * cr - p.y * sr, p.x * sr + p.y * cr)
        }
        func rotated(_ t: Tri) -> Tri { Tri(a: rotate(t.a), b: rotate(t.b), c: rotate(t.c)) }
        let wallsR = walls.map(rotated)
        let floorsR = floors.map(rotated)

        // Bounds
        var minP = wallsR[0].a
        var maxP = wallsR[0].a
        for t in wallsR + floorsR {
            for p in [t.a, t.b, t.c] {
                minP = simd_min(minP, p)
                maxP = simd_max(maxP, p)
            }
        }
        let rangeX = maxP.x - minP.x
        let rangeY = maxP.y - minP.y
        guard rangeX > 0.2, rangeY > 0.2 else { return nil }

        var res: Float = 0.02
        while Int(rangeX / res) + 1 > 2200 || Int(rangeY / res) + 1 > 2200 { res *= 1.25 }
        let gw = Int(rangeX / res) + 1
        let gh = Int(rangeY / res) + 1

        var wallGrid = [Bool](repeating: false, count: gw * gh)
        var floorGrid = [Bool](repeating: false, count: gw * gh)

        func mark(_ t: Tri, into grid: inout [Bool]) {
            let longest = max(simd_distance(t.a, t.b), max(simd_distance(t.b, t.c), simd_distance(t.a, t.c)))
            let steps = max(1, min(200, Int((longest / res).rounded(.up))))
            for i in 0...steps {
                for j in 0...(steps - i) {
                    let u = Float(i) / Float(steps)
                    let v = Float(j) / Float(steps)
                    let p = t.a + (t.b - t.a) * u + (t.c - t.a) * v
                    let px = Int((p.x - minP.x) / res)
                    let py = Int((p.y - minP.y) / res)
                    if px >= 0, py >= 0, px < gw, py < gh { grid[py * gw + px] = true }
                }
            }
        }
        for t in floorsR { mark(t, into: &floorGrid) }
        for t in wallsR { mark(t, into: &wallGrid) }

        // Pixel buffer: white, light blue floor, dark walls (3 x 3 thick).
        var pixels = [UInt8](repeating: 255, count: gw * gh * 4)
        for y in 0..<gh {
            for x in 0..<gw where floorGrid[y * gw + x] {
                let o = (y * gw + x) * 4
                pixels[o] = 226; pixels[o + 1] = 236; pixels[o + 2] = 246; pixels[o + 3] = 255
            }
        }
        for y in 0..<gh {
            for x in 0..<gw where wallGrid[y * gw + x] {
                for dy in -1...1 {
                    for dx in -1...1 {
                        let xx = x + dx
                        let yy = y + dy
                        if xx >= 0, yy >= 0, xx < gw, yy < gh {
                            let o = (yy * gw + xx) * 4
                            pixels[o] = 20; pixels[o + 1] = 20; pixels[o + 2] = 30; pixels[o + 3] = 255
                        }
                    }
                }
            }
        }

        let cgImage: CGImage? = pixels.withUnsafeMutableBytes { raw -> CGImage? in
            guard let context = CGContext(data: raw.baseAddress, width: gw, height: gh,
                                          bitsPerComponent: 8, bytesPerRow: gw * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            return context.makeImage()
        }
        guard let cg = cgImage else { return nil }

        // Compose with title, dimensions and scale bar.
        let margin: CGFloat = 70
        let canvas = CGSize(width: CGFloat(gw) + margin * 2, height: CGFloat(gh) + margin * 2 + 50)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let widthM = Float(gw) * res
        let heightM = Float(gh) * res

        return UIGraphicsImageRenderer(size: canvas, format: format).image { r in
            UIColor.white.setFill()
            r.fill(CGRect(origin: .zero, size: canvas))
            UIImage(cgImage: cg).draw(at: CGPoint(x: margin, y: margin + 30))

            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.boldSystemFont(ofSize: 22), .foregroundColor: UIColor.black]
            let textAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 16), .foregroundColor: UIColor.darkGray]

            var title = "Floor plan  " + String(format: "%.1f m2", summary.floorArea)
            if let h = summary.ceilingHeight { title += String(format: "  |  ceiling %.2f m", h) }
            (title as NSString).draw(at: CGPoint(x: margin, y: 14), withAttributes: titleAttrs)

            let top = margin + 30
            (String(format: "%.2f m", widthM) as NSString)
                .draw(at: CGPoint(x: margin + CGFloat(gw) / 2 - 24, y: top - 24), withAttributes: textAttrs)
            (String(format: "%.2f m", heightM) as NSString)
                .draw(at: CGPoint(x: 6, y: top + CGFloat(gh) / 2 - 8), withAttributes: textAttrs)

            // 1 m scale bar
            let barPx = CGFloat(1.0 / res)
            let by = top + CGFloat(gh) + 24
            UIColor.black.setFill()
            r.fill(CGRect(x: margin, y: by, width: barPx, height: 4))
            ("1 m" as NSString).draw(at: CGPoint(x: margin + barPx + 8, y: by - 6), withAttributes: textAttrs)
            ("Walls and floor from LiDAR. Not survey grade." as NSString)
                .draw(at: CGPoint(x: margin + barPx + 70, y: by - 6), withAttributes: textAttrs)
        }
    }
}
