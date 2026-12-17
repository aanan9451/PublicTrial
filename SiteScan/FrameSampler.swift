import ARKit
import CoreVideo
import simd

/// Reads colours out of one ARFrame camera image and rejects points that are
/// hidden behind other surfaces (using the LiDAR depth map).
final class FrameSampler {
    private let pixelBuffer: CVPixelBuffer
    private let depthBuffer: CVPixelBuffer?

    private let width: Int
    private let height: Int
    private let lumaBase: UnsafePointer<UInt8>
    private let lumaStride: Int
    private let chromaBase: UnsafePointer<UInt8>
    private let chromaStride: Int

    private var depthBase: UnsafePointer<UInt8>?
    private var depthWidth = 0
    private var depthHeight = 0
    private var depthStride = 0

    private let worldToCamera: simd_float4x4
    private let cameraPosition: SIMD3<Float>
    private let fx: Float
    private let fy: Float
    private let cx: Float
    private let cy: Float

    init?(frame: ARFrame) {
        let pb = frame.capturedImage
        guard CVPixelBufferGetPlaneCount(pb) >= 2 else { return nil }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else {
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
            return nil
        }
        pixelBuffer = pb
        width = CVPixelBufferGetWidth(pb)
        height = CVPixelBufferGetHeight(pb)
        lumaBase = UnsafePointer<UInt8>(luma.assumingMemoryBound(to: UInt8.self))
        lumaStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        chromaBase = UnsafePointer<UInt8>(chroma.assumingMemoryBound(to: UInt8.self))
        chromaStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)

        let cam = frame.camera
        worldToCamera = simd_inverse(cam.transform)
        let t = cam.transform.columns.3
        cameraPosition = SIMD3<Float>(t.x, t.y, t.z)
        let k = cam.intrinsics
        fx = k.columns.0.x
        fy = k.columns.1.y
        cx = k.columns.2.x
        cy = k.columns.2.y

        if let depth = frame.sceneDepth?.depthMap {
            CVPixelBufferLockBaseAddress(depth, .readOnly)
            if let base = CVPixelBufferGetBaseAddress(depth) {
                depthBuffer = depth
                depthBase = UnsafePointer<UInt8>(base.assumingMemoryBound(to: UInt8.self))
                depthWidth = CVPixelBufferGetWidth(depth)
                depthHeight = CVPixelBufferGetHeight(depth)
                depthStride = CVPixelBufferGetBytesPerRow(depth)
            } else {
                CVPixelBufferUnlockBaseAddress(depth, .readOnly)
                depthBuffer = nil
            }
        } else {
            depthBuffer = nil
        }
    }

    deinit {
        CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
        if let d = depthBuffer {
            CVPixelBufferUnlockBaseAddress(d, .readOnly)
        }
    }

    /// Returns the colour and a quality score (higher = better view), or nil if
    /// the point is outside the image, too far, at a grazing angle or occluded.
    func sample(world: SIMD3<Float>, normal: SIMD3<Float>) -> (color: SIMD3<Float>, score: Float)? {
        let l = worldToCamera * SIMD4<Float>(world.x, world.y, world.z, 1)
        let z = -l.z
        guard z > 0.25, z < 5.0 else { return nil }

        let px = fx * (l.x / z) + cx
        let py = fy * (-l.y / z) + cy
        guard px > 2, py > 2, px < Float(width - 2), py < Float(height - 2) else { return nil }

        let toCamera = simd_normalize(cameraPosition - world)
        let facing = abs(simd_dot(normal, toCamera))
        guard facing > 0.3 else { return nil }

        // Occlusion check against the LiDAR depth map.
        if let base = depthBase, depthWidth > 0, depthHeight > 0 {
            let dx = min(depthWidth - 1, max(0, Int(px / Float(width) * Float(depthWidth))))
            let dy = min(depthHeight - 1, max(0, Int(py / Float(height) * Float(depthHeight))))
            let rowPtr = base.advanced(by: dy * depthStride)
            let depthValue = rowPtr.withMemoryRebound(to: Float.self, capacity: depthWidth) { $0[dx] }
            if depthValue > 0.05, abs(depthValue - z) > 0.10 + 0.05 * z { return nil }
        }

        let ix = Int(px)
        let iy = Int(py)
        let y = Float(lumaBase[iy * lumaStride + ix])
        let ci = (iy / 2) * chromaStride + (ix / 2) * 2
        let cb = Float(chromaBase[ci]) - 128
        let cr = Float(chromaBase[ci + 1]) - 128

        let r = min(1, max(0, (y + 1.402 * cr) / 255))
        let g = min(1, max(0, (y - 0.344136 * cb - 0.714136 * cr) / 255))
        let b = min(1, max(0, (y + 1.772 * cb) / 255))

        return (SIMD3<Float>(r, g, b), facing / (z + 0.3))
    }
}
