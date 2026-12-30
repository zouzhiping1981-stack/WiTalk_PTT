import Foundation
import CryptoKit

// MARK: - WiTalk wire protocol v2 (byte-for-byte compatible with the Android app / server.js)
//
// Session key:
//   key = SHA-256("WiTalk-PTT-v2|" + channel + "|" + channelPass)
//   The same shared channel password guards both LAN and the public relay. Packets are
//   authenticated with an 8-byte truncated HMAC-SHA256 over header + payload, and carry
//   a millisecond timestamp so old captures can be rejected (60 s replay window).
//
// Discovery (UDP 47811, UTF-8 text):
//   WTK2|<type>|<id>|<channel>|<tsMs>|<mac16hex>|<name>
//
// Audio / control (UDP 47812 / relay payload, binary, 30-byte header):
//   "WTA2" type id(4) seq(4) channel(1) tsMs(8) mac(8) + payload
//   type: 0 audio, 1 end, 2 ring, 3 JSON notice, 4 JSON text, 5 private voice, 6 private end

struct WAnnounce {
    let type: Int        // 0 = announce, 1 = reply, 2 = bye
    let id: Int
    let channel: Int
    let ts: Int64
    let name: String
}

struct WAudioPacket {
    let type: UInt8      // see WProtocol.pkt*
    let id: Int
    let seq: Int         // audio: frame counter; ring: 0 = channel call, 1 = direct call
    let channel: Int
    let ts: Int64
    let payload: Data?   // PCM16 mono 16 kHz (640 bytes) or control JSON payload
}

enum WProtocol {
    static let appVersionName = "2.7.0"
    static let appVersionCode = 14

    static let discoveryPort: UInt16 = 47811
    static let audioPort: UInt16 = 47812

    static let pktAudio: UInt8 = 0
    static let pktEnd: UInt8 = 1
    static let pktRing: UInt8 = 2
    static let pktNotice: UInt8 = 3
    static let pktText: UInt8 = 4
    static let pktPvoice: UInt8 = 5
    static let pktPend: UInt8 = 6

    static let maxCtrlPayload = 512
    static let maxRingPayload = 160
    static let pvoicePayload = 644
    static let maxTextChars = 100
    static let dispatchId = 0x7FFFFFFF

    static let sampleRate: Double = 16000
    static let samplesPerFrame = 320
    static let frameBytes = 640
    static let audioHeader = 30

    static let minChannel = 1
    static let maxChannel = 8
    static let maxNameChars = 16
    static let minPassChars = 4
    static let maxPassChars = 64
    static let replayWindowMs: Int64 = 60_000

    static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    // MARK: Crypto

    private static func sha256Data(_ text: String) -> Data {
        Data(SHA256.hash(data: Data(text.utf8)))
    }

    /// Derive the 32-byte session key from channel number + shared channel password.
    static func deriveKey(channel: Int, pass: String) -> Data {
        sha256Data("WiTalk-PTT-v2|\(channel)|\(pass)")
    }

    /// v3 org mode key (kept for compatibility with server-side org rooms).
    static func deriveKeyOrg(orgId: String, pass: String) -> Data {
        let org = orgId.trimmingCharacters(in: .whitespacesAndNewlines)
        return sha256Data("WiTalk-PTT-v3|\(org)|\(pass)")
    }

    /// HMAC-SHA256 over several byte ranges, truncated to 8 bytes.
    static func hmac8(_ key: Data, _ parts: [Data]) -> Data {
        var h = HMAC<SHA256>(key: SymmetricKey(data: key))
        for p in parts { h.update(data: p) }
        let full = h.finalize()
        return Data(full.prefix(8))
    }

    static func hex(_ raw: Data) -> String {
        raw.map { String(format: "%02x", $0) }.joined()
    }

    private static func constTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        let x = [UInt8](a), y = [UInt8](b)
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }

    // MARK: Helpers

    static func sanitizeName(_ name: String?) -> String {
        guard let name = name else { return "" }
        var out = ""
        for ch in name {
            if ch == "|" {
                out.append(" ")
                continue
            }
            if let ascii = ch.asciiValue, ascii < 0x20 || ascii == 0x7F {
                out.append(" ")
                continue
            }
            var bad = false
            for sc in ch.unicodeScalars {
                switch sc.properties.generalCategory {
                case .format, .control, .lineSeparator, .paragraphSeparator:
                    bad = true
                default:
                    break
                }
                if bad { break }
            }
            if bad { out.append(" ") } else { out.append(ch) }
        }
        var s = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count > maxNameChars { s = String(s.prefix(maxNameChars)) }
        return s
    }

    // MARK: Discovery (WTK2)

    static func packAnnounce(type: Int, id: Int, channel: Int, name: String, tsMs: Int64, key: Data) -> Data {
        var safe = sanitizeName(name)
        if safe.isEmpty { safe = "Radio" }
        let signed = "WTK2|\(type)|\(id)|\(channel)|\(tsMs)|\(safe)"
        let macHex = hex(hmac8(key, [Data(signed.utf8)]))
        let full = "WTK2|\(type)|\(id)|\(channel)|\(tsMs)|\(macHex)|\(safe)"
        return Data(full.utf8)
    }

    static func parseAnnounce(_ data: Data, key: Data, nowMs: Int64) -> WAnnounce? {
        guard data.count >= 24 && data.count <= 320 else { return nil }
        guard let s = String(data: data, encoding: .utf8), s.hasPrefix("WTK2|") else { return nil }
        let parts = s.split(separator: "|", maxSplits: 6, omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 6 else { return nil }
        let trim = CharacterSet.whitespacesAndNewlines
        guard let type = Int(parts[1].trimmingCharacters(in: trim)),
              let id = Int(parts[2].trimmingCharacters(in: trim)),
              let channel = Int(parts[3].trimmingCharacters(in: trim)),
              let ts = Int64(parts[4].trimmingCharacters(in: trim)) else { return nil }
        let macHex = parts[5].trimmingCharacters(in: trim).lowercased()
        let rawName = parts.count >= 7 ? parts[6] : ""
        if type < 0 || type > 2 { return nil }
        if channel < minChannel || channel > maxChannel { return nil }
        if id == 0 { return nil }
        if macHex.count != 16 { return nil }
        let skew = nowMs - ts
        if skew < -replayWindowMs || skew > replayWindowMs { return nil }
        let signed = "WTK2|\(type)|\(id)|\(channel)|\(ts)|\(rawName)"
        let expect = hex(hmac8(key, [Data(signed.utf8)]))
        if !constTimeEqual(Data(expect.utf8), Data(macHex.utf8)) { return nil }
        let nm = sanitizeName(rawName)
        return WAnnounce(type: type, id: id, channel: channel, ts: ts, name: nm.isEmpty ? "Radio" : nm)
    }

    // MARK: Audio / control (WTA2)

    static func packAudio(type: UInt8, id: Int, seq: Int, channel: Int, payload: Data?,
                          tsMs: Int64? = nil, key: Data? = nil) -> Data {
        let ts = tsMs ?? nowMs()
        let n = payload?.count ?? 0
        var out = Data(capacity: audioHeader + n)
        out.append(contentsOf: [0x57, 0x54, 0x41, 0x32])   // "WTA2"
        out.append(type)
        let uid = UInt32(truncatingIfNeeded: id)
        out.append(contentsOf: [
            UInt8((uid >> 24) & 0xFF), UInt8((uid >> 16) & 0xFF),
            UInt8((uid >> 8) & 0xFF), UInt8(uid & 0xFF)
        ])
        let useq = UInt32(truncatingIfNeeded: seq)
        out.append(contentsOf: [
            UInt8((useq >> 24) & 0xFF), UInt8((useq >> 16) & 0xFF),
            UInt8((useq >> 8) & 0xFF), UInt8(useq & 0xFF)
        ])
        out.append(UInt8(truncatingIfNeeded: channel))
        let uts = UInt64(bitPattern: ts)
        for i in 0..<8 {
            out.append(UInt8((uts >> UInt64(56 - i * 8)) & 0xFF))
        }
        if n > 0, let p = payload {
            out.append(p.prefix(n))
        }
        if let k = key {
            let tag = hmac8(k, [Data(out.prefix(22)), Data(out.dropFirst(audioHeader))])
            out.replaceSubrange(22..<30, with: tag)
        }
        return out
    }

    static func parseAudio(_ data: Data, key: Data, nowMs: Int64) -> WAudioPacket? {
        let b = [UInt8](data)
        guard b.count >= audioHeader else { return nil }
        guard b[0] == 0x57, b[1] == 0x54, b[2] == 0x41, b[3] == 0x32 else { return nil }
        let type = b[4]
        guard type <= pktPend else { return nil }
        let id = (Int(b[5]) << 24) | (Int(b[6]) << 16) | (Int(b[7]) << 8) | Int(b[8])
        let seq = (Int(b[9]) << 24) | (Int(b[10]) << 16) | (Int(b[11]) << 8) | Int(b[12])
        let channel = Int(b[13])
        var uts: UInt64 = 0
        for i in 0..<8 {
            uts = (uts << 8) | UInt64(b[14 + i])
        }
        if uts > UInt64(Int64.max) { return nil }
        let ts = Int64(uts)
        if id == 0 { return nil }
        if channel < minChannel || channel > maxChannel { return nil }
        let skew = nowMs - ts
        if skew < -replayWindowMs || skew > replayWindowMs { return nil }
        let plen = b.count - audioHeader
        if type == pktAudio {
            if plen != frameBytes { return nil }
        } else if type == pktEnd {
            if plen != 0 { return nil }
        } else if type == pktRing {
            if plen != 0 && (plen < 2 || plen > maxRingPayload) { return nil }
        } else if type == pktNotice || type == pktText {
            if plen < 2 || plen > maxCtrlPayload { return nil }
        } else if type == pktPvoice {
            if plen != pvoicePayload { return nil }
        } else if type == pktPend {
            if plen != 4 { return nil }
        } else {
            return nil
        }
        let head = Data(b[0..<22])
        let body = plen > 0 ? Data(b[audioHeader..<b.count]) : Data()
        let expect = hmac8(key, [head, body])
        if !constTimeEqual(expect, Data(b[22..<30])) { return nil }
        var payload: Data? = nil
        if plen > 0 { payload = Data(b[audioHeader...]) }
        return WAudioPacket(type: type, id: id, seq: seq, channel: channel, ts: ts, payload: payload)
    }
}
