import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var ble: BikeBLE
    @State private var raw = ""
    @State private var showConfig = false
    @State private var copiedLog = false
    @State private var activeTool: Tool?

    private enum Tool: String, Identifiable {
        case phone, navigation, history, fuel
        var id: String { rawValue }
    }

    private let accent = Color(red: 0.96, green: 0.79, blue: 0.32)
    private let canvas = Color(white: 0.035)
    private let panel = Color(white: 0.085)
    private let outline = Color.white.opacity(0.1)
    private let detail = Color.white.opacity(0.67)

    var body: some View {
        ZStack {
            canvas.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 0) {
                    header
                    VStack(alignment: .leading, spacing: 12) {
                        connectionPanel
                        telemetry
                        rideTools
                        if !ble.found.isEmpty { devicesList }
                        logView
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 20)
                }
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
        }
        .preferredColorScheme(.dark)
        .tint(accent)
        .sheet(isPresented: $showConfig) { settings }
        .sheet(item: $activeTool) { tool in
            NavigationView {
                toolView(tool)
                    .toolbar { Button("Done") { activeTool = nil } }
            }
            .navigationViewStyle(.stack)
            .preferredColorScheme(.dark)
            .tint(accent)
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
                    Text("R15 LINK")
                        .font(.system(.title2, design: .monospaced).weight(.black))
                        .tracking(2)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 12)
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

    private var connectionPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                sectionTitle("Connection")
                Spacer()
                Text("v" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(detail)
            }
            Label {
                Text(ble.status).font(.headline).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: ble.connected ? "checkmark.circle.fill" : "circle.dotted")
                    .foregroundStyle(ble.connected ? accent : detail)
            }
            Button { ble.start() } label: {
                Label("Connect & Authenticate", systemImage: "bolt.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .padding(.horizontal, 8)
                    .foregroundStyle(.black)
                    .background(accent, in: RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            HStack {
                Button("Send Auth") { ble.sendAuth() }
                    .buttonStyle(.bordered)
                Spacer()
                Button("Stop", role: .destructive) { ble.stop() }
                    .buttonStyle(.bordered)
            }
            Divider()
            if !ble.connected {
                Button("Rescan without forgetting pairing") { ble.stop(); ble.start() }
                    .font(.subheadline)
            }
            Toggle("Auto-reconnect", isOn: $ble.autoReconnect)
                .font(.subheadline.weight(.semibold))
        }
        .padding(16)
        .panelSurface(panel, outline: outline)
    }

    private var telemetry: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Live bike data")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140))], spacing: 8) {
                tile("Speed", ble.telemetry.speed.map { "\($0) km/h" } ?? "—")
                tile("Engine", ble.telemetry.rpm.map { "\($0) rpm" } ?? "—")
                tile("Odometer", number(ble.telemetry.odometer, unit: "km"))
                tile("Battery", number(ble.telemetry.battery, unit: "V"))
                tile("Gear", ble.telemetry.gear.map { $0 == 0 ? "N" : "\($0)" } ?? "—")
                tile("Coolant", ble.telemetry.coolant.map { "\($0) °C" } ?? "—")
                tile("Throttle", number(ble.telemetry.throttle, unit: "%"))
            }
            if !ble.connected {
                Text("Live readings appear after Yamaha authentication.")
                    .font(.caption).foregroundStyle(detail)
            }
        }
    }

    private func number(_ value: Double?, unit: String) -> String {
        value.map { $0.formatted(.number.precision(.fractionLength(1))) + " " + unit } ?? "—"
    }

    private var rideTools: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 145))], spacing: 8) {
            toolButton("Phone & media", icon: "headphones", tool: .phone)
            toolButton("Navigation", icon: "location", tool: .navigation)
            toolButton("Ride history", icon: "clock.arrow.circlepath", tool: .history)
            toolButton("Fuel log", icon: "fuelpump", tool: .fuel)
        }
    }

    private func toolButton(_ title: String, icon: String, tool: Tool) -> some View {
        Button { activeTool = tool } label: {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                .padding(.horizontal, 12)
                .panelSurface(panel, outline: outline)
        }
        .buttonStyle(.plain)
        .foregroundStyle(accent)
    }

    @ViewBuilder
    private func toolView(_ tool: Tool) -> some View {
        switch tool {
        case .phone: PhoneToolsView().environmentObject(ble)
        case .navigation: NavigationToolsView()
        case .history: RideHistoryView().environmentObject(ble)
        case .fuel: FuelLogView().environmentObject(ble)
        }
    }

    private func tile(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            sectionTitle(title)
            Text(value).font(.system(.title2, design: .monospaced).weight(.semibold))
                .foregroundStyle(.white)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .panelSurface(panel, outline: outline)
        .accessibilityElement(children: .combine)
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

    private var logView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                sectionTitle("Connection log")
                Spacer(minLength: 0)
                Button(copiedLog ? "Copied" : "Copy Log") {
                    UIPasteboard.general.string = ble.diagnosticLog
                    copiedLog = true
                }
                .disabled(ble.log.isEmpty)
                Button("Clear") { ble.clearLog() }
                    .disabled(ble.log.isEmpty)
                    .foregroundStyle(detail)
            }
            .font(.caption.weight(.semibold))
            Text("\(ble.rxCount) packets · Last opcode \(ble.lastOpcode)")
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(detail)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if ble.log.isEmpty {
                            Text("Connection events will appear here.").foregroundStyle(detail)
                        }
                        ForEach(ble.log) { line in
                            Text(line.text)
                                .foregroundStyle(logColor(line.kind))
                                .id(line.id)
                        }
                    }
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                }
                .frame(height: 168)
                .panelSurface(canvas, outline: outline, radius: 8)
                .onChange(of: ble.log.last?.id) { id in
                    copiedLog = false
                    if let id = id { proxy.scrollTo(id, anchor: .bottom) }
                }
            }
            HStack {
                TextField("Raw hex", text: $raw)
                    .font(.system(.caption, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                Button("Send Hex") { ble.sendRaw(raw) }
                    .buttonStyle(.bordered)
            }
        }
        .padding(14)
        .panelSurface(panel, outline: outline)
    }

    private var settings: some View {
        NavigationView {
            Form {
                Section("Yamaha credentials") {
                    TextField("Bike ID", text: $ble.ccuId)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    SecureField("Six-digit passkey", text: $ble.passKey)
                        .keyboardType(.numberPad)
                }
                .listRowBackground(panel)
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { showConfig = false } }
        }
        .navigationViewStyle(.stack)
        .preferredColorScheme(.dark)
        .tint(accent)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(.caption, design: .monospaced).weight(.semibold))
            .tracking(0.6)
            .textCase(.uppercase)
            .foregroundStyle(detail)
    }

    private func logColor(_ kind: String) -> Color {
        switch kind {
        case "tx": return accent
        case "rx": return Color(red: 0.5, green: 0.9, blue: 0.77)
        case "er": return Color(red: 1, green: 0.55, blue: 0.52)
        default: return detail
        }
    }
}

private extension View {
    func panelSurface(_ color: Color, outline: Color, radius: CGFloat = 13) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        return background(color, in: shape).overlay(shape.strokeBorder(outline))
    }
}
