import Foundation
import UIKit
import AVFoundation
import AudioToolbox
import Network

enum AppMode: Int {
    case lan = 0
    case publicNet = 1
}

enum LinkState: Equatable {
    case idle
    case connecting
    case online
    case error
}

enum TalkStartResult: Equatable {
    case ok
    case busy      // someone else is speaking right now
    case starting  // already transmitting / cooldown
    case error
    case offline   // public mode not connected
    case locked    // device stunned / killed by the administrator
}

struct Peer: Identifiable, Equatable {
    let id: Int
    var name: String
    var channel: Int
    var addr: UInt32?
    var lastSeen: TimeInterval

    var addrText: String {
        guard let a = addr else { return "" }
        return wtIPString(a)
    }
}

final class WalkieEngine: ObservableObject {

    // MARK: Published UI state

    @Published var myName: String = ""
    @Published var channel: Int = 1
    @Published var mode: AppMode = .lan
    @Published var serverHost: String = ""
    @Published var serverPort: Int = PublicLink.defaultPort
    @Published var roomPass: String = ""

    @Published var peers: [Peer] = []
    @Published var linkState: LinkState = .idle
    @Published var linkDetail: String = ""
    @Published var activeSpeaker: String? = nil
    @Published var isTalking: Bool = false
    @Published var engineReady: Bool = false
    @Published var initError: String? = nil
    @Published var notice: String? = nil
    @Published var ringBanner: String? = nil
    @Published var deviceBlocked: Bool = false
    @Published var deviceBlockedReason: String = ""
    @Published var locationEnabled: Bool = false
    @Published var lastTextMessage: String? = nil

    // MARK: Private state

    let myId: Int
    private let defaults = UserDefaults.standard
    private let fpStore = UserDefaultsFingerprintStore()

    private var active = false
    private var audio: PTTAudio?

    private let stateLock = NSRecursiveLock()
    private var peerMap: [Int: Peer] = [:]
    private var speakerId: Int? = nil
    private var speakerName: String? = nil
    private var lastAudioAt: TimeInterval = 0
    private var lastStartStopAt: TimeInterval = 0
    private var talkingFlag = false
    private var link: PublicLink? = nil
    private var linkJoined = false
    private var ctrlSeq = 0
    private var lastLocReportAt: TimeInterval = 0
    private var lastPresenceAt: TimeInterval = 0
    private var locReporter: LocationReporter? = nil

    private let txQueue = DispatchQueue(label: "witalk.tx")
    private var transmitting = false
    private var txSeq = 0

    private let netLock = NSLock()
    private var netGen = 0
    private var discSock: Int32 = -1
    private var audioSock: Int32 = -1
    private var txSock: Int32 = -1

    private let monitorQueue = DispatchQueue(label: "witalk.monitor")
    private var monitorTimer: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []
    private var noticeWork: DispatchWorkItem?
    private var ringWork: DispatchWorkItem?

    // Keep-alive hardening (screen locked / app in background)
    private let pathQueue = DispatchQueue(label: "witalk.path")
    private var pathMonitor: NWPathMonitor?
    private var pathDebounce: DispatchWorkItem?
    private var lastWatchdogRestartAt: TimeInterval = 0
    private var sessionInterrupted = false

    private let defaultServerHost = "106.54.188.229"

    // MARK: Init (load saved settings)

    init() {
        let d = UserDefaults.standard
        var id = d.integer(forKey: "id")
        if id == 0 {
            id = Int.random(in: 1...0x7FFFFFFE)
            d.set(id, forKey: "id")
        }
        myId = id

        let savedNameRaw = d.string(forKey: "name") ?? ""
        let savedName = WProtocol.sanitizeName(savedNameRaw)
        if savedName.isEmpty {
            let model = UIDevice.current.model
            let base = String(model.prefix(10))
            let generated = WProtocol.sanitizeName(base + "-" + String(format: "%02X", id & 0xFF))
            myName = generated.isEmpty ? "Radio" : generated
            d.set(myName, forKey: "name")
        } else {
            myName = savedName
        }

        let savedChannel = d.integer(forKey: "channel")
        channel = (savedChannel >= WProtocol.minChannel && savedChannel <= WProtocol.maxChannel) ? savedChannel : 1
        mode = AppMode(rawValue: d.integer(forKey: "mode")) ?? .lan

        if let savedHost = d.string(forKey: "srv_host") {
            serverHost = savedHost
        } else {
            serverHost = defaultServerHost
        }
        let savedPort = d.integer(forKey: "srv_port")
        serverPort = (savedPort > 0 && savedPort <= 65535) ? savedPort : PublicLink.defaultPort
        roomPass = d.string(forKey: "room_pass") ?? ""
        locationEnabled = d.bool(forKey: "loc_share")
        UIDevice.current.isBatteryMonitoringEnabled = true
    }

    /// Channel session key (same derivation as Android / server.js).
    private func sessionKey() -> Data {
        WProtocol.deriveKey(channel: channel, pass: roomPass)
    }

    // MARK: Lifecycle

    func activate() {
        if active { return }
        requestMicPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if !granted {
                    self.initError = "未获得麦克风权限：请到 设置 → WiTalk → 麦克风 中开启"
                    return
                }
                self.startAudioAndNetwork()
            }
        }
    }

    func deactivate() {
        netLock.lock()
        active = false
        netGen += 1
        netLock.unlock()

        stateLock.lock()
        talkingFlag = false
        speakerId = nil
        speakerName = nil
        stateLock.unlock()

        stopLanSockets()
        if let lr = locReporter { lr.stop() }
        locReporter = nil
        closeCurrentLink()
        stopPathMonitor()
        monitorTimer?.cancel()
        monitorTimer = nil
        audio?.stop()
        audio = nil
        engineReady = false
        removeAudioObservers()
        DispatchQueue.main.async {
            self.isTalking = false
            self.activeSpeaker = nil
            self.peers = []
        }
    }

    private func requestMicPermission(_ completion: @escaping (Bool) -> Void) {
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission { granted in completion(granted) }
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission { granted in completion(granted) }
        }
    }

    private func startAudioAndNetwork() {
        guard !active else { return }
        do {
            let a = try makeAudio()
            audio = a
            netLock.lock()
            active = true
            netLock.unlock()
            engineReady = true
            initError = nil
            startMonitor()
            addAudioObservers()
            restartNetworking()
            startPathMonitor()
        } catch {
            initError = "音频引擎启动失败：\(error.localizedDescription)"
            engineReady = false
        }
    }

    private func makeAudio() throws -> PTTAudio {
        guard let a = PTTAudio() else {
            throw NSError(domain: "WiTalk", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "音频格式初始化失败"])
        }
        a.onFrame = { [weak self] pcm in
            _ = self?.enqueueCapturedFrame(pcm)
        }
        try a.start()
        return a
    }

    private func restartAudio() {
        guard active else { return }
        stopTalk()
        audio?.stop()
        audio = nil
        do {
            audio = try makeAudio()
            engineReady = true
            initError = nil
        } catch {
            engineReady = false
            initError = "音频重启失败：\(error.localizedDescription)"
        }
    }

    private func addAudioObservers() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification,
                                        object: nil, queue: nil) { [weak self] note in
            self?.handleInterruption(note)
        })
        observers.append(nc.addObserver(forName: Notification.Name.AVAudioEngineConfigurationChange,
                                        object: nil, queue: nil) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                self?.restartAudio()
            }
        })
        // The audio daemon crashed or was reset: the old engine/session is dead, rebuild both.
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                        object: nil, queue: nil) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard let self = self, self.active else { return }
                self.restartAudio()
                self.restartNetworking()
            }
        })
    }

    private func removeAudioObservers() {
        let nc = NotificationCenter.default
        observers.forEach { nc.removeObserver($0) }
        observers.removeAll()
    }

    private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = (info[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        if type == .began {
            sessionInterrupted = true
            DispatchQueue.main.async { self.stopTalk() }
        } else if type == .ended {
            sessionInterrupted = false
            // Always rebuild after an interruption, even when shouldResume is absent:
            // leaving the engine/network dead in the background means missed calls.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard self.active else { return }
                self.restartAudio()
            }
        }
    }

    private func startMonitor() {
        monitorTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: monitorQueue)
        t.schedule(deadline: .now() + 0.2, repeating: 0.2)
        t.setEventHandler { [weak self] in self?.checkSpeakerTimeout() }
        t.resume()
        monitorTimer = t
    }

    private func checkSpeakerTimeout() {
        stateLock.lock()
        let sid = speakerId
        let last = lastAudioAt
        stateLock.unlock()
        if sid != nil && Date().timeIntervalSince1970 - last > 0.8 {
            endSpurt()
        }
        runKeepAliveWatchdog()
        if mode == .publicNet {
            DispatchQueue.main.async { [weak self] in
                self?.sendLocationReport(force: false)
                self?.sendPresence(force: false)
            }
        }
    }

    /// Detects and repairs a dead background state: audio engine stopped by the system,
    /// or a public relay socket that silently stopped delivering anything.
    private func runKeepAliveWatchdog() {
        guard active, !sessionInterrupted else { return }
        let now = Date().timeIntervalSince1970
        guard now - lastWatchdogRestartAt > 3.0 else { return }

        if audio?.isRunning != true {
            lastWatchdogRestartAt = now
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.active else { return }
                self.restartAudio()
            }
            return
        }
        if mode == .publicNet, linkState == .online, let l = currentLink() {
            let idle = l.secondsSinceInbound()
            if idle > 35 {
                lastWatchdogRestartAt = now
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.active, self.mode == .publicNet else { return }
                    self.restartNetworking()
                }
            }
        }
    }

    /// Watch network path changes (Wi-Fi <-> cellular, Wi-Fi reconnect, VPN) and rebuild
    /// sockets immediately instead of waiting on a dead UDP/TCP connection.
    private func startPathMonitor() {
        stopPathMonitor()
        let m = NWPathMonitor()
        pathMonitor = m
        var first = true
        m.pathUpdateHandler = { [weak self] path in
            if first { first = false; return }
            guard let self = self, path.status == .satisfied else { return }
            DispatchQueue.main.async {
                guard self.active else { return }
                self.pathDebounce?.cancel()
                let w = DispatchWorkItem { [weak self] in
                    guard let self = self, self.active else { return }
                    self.restartNetworking()
                }
                self.pathDebounce = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
            }
        }
        m.start(queue: pathQueue)
    }

    private func stopPathMonitor() {
        pathDebounce?.cancel()
        pathDebounce = nil
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    // MARK: Settings (persist + restart networking as needed)

    func setChannel(_ ch: Int) {
        let c = min(max(ch, WProtocol.minChannel), WProtocol.maxChannel)
        guard c != channel else { return }
        channel = c
        defaults.set(c, forKey: "channel")
        if active { restartNetworking() }
    }

    func setMode(_ m: AppMode) {
        guard m != mode else { return }
        mode = m
        defaults.set(m.rawValue, forKey: "mode")
        if active { restartNetworking() }
    }

    func setName(_ raw: String) {
        var s = WProtocol.sanitizeName(raw)
        if s.isEmpty { s = "Radio" }
        guard s != myName else { return }
        myName = s
        defaults.set(s, forKey: "name")
        if active { restartNetworking() }
    }

    func setServer(host: String, port: Int, pass: String) {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        var p = port
        if p <= 0 || p > 65535 { p = PublicLink.defaultPort }
        guard h != serverHost || p != serverPort || pass != roomPass else { return }
        serverHost = h
        serverPort = p
        roomPass = pass
        defaults.set(h, forKey: "srv_host")
        defaults.set(p, forKey: "srv_port")
        defaults.set(pass, forKey: "room_pass")
        if active && mode == .publicNet { restartNetworking() }
    }

    // MARK: PTT (talk)

    @discardableResult
    func startTalk() -> TalkStartResult {
        guard active, engineReady else { return .error }
        if deviceBlocked {
            showNotice(deviceBlockedReason.isEmpty ? "设备已被管理员遥晕/遥毙，暂停使用" : deviceBlockedReason)
            return .locked
        }
        if mode == .publicNet && linkState != .online {
            showNotice("公网尚未连接，暂不能讲话")
            return .offline
        }
        stateLock.lock()
        if talkingFlag {
            stateLock.unlock()
            return .starting
        }
        let now = Date().timeIntervalSince1970
        if speakerId != nil && now - lastAudioAt < 0.6 {
            stateLock.unlock()
            showNotice("对方正在讲话，请稍候")
            return .busy
        }
        if now - lastStartStopAt < 0.15 {
            stateLock.unlock()
            return .starting
        }
        talkingFlag = true
        stateLock.unlock()

        txQueue.sync {
            self.transmitting = true
            self.txSeq = 0
        }
        if mode == .publicNet {
            // 先向服务端申请话权（SOS 时优先级 3；iOS 版本为普通优先级 0）
            _ = sendNotice("{\"k\":\"floor\",\"op\":\"req\",\"prio\":0}")
        }
        audio?.setTransmitting(true)
        DispatchQueue.main.async { self.isTalking = true }
        audio?.playBeep(freq: 880, ms: 80)
        return .ok
    }

    func stopTalk() {
        stateLock.lock()
        let wasTalking = talkingFlag
        if wasTalking {
            talkingFlag = false
            lastStartStopAt = Date().timeIntervalSince1970
        }
        stateLock.unlock()
        guard wasTalking else { return }

        audio?.setTransmitting(false)
        txQueue.sync { self.transmitting = false }

        let end = WProtocol.packAudio(type: WProtocol.pktEnd, id: myId, seq: 0, channel: channel, payload: nil,
                                      tsMs: WProtocol.nowMs(), key: sessionKey())
        sendAudioToChannel(end)
        DispatchQueue.main.async { self.isTalking = false }
        audio?.playBeep(freq: 990, ms: 70)
    }

    @discardableResult
    private func enqueueCapturedFrame(_ pcm: Data) -> Bool {
        guard pcm.count == WProtocol.frameBytes else { return false }
        txQueue.async { [weak self] in
            guard let self = self, self.transmitting else { return }
            let pkt = WProtocol.packAudio(type: WProtocol.pktAudio, id: self.myId,
                                           seq: self.txSeq, channel: self.channel, payload: pcm,
                                           tsMs: WProtocol.nowMs(), key: self.sessionKey())
            self.txSeq += 1
            self.sendAudioToChannel(pkt)
        }
        return true
    }

    func ringAll() {
        sendRing(flag: 0, targetPeerId: nil)
    }

    func ringPeer(_ peerId: Int) {
        if mode == .publicNet {
            // Relay broadcasts to the whole room: a direct call behaves as a channel call.
            sendRing(flag: 0, targetPeerId: nil)
        } else {
            sendRing(flag: 1, targetPeerId: peerId)
        }
    }

    private func sendRing(flag: Int, targetPeerId: Int?) {
        guard active, engineReady else { return }
        let pkt = WProtocol.packAudio(type: WProtocol.pktRing, id: myId, seq: flag, channel: channel, payload: nil,
                                      tsMs: WProtocol.nowMs(), key: sessionKey())
        if mode == .publicNet {
            guard linkState == .online, let l = currentLink() else {
                showNotice("公网尚未连接")
                return
            }
            _ = l.sendPacket(pkt)
            audio?.playBeep(freq: 880, ms: 180)
            return
        }
        netLock.lock()
        let fd = txSock
        netLock.unlock()
        guard fd >= 0 else { return }
        let targets = peersSnapshot().filter { $0.channel == channel }
        for p in targets where targetPeerId == nil || p.id == targetPeerId {
            if let a = p.addr {
                wtSendUDP(fd, data: pkt, addr: a, port: WProtocol.audioPort)
            }
        }
        audio?.playBeep(freq: 880, ms: 180)
    }

    private func sendAudioToChannel(_ packet: Data) {
        if mode == .publicNet {
            currentLink()?.sendPacket(packet)
            return
        }
        netLock.lock()
        let fd = txSock
        netLock.unlock()
        guard fd >= 0 else { return }
        let targets = peersSnapshot().filter { $0.channel == channel }
        for p in targets {
            if let a = p.addr {
                wtSendUDP(fd, data: packet, addr: a, port: WProtocol.audioPort)
            }
        }
    }

    // MARK: Networking restart

    private func nextGen() -> Int {
        netLock.lock()
        netGen += 1
        let g = netGen
        netLock.unlock()
        return g
    }

    private func isCurrent(_ gen: Int) -> Bool {
        netLock.lock()
        let ok = active && gen == netGen
        netLock.unlock()
        return ok
    }

    private func restartNetworking() {
        guard active else { return }
        stopLanSockets()
        closeCurrentLink()
        stateLock.lock()
        peerMap.removeAll()
        speakerId = nil
        speakerName = nil
        stateLock.unlock()
        publishPeers()
        publishSpeaker()

        let gen = nextGen()
        if mode == .lan {
            DispatchQueue.main.async {
                self.linkState = .idle
                self.linkDetail = ""
            }
            startLan(gen)
        } else {
            publishLinkState(.connecting, "")
            startPublic(gen)
        }
    }

    private func closeCurrentLink() {
        stateLock.lock()
        let l = link
        link = nil
        linkJoined = false
        stateLock.unlock()
        l?.close()
    }

    private func currentLink() -> PublicLink? {
        stateLock.lock()
        let l = link
        stateLock.unlock()
        return l
    }

    private func currentLinkIs(_ candidate: PublicLink) -> Bool {
        stateLock.lock()
        let same = link === candidate
        stateLock.unlock()
        return same
    }

    private func stopLanSockets() {
        netLock.lock()
        if discSock >= 0 { Darwin.close(discSock); discSock = -1 }
        if audioSock >= 0 { Darwin.close(audioSock); audioSock = -1 }
        if txSock >= 0 { Darwin.close(txSock); txSock = -1 }
        netLock.unlock()
    }

    // MARK: LAN mode (UDP broadcast discovery + UDP unicast voice)

    private func startLan(_ gen: Int) {
        let dfd = wtCreateUDPSocket()
        guard dfd >= 0 else {
            setLanError("无法创建局域网套接字")
            return
        }
        wtSetIntOption(dfd, SOL_SOCKET, SO_REUSEADDR, 1)
        wtSetIntOption(dfd, SOL_SOCKET, SO_REUSEPORT, 1)
        wtSetIntOption(dfd, SOL_SOCKET, SO_BROADCAST, 1)
        guard wtBindUDP(dfd, port: WProtocol.discoveryPort) else {
            Darwin.close(dfd)
            setLanError("绑定发现端口 \(WProtocol.discoveryPort) 失败")
            return
        }

        let afd = wtCreateUDPSocket()
        guard afd >= 0 else {
            Darwin.close(dfd)
            setLanError("无法创建音频套接字")
            return
        }
        wtSetIntOption(afd, SOL_SOCKET, SO_REUSEADDR, 1)
        wtSetIntOption(afd, SOL_SOCKET, SO_REUSEPORT, 1)
        guard wtBindUDP(afd, port: WProtocol.audioPort) else {
            Darwin.close(dfd)
            Darwin.close(afd)
            setLanError("绑定音频端口 \(WProtocol.audioPort) 失败")
            return
        }

        let tfd = wtCreateUDPSocket()
        guard tfd >= 0 else {
            Darwin.close(dfd)
            Darwin.close(afd)
            setLanError("无法创建发送套接字")
            return
        }
        wtSetIntOption(tfd, SOL_SOCKET, SO_BROADCAST, 1)

        netLock.lock()
        if !(active && gen == netGen) {
            netLock.unlock()
            Darwin.close(dfd)
            Darwin.close(afd)
            Darwin.close(tfd)
            return
        }
        discSock = dfd
        audioSock = afd
        txSock = tfd
        netLock.unlock()

        Thread.detachNewThread { [weak self] in self?.announceLoop(gen: gen, fd: dfd) }
        Thread.detachNewThread { [weak self] in self?.discoveryLoop(gen: gen, fd: dfd) }
        Thread.detachNewThread { [weak self] in self?.audioLoop(gen: gen, fd: afd) }
    }

    private func setLanError(_ msg: String) {
        DispatchQueue.main.async { self.initError = msg }
    }

    private func announceLoop(gen: Int, fd: Int32) {
        var lastAnnounce = 0.0
        var burst = 0
        while isCurrent(gen) {
            let now = Date().timeIntervalSince1970
            if burst < 3 || now - lastAnnounce >= 1.0 {
                sendAnnounce(fd: fd, type: 0)
                if burst < 3 { burst += 1 }
                lastAnnounce = now
            }
            prunePeers(now)
            usleep(200_000)
        }
    }

    private func sendAnnounce(fd: Int32, type: Int) {
        let data = WProtocol.packAnnounce(type: type, id: myId, channel: channel, name: myName,
                                          tsMs: WProtocol.nowMs(), key: sessionKey())
        for addr in wtBroadcastAddresses() {
            wtSendUDP(fd, data: data, addr: addr, port: WProtocol.discoveryPort)
        }
    }

    private func discoveryLoop(gen: Int, fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 512)
        var lastReplyAt: TimeInterval = 0
        while isCurrent(gen) {
            var fromAddr: UInt32 = 0
            var fromPort: UInt16 = 0
            let n = wtRecvUDP(fd, buffer: &buf, fromAddr: &fromAddr, fromPort: &fromPort)
            if n <= 0 {
                if !isCurrent(gen) { break }
                usleep(20_000)
                continue
            }
            guard let a = WProtocol.parseAnnounce(Data(buf[0..<n]), key: sessionKey(), nowMs: WProtocol.nowMs()) else { continue }
            if a.id == myId { continue }
            let now = Date().timeIntervalSince1970
            if a.type == 2 {
                if removePeer(a.id) { publishPeers() }
                continue
            }
            let changed = upsertPeer(a, addr: fromAddr, now: now)
            if changed { publishPeers() }
            if a.type == 0 && now - lastReplyAt > 0.25 {
                lastReplyAt = now
                let reply = WProtocol.packAnnounce(type: 1, id: myId, channel: channel, name: myName,
                                                   tsMs: WProtocol.nowMs(), key: sessionKey())
                wtSendUDP(fd, data: reply, addr: fromAddr, port: fromPort)
            }
        }
    }

    private func audioLoop(gen: Int, fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 1400)
        while isCurrent(gen) {
            var fromAddr: UInt32 = 0
            var fromPort: UInt16 = 0
            let n = wtRecvUDP(fd, buffer: &buf, fromAddr: &fromAddr, fromPort: &fromPort)
            if n <= 0 {
                if !isCurrent(gen) { break }
                usleep(20_000)
                continue
            }
            guard let pkt = WProtocol.parseAudio(Data(buf[0..<n]), key: sessionKey(), nowMs: WProtocol.nowMs()) else { continue }
            handleRemotePacket(pkt)
        }
    }

    @discardableResult
    private func upsertPeer(_ a: WAnnounce, addr: UInt32, now: TimeInterval) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if var old = peerMap[a.id] {
            let changed = old.channel != a.channel || old.name != a.name || old.addr != addr
            old.name = a.name
            old.channel = a.channel
            old.addr = addr
            old.lastSeen = now
            peerMap[a.id] = old
            return changed
        }
        peerMap[a.id] = Peer(id: a.id, name: a.name, channel: a.channel, addr: addr, lastSeen: now)
        return true
    }

    private func removePeer(_ id: Int) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return peerMap.removeValue(forKey: id) != nil
    }

    private func prunePeers(_ now: TimeInterval) {
        stateLock.lock()
        var changed = false
        let stale: [Int] = peerMap.compactMap { (key, value) in
            now - value.lastSeen > 3.5 ? key : nil
        }
        for id in stale {
            peerMap.removeValue(forKey: id)
            changed = true
        }
        stateLock.unlock()
        if changed { publishPeers() }
    }

    // MARK: Public mode (TLS relay, retry with backoff)

    private func startPublic(_ gen: Int) {
        Thread.detachNewThread { [weak self] in self?.publicLoop(gen: gen) }
    }

    private func publicLoop(gen: Int) {
        var backoff = 0.8
        while isCurrent(gen) && mode == .publicNet {
            let host = serverHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if host.isEmpty {
                publishLinkState(.error, "尚未设置服务器地址，点上方“公网”设置")
                interruptibleSleep(0.5, gen: gen)
                continue
            }
            let port = (serverPort > 0 && serverPort <= 65535) ? serverPort : PublicLink.defaultPort
            let linkObj = PublicLink(host: host, port: port, room: String(channel), name: myName,
                                     myId: myId, pass: roomPass, store: fpStore,
                                     onJoined: { [weak self] in
                                         guard let self = self else { return }
                                         self.stateLock.lock()
                                         self.linkJoined = true
                                         self.stateLock.unlock()
                                         self.publishLinkState(.online, "\(host):\(port)")
                                         self.afterJoined()
                                     },
                                     onPeers: { [weak self] members in
                                         self?.applyPublicPeers(members)
                                     },
                                     onPacket: { [weak self] pkt in
                                         self?.handleRemotePacket(pkt)
                                     },
                                     onSys: { [weak self] code, msg in
                                         self?.handleSys(code, msg)
                                     })
            stateLock.lock()
            link = linkObj
            stateLock.unlock()
            publishLinkState(.connecting, "\(host):\(port)")

            let result = linkObj.runBlocking()
            linkObj.close()
            if currentLinkIs(linkObj) {
                stateLock.lock()
                link = nil
                stateLock.unlock()
            }
            guard isCurrent(gen) && mode == .publicNet else { break }
            clearRemoteState()

            switch result {
            case .success(let joined):
                publishLinkState(.error, "连接已断开")
                if joined { backoff = 0.8 }
                interruptibleSleep(backoff, gen: gen)
                backoff = min(backoff * 2, 6.0)
            case .failure(let err):
                if case PublicLinkError.auth(let msg) = err {
                    publishLinkState(.error, msg)
                    backoff = 0.8
                    // Auth failure: wait until the user changes settings/mode (a new generation starts).
                    while isCurrent(gen) && mode == .publicNet {
                        usleep(200_000)
                    }
                } else {
                    publishLinkState(.error, err.localizedDescription)
                    interruptibleSleep(backoff, gen: gen)
                    backoff = min(backoff * 2, 6.0)
                }
            }
        }
    }

    private func interruptibleSleep(_ seconds: Double, gen: Int) {
        let end = Date().addingTimeInterval(seconds)
        while isCurrent(gen) && Date() < end {
            usleep(100_000)
        }
    }

    private func applyPublicPeers(_ members: [PublicLink.Member]) {
        let now = Date().timeIntervalSince1970
        stateLock.lock()
        peerMap.removeAll()
        for m in members where m.id != myId {
            let n = m.name.isEmpty ? "Radio" : m.name
            peerMap[m.id] = Peer(id: m.id, name: n, channel: channel, addr: nil, lastSeen: now)
        }
        stateLock.unlock()
        publishPeers()
    }

    private func clearRemoteState() {
        stateLock.lock()
        peerMap.removeAll()
        speakerId = nil
        speakerName = nil
        linkJoined = false
        stateLock.unlock()
        publishPeers()
        publishSpeaker()
    }

    // MARK: v2.7 platform features (floor / device lock / location / presence / text)

    private func afterJoined() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            // The server let us in, so any previous stun/kill lock is gone.
            self.deviceBlocked = false
            self.deviceBlockedReason = ""
            _ = self.sendNotice("{\"k\":\"floor\",\"op\":\"hello\"}")
            self.sendPresence(force: true)
            self.sendLocationReport(force: true)
        }
    }

    private func canSendNotice() -> Bool {
        stateLock.lock()
        let ok = linkJoined
        stateLock.unlock()
        return ok && currentLink() != nil
    }

    /// Send one WTA2 NOTICE packet (control JSON) to the current channel/room.
    private func sendNotice(_ json: String) -> Bool {
        guard mode == .publicNet, let data = json.data(using: .utf8), data.count <= WProtocol.maxCtrlPayload else { return false }
        stateLock.lock()
        let joined = linkJoined
        let seq = ctrlSeq
        if joined { ctrlSeq = (ctrlSeq + 1) & 0x7FFFFFFF }
        stateLock.unlock()
        guard joined, let l = currentLink() else { return false }
        let pkt = WProtocol.packAudio(type: WProtocol.pktNotice, id: myId, seq: seq, channel: channel,
                                      payload: data, tsMs: WProtocol.nowMs(), key: sessionKey())
        return l.sendPacket(pkt)
    }

    /// Report battery state (optional; shown on the dispatch console).
    private func sendPresence(force: Bool) {
        guard mode == .publicNet, canSendNotice() else { return }
        let now = Date().timeIntervalSince1970
        if !force && now - lastPresenceAt < 30 { return }
        let bat = max(0.0, min(1.0, Double(UIDevice.current.batteryLevel)))
        let pct = UIDevice.current.batteryLevel < 0 ? -1 : Int(bat * 100)
        let chg = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full ? 1 : 0
        if sendNotice("{\"k\":\"st\",\"bat\":\(pct),\"chg\":\(chg)}") {
            lastPresenceAt = now
        }
    }

    /// Report the current location every 30 s while sharing is enabled (public mode).
    private func sendLocationReport(force: Bool) {
        guard mode == .publicNet, locationEnabled, canSendNotice() else { return }
        let now = Date().timeIntervalSince1970
        if !force && now - lastLocReportAt < 30 { return }
        guard let (lat, lng) = locReporter?.last() else { return }
        let json = String(format: "{\"k\":\"loc\",\"lat\":%.6f,\"lng\":%.6f}", lat, lng)
        if sendNotice(json) { lastLocReportAt = now }
    }

    func setLocationEnabled(_ on: Bool) {
        DispatchQueue.main.async {
            self.locationEnabled = on
            self.defaults.set(on, forKey: "loc_share")
            if on {
                if self.locReporter == nil { self.locReporter = LocationReporter() }
                self.locReporter?.start()
                self.sendLocationReport(force: true)
            } else {
                self.locReporter?.stop()
            }
        }
    }

    /// Server T_SYS notices: floor arbitration (busy/preempted/floor_turn), device stun/kill, restart.
    private func handleSys(_ code: String, _ msg: String) {
        DispatchQueue.main.async {
            if code == "org_removed" {
                if !msg.isEmpty { self.showNotice(msg) }
                return
            }
            if code == "stunned" || code == "killed" {
                self.deviceBlocked = true
                self.deviceBlockedReason = msg.isEmpty
                    ? (code == "killed" ? "设备已被管理员遥毙，禁止使用" : "设备已被管理员遥晕，暂停使用")
                    : msg
                self.stopTalk()
                self.showNotice(self.deviceBlockedReason)
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
                return
            }
            if code == "busy" || code == "preempted" {
                self.stopTalk()
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            }
            if code == "floor_turn" {
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            }
            if !msg.isEmpty { self.showNotice(msg) }
        }
    }

    private func nameOf(_ id: Int) -> String {
        if id == WProtocol.dispatchId { return "调度台" }
        stateLock.lock()
        defer { stateLock.unlock() }
        return peerMap[id]?.name ?? "设备 \(id)"
    }

    private func handleFloorNotice(_ m: [String: Any], now: TimeInterval) {
        let op = (m["op"] as? String) ?? ""
        let id = (m["id"] as? NSNumber)?.intValue ?? 0
        let name = (m["name"] as? String) ?? ""
        if op == "grant" {
            if id != 0 && id != myId {
                stateLock.lock()
                speakerId = id
                speakerName = name.isEmpty ? (peerMap[id]?.name ?? (id == WProtocol.dispatchId ? "调度台" : "设备")) : name
                lastAudioAt = now
                stateLock.unlock()
                publishSpeaker()
            }
            return
        }
        if op == "release" || op == "revoked" {
            stateLock.lock()
            let same = (speakerId == id && !talkingFlag)
            stateLock.unlock()
            if same { endSpurt() }
            return
        }
        if op == "preempted" {
            let by = (m["by"] as? NSNumber)?.intValue ?? 0
            let byName = (m["byName"] as? String) ?? ""
            DispatchQueue.main.async {
                self.stateLock.lock()
                let talking = self.talkingFlag
                self.stateLock.unlock()
                if id == self.myId && talking { self.stopTalk() }
                if by == self.myId || id == self.myId {
                    let who = !byName.isEmpty ? byName : (by == self.myId ? self.nameOf(id) : self.nameOf(by))
                    self.showNotice("您的讲话被 \(who) 以更高优先级抢占")
                }
            }
            return
        }
    }

    // MARK: Receive audio / ring

    private func handleRemotePacket(_ ap: WAudioPacket) {
        if ap.id == myId || ap.channel != channel { return }
        let now = Date().timeIntervalSince1970

        if ap.type == WProtocol.pktNotice, let payload = ap.payload {
            handleNotice(ap.id, payload, now)
            return
        }
        if ap.type == WProtocol.pktText, let payload = ap.payload {
            handleText(ap.id, payload)
            return
        }
        if ap.type == WProtocol.pktRing {
            handleRing(fromId: ap.id, direct: ap.seq == 1)
            return
        }
        if ap.type == WProtocol.pktEnd {
            stateLock.lock()
            let same = (speakerId == ap.id)
            stateLock.unlock()
            if same { endSpurt() }
            return
        }
        guard ap.type == WProtocol.pktAudio, let payload = ap.payload else { return }

        var publishSpeakerNeeded = false
        stateLock.lock()
        if talkingFlag {
            stateLock.unlock()
            return
        }
        if let sid = speakerId {
            if sid == ap.id {
                lastAudioAt = now
            } else if now - lastAudioAt > 0.8 {
                speakerId = ap.id
                speakerName = peerMap[ap.id]?.name ?? "附近设备"
                lastAudioAt = now
                publishSpeakerNeeded = true
            } else {
                stateLock.unlock()
                return
            }
        } else {
            speakerId = ap.id
            speakerName = peerMap[ap.id]?.name ?? "附近设备"
            lastAudioAt = now
            publishSpeakerNeeded = true
        }
        stateLock.unlock()
        if publishSpeakerNeeded { publishSpeaker() }
        audio?.playPCM(payload)
    }

    private func handleNotice(_ fromId: Int, _ payload: Data, _ now: TimeInterval) {
        guard let obj = try? JSONSerialization.jsonObject(with: payload),
              let m = obj as? [String: Any] else { return }
        let k = (m["k"] as? String) ?? ""
        if k == "floor" {
            handleFloorNotice(m, now: now)
            return
        }
        if k == "sos" {
            let nm = nameOf(fromId)
            DispatchQueue.main.async {
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
                self.ringBanner = "\(nm) 发出 SOS 紧急求助"
                self.ringWork?.cancel()
                let w = DispatchWorkItem { [weak self] in self?.ringBanner = nil }
                self.ringWork = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: w)
            }
            return
        }
    }

    private func handleText(_ fromId: Int, _ payload: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: payload),
              let m = obj as? [String: Any] else { return }
        let raw = (m["text"] as? String) ?? ""
        let text = String(raw.prefix(WProtocol.maxTextChars))
        if text.isEmpty { return }
        let nm = nameOf(fromId)
        DispatchQueue.main.async {
            self.lastTextMessage = "\(nm)：\(text)"
            self.showNotice("\(nm)：\(text)")
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        }
    }

    private func endSpurt() {
        stateLock.lock()
        if speakerId == nil {
            stateLock.unlock()
            return
        }
        speakerId = nil
        speakerName = nil
        stateLock.unlock()
        publishSpeaker()
        // Roger beep is queued after all buffered voice frames.
        audio?.playBeep(freq: 660, ms: 70)
    }

    private func handleRing(fromId: Int, direct: Bool) {
        stateLock.lock()
        let nm = peerMap[fromId]?.name ?? "附近设备"
        stateLock.unlock()
        DispatchQueue.main.async {
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            self.audio?.playBeep(freq: 880, ms: 180)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { self.audio?.playBeep(freq: 880, ms: 180) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.56) { self.audio?.playBeep(freq: 880, ms: 260) }
            self.ringBanner = direct ? "\(nm) 呼叫你" : "\(nm) 呼叫频道"
            self.ringWork?.cancel()
            let w = DispatchWorkItem { [weak self] in self?.ringBanner = nil }
            self.ringWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: w)
        }
    }

    // MARK: Publishing helpers (all UI updates on main)

    private func peersSnapshot() -> [Peer] {
        stateLock.lock()
        let list = Array(peerMap.values)
        stateLock.unlock()
        return list
    }

    private func publishPeers() {
        let snap = peersSnapshot().sorted { $0.id < $1.id }
        DispatchQueue.main.async { self.peers = snap }
    }

    private func publishSpeaker() {
        stateLock.lock()
        let sid = speakerId
        let name = speakerName
        stateLock.unlock()
        let text: String? = (sid == nil) ? nil : (name ?? "附近设备")
        DispatchQueue.main.async { self.activeSpeaker = text }
    }

    private func publishLinkState(_ state: LinkState, _ detail: String) {
        DispatchQueue.main.async {
            self.linkState = state
            self.linkDetail = detail
        }
    }

    private func showNotice(_ text: String) {
        DispatchQueue.main.async {
            self.notice = text
            self.noticeWork?.cancel()
            let w = DispatchWorkItem { [weak self] in self?.notice = nil }
            self.noticeWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: w)
        }
    }
}
