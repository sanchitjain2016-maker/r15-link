import SwiftUI
import MapKit

struct RoadPoint {
    let point: MKMapPoint
    let along: Double
}
struct RoadTurn: Identifiable {
    let id = UUID()
    let at: Double
    let text: String
}

final class RideNavigator: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let gps = CLLocationManager()
    private var request: MKDirections?
    private var destination: MKMapItem?
    private var path = [RoadPoint]()
    private var lastQuery = Date.distantPast
    private var lastSent = Date.distantPast
    private var lastProgress = 0.0
    private var errors = 0
    private var expiry: Timer?
    private var foreground = true
    weak var bike: BikeBLE?
    @Published var route: MKRoute?
    @Published var turns = [RoadTurn]()
    @Published var current: GuidanceFrame?
    @Published var info = "Choose a destination to start a driving route."
    @Published var active = false
    @Published var tft = (UserDefaults.standard.object(forKey: "ride.guide") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(tft, forKey: "ride.guide")
            if tft { resend() } else if active { bike?.sendGuide(.stop) }
        }
    }
    override init() {
        super.init()
        gps.delegate = self
        gps.activityType = .automotiveNavigation
        gps.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        gps.distanceFilter = kCLDistanceFilterNone
    }

    func start(_ target: MKMapItem) {
        stop()
        destination = target
        active = true
        bike?.navigating = true
        bike?.add("ev","In-app driving guidance requested")
        resume()
    }
    private func resume() {
        guard active, foreground else { return }
        info = "Waiting for a GPS fix…"
        switch gps.authorizationStatus {
        case .notDetermined: gps.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            gps.allowsBackgroundLocationUpdates = true
            gps.showsBackgroundLocationIndicator = true
            gps.startUpdatingLocation()
        default: stop(); info = "Allow location while using R15 Link in iPhone Settings."
        }
    }
    func setForeground(_ flag: Bool) {
        foreground = flag
        if flag && active { resume(); resend() }
    }
    func stop() {
        if active { bike?.add("ev","In-app guidance ended") }
        invalidateCue()
        request?.cancel()
        request = nil
        gps.stopUpdatingLocation()
        gps.allowsBackgroundLocationUpdates = false
        path = []
        turns = []
        destination = nil
        route = nil
        active = false
        bike?.navigating = false
        errors = 0
        lastProgress = 0
        lastQuery = .distantPast
        info = "Guidance ended"
    }
    private func invalidateCue() {
        expiry?.invalidate()
        if current != nil && tft { bike?.sendGuide(.stop) }
        current = nil
    }
    func resend() {
        if tft && active, let cue = current { bike?.sendGuide(cue) }
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if active && (manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted) {
            stop()
            info = "Location unavailable · route stopped"
        } else { resume() }
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard active else { return }
        invalidateCue()
        info = "GPS unavailable. Waiting for a better signal."
    }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard active, let point = locations.last, point.horizontalAccuracy >= 0,
              point.horizontalAccuracy <= 40, abs(point.timestamp.timeIntervalSinceNow) < 8 else { return }
        if route == nil {
            if request == nil && Date().timeIntervalSince(lastQuery) >= 12 { calculate(point) }
            return
        }
        follow(point)
    }
    private func calculate(_ location: CLLocation) {
        guard let destination = destination else { return }
        invalidateCue()
        route = nil
        turns = []
        lastQuery = Date()
        let config = MKDirections.Request()
        config.source = MKMapItem(placemark: MKPlacemark(coordinate: location.coordinate))
        config.destination = destination
        config.transportType = .automobile
        let directions = MKDirections(request: config)
        request = directions
        info = "Calculating route…"
        directions.calculate { [weak self, weak directions] result, error in
            guard let self = self, let directions = directions, self.request === directions, self.active else { return }
            self.request = nil
            guard let route = result?.routes.first, route.polyline.pointCount > 1 else {
                self.stop()
                self.info = "Route unavailable. Check coverage and network, then try again."
                return
            }
            var length = 0.0
            var nodes = [RoadPoint]()
            var cues = [RoadTurn]()
            for step in route.steps {
                if !step.instructions.isEmpty { cues.append(RoadTurn(at: length, text: step.instructions)) }
                for i in 0..<step.polyline.pointCount {
                    let next = step.polyline.points()[i]
                    if let prev = nodes.last { length += prev.point.distance(to: next) }
                    nodes.append(RoadPoint(point: next, along: length))
                }
            }
            guard length > 0, !cues.isEmpty else { self.stop(); self.info = "No driving steps available."; return }
            self.turns = cues
            self.path = nodes
            self.route = route
            self.bike?.add("ev","In-app route ready")
            self.lastProgress = 0
            self.errors = 0
            self.info = "Route ready · waiting for GPS"
            if let here = self.gps.location, here.horizontalAccuracy >= 0, here.horizontalAccuracy <= 40,
               abs(here.timestamp.timeIntervalSinceNow) < 8 { self.follow(here) }
        }
    }
    private func follow(_ location: CLLocation) {
        guard let route = route, let end = path.last, path.count > 1 else { return }
        let here = MKMapPoint(location.coordinate)
        var best = Double.infinity
        var progress = lastProgress
        for i in 1..<path.count {
            let a = path[i-1], b = path[i]
            if b.along < lastProgress - 60 || a.along > lastProgress + 1500 { continue }
            let dx = b.point.x - a.point.x, dy = b.point.y - a.point.y
            let norm = dx*dx + dy*dy
            guard norm > 0 else { continue }
            let dot = (here.x-a.point.x)*dx + (here.y-a.point.y)*dy
            let t = max(0, min(1, dot/norm))
            let distance = here.distance(to: MKMapPoint(x: a.point.x+t*dx, y: a.point.y+t*dy))
            if distance < best {
                best = distance
                progress = a.along + t*(b.along-a.along)
            }
        }
        if best > 45 {
            invalidateCue()
            errors += 1
            info = "Off route · checking GPS"
            if errors >= 3 && Date().timeIntervalSince(lastQuery) > 12 { calculate(location) }
            return
        }
        errors = 0
        lastProgress = progress
        let left = max(0, end.along-progress)
        if left < 22 && here.distance(to: end.point) < 30 { stop(); info = "Arrived"; bike?.sendNotice(.arrival); return }
        let next = turns.first { $0.at > progress + 4 } ?? RoadTurn(at: end.along, text: "Arrive at destination")
        let cue = GuidanceFrame(instruction: next.text, metres: Int(max(0,next.at-progress).rounded()),
                                remaining: Int(left), minutes: Int(ceil(route.expectedTravelTime * left / end.along / 60)))
        let changed = cue.instruction != current?.instruction
        current = cue
        info = "Driving route · estimated time"
        expiry?.invalidate()
        expiry = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self] _ in
            self?.invalidateCue()
            self?.info = "GPS delayed · guidance paused"
        }
        if changed || Date().timeIntervalSince(lastSent) >= 5 {
            resend()
            lastSent = Date()
        }
    }
}

struct RouteMap: UIViewRepresentable {
    let route: MKRoute
    final class Coordinator: NSObject, MKMapViewDelegate {
        var shown: MKRoute?
        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            let line = MKPolylineRenderer(overlay: overlay)
            line.strokeColor = UIColor(Color.batGold)
            line.lineWidth = 5
            return line
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.overrideUserInterfaceStyle = .dark
        map.delegate = context.coordinator
        map.showsUserLocation = true
        return map
    }
    func updateUIView(_ map: MKMapView, context: Context) {
        guard context.coordinator.shown !== route else { return }
        context.coordinator.shown = route
        map.removeOverlays(map.overlays)
        map.addOverlay(route.polyline)
        map.setVisibleMapRect(route.polyline.boundingMapRect, edgePadding: UIEdgeInsets(top: 22,left: 22,bottom: 22,right: 22), animated: false)
    }
}

struct GuidancePanel: View {
    @EnvironmentObject var nav: RideNavigator
    @EnvironmentObject var ble: BikeBLE
    var body: some View {
        Section("Driving guidance") {
            if let cue = nav.current {
                Text("\(cue.metres) m").font(.title.bold()).foregroundColor(.batGold)
                Text(cue.instruction).font(.headline)
                Text(String(format: "%.1f km remaining · about %d min",Double(cue.remaining)/1000, cue.minutes))
            }
            Text(nav.info).foregroundStyle(.secondary)
            if let route = nav.route {
                RouteMap(route: route).frame(height: 200)
                DisclosureGroup("Route steps") {
                    ForEach(nav.turns) { step in Text(step.text).font(.subheadline) }
                }
            }
            Toggle("Send turns to TFT (beta)", isOn: $nav.tft)
            if nav.tft { Text(ble.connected ? ble.guideStatus : "Waiting for bike").font(.caption) }
            if nav.tft && !nav.active {
                Button("Test TFT navigation for 6 seconds") { ble.testGuidance() }
                    .disabled(!ble.connected || ble.telemetry.speed != 0)
                Text("While parked, look for TEST ONLY in the bike’s navigation menu.").font(.caption)
            }
            Text("Start a route here to send turns. GPS stays active with the screen locked until guidance ends. Verify TFT distance and arrows while parked. Follow road signs if instructions differ.")
                .font(.footnote).foregroundStyle(.secondary)
            if nav.active { Button("End guidance", role: .destructive) { nav.stop() } }
        }
    }
}
