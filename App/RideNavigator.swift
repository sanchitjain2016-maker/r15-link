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

final class RiderRoute {
    let polyline: MKPolyline
    let expectedTravelTime: Double
    let signals: [RoadPoint]
    init(_ line: MKPolyline, _ time:Double, _ lights:[RoadPoint]) {
        polyline=line
        expectedTravelTime=time
        signals=lights
    }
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
    @Published var route: RiderRoute?
    @Published var signal: SignalAhead?
    @Published var trafficText = ""
    @Published var offline = (UserDefaults.standard.object(forKey:"ride.ncr") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(offline,forKey:"ride.ncr") }
    }
    @Published var spoken = UserDefaults.standard.bool(forKey:"ride.spoken") {
        didSet { UserDefaults.standard.set(spoken,forKey:"ride.spoken"); voice.reset() }
    }
    @Published var traffic = UserDefaults.standard.bool(forKey:"ride.traffic") {
        didSet {
            UserDefaults.standard.set(traffic,forKey:"ride.traffic")
            if !traffic { clearTraffic() }
        }
    }
    private let voice = RideVoice()
    private let ahead = AheadTraffic()
    private var trafficNotice:String?
    private var trafficExpiry=Date.distantPast
    private var trafficLimit=0.0
    private var generation=UUID()
    private var routing:Task<Void,Never>?
    private var hadRoute=false
    private var failures=0
    // Last position iOS knows, for sorting nearby places. Never asks for permission.
    var here:CLLocation? { gps.location }
    func locateOnce() {
        guard !active, [.authorizedAlways,.authorizedWhenInUse].contains(gps.authorizationStatus) else { return }
        gps.requestLocation()
    }
    // Keep the destination when a route cannot be made yet. Wait 12 s, then up to a minute.
    private var retryGap:Double { min(60,12*pow(2,Double(max(0,failures-1)))) }
    private func retryLater(_ why:String) {
        failures+=1
        info=why+" Trying again in about \(Int(retryGap)) s."
        bike?.add("ev","Route attempt \(failures) failed, destination kept")
    }
    @Published var rider: CLLocationCoordinate2D?
    private func clearTraffic() {
        ahead.stop()
        trafficText=""
        trafficNotice=nil
        trafficExpiry = .distantPast
    }
    func previewVoice() { voice.reset(); voice.say("R15 Link. Voice guidance is on.",key:"preview") }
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
        // Otherwise iOS can stop GPS at a long halt and not restart it.
        gps.pausesLocationUpdatesAutomatically = false
    }

    func start(_ target: MKMapItem) {
        stop()
        destination = target
        active = true
        info = "Waiting for GPS…"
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
        if flag && active { if current == nil { resume() }; resend() }
    }
    func stop() {
        generation=UUID()
        routing?.cancel()
        routing=nil
        voice.reset()
        rider=nil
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
        failures = 0
        hadRoute = false
        lastProgress = 0
        lastQuery = .distantPast
        info = "Guidance ended"
    }
    private func invalidateCue() {
        voice.hush()
        expiry?.invalidate()
        signal=nil
        clearTraffic()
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
        // "Location unknown" is temporary. iOS keeps trying, and the 12 s cue timer still applies.
        guard active, (error as? CLError)?.code != .locationUnknown else { return }
        invalidateCue()
        info = "GPS unavailable. Waiting for a better signal."
    }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard active, let point = locations.last, point.horizontalAccuracy >= 0,
              point.horizontalAccuracy <= 40, abs(point.timestamp.timeIntervalSinceNow) < 8 else { return }
        if route == nil {
            if request == nil && routing == nil && Date().timeIntervalSince(lastQuery) >= retryGap { calculate(point) }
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
        voice.reset()
        generation=UUID()
        if offline {
            let token=generation
            let a=NCRPoint(location.coordinate.latitude,location.coordinate.longitude)
            let c=destination.placemark.coordinate
            let b=NCRPoint(c.latitude,c.longitude)
            info="Finding a Delhi NCR route on this iPhone…"
            let course:Double?=location.speed>2 && location.course>=0 ? location.course : nil
            routing=Task.detached(priority:.userInitiated) { [weak self] in
                let plan=NCRRoads.shared?.plan(a,b,course:course) ?? .noPath
                guard !Task.isCancelled else { return }
                await self?.accept(plan,token:token)
            }
            return
        }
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
                let none = (error as? MKError)?.code == .directionsNotFound
                if self.hadRoute || !none { self.retryLater("No route yet. Check the network."); return }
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
            self.route = RiderRoute(route.polyline,route.expectedTravelTime,[])
            self.hadRoute = true
            self.failures = 0
            self.bike?.add("ev","In-app route ready")
            self.lastProgress = 0
            self.errors = 0
            self.info = "Route ready · waiting for GPS"
            if let here = self.gps.location, here.horizontalAccuracy >= 0, here.horizontalAccuracy <= 40,
               abs(here.timestamp.timeIntervalSinceNow) < 8 { self.follow(here) }
        }
    }
    @MainActor private func accept(_ result:NCRPlan,token:UUID) {
        guard active,token==generation else { return }
        routing=nil
        let plan:NCRPath
        switch result {
        case .path(let path) where path.points.count>1: plan=path
        case .arrived:
            stop()
            info="Already near the destination."
            return
        case .noStart:
            retryLater("No mapped road beside you yet. Move towards a road.")
            return
        case .noGoal:
            stop()
            info="The destination is outside the Delhi NCR map or far from a road. Check the pin or select Online driving."
            return
        default:
            if hadRoute { retryLater("No local route from here."); return }
            stop()
            info="No local route. Check the pin or select Online driving for wider coverage."
            return
        }
        let points=plan.points.map { MKMapPoint(CLLocationCoordinate2D(latitude:$0.lat,longitude:$0.lon)) }
        var nodes=[RoadPoint]()
        var along=0.0
        for p in points {
            if let prev=nodes.last { along+=prev.point.distance(to:p) }
            nodes.append(RoadPoint(point:p,along:along))
        }
        guard along>0 else { stop(); info="Already near the destination."; return }
        path=nodes
        lastProgress=0
        errors=0
        turns=plan.turns.map { RoadTurn(at:nodes[$0.0].along,text:$0.1) }
        let line=points.withUnsafeBufferPointer { MKPolyline(points:$0.baseAddress!,count:$0.count) }
        route=RiderRoute(line,plan.seconds,plan.lights.map { nodes[$0] })
        hadRoute=true
        failures=0
        bike?.add("ev","On-device route ready · \(plan.lights.count) mapped signals")
        info="Route ready · waiting for GPS"
        if let fix=gps.location,fix.horizontalAccuracy>=0,fix.horizontalAccuracy<=40,
           abs(fix.timestamp.timeIntervalSinceNow)<8 { follow(fix) }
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
        rider=location.coordinate
        let previousLight=signal
        signal=SignalAhead.next(route.signals.map { $0.along },progress:progress)
        if traffic {
            if Date()>trafficExpiry || progress>trafficLimit {
                trafficText=""
                trafficNotice=nil
            }
            ahead.check(path:path,progress:progress) { [weak self,weak route] text,notice in
                guard let self=self,let route=route,self.route === route,self.traffic else { return }
                self.trafficText=text ?? "No matching traffic estimate"
                self.trafficNotice=notice
                self.trafficExpiry=Date().addingTimeInterval(150)
                self.trafficLimit=progress+700
                if let notice=notice,self.spoken,(self.current?.metres ?? 0)>300 {
                    self.voice.say("Traffic advisory ahead. "+notice,key:"traffic-"+notice)
                }
            }
        }
        var cue = GuidanceFrame(instruction: next.text, metres: Int(max(0,next.at-progress).rounded()),
                                remaining: Int(left), minutes: Int(ceil(route.expectedTravelTime * left / end.along / 60)))
        cue.signalMetres=signal?.metres
        cue.trafficAlert=trafficNotice != nil
        if spoken { voice.update(cue,turn:Int(next.at),light:signal) }
        let changed = cue.instruction != current?.instruction || previousLight?.index != signal?.index ||
            current?.trafficAlert != cue.trafficAlert || (cue.metres<=120 && (current?.metres ?? 0)>120)
        current = cue
        info = offline ? "Delhi NCR · on-device estimate" : "Online driving · estimated time"
        expiry?.invalidate()
        expiry = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self] _ in
            self?.invalidateCue()
            self?.info = "GPS delayed · guidance paused"
        }
        if changed || Date().timeIntervalSince(lastSent) >= 2 {
            resend()
            lastSent = Date()
        }
    }
}

struct RouteMap: UIViewRepresentable {
    let route: RiderRoute
    let traffic: Bool
    let rider: CLLocationCoordinate2D?
    final class Coordinator: NSObject, MKMapViewDelegate {
        var shown: RiderRoute?
        var last: CLLocation?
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
        map.showsTraffic=traffic
        if context.coordinator.shown === route {
            if let rider=rider {
                let position=CLLocation(latitude:rider.latitude,longitude:rider.longitude)
                if position.distance(from:context.coordinator.last ?? position)>180 || context.coordinator.last==nil {
                    context.coordinator.last=position
                    map.setRegion(MKCoordinateRegion(center:rider,latitudinalMeters:2400,longitudinalMeters:2400),animated:false)
                }
            }
            return
        }
        map.removeAnnotations(map.annotations.filter { $0 is MKPointAnnotation })
        for stop in route.signals {
            let pin=MKPointAnnotation()
            pin.coordinate=stop.point.coordinate
            pin.title="Mapped traffic signal"
            map.addAnnotation(pin)
        }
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
        Section {
            ZStack(alignment:.bottomLeading) {
                Color.black.frame(height:100).overlay(GeometryReader { g in Image("BatSignal").resizable().scaledToFill().frame(width:g.size.width,height:100).clipped() })
                LinearGradient(colors:[.clear,.black.opacity(0.96)],startPoint:.top,endPoint:.bottom)
                HStack {
                    Text("R15  /  NAVIGATION").font(.system(.headline,design:.monospaced).bold())
                    Spacer()
                    Text(nav.offline ? "NCR" : "ONLINE").font(.caption.bold())
                }.foregroundColor(.batGold).padding(14)
            }.frame(height:100).listRowInsets(EdgeInsets()).clipped()
            if let cue=nav.current {
                HStack(spacing:14) {
                    Image(systemName:cue.icon==4 ? "arrow.turn.up.left" : cue.icon==1 ? "arrow.turn.up.right" : cue.icon==36 ? "flag.checkered" : "location.north")
                        .font(.largeTitle).foregroundColor(.batGold)
                    VStack(alignment:.leading) {
                        Text("\(cue.metres) m").font(.system(.largeTitle,design:.monospaced).bold()).foregroundColor(.batGold)
                        Text(cue.instruction).font(.headline)
                        Text(String(format:"%.1f km remaining · ~%d min",Double(cue.remaining)/1000,cue.minutes)).font(.caption)
                    }
                }
            }
            if let signal=nav.signal {
                Label("Signal ahead · \(signal.metres) m",systemImage:"light.beacon.max.fill")
                    .font(.headline).foregroundColor(.batGold)
                Text("Mapped location only. Live color and timing unavailable.").font(.caption).foregroundStyle(.secondary)
            }
            if nav.traffic && !nav.trafficText.isEmpty {
                Label(nav.trafficText,systemImage:"car.fill").foregroundColor(.batGold)
            }
            Text(nav.info).foregroundStyle(.secondary)
            if nav.active { Button("End guidance",role:.destructive) { nav.stop() } }
        }
        if let route=nav.route {
            Section("Route") {
                RouteMap(route:route,traffic:nav.traffic,rider:nav.rider).frame(height:260)
                if nav.offline {
                    Text("\(route.signals.count) mapped signals on this route · alerts within 1 km").font(.caption)
                }
                DisclosureGroup("Route steps") {
                    ForEach(nav.turns) { step in Text(step.text).font(.subheadline) }
                    Text("Arrive near destination").font(.subheadline)
                }
            }
        }
    }
}

struct RideSettings: View {
    @EnvironmentObject var nav: RideNavigator
    @EnvironmentObject var ble: BikeBLE
    var body: some View {
        Section("Ride settings") {
            Picker("Routing",selection:$nav.offline) {
                Text("Delhi NCR · offline").tag(true)
                Text("Online driving").tag(false)
            }.disabled(nav.active)
            Toggle("Spoken guidance",isOn:$nav.spoken)
            if nav.spoken { Button("Preview voice") { nav.previewVoice() } }
            Toggle("Traffic ahead · online",isOn:$nav.traffic)
            if nav.traffic {
                Text("Uses Apple Maps traffic and advisories where available. Short route sections are sent to Apple for estimates.").font(.caption)
            }
            Toggle("Send turns to TFT", isOn: $nav.tft)
            if nav.tft { Text(ble.connected ? ble.guideStatus : "Waiting for bike").font(.caption) }
            if nav.tft && !nav.active {
                Button("Test TFT navigation for 6 seconds") { ble.testGuidance() }
                    .disabled(!ble.connected || ble.telemetry.speed != 0)
            }
            Text(nav.offline ? "Offline routing is experimental. Coverage, restrictions and signals may be incomplete. Routes end at the nearest mapped road. Basemap tiles may need internet. Obey posted signs and signals." : "Driving directions may include motorcycle restrictions. Signal alerts require Delhi NCR offline routing.")
                .font(.footnote).foregroundStyle(.secondary)
            Link("© OpenStreetMap contributors · ODbL",destination:URL(string:"https://www.openstreetmap.org/copyright")!)
                .font(.caption)
        }
    }
}
