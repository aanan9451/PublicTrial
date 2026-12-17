import SwiftUI
import SceneKit
import simd

// MARK: Library

struct LibraryView: View {
    @State private var scans: [ScanSummary] = ScanStorage.loadAll()
    @State private var search = ""
    @State private var filter = 0            // 0 all, 1 not sent, 2 sent
    @State private var sendFor: ScanSummary?
    @State private var renameFor: ScanSummary?

    private var shown: [ScanSummary] {
        scans.filter { s in
            switch filter {
            case 1: if s.sentCount > 0 { return false }
            case 2: if s.sentCount == 0 { return false }
            default: break
            }
            return search.isEmpty || s.title.localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                Picker("Filter", selection: $filter) {
                    Text("All").tag(0)
                    Text("Not sent").tag(1)
                    Text("Sent").tag(2)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal).padding(.vertical, 8)

                if shown.isEmpty {
                    Spacer()
                    Text(scans.isEmpty ? "No saved scans yet.\nRecord a room or an object on the Scan tab." : "Nothing matches.")
                        .multilineTextAlignment(.center)
                        .foregroundColor(.secondary)
                    Spacer()
                } else {
                    List {
                        ForEach(shown) { scan in
                            NavigationLink(destination: ViewerView(summary: scan)) { row(scan) }
                                .contextMenu {
                                    Button { renameFor = scan } label: { Label("Rename", systemImage: "pencil") }
                                    Button { sendFor = scan } label: { Label("Send to PC", systemImage: "paperplane") }
                                    Button(role: .destructive) { remove(scan) } label: { Label("Delete", systemImage: "trash") }
                                }
                        }
                        .onDelete { offsets in
                            let list = shown
                            for i in offsets { remove(list[i]) }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Library")
            .searchable(text: $search, prompt: "Search scans")
        }
        .navigationViewStyle(.stack)
        .onAppear { scans = ScanStorage.loadAll() }
        .onReceive(NotificationCenter.default.publisher(for: .scansChanged)) { _ in
            scans = ScanStorage.loadAll()
        }
        .sheet(item: $sendFor) { s in
            if let f = try? ScanStorage.folder(for: s.id) {
                SendToPCView(file: f.appendingPathComponent("scan.ply"), scanID: s.id)
            }
        }
        .sheet(item: $renameFor) { s in
            RenameSheet(scan: s)
        }
    }

    private func remove(_ s: ScanSummary) {
        ScanStorage.delete(s)
        scans.removeAll { $0.id == s.id }
    }

    private func row(_ s: ScanSummary) -> some View {
        HStack(spacing: 12) {
            thumbnail(s)
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text(s.title).font(.headline).lineLimit(1)
                Text(String(format: "%@  |  %.1f x %.1f x %.1f m", s.kind ?? "Room", s.width, s.depth, s.height))
                    .font(.footnote).foregroundColor(.secondary)
                Text(s.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption).foregroundColor(.secondary)
                HStack(spacing: 6) {
                    chip(s.sentCount > 0 ? "Sent to PC \(s.sentCount)x" : "Not sent",
                         color: s.sentCount > 0 ? .green : .gray)
                    if !s.lengths.isEmpty { chip("\(s.lengths.count) measured", color: .orange) }
                }
            }
            Spacer()
            Button { sendFor = s } label: { Image(systemName: "paperplane.fill") }
                .buttonStyle(.borderless)
        }
        .padding(.vertical, 2)
    }

    private func chip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(color.opacity(0.22), in: Capsule())
            .foregroundColor(color)
    }

    @ViewBuilder
    private func thumbnail(_ s: ScanSummary) -> some View {
        if let folder = try? ScanStorage.folder(for: s.id),
           let img = UIImage(contentsOfFile: folder.appendingPathComponent("thumb.jpg").path) {
            Image(uiImage: img).resizable().scaledToFill()
        } else {
            Rectangle().fill(Color.gray.opacity(0.3))
                .overlay(Image(systemName: "cube"))
        }
    }
}
// MARK: Viewer

enum ViewMode {
    case fine, points, textured, plain
    var icon: String {
        switch self {
        case .fine: return "sparkles"
        case .points: return "circle.grid.3x3"
        case .textured: return "photo"
        case .plain: return "cube"
        }
    }
    var label: String {
        switch self {
        case .fine: return "Fine detail"
        case .points: return "Dense points"
        case .textured: return "Photo mesh"
        case .plain: return "Plain mesh"
        }
    }
}

final class ViewerModel: ObservableObject {
    @Published var scene: SCNScene?
    @Published var loading = true
    @Published var error: String?

    @Published var mode: ViewMode = .fine
    @Published var available: [ViewMode] = []
    var textured: Bool { mode == .fine || mode == .textured }

    func cycle() {
        guard available.count > 1, let i = available.firstIndex(of: mode) else { return }
        mode = available[(i + 1) % available.count]
    }

    func toggleFlip() {
        let d = UserDefaults.standard
        d.set(!d.bool(forKey: Texturer.flipKey), forKey: Texturer.flipKey)
    }

    private static func bounds(of node: SCNNode) -> (SIMD3<Float>, SIMD3<Float>)? {
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for child in node.childNodes {
            let (a, b) = child.boundingBox
            lo = simd_min(lo, SIMD3<Float>(a.x, a.y, a.z))
            hi = simd_max(hi, SIMD3<Float>(b.x, b.y, b.z))
        }
        return lo.x <= hi.x ? (lo, hi) : nil
    }

    func load(_ summary: ScanSummary) {
        let want = mode
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let folder = try ScanStorage.folder(for: summary.id)
                let fm = FileManager.default
                var avail: [ViewMode] = []
                if fm.fileExists(atPath: folder.appendingPathComponent("fine.scn").path) { avail.append(.fine) }
                if fm.fileExists(atPath: DensePoints.url(folder).path) { avail.append(.points) }
                if fm.fileExists(atPath: folder.appendingPathComponent("textured.scn").path) { avail.append(.textured) }
                avail.append(.plain)
                var use = avail.contains(want) ? want : avail[0]

                var scene: SCNScene?
                if use == .fine || use == .textured {
                    let file = use == .fine ? "fine.scn" : "textured.scn"
                    if let node = Texturer.load(folder: folder, file: file), let (lo, hi) = ViewerModel.bounds(of: node) {
                        scene = ViewerModel.makeScene(content: node, lo: lo, hi: hi)
                    } else {
                        use = .plain
                    }
                }
                if use == .points {
                    if let d = DensePoints.read(DensePoints.url(folder)), let node = DensePoints.node(d) {
                        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
                        var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
                        for p in d {
                            lo = simd_min(lo, SIMD3<Float>(p.x, p.y, p.z))
                            hi = simd_max(hi, SIMD3<Float>(p.x, p.y, p.z))
                        }
                        scene = ViewerModel.makeScene(content: node, lo: lo, hi: hi)
                    } else {
                        use = .plain
                    }
                }
                if scene == nil {
                    let mesh = try PLYReader.load(url: folder.appendingPathComponent("scan.ply"))
                    guard let geometry = GeometryBuilder.colour(positions: mesh.positions,
                                                                colors: mesh.colors, faces: mesh.faces) else {
                        throw NSError(domain: "SiteScan", code: 4,
                                      userInfo: [NSLocalizedDescriptionKey: "Could not build the model"])
                    }
                    scene = ViewerModel.makeScene(geometry: geometry, positions: mesh.positions)
                    use = .plain
                }
                let result = scene
                let shown = use
                DispatchQueue.main.async {
                    self.available = avail
                    self.mode = shown
                    self.scene = result
                    self.loading = false
                }
            } catch {
                DispatchQueue.main.async {
                    self.error = error.localizedDescription
                    self.loading = false
                }
            }
        }
    }

    private static func makeScene(geometry: SCNGeometry, positions: [SIMD3<Float>]) -> SCNScene {
        var lo = positions[0]
        var hi = positions[0]
        for p in positions {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        return makeScene(content: SCNNode(geometry: geometry), lo: lo, hi: hi)
    }

    private static func makeScene(content: SCNNode, lo: SIMD3<Float>, hi: SIMD3<Float>) -> SCNScene {
        let centre = (lo + hi) / 2
        let radius = max(0.5, simd_length(hi - lo) / 2)

        let scene = SCNScene()
        scene.background.contents = UIColor(white: 0.08, alpha: 1)
        scene.rootNode.addChildNode(content)

        let camera = SCNCamera()
        camera.zNear = 0.05
        camera.zFar = Double(radius * 20)
        let camNode = SCNNode()
        camNode.camera = camera
        camNode.simdPosition = centre + SIMD3<Float>(0, radius * 1.1, radius * 1.9)
        camNode.simdLook(at: centre)
        scene.rootNode.addChildNode(camNode)
        return scene
    }
}

struct SceneContainer: UIViewRepresentable {
    let scene: SCNScene?

    func makeUIView(context: Context) -> SCNView {
        let v = SCNView()
        v.allowsCameraControl = true
        v.backgroundColor = UIColor(white: 0.08, alpha: 1)
        v.antialiasingMode = .multisampling4X
        return v
    }

    func updateUIView(_ view: SCNView, context: Context) {
        if view.scene !== scene {
            view.scene = scene
            view.pointOfView = scene?.rootNode.childNodes.first(where: { $0.camera != nil })
        }
    }
}

struct ViewerView: View {
    let summary: ScanSummary
    @StateObject private var model = ViewerModel()
    @State private var showPlan = false
    @State private var showShare = false
    @State private var showSend = false
    @State private var showClean = false

    private var folder: URL? { try? ScanStorage.folder(for: summary.id) }
    private var planURL: URL? { folder?.appendingPathComponent("plan.png") }
    private var hasPlan: Bool {
        guard let p = planURL else { return false }
        return FileManager.default.fileExists(atPath: p.path)
    }

    private var shareFiles: [URL] {
        guard let f = folder else { return [] }
        let names = ["scan.ply", "dense.ply", "scan.obj", "scan.xyz", "scan.usdz", "plan.png", "summary.txt"]
        return names.map { f.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    var body: some View {
        ZStack {
            SceneContainer(scene: model.scene).ignoresSafeArea()
            if model.loading { ProgressView("Loading scan") }
            if let e = model.error { Text(e).padding() }
            VStack {
                Spacer()
                statsBar
            }
            .padding()
        }
        .navigationTitle(summary.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if hasPlan {
                    Button { showPlan = true } label: { Image(systemName: "map") }
                }
                if model.available.count > 1 {
                    Button { model.cycle(); model.load(summary) } label: { Image(systemName: model.mode.icon) }
                }
                if model.textured {
                    Button { model.toggleFlip(); model.load(summary) } label: { Image(systemName: "arrow.up.arrow.down") }
                }
                Button { showClean = true } label: { Image(systemName: "crop") }
                Button { showSend = true } label: { Image(systemName: "desktopcomputer") }
                Button { showShare = true } label: { Image(systemName: "square.and.arrow.up") }
            }
        }
        .sheet(isPresented: $showShare) { ShareSheet(items: shareFiles) }
        .sheet(isPresented: $showSend) {
            if let f = folder { SendToPCView(file: f.appendingPathComponent("scan.ply"), scanID: summary.id) }
        }
        .sheet(isPresented: $showPlan) { PlanView(url: planURL) }
        .sheet(isPresented: $showClean) { CleanupView(summary: summary, onDone: { model.load(summary) }) }
        .onAppear { model.load(summary) }
    }

    private var statsBar: some View {
        HStack {
            Text(String(format: "%.1f m2", summary.floorArea))
            if let h = summary.ceilingHeight { Text(String(format: "ceiling %.2f m", h)) }
            Text(String(format: "%.1f x %.1f x %.1f m", summary.width, summary.depth, summary.height))
        }
        .font(.footnote)
        .padding(10)
        .background(.ultraThinMaterial, in: Capsule())
    }
}

struct PlanView: View {
    let url: URL?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Group {
                if let u = url, let img = UIImage(contentsOfFile: u.path) {
                    ScrollView([.horizontal, .vertical]) {
                        Image(uiImage: img)
                    }
                } else {
                    Text("Plan not available")
                }
            }
            .navigationTitle("Floor plan")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

struct RenameSheet: View {
    let scan: ScanSummary
    @Environment(\.dismiss) private var dismiss
    @State private var name: String

    init(scan: ScanSummary) {
        self.scan = scan
        _name = State(initialValue: scan.title)
    }

    var body: some View {
        NavigationView {
            Form {
                TextField("Name", text: $name)
            }
            .navigationTitle("Rename scan")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Save") {
                        var s = ScanStorage.load(id: scan.id) ?? scan
                        s.name = name.trimmingCharacters(in: .whitespaces)
                        ScanStorage.write(s)
                        dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
