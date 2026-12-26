import SwiftUI

@main
struct R15LinkApp: App {
    @StateObject private var ble = BikeBLE()
    @StateObject private var spotify = SpotifyController()
    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(ble).environmentObject(spotify)
                .onOpenURL { spotify.handle($0) }
        }
    }
}
