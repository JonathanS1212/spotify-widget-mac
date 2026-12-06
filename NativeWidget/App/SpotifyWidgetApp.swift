import SwiftUI
import WidgetKit
import ServiceManagement
import CoreAudio
import Network
import CryptoKit

@main
struct SpotifyWidgetApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @StateObject private var monitor = SpotifyMonitor.shared
    @AppStorage("showTitleInMenuBar") private var showTitle = true

    var body: some Scene {
        MenuBarExtra {
            MenuBarPlayer(monitor: monitor)
        } label: {
            let s = monitor.state
            Image(systemName: s.isPlaying ? "music.note" : "pause.circle")
            if showTitle && s.running && !s.title.isEmpty {
                Text(Self.truncate("\(s.title) · \(s.artist)", 34))
            }
        }
        .menuBarExtraStyle(.window)
    }

    static func truncate(_ text: String, _ max: Int) -> String {
        text.count > max ? String(text.prefix(max - 1)) + "…" : text
    }
}

/// The menu bar icon can end up hidden (behind the notch, or when the menu bar is full), so opening the app
/// again from Finder or Launchpad shows the same player in a regular window. It also shows once on first launch.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !UserDefaults.standard.bool(forKey: "didShowWelcome") {
            UserDefaults.standard.set(true, forKey: "didShowWelcome")
            showWindow()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return false
    }

    func showWindow() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: MenuBarPlayer(monitor: .shared)))
            w.title = "Spotify Widget"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

private let spotifyGreen = Color(red: 0.12, green: 0.84, blue: 0.38)

private func formatTime(_ s: Double) -> String {
    let t = max(0, Int(s))
    return String(format: "%d:%02d", t / 60, t % 60)
}

struct MenuBarPlayer: View {
    @ObservedObject var monitor: SpotifyMonitor
    @AppStorage("showTitleInMenuBar") private var showTitle = true

    var body: some View {
        let s = monitor.state
        VStack(alignment: .leading, spacing: 12) {
            if s.running && !s.title.isEmpty {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.quaternary)
                        if let art = monitor.artwork {
                            Image(nsImage: art).resizable().scaledToFill()
                        } else {
                            Image(systemName: "music.note").font(.title2).foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                    VStack(alignment: .leading, spacing: 3) {
                        Text(s.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                        Text(s.artist).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }

                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    let pos = s.position(at: ctx.date)
                    VStack(spacing: 3) {
                        ProgressView(value: min(pos, max(s.duration, 1)), total: max(s.duration, 1))
                            .progressViewStyle(.linear).tint(spotifyGreen)
                        HStack {
                            Text(formatTime(pos))
                            Spacer()
                            Text(formatTime(s.duration))
                        }
                        .font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 28) {
                    Spacer()
                    control("backward.fill", 16) { monitor.handle("previous") }
                    control(s.isPlaying ? "pause.circle.fill" : "play.circle.fill", 34) { monitor.handle("playpause") }
                    control("forward.fill", 16) { monitor.handle("next") }
                    Spacer()
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "music.note").font(.system(size: 28)).foregroundStyle(spotifyGreen)
                    Text(s.running ? "Nothing playing" : "Spotify is closed").font(.headline)
                    Button("Open Spotify") { monitor.handle("open") }
                }
                .frame(maxWidth: .infinity).padding(.vertical, 8)
            }

            Divider()
            ConnectPicker()
            OutputDevicePicker()
            Toggle("Show song in menu bar", isOn: $showTitle)
            Toggle("Album art as wallpaper", isOn: Binding(get: { monitor.albumWallpaper }, set: { monitor.setAlbumWallpaper($0) }))
            Toggle("Open at login", isOn: Binding(get: { monitor.openAtLogin }, set: { monitor.setOpenAtLogin($0) }))
            HStack {
                Button("Open Spotify") { monitor.handle("open") }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .toggleStyle(.checkbox)
        .font(.system(size: 12))
        .padding(14)
        .frame(width: 290)
    }

    func control(_ symbol: String, _ size: CGFloat, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size)).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

final class SpotifyMonitor: ObservableObject {
    static let shared = SpotifyMonitor()

    @Published private(set) var state = PlayerState()
    @Published private(set) var artwork: NSImage?
    @Published private(set) var openAtLogin = SMAppService.mainApp.status == .enabled
    @Published private(set) var albumWallpaper = UserDefaults.standard.bool(forKey: "albumWallpaper")
    private var timer: Timer?
    private let sep = "|~|"

    private init() {
        state = PlayerState.load()
        if state.artworkSource != nil { artwork = NSImage(contentsOf: Shared.artworkURL) }
        if !UserDefaults.standard.bool(forKey: "didSetupLogin") {
            UserDefaults.standard.set(true, forKey: "didSetupLogin")
            setOpenAtLogin(true)
        }
        // Spotify announces every track and play/pause change, so we don't have to wait for the next poll.
        DistributedNotificationCenter.default().addObserver(forName: .init("com.spotify.client.PlaybackStateChanged"),
                                                            object: nil, queue: .main) { [weak self] _ in
            self?.poll()
            // Spotify can post this a moment before AppleScript reports the new track.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.poll() }
        }
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            DispatchQueue.main.async { SpotifyMonitor.shared.checkCommandFile() }
        }, Shared.commandNotification as CFString, nil, .deliverImmediately)
        DispatchQueue.main.async { self.poll(force: true) }
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.checkCommandFile()
            self?.poll()
        }
    }

    func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Open at Login failed: \(error)")
        }
        openAtLogin = SMAppService.mainApp.status == .enabled
    }

    func setAlbumWallpaper(_ on: Bool) {
        albumWallpaper = on
        UserDefaults.standard.set(on, forKey: "albumWallpaper")
        if on { poll(force: true) } else { AlbumWallpaper.shared.hide() }
    }

    // MARK: Commands

    func checkCommandFile() {
        guard let cmd = try? String(contentsOf: Shared.commandURL, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: Shared.commandURL)
        handle(cmd.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func handle(_ cmd: String) {
        switch cmd {
        case "playpause": run("tell application \"Spotify\" to playpause")
        case "next": run("tell application \"Spotify\" to next track")
        case "previous": run("tell application \"Spotify\" to previous track")
        case "open":
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.spotify.client") {
                NSWorkspace.shared.openApplication(at: url, configuration: .init())
            }
        default: return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.poll(force: true) }
    }

    @discardableResult
    private func run(_ source: String) -> String? {
        var err: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&err)
        if let err { NSLog("AppleScript error: \(err)") }
        return err == nil ? result?.stringValue : nil
    }

    // MARK: Polling

    private func poll(force: Bool = false) {
        let script = """
        if application "Spotify" is running then
            tell application "Spotify"
                try
                    set t to current track
                    return (player state as string) & "\(sep)" & (name of t) & "\(sep)" & (artist of t) & "\(sep)" & (artwork url of t) & "\(sep)" & (duration of t as string) & "\(sep)" & (player position as string)
                on error
                    return "idle"
                end try
            end tell
        else
            return "notrunning"
        end if
        """
        guard let out = run(script) else { return }

        var new = PlayerState()
        new.artworkSource = state.artworkSource
        var artURL: String?
        if out != "notrunning" {
            new.running = true
            let p = out.components(separatedBy: sep)
            if out != "idle", p.count == 6 {
                new.isPlaying = p[0] == "playing"
                new.title = p[1]
                new.artist = p[2]
                artURL = p[3]
                new.duration = (Double(p[4].replacingOccurrences(of: ",", with: ".")) ?? 0) / 1000
                new.position = Double(p[5].replacingOccurrences(of: ",", with: ".")) ?? 0
            }
        }

        // Only push to the widget when something meaningful changed (track, play state, or a seek);
        // the widget animates the progress bar on its own in between.
        let drift = abs(state.position(at: Date()) - new.position)
        let changed = new.running != state.running || new.isPlaying != state.isPlaying
            || new.title != state.title || new.artist != state.artist || drift > 3
        let newArt = artURL.flatMap { $0.isEmpty || $0 == state.artworkSource ? nil : $0 }
        if force || changed {
            state = new
            state.save()
            // On a new track, reload once the cover is in so the widget doesn't show the new title with the
            // old art (WidgetKit throttles reloads, so a second one can lag). Fall back if the download stalls.
            if newArt == nil { WidgetCenter.shared.reloadAllTimelines() } else { scheduleFallbackReload() }
        }
        if let newArt { downloadArtwork(newArt) }
        if albumWallpaper { AlbumWallpaper.shared.show(new.title.isEmpty ? nil : artURL) }
    }

    private var downloading: String?
    private var fallbackReload: DispatchWorkItem?

    private func scheduleFallbackReload() {
        fallbackReload?.cancel()
        let work = DispatchWorkItem { WidgetCenter.shared.reloadAllTimelines() }
        fallbackReload = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    private func downloadArtwork(_ urlString: String) {
        guard downloading != urlString, let url = URL(string: urlString) else { return }
        downloading = urlString
        URLSession.shared.dataTask(with: url) { data, _, _ in
            let jpeg = data.flatMap(NSImage.init(data:)).flatMap { Self.jpeg($0, side: 300) }
            DispatchQueue.main.async {
                self.downloading = nil
                self.fallbackReload?.cancel()
                guard let jpeg, (try? jpeg.write(to: Shared.artworkURL, options: .atomic)) != nil else {
                    return WidgetCenter.shared.reloadAllTimelines()
                }
                self.state.artworkSource = urlString
                self.state.save()
                self.artwork = NSImage(data: jpeg)
                WidgetCenter.shared.reloadAllTimelines()
            }
        }.resume()
    }

    private static func jpeg(_ image: NSImage, side: Int) -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }
}

// MARK: Audio output device

struct AudioOutput: Identifiable, Hashable {
    let id: AudioDeviceID
    let name: String
}

/// Lists the Mac's audio outputs and switches the system default, which is where Spotify plays.
final class AudioDevices: ObservableObject {
    static let shared = AudioDevices()

    @Published private(set) var outputs: [AudioOutput] = []
    @Published private(set) var current: AudioDeviceID = 0

    private init() {
        refresh()
        // Devices come and go (AirPods, USB, HDMI) and the default can change from System Settings too.
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main) { [weak self] _, _ in
                self?.refresh()
            }
        }
    }

    func refresh() {
        outputs = Self.allDevices().compactMap { id in
            guard Self.hasOutput(id), let name = Self.name(id) else { return nil }
            return AudioOutput(id: id, name: name)
        }
        current = Self.defaultOutput()
    }

    func select(_ id: AudioDeviceID) {
        var device = id
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                                UInt32(MemoryLayout<AudioDeviceID>.size), &device)
        if status != noErr { NSLog("Switching output failed: \(status)") }
        refresh()
    }

    private static func allDevices() -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func hasOutput(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                              mScope: kAudioObjectPropertyScopeOutput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr && size > 0
    }

    private static func name(_ id: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name) == noErr else { return nil }
        return name?.takeRetainedValue() as String?
    }

    private static func defaultOutput() -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return id
    }
}

struct OutputDevicePicker: View {
    @ObservedObject private var devices = AudioDevices.shared

    var body: some View {
        HStack {
            Image(systemName: "speaker.wave.2.fill").foregroundStyle(.secondary)
            Picker("Output", selection: Binding(get: { devices.current }, set: { devices.select($0) })) {
                ForEach(devices.outputs) { Text($0.name).tag($0.id) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
        }
    }
}

// MARK: Spotify Connect (Web API, PKCE login)

struct ConnectDevice: Identifiable, Hashable {
    let id: String
    let name: String
    let type: String
    let isActive: Bool
}

enum Keychain {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.sztjonathan.spotifywidget",
         kSecAttrAccount as String: account]
    }
    static func get(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func set(_ value: String?, _ account: String) {
        SecItemDelete(query(account) as CFDictionary)
        guard let value else { return }
        var q = query(account)
        q[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }
}

/// Moves Spotify playback between Spotify Connect devices (this Mac, phone, speakers). Needs Spotify Premium and a
/// Client ID from developer.spotify.com with `http://127.0.0.1:43821/callback` added as a Redirect URI.
final class SpotifyConnect: NSObject, ObservableObject {
    static let shared = SpotifyConnect()
    static let port: UInt16 = 43821
    static let redirect = "http://127.0.0.1:43821/callback"

    @Published private(set) var devices: [ConnectDevice] = []
    @Published private(set) var signedIn = Keychain.get("refresh") != nil
    @Published private(set) var message: String?
    @Published var clientID = UserDefaults.standard.string(forKey: "spotifyClientID") ?? ""

    private var accessToken: String?
    private var expiry = Date.distantPast
    private var listener: NWListener?

    func saveClientID(_ id: String) {
        clientID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(clientID, forKey: "spotifyClientID")
    }

    /// Opens Spotify's login in the default browser and catches the reply on a local port. (An in-app login sheet
    /// gets dismissed along with the menu bar popup as soon as you click into it.)
    func signIn() {
        guard !clientID.isEmpty else { message = "Enter your Client ID first."; return }
        var bytes = [UInt8](repeating: 0, count: 64)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let verifier = Self.base64url(Data(bytes))
        let challenge = Self.base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = UUID().uuidString

        var c = URLComponents(string: "https://accounts.spotify.com/authorize")!
        c.queryItems = [
            .init(name: "client_id", value: clientID),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: Self.redirect),
            .init(name: "scope", value: "user-read-playback-state user-modify-playback-state"),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "code_challenge", value: challenge),
            .init(name: "state", value: state),
            .init(name: "show_dialog", value: "true"),
        ]
        listener?.cancel()
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.port)!)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else {
            message = "Couldn't open port \(Self.port) for the login reply."
            return
        }
        l.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .main)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                guard let self, let req = data.flatMap({ String(data: $0, encoding: .utf8) }),
                      let path = req.split(separator: " ").dropFirst().first,
                      let items = URLComponents(string: "http://127.0.0.1" + path)?.queryItems,
                      path.hasPrefix("/callback") else { conn.cancel(); return }
                let value = { (k: String) in items.first(where: { $0.name == k })?.value }
                let ok = value("state") == state && value("code") != nil
                let text = ok ? "Signed in. You can close this tab and go back to Spotify Widget."
                              : "Spotify login failed: \(value("error") ?? "unexpected reply"). You can close this tab."
                let body = "<html><body style='font:16px -apple-system;padding:40px'>\(text)</body></html>"
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
                conn.send(content: resp.data(using: .utf8), completion: .contentProcessed { _ in conn.cancel() })
                self.listener?.cancel(); self.listener = nil
                if ok, let code = value("code") {
                    Task { await self.tokenRequest(["grant_type": "authorization_code", "code": code,
                                                    "redirect_uri": Self.redirect, "code_verifier": verifier]) }
                } else {
                    self.message = value("error") == "access_denied" ? "Login was denied." : "Login failed: \(value("error") ?? "unexpected reply")."
                }
            }
        }
        l.start(queue: .main)
        listener = l
        message = "Finish logging in in your browser."
        NSWorkspace.shared.open(c.url!)
    }

    func signOut() {
        Keychain.set(nil, "refresh")
        accessToken = nil
        devices = []
        signedIn = false
        message = nil
    }

    // MARK: API

    func refreshDevices() async {
        guard let (data, _) = await api("GET", "me/player/devices"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["devices"] as? [[String: Any]] else { return }
        let found = list.compactMap { d -> ConnectDevice? in
            guard let id = d["id"] as? String, let name = d["name"] as? String else { return nil }
            return ConnectDevice(id: id, name: name, type: d["type"] as? String ?? "",
                                 isActive: d["is_active"] as? Bool ?? false)
        }
        await MainActor.run { self.devices = found; self.message = found.isEmpty ? "No devices found. Open Spotify on one." : nil }
    }

    func transfer(to id: String, play: Bool) async {
        let body = try? JSONSerialization.data(withJSONObject: ["device_ids": [id], "play": play])
        if let (_, status) = await api("PUT", "me/player", body), status == 204 || status == 200 {
            // Spotify takes a moment to report the new active device.
            try? await Task.sleep(nanoseconds: 700_000_000)
            await refreshDevices()
        }
    }

    private func api(_ method: String, _ path: String, _ body: Data? = nil) async -> (Data, Int)? {
        guard let token = await validToken(), let url = URL(string: "https://api.spotify.com/v1/" + path) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body { req.httpBody = body; req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        guard let (data, resp) = try? await URLSession.shared.data(for: req), let http = resp as? HTTPURLResponse else {
            await MainActor.run { self.message = "Couldn't reach Spotify." }
            return nil
        }
        if http.statusCode == 403 {
            await MainActor.run { self.message = "Spotify refused: Connect control needs a Premium account." }
        } else if http.statusCode == 401 {
            accessToken = nil
        } else if http.statusCode >= 400, http.statusCode != 404 {
            await MainActor.run { self.message = "Spotify error \(http.statusCode)." }
        }
        return (data, http.statusCode)
    }

    private func validToken() async -> String? {
        if let t = accessToken, expiry > Date().addingTimeInterval(30) { return t }
        guard let refresh = Keychain.get("refresh") else { return nil }
        await tokenRequest(["grant_type": "refresh_token", "refresh_token": refresh])
        return accessToken
    }

    @discardableResult
    private func tokenRequest(_ params: [String: String]) async -> Bool {
        var req = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var all = params
        all["client_id"] = clientID
        req.httpBody = all.map { "\($0.key)=\(Self.formEncode($0.value))" }.joined(separator: "&").data(using: .utf8)
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = json["access_token"] as? String else {
            await MainActor.run { self.message = "Login failed. Check the Client ID and Redirect URI." }
            return false
        }
        accessToken = access
        expiry = Date().addingTimeInterval(json["expires_in"] as? Double ?? 3600)
        if let refresh = json["refresh_token"] as? String { Keychain.set(refresh, "refresh") }
        await MainActor.run { self.signedIn = true; self.message = nil }
        await refreshDevices()
        return true
    }

    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func formEncode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")) ?? s
    }
}

struct ConnectPicker: View {
    @ObservedObject private var connect = SpotifyConnect.shared
    @ObservedObject var monitor = SpotifyMonitor.shared
    @State private var idField = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !connect.signedIn {
                if connect.clientID.isEmpty {
                    HStack {
                        TextField("Spotify Client ID", text: $idField).textFieldStyle(.roundedBorder)
                        Button("Save") { connect.saveClientID(idField) }.disabled(idField.isEmpty)
                    }
                } else {
                    HStack {
                        Button("Connect to Spotify to pick a device") { connect.signIn() }
                        Spacer()
                        Button("Change ID") { connect.saveClientID(""); idField = "" }.buttonStyle(.link)
                    }
                }
                Text("Redirect URI in your Spotify app settings: \(SpotifyConnect.redirect)")
                    .font(.system(size: 10)).foregroundStyle(.secondary).textSelection(.enabled)
            } else {
                HStack {
                    Image(systemName: "hifispeaker.2.fill").foregroundStyle(.secondary)
                    Picker("Device", selection: Binding(
                        get: { connect.devices.first(where: \.isActive)?.id ?? "" },
                        set: { id in Task { await connect.transfer(to: id, play: monitor.state.isPlaying) } })) {
                        if !connect.devices.contains(where: \.isActive) { Text("No active device").tag("") }
                        ForEach(connect.devices) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden().pickerStyle(.menu)
                    Button { Task { await connect.refreshDevices() } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.plain)
                    Button("Sign out") { connect.signOut() }.buttonStyle(.link)
                }
            }
            if let m = connect.message { Text(m).font(.system(size: 11)).foregroundStyle(.secondary) }
        }
        .task { if connect.signedIn { await connect.refreshDevices() } }
    }
}
