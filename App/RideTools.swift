import AVFoundation
import CallKit
import CoreLocation
import MapKit
import MediaPlayer
import SwiftUI
import UserNotifications

private final class CallStatus: NSObject, ObservableObject, CXCallObserverDelegate {
    @Published private(set) var summary = "No active call"
    private let observer = CXCallObserver()

    override init() {
        super.init()
        observer.setDelegate(self, queue: .main)
        refresh()
    }

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) { refresh() }

    private func refresh() {
        if let call = observer.calls.first(where: { !$0.hasEnded }) {
            summary = call.isOnHold ? "Call on hold" : call.hasConnected ? "Call in progress"
                : call.isOutgoing ? "Outgoing call" : "Incoming call"
        } else {
            summary = "No active call"
        }
    }
}

struct PhoneToolsView: View {
    @EnvironmentObject var ble: BikeBLE
    @Environment(\.openURL) private var openURL
    @StateObject private var calls = CallStatus()
    @AppStorage("r15link.connectionAlerts") private var alerts = false
    @State private var alertStatus = ""
    @State private var musicAccess = MPMediaLibrary.authorizationStatus()
    @State private var track = "No track playing in Apple Music"
    @State private var playing = false
    @State private var audioRoute = ""
    @State private var number = ""
    @State private var watchingMusic = false
    private var player: MPMusicPlayerController { .systemMusicPlayer }

    var body: some View {
        Form {
            SpotifySection()
            Section("Apple Music") {
                if musicAccess == .authorized {
                    Text(track)
                    HStack {
                        Spacer()
                        playbackButton("Previous track", icon: "backward.fill") { player.skipToPreviousItem() }
                        Spacer()
                        playbackButton(playing ? "Pause" : "Play", icon: playing ? "pause.fill" : "play.fill") {
                            playing ? player.pause() : player.play()
                            refreshMusic()
                        }
                        Spacer()
                        playbackButton("Next track", icon: "forward.fill") { player.skipToNextItem() }
                        Spacer()
                    }
                    .buttonStyle(.borderless)
                } else if musicAccess == .notDetermined {
                    Button("Enable Apple Music controls") {
                        MPMediaLibrary.requestAuthorization { status in
                            DispatchQueue.main.async {
                                musicAccess = status
                                startWatchingMusic()
                            }
                        }
                    }
                } else {
                    Text("Allow Media & Apple Music access in iPhone Settings to use playback controls.")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Audio diagnostics") {
                LabeledContentRow(title: "iPhone audio output", value: audioRoute)
                LabeledContentRow(title: "Last drop with bike connected", value: ble.lastVolumeDrop)
                LabeledContentRow(title: "Bike volume signal", value: ble.bikeVolumeSignal)
                Toggle("Pause bike link on repeated volume down", isOn: $ble.isolateBurst)
                Text("Optional test. Three bike signals in two seconds pause this app’s bike link until you reconnect. Bike data and title updates pause. Spotify playback is left alone. Disabled during in-app guidance. Direct iOS volume commands can still occur.")
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle("Mark Google Maps guidance as on", isOn: $ble.mapsTest)
                    .disabled(!ble.connected)
                Text("Manual log marker for this connection only. Set while parked. Direct iOS controls are invisible to the bike signal monitor.")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("Session logs include manual volume changes when iOS reports them. System readings can be delayed or missing.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Calls") {
                Text(calls.summary)
                TextField("Phone number", text: $number).keyboardType(.phonePad)
                Button("Call with iPhone") {
                    let digits = number.filter { $0.isASCII && $0.isNumber }
                    let dial = (number.trimmingCharacters(in: .whitespaces).hasPrefix("+") ? "+" : "") + digits
                    if let url = URL(string: "tel:" + dial) { openURL(url) }
                }
                .disabled(number.filter { $0.isASCII && $0.isNumber }.isEmpty)
            }
            Section("Notifications") {
                Toggle("Request iPhone alerts on next bike connection", isOn: $ble.requestAlerts)
                Text("Allow sharing only with your bike. Other apps’ alerts require the bike to support Apple notification sharing. Turn off sharing in iPhone Bluetooth settings to revoke it.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Send R15 Link test alert while parked") { ble.sendNotice(.test) }
                    .disabled(!ble.connected || ble.telemetry.speed != 0)
                Text(ble.alertStatus).font(.caption)
                LabeledContentRow(title: "Bike notification sharing",
                                  value: ble.connected ? (ble.notificationSharing ? "Authorized" : "Not authorized") : "Bike disconnected")
                if ble.connected && !ble.notificationSharing {
                    Text("If the bike offers Share System Notifications in iPhone Bluetooth settings, enable it there for dashboard alerts.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Toggle("Bike connection alerts", isOn: Binding(get: { alerts }, set: setAlerts))
                if !alertStatus.isEmpty {
                    Text(alertStatus).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Phone & media")
        .onAppear {
            musicAccess = MPMediaLibrary.authorizationStatus()
            startWatchingMusic()
            refreshRoute()
        }
        .onDisappear {
            if watchingMusic { player.endGeneratingPlaybackNotifications(); watchingMusic = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: .MPMusicPlayerControllerNowPlayingItemDidChange).receive(on: RunLoop.main)) { _ in refreshMusic() }
        .onReceive(NotificationCenter.default.publisher(for: .MPMusicPlayerControllerPlaybackStateDidChange).receive(on: RunLoop.main)) { _ in refreshMusic() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification).receive(on: RunLoop.main)) { _ in refreshRoute() }
    }

    private func playbackButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.title3).frame(width: 44, height: 44)
        }
        .accessibilityLabel(title)
    }

    private func startWatchingMusic() {
        guard musicAccess == .authorized else { return }
        if !watchingMusic { player.beginGeneratingPlaybackNotifications(); watchingMusic = true }
        refreshMusic()
    }

    private func refreshMusic() {
        guard musicAccess == .authorized, watchingMusic else { return }
        let item = player.nowPlayingItem
        track = [item?.title, item?.artist].compactMap { $0 }.joined(separator: " · ")
        if track.isEmpty { track = "No track playing in Apple Music" }
        playing = player.playbackState == .playing
    }

    private func refreshRoute() {
        audioRoute = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portName).joined(separator: ", ")
        if audioRoute.isEmpty { audioRoute = "No active output" }
    }

    private func setAlerts(_ enabled: Bool) {
        alertStatus = ""
        guard enabled else { alerts = false; return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, error in
            DispatchQueue.main.async {
                alerts = granted
                if !granted { alertStatus = error?.localizedDescription ?? "Allow notifications in iPhone Settings." }
            }
        }
    }
}

struct LabeledContentRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
            Spacer(minLength: 8)
            Text(value).multilineTextAlignment(.trailing).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct ParkingPin: Codable, Identifiable {
    var id: Date { savedAt }
    let latitude: Double
    let longitude: Double
    let savedAt: Date
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

final class ParkingLocation: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var pin: ParkingPin?
    @Published private(set) var message = ""
    private let manager = CLLocationManager()
    private let storageKey = "r15link.parkingPin"
    private var saving = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        if let data = UserDefaults.standard.data(forKey: storageKey) {
            pin = try? JSONDecoder().decode(ParkingPin.self, from: data)
        }
    }

    func save() {
        guard !saving else { return }
        saving = true
        message = "Getting the iPhone’s location…"
        requestIfAuthorized()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if saving, manager.authorizationStatus != .notDetermined { requestIfAuthorized() }
    }

    private func requestIfAuthorized() {
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse: manager.requestLocation()
        default:
            saving = false
            message = "Allow location access in iPhone Settings to save a parking pin."
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard saving else { return }
        saving = false
        guard let location = locations.last, location.horizontalAccuracy >= 0,
              abs(location.timestamp.timeIntervalSinceNow) < 60 else {
            message = "A recent GPS position is unavailable. Try again outside."
            return
        }
        let saved = ParkingPin(latitude: location.coordinate.latitude,
                               longitude: location.coordinate.longitude, savedAt: .now)
        pin = saved
        UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: storageKey)
        message = location.horizontalAccuracy <= 50 ? "Parking pin saved from this iPhone."
            : "Pin saved, but GPS was only accurate to \(Int(location.horizontalAccuracy)) m. Save again outside for a better pin."
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        saving = false
        message = error.localizedDescription
    }
}

// Coordinates are kept so a saved place opens the same spot, not another one with that name.
struct SavedPlace: Codable, Identifiable {
    var id: String { "\(name)|\(lat ?? 0)|\(lon ?? 0)" }
    let name: String
    var lat: Double?
    var lon: Double?
}

struct NavigationToolsView: View {
    @EnvironmentObject var parking: ParkingLocation
    @EnvironmentObject var nav: RideNavigator
    @AppStorage("ride.savedPlaces") private var oldSaved = Data()
    @AppStorage("ride.savedPlaces.v2") private var savedData = Data()
    @State var destination: String = ""
    @State private var showing = ""
    private var places: [SavedPlace] { (try? JSONDecoder().decode([SavedPlace].self, from: savedData)) ?? [] }
    private func store(_ list: [SavedPlace]) { savedData = (try? JSONEncoder().encode(list)) ?? savedData }
    private func importOldPlaces() {
        guard !oldSaved.isEmpty else { return }
        let names = (try? JSONDecoder().decode([String].self, from: oldSaved)) ?? []
        store(places + names.map { SavedPlace(name: $0) })
        oldSaved = Data()
    }
    private func label(_ item: MKMapItem) -> String { item.name ?? item.placemark.title ?? destination }
    private func isSaved(_ item: MKMapItem) -> Bool {
        let c = item.placemark.coordinate
        return places.contains { $0.lat == c.latitude && $0.lon == c.longitude }
    }
    private func toggleSaved(_ item: MKMapItem) {
        let c = item.placemark.coordinate
        let others = places.filter { !($0.lat == c.latitude && $0.lon == c.longitude) }
        store(isSaved(item) ? others : [SavedPlace(name: label(item), lat: c.latitude, lon: c.longitude)] + others)
    }
    private func open(_ place: SavedPlace) {
        guard let lat = place.lat, let lon = place.lon else { destination = place.name; search(); return }
        let item = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon)))
        item.name = place.name
        showing = place.name
        destination = place.name
        matches = [item]
        searchStatus = "Saved place. Tap it to start."
    }
    private func away(_ item: MKMapItem) -> String? {
        guard let here = nav.here, let there = item.placemark.location else { return nil }
        return String(format: "%.1f km away", here.distance(from: there) / 1000)
    }

    @State private var matches: [MKMapItem] = []
    @State private var searching = false
    @State private var searchStatus = ""

    var body: some View {
        Form {
            GuidancePanel()
            destinationSection
            if !places.isEmpty {
                Section("Saved places") {
                    ForEach(places) { place in
                        Button(place.name) { open(place) }.disabled(searching)
                    }
                    .onDelete { rows in var list = places; list.remove(atOffsets: rows); store(list) }
                    Text("Swipe left on a place to delete it.").font(.caption).foregroundStyle(.secondary)
                }
            }
            RideSettings()
            Section("Parked bike") {
                Button("Save my parking spot", action: parking.save)
                if let pin = parking.pin {
                    Text(pin.savedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Directions to parked bike") {
                        let item = MKMapItem(placemark: MKPlacemark(coordinate: pin.coordinate))
                        item.name = "Parked bike"
                        item.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeWalking])
                    }
                }
                if !parking.message.isEmpty {
                    Text(parking.message).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Navigation")
        .onChange(of: nav.offline) { _ in matches = []; searchStatus = "" }
        .onChange(of: destination) { text in
            if text != showing { matches = []; searchStatus = "" }
            showing = ""
        }
        .onAppear {
            importOldPlaces()
            nav.locateOnce()
            if !destination.isEmpty && matches.isEmpty { search() }
        }
    }

    private var destinationSection: some View {
        Section("Destination") {
            Text(nav.offline ? "Find a Delhi NCR place or enter coordinates. Short Google Maps links require internet." : "Search for a place or paste a Google Maps destination link.")
                .font(.footnote).foregroundStyle(.secondary)
            Text("The bike shows turns only from routes started here. Google Maps cannot send its turns to the bike.")
                .font(.footnote).foregroundStyle(.secondary)
            TextField("Place, coordinates or Google Maps link", text: $destination).submitLabel(.search).onSubmit(search)
            Button(searching ? "Searching…" : "Find routes", action: search)
                .disabled(searching || destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if !searchStatus.isEmpty { Text(searchStatus).foregroundStyle(.secondary) }
            ForEach(matches.indices, id: \.self) { index in
                let item = matches[index]
                HStack {
                    Button { nav.start(item) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name ?? "Destination")
                        if nav.offline {
                            Text(String(format:"%.5f, %.5f",item.placemark.coordinate.latitude,item.placemark.coordinate.longitude)).font(.caption).foregroundStyle(.secondary)
                        } else if let address = item.placemark.title {
                            Text(address).font(.caption).foregroundStyle(.secondary)
                        }
                        if let away = away(item) { Text(away).font(.caption).foregroundStyle(.secondary) }
                        Text("Start route").font(.caption.bold()).foregroundColor(.batGold)
                    }
                    }.buttonStyle(.borderless)
                    Spacer()
                    Button { toggleSaved(item) } label: {
                        Image(systemName: isSaved(item) ? "bookmark.fill" : "bookmark")
                    }.buttonStyle(.borderless).accessibilityLabel(isSaved(item) ? "Remove saved place" : "Save place")
                }
            }
        }
    }

    private func search() {
        let query = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !searching else { return }
        searching = true
        searchStatus = ""
        matches = []
        Task { @MainActor in
            defer { searching = false }
            var place = query
            if let range = query.range(of:"https://",options:.caseInsensitive) {
                guard let fragment = query[range.lowerBound...].split(whereSeparator: { $0.isWhitespace }).first,
                      let link = URL(string:String(fragment)),
                      let resolved = try? await GooglePinResolver().resolve(link), !resolved.isEmpty else {
                    searchStatus = "Couldn’t read that link. Paste the destination name or coordinates."
                    return
                }
                place = resolved
            }
            guard query == destination.trimmingCharacters(in:.whitespacesAndNewlines) else { return }
            if let (lat,lon) = MapDestination.point(place) {
                let item = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude:lat,longitude:lon)))
                item.name = place
                matches = [item]
                searchStatus = "Confirm the coordinates before starting."
                return
            }
            if nav.offline {
                let term=place
                let spot=nav.here?.coordinate ?? parking.pin?.coordinate
                let near=spot.map { NCRPoint($0.latitude,$0.longitude) }
                let results=await Task.detached(priority:.userInitiated) {
                    NCRPlace.search(NCRRoads.places,term,near:near)
                }.value
                guard query == destination.trimmingCharacters(in:.whitespacesAndNewlines) else { return }
                matches=results.map { result in
                    let coord=CLLocationCoordinate2D(latitude:result.point.lat,longitude:result.point.lon)
                    let item=MKMapItem(placemark:MKPlacemark(coordinate:coord))
                    item.name=result.name
                    return item
                }
                if matches.isEmpty { searchStatus="No offline match. Try coordinates or switch to Online driving." }
                return
            }
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = place
            if let spot = nav.here?.coordinate ?? parking.pin?.coordinate { request.region = MKCoordinateRegion(center: spot, latitudinalMeters: 20000, longitudinalMeters: 20000) }
            do {
                let result = try await MKLocalSearch(request: request).start().mapItems
                guard query == destination.trimmingCharacters(in:.whitespacesAndNewlines) else { return }
                matches = result
                if matches.isEmpty { searchStatus = "No matching destinations." }
            } catch {
                searchStatus = "Apple Maps search is unavailable. Try again or refine the destination."
            }
        }
    }
}
