import SwiftUI
import UIKit

extension Color {
    init(hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}

private enum Palette {
    static let bg = Color(hex: 0x0B1116)
    static let card = Color(hex: 0x121B22)
    static let card2 = Color(hex: 0x16222B)
    static let line = Color(hex: 0x22313C)
    static let text = Color(hex: 0xEDF3F6)
    static let dim = Color(hex: 0x93A5B0)
    static let accent = Color(hex: 0xFF7A1A)
    static let green = Color(hex: 0x35D08B)
    static let red = Color(hex: 0xFF5D5D)
}

struct ContentView: View {
    @StateObject private var engine = WalkieEngine()
    @State private var showServerSheet = false
    @State private var showNameAlert = false
    @State private var nameDraft = ""
    @State private var pressing = false

    var body: some View {
        ZStack(alignment: .top) {
            Palette.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(spacing: 12) {
                        channelBar
                        infoCard
                        peerCard
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 8)
                }
                pttArea
            }
            if let banner = engine.ringBanner {
                Text(banner)
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)
                    .background(Palette.accent)
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
                    .padding(.top, 64)
            }
        }
        .sheet(isPresented: $showServerSheet) {
            ServerSettingsView(engine: engine)
        }
        .alert("修改设备名", isPresented: $showNameAlert) {
            TextField("设备名（最多16字）", text: $nameDraft)
            Button("取消", role: .cancel) {}
            Button("保存") { engine.setName(nameDraft) }
        } message: {
            Text("同频道设备上显示的名字")
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            engine.activate()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("手台对讲 v\(WProtocol.appVersionName)")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(Palette.text)
                Button {
                    nameDraft = engine.myName
                    showNameAlert = true
                } label: {
                    Text("本机：\(engine.myName)")
                        .font(.system(size: 12))
                        .foregroundColor(Palette.dim)
                }
                .buttonStyle(.plain)
            }
            Spacer()
            Text("CH \(engine.channel)")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(Palette.text)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Palette.card2)
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Palette.line, lineWidth: 1))
            Button(action: onModeTap) {
                Text(engine.mode == .publicNet ? "公网" : "局域网")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(engine.mode == .publicNet ? Palette.accent : Palette.dim)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Palette.card)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(engine.mode == .publicNet ? Palette.accent : Palette.line, lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private func onModeTap() {
        if engine.mode == .lan {
            engine.setMode(.publicNet)
            if engine.serverHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                showServerSheet = true
            }
        } else {
            engine.setMode(.lan)
        }
    }

    // MARK: Channel selector

    private var channelBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(WProtocol.minChannel...WProtocol.maxChannel, id: \.self) { ch in
                    Button {
                        engine.setChannel(ch)
                    } label: {
                        Text("CH \(ch)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(engine.channel == ch ? .white : Palette.dim)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(engine.channel == ch ? Palette.accent : Palette.card2)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(engine.channel == ch ? Color.clear : Palette.line, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: Server / mode info

    private var infoCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if engine.mode == .publicNet {
                Button {
                    showServerSheet = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "server.rack").font(.system(size: 12))
                        Text(serverSummary)
                            .font(.system(size: 13, weight: .medium))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 11))
                    }
                    .foregroundColor(Palette.text)
                }
                .buttonStyle(.plain)
                HStack(spacing: 6) {
                    Circle().fill(linkColor).frame(width: 8, height: 8)
                    Text(linkText).font(.system(size: 12)).foregroundColor(linkColor)
                    Spacer()
                }
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "wifi").font(.system(size: 12)).foregroundColor(Palette.green)
                    Text("局域网直连 · 同一 Wi-Fi 自动发现同频道设备")
                        .font(.system(size: 12))
                        .foregroundColor(Palette.dim)
                    Spacer()
                }
            }
            if let err = engine.initError, !err.isEmpty {
                Text(err)
                    .font(.system(size: 12))
                    .foregroundColor(Palette.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if engine.deviceBlocked {
                Text(engine.deviceBlockedReason.isEmpty ? "设备已被管理员遥晕/遥毙，暂停使用" : engine.deviceBlockedReason)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Palette.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let msg = engine.lastTextMessage, !msg.isEmpty {
                Text("\u{6700}\u{8FD1}\u{6587}\u{5B57}\u{FF1A}\(msg)")
                    .font(.system(size: 12))
                    .foregroundColor(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(Palette.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Palette.line, lineWidth: 1))
    }

    private var serverSummary: String {
        if engine.serverHost.isEmpty { return "尚未设置服务器地址 · 点此填写" }
        let pass = engine.roomPass.isEmpty ? "" : " · 口令已设"
        return "服务器 \(engine.serverHost):\(engine.serverPort)\(pass)"
    }

    private var linkText: String {
        switch engine.linkState {
        case .idle:
            return "未连接"
        case .connecting:
            return engine.linkDetail.isEmpty ? "连接中…" : "连接中… \(engine.linkDetail)"
        case .online:
            return "已连接 \(engine.linkDetail)"
        case .error:
            return "未连接：\(engine.linkDetail)"
        }
    }

    private var linkColor: Color {
        switch engine.linkState {
        case .online: return Palette.green
        case .connecting: return Palette.accent
        case .error: return Palette.red
        case .idle: return Palette.dim
        }
    }

    // MARK: Peers

    private var peerCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("在线设备")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Palette.dim)
                Spacer()
                Text("共 \(engine.peers.count + 1) 人")
                    .font(.system(size: 12))
                    .foregroundColor(Palette.dim)
            }
            .padding(.bottom, 4)
            selfRow
            ForEach(engine.peers) { p in
                Divider().overlay(Palette.line)
                peerRow(p)
            }
            if engine.peers.isEmpty {
                Divider().overlay(Palette.line)
                Text(engine.mode == .publicNet
                     ? "同频道暂无其他设备 · 另一台手机填相同服务器地址和频道口令即可互通"
                     : "暂无其他设备 · 同一 Wi-Fi 下打开另一台手机（iOS / 安卓均可）")
                    .font(.system(size: 12))
                    .foregroundColor(Palette.dim)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 10)
            }
        }
        .padding(12)
        .background(Palette.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Palette.line, lineWidth: 1))
    }

    private var selfRow: some View {
        HStack(spacing: 10) {
            Circle().fill(Palette.accent).frame(width: 8, height: 8)
            Text("\(engine.myName)（我）")
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(Palette.text)
            Spacer()
            Text("本机")
                .font(.system(size: 11))
                .foregroundColor(Palette.dim)
        }
        .padding(.vertical, 8)
    }

    private func peerRow(_ p: Peer) -> some View {
        let sameChannel = p.channel == engine.channel
        return Button {
            engine.ringPeer(p.id)
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(sameChannel ? Palette.green : Palette.dim.opacity(0.5))
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 1) {
                    Text(p.name)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(sameChannel ? Palette.text : Palette.dim)
                    if engine.mode == .lan {
                        Text("CH \(p.channel)" + (p.addrText.isEmpty ? "" : " · \(p.addrText)") + (sameChannel ? "" : "（不同频道）"))
                            .font(.system(size: 11))
                            .foregroundColor(Palette.dim)
                    }
                }
                Spacer()
                Text(engine.mode == .publicNet ? "呼叫" : (sameChannel ? "点按呼叫" : ""))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(sameChannel ? Palette.accent : Palette.dim)
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: PTT area

    private var statusText: String {
        if engine.deviceBlocked { return "设备已锁定（遥晕/遥毙）" }
        if engine.isTalking { return "正在发射… 松开结束" }
        if let sp = engine.activeSpeaker, !sp.isEmpty { return "\(sp) 正在讲话" }
        return "按住下方按钮开始讲话"
    }

    private var statusColor: Color {
        if engine.deviceBlocked { return Palette.red }
        if engine.isTalking { return Palette.accent }
        if engine.activeSpeaker != nil { return Palette.green }
        return Palette.dim
    }

    private var pttArea: some View {
        VStack(spacing: 10) {
            Text(statusText)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(statusColor)
            if let notice = engine.notice, !notice.isEmpty {
                Text(notice)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.55))
                    .clipShape(Capsule())
            }
            ZStack {
                Circle()
                    .fill(engine.isTalking ? Palette.accent : Color(hex: 0xE8640A))
                    .frame(width: 132, height: 132)
                    .shadow(color: Palette.accent.opacity(engine.isTalking ? 0.55 : 0.25),
                            radius: engine.isTalking ? 22 : 10, y: 4)
                Circle()
                    .stroke(Color.white.opacity(0.35), lineWidth: 3)
                    .frame(width: 116, height: 116)
                VStack(spacing: 4) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundColor(.white)
                    Text(engine.isTalking ? "松开结束" : "按住讲话")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                }
            }
            .scaleEffect(engine.isTalking ? 0.95 : 1.0)
            .animation(.easeOut(duration: 0.12), value: engine.isTalking)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !pressing {
                            pressing = true
                            let r = engine.startTalk()
                            if r != .ok && r != .starting {
                                pressing = false
                            }
                        }
                    }
                    .onEnded { _ in
                        if pressing {
                            pressing = false
                            engine.stopTalk()
                        }
                    }
            )
            .accessibilityLabel("按住讲话")

            Button {
                engine.ringAll()
            } label: {
                Label("呼叫频道", systemImage: "bell.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Palette.text)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Palette.card2)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Palette.line, lineWidth: 1))
            }
            .buttonStyle(.plain)

            Text(engine.mode == .publicNet
                 ? "公网模式：跨网络互通 · 同频道同口令即可对讲 · 按住讲话，松开收听"
                 : "同一 Wi-Fi 下自动发现同频道设备 · 按住讲话，松开即可收听")
                .font(.system(size: 11))
                .foregroundColor(Palette.dim)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
        }
        .padding(.top, 8)
        .background(Palette.bg)
    }
}

// MARK: - Server settings sheet

struct ServerSettingsView: View {
    @ObservedObject var engine: WalkieEngine
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var portText = "\(PublicLink.defaultPort)"
    @State private var pass = ""
    @State private var errorText: String? = nil

    var body: some View {
        NavigationStack {
            Form {
                Section(header: Text("公网中继服务器")) {
                    TextField("服务器地址（IP 或 IP:端口）", text: $address)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                    TextField("端口（默认 47820）", text: $portText)
                        .keyboardType(.numberPad)
                    TextField("频道口令（可留空，同频道需一致）", text: $pass)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                }
                Section(header: Text("位置共享"), footer: Text("开启后，公网模式下每 30 秒向服务器上报一次位置，调度台可在地图/成员表中查看并回放轨迹。首次开启会请求定位权限。")) {
                    Toggle("共享位置给调度台", isOn: Binding(get: { engine.locationEnabled }, set: { engine.setLocationEnabled($0) }))
                }
                Section(footer: Text("先在云服务器上按《公网部署指南》启动 server.js，并在防火墙/安全组放行对应 TCP 端口。App 与服务器之间为 TLS 加密，首次连接会记录服务器证书 SHA-256 指纹，之后证书变化会拒绝连接。")) {
                    Button("保存并连接") { save() }
                        .font(.system(size: 16, weight: .semibold))
                }
                if let e = errorText, !e.isEmpty {
                    Section {
                        Text(e).foregroundColor(.red).font(.footnote)
                    }
                }
            }
            .navigationTitle("公网设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .onAppear {
            if !engine.serverHost.isEmpty {
                address = "\(engine.serverHost):\(engine.serverPort)"
            }
            portText = "\(engine.serverPort)"
            pass = engine.roomPass
        }
    }

    private func save() {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            errorText = "请填写服务器地址，例如 106.54.188.229:47820"
            return
        }
        var host = raw
        var port = Int(portText.trimmingCharacters(in: .whitespaces)) ?? engine.serverPort
        if let idx = raw.lastIndex(of: ":") {
            let maybeHost = String(raw[..<idx])
            let maybePort = String(raw[raw.index(after: idx)...])
            if let p = Int(maybePort), p > 0, p <= 65535 {
                host = maybeHost
                port = p
            }
        }
        host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.isEmpty {
            errorText = "服务器地址不完整"
            return
        }
        if port <= 0 || port > 65535 {
            errorText = "端口需在 1–65535 之间"
            return
        }
        engine.setServer(host: host, port: port, pass: pass)
        dismiss()
    }
}
