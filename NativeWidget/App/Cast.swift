import Foundation
import Network
import CryptoKit
import AppKit

// Plays Spotify on Chromecast / Google Home devices that Spotify's Web API doesn't list yet.
//
// This is NOT an official Spotify feature. It does what Spotify's own apps do when you cast (same approach as the
// open-source spotcast project): start Spotify's receiver app on the device, then hand it a login token. That token
// can only be created with a login under the Spotify desktop app's identity, so the widget asks for that one-time
// second login. Spotify may change this at any time and break it.

// MARK: - Browser login with a local reply (shared by both Spotify logins)

enum LoopbackOAuth {
    private static var listeners: [UInt16: NWListener] = [:]

    /// Opens Spotify's login page in the default browser and waits for the reply on 127.0.0.1:`port`.
    /// Calls `done` on the main queue with the authorization code and PKCE verifier, or an error text.
    static func authorize(clientID: String, redirect: String, port: UInt16, scopes: String,
                          done: @escaping (Result<(code: String, verifier: String), LoginError>) -> Void) {
        var bytes = [UInt8](repeating: 0, count: 64)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let verifier = base64url(Data(bytes))
        let challenge = base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = UUID().uuidString

        var c = URLComponents(string: "https://accounts.spotify.com/authorize")!
        c.queryItems = [
            .init(name: "client_id", value: clientID),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: redirect),
            .init(name: "scope", value: scopes),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "code_challenge", value: challenge),
            .init(name: "state", value: state),
        ]
        listeners[port]?.cancel()
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else {
            done(.failure(LoginError("Couldn't open port \(port) for the login reply.")))
            return
        }
        l.newConnectionHandler = { conn in
            conn.start(queue: .main)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                guard let req = data.flatMap({ String(data: $0, encoding: .utf8) }),
                      let path = req.split(separator: " ").dropFirst().first,
                      let items = URLComponents(string: "http://127.0.0.1" + path)?.queryItems,
                      items.contains(where: { $0.name == "state" }) else { conn.cancel(); return }
                let value = { (k: String) in items.first(where: { $0.name == k })?.value }
                let ok = value("state") == state && value("code") != nil
                let text = ok ? "Signed in. You can close this tab and go back to Spotify Widget."
                              : "Spotify login failed: \(value("error") ?? "unexpected reply"). You can close this tab."
                let body = "<html><body style='font:16px -apple-system;padding:40px'>\(text)</body></html>"
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
                conn.send(content: resp.data(using: .utf8), completion: .contentProcessed { _ in conn.cancel() })
                listeners[port]?.cancel(); listeners[port] = nil
                if ok, let code = value("code") {
                    done(.success((code, verifier)))
                } else {
                    done(.failure(LoginError(value("error") == "access_denied" ? "Login was denied."
                                                                               : "Login failed: \(value("error") ?? "unexpected reply").")))
                }
            }
        }
        l.start(queue: .main)
        listeners[port] = l
        NSWorkspace.shared.open(c.url!)
    }

    /// POSTs to Spotify's token endpoint. Returns the JSON reply, or nil.
    static func token(_ params: [String: String]) async -> [String: Any]? {
        var req = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = params.map { "\($0.key)=\(formEncode($0.value))" }.joined(separator: "&").data(using: .utf8)
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["access_token"] is String else { return nil }
        return json
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func formEncode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")) ?? s
    }
}

struct LoginError: Error { let text: String; init(_ t: String) { text = t } }

// MARK: - Second login, as the Spotify desktop app

/// Token from a login under the Spotify desktop app's client ID. Only Spotify's own apps may hand a Chromecast a
/// login, so this is what the device-auth call needs. The desktop app's registered redirect is 127.0.0.1:8080/login.
final class SpotifyDesktopAuth {
    static let shared = SpotifyDesktopAuth()
    private let clientID = "65b708073fc0480ea92a077233ca87bd"
    private let redirect = "http://127.0.0.1:8080/login"
    private let scopes = ["streaming", "app-remote-control", "playlist-modify", "playlist-read", "user-modify",
                          "user-modify-private", "user-personalized", "user-read-birthdate", "user-read-play-history",
                          "user-read-playback-state", "user-read-email"].joined(separator: " ")
    private var accessToken: String?
    private var expiry = Date.distantPast

    var hasLogin: Bool { Keychain.get("desktop-refresh") != nil }
    func forget() { Keychain.set(nil, "desktop-refresh"); accessToken = nil }

    /// A valid token, logging in through the browser first if there's no saved login.
    func token() async throws -> String {
        if let t = accessToken, expiry > Date().addingTimeInterval(60) { return t }
        if let refresh = Keychain.get("desktop-refresh") {
            if let json = await LoopbackOAuth.token(["grant_type": "refresh_token", "refresh_token": refresh,
                                                     "client_id": clientID]) {
                return store(json)
            }
            forget()   // refresh refused: log in again below
        }
        let (code, verifier) = try await withCheckedThrowingContinuation { cont in
            DispatchQueue.main.async {
                LoopbackOAuth.authorize(clientID: self.clientID, redirect: self.redirect, port: 8080, scopes: self.scopes) {
                    cont.resume(with: $0.map { ($0.code, $0.verifier) })
                }
            }
        }
        guard let json = await LoopbackOAuth.token(["grant_type": "authorization_code", "code": code,
                                                    "redirect_uri": redirect, "code_verifier": verifier,
                                                    "client_id": clientID]) else {
            throw LoginError("Spotify refused the Chromecast login.")
        }
        return store(json)
    }

    private func store(_ json: [String: Any]) -> String {
        let t = json["access_token"] as! String
        accessToken = t
        expiry = Date().addingTimeInterval(json["expires_in"] as? Double ?? 3600)
        if let r = json["refresh_token"] as? String { Keychain.set(r, "desktop-refresh") }
        return t
    }
}

// MARK: - Finding Cast devices

struct CastDevice: Identifiable, Hashable {
    let id: String          // Bonjour service name, unique per device
    let name: String        // what you named it in Google Home ("Living Room speaker")
    let model: String
    let endpoint: NWEndpoint
    var isGroup: Bool { model == "Google Cast Group" }
    /// The device ID Spotify registers the cast device under: md5 of its name.
    var spotifyID: String { Insecure.MD5.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined() }
}

final class CastBrowser: ObservableObject {
    static let shared = CastBrowser()
    @Published private(set) var devices: [CastDevice] = []
    private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_googlecast._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap { r -> CastDevice? in
                guard case let .service(name, _, _, _) = r.endpoint else { return nil }
                var fn = name, md = ""
                if case let .bonjour(txt) = r.metadata {
                    fn = txt["fn"] ?? name
                    md = txt["md"] ?? ""
                }
                return CastDevice(id: name, name: fn, model: md, endpoint: r.endpoint)
            }
            DispatchQueue.main.async { self?.devices = found.sorted { $0.name < $1.name } }
        }
        b.start(queue: .main)
        browser = b
    }
}

// MARK: - Starting Spotify on a Cast device

/// Speaks the Cast protocol (TLS on port 8009, length-prefixed protobuf messages carrying JSON) just far enough to
/// launch Spotify's receiver app on the device and log it in.
final class CastLauncher {
    private static let spotifyApp = "CC32E753"
    private static let nsConnection = "urn:x-cast:com.google.cast.tp.connection"
    private static let nsHeartbeat = "urn:x-cast:com.google.cast.tp.heartbeat"
    private static let nsReceiver = "urn:x-cast:com.google.cast.receiver"
    private static let nsSpotify = "urn:x-cast:com.spotify.chromecast.secure.v1"

    private let device: CastDevice
    private let conn: NWConnection
    private let queue = DispatchQueue(label: "cast")
    private var transport: String?
    private var finished = false
    private var completion: ((Result<String, LoginError>) -> Void)?

    private init(_ device: CastDevice) {
        self.device = device
        let tls = NWProtocolTLS.Options()
        // Cast devices use self-signed certificates.
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in complete(true) }, queue)
        conn = NWConnection(to: device.endpoint, using: NWParameters(tls: tls, tcp: .init()))
    }

    /// Launches Spotify on the device and logs it in. Returns the Spotify device ID to transfer playback to.
    static func start(_ device: CastDevice) async throws -> String {
        let l = CastLauncher(device)
        return try await withCheckedThrowingContinuation { cont in
            l.completion = { cont.resume(with: $0) }
            l.run()
        }
    }

    private func run() {
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                send(Self.nsConnection, to: "receiver-0", ["type": "CONNECT"])
                send(Self.nsReceiver, to: "receiver-0", ["type": "LAUNCH", "appId": Self.spotifyApp, "requestId": 1])
                receive()
            case .waiting(let e), .failed(let e):
                finish(.failure(LoginError(Self.describe(e, device: device.name))))
            default: break
            }
        }
        conn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 25) { [weak self] in
            self?.finish(.failure(LoginError("\(self?.device.name ?? "The device") didn't answer in time.")))
        }
    }

    private func finish(_ r: Result<String, LoginError>) {
        queue.async { self.finishOnQueue(r) }
    }

    private func finishOnQueue(_ r: Result<String, LoginError>) {
        guard !finished else { return }
        finished = true
        // Spotify keeps playing on the device after we hang up.
        queue.asyncAfter(deadline: .now() + 1) { self.conn.cancel() }
        DispatchQueue.main.async { self.completion?(r); self.completion = nil }
    }

    private func handle(_ ns: String, _ p: [String: Any]) {
        let type = p["type"] as? String ?? ""
        switch (ns, type) {
        case (Self.nsHeartbeat, "PING"):
            send(Self.nsHeartbeat, to: "receiver-0", ["type": "PONG"])
        case (Self.nsReceiver, "RECEIVER_STATUS"):
            guard transport == nil,
                  let apps = (p["status"] as? [String: Any])?["applications"] as? [[String: Any]],
                  let app = apps.first(where: { $0["appId"] as? String == Self.spotifyApp }),
                  let t = app["transportId"] as? String else { return }
            transport = t
            send(Self.nsConnection, to: t, ["type": "CONNECT"])
            send(Self.nsSpotify, to: t, ["type": "getInfo", "payload": [
                "remoteName": device.name, "deviceID": device.spotifyID, "deviceAPI_isGroup": device.isGroup]])
        case (Self.nsReceiver, "LAUNCH_ERROR"):
            finish(.failure(LoginError("\(device.name) couldn't start Spotify (\(p["reason"] as? String ?? "unknown")).")))
        case (Self.nsSpotify, "getInfoResponse"):
            let info = p["payload"] as? [String: Any] ?? [:]
            guard let clientID = info["clientID"] as? String else {
                finish(.failure(LoginError("Unexpected reply from Spotify on \(device.name).")))
                return
            }
            let deviceID = info["deviceID"] as? String ?? device.spotifyID
            lastDeviceID = deviceID
            Task { await self.logIn(clientID: clientID, deviceID: deviceID) }
        case (Self.nsSpotify, "addUserResponse"):
            let id = ((p["payload"] as? [String: Any])?["deviceID"] as? String) ?? lastDeviceID ?? device.spotifyID
            finish(.success(id))
        case (Self.nsSpotify, "addUserError"), (Self.nsSpotify, "transferError"):
            let detail = (p["payload"] as? [String: Any]).map { d in
                ["status", "statusString", "spotifyError", "reason"].compactMap { d[$0].map { "\($0)" } }.joined(separator: ", ")
            } ?? ""
            finish(.failure(LoginError("Spotify on \(device.name) refused the login\(detail.isEmpty ? "" : " (\(detail))").")))
        default: break
        }
    }

    private var lastDeviceID: String?

    /// Swaps the desktop-app token for a token made for this device, and hands it to Spotify on the device.
    private func logIn(clientID: String, deviceID: String) async {
        do {
            let token = try await SpotifyDesktopAuth.shared.token()
            var req = URLRequest(url: URL(string: "https://spclient.wg.spotify.com/device-auth/v1/refresh")!)
            req.httpMethod = "POST"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("text/plain;charset=UTF-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["clientId": clientID, "deviceId": deviceID])
            let (data, resp) = try await URLSession.shared.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200, let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let blob = json["accessToken"] as? String else {
                if status == 401 || status == 403 { SpotifyDesktopAuth.shared.forget() }
                finish(.failure(LoginError("Spotify wouldn't create a login for \(device.name) (error \(status)).")))
                return
            }
            guard let t = transport else { return }
            send(Self.nsSpotify, to: t, ["type": "addUser", "payload": ["blob": blob, "tokenType": "accessToken"]])
        } catch let e as LoginError {
            finish(.failure(e))
        } catch {
            finish(.failure(LoginError("Couldn't reach Spotify: \(error.localizedDescription)")))
        }
    }

    private static func describe(_ e: NWError, device: String) -> String {
        if case .posix(let code) = e, code == .EHOSTUNREACH || code == .ENETUNREACH || code == .EPERM {
            return "Can't reach \(device). Allow Spotify Widget under System Settings › Privacy & Security › Local Network."
        }
        return "Can't connect to \(device): \(e.localizedDescription)"
    }

    // MARK: Wire format

    private func send(_ ns: String, to dest: String, _ payload: [String: Any]) {
        guard let json = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: json, encoding: .utf8) else { return }
        var m = Data()
        m += Self.field(1, int: 0)               // protocol_version CASTV2_1_0
        m += Self.field(2, "sender-0")           // source_id
        m += Self.field(3, dest)                 // destination_id
        m += Self.field(4, ns)                   // namespace
        m += Self.field(5, int: 0)               // payload_type STRING
        m += Self.field(6, text)                 // payload_utf8
        var len = UInt32(m.count).bigEndian
        conn.send(content: Data(bytes: &len, count: 4) + m, completion: .idempotent)
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] head, _, _, err in
            guard let self, let head, head.count == 4, err == nil else { return }
            let n = Int(head.reduce(0) { $0 << 8 | UInt32($1) })
            conn.receive(minimumIncompleteLength: n, maximumLength: n) { [weak self] body, _, _, err in
                guard let self, let body, err == nil else { return }
                let f = Self.parse(body)
                if let ns = f[4], let text = f[6], let d = text.data(using: .utf8),
                   let p = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                    handle(ns, p)
                }
                if !finished { receive() }
            }
        }
    }

    private static func varint(_ v: UInt64) -> Data {
        var v = v, out = Data()
        repeat {
            var b = UInt8(v & 0x7f); v >>= 7
            if v != 0 { b |= 0x80 }
            out.append(b)
        } while v != 0
        return out
    }
    private static func field(_ n: UInt64, int v: UInt64) -> Data { varint(n << 3) + varint(v) }
    private static func field(_ n: UInt64, _ s: String) -> Data {
        let b = Data(s.utf8); return varint(n << 3 | 2) + varint(UInt64(b.count)) + b
    }

    /// Decodes the string fields of a CastMessage (varint fields are skipped).
    private static func parse(_ d: Data) -> [Int: String] {
        let b = [UInt8](d)
        var i = 0, out: [Int: String] = [:]
        func readVarint() -> UInt64? {
            var v: UInt64 = 0, shift: UInt64 = 0
            while i < b.count {
                let c = b[i]; i += 1
                v |= UInt64(c & 0x7f) << shift; shift += 7
                if c < 0x80 { return v }
            }
            return nil
        }
        while i < b.count, let key = readVarint() {
            switch key & 7 {
            case 0: _ = readVarint()
            case 2:
                guard let l = readVarint(), i + Int(l) <= b.count else { return out }
                out[Int(key >> 3)] = String(decoding: b[i..<i + Int(l)], as: UTF8.self)
                i += Int(l)
            default: return out
            }
        }
        return out
    }
}
