import SwiftUI

struct RootView: View {
    @StateObject private var c = ScanController()
    @State private var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            ContentView(c: c)
                .tabItem { Label("Scan", systemImage: "viewfinder") }
                .tag(0)
            LibraryView()
                .tabItem { Label("Library", systemImage: "square.grid.2x2") }
                .tag(1)
            PCsView()
                .tabItem { Label("My PCs", systemImage: "desktopcomputer") }
                .tag(2)
        }
        .accentColor(Color(red: 0.17, green: 0.82, blue: 0.71))
        .onAppear { c.start() }
        // The camera is shared with the QR reader, so scanning stops while another tab is open.
        .onChange(of: tab) { t in
            if t == 0 {
                c.start()
            } else {
                if c.phase == .recording { c.phase = .paused }
                c.pause()
            }
        }
    }
}
