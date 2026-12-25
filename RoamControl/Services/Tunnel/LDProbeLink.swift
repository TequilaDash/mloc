import Darwin
import Foundation

/// ldprobe 免回环传输在 Swift 侧的地址工具。
///
/// 参考 zhosix/ldprobe 的 poc/LDProbe/ProbeApp.swift（AGPL-3.0）：沙箱应用只要本机存在
/// 「非回环、非点对点、可本地投递」的 IPv4 接口（Wi‑Fi `en0` 或个人热点 `bridge100`
/// 172.20.10.1/28），就能通过 Rust 侧的双栈 lo0 socket 访问本机的配对与定位服务，
/// 不需要回环 VPN，也不需要隧道扩展。纯蜂窝（`pdp_ip0` 为点对点）或飞行模式下没有
/// 可用接口，此时返回空列表并由调用方给出明确提示。
enum LDProbeLink {
    static let noInterfaceMessage = "未找到可用的本地网络接口。免 VPN 模式需要连接 Wi‑Fi，或在蜂窝网络下开启个人热点（会创建 172.20.10.1 的本地网桥）。"

    /// 按优先级返回可用于回环投递的本机 IPv4：en0 优先，其次 bridge100，再到其他符合条件的接口。
    static func localIPv4Candidates() -> [String] {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
        defer { freeifaddrs(ifap) }

        var en0: String?
        var bridge: String?
        var others: [String] = []

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let pointer = cursor {
            let ifa = pointer.pointee
            cursor = ifa.ifa_next

            guard let addr = ifa.ifa_addr, Int32(addr.pointee.sa_family) == AF_INET else { continue }
            let flags = Int32(bitPattern: ifa.ifa_flags)
            guard flags & IFF_UP != 0 else { continue }
            guard flags & IFF_LOOPBACK == 0 else { continue }
            guard flags & IFF_POINTOPOINT == 0 else { continue }

            let name = String(cString: ifa.ifa_name)
            if name.hasPrefix("pdp_ip") || name.hasPrefix("lo") || name.hasPrefix("utun") || name.hasPrefix("ipsec") {
                continue
            }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ip = String(cString: host)
            if ip.hasPrefix("127.") || ip.hasPrefix("169.254.") || ip == "0.0.0.0" { continue }

            if name == "en0" {
                if en0 == nil { en0 = ip }
            } else if name == "bridge100" {
                if bridge == nil { bridge = ip }
            } else if !others.contains(ip) {
                others.append(ip)
            }
        }

        var list: [String] = []
        if let en0 { list.append(en0) }
        if let bridge, !list.contains(bridge) { list.append(bridge) }
        for ip in others where !list.contains(ip) { list.append(ip) }
        return list
    }

    static var preferredLocalIPv4: String? {
        localIPv4Candidates().first
    }
}
