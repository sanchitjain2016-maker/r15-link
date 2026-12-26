import SwiftUI
import SpotifyiOS

final class SpotifyController: NSObject, ObservableObject, SPTAppRemoteDelegate, SPTAppRemotePlayerStateDelegate {
    static let callback = URL(string: "r15link://spotify-login-callback")!
    @Published var connected = false
    @Published var paused = true
    @Published var track = ""
    @Published var message = ""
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
        session.connectionParameters.accessToken = token
        setVisible(visible)
    }

    func setVisible(_ active: Bool) {
        visible = active
        guard let session = remote else { return }
        if !active {
            session.disconnect()
            connected = false
        } else if session.connectionParameters.accessToken != nil && !session.isConnected {
            message = "Connecting to Spotify…"
            session.connect()
        }
    }

    func disconnect() {
        awaitingCallback = false
        remote?.delegate = nil
        remote?.disconnect()
        remote = nil
        message = ""
        connected = false
        track = ""
    }

    func appRemoteDidEstablishConnection(_ appRemote: SPTAppRemote) {
        guard appRemote === remote, visible else { appRemote.disconnect(); return }
        connected = true
        message = ""
        appRemote.playerAPI?.delegate = self
        appRemote.playerAPI?.subscribe(toPlayerState: { [weak self] _, error in
            if error != nil { self?.message = "Unable to read playback. Reconnect Spotify." }
        })
    }

    func appRemote(_ appRemote: SPTAppRemote, didFailConnectionAttemptWithError error: Error?) {
        guard appRemote === remote else { return }
        connected = false
        message = "Open Spotify, start a song and reconnect."
    }

    func appRemote(_ appRemote: SPTAppRemote, didDisconnectWithError error: Error?) {
        guard appRemote === remote else { return }
        connected = false
        track = ""
        message = error == nil ? "" : "Spotify disconnected. Tap Connect to retry."
    }

    func playerStateDidChange(_ state: SPTAppRemotePlayerState) {
        paused = state.isPaused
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
    @Environment(\.scenePhase) private var phase
    @AppStorage("spotifyClientID") private var clientID = ""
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
                Button("Disconnect Spotify") { spotify.disconnect() }
            } else {
                Button("Connect Spotify") { spotify.authorize(clientID) }
                    .disabled(clientID.range(of: "^[a-fA-F0-9]{32}$", options: .regularExpression) == nil)
                DisclosureGroup("Set up playback controls") {
                    Link("Spotify Developer Dashboard", destination: URL(string: "https://developer.spotify.com/dashboard")!)
                    Text("Register an iOS app with this redirect URI. Tap to copy.").font(.footnote)
                    Button(SpotifyController.callback.absoluteString) {
                        UIPasteboard.general.string = SpotifyController.callback.absoluteString
                    }
                    Text("iOS bundle ID").font(.caption)
                    Text(Bundle.main.bundleIdentifier ?? "").textSelection(.enabled)
                    TextField("Client ID only", text: $clientID)
                        .textInputAutocapitalization(.never).disableAutocorrection(true)
                        .onChange(of: clientID) { _ in spotify.disconnect() }
                    Text("Never enter a client secret. Connecting can resume playback.").font(.footnote)
                }
            }
            if !spotify.message.isEmpty { Text(spotify.message).font(.footnote) }
            TextField("Song, artist or playlist", text: $term).submitLabel(.search).onSubmit(openSpotify)
            Button(query.isEmpty ? "Open Spotify" : "Search in Spotify", action: openSpotify)
        }
        .onAppear { spotify.setVisible(phase == .active) }
        .onChange(of: phase) { spotify.setVisible($0 == .active) }
        .onDisappear { spotify.setVisible(false) }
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
