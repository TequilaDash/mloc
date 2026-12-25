import Foundation

/// 一次版本更新的说明。
struct ReleaseNote {
    struct Highlight: Identifiable {
        let symbol: String
        let title: String
        let detail: String

        var id: String { title }
    }

    let version: String
    let build: String
    let summary: String
    let highlights: [Highlight]

    /// 用于判断用户是否已经看过该版本的说明。
    var identifier: String {
        version + "(" + build + ")"
    }
}

/// 版本更新说明。
///
/// 每次发版时替换 `current`，并同步递增工程里的版本号与构建号——
/// 标识符由两者拼成，版本号不变则升级后不会再次弹出。
/// 用户升级后首次打开应用会自动看到一次，之后不再打扰。
enum ReleaseNotes {
    static let current = ReleaseNote(
        version: "1.5",
        build: "44",
        summary: "免 VPN 版（novpn）：彻底去掉本机隧道扩展和对 LocalDevVPN / 网络扩展的依赖，改用 ldprobe 的本机 IPv4 直连方式访问本机配对服务。",
        highlights: [
            ReleaseNote.Highlight(
                symbol: "wifi",
                title: "不再需要 VPN 或隧道扩展",
                detail: "移除 WlocTunnel 网络扩展与 Go MITM 代理，不需要 packet-tunnel-provider / allow-vpn 权限，免费 Apple ID 自签也能完整使用，也不再和其他 VPN 冲突。"
            ),
            ReleaseNote.Highlight(
                symbol: "network",
                title: "ldprobe 式本机直连",
                detail: "连接本机配对服务时改用 AF_INET6 + IPV6_V6ONLY=0 + IPV6_BOUND_IF=lo0，并绑定本机 IPv4 映射地址。需要连接 Wi‑Fi，或在蜂窝网络下开启个人热点；纯蜂窝或飞行模式下不可用。"
            ),
            ReleaseNote.Highlight(
                symbol: "iphone.and.arrow.forward",
                title: "配对与虚拟外设保留",
                detail: "设备端配对、RPPairing 文件导入、Remote Pairing / RSD 位置模拟，以及 MFi 凭证的虚拟外设注入都照常可用。"
            ),
            ReleaseNote.Highlight(
                symbol: "point.forward.to.point.capsulepath",
                title: "设置页精简",
                detail: "移除「本机隧道」「隧道来源」「移动数据引导」等入口；连接状态页改为显示免 VPN 直连的可达性检查结果。"
            ),
        ]
    )
}
