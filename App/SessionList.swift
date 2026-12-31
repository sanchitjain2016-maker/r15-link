import SwiftUI
import UIKit

private struct SharedSession: Identifiable {
    var id: URL
}
private struct SessionShare: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _,_,_,_ in
            try? FileManager.default.removeItem(at: url)
        }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
// Loads one file when opened. Reading inside the row would reload every log on each event.
private struct SessionText: View {
    let file: URL
    @State private var text = "Loading…"
    var body: some View {
        ScrollView {
            Text(text).font(.system(.caption,design:.monospaced)).textSelection(.enabled).padding()
        }
        .navigationTitle("Session details").navigationBarTitleDisplayMode(.inline)
        .onAppear { text = (try? String(contentsOf: file, encoding: .utf8)) ?? "File unavailable" }
    }
}
struct SessionList: View {
    @EnvironmentObject var ble: BikeBLE
    @State private var files = [URL]()
    @State private var share: SharedSession?
    @State private var problem = ""
    var body: some View {
        List {
            Section {
                Text("Logs save automatically on this iPhone. Each file includes setup, connection events and audio diagnostics. A new file starts after disconnect or relaunch.")
                Text("Times in the files are UTC. Sharing includes speed and event times. No audio, routes, song names or raw packets are saved.")
                    .font(.footnote).foregroundStyle(.secondary)
                if let error = ble.journal.failure { Text(error).foregroundColor(.red) }
                if !problem.isEmpty { Text(problem).foregroundColor(.red) }
                Button("Share last 5 sessions") {
                    do { share = SharedSession(id: try ble.journal.recentSnapshot()) }
                    catch { problem = "Could not prepare recent logs." }
                }.disabled(files.isEmpty)
                Button("Mark an issue now") { ble.add("ev","Rider marked an issue"); reload() }
            }
            Section("Sessions on this phone") {
                ForEach(files, id: \.self) { file in
                    let meta = try? file.resourceValues(forKeys: [.creationDateKey, .fileSizeKey, .contentModificationDateKey])
                    let active = file == ble.journal.current
                    HStack {
                        NavigationLink {
                            SessionText(file: file)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(meta?.creationDate?.formatted(date: .abbreviated,time: .standard) ?? file.lastPathComponent).font(.headline)
                                let size = ByteCountFormatter.string(fromByteCount: Int64(meta?.fileSize ?? 0),countStyle:.file)
                                Text((active ? "Current" : "Saved") + " · " + size).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Button {
                            do { share = SharedSession(id: try ble.journal.snapshot(file)) }
                            catch { problem = "Unable to prepare a copy of this session." }
                        } label: {
                            Image(systemName:"square.and.arrow.up").frame(width:44,height:44)
                        }.buttonStyle(.borderless).accessibilityLabel("Share session")
                    }
                }
            }
        }
        .navigationTitle("Session logs")
        .onAppear { reload() }
        .onChange(of: ble.log.last?.id) { _ in reload() }
        .sheet(item: $share) { item in SessionShare(url: item.id) }
    }
    private func reload() { files = ble.journal.files() }
}
