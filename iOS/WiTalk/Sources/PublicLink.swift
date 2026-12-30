import Foundation
import Network
import Security
import CryptoKit

// MARK: - Certificate fingerprint persistence (TOFU, same key format as Android: fp_<host>:<port>)

protocol FingerprintStore: AnyObject {
    func fingerprint(for key: String) -> String?
    func setFingerprint(_ value: String, for key: String)
}

final class UserDefaultsFingerprintStore: FingerprintStore {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func fingerprint(for key: String) -> String? {
        defaults.string(forKey: "fp_" + key)
    }

    func setFingerprint(_ value: String, for key: String) {
        defaults.set(value, forKey: "fp_" + key)
    }
}

enum PublicLinkError: Error, LocalizedError, Equatable {
    case auth(String)
    case certificate(String)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .auth(let m): return m
        case .certificate(let m): return m
        case .network(let m): return m
        }
    }
}

// MARK: - Public relay client (TLS, length-prefixed binary frames, mirrors PublicLink.java)

final class PublicLink {
    static let defaultPort = 47820

    static let tJoin: UInt8 = 0x01
    static let tPacket: UInt8 = 0x10
    static let tPing: UInt8 = 0x11
    static let tJoined: UInt8 = 0x20
    static let tPeers: UInt8 = 0x21
    static let tRelay: UInt8 = 0x22
    static let tPong: UInt8 = 0x23
    static let tError: UInt8 = 0x24
    static let tSys: UInt8 = 0x25

    private static let maxFrame = 16384

    struct Member {
        let id: Int
        let name: String
    }

    var onJoined: (() -> Void)?
    var onPeers: (([Member]) -> Void)?
    var onPacket: ((WAudioPacket) -> Void)?
    var onSys: ((String, String) -> Void)?

    private let host: String
    private let port: Int
    private let room: String
    private let name: String
    private let myId: Int
    private let pass: String
    private let store: FingerprintStore
    private let sessionKey: Data

    private let queue = DispatchQueue(label: "witalk.publiclink")
    private var connection: NWConnection?
    private var receiveBuffer = Data()
    private var pingTimer: DispatchSourceTimer?
    private var connectTimeout: DispatchWorkItem?

    private let stateLock = NSLock()
    private var finished = false
    private var closeError: PublicLinkError?
    private var joined = false
    private var ready = false
    private var certMismatchMessage: String?
    private var lastInboundAt: TimeInterval = 0

    private let done = DispatchSemaphore(value: 0)

    init(host: String, port: Int, room: String, name: String, myId: Int, pass: String,
         store: FingerprintStore,
         onJoined: (() -> Void)?, onPeers: (([Member]) -> Void)?, onPacket: ((WAudioPacket) -> Void)?,
         onSys: ((String, String) -> Void)? = nil) {
        self.host = host
        self.port = port
        self.room = room
        self.name = name
        self.myId = myId
        self.pass = pass
        self.store = store
        self.onJoined = onJoined
        self.onPeers = onPeers
        self.onPacket = onPacket
        self.onSys = onSys
        let ch = Int(room.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        self.sessionKey = WProtocol.deriveKey(channel: ch, pass: pass)
    }

    /// Blocks the calling thread until the connection ends; the first call to close() or a network error ends it.
    func runBlocking() -> Result<Bool, PublicLinkError> {
        start()
        done.wait()
        stateLock.lock()
        let err = closeError
        let didJoin = joined
        stateLock.unlock()
        if let e = err { return .failure(e) }
        return .success(didJoin)
    }

    func start() {
        stateLock.lock()
        let already = finished
        stateLock.unlock()
        if already { return }
        queue.async { [weak self] in self?.connect() }
    }

    @discardableResult
    func sendPacket(_ packet: Data) -> Bool {
        stateLock.lock()
        let ok = ready && !finished
        stateLock.unlock()
        if !ok { return false }
        queue.async { [weak self] in
            self?.sendFrame(type: PublicLink.tPacket, body: packet)
        }
        return true
    }

    func close() {
        finish(nil)
    }

    /// Seconds since the last frame arrived from the server (0 when never heard from yet).
    /// Used by the keep-alive watchdog: the server answers our 15 s PING with PONG, so a
    /// long silence means the TCP connection is dead even though NWConnection has not noticed.
    func secondsSinceInbound() -> TimeInterval {
        stateLock.lock()
        let t = lastInboundAt
        stateLock.unlock()
        return t <= 0 ? 0 : Date().timeIntervalSince1970 - t
    }

    // MARK: - Connection

    private func connect() {
        stateLock.lock()
        let already = finished
        stateLock.unlock()
        if already { return }

        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)), port > 0 else {
            finish(.network("服务器端口无效"))
            return
        }

        let tls = NWProtocolTLS.Options()
        let key = "\(host):\(port)"
        let store = self.store
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { [weak self] _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
                  let leaf = chain.first else {
                complete(false)
                return
            }
            let der = SecCertificateCopyData(leaf) as Data
            let digest = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
            if let known = store.fingerprint(for: key), !known.isEmpty {
                if known.lowercased() != digest.lowercased() {
                    let msg = "服务器证书指纹与首次连接时不一致（服务器证书已更换或存在中间人攻击）"
                    self?.setCertMessage(msg)
                    complete(false)
                    return
                }
            } else {
                store.setFingerprint(digest, for: key)
            }
            complete(true)
        }, queue)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: tls, tcp: tcp)

        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        connection = conn
        conn.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.stateLock.lock()
                let msg = self.certMismatchMessage
                self.ready = true
                self.lastInboundAt = Date().timeIntervalSince1970
                self.stateLock.unlock()
                if let msg = msg {
                    self.finish(.certificate(msg))
                    return
                }
                self.sendJoin()
                self.startPingTimer()
                self.receiveLoop(conn)
            case .failed(let error):
                self.stateLock.lock()
                let msg = self.certMismatchMessage
                self.stateLock.unlock()
                if let msg = msg {
                    self.finish(.certificate(msg))
                } else {
                    self.finish(.network(error.localizedDescription))
                }
            case .waiting:
                // Wait for the timeout below; a hard TLS failure arrives as .failed.
                break
            case .cancelled:
                self.finish(nil)
            default:
                break
            }
        }
        conn.start(queue: queue)

        let timeout = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let isReady = self.ready
            let isFinished = self.finished
            self.stateLock.unlock()
            if !isReady && !isFinished {
                self.finish(.network("连接超时（8 秒）"))
            }
        }
        connectTimeout = timeout
        queue.asyncAfter(deadline: .now() + 8, execute: timeout)
    }

    private func sendJoin() {
        let obj: [String: Any] = [
            "v": 2,
            "room": room,
            "name": name,
            "pass": pass,
            "id": myId,
            "cv": WProtocol.appVersionCode
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: obj, options: []) else {
            finish(.network("加入请求编码失败"))
            return
        }
        sendFrame(type: PublicLink.tJoin, body: body)
    }

    private func startPingTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            let idle = self.secondsSinceInbound()
            if idle > 20 {
                self.finish(.network("服务器长时间无响应，正在重连"))
                return
            }
            self.sendFrame(type: PublicLink.tPing, body: Data())
        }
        timer.resume()
        pingTimer = timer
    }

    private func sendFrame(type: UInt8, body: Data) {
        guard let conn = connection else { return }
        let len = 1 + body.count
        var frame = Data(capacity: 4 + len)
        frame.append(UInt8((len >> 24) & 0xFF))
        frame.append(UInt8((len >> 16) & 0xFF))
        frame.append(UInt8((len >> 8) & 0xFF))
        frame.append(UInt8(len & 0xFF))
        frame.append(type)
        frame.append(body)
        conn.send(content: frame, completion: .contentProcessed { _ in })
    }

    private func receiveLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            self.stateLock.lock()
            let isDone = self.finished
            self.stateLock.unlock()
            if isDone { return }

            if let data = data, !data.isEmpty {
                self.stateLock.lock()
                self.lastInboundAt = Date().timeIntervalSince1970
                self.stateLock.unlock()
                self.receiveBuffer.append(data)
                if !self.processBuffer() { return }
            }
            if let error = error {
                self.finish(.network(error.localizedDescription))
                return
            }
            if isComplete {
                self.stateLock.lock()
                let didJoin = self.joined
                self.stateLock.unlock()
                self.finish(didJoin ? nil : .network("服务器关闭了连接"))
                return
            }
            self.receiveLoop(conn)
        }
    }

    /// Returns false when the link has been finished while processing (auth error etc.).
    private func processBuffer() -> Bool {
        while receiveBuffer.count >= 4 {
            let bytes = [UInt8](receiveBuffer)
            let len = (Int(bytes[0]) << 24) | (Int(bytes[1]) << 16) | (Int(bytes[2]) << 8) | Int(bytes[3])
            if len < 1 || len > PublicLink.maxFrame {
                finish(.network("数据帧长度异常"))
                return false
            }
            if bytes.count < 4 + len { return true }
            let type = bytes[4]
            let body = Data(bytes[5..<(4 + len)])
            receiveBuffer.removeFirst(4 + len)
            if !handleFrame(type: type, body: body) { return false }
        }
        return true
    }

    private func handleFrame(type: UInt8, body: Data) -> Bool {
        switch type {
        case PublicLink.tJoined:
            stateLock.lock()
            joined = true
            stateLock.unlock()
            onJoined?()
            return true
        case PublicLink.tPeers:
            if let members = PublicLink.parsePeers(body) {
                onPeers?(members)
            }
            return true
        case PublicLink.tRelay:
            if let pkt = WProtocol.parseAudio(body, key: sessionKey, nowMs: WProtocol.nowMs()) {
                onPacket?(pkt)
            }
            return true
        case PublicLink.tSys:
            let info = PublicLink.parseInfo(body)
            onSys?(info["code"] ?? "", info["msg"] ?? "")
            return true
        case PublicLink.tPong:
            return true
        case PublicLink.tError:
            finish(.auth(PublicLink.parseError(body)))
            return false
        default:
            return true
        }
    }

    private func setCertMessage(_ msg: String) {
        stateLock.lock()
        certMismatchMessage = msg
        stateLock.unlock()
    }

    private func finish(_ error: PublicLinkError?) {
        stateLock.lock()
        if finished {
            stateLock.unlock()
            return
        }
        finished = true
        closeError = error
        stateLock.unlock()

        pingTimer?.cancel()
        pingTimer = nil
        connectTimeout?.cancel()
        connectTimeout = nil
        connection?.cancel()
        done.signal()
    }

    // MARK: - JSON helpers

    private static func parsePeers(_ body: Data) -> [Member]? {
        guard let obj = try? JSONSerialization.jsonObject(with: body),
              let dict = obj as? [String: Any],
              let arr = dict["peers"] as? [[String: Any]] else { return nil }
        var out: [Member] = []
        for m in arr {
            guard let idNum = m["id"] as? NSNumber else { continue }
            let id = idNum.intValue
            if id <= 0 { continue }
            let name = (m["name"] as? String) ?? "Radio"
            out.append(Member(id: id, name: name))
        }
        return out
    }

    private static func parseInfo(_ body: Data) -> [String: String] {
        var out: [String: String] = [:]
        if let obj = try? JSONSerialization.jsonObject(with: body),
           let dict = obj as? [String: Any] {
            for (k, v) in dict {
                if let s = v as? String { out[k] = s }
                else if let n = v as? NSNumber { out[k] = n.stringValue }
            }
        }
        return out
    }

    private static func parseError(_ body: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: body),
           let dict = obj as? [String: Any],
           let msg = dict["msg"] as? String, !msg.isEmpty {
            return msg
        }
        return "服务器拒绝了连接"
    }
}
