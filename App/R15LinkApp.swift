import SwiftUI

final class LaunchDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // iOS relaunches the app without a screen when the bike comes back.
        // The Bluetooth manager must exist by the end of this call to receive the link.
        _ = BikeBLE.shared
        return true
    }
}

@main
struct R15LinkApp: App {
    @UIApplicationDelegateAdaptor(LaunchDelegate.self) private var launch
    @StateObject private var ble = BikeBLE.shared
    @StateObject private var nav = RideNavigator()
    @StateObject private var spotify = SpotifyController()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(ble).environmentObject(spotify).environmentObject(nav)
                .onAppear {
                    nav.bike = ble
                    spotify.report = { [weak bike = ble] event in bike?.add("ev", event) }
                    spotify.setVisible(phase == .active)
                }
                .onChange(of: phase) { next in
                    guard next != .inactive else { return }
                    nav.setForeground(next == .active)
                    ble.add("ev", next == .active ? "Foreground" : "Leaving foreground")
                    spotify.setVisible(next == .active)
                    if next == .active { ble.checkSavedBike() } else { ble.prepareBackgroundScan() }
                }
                .onChange(of: spotify.current) { ble.syncTrack($0, playing: !spotify.paused) }
                .onChange(of: spotify.paused) { ble.syncTrack(spotify.current, playing: !$0) }
                .onChange(of: ble.syncTFT) { _ in ble.syncTrack(spotify.current, playing: !spotify.paused) }
                .onChange(of: ble.connected) { connected in
                    if connected {
                        ble.syncTrack(spotify.current, playing: !spotify.paused)
                        spotify.reconnect()
                        nav.resend()
                    }
                }
                .onOpenURL { spotify.handle($0) }
        }
    }
}
