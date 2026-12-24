import Foundation
import Darwin

// MARK: - Small BSD UDP helpers (used for LAN discovery + LAN voice)

func wtCreateUDPSocket() -> Int32 {
    return socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
}

func wtSetIntOption(_ fd: Int32, _ level: Int32, _ name: Int32, _ value: Int32) {
    var v = value
    _ = setsockopt(fd, level, name, &v, socklen_t(MemoryLayout<Int32>.size))
}

func wtBindUDP(_ fd: Int32, port: UInt16) -> Bool {
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: INADDR_ANY)
    let r = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    return r == 0
}

func wtSendUDP(_ fd: Int32, data: Data, addr: UInt32, port: UInt16) {
    guard fd >= 0, !data.isEmpty else { return }
    var sa = sockaddr_in()
    sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    sa.sin_family = sa_family_t(AF_INET)
    sa.sin_port = port.bigEndian
    sa.sin_addr = in_addr(s_addr: addr)
    _ = data.withUnsafeBytes { raw in
        withUnsafePointer(to: &sa) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                sendto(fd, raw.baseAddress, raw.count, 0, sock, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
}

/// Returns bytes received, or <= 0 on error / closed socket.
func wtRecvUDP(_ fd: Int32, buffer: inout [UInt8], fromAddr: inout UInt32, fromPort: inout UInt16) -> Int {
    var from = sockaddr_in()
    var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    let n = buffer.withUnsafeMutableBytes { raw in
        withUnsafeMutablePointer(to: &from) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                recvfrom(fd, raw.baseAddress, raw.count, 0, sa, &fromLen)
            }
        }
    }
    if n > 0 {
        fromAddr = from.sin_addr.s_addr
        fromPort = UInt16(bigEndian: from.sin_port)
    }
    return n
}

/// 255.255.255.255 plus every IPv4 interface broadcast address (same idea as Android getBroadcastAddresses()).
func wtBroadcastAddresses() -> [UInt32] {
    var out: [UInt32] = [0xFFFFFFFF]
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return out }
    defer { freeifaddrs(list) }
    var cur: UnsafeMutablePointer<ifaddrs>? = first
    while let p = cur {
        let flags = Int32(p.pointee.ifa_flags)
        if (flags & IFF_UP) != 0 && (flags & IFF_BROADCAST) != 0 && (flags & IFF_LOOPBACK) == 0,
           let baddr = p.pointee.ifa_broadaddr {
            if baddr.pointee.sa_family == sa_family_t(AF_INET) {
                let sin = baddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let a = sin.sin_addr.s_addr
                if a != 0 && !out.contains(a) {
                    out.append(a)
                }
            }
        }
        cur = p.pointee.ifa_next
    }
    return out
}

func wtIPString(_ addr: UInt32) -> String {
    var a = addr
    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    _ = withUnsafePointer(to: &a) { ptr in
        inet_ntop(AF_INET, ptr, &buf, socklen_t(INET_ADDRSTRLEN))
    }
    return String(cString: buf)
}
