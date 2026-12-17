import SwiftUI
import ARKit

struct ARContainer: UIViewRepresentable {
    let view: ARSCNView
    func makeUIView(context: Context) -> ARSCNView { view }
    func updateUIView(_ uiView: ARSCNView, context: Context) {}
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

struct ContentView: View {
    @StateObject private var c = ScanController()
    @State private var showLibrary = false

    var body: some View {
        ZStack {
            if c.supported {
                ARContainer(view: c.view).ignoresSafeArea()
                VStack(spacing: 10) {
                    topPanel
                    Spacer()
                    if let msg = c.message {
                        Text(msg)
                            .font(.footnote.weight(.semibold))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    bottomPanel
                }
                .padding()
            } else {
                unsupported
            }
        }
        .onAppear { c.start() }
        .onDisappear { c.pause() }
        // The camera is shared: stop scanning while the library (and its QR reader) is open.
        .onChange(of: showLibrary) { open in
            if open { c.pause() } else { c.start() }
        }
        .sheet(isPresented: $c.showShare) { ShareSheet(items: c.shareItems) }
        .sheet(isPresented: $showLibrary) { LibraryView() }
    }

    private var unsupported: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.largeTitle)
            Text("LiDAR not available").font(.title3.bold())
            Text("SiteScan needs an iPhone Pro or iPad Pro with a LiDAR sensor.")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
            Button("Open scan library") { showLibrary = true }
                .buttonStyle(.borderedProminent)
        }
        .padding()
    }

    private var topPanel: some View {
        VStack(spacing: 8) {
            Picker("Mode", selection: $c.mode) {
                ForEach(ScanMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)

            Picker("Style", selection: $c.style) {
                ForEach(DisplayStyle.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)

            HStack {
                Label("\(c.triangleCount.formatted())", systemImage: "cube.transparent")
                Spacer()
                Text(String(format: "Floor %.1f m2", c.floorArea))
                if let h = c.ceilingHeight {
                    Text(String(format: "Ceiling %.2f m", h))
                }
            }
            .font(.footnote)

            Text(hint)
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            if !c.lengths.isEmpty || !c.areas.isEmpty {
                HStack {
                    if let l = c.lengths.last {
                        Text(String(format: "%.2f m", l)).foregroundColor(.yellow)
                    }
                    if let a = c.areas.last {
                        Text(String(format: "%.2f m2", a)).foregroundColor(.yellow)
                    }
                }
                .font(.title3.bold())
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var hint: String {
        switch c.mode {
        case .scan:
            return "Walk slowly. Sweep walls, floor and ceiling. Colour fills in as you look."
        case .length:
            return c.pointsInProgress == 1 ? "Tap the second point" : "Tap two points to measure"
        case .area:
            return c.pointsInProgress == 0 ? "Tap the corners, then press Finish"
                                           : "\(c.pointsInProgress) points. Press Finish to close"
        }
    }

    private var bottomPanel: some View {
        HStack(spacing: 10) {
            Button(role: .destructive) { c.resetScan() } label: {
                Image(systemName: "arrow.counterclockwise")
            }
            .buttonStyle(.bordered)

            Button { showLibrary = true } label: {
                Image(systemName: "square.grid.2x2")
            }
            .buttonStyle(.bordered)

            if c.mode != .scan {
                Button { c.clearMeasurements() } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.bordered)
            }

            if c.mode == .area {
                Button("Finish") { c.finishArea() }
                    .buttonStyle(.bordered)
            }

            Spacer()

            Button { c.saveAndShare() } label: {
                if c.saving {
                    ProgressView()
                } else {
                    Label("Save", systemImage: "square.and.arrow.up")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(c.saving)
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}
