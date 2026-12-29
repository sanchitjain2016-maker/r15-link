import SwiftUI
import SpotifyiOS

final class SpotifyController: NSObject, ObservableObject, SPTAppRemoteDelegate, SPTAppRemotePlayerStateDelegate {
    static let callback = URL(string: "r15link://spotify-login-callback")!
    @Published var connected = false
    @Published var paused = true
    @Published var track = ""
    @Published var message = ""
    @Published private(set) var current: TFTTrack?
    private var connecting = false
    private var refreshTimer: Timer?
    var report: ((String) -> Void)?
    private var lastUpdate: Date = .distantPast
    private var remote: SPTAppRemote?
    private var awaitingCallback = false
    private var visible = false

    func authorize(_ id: String) {
        disconnect()
        let config = SPTConfiguration(clientID: id, redirectURL: Self.callback)
        let session = SPTAppRemote(configuration: config, logLevel: .none)
        remote = session
        session.delegate = self
        awaitingCallback = true
        message = "Approve access in Spotify. If you canceled, tap Connect again."
        session.authorizeAndPlayURI("") { [weak self] success in
            guard self?.remote === session else { return }
            if !success {
                self?.awaitingCallback = false
                self?.message = "Install Spotify and sign in first."
            }
        }
    }

    func handle(_ url: URL) {
        guard awaitingCallback, url.scheme == Self.callback.scheme, url.host == Self.callback.host,
              let session = remote else { return }
        awaitingCallback = false
        guard let token = session.authorizationParameters(from: url)?[SPTAppRemoteAccessTokenKey],
              !token.isEmpty else {
            message = "Access was declined. Check the client ID and redirect URI."
            return
        }
        report?("Spotify authorization returned")
        session.connectionParameters.accessToken = token
        setVisible(visible)
    }

    func setVisible(_ active: Bool) {
        visible = active
        guard let session = remote else { return }
        if !active {
            refreshTimer?.invalidate()
            connecting = false
            current = nil
            session.disconnect()
            connected = false
        } else if session.isConnected {
            appRemoteDidEstablishConnection(session)
        } else if session.connectionParameters.accessToken != nil && !connecting {
            connecting = true
            message = "Connecting to Spotify…"
            session.connect()
        }
    }

    func disconnect() {
        awaitingCallback = false
        refreshTimer?.invalidate()
        connecting = false
        current = nil
        remote?.delegate = nil
        remote?.disconnect()
        remote = nil
        message = ""
        connected = false
        track = ""
    }

    func appRemoteDidEstablishConnection(_ appRemote: SPTAppRemote) {
        guard appRemote === remote, visible else { appRemote.disconnect(); return }
        connecting = false
        if connected { refresh(); return }
        connected = true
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
        connecting = false
        refreshTimer?.invalidate()
        current = nil
        report?("Spotify remote disconnected" + (error.map { " (\(($0 as NSError).code))" } ?? ""))
        connected = false
        message = "Open Spotify, start a song and reconnect."
    }

    func appRemote(_ appRemote: SPTAppRemote, didDisconnectWithError error: Error?) {
        guard appRemote === remote else { return }
        connecting = false
        refreshTimer?.invalidate()
        current = nil
        report?("Spotify remote disconnected" + (error.map { " (\(($0 as NSError).code))" } ?? ""))
        connected = false
        track = ""
        message = error == nil ? "" : "Spotify disconnected. Tap Connect to retry."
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
    private let clientID = "81230acf653641bb8f94d9e98b86a435"
    @State private var term = ""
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
                Button("Disconnect Spotify") { spotify.disconnect() }
            } else {
                Button("Connect Spotify") { spotify.authorize(clientID) }
                Text("Approve access in the Spotify app. Connecting may resume playback.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Toggle("Send Spotify titles to TFT (beta)", isOn: $ble.syncTFT)
            if ble.syncTFT {
                Text("Sends title, album and artist while R15 Link is in the foreground. The bike may not display every field.")
                    .font(.footnote).foregroundStyle(.secondary)
                Text(ble.connected ? ble.mediaStatus : "Waiting for bike").font(.caption)
                Button("Resend current title") { ble.syncTrack(spotify.current) }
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
