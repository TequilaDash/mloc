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
        version: "1.5.1",
        build: "45",
        summary: "免 VPN 版（novpn）诊断修正：明确 remoted 拒绝本机地址直连的失败原因，不再误导用户重复配对。",
        highlights: [
            ReleaseNote.Highlight(
                symbol: "exclamationmark.triangle.fill",
                title: "重要：RemotePairing 不支持免 VPN 直连",
                detail: "iOS 17+ 的 remotepairingdeviced 只接受经回环隧道反射（10.7.0.1）到达的连接；ldprobe 直连到达的是设备自身地址，会被直接重置。配对记录未失效，重配无效。请使用带隧道的版本，或配置 MFi 凭据走虚拟外设。"
            ),
            ReleaseNote.Highlight(
                symbol: "stethoscope",
                title: "更清楚的失败诊断",
                detail: "握手失败时显示 local/peer 地址与底层 errno；并移除了会落到 127.0.0.1 的回退连接，避免触发 remoted 限流或卡死状态机。"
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
