import ARKit
import SceneKit
import SwiftUI
import simd

final class ScanController: NSObject, ObservableObject, ARSessionDelegate {

    let view = ARSCNView(frame: .zero)
    let supported = ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification)

    enum Phase { case idle, recording, paused }

    // UI state
    @Published var phase: Phase = .idle
    @Published var kind: CaptureKind = .room
    @Published var seconds = 0
    @Published var reviewScan: ScanSummary?
    private var timer: Timer?
    @Published var mode: ScanMode = .scan {
        didSet { if mode != oldValue { cancelInProgress() } }
    }
    @Published var style: DisplayStyle = .colour {
        didSet { if style != oldValue { restyle() } }
    }
    @Published var triangleCount = 0
    @Published var floorArea: Float = 0
    @Published var ceilingHeight: Float? = nil
    @Published var lengths: [Float] = []
    @Published var areas: [Float] = []
    @Published var pointsInProgress = 0
    @Published var message: String?
    @Published var saving = false
    @Published var shareItems: [URL] = []
    @Published var showShare = false

    // Scene
    private let meshRoot = SCNNode()
    private let markerRoot = SCNNode()
    private var nodes: [UUID: SCNNode] = [:]

    // Processing
    private let processor = MeshProcessor()
    private let keyframes = KeyFrameStore()
    private var pending: [UUID: ARMeshAnchor] = [:]
    private var busy = false
    private var generation = 0
    private var lastPass: TimeInterval = 0

    // Measuring
    private var currentPoints: [SIMD3<Float>] = []
    private var currentNodes: [SCNNode] = []
    private var allMarkerPoints: [SIMD3<Float>] = []
    private var messageToken = 0

    override init() {
        super.init()
        view.session.delegate = self
        view.scene.rootNode.addChildNode(meshRoot)
        view.scene.rootNode.addChildNode(markerRoot)
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        view.addGestureRecognizer(tap)
    }

    // MARK: Session

    private func makeConfiguration() -> ARWorldTrackingConfiguration {
        let config = ARWorldTrackingConfiguration()
        config.sceneReconstruction = .meshWithClassification
        config.environmentTexturing = .none
        config.planeDetection = []
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics = .sceneDepth
        }
        return config
    }

    func start() {
        guard supported else { return }
        view.session.run(makeConfiguration())
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func pause() {
        view.session.pause()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func resetScan() {
        stopTimer()
        keyframes.reset()
        generation += 1
        pending.removeAll()
        busy = false
        processor.reset()
        for node in nodes.values { node.removeFromParentNode() }
        nodes.removeAll()
        clearMeasurements()
        triangleCount = 0
        floorArea = 0
        ceilingHeight = nil
        guard supported else { return }
        view.session.run(makeConfiguration(), options: [.resetTracking, .removeExistingAnchors])
    }

    // MARK: ARSessionDelegate

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) { collect(anchors) }
    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) { collect(anchors) }

    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        var ids: [UUID] = []
        for case let a as ARMeshAnchor in anchors {
            ids.append(a.identifier)
            pending.removeValue(forKey: a.identifier)
            if let node = nodes.removeValue(forKey: a.identifier) { node.removeFromParentNode() }
        }
        if !ids.isEmpty { processor.remove(ids) }
    }

    private func collect(_ anchors: [ARAnchor]) {
        guard phase == .recording else { return }
        for case let a as ARMeshAnchor in anchors { pending[a.identifier] = a }
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let now = frame.timestamp
        if phase == .recording { keyframes.consider(frame) }
        guard phase == .recording, !busy, !pending.isEmpty, now - lastPass > 0.3 else { return }
        lastPass = now
        runPass(frame: frame)
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        show("Tracking problem: \(error.localizedDescription)")
    }

    private func runPass(frame: ARFrame) {
        let t = frame.camera.transform.columns.3
        let cam = SIMD3<Float>(t.x, t.y, t.z)
        func dist(_ a: ARMeshAnchor) -> Float {
            let c = a.transform.columns.3
            return simd_distance(cam, SIMD3<Float>(c.x, c.y, c.z))
        }
        let batch = Array(pending.values.sorted { dist($0) < dist($1) }.prefix(24))
        for a in batch { pending.removeValue(forKey: a.identifier) }

        busy = true
        let gen = generation
        processor.process(anchors: batch, frame: frame, style: style) { [weak self] updates, live in
            guard let self = self else { return }
            self.busy = false
            guard gen == self.generation else { return }
            self.apply(updates)
            self.triangleCount = live.triangles
            self.floorArea = live.floorArea
            self.ceilingHeight = live.ceilingHeight
        }
    }

    private func apply(_ updates: [ChunkUpdate]) {
        for u in updates {
            let node: SCNNode
            if let existing = nodes[u.id] {
                node = existing
            } else {
                node = SCNNode()
                nodes[u.id] = node
                meshRoot.addChildNode(node)
            }
            node.simdTransform = u.transform
            node.geometry = u.geometry
        }
    }

    private func restyle() {
        let gen = generation
        processor.rebuildAll(style: style) { [weak self] updates in
            guard let self = self, gen == self.generation else { return }
            self.apply(updates)
        }
    }

    // MARK: Measuring

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard mode != .scan else { return }
        let point = gesture.location(in: view)
        guard var world = hitPoint(at: point) else {
            show("No surface there. Move closer and try again.")
            return
        }
        // Snap to an existing marker if the tap is within 4 cm of one.
        for p in allMarkerPoints where simd_distance(p, world) < 0.04 { world = p; break }

        currentPoints.append(world)
        allMarkerPoints.append(world)
        addMarker(at: world)

        if currentPoints.count >= 2 {
            let a = currentPoints[currentPoints.count - 2]
            let b = currentPoints[currentPoints.count - 1]
            addLine(from: a, to: b)
            if mode == .length {
                let d = simd_distance(a, b)
                // Typical LiDAR error: a few mm, plus a share of the length, plus more the further away you stand.
                var away: Float = 1
                if let cam = view.pointOfView?.simdWorldPosition {
                    away = (simd_distance(cam, a) + simd_distance(cam, b)) / 2
                }
                let err = 0.005 + 0.005 * d + 0.004 * away
                addLabel(String(format: "%.3f m +/- %.3f", d, err), at: (a + b) / 2)
                lengths.append(d)
                finishInProgress()
                return
            }
        }
        pointsInProgress = currentPoints.count
    }

    private func hitPoint(at point: CGPoint) -> SIMD3<Float>? {
        let options: [SCNHitTestOption: Any] = [
            .rootNode: meshRoot,
            .backFaceCulling: false
        ]
        if let hit = view.hitTest(point, options: options).first {
            let w = hit.worldCoordinates
            return SIMD3<Float>(w.x, w.y, w.z)
        }
        if let query = view.raycastQuery(from: point, allowing: .estimatedPlane, alignment: .any),
           let r = view.session.raycast(query).first {
            let c = r.worldTransform.columns.3
            return SIMD3<Float>(c.x, c.y, c.z)
        }
        return nil
    }

    /// Area mode: close the polygon and show its area.
    func finishArea() {
        guard mode == .area, currentPoints.count >= 3 else {
            show("Tap at least 3 points first.")
            return
        }
        addLine(from: currentPoints[currentPoints.count - 1], to: currentPoints[0])
        let area = ScanController.polygonArea(currentPoints)
        var centre = SIMD3<Float>(repeating: 0)
        for p in currentPoints { centre += p }
        centre /= Float(currentPoints.count)
        addLabel(String(format: "%.2f m2", area), at: centre)
        areas.append(area)
        finishInProgress()
    }

    static func polygonArea(_ pts: [SIMD3<Float>]) -> Float {
        guard pts.count >= 3 else { return 0 }
        var sum = SIMD3<Float>(repeating: 0)
        for i in 0..<pts.count {
            sum += simd_cross(pts[i], pts[(i + 1) % pts.count])
        }
        return 0.5 * simd_length(sum)
    }

    private func finishInProgress() {
        currentPoints.removeAll()
        currentNodes.removeAll()   // the nodes stay in the scene as finished measurements
        pointsInProgress = 0
    }

    private func cancelInProgress() {
        for n in currentNodes { n.removeFromParentNode() }
        if currentPoints.count > 0 {
            allMarkerPoints.removeLast(min(currentPoints.count, allMarkerPoints.count))
        }
        currentNodes.removeAll()
        currentPoints.removeAll()
        pointsInProgress = 0
    }

    func clearMeasurements() {
        markerRoot.childNodes.forEach { $0.removeFromParentNode() }
        currentNodes.removeAll()
        currentPoints.removeAll()
        allMarkerPoints.removeAll()
        lengths.removeAll()
        areas.removeAll()
        pointsInProgress = 0
    }

    private func addMarker(at p: SIMD3<Float>) {
        let sphere = SCNSphere(radius: 0.008)
        sphere.firstMaterial?.diffuse.contents = UIColor.yellow
        sphere.firstMaterial?.lightingModel = .constant
        sphere.firstMaterial?.readsFromDepthBuffer = false
        let node = SCNNode(geometry: sphere)
        node.simdPosition = p
        node.renderingOrder = 100
        markerRoot.addChildNode(node)
        currentNodes.append(node)
    }

    private func addLine(from a: SIMD3<Float>, to b: SIMD3<Float>) {
        let src = SCNGeometrySource(vertices: [SCNVector3(a.x, a.y, a.z), SCNVector3(b.x, b.y, b.z)])
        let element = SCNGeometryElement(indices: [Int32(0), Int32(1)], primitiveType: .line)
        let line = SCNGeometry(sources: [src], elements: [element])
        line.firstMaterial?.diffuse.contents = UIColor.yellow
        line.firstMaterial?.lightingModel = .constant
        line.firstMaterial?.readsFromDepthBuffer = false
        let node = SCNNode(geometry: line)
        node.renderingOrder = 100
        markerRoot.addChildNode(node)
        currentNodes.append(node)
    }

    private func addLabel(_ string: String, at p: SIMD3<Float>) {
        let text = SCNText(string: string, extrusionDepth: 0)
        text.font = UIFont.boldSystemFont(ofSize: 10)
        text.flatness = 0.1
        text.firstMaterial?.diffuse.contents = UIColor.yellow
        text.firstMaterial?.lightingModel = .constant
        text.firstMaterial?.readsFromDepthBuffer = false
        let node = SCNNode(geometry: text)
        let (minB, maxB) = text.boundingBox
        node.pivot = SCNMatrix4MakeTranslation((maxB.x - minB.x) / 2 + minB.x, minB.y, 0)
        node.scale = SCNVector3(0.004, 0.004, 0.004)
        node.simdPosition = p + SIMD3<Float>(0, 0.02, 0)
        node.constraints = [SCNBillboardConstraint()]
        node.renderingOrder = 101
        markerRoot.addChildNode(node)
        currentNodes.append(node)
    }

    // MARK: Recording

    func record() {
        guard supported, phase == .idle else { return }
        resetScan()
        seconds = 0
        phase = .recording
        startTimer()
    }

    func pauseRecording() {
        guard phase == .recording else { return }
        phase = .paused
        stopTimer()
    }

    func resumeRecording() {
        guard phase == .paused else { return }
        phase = .recording
        startTimer()
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.seconds += 1
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    /// Stop: write the scan to the library, then open the review screen.
    func stopAndSave() {
        guard !saving, phase != .idle else { return }
        guard triangleCount > 0 else {
            show("Nothing scanned yet. Walk around first.")
            return
        }
        phase = .paused
        stopTimer()
        saving = true
        let thumbnail = view.snapshot()
        let kindName = kind.rawValue
        let frames = keyframes.snapshot()
        processor.export(lengths: lengths, areas: areas, thumbnail: thumbnail, frames: frames) { [weak self] result in
            guard let self = self else { return }
            self.saving = false
            switch result {
            case .success(let export):
                var s = export.summary
                s.kind = kindName
                s.name = kindName + " " + s.date.formatted(date: .abbreviated, time: .shortened)
                ScanStorage.write(s)
                self.phase = .idle
                self.pause()
                self.reviewScan = s
            case .failure(let error):
                self.show("Save failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Toast

    func show(_ text: String) {
        message = text
        messageToken += 1
        let token = messageToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self = self, self.messageToken == token else { return }
            self.message = nil
        }
    }
}
