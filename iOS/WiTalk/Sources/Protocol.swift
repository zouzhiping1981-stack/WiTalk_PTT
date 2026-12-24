import Foundation

// MARK: - WiTalk wire protocol (byte-for-byte compatible with the Android app / server.js)

struct WAnnounce {
    let type: Int        // 0 = announce, 1 = reply, 2 = bye
    let id: Int
    let channel: Int
    let name: String
}

struct WAudioPacket {
    let type: UInt8      // 0 = audio, 1 = end, 2 = ring
    let id: Int
    let seq: Int         // audio: frame counter; ring: 0 = channel call, 1 = direct call
    let channel: Int
    let payload: Data?   // PCM16 mono 16 kHz, usually 640 bytes (20 ms)
}

enum WProtocol {
    static let discoveryPort: UInt16 = 47811
    static let audioPort: UInt16 = 47812

    static let pktAudio: UInt8 = 0
    static let pktEnd: UInt8 = 1
    static let pktRing: UInt8 = 2

    static let sampleRate: Double = 16000
    static let samplesPerFrame = 320
    static let frameBytes = 640
    static let audioHeader = 14

    static let minChannel = 1
    static let maxChannel = 8
    static let maxNameChars = 16

    static func sanitizeName(_ raw: String?) -> String {
        guard let raw = raw else { return "" }
        var s = raw
            .replacingOccurrences(of: "|", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count > maxNameChars {
            s = String(s.prefix(maxNameChars))
        }
        return s
    }

    static func packAnnounce(type: Int, id: Int, channel: Int, name: String) -> Data {
        var safe = sanitizeName(name)
        if safe.isEmpty { safe = "Radio" }
        return Data("WTK1|\(type)|\(id)|\(channel)|\(safe)".utf8)
    }

    static func parseAnnounce(_ data: Data) -> WAnnounce? {
        guard data.count >= 8 && data.count <= 256 else { return nil }
        guard let s = String(data: data, encoding: .utf8), s.hasPrefix("WTK1|") else { return nil }
        let parts = s.split(separator: "|", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 4 else { return nil }
        let trimSet = CharacterSet.whitespacesAndNewlines
        guard let type = Int(parts[1].trimmingCharacters(in: trimSet)),
              let id = Int(parts[2].trimmingCharacters(in: trimSet)),
              let channel = Int(parts[3].trimmingCharacters(in: trimSet)) else { return nil }
        if type < 0 || type > 2 { return nil }
        if channel < minChannel || channel > maxChannel { return nil }
        if id == 0 { return nil }
        var name = parts.count >= 5 ? parts[4].trimmingCharacters(in: trimSet) : ""
        if name.count > maxNameChars { name = String(name.prefix(maxNameChars)) }
        if name.isEmpty { name = "Radio" }
        return WAnnounce(type: type, id: id, channel: channel, name: name)
    }

    static func packAudio(type: UInt8, id: Int, seq: Int, channel: Int, payload: Data?) -> Data {
        let n = payload?.count ?? 0
        var out = Data(capacity: audioHeader + n)
        out.append(contentsOf: [0x57, 0x54, 0x41, 0x31])   // "WTA1"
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
        if let p = payload, n > 0 {
            out.append(p.prefix(n))
        }
        return out
    }

    static func parseAudio(_ data: Data) -> WAudioPacket? {
        guard data.count >= audioHeader else { return nil }
        let b = [UInt8](data)
        guard b[0] == 0x57, b[1] == 0x54, b[2] == 0x41, b[3] == 0x31 else { return nil }
        let type = b[4]
        guard type == pktAudio || type == pktEnd || type == pktRing else { return nil }
        let id = (Int(b[5]) << 24) | (Int(b[6]) << 16) | (Int(b[7]) << 8) | Int(b[8])
        let seq = (Int(b[9]) << 24) | (Int(b[10]) << 16) | (Int(b[11]) << 8) | Int(b[12])
        let channel = Int(b[13])
        if id == 0 { return nil }
        if channel < minChannel || channel > maxChannel { return nil }
        var payload: Data? = nil
        if type == pktAudio {
            let plen = b.count - audioHeader
            if plen <= 0 || plen > 1280 { return nil }
            payload = Data(b[audioHeader...])
        }
        return WAudioPacket(type: type, id: id, seq: seq, channel: channel, payload: payload)
    }
}
