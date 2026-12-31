import SwiftUI
import SpotifyiOS
import Security

final class SpotifyController: NSObject, ObservableObject, SPTSessionManagerDelegate, SPTAppRemoteDelegate, SPTAppRemotePlayerStateDelegate {
    static let callback = URL(string: "r15link://spotify-login-callback")!
    @Published var connected = false
    @Published var paused = true
    @Published var track = ""
    @Published var message = ""
    @Published private(set) var current: TFTTrack?
    private var connecting = false
    private var lastFailure = ""
    private var refreshTimer: Timer?
    var report: ((String) -> Void)?
    private var lastUpdate: Date = .distantPast
    private var remote: SPTAppRemote?
    @Published private(set) var linked = false
    private var manager: SPTSessionManager?
    private var busy = false
    private var visible = false
    private var connectLimit: Timer?
    private var loginLimit: Timer?
    private var retry: Timer?
    private var delay: TimeInterval = 3
    private var config: SPTConfiguration {
        SPTConfiguration(clientID: "81230acf653641bb8f94d9e98b86a435", redirectURL: Self.callback)
    }
    private let key: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.sanchit.r15link.spotify",
        kSecAttrAccount as String: "session"
    ]

    private func save(_ session: SPTSession) -> Bool {
        guard let data = try? NSKeyedArchiver.archivedData(withRootObject: session, requiringSecureCoding: true) else { return false }
        let attrs: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(key as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            return SecItemAdd(key.merging(attrs) { _, new in new } as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }

    private func restore() {
        guard manager == nil, UserDefaults.standard.bool(forKey: "spotifyLinked") else { return }
        var query = key
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data,
              let session = try? NSKeyedUnarchiver.unarchivedObject(ofClass: SPTSession.self, from: data) else {
            message = "Could not restore Spotify. Unlock your phone or connect again."
            return
        }
        manager = SPTSessionManager(configuration: config, delegate: self)
        manager?.session = session
        linked = true
    }

    func authorize() {
        retry?.invalidate()
        stopRemote()
        let configuration = config
        configuration.playURI = ""
        manager = SPTSessionManager(configuration: configuration, delegate: self)
        busy = true
        loginLimit?.invalidate()
        loginLimit = Timer.scheduledTimer(withTimeInterval: 90, repeats: false) { [weak self] _ in
            guard let self = self, self.busy else { return }
            self.manager = nil
            self.busy = false
            self.message = "Authorization timed out. Restoring the previous session."
            self.reconnect()
        }
        message = "Approve access in Spotify. If canceled, tap Connect again."
        manager?.initiateSession(with: .appRemoteControl, options: .clientOnly, campaign: nil)
    }

    func handle(_ url: URL) {
        guard busy, url.scheme == Self.callback.scheme, url.host == Self.callback.host else { return }
        _ = manager?.application(UIApplication.shared, open: url)
    }

    func sessionManager(manager: SPTSessionManager, didInitiate session: SPTSession) {
        guard manager === self.manager else { return }
        loginLimit?.invalidate()
        busy = false
        manager.session = session
        linked = true
        let stored = save(session)
        UserDefaults.standard.set(stored, forKey: "spotifyLinked")
        report?(stored ? "Spotify session saved" : "Spotify session unavailable after restart")
        reconnect()
    }

    func sessionManager(manager: SPTSessionManager, didRenew session: SPTSession) {
        sessionManager(manager: manager, didInitiate: session)
    }

    func sessionManager(manager: SPTSessionManager, didFailWith error: Error) {
        guard manager === self.manager else { return }
        loginLimit?.invalidate()
        busy = false
        report?("Spotify authorization error \((error as NSError).code)")
        message = "Spotify authorization unavailable. Check network or reconnect."
        if manager.session != nil { scheduleRetry() }
        else { self.manager = nil; restore(); scheduleRetry() }
    }

    func setVisible(_ active: Bool) {
        if active && !visible { delay = 3 }
        visible = active
        if active { reconnect() }
        else { retry?.invalidate(); stopRemote(keepTitle: true) }
    }

    func reconnect() {
        guard visible else { return }
        restore()
        guard !busy, !connecting, let session = manager?.session else { return }
        retry?.invalidate()
        if connected { refresh(); return }
        if session.expirationDate <= Date().addingTimeInterval(30) {
            busy = true
            message = "Renewing Spotify access..."
            loginLimit?.invalidate()
            loginLimit = Timer.scheduledTimer(withTimeInterval: 25, repeats: false) { [weak self] _ in
                guard let self = self, self.busy else { return }
                self.busy = false
                self.manager = nil
                self.restore()
                self.report?("Spotify renewal timed out")
                self.scheduleRetry()
            }
            manager?.renewSession()
            return
        }
        let client = SPTAppRemote(configuration: config, logLevel: .none)
        remote = client
        client.delegate = self
        client.connectionParameters.accessToken = session.accessToken
        connecting = true
        message = "Connecting to Spotify..."
        connectLimit?.invalidate()
        connectLimit = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self, weak client] _ in
            guard let self = self, let client = client, self.remote === client, self.connecting else { return }
            self.stopRemote()
            self.report?("Spotify connection timed out")
            self.scheduleRetry()
        }
        client.connect()
    }

    private func scheduleRetry() {
        guard visible, linked else { return }
        retry?.invalidate()
        retry = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.reconnect()
        }
        delay = min(delay * 2, 15)
    }

    private func stopRemote(keepTitle: Bool = false) {
        connectLimit?.invalidate()
        refreshTimer?.invalidate()
        connecting = false
        if !keepTitle { current = nil; paused = true }
        remote?.playerAPI?.delegate = nil
        remote?.delegate = nil
        remote?.disconnect()
        remote = nil
        connected = false
        if !keepTitle { track = "" }
    }

    func disconnect() {
        retry?.invalidate()
        manager = nil
        loginLimit?.invalidate()
        busy = false
        linked = false
        UserDefaults.standard.set(false, forKey: "spotifyLinked")
        SecItemDelete(key as CFDictionary)
        stopRemote()
        message = ""
    }

    func appRemoteDidEstablishConnection(_ appRemote: SPTAppRemote) {
        guard appRemote === remote, visible else { appRemote.disconnect(); return }
        connecting = false
        if connected { refresh(); return }
        connectLimit?.invalidate()
        delay = 3
        connected = true
        lastFailure = ""
        report?("Spotify remote connected")
        message = ""
        appRemote.playerAPI?.delegate = self
        appRemote.playerAPI?.subscribe(toPlayerState: { [weak self] _, error in
            if error != nil { self?.report?("Spotify event subscription failed. Using direct refresh.") }
        })
        refresh()
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 12, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    func refresh() {
        guard visible, connected, let session = remote, let api = session.playerAPI else { return }
        let requested = Date()
        api.getPlayerState { [weak self, weak session] result, error in
            guard let self = self, let session = session, self.remote === session,
                  self.visible, self.connected, self.lastUpdate <= requested else { return }
            if let state = result as? SPTAppRemotePlayerState {
                self.playerStateDidChange(state)
            } else {
                self.message = "Open Spotify and start a track on this iPhone, then tap Refresh."
                self.report?("Spotify player state unavailable")
            }
        }
    }

    func appRemote(_ appRemote: SPTAppRemote, didFailConnectionAttemptWithError error: Error?) {
        guard appRemote === remote else { return }
        self.appRemote(appRemote, didDisconnectWithError: error)
    }

    func appRemote(_ appRemote: SPTAppRemote, didDisconnectWithError error: Error?) {
        guard appRemote === remote else { return }
        stopRemote()
        let failure = error as NSError?
        let cause = failure?.userInfo[NSUnderlyingErrorKey] as? NSError
        let detail = "Spotify remote unavailable (\(failure?.code ?? 0)\(cause.map { ", cause \($0.domain) \($0.code)" } ?? "")). Retrying automatically."
        // The same failure every few seconds would bury the bike's events in the log.
        if detail != lastFailure { report?(detail) }
        lastFailure = detail
        message = "Waiting for Spotify playback on this iPhone. Retrying automatically."
        scheduleRetry()
    }

    func playerStateDidChange(_ state: SPTAppRemotePlayerState) {
        guard visible, connected else { return }
        lastUpdate = Date()
        message = ""
        paused = state.isPaused
        let next = TFTTrack(artist: state.track.artist.name, album: state.track.album.name, title: state.track.name)
        if current != next {
            current = next
            report?("Spotify track metadata received")
        }
        track = state.track.name + " · " + state.track.artist.name
    }

    func control(_ action: Int) {
        guard let api = remote?.playerAPI else { return }
        message = ""
        let result: SPTAppRemoteCallback = { [weak self] _, error in
            if error != nil { self?.message = "Spotify could not perform this action. Check playback in Spotify." }
        }
        if action < 0 { api.skip(toPrevious: result) }
        else if action > 0 { api.skip(toNext: result) }
        else if paused { api.resume(result) }
        else { api.pause(result) }
    }
}

struct SpotifySection: View {
    @EnvironmentObject private var spotify: SpotifyController
    @EnvironmentObject private var ble: BikeBLE
    @State private var term = ""
    @State private var confirmDisconnect = false
    private var query: String { term.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Section("Spotify") {
            if spotify.connected {
                Text(spotify.track.isEmpty ? "Waiting for playback…" : spotify.track)
                HStack {
                    Spacer()
                    control(-1, "backward.fill", "Previous")
                    Spacer()
                    control(0, spotify.paused ? "play.fill" : "pause.fill", spotify.paused ? "Play" : "Pause")
                    Spacer()
                    control(1, "forward.fill", "Next")
                    Spacer()
                }.buttonStyle(.borderless)
                Button("Refresh playback") { spotify.refresh() }
            } else {
                if spotify.linked {
                    Button("Retry saved connection") { spotify.reconnect() }
                    Button("Open Spotify to wake playback") {
                        if let url = URL(string: "spotify:") { UIApplication.shared.open(url) }
                    }
                    Button("Authorize again") { spotify.authorize() }
                } else { Button("Connect Spotify") { spotify.authorize() } }
                Text("Approve once for automatic reconnect. Manual connection may resume playback.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if spotify.linked {
                Text("Auto-connect on - Retries while R15 Link is active.").font(.caption)
                Button("Disconnect Spotify") { confirmDisconnect = true }
                    .confirmationDialog("Remove the saved Spotify connection?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                        Button("Disconnect Spotify", role: .destructive) { spotify.disconnect() }
                        Button("Cancel", role: .cancel) {}
                    }
            }
            Toggle("Send Spotify titles to TFT (beta)", isOn: $ble.syncTFT)
            if ble.syncTFT {
                Text("Sends title, album and artist while R15 Link is in the foreground. The bike may not display every field.")
                    .font(.footnote).foregroundStyle(.secondary)
                Text(ble.connected ? ble.mediaStatus : "Waiting for bike").font(.caption)
                Button("Resend current title") { ble.syncTrack(spotify.current, playing: !spotify.paused) }
                    .disabled(!ble.connected || spotify.current == nil)
            }
            if !spotify.message.isEmpty { Text(spotify.message).font(.footnote) }
            TextField("Song, artist or playlist", text: $term).submitLabel(.search).onSubmit(openSpotify)
            Button(query.isEmpty ? "Open Spotify" : "Search in Spotify", action: openSpotify)
        }
    }

    private func control(_ action: Int, _ icon: String, _ title: String) -> some View {
        Button { spotify.control(action) } label: {
            Image(systemName: icon).font(.title3).frame(width: 44, height: 44)
        }.accessibilityLabel(title)
    }

    private func openSpotify() {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        let app = query.isEmpty ? "spotify:" : "spotify:search:" + encoded
        guard let url = URL(string: app) else { return }
        UIApplication.shared.open(url) { opened in
            if !opened, let web = URL(string: "https://open.spotify.com/search/" + encoded) {
                UIApplication.shared.open(web)
            }
        }
    }
}
