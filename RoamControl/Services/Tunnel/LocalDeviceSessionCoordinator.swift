import CoreLocation
import Foundation
import Network
import Observation
import RoamPairingFFI
import UIKit

enum DeviceSessionPhase: Equatable {
    case idle
    case discovering
    case connecting
    case active(LocationTarget)
    case stopping
    case failed(String)
}

enum ActiveLocationUpdateResult: Equatable {
    case unavailable
    case updated
    case failed
}

@MainActor
@Observable
final class LocalDeviceSessionCoordinator: NSObject {
    private struct PendingSession {
        let pairingRecord: Data
        let target: LocationTarget
    }

    private struct RemotePairingService: Sendable {
        let port: UInt16
        let identifier: String
        let authTag: String
        /// 设备解析出的全部对端地址，掉线时逐个切换（仅保留 IPv4）。
        var addresses: [String] = []
    }

    /// 从 Bonjour 解析结果取出全部数值 IP（IPv4/IPv6）。
    private static func peerAddresses(from service: NetService) -> [String] {
        var result: [String] = []
        for data in service.addresses ?? [] {
            let ip: String? = data.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return nil }
                let sa = base.assumingMemoryBound(to: sockaddr.self)
                let family = sa.pointee.sa_family
                guard family == sa_family_t(AF_INET) || family == sa_family_t(AF_INET6) else {
                    return nil
                }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(
                    sa, socklen_t(data.count), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST
                ) == 0 else { return nil }
                return String(cString: host)
            }
            // 跳过带 scope 的链路本地 IPv6（含 "%"）：原生层按 IpAddr 解析，带 scope 会被拒。
            if let ip, !ip.isEmpty, !ip.contains("%"), !result.contains(ip) {
                result.append(ip)
            }
        }
        return result
    }

    /// 本次会话按顺序尝试的对端地址。
    ///
    /// 免 VPN 模式下不再需要 10.7.0.1 回环隧道：首选本机可用于回环投递的 IPv4
    /// （Wi‑Fi en0，其次个人热点 bridge100），由 Rust 侧的 ldprobe 双栈 lo0 socket 连接；
    /// 其后附带 Bonjour 解析出的其他 IPv4 作备用。相机等应用杀掉当前连接时换下一个恢复。
    private var candidatePeerAddresses: [String] {
        var list = LDProbeLink.localIPv4Candidates()
        if list.isEmpty, let fallback = resolvedService?.addresses.first {
            list.append(fallback)
        }
        for addr in resolvedService?.addresses ?? [] where !list.contains(addr) {
            if !addr.contains(":") {
                list.append(addr)
            }
        }
        return list
    }

    private var preferredPeerAddress: String {
        LDProbeLink.preferredLocalIPv4 ?? resolvedService?.addresses.first ?? "127.0.0.1"
    }

    private(set) var phase: DeviceSessionPhase = .idle {
        didSet {
            onPhaseChange?(phase)
        }
    }

    var onPhaseChange: ((DeviceSessionPhase) -> Void)?

    private let browser = NetServiceBrowser()
    private let serviceProbeQueue = DispatchQueue(
        label: "com.huami.mloc.service-probe",
        qos: .userInitiated
    )
    private var discoveredServices: [NetService] = []
    private var discoveryTimeout: Task<Void, Never>?
    private var pendingSession: PendingSession?
    private var resolvedService: RemotePairingService?
    private var sawNonMatchingService = false
    private var isDiscoveringServices = false
    private var serviceProbeConnection: NWConnection?
    private var serviceProbeTimeout: Task<Void, Never>?
    private var serviceProbeRetryTask: Task<Void, Never>?
    private var serviceProbeAttemptCount = 0

    private var activeSession: OpaquePointer?
    private var activeRunIdentifier: UUID?
    /// 下发坐标时施加的随机扰动半径，单位为米。0 表示关闭。
    var jitterRadiusMetres: Double = 0
    /// 虚拟外设路径（CoreAccessories iAP2，无需配对记录）。
    var mfiSigner: RLMFiSigner?
    /// 虚拟外设认证通过后是否请求导航级定位（更耗电）。下次开始模拟时生效。
    var keepsNavigationSubscription = false
    private var accessorySession: AccessoryLocationSession?
    /// 虚拟外设认证通过后开启导航级定位订阅，让 locationd 向外设请求 GPS（0xFFFA）。
    /// 保活只用 3 公里精度，不会触发这一步。
    private let navigationSubscription = LiveCoreLocationMonitor()

    /// 普通后台任务，位置会话期间兜底维持约三十秒（主保活是 BackgroundKeepAlive）。
    private var legacyBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var workerIsRunning = false
    /// 位置会话活着时是否占着后台保活（静态、移动都占，避免切到相机等应用时被挂起）。
    private var holdsBackgroundKeepAlive = false
    /// 相机等应用会短暂占用 GPS，把 DVT 模拟会话顶断；掉线后自动重连的计数与任务。
    private var locationReconnectAttempts = 0
    private var locationReconnectTask: Task<Void, Never>?
    private static let maxLocationReconnectAttempts = 30
    /// 当前使用的对端地址在候选列表中的下标（0 = 本机首选 IPv4）。
    private var resolvedPeerAddressIndex = 0
    private var cancellationRequested = false
    private var pendingFailureMessage: String?

    override init() {
        super.init()
        browser.delegate = self
        browser.includesPeerToPeer = true
    }

    var isBusy: Bool {
        switch phase {
        case .discovering, .connecting, .stopping:
            true
        case .idle, .active, .failed:
            false
        }
    }

    func start(pairingRecord: Data, target: LocationTarget) {
        guard !workerIsRunning, !isBusy else { return }

#if targetEnvironment(simulator)
        phase = .failed("启动位置会话需要真机 iPhone。")
#else
        cancellationRequested = false
        pendingFailureMessage = nil
        pendingSession = PendingSession(pairingRecord: pairingRecord, target: target)
        resolvedService = nil
        phase = .discovering
        routeStartupForCurrentNetwork()
#endif
    }

    /// 通过 CoreAccessories 虚拟外设发送位置，无需配对记录或 VPN。
    func startVirtual(target: LocationTarget) {
        guard !workerIsRunning, !isBusy else { return }
        guard let mfiSigner else {
            phase = .failed("MFi 凭证未加载，无法启动虚拟外设通道。")
            return
        }
#if targetEnvironment(simulator)
        phase = .failed("启动位置会话需要真机 iPhone。")
#else
        cancellationRequested = false
        pendingFailureMessage = nil

        let converted = CoordinateConverter.coordinateForDevice(
            latitude: target.latitude,
            longitude: target.longitude
        )
        let deviceCoordinate = LocationJitter.apply(
            to: CLLocationCoordinate2D(latitude: converted.latitude, longitude: converted.longitude),
            radiusMetres: jitterRadiusMetres
        )

        pendingSession = PendingSession(pairingRecord: Data(), target: target)
        phase = .connecting
        beginLegacyBackgroundTask()
        acquireBackgroundKeepAlive()

        let session = AccessoryLocationSession(
            initialLocation: TargetLocation(
                latitude: deviceCoordinate.latitude,
                longitude: deviceCoordinate.longitude
            ),
            onEvent: { _ in },
            onSnapshot: { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    self?.handleAccessorySnapshot(snapshot, target: target)
                }
            }
        )
        accessorySession = session
        session.startVirtual(mfiSigner: mfiSigner)
#endif
    }

    private func handleAccessorySnapshot(_ snapshot: SessionSnapshot, target: LocationTarget) {
        guard accessorySession != nil else { return }

        if !snapshot.isRunning {
            let wasWorking = workerIsRunning
            accessorySession = nil
            workerIsRunning = false
            navigationSubscription.stop()
            if cancellationRequested {
                cancellationRequested = false
                clearPendingSession()
                phase = .idle
            } else if let err = snapshot.lastError {
                clearPendingSession()
                phase = .failed(err)
            } else {
                clearPendingSession()
                phase = .idle
            }
            finishBackgroundTask(success: true)
            if wasWorking { releaseBackgroundKeepAlive() }
            return
        }

        if snapshot.authenticated, !workerIsRunning {
            workerIsRunning = true
            locationReconnectAttempts = 0
            phase = .active(target)
            if keepsNavigationSubscription {
                navigationSubscription.requestAndStart()
            }
        }
    }

    @discardableResult
    func updateLocation(_ target: LocationTarget) -> ActiveLocationUpdateResult {
        guard workerIsRunning, case .active = phase, let pendingSession else { return .unavailable }

        let converted = CoordinateConverter.coordinateForDevice(
            latitude: target.latitude,
            longitude: target.longitude
        )
        let deviceCoordinate = LocationJitter.apply(
            to: CLLocationCoordinate2D(latitude: converted.latitude, longitude: converted.longitude),
            radiusMetres: jitterRadiusMetres
        )

        // 虚拟外设路径：直接更新坐标盒并唤醒 NMEA 流
        if let accessorySession {
            accessorySession.locationBox.set(
                TargetLocation(latitude: deviceCoordinate.latitude, longitude: deviceCoordinate.longitude)
            )
            accessorySession.notifyLocationUpdated()
            self.pendingSession = PendingSession(pairingRecord: pendingSession.pairingRecord, target: target)
            phase = .active(target)
            return .updated
        }

        guard let activeSession else { return .unavailable }

        guard rc_location_session_update(
            activeSession,
            deviceCoordinate.latitude,
            deviceCoordinate.longitude
        ) == 0 else {
            fail("wloc 无法更新当前位置。")
            return .failed
        }

        self.pendingSession = PendingSession(
            pairingRecord: pendingSession.pairingRecord,
            target: target
        )
        phase = .active(target)
        return .updated
    }

    func appDidBecomeActive() {
        guard pendingSession != nil, !workerIsRunning, phase == .discovering, !isDiscoveringServices else {
            return
        }
        beginDiscovery()
    }

    func stop() {
        locationReconnectTask?.cancel()
        locationReconnectTask = nil
        switch phase {
        case .idle:
            return
        case .discovering:
            cancellationRequested = true
            cleanupDiscovery()
            clearPendingSession()
            phase = .idle
        case .connecting, .active:
            cancellationRequested = true
            phase = .stopping
            if let activeSession {
                rc_location_session_cancel(activeSession)
            } else if let accessorySession {
                accessorySession.stop()
                // 等待 onSnapshot(isRunning:false) 回调收尾，不在此处 nil
            } else {
                // 掉线重连等待期没有活会话可取消（上面已取消重连任务）：直接收尾回 idle，
                // 否则 phase 卡在 .stopping，isBusy 一直为真、start() 被挡，只能靠 reset() 恢复。
                clearPendingSession()
                phase = .idle
            }
        case .stopping:
            break
        case .failed:
            clearPendingSession()
            phase = .idle
        }
    }

    func reset() {
        stop()
        if !workerIsRunning {
            clearPendingSession()
            phase = .idle
        }
    }

    private func beginDiscovery(reportTimeout: Bool = true) {
        cleanupDiscovery()
        sawNonMatchingService = false
        isDiscoveringServices = true
        phase = .discovering
        browser.delegate = self
        browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")

        if reportTimeout {
            discoveryTimeout = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(30))
                guard let self, self.phase == .discovering else { return }
                if self.sawNonMatchingService {
                    self.fail("wloc 发现了已过期的设备广播。请关闭再打开 Wi‑Fi 或热点后重试。")
                } else {
                    self.fail("wloc 找不到这台 iPhone 的配对服务。请确认已配对并处于同一本地网络，且在「设置 › 隐私与安全性 › 本地网络」中允许 wloc。")
                }
            }
        }
    }

    private func resolve(_ service: NetService) {
        service.delegate = self
        service.includesPeerToPeer = true
        service.schedule(in: .main, forMode: .common)
        service.resolve(withTimeout: 8)
        discoveredServices.append(service)
    }

    private func useResolvedService(_ service: NetService) {
        guard phase == .discovering else { return }
        guard service.port > 0, service.port <= Int(UInt16.max) else { return }
        guard
            let txtData = service.txtRecordData(),
            let identifierData = NetService.dictionary(fromTXTRecord: txtData)["identifier"],
            let authTagData = NetService.dictionary(fromTXTRecord: txtData)["authTag"]
        else { return }

        let identifier = String(decoding: identifierData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let authTag = String(decoding: authTagData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty, !authTag.isEmpty else { return }
        guard let pairingRecord = pendingSession?.pairingRecord else { return }

        let matchesPairedDevice = pairingRecord.withUnsafeBytes { recordBytes in
            guard let recordBaseAddress = recordBytes.bindMemory(to: UInt8.self).baseAddress else {
                return false
            }

            return identifier.withCString { serviceIdentifier in
                authTag.withCString { authTag in
                    rc_pairing_record_matches_service(
                        recordBaseAddress,
                        pairingRecord.count,
                        serviceIdentifier,
                        authTag
                    ) == 1
                }
            }
        }

        guard matchesPairedDevice else {
            sawNonMatchingService = true
            service.startMonitoring()
            return
        }

        guard serviceProbeConnection == nil, serviceProbeRetryTask == nil else { return }
        verifyServiceIsReachable(RemotePairingService(
            port: UInt16(service.port),
            identifier: identifier,
            authTag: authTag,
            addresses: Self.peerAddresses(from: service)
        ))
    }

    private func submitLocationTask() {
        guard pendingSession != nil, resolvedService != nil else {
            fail("wloc 无法准备所选位置。")
            return
        }
        phase = .connecting
        // 不用系统的持续处理后台任务（strategy=.fail 到期会在灵动岛显示失败）；
        // 由 CLLocationManager 后台模式（BackgroundKeepAlive）持续保活。
        beginLocationSession()
    }

    private func beginLocationSession() {
        guard phase == .connecting, !workerIsRunning else { return }
        // 主保活是 CLLocationManager 后台模式（BackgroundKeepAlive）；另起一个普通后台任务
        // 兜底约三十秒。不用系统的持续处理任务：strategy=.fail 到期会在灵动岛显示失败。
        beginLegacyBackgroundTask()
        runNativeLocationSession()
    }

    /// 普通后台任务无需在 Info.plist 中声明标识符，可作为持续处理任务不可用时的退路。
    private func beginLegacyBackgroundTask() {
        endLegacyBackgroundTask()
        legacyBackgroundTaskID = UIApplication.shared.beginBackgroundTask(
            withName: "wloc.location"
        ) { [weak self] in
            Task { @MainActor in
                self?.endLegacyBackgroundTask()
            }
        }
    }

    private func endLegacyBackgroundTask() {
        guard legacyBackgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(legacyBackgroundTaskID)
        legacyBackgroundTaskID = .invalid
    }

    private func runNativeLocationSession() {
        guard let pendingSession, let resolvedService else {
            fail("wloc 丢失了位置会话的详细信息。")
            return
        }
        guard let session = rc_location_session_create() else {
            fail("wloc 无法启动其位置引擎。")
            return
        }

        let runIdentifier = UUID()
        activeRunIdentifier = runIdentifier
        activeSession = session
        workerIsRunning = true
        acquireBackgroundKeepAlive()

        let sessionBits = UInt(bitPattern: session)
        let contextBits = UInt(bitPattern: Unmanaged.passRetained(self).toOpaque())
        let pairingRecord = pendingSession.pairingRecord
        let target = pendingSession.target
        let candidates = candidatePeerAddresses
        let peerAddressString = candidates.isEmpty
            ? "127.0.0.1"
            : candidates[min(resolvedPeerAddressIndex, candidates.count - 1)]
        let jitterRadius = jitterRadiusMetres

        DispatchQueue.global(qos: .userInitiated).async {
            guard
                let session = OpaquePointer(bitPattern: sessionBits),
                let context = UnsafeMutableRawPointer(bitPattern: contextBits)
            else { return }

            let converted = CoordinateConverter.coordinateForDevice(
                latitude: target.latitude,
                longitude: target.longitude
            )
            let deviceCoordinate = LocationJitter.apply(
                to: CLLocationCoordinate2D(
                    latitude: converted.latitude,
                    longitude: converted.longitude
                ),
                radiusMetres: jitterRadius
            )

            var result = RCLocationResult()
            let returnCode = pairingRecord.withUnsafeBytes { recordBytes in
                guard let recordBaseAddress = recordBytes.bindMemory(to: UInt8.self).baseAddress else {
                    return Int32(-1)
                }

                return peerAddressString.withCString { peerAddress in
                    resolvedService.identifier.withCString { serviceIdentifier in
                        resolvedService.authTag.withCString { authTag in
                            rc_location_session_run(
                                session,
                                recordBaseAddress,
                                pairingRecord.count,
                                peerAddress,
                                resolvedService.port,
                                serviceIdentifier,
                                authTag,
                                deviceCoordinate.latitude,
                                deviceCoordinate.longitude,
                                locationStartedCallback,
                                context,
                                &result
                            )
                        }
                    }
                }
            }

            let outcome = NativeLocationOutcome(result: result, returnCode: returnCode)
            rc_location_result_destroy(&result)

            DispatchQueue.main.async {
                if let session = OpaquePointer(bitPattern: sessionBits) {
                    rc_location_session_destroy(session)
                }
                let coordinator = Unmanaged<LocalDeviceSessionCoordinator>
                    .fromOpaque(context)
                    .takeRetainedValue()
                coordinator.nativeLocationFinished(outcome, runIdentifier: runIdentifier)
            }
        }
    }

    fileprivate func nativeLocationStarted() {
        guard workerIsRunning else { return }
        if cancellationRequested {
            // 若 Swift 在 Rust 真正进入 run 之前就调了 cancel，run 开头的 cancelled.store(false)
            // 会把它冲掉；此刻会话已起来，补发一次 cancel 让它停，否则定位生效但界面卡在 .stopping。
            if let activeSession { rc_location_session_cancel(activeSession) }
            return
        }
        guard let target = pendingSession?.target else { return }
        locationReconnectAttempts = 0
        // 成功连上就把地址轮换归零，否则每开一次相机掉线就 +1，几次后候选地址耗尽直接失败。
        resolvedPeerAddressIndex = 0
        phase = .active(target)
    }

    private func nativeLocationFinished(
        _ outcome: NativeLocationOutcome,
        runIdentifier: UUID
    ) {
        guard activeRunIdentifier == runIdentifier else { return }

        activeRunIdentifier = nil
        activeSession = nil
        workerIsRunning = false

        if let pendingFailureMessage {
            self.pendingFailureMessage = nil
            clearPendingSession()
            phase = .failed(pendingFailureMessage)
            finishBackgroundTask(success: false)
            releaseBackgroundKeepAlive()
            return
        }

        if cancellationRequested {
            cancellationRequested = false
            clearPendingSession()
            phase = .idle
            finishBackgroundTask(success: true)
            releaseBackgroundKeepAlive()
            return
        }

        switch outcome {
        case .success:
            clearPendingSession()
            phase = .idle
            finishBackgroundTask(success: true)
            releaseBackgroundKeepAlive()
        case .failure(let rawMessage):
            let failure = PairingEngineMessages.localized(rawMessage)

            // 相机等应用短暂占用 GPS 会顶断 DVT 模拟会话。会话原本已生效、用户没主动停、
            // 服务仍在，就延迟自动重连，重连间隙不释放保活。
            // 相机会杀掉当前对端地址的连接，有备用地址时轮换一个往往更快接上；最多重试
            // maxLocationReconnectAttempts 次（约两分钟），成功即在 nativeLocationStarted 清零。
            if case .active = phase,
               resolvedService != nil,
               pendingSession != nil,
               locationReconnectAttempts < Self.maxLocationReconnectAttempts {
                locationReconnectAttempts += 1
                let candidateCount = candidatePeerAddresses.count
                if candidateCount > 1 {
                    resolvedPeerAddressIndex = locationReconnectAttempts % candidateCount
                }
                scheduleLocationReconnect()
                return
            }

            clearPendingSession()
            phase = .failed(failure.text)
            finishBackgroundTask(success: false)
            releaseBackgroundKeepAlive()
        }
    }

    /// 掉线后延迟重连。相机等应用占用会顶断会话时，几秒内重发恢复，用户基本无感。
    private func scheduleLocationReconnect() {
        locationReconnectTask?.cancel()
        locationReconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            guard !self.cancellationRequested,
                  !self.workerIsRunning,
                  self.pendingSession != nil,
                  self.resolvedService != nil else { return }
            self.runNativeLocationSession()
        }
    }

    private func fail(_ message: String) {
        cleanupDiscovery()

        if workerIsRunning, let activeSession {
            pendingFailureMessage = message
            rc_location_session_cancel(activeSession)
        } else {
            clearPendingSession()
        }

        phase = .failed(message)
        finishBackgroundTask(success: false)
    }

    private func cleanupDiscovery() {
        isDiscoveringServices = false
        cleanupServiceProbe()
        discoveryTimeout?.cancel()
        discoveryTimeout = nil
        browser.stop()

        for service in discoveredServices {
            service.stopMonitoring()
            service.stop()
            service.remove(from: .main, forMode: .common)
            service.delegate = nil
        }
        discoveredServices = []
    }

    private func verifyServiceIsReachable(_ service: RemotePairingService) {
        guard
            phase == .discovering,
            pendingSession != nil,
            serviceProbeConnection == nil
        else { return }
        guard let port = NWEndpoint.Port(rawValue: service.port) else {
            handleServiceProbeResult(false, service: service)
            return
        }

        serviceProbeAttemptCount += 1
        let connection = NWConnection(
            host: NWEndpoint.Host(preferredPeerAddress),
            port: port,
            using: .tcp
        )
        serviceProbeConnection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let connection else { return }
            switch state {
            case .ready:
                Task { @MainActor [weak self] in
                    self?.finishServiceProbe(connection, service: service, reachable: true)
                }
            case .failed, .cancelled:
                Task { @MainActor [weak self] in
                    self?.finishServiceProbe(connection, service: service, reachable: false)
                }
            case .setup, .waiting, .preparing:
                break
            @unknown default:
                break
            }
        }

        serviceProbeTimeout = Task { @MainActor [weak self, weak connection] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, let self, let connection else { return }
            self.finishServiceProbe(connection, service: service, reachable: false)
        }
        connection.start(queue: serviceProbeQueue)
    }

    private func finishServiceProbe(
        _ connection: NWConnection,
        service: RemotePairingService,
        reachable: Bool
    ) {
        guard serviceProbeConnection === connection else { return }
        serviceProbeConnection = nil
        serviceProbeTimeout?.cancel()
        serviceProbeTimeout = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        handleServiceProbeResult(reachable, service: service)
    }

    private func handleServiceProbeResult(
        _ reachable: Bool,
        service: RemotePairingService
    ) {
        guard phase == .discovering, pendingSession != nil else { return }

        if reachable {
            serviceProbeAttemptCount = 0
            resolvedService = service
            cleanupDiscovery()
            submitLocationTask()
            return
        }

        guard serviceProbeAttemptCount < 3 else {
            serviceProbeAttemptCount = 0
            if LDProbeLink.preferredLocalIPv4 == nil {
                fail(LDProbeLink.noInterfaceMessage)
            } else {
                fail("这台 iPhone 的配对服务暂时不可达。请确认已连接 Wi‑Fi 或开启个人热点后重试。")
            }
            return
        }

        serviceProbeRetryTask?.cancel()
        serviceProbeRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled, let self else { return }
            self.serviceProbeRetryTask = nil
            self.verifyServiceIsReachable(service)
        }
    }

    private func cleanupServiceProbe() {
        serviceProbeTimeout?.cancel()
        serviceProbeTimeout = nil
        serviceProbeRetryTask?.cancel()
        serviceProbeRetryTask = nil
        serviceProbeConnection?.stateUpdateHandler = nil
        serviceProbeConnection?.cancel()
        serviceProbeConnection = nil
        serviceProbeAttemptCount = 0
    }

    private func clearPendingSession() {
        locationReconnectTask?.cancel()
        locationReconnectTask = nil
        locationReconnectAttempts = 0
        resolvedPeerAddressIndex = 0
        cleanupDiscovery()
        pendingSession = nil
        resolvedService = nil
        // 若虚拟会话还在跑（如 fail() 路径），先停再清；
        // 回调若再次触发 handleAccessorySnapshot，accessorySession 已 nil 会提前返回。
        accessorySession?.stop()
        accessorySession = nil
        navigationSubscription.stop()
    }

    private func finishBackgroundTask(success _: Bool) {
        endLegacyBackgroundTask()
    }

    // MARK: - 后台保活
    // DVT 位置模拟绑在到设备的活连接上，app 一被挂起连接就断、位置随之回退。靠 location
    // 后台模式（见 Info.plist + BackgroundKeepAlive）续命：CLLocationManager 的后台定位更新
    // 让系统不挂起 app，相机不打断它（audio 会被相机抢走，故不用）。静态定位同样需要。
    // 用引用计数，与摇杆/路径各自的占用叠加；holdsBackgroundKeepAlive 保证本协调器至多占一份。

    private func acquireBackgroundKeepAlive() {
        guard !holdsBackgroundKeepAlive else { return }
        holdsBackgroundKeepAlive = true
        BackgroundKeepAlive.shared.acquire()
    }

    private func releaseBackgroundKeepAlive() {
        guard holdsBackgroundKeepAlive else { return }
        holdsBackgroundKeepAlive = false
        BackgroundKeepAlive.shared.release()
    }

    private func routeStartupForCurrentNetwork() {
        guard LDProbeLink.preferredLocalIPv4 != nil else {
            fail(LDProbeLink.noInterfaceMessage)
            return
        }
        beginDiscovery()
    }
}

extension LocalDeviceSessionCoordinator: NetServiceBrowserDelegate, NetServiceDelegate {
    nonisolated func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didFind service: NetService,
        moreComing: Bool
    ) {
        MainActor.assumeIsolated {
            resolve(service)
        }
    }

    /// 浏览启动失败。
    ///
    /// 这里过去一律报「需要本地网络权限」，但 NetServiceBrowser 失败的原因不止一种
    /// （-72003 已有搜索在进行、-72004 参数错误、-72005 未找到，以及真正的策略拒绝），
    /// 写死一句话会把排查引向错误的方向。带上错误码，让反馈截图能直接定位。
    nonisolated func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didNotSearch errorDict: [String: NSNumber]
    ) {
        // 直接摊平整个字典，不去引用 NSNetServicesErrorCode 那个常量——它在
        // Swift 3 就被重命名过，写死容易编译不过；这样还能把 errorDomain 一并带出。
        let detail = errorDict.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")
        MainActor.assumeIsolated {
            fail("查找这台 iPhone 失败（\(detail)）。若为权限问题，请在「设置 › 隐私与安全性 › 本地网络」中允许后重试。")
        }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        MainActor.assumeIsolated {
            useResolvedService(sender)
        }
    }

    nonisolated func netService(_ sender: NetService, didUpdateTXTRecord data: Data) {
        MainActor.assumeIsolated {
            useResolvedService(sender)
        }
    }
}

private enum NativeLocationOutcome: Sendable {
    case success
    case failure(String)

    init(result: RCLocationResult, returnCode: Int32) {
        guard returnCode != 0 else {
            self = .success
            return
        }

        let message: String
        if let errorMessage = result.error_message {
            message = String(cString: errorMessage)
        } else {
            message = ""
        }
        self = .failure(message.isEmpty ? "iPhone 未能启动位置会话。" : message)
    }
}

private let locationStartedCallback: RCLocationStartedCallback = { context in
    guard let context else { return }
    let contextBits = UInt(bitPattern: context)

    DispatchQueue.main.async {
        guard let context = UnsafeMutableRawPointer(bitPattern: contextBits) else { return }
        let coordinator = Unmanaged<LocalDeviceSessionCoordinator>
            .fromOpaque(context)
            .takeUnretainedValue()
        coordinator.nativeLocationStarted()
    }
}
