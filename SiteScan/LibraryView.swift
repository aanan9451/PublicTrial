import SwiftUI
import SceneKit
import simd

// MARK: Library

struct LibraryView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var scans: [ScanSummary] = ScanStorage.loadAll()

    var body: some View {
        NavigationView {
            Group {
                if scans.isEmpty {
                    Text("No saved scans yet.\nScan a room and press Save.")
                        .multilineTextAlignment(.center)
                        .foregroundColor(.secondary)
                } else {
                    List {
                        ForEach(scans) { scan in
                            NavigationLink(destination: ViewerView(summary: scan)) {
                                row(scan)
                            }
                        }
                        .onDelete(perform: delete)
                    }
                }
            }
            .navigationTitle("Scans")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
        .onAppear { scans = ScanStorage.loadAll() }
    }

    private func row(_ s: ScanSummary) -> some View {
        HStack(spacing: 12) {
            thumbnail(s)
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                Text(s.date.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                Text(String(format: "%.1f m2  |  %.1f x %.1f m", s.floorArea, s.width, s.depth))
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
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

    private func delete(at offsets: IndexSet) {
        for i in offsets { ScanStorage.delete(scans[i]) }
        scans.remove(atOffsets: offsets)
    }
}

// MARK: Viewer

final class ViewerModel: ObservableObject {
    @Published var scene: SCNScene?
    @Published var loading = true
    @Published var error: String?

    func load(_ summary: ScanSummary) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let folder = try ScanStorage.folder(for: summary.id)
                let mesh = try PLYReader.load(url: folder.appendingPathComponent("scan.ply"))
                guard let geometry = GeometryBuilder.colour(positions: mesh.positions,
                                                            colors: mesh.colors, faces: mesh.faces) else {
                    throw NSError(domain: "SiteScan", code: 4,
                                  userInfo: [NSLocalizedDescriptionKey: "Could not build the model"])
                }
                let scene = ViewerModel.makeScene(geometry: geometry, positions: mesh.positions)
                DispatchQueue.main.async {
                    self.scene = scene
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
        let centre = (lo + hi) / 2
        let radius = max(0.5, simd_length(hi - lo) / 2)

        let scene = SCNScene()
        scene.background.contents = UIColor(white: 0.08, alpha: 1)
        scene.rootNode.addChildNode(SCNNode(geometry: geometry))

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

    private var folder: URL? { try? ScanStorage.folder(for: summary.id) }
    private var planURL: URL? { folder?.appendingPathComponent("plan.png") }
    private var hasPlan: Bool {
        guard let p = planURL else { return false }
        return FileManager.default.fileExists(atPath: p.path)
    }

    private var shareFiles: [URL] {
        guard let f = folder else { return [] }
        let names = ["scan.ply", "scan.obj", "scan.usdz", "plan.png", "summary.txt"]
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
        .navigationTitle(summary.date.formatted(date: .abbreviated, time: .shortened))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if hasPlan {
                    Button { showPlan = true } label: { Image(systemName: "map") }
                }
                Button { showSend = true } label: { Image(systemName: "desktopcomputer") }
                Button { showShare = true } label: { Image(systemName: "square.and.arrow.up") }
            }
        }
        .sheet(isPresented: $showShare) { ShareSheet(items: shareFiles) }
        .sheet(isPresented: $showSend) {
            if let f = folder { SendToPCView(file: f.appendingPathComponent("scan.ply")) }
        }
        .sheet(isPresented: $showPlan) { PlanView(url: planURL) }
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
