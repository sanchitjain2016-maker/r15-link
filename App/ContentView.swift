import SwiftUI
import UIKit
import MapKit
import PhotosUI

extension Color {
    static let batGold = Color(red:0.96, green:0.79, blue:0.32)
}

struct ContentView: View {
    @EnvironmentObject var ble: BikeBLE
    @EnvironmentObject var spotify: SpotifyController
    @EnvironmentObject var nav: RideNavigator
    @StateObject private var parking = ParkingLocation()
    @State private var raw = ""
    @State private var bikeID = ""
    @State private var bikeKey = ""
    @State private var bikeNote = ""
    @State private var activeTool: Tool?
    @State private var showConfig = false
    @State private var expanded = false
    @AppStorage("ride.oilDue") private var oil = ""
    @AppStorage("ride.showFuel") private var showFuel = true
    @AppStorage("ride.showOil") private var showOil = true
    @AppStorage("ride.showParking") private var showParking = true
    @AppStorage("ride.showRides") private var showRides = true
    @AppStorage("r15link.fuelFills") private var fuelData = Data()
    @AppStorage("ride.since") private var since = 0.0
    enum Tool: String, Identifiable {
        case phone, navigation, history, fuel, logs, stations, live
        var id: String { rawValue }
    }
    private let accent = Color.batGold
    private let canvas = Color(white: 0.035)
    private let panel = Color(white: 0.085)
    private let detail = Color.white.opacity(0.67)
    private let outline = Color.white.opacity(0.10)
    private var odo: Double? { (ble.telemetry.odometer ?? 0) > 0 ? ble.telemetry.odometer : ble.lastOdo }
    private var version: String { Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "" }
    var body: some View {
        VStack(spacing:0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing:14) {
                        header.padding(.horizontal,-16).padding(.top,-16).id("top")
                        connection
                        if !ble.connected && !ble.found.isEmpty { devicesList }
                        if let cue = nav.current {
                            card("Next turn","arrow.triangle.turn.up.right.diamond.fill",.navigation) {
                                Text("\(cue.metres) m · \(cue.instruction)").font(.title3.bold())
                                if let light=nav.signal { Text("Signal ahead · \(light.metres) m").foregroundColor(.batGold) }
                                if nav.traffic && !nav.trafficText.isEmpty { Text(nav.trafficText).font(.caption) }
                            }
                        }
                        if ble.connected {
                            card("Live readings","speedometer",.live) { liveGrid }
                        }
                        card("Music & audio","headphones",.phone) {
                            Text(spotify.track.isEmpty ? (spotify.linked ? "Spotify · waiting for playback" : "Connect Spotify") : spotify.track).font(.headline)
                            Text(ble.syncTFT ? (ble.connected ? ble.mediaStatus : "Waiting for bike") : "Title sync off").font(.caption).foregroundColor(detail)
                            if !ble.routeWarning.isEmpty { Text(ble.routeWarning).font(.caption).foregroundColor(.red) }
                            if ble.bikeVolumeSignal.contains("signals") { Text(ble.bikeVolumeSignal).font(.caption.bold()).foregroundColor(.red) }
                        }
                        card("Navigation","map.fill",.navigation) {
                            HStack {
                                shortcut("Route","arrow.triangle.turn.up.right.diamond.fill",.navigation)
                                shortcut("Saved","bookmark.fill",.navigation)
                                shortcut("Petrol","fuelpump.fill",.stations)
                            }
                        }
                        if showParking { parkingCard }
                        if showRides { ridesCard }
                        if showFuel { fuelCard }
                        if showOil { oilCard }
                        card("Battery voltage","bolt.fill",.live) {
                            Text(number(ble.telemetry.battery ?? ble.lastBattery,unit:"V")).font(.title.bold())
                            Text(ble.telemetry.battery == nil ? "Last saved reading" : "Live reading").font(.caption).foregroundColor(detail)
                        }
                        card("Session logs","doc.text.fill",.logs) {
                            Text(ble.journal.failure ?? "Saved automatically · Open to review or share").font(.subheadline)
                        }
                        Button("Customize home") { showConfig = true }.buttonStyle(.borderedProminent).foregroundColor(.black).controlSize(.large)
                        Text("R15 Link   /   v\(version)").font(.caption).foregroundColor(detail)
                    }.padding(16).frame(maxWidth:600).frame(maxWidth:.infinity)
                }
                HStack(spacing:0) {
                    Button { withAnimation { proxy.scrollTo("top",anchor:.top) } } label: { dock("Home","house.fill") }
                    Button { activeTool = .fuel } label: { dock("Fuel","fuelpump.fill") }
                    Button { activeTool = .navigation } label: { dock("Route","location.fill") }
                    Button { activeTool = .history } label: { dock("Rides","flag.fill") }
                    Button { activeTool = .logs } label: { dock("Logs","doc.text.fill") }
                }.foregroundColor(accent).padding(.vertical,9).background(Color.black)
                    .overlay(alignment:.top) { Rectangle().fill(accent.opacity(0.32)).frame(height:1) }
            }
        }
        .background(canvas.ignoresSafeArea()).foregroundColor(.white).preferredColorScheme(.dark).tint(accent)
        .onAppear { if since == 0 && ble.connected { since = Date().timeIntervalSince1970 } }
        .onChange(of:ble.connected) { value in if value && since == 0 { since = Date().timeIntervalSince1970 } }
        .sheet(isPresented:$showConfig) { settings }
        .sheet(item:$activeTool) { tool in
            NavigationView {
                toolView(tool).toolbar { Button("Done") { activeTool = nil } }
            }.navigationViewStyle(.stack).environmentObject(parking).environmentObject(nav)
                .environmentObject(spotify).environmentObject(ble).tint(accent).preferredColorScheme(.dark)
        }
    }

    private var header: some View {
        Color.black
            .frame(height: 196)
            .overlay {
                GeometryReader { geometry in
                    Image("BatSignal")
                        .resizable()
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                }
                .accessibilityHidden(true)
            }
            .overlay {
                LinearGradient(stops: [
                    .init(color: .black.opacity(0.82), location: 0),
                    .init(color: .clear, location: 0.43),
                    .init(color: .clear, location: 0.59),
                    .init(color: canvas, location: 1)
                ], startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
            }
            .overlay(alignment: .top) {
                HStack {
                    RiderPhoto()
                    Text("R15 LINK").tracking(2).lineLimit(1).minimumScaleFactor(0.65)
                        .font(.system(.title2, design: .monospaced).weight(.black))

                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 12)
                    Button { activeTool = .live } label: {
                        Image(systemName: "speedometer").font(.title3.bold()).foregroundColor(accent)
                            .frame(width:44,height:44).background(.black.opacity(0.68), in:RoundedRectangle(cornerRadius:8))
                            .overlay(RoundedRectangle(cornerRadius:8).strokeBorder(outline))
                    }.accessibilityLabel("Live readings")
                    Button { showConfig = true } label: {
                        Image(systemName: "gearshape")
                            .font(.title3.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(outline))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Settings")
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
            }
    }

    private func dock(_ title:String,_ icon:String) -> some View {
        VStack(spacing:4) { Image(systemName:icon).font(.title3); Text(title).font(.caption2.bold()) }
            .frame(maxWidth:.infinity,minHeight:44)
    }
    private func shortcut(_ title:String,_ icon:String,_ tool:Tool) -> some View {
        Button { activeTool = tool } label: {
            VStack {
                Image(systemName:icon).font(.title2).frame(width:52,height:46).background(canvas,in:RoundedRectangle(cornerRadius:12))
                Text(title).font(.caption.bold())
            }.frame(maxWidth:.infinity)
        }
    }
    private func card<V: View>(_ title:String,_ icon:String,_ tool:Tool?,@ViewBuilder content: () -> V) -> some View {
        VStack(alignment:.leading,spacing:12) {
            Button { if let tool = tool { activeTool = tool } else { showConfig = true } } label: {
                HStack {
                    Label(title,systemImage:icon).font(.system(.headline,design:.monospaced).bold()).foregroundColor(accent)
                    Spacer()
                    Image(systemName:"chevron.right").font(.caption.bold()).foregroundColor(detail)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Divider()
            content()
        }.padding(16).panelSurface(panel,outline:outline)
    }
    private var days: String {
        guard since > 0 else { return "—" }
        let calendar = Calendar.current
        let start = calendar.startOfDay(for:Date(timeIntervalSince1970:since))
        return String(max(1,(calendar.dateComponents([.day],from:start,to:calendar.startOfDay(for:Date())).day ?? 0)+1))
    }
    private var connection: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack(spacing:14) {
                ZStack {
                    Circle().fill(canvas)
                    Circle().stroke(accent.opacity(0.2),lineWidth:5).padding(5)
                    Text("R15").font(.title2.bold()).italic().foregroundColor(accent)
                }.frame(width:68,height:68)
                VStack(alignment:.leading,spacing:5) {
                    Label(ble.connected ? "CONNECTED" : ble.connecting ? "CONNECTING" : "DISCONNECTED",systemImage:"circle.fill")
                        .font(.caption.bold()).foregroundColor(ble.connected ? Color(red:0.5,green:0.9,blue:0.77) : ble.connecting ? accent : .red)
                    Text(ble.status).font(.subheadline.bold()).fixedSize(horizontal:false,vertical:true)
                    if !ble.connected, let seen = ble.lastSeen { Text("Last linked \(seen.formatted(date:.abbreviated,time:.shortened))").font(.caption).foregroundColor(detail) }
                }
            }
            Divider()
            HStack {
                stat("Days linked",days)
                Divider().frame(height:44)
                stat("Odometer",number(odo,unit:"km"))
            }
            if ble.pairingBlocked && !ble.connected {
                VStack(alignment:.leading,spacing:8) {
                    Text("The bike is here, but the saved iPhone pairing is not letting the app in").font(.subheadline.bold()).foregroundColor(accent)
                    Text("1. Open Bluetooth settings and tap the (i) beside YCCU.\n2. If Share System Notifications is on, turn it off and return here. Wait 15 seconds.\n3. Still stuck? Tap Forget This Device and return. The app connects on its own. Tap Pair when asked.")
                        .font(.footnote).fixedSize(horizontal:false,vertical:true)
                    Button("Open Settings") {
                        guard let bluetooth = URL(string:"App-prefs:Bluetooth") else { return }
                        UIApplication.shared.open(bluetooth) { opened in
                            if !opened, let app = URL(string:UIApplication.openSettingsURLString) { UIApplication.shared.open(app) }
                        }
                    }.buttonStyle(.bordered)
                }
            }
            if ble.needsSetup && !ble.connected {
                Button { showConfig = true } label: { Label("Add bike ID and passkey",systemImage:"key.fill").font(.headline).frame(maxWidth:.infinity,minHeight:38) }.buttonStyle(.bordered)
            }
            if !ble.connected {
                Button { ble.retrySavedLink() } label: { Label(ble.hasSavedBike ? "Retry saved bike" : "Connect & Authenticate",systemImage:"bolt.fill").font(.headline).foregroundColor(.black).frame(maxWidth:.infinity,minHeight:38) }.buttonStyle(.borderedProminent)
                if !ble.pairingBlocked, ble.status.localizedCaseInsensitiveContains("pairing") || ble.status.localizedCaseInsensitiveContains("encryption") {
                    Text("Accept the iPhone pairing prompt while parked. If the saved pairing is rejected repeatedly, check the bike in Bluetooth Settings.").font(.footnote)
                }
            }
            DisclosureGroup("Connection options", isExpanded:$expanded) {
                VStack(alignment:.leading,spacing:12) {
                    Toggle("Auto-reconnect",isOn:$ble.autoReconnect)
                    if !ble.connected { Button("Rescan without forgetting pairing") { ble.stop(); ble.start() } }
                    Button("Stop connection",role:.destructive) { ble.stop() }
                }.padding(.top,12)
            }.font(.subheadline.weight(.semibold))
        }.padding(16).panelSurface(panel,outline:outline)
    }
    private func stat(_ label:String,_ value:String) -> some View {
        VStack(spacing:4) {
            Text(label.uppercased()).font(.system(.caption,design:.monospaced).weight(.semibold)).tracking(0.6).foregroundColor(detail)
            Text(value).font(.system(.title3,design:.monospaced).bold()).monospacedDigit().minimumScaleFactor(0.65).lineLimit(1)
        }.frame(maxWidth:.infinity)
    }
    private var liveGrid: some View {
        LazyVGrid(columns:[GridItem(.adaptive(minimum:118))],spacing:14) {
            stat("Speed",ble.telemetry.speed.map { "\($0) km/h" } ?? "—")
            stat("Engine",ble.telemetry.rpm.map { "\($0) rpm" } ?? "—")
            stat("Gear",ble.telemetry.gear.map { $0 == 0 ? "N" : "\($0)" } ?? "—")
            stat("Coolant",ble.telemetry.coolant.map { "\($0) °C" } ?? "—")
            stat("Throttle",number(ble.telemetry.throttle,unit:"%"))
            stat("Battery",number(ble.telemetry.battery,unit:"V"))
        }
    }
    private var parkingCard: some View {
        card("Parking location","parkingsign.circle.fill",.navigation) {
            if let pin = parking.pin {
                Text(pin.savedAt.formatted(date:.abbreviated,time:.shortened)).font(.subheadline.bold())
                Map(coordinateRegion:.constant(MKCoordinateRegion(center:pin.coordinate,latitudinalMeters:600,longitudinalMeters:600)),interactionModes:[],annotationItems:[pin]) { item in
                    MapMarker(coordinate:item.coordinate,tint:accent)
                }.frame(height:130).clipShape(RoundedRectangle(cornerRadius:12)).id(pin.savedAt)
            }
            Button("Save my parking spot") { parking.save() }
            if !parking.message.isEmpty { Text(parking.message).font(.caption) }
        }
    }
    private var ridesCard: some View {
        let rides = ble.rideHistory.filter { Calendar.current.isDate($0.started,equalTo:Date(),toGranularity:.month) }
        return card("Riding log","flag.fill",.history) {
            if let ride = ble.rideHistory.first {
                Text(ride.started.formatted(date:.abbreviated,time:.shortened)).font(.headline)
                HStack { stat("Latest ride",number(ride.distance,unit:"km")); stat("Time","\(Int(ride.duration/60)) min") }
                Text("This month · \(rides.count) sessions · \(number(rides.compactMap { $0.distance }.reduce(0,+),unit:"km"))").font(.caption)
            } else { Text("Your first completed ride will appear here.").font(.subheadline) }
        }
    }
    private var fuelCard: some View {
        let fills = (try? JSONDecoder().decode([FuelFill].self,from:fuelData)) ?? []
        let month = fills.filter { Calendar.current.isDate($0.date,equalTo:Date(),toGranularity:.month) }
        let fuel = fills.dropLast().reduce(0.0) { $0 + $1.litres }
        let economy = fuel > 0 ? ((fills.first?.odometer ?? 0) - (fills.last?.odometer ?? 0))/fuel : nil
        return card("Fuel consumption","fuelpump.fill",.fuel) {
            HStack { stat("Added this month",number(month.isEmpty ? nil : month.reduce(0.0) { $0 + $1.litres },unit:"L")); stat("All full fills",number(economy,unit:"km/L")) }
            Text("Calculated from your full-tank entries.").font(.caption).foregroundColor(detail)
        }
    }
    private var oilCard: some View {
        card("Engine oil","drop.fill",nil) {
            if let target = Double(oil), target > 0, target.isFinite {
                Text("Your reminder · \(number(target,unit:"km"))")
                if let km = odo { Text(km >= target ? "Reminder reached" : number(target-km,unit:"km") + " remaining").font(.headline) }
            } else { Button("Set an odometer reminder") { showConfig = true } }
        }
    }
    private func number(_ value: Double?,unit:String) -> String {
        value.map { $0.formatted(.number.precision(.fractionLength(1))) + " " + unit } ?? "—"
    }
    @ViewBuilder private func toolView(_ tool: Tool) -> some View {
        switch tool {
        case .phone: PhoneToolsView()
        case .navigation: NavigationToolsView()
        case .stations: NavigationToolsView(destination:"Petrol station")
        case .history: RideHistoryView()
        case .fuel: FuelLogView()
        case .logs: SessionList()
        case .live:
            Form {
                Section("Bike telemetry") { liveGrid }
                Section("Connection") { Text(ble.status); Text("\(ble.rxCount) packets · \(ble.lastOpcode)") }
                Section("Audio") { Text(ble.bikeVolumeSignal); Text(ble.lastVolumeDrop) }
                NavigationLink("Session logs") { SessionList() }
            }.navigationTitle("Live readings")
        }
    }
    private func sectionTitle(_ text:String) -> some View { Text(text).font(.headline) }
    private var settings: some View {
        NavigationView {
            Form {
                Section("Customize home") {
                    Toggle("Parking",isOn:$showParking)
                    Toggle("Riding log",isOn:$showRides)
                    Toggle("Fuel consumption",isOn:$showFuel)
                    Toggle("Oil reminder",isOn:$showOil)
                }
                Section("Engine oil · manual reminder") {
                    TextField("Next change at (km)",text:$oil).keyboardType(.numberPad)
                }
                Section("Connection") {
                    Toggle("Auto-reconnect",isOn:$ble.autoReconnect)
                }
                Section("Your bike") {
                    TextField("Bike ID (14 characters)",text:$bikeID).textInputAutocapitalization(.characters).autocorrectionDisabled()
                    SecureField("Six-digit passkey",text:$bikeKey).keyboardType(.numberPad)
                    Button("Save bike details") { bikeNote = ble.saveCredentials(id:bikeID,key:bikeKey) }
                        .disabled(bikeID.isEmpty || bikeKey.isEmpty)
                    if !bikeNote.isEmpty { Text(bikeNote).font(.footnote) }
                    Text("Stored only on this iPhone. The passkey is needed to register this phone with the bike, not for each reconnect.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Diagnostics") {
                    NavigationLink("Session logs") { SessionList().environmentObject(ble) }
                    Button("Copy recent events") { UIPasteboard.general.string = ble.diagnosticLog }
                    DisclosureGroup("Advanced tools") {
                        TextField("Raw hex",text:$raw).autocorrectionDisabled()
                        Button("Send Hex") { ble.sendRaw(raw) }.disabled(!ble.connected || ble.telemetry.speed != 0)
                        Text("Works only while the bike is stationary.").font(.footnote).foregroundStyle(.secondary)
                    }
                    Text("R15 Link \(version)").font(.caption)
                }
            }.navigationTitle("Settings").toolbar { Button("Done") { showConfig = false } }
        }.navigationViewStyle(.stack).preferredColorScheme(.dark).tint(accent)
            .onAppear { bikeID = ble.ccuId; bikeKey = ble.passKey; bikeNote = "" }
    }
    private var devicesList: some View {
        DisclosureGroup {
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(ble.found.sorted { $0.rssi > $1.rssi }) { device in
                        Button { ble.connectTo(device.peripheral) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: device.name.uppercased().contains("YCCU") ? "bolt.fill" : "antenna.radiowaves.left.and.right")
                                    .foregroundStyle(accent)
                                Text(device.name)
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                Text("\(device.rssi) dBm")
                                    .foregroundStyle(detail)
                            }
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 38)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 8)
            }
            .frame(height: CGFloat(min(ble.found.count, 3)) * 44)
        } label: {
            sectionTitle("Nearby devices")
        }
        .padding(14)
        .panelSurface(panel, outline: outline)
    }

}

private extension View {
    func panelSurface(_ color: Color, outline: Color, radius: CGFloat = 13) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        return background(color, in: shape).overlay(shape.strokeBorder(outline)).shadow(color:.black.opacity(0.065),radius:6,y:3)
    }
}

private struct RiderPhoto: View {
    @AppStorage("ride.profilePhoto") private var data = Data()
    @State private var picking = false
    @State private var failed = false

    var body: some View {
        Menu {
            Button { picking = true } label: {
                Label(data.isEmpty ? "Add photo" : "Change photo", systemImage: "photo")
            }
            if !data.isEmpty {
                Button(role: .destructive) { data = Data() } label: {
                    Label("Remove photo", systemImage: "trash")
                }
            }
        } label: {
            Group {
                if let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "person.crop.circle.badge.plus").font(.title2)
                        .foregroundColor(.batGold)
                }
            }
            .frame(width: 44, height: 44).background(Color.black).clipShape(Circle())
            .overlay(Circle().strokeBorder(Color.batGold, lineWidth: 1.5))
        }
        .accessibilityLabel("Rider photo")
        .sheet(isPresented: $picking) {
            RiderPicker { result in
                picking = false
                switch result {
                case .success(let bytes): if let bytes = bytes { data = bytes }
                case .failure: failed = true
                }
            }
        }
        .alert("Unable to load photo", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: { Text("Try another photo or download it to your iPhone first.") }
    }
}

private struct RiderPicker: UIViewControllerRepresentable {
    let finish: (Result<Data?, Error>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let finish: (Result<Data?, Error>) -> Void
        init(_ finish: @escaping (Result<Data?, Error>) -> Void) { self.finish = finish }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard let provider = results.first?.itemProvider else { finish(.success(nil)); return }
            provider.loadObject(ofClass: UIImage.self) { object, error in
                DispatchQueue.main.async {
                    guard let image = object as? UIImage, image.size.width > 0, image.size.height > 0 else {
                        self.finish(.failure(error ?? CocoaError(.fileReadCorruptFile)))
                        return
                    }
                    let side: CGFloat = 384
                    let factor = side / min(image.size.width, image.size.height)
                    let width = image.size.width * factor, height = image.size.height * factor
                    let format = UIGraphicsImageRendererFormat()
                    format.scale = 1
                    format.opaque = true
                    let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
                    let bytes = renderer.jpegData(withCompressionQuality: 0.85) { _ in
                        image.draw(in: CGRect(x: (side-width)/2, y: (side-height)/2, width: width, height: height))
                    }
                    self.finish(.success(bytes))
                }
            }
        }
    }
}
