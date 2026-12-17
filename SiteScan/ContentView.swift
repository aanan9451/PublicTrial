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
    @ObservedObject var c: ScanController

    private let teal = Color(red: 0.17, green: 0.82, blue: 0.71)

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
        .sheet(item: $c.reviewScan, onDismiss: { c.resetScan() }) { scan in
            ReviewView(summary: scan, onClose: { c.reviewScan = nil })
        }
    }

    private var unsupported: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.largeTitle)
            Text("LiDAR not available").font(.title3.bold())
            Text("Scanning needs an iPhone Pro or iPad Pro with a LiDAR sensor. You can still use the Library and My PCs tabs.")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
        }
        .padding()
    }

    private var timeText: String {
        String(format: "%02d:%02d", c.seconds / 60, c.seconds % 60)
    }

    private var topPanel: some View {
        VStack(spacing: 8) {
            if c.phase == .idle {
                Picker("Capture", selection: $c.kind) {
                    ForEach(CaptureKind.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
            }

            Picker("Mode", selection: $c.mode) {
                Text("Scan").tag(ScanMode.scan)
                Text("Length").tag(ScanMode.length)
                Text("Area").tag(ScanMode.area)
            }
            .pickerStyle(.segmented)

            if c.phase != .idle {
                HStack(spacing: 10) {
                    Circle().fill(c.phase == .recording ? Color.red : Color.orange).frame(width: 10, height: 10)
                    Text(c.phase == .recording ? "Recording" : "Paused").font(.footnote.weight(.semibold))
                    Text(timeText).font(.footnote.monospacedDigit())
                    Spacer()
                    Label("\(c.triangleCount.formatted())", systemImage: "cube.transparent").font(.footnote)
                }
                HStack(spacing: 8) {
                    check("Floor", done: c.floorArea > 0.5)
                    if c.kind == .room { check("Ceiling", done: c.ceilingHeight != nil) }
                    Spacer()
                    Text(String(format: "%.1f m2", c.floorArea)).font(.footnote)
                    if let h = c.ceilingHeight { Text(String(format: "ceiling %.2f m", h)).font(.footnote) }
                }
            }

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

    private func check(_ text: String, done: Bool) -> some View {
        Label(text, systemImage: done ? "checkmark.circle.fill" : "circle")
            .font(.caption.weight(.semibold))
            .foregroundColor(done ? teal : .secondary)
    }

    private var hint: String {
        switch c.mode {
        case .scan:
            if c.phase == .idle {
                return c.kind == .room
                    ? "Room: press Record, then walk slowly and sweep walls, floor and ceiling."
                    : "Object: press Record, then circle the object slowly at 0.3 to 1 m. Keep it in the middle."
            }
            return c.kind == .room
                ? "Overlap each sweep. Cover floor and ceiling edges. Move slowly."
                : "Go all the way round, then tilt up and down. Slow and steady."
        case .length:
            return c.pointsInProgress == 1 ? "Tap the second point" : "Tap two points to measure"
        case .area:
            return c.pointsInProgress == 0 ? "Tap the corners, then press Finish"
                                           : "\(c.pointsInProgress) points. Press Finish to close"
        }
    }

    private var bottomPanel: some View {
        HStack(spacing: 14) {
            if c.mode != .scan {
                Button { c.clearMeasurements() } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.bordered)
            }
            if c.mode == .area {
                Button("Finish") { c.finishArea() }.buttonStyle(.bordered)
            }
            Spacer()

            if c.saving {
                ProgressView("Saving")
            } else if c.phase == .idle {
                Button { c.record() } label: {
                    ZStack {
                        Circle().stroke(Color.white, lineWidth: 4).frame(width: 74, height: 74)
                        Circle().fill(Color.red).frame(width: 58, height: 58)
                    }
                }
                .accessibilityLabel("Record")
            } else {
                Button { c.phase == .recording ? c.pauseRecording() : c.resumeRecording() } label: {
                    Image(systemName: c.phase == .recording ? "pause.fill" : "play.fill")
                        .font(.title2).frame(width: 56, height: 56)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel(c.phase == .recording ? "Pause" : "Resume")
                Button { c.stopAndSave() } label: {
                    ZStack {
                        Circle().stroke(Color.white, lineWidth: 4).frame(width: 74, height: 74)
                        RoundedRectangle(cornerRadius: 6).fill(Color.red).frame(width: 28, height: 28)
                    }
                }
                .accessibilityLabel("Stop and save")
            }
            Spacer()
            if c.phase != .idle && !c.saving {
                Button(role: .destructive) { c.resetScan(); c.phase = .idle; c.seconds = 0 } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}
