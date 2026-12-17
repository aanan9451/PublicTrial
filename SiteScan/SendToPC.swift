import SwiftUI
import AVFoundation
import CryptoKit

// MARK: Pairing code from the PC

/// The QR code on the PC holds http://<PC address>:<port>/s/<id>#<key>. The key never leaves the QR code:
/// the scan is sealed with it (AES-256-GCM) before it is sent, so the network only carries scrambled data.
struct PairingCode {
    let url: URL
    let key: SymmetricKey

    static func parse(_ text: String) -> PairingCode? {
        guard let comps = URLComponents(string: text), comps.scheme == "http",
              let host = comps.host, let port = comps.port, isLocal(host),
              let fragment = comps.fragment, let keyData = base64URL(fragment), keyData.count == 32
        else { return nil }
        let parts = comps.path.split(separator: "/").map(String.init)
        guard parts.count == 2, parts[0] == "s", parts[1].count == 32,
              parts[1].allSatisfy({ $0.isHexDigit }),
              let url = URL(string: "http://\(host):\(port)/s/\(parts[1])/upload2")
        else { return nil }
        return PairingCode(url: url, key: SymmetricKey(data: keyData))
    }

    /// Only home-network addresses are accepted, so a poster or a link cannot send a scan to the internet.
    static func isLocal(_ host: String) -> Bool {
        let n = host.split(separator: ".").compactMap { Int($0) }
        guard n.count == 4, n.allSatisfy({ $0 >= 0 && $0 <= 255 }) else { return false }
        return n[0] == 10 || (n[0] == 192 && n[1] == 168) || (n[0] == 172 && n[1] >= 16 && n[1] <= 31)
    }

    static func base64URL(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }
}

enum SendError: LocalizedError {
    case tooBig, failed(String)
    var errorDescription: String? {
        switch self {
        case .tooBig: return "The scan is over 190 MB. Make a smaller scan."
        case .failed(let m): return m
        }
    }
}

enum Uploader {
    static func send(code: PairingCode, file: URL) async throws {
        let body: Data = try await Task.detached(priority: .userInitiated) {
            let plain = try Data(contentsOf: file, options: .mappedIfSafe)
            if plain.count > 190_000_000 { throw SendError.tooBig }
            guard let sealed = try AES.GCM.seal(plain, using: code.key).combined else {
                throw SendError.failed("Could not encrypt the scan.")
            }
            return sealed // nonce (12) + encrypted scan + tag (16), as the PC expects
        }.value
        var request = URLRequest(url: code.url, timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        do {
            let (data, response) = try await URLSession.shared.upload(for: request, from: body)
            guard let http = response as? HTTPURLResponse else { throw SendError.failed("No answer from the PC.") }
            if http.statusCode != 200 {
                let text = String(data: data, encoding: .utf8) ?? "The PC refused the scan."
                throw SendError.failed(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        } catch let e as SendError {
            throw e
        } catch {
            throw SendError.failed("Could not reach the PC. Use the same Wi-Fi, and allow Local Network for SiteScan in Settings.")
        }
    }
}

// MARK: Screen

struct SendToPCView: View {
    let file: URL
    var scanID: String? = nil
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = PCStore.shared
    @State private var status = ""
    @State private var sendingTo: String?
    @State private var finished = false
    @State private var useQR = false
    @State private var qrSending = false
    @State private var addPC = false

    var body: some View {
        NavigationView {
            VStack(spacing: 14) {
                if finished {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 72)).foregroundColor(.green)
                    Text(status).multilineTextAlignment(.center).font(.callout)
                } else if useQR {
                    if qrSending {
                        ProgressView().scaleEffect(1.6).padding(40)
                    } else {
                        QRScanner { handleQR($0) }.clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                    Text(status.isEmpty ? "On the PC press Get from iPhone, then Send one scan, and point the camera at the code." : status)
                        .multilineTextAlignment(.center).font(.callout)
                    Button("Back to my PCs") { useQR = false; status = "" }
                } else {
                    pcList
                }
            }
            .padding(finished || useQR ? 16 : 0)
            .navigationTitle("Send to PC")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { dismiss() } }
            }
        }
        .navigationViewStyle(.stack)
        .sheet(isPresented: $addPC) { AddPCView() }
    }

    private var pcList: some View {
        List {
            Section(header: Text("My PCs")) {
                if store.pcs.isEmpty {
                    Text("No PC is paired yet. Pair once and sending takes one tap after that.")
                        .foregroundColor(.secondary).font(.callout)
                }
                ForEach(store.pcs) { pc in
                    Button { send(to: pc) } label: {
                        HStack {
                            Image(systemName: "desktopcomputer")
                            VStack(alignment: .leading) {
                                Text(pc.name).font(.headline)
                                Text("\(pc.host)").font(.caption).foregroundColor(.secondary)
                            }
                            Spacer()
                            if sendingTo == pc.id { ProgressView() } else { Image(systemName: "paperplane.fill") }
                        }
                    }
                    .disabled(sendingTo != nil)
                }
            }
            Section {
                Button("Pair a new PC (once)") { addPC = true }
                Button("Send one scan with a code, no pairing") { useQR = true; status = "" }
            }
            if !status.isEmpty {
                Section { Text(status).font(.callout).foregroundColor(.orange) }
            }
        }
    }

    private func send(to pc: PairedPC) {
        sendingTo = pc.id
        status = ""
        Task {
            do {
                try await PCUploader.send(file: file, to: pc)
                if let id = scanID { ScanStorage.markSent(id) }
                await MainActor.run { PCStore.shared.markSent(pc.id) }
                finished = true
                status = "Sent to \(pc.name). It is now open in SiteScan on the PC."
            } catch {
                status = error.localizedDescription
            }
            sendingTo = nil
        }
    }

    private func handleQR(_ text: String) {
        guard !qrSending, !finished else { return }
        guard let code = PairingCode.parse(text) else {
            status = "That is not a one-scan code. On the PC press Get from iPhone, then Send one scan."
            return
        }
        qrSending = true
        status = "Encrypting and sending…"
        Task {
            do {
                try await Uploader.send(code: code, file: file)
                if let id = scanID { ScanStorage.markSent(id) }
                finished = true
                status = "Sent. It is now open on your PC."
            } catch {
                status = error.localizedDescription
            }
            qrSending = false
        }
    }
}

// MARK: Camera QR reader

struct QRScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    func makeUIViewController(context: Context) -> ScannerController {
        let c = ScannerController()
        c.onCode = onCode
        return c
    }
    func updateUIViewController(_ vc: ScannerController, context: Context) {}
}

final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    private let session = AVCaptureSession()
    private var layer: AVCaptureVideoPreviewLayer?
    private var paused = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        view.layer.addSublayer(preview)
        layer = preview
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layer?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        let s = session
        DispatchQueue.global(qos: .userInitiated).async { s.startRunning() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        session.stopRunning()
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !paused, let text = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
        paused = true
        onCode?(text)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.paused = false }
    }
}
