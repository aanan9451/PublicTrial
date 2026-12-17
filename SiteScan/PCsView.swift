import SwiftUI

struct AddPCView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var step = 0          // 0 scan, 1 waiting for approval, 2 done
    @State private var words = ""
    @State private var status = "On the PC press Get from iPhone, then Pair a new iPhone, and point the camera at the code."

    var body: some View {
        NavigationView {
            VStack(spacing: 16) {
                if step == 0 {
                    QRScanner { handle($0) }.clipShape(RoundedRectangle(cornerRadius: 14))
                } else if step == 1 {
                    Spacer()
                    Text("Check the PC shows these four words").font(.headline)
                    Text(words)
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                        .multilineTextAlignment(.center)
                        .foregroundColor(Color(red: 0.17, green: 0.82, blue: 0.71))
                    ProgressView().padding(.top, 8)
                    Spacer()
                } else {
                    Spacer()
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 72)).foregroundColor(.green)
                    Spacer()
                }
                Text(status).multilineTextAlignment(.center).font(.callout)
            }
            .padding()
            .navigationTitle("Add this PC")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) { Button(step == 2 ? "Done" : "Cancel") { dismiss() } }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func handle(_ text: String) {
        guard step == 0 else { return }
        guard let code = PairCode.parse(text) else {
            status = "That is not a SiteScan pairing code. Use Pair a new iPhone on the PC."
            return
        }
        step = 1
        status = "If the four words match, press Approve on the PC."
        Task {
            do {
                let pc = try await Pairer.join(code) { w in words = w }
                step = 2
                status = "Paired with \(pc.name). You can send scans any time now."
            } catch {
                step = 0
                status = error.localizedDescription
            }
        }
    }
}

struct PCsView: View {
    @ObservedObject private var store = PCStore.shared
    @State private var adding = false

    var body: some View {
        NavigationView {
            Group {
                if store.pcs.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "desktopcomputer").font(.system(size: 44)).foregroundColor(.secondary)
                        Text("No PC paired yet").font(.headline)
                        Text("Pair once with the QR code on your PC. After that, sending a scan is one tap.")
                            .multilineTextAlignment(.center).foregroundColor(.secondary).font(.callout)
                        Button("Add this PC") { adding = true }.buttonStyle(.borderedProminent)
                    }
                    .padding(30)
                } else {
                    List {
                        ForEach(store.pcs) { pc in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(pc.name).font(.headline)
                                Text("\(pc.host)  |  paired \(pc.added.formatted(date: .abbreviated, time: .omitted))")
                                    .font(.footnote).foregroundColor(.secondary)
                                if let t = pc.lastSent {
                                    Text("Last sent \(t.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.footnote).foregroundColor(.secondary)
                                }
                            }
                        }
                        .onDelete { offsets in
                            for i in offsets { store.remove(store.pcs[i]) }
                        }
                        Section(footer: Text("Swipe left to remove a PC. Its key is deleted from this iPhone. Also remove the iPhone on the PC if you no longer trust it.")) { EmptyView() }
                    }
                }
            }
            .navigationTitle("My PCs")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { adding = true } label: { Image(systemName: "plus") }
                }
            }
        }
        .navigationViewStyle(.stack)
        .sheet(isPresented: $adding) { AddPCView() }
    }
}
