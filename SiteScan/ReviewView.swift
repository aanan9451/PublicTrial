import SwiftUI

/// Shown right after Stop: turn the saved scan around, name it, send it, or throw it away.
struct ReviewView: View {
    let summary: ScanSummary
    let onClose: () -> Void
    @StateObject private var model = ViewerModel()
    @State private var name: String
    @State private var showSend = false
    @State private var confirmDiscard = false
    @State private var showClean = false
    @State private var stats: ScanSummary

    init(summary: ScanSummary, onClose: @escaping () -> Void) {
        self.summary = summary
        self.onClose = onClose
        _name = State(initialValue: summary.title)
        _stats = State(initialValue: summary)
    }

    private var plyURL: URL? {
        (try? ScanStorage.folder(for: summary.id))?.appendingPathComponent("scan.ply")
    }

    var body: some View {
        NavigationView {
            ZStack {
                SceneContainer(scene: model.scene).ignoresSafeArea()
                if model.loading { ProgressView("Loading scan") }
                if let e = model.error { Text(e).padding() }
                VStack {
                    Spacer()
                    VStack(spacing: 10) {
                        Text(String(format: "%.1f m2 floor  |  %.1f x %.1f x %.1f m  |  %@ triangles",
                                    stats.floorArea, stats.width, stats.depth, stats.height,
                                    stats.triangles.formatted()))
                            .font(.footnote)
                        Text(model.hasPoints ? "Dense points shown. Tap the cube button for the mesh. Already saved." : "Drag to turn, pinch to zoom. The scan is already saved.")
                            .font(.caption).foregroundColor(.secondary)
                        TextField("Name", text: $name)
                            .textFieldStyle(.roundedBorder)
                        HStack {
                            Button(role: .destructive) { confirmDiscard = true } label: { Text("Discard") }
                                .buttonStyle(.bordered)
                            if model.hasPoints {
                                Button { model.points.toggle(); model.load(summary) } label: { Image(systemName: model.points ? "cube" : "circle.grid.3x3") }
                                    .buttonStyle(.bordered)
                            }
                            if model.textured {
                                Button { model.toggleFlip(); model.load(summary) } label: { Image(systemName: "arrow.up.arrow.down") }
                                    .buttonStyle(.bordered)
                            }
                            Button { showClean = true } label: { Image(systemName: "crop") }
                                .buttonStyle(.bordered)
                            Button { showSend = true } label: { Label("Send", systemImage: "paperplane") }
                                .buttonStyle(.bordered)
                            Spacer()
                            Button("Save") { save() }.buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .padding()
                }
            }
            .navigationTitle("Review scan")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
        .onAppear { model.load(summary) }
        .sheet(isPresented: $showClean) {
            CleanupView(summary: summary, onDone: {
                if let s = ScanStorage.load(id: summary.id) { stats = s }
                model.load(summary)
            })
        }
        .sheet(isPresented: $showSend) {
            if let f = plyURL { SendToPCView(file: f, scanID: summary.id) }
        }
        .confirmationDialog("Delete this scan from the iPhone?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Delete scan", role: .destructive) {
                ScanStorage.delete(summary)
                onClose()
            }
            Button("Keep it", role: .cancel) {}
        }
    }

    private func save() {
        var s = ScanStorage.load(id: summary.id) ?? summary
        s.name = name.trimmingCharacters(in: .whitespaces)
        ScanStorage.write(s)
        onClose()
    }
}
