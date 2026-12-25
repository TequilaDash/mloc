<p align="center">
  <img src="Design/wloc-icon.png" width="128" height="128" alt="MLoc novpn">
</p>

<h1 align="center">MLoc（novpn 免 VPN 分支）</h1>

<p align="center">模拟本机定位，供 App 开发与测试使用。<br>仅用于你自己拥有并控制的设备。</p>

## ⚠️ 重要限制（1.5.1 起明确）

`ldprobe` 的免回环直连**只能访问 `lockdownd` 62078 的未鉴权查询**，**无法完成配对的 RemotePairing 位置模拟**：

- iOS 17+ 的 `remotepairingdeviced`（remoted）只接受经回环隧道反射（如 `10.7.0.1`）到达的连接，会主动重置来自设备自身地址（回环 / 本机 Wi‑Fi IPv4）的配对握手（TCP 能连上，发出 `RPPairing` 握手帧即被 RST/EOF）。
- 所以本分支的「免配对记录 + 配对后 DVT 位置模拟」路径在真机上会报错 `remoted 拒绝了这次会话握手`。**配对记录并未失效，重新配对没有用**，反复重试还可能触发 remoted 约 30 分钟限流，甚至卡死其状态机（需开关开发者模式恢复）。
- 可用的免 VPN 路径只有：① 配置 MFi‑v3 凭据后走「虚拟外设」路径（不需要配对/隧道，iOS ≤ 27.3.1）；② 带隧道的版本（主线 v1.4 的 gs‑loc MITM + 隧道，或 v1.3 的配对 + 隧道）。
- 本分支保留的价值：作为「免 VPN 时本机 62078 可达性 / 连接诊断」与虚拟外设路径的基础。

## 这个分支改了什么

`novpn` 分支把定位链路从「本机回环 VPN 隧道 + Network Extension 扩展」改成了 **ldprobe 式的免回环直连**：

- **彻底移除** `WlocTunnel.appex`（Network Extension）、`TunnelShared`、Go 写的 gs-loc MITM 代理（`WLocMitmGo` / `libwloc_mitm.a`）以及所有隧道管理代码（`TunnelProvider`、`LocalTunnelController`、`LocalTunnelView`、`TunnelIntents`、`MobileDataGuidanceView`、`codemagic.yaml`）。
- **不再需要** `packet-tunnel-provider` / `allow-vpn` 等任何 entitlements，**免费 Apple ID 自签即可**；不再与其它 VPN（Surge / ClashMi / Shadowrocket 等）抢占槽位，也不需要安装 LocalDevVPN。
- **连接路径**：Rust 配对引擎（`Native/RoamPairingFFI/src/ldprobe.rs`）在发起每条 TCP 连接时，改用 `AF_INET6` + `IPV6_V6ONLY=0` + `IPV6_BOUND_IF=lo0`，绑定本机 IPv4 的映射地址 `::ffff:<本机 IPv4>`，连接 `::ffff:<本机 IPv4>`。这条路径能通过沙盒访问本机 `lockdownd` 62078 的未鉴权查询，但 remoted 会重置来自自身地址的 RemotePairing 握手（见上方重要限制）。
- **前提条件**：设备上必须存在「非回环、非点对点」的可本地投递 IPv4 接口。
  - ✅ **连接 Wi‑Fi**（`en0` 获得局域网地址）
  - ✅ **蜂窝网络下开启个人热点**（系统创建 `bridge100`，通常是 `172.20.10.1/28`）
  - ❌ 纯蜂窝（`pdp_ip0` 是点对点接口）或飞行模式下没有可用接口，应用会给出明确提示（`LDProbeLink.noInterfaceMessage`）。
- **保留的功能**：设备端配对（无码 / 配对码）、RPPairing 文件导入导出、实时活动、路线与摇杆界面；**免 VPN 实际可用的定位路径只有虚拟外设（需 MFi 凭据，iOS ≤ 27.3.1）**。配对后的 Remote Pairing / DVT 代码仍保留，但需要隧道才能工作。
- **不保证**：`ldprobe` 属于研究性利用路径，苹果可能在未来 iOS 版本修补（社区在 iOS 27.2 上观测到 62078 端口的 `QueryType` 连接会被 `ECONNRESET`，而 RSD 端口可达）。能否连接以真机实测为准；失败时连接状态页会说明原因。

## 致谢

- [Roam Control](https://github.com/seanhowarthdev/Roam-Control)（MIT）：基础工程
- [idevice](https://github.com/jkcoxson/idevice)（MIT）：设备配对与定位模拟
- [ldprobe](https://github.com/zhosix/ldprobe)（AGPL-3.0）：免回环 / 免 VPN 的本机 IPv4 直连探测思路与 socket 参数，许可原文见 [ThirdParty/ldprobe-LICENSE.txt](ThirdParty/ldprobe-LICENSE.txt)
- [Reloc](https://github.com/Reukix/Reloc)（AGPL-3.0）：虚拟外设定位注入的核心代码，思路参考 [huami1314/Reloc](https://github.com/huami1314/Reloc)；[reloc-ldprobe](https://github.com/muktsoen/reloc-ldprobe-test) 的 `RLTLSSocket.m` 补丁也做了参考
- [accessory-location](https://github.com/aur3l14no/accessory-location)（GPL-3.0）：NMEA 语句生成
- [Locus](https://github.com/ChrisMack32/Locus)（MIT）：摇杆、GPX、手绘路径的设计思路
- [Open-Meteo](https://open-meteo.com/)：天气数据（CC BY 4.0）
- [OpenStreetMap](https://www.openstreetmap.org/copyright)：地名数据（ODbL）
- [Rios_vv](https://t.me/Rios_vv)：配套快捷指令

## 构建

环境要求：macOS、Xcode（优先 27；CI 实际用 Xcode 26.6 / iOS 26.5 SDK 并通过 `IPHONEOS_DEPLOYMENT_TARGET` 覆盖为 26.0 构建成功）、Rust（rustup）。

```bash
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
export DEVELOPER_DIR="$(xcode-select -p)"
zsh scripts/build-pairing-engine.sh      # 生成 Frameworks/RoamPairingFFI.xcframework

xcodebuild clean archive \
  -project RoamControl.xcodeproj \
  -scheme RoamControl \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -archivePath "$PWD/build/MLoc.xcarchive" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" CODE_SIGN_ENTITLEMENTS="" DEVELOPMENT_TEAM=""
```

推送 tag（如 `v1.5`）会触发 `.github/workflows/build-novpn.yml`（`runs-on: macos-26-intel`，当前镜像提供 Xcode 26.6 / iOS 26.5 SDK；若存在 Xcode 27 会自动优先选用）：编译 Rust 引擎 → 归档 → 打包未签名 IPA → 上传 Artifact 并发布到 GitHub Release（`MLoc-novpn-1.5-44-unsigned.ipa`）。产物不含任何 entitlements 与隧道扩展；部署目标在 SDK < 27 时自动降为 iOS 26.0（本版 `MinimumOSVersion = 26.0`）。未签名 IPA 请用自己的 Apple 账号通过 SideStore / AltStore / 爱思等工具自签安装。

## 许可

本项目以 **AGPL-3.0** 发布，见 [LICENSE](LICENSE)。

- 基础代码来自 Roam Control，原版权归 Roam Control contributors，按 MIT 许可，见 [ThirdParty/Roam-Control-LICENSE.txt](ThirdParty/Roam-Control-LICENSE.txt)。
- 免回环直连思路与 socket 参数参考 ldprobe（AGPL-3.0），见 [ThirdParty/ldprobe-LICENSE.txt](ThirdParty/ldprobe-LICENSE.txt)。
- NMEA 语句生成移植自 accessory-location，按 GPL-3.0 使用，见 [ThirdParty/GPL-3.0-LICENSE.txt](ThirdParty/GPL-3.0-LICENSE.txt)。
- 其他第三方许可见 [ThirdParty/](ThirdParty/)。
