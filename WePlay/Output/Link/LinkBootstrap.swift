import Foundation
import UIKit
import CoreBluetooth
import UserNotifications

/// 显示端的 BLE 引导：扫描 → 连接 → 拿入网凭证。
///
///   1. 对端开始 BLE 广播（服务 UUID `2ABCC850…9100`）
///   2. 我们作 Central 扫到它、连接、发现服务
///   3. 把 `PhoneRequest` JSON 写到特征 `…101`
///   4. 读/通知特征 `…102`，拿到 `HeadUnitReply`（SSID / PSK / 频段 / 端口 / MAC）
///
/// 之后交给 `WiFiJoiner` 加入对端那个网络，再进 Display 会话。
final class LinkBootstrap: NSObject {

    // MARK: - 输出

    /// 日志
    var onLog: ((String) -> Void)?

    /// 拿到入网凭证
    var onCredentials: ((Link.HeadUnitReply) -> Void)?

    /// 需要用户输入配对码（对端屏幕显示的那个）
    var onPinCodeRequired: ((String) -> Void)?

    /// 失败
    var onFailure: ((Error) -> Void)?

    /// 车机 GATT 已连上（控制器据此切换到"等凭证回复"超时）
    var onConnected: (() -> Void)?

    private(set) var isConnected = false

    // MARK: - 状态

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var phoneCharacteristic: CBCharacteristic?
    private var headUnitCharacteristic: CBCharacteristic?

    /// 配件 MAC（下发给车机）。由 LinkController 按证书派生后注入，
    /// 形如 `02:xx:xx:xx:xx:xx`（本地管理的单播地址，和真实手机实现一致）。
    var accessoryMAC: String = "02:00:00:00:00:00"

    /// Client Info 的 `id`：**6 位十六进制**（真实手机是 "a1b2c3" 这种，不是 UUID）
    var clientID: String = "000001"

    /// b118：Client Info 的 `type`（1001=P2P / 1002=热点(可回退 P2P) / 1003=双模）。
    /// 车机 ShareLinkService.a(int) 的分支决定：1001 在车机仅支持热点时会被
    /// 立即拒绝；1002 在三种车机配置下都有可用路径。由 LinkController 从设置注入。
    var clientInfoType: Int = Link.defaultClientInfoType

    private var selfMAC: String { accessoryMAC }

    /// 已见过的周围设备（只用于计数，不再逐条打日志）
    private var loggedPeripherals = Set<UUID>()
    /// 本轮扫描见过的设备数
    private(set) var scannedDeviceCount = 0

    override init() {
        super.init()
        // b127：去掉状态恢复标识，做一次干净对照。
        // iOS 会把上一次连接的 peripheral/characteristic 状态（包括 isNotifying）
        // 通过 willRestoreState 恢复回来；旧特征对象可能带着"已订阅"缓存，
        // 使 setNotifyValue 被 CoreBluetooth 跳过。OpenXPlay 没有这条恢复路径。
        central = CBCentralManager(delegate: self, queue: nil)
    }

    // MARK: - 公开动作

    /// 开始扫描（central 上电后自动调用）。
    /// - 前台：全量扫描（诊断期把周围所有广播记下来，命中判断在 didDiscover 里做）
    /// - 后台：**必须带服务过滤**（iOS 后台只把过滤命中的广播递给 App），
    ///   过滤 = 车机广播服务 0000fcfb —— 这是"车机要连了自动唤醒 WePlay"的机制
    func startScanning() {
        guard central.state == .poweredOn else {
            onLog?("[link] 蓝牙未就绪（\(central.state.rawValue)），等回调")
            return
        }
        let background = UIApplication.shared.applicationState != .active
        if background {
            onLog?("[link] 后台扫描（服务过滤 0000fcfb）——等待车机开 ICCOA")
            central.scanForPeripherals(withServices: [Link.vendorUUID], options: nil)
        } else {
            onLog?("[link] 开始全量扫描（命中条件：ICCOA 服务或 DIRECT- 名称）")
            central.scanForPeripherals(withServices: nil, options: [
                CBCentralManagerScanOptionAllowDuplicatesKey: true
            ])
        }
    }

    func stop() {
        stopping = true
        if central.isScanning { central.stopScan() }
        if let peripheral {
            central.cancelPeripheralConnection(peripheral)
        }
        isConnected = false
        peripheral = nil
        phoneCharacteristic = nil
        headUnitCharacteristic = nil
        loggedPeripherals.removeAll()
        replyPending = false
        cccdEnabled = false
        credentialWriteStarted = false
        pinPromptIssued = false
        pinRetryUsed = false
    }

    /// 用户在 UI 里输入了配对码后调用。
    ///
    /// **BLE 阶段就要用**：Client Info 的 `pinCodeOrAuthentication` 必须带车机屏幕上
    /// 的 6 位配对码（首次配对），车机才会推 Server Info（凭证）。
    /// 依据 ft-app `IccoaClientProfile.kt` 注释「QUICK GATT advertises a trusted
    /// client without replaying an obsolete **six-digit PIN**」——已配对才免码。
    func submitPinCode(_ code: String) {
        lastPinCode = code
        onLog?("[link] 用户已输入配对码（长度 \(code.count)）——带进 Client Info 重发")
        guard isConnected, credentialWriteStarted else { return }
        // 输码后允许**额外再发一次**（带 pinCodeOrAuthentication），其余重试全部取消
        requestCredentials(forceAfterPin: true)
    }

    /// b113：连接建立**之前**预设配对码——本轮第一笔 PhoneRequest 就带 PIN。
    ///
    /// 这是带码请求唯一可靠的时序：本车机不回 CCCD 确认，`setNotifyValue`
    /// 一旦挂起，CoreBluetooth 串行队列会永久挡住后面的写（b112 实证：
    /// 订阅后补发的带码写既无写确认也无回复）。预设后不再弹码、不再补发。
    func presetPin(_ code: String) {
        lastPinCode = code
        pinPromptIssued = true
    }

    // MARK: - 内部

    /// 用户输入的 6 位配对码（写入 Client Info 的 pinCodeOrAuthentication）
    private var lastPinCode: String?

    /// 是否已经拿到配对码（UI 据此决定要不要提前弹框）
    var hasPin: Bool { !(lastPinCode ?? "").isEmpty }

    /// CCCD 是否已确认启用（启用后要按官方顺序补发请求）
    private var cccdEnabled = false

    /// b115：didUpdateNotificationStateFor 是否真的回来过（cccdEnabled 在发起订阅时
    /// 就会乐观置真，不能用来判断"车机应答了描述符写"）
    private var cccdConfirmed = false

    /// 连接建立时间（断开日志里算链路维持时长）
    private var connectedAt: Date?

    /// 是否由本地 stop() 主动关闭（区分"车机主动断开"与"App 主动断开"）
    private var stopping = false

    /// 是否已经发起过 PhoneRequest 写入
    private var credentialWriteStarted = false

    /// 写回调里拿到的 peripheral（委托方法参数，供订阅用）
    private var peripheral_: CBPeripheral?

    /// 是否已经提示用户输入配对码
    private var pinPromptIssued = false

    /// 是否在等凭证回复（看门狗用）
    private var replyPending = false

    /// 是否已经用过"输码后再发一次"的机会
    private var pinRetryUsed = false

    /// b120：订阅后补发 Client Info 的次数（最多两次）
    private var resendUsed = 0

    /// b121：是否已开始轮询读取 9102
    private var readPollingStarted = false
    private var readPolls = 0

    /// b123：legacy 补发计划是否已启动
    private var legacyResendsScheduled = false

    /// b124：恢复 b92 的重试阶梯状态
    private var credentialAttempts = 0
    private var rediscoveryCount = 0

    private func requestCredentials(forceAfterPin: Bool = false, isResend: Bool = false) {
        // b124：恢复 b92 阶梯——允许按重试计划重复写入；同一 id 保持不变，
        // 车机把重复 Client Info 当作同一设备的重申（b92 正是这样拿到凭证的）。
        credentialWriteStarted = true
        guard let peripheral, let phoneCharacteristic else {
            onFailure?(LinkError.characteristicMissing("phone \(Link.phoneCharacteristicUUID)"))
            return
        }
        do {
            credentialWriteStarted = true
            // **Client Info 退回"车机会有反应"的那一版，只多带一个配对码。**
            //
            // 依据：b80 用下面这段 JSON 时车机会显示「正在连接 iPhone」；b89 我一次改了
            // 5 个字段（id→6位十六进制、model→WePlay、band→1、mac→派生值、
            // 加 manufactures/channel）后车机完全没反应了。一次改太多无法定位，
            // 而且 `02:00:00:00:00:00` 是手册明确写的隐私占位 MAC（"若双方没有明确
            // 协商真实 Wi-Fi 地址，参考实现使用 02:00:00:00:00:00"）。
            //
            // 唯一新增：`pinCodeOrAuthentication`（首次配对的车机屏幕 6 位码）。
            // 放在 `type` 之前——手册强调 type 恒为最后一项。
            let esc: (String) -> String = { s in
                let d = (try? JSONEncoder().encode(s)) ?? Data()
                return String(data: d, encoding: .utf8) ?? "\"\(s)\""
            }
            var fields: [String] = [
                "\"id\":\(esc(clientID))",
                "\"name\":\(esc(HostIdentity.deviceName))",
                "\"model\":\"iPhone\"",
                "\"band\":0",
                "\"mac\":\"02:00:00:00:00:00\"",
            ]
            if let pin = lastPinCode, !pin.isEmpty {
                fields.append("\"pinCodeOrAuthentication\":\(esc(pin))")
            }
            fields.append("\"type\":\(clientInfoType)")
            let json = Data(("{" + fields.joined(separator: ",") + "}").utf8)

            // b124（b92 阶梯）：第一次 withResponse（要车机回写确认），后续
            // withoutResponse（不等 ACK，避免重试被队列卡住）。
            let maxWith = peripheral.maximumWriteValueLength(for: .withResponse)
            let writeType: CBCharacteristicWriteType =
                (credentialAttempts == 0 && json.count <= maxWith) ? .withResponse : .withoutResponse

            onLog?("[link] 写入上限：withResponse=\(maxWith) B；请求 \(json.count) B")
            onLog?("[link] → PhoneRequest 第\(credentialAttempts + 1)次（\(writeType == .withResponse ? "withResponse" : "withoutResponse")，PIN=\(lastPinCode == nil ? "无" : "有")，type=\(clientInfoType))")

            replyPending = true
            peripheral.writeValue(json, for: phoneCharacteristic, type: writeType)
            scheduleReplyWatchdog()
        } catch {
            onFailure?(error)
        }
    }

    /// 凭证回复看门狗：**只等一次，不再自动重发**。
    ///
    /// 之前每 6 秒重发、12 秒还要 rediscover，而 `id` 每次都重新随机——
    /// 同一次配对里对车机自称了四五个不同身份，等于中途换了四五台手机
    /// （b91 成功时是一次干净请求、30ms 就回凭证；b97 连灌十几次全是静默）。
    /// 真实手机的时序就是"写一次 Client Info，等车机回"。
    ///
    /// b112：6 秒无回复 → 触发 `onPinCodeRequired`（**在 GATT 仍存活的窗口内**
    /// 提示输码）。这是 ft-app 写明的首配流程：无 PIN 的 Client Info 被车机
    /// 静默忽略时，说明车机在等带 `pinCodeOrAuthentication` 的补发。b111 已证
    /// 全新 id 也被静默——身份不是变量，缺的是码。连接不停，等用户输码后
    /// `submitPinCode` 在同一条链路上带码补发一次。
    private func scheduleReplyWatchdog() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.replyPending else { return }
            if !self.hasPin && !self.pinPromptIssued {
                self.pinPromptIssued = true
                self.onLog?("[link] 车机未回应不带码的请求——首次配对需要车机屏幕上的 6 位配对码")
                self.onPinCodeRequired?(self.clientID)
            }
            guard self.credentialAttempts < 1 else {
                guard self.rediscoveryCount < 1 else {
                    self.onLog?("[link] ⚠️ 重新发现后仍无凭证回复（写入/通知均无响应）")
                    return
                }
                self.rediscoveryCount += 1
                self.onLog?("[link] ⚠️ 两次请求均无回复——重新发现服务与特征后再试（b92 同款对策）")
                self.rediscoverServices()
                return
            }
            self.credentialAttempts += 1
            self.onLog?("[link] ⚠️ 6 秒无凭证回复——第2次写入（withoutResponse，带码状态=\(self.hasPin)）")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.requestCredentials()
            }
        }
    }

    /// b124（b92）：重新发现服务与特征后再写一次。
    private func rediscoverServices() {
        guard let peripheral else { return }
        credentialAttempts = 0
        cccdEnabled = false
        phoneCharacteristic = nil
        headUnitCharacteristic = nil
        peripheral.discoverServices([Link.serviceUUID])
    }

}

// MARK: - CBCentralManagerDelegate

extension LinkBootstrap: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        onLog?("[link] 蓝牙状态：\(central.state.rawValue)")
        if central.state == .poweredOn { startScanning() }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            ?? peripheral.name ?? "(无名)"
        let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        // 命中条件（oxp-clink ble.rs）：广播服务=0000fcfb（advertisement）或
        // 2abcc850（GATT，部分固件直接广播）或名字 DIRECT- 前缀
        let hasGATTService = serviceUUIDs.contains(Link.serviceUUID)
        let hasAdvService = serviceUUIDs.contains(Link.vendorUUID)
        let looksLikeCar = hasGATTService || hasAdvService || name.hasPrefix("DIRECT-")

        if looksLikeCar {
            let kind = hasGATTService ? "GATT服务" : hasAdvService ? "广播服务fcfb" : "DIRECT名字"
            onLog?("[link] ✅ 发现车机（\(kind)）：\(name) RSSI \(RSSI)")
            if let mfr = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data {
                Diagnostics.shared.hex("BLE", "厂商数据", mfr)
            }
            central.stopScan()
            loggedPeripherals.removeAll()
            self.peripheral = peripheral
            peripheral.delegate = self
            central.connect(peripheral, options: nil)
            return
        }

        // **其余设备不再逐条打印**：附近几十个智能灯/网关会把日志冲满，
        // 把真正重要的行（凭证、认证、RTSP）挤出缓冲。只累计计数，等超时/找不到车机时
        // 由 LinkController 打一行汇总。崩溃现场已改用系统 .ips，不需要长日志。
        if loggedPeripherals.insert(peripheral.identifier).inserted {
            scannedDeviceCount += 1
        }
    }

    /// 系统恢复蓝牙状态（App 被杀后 BLE 事件把它拉回后台时走这里）
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        onLog?("[link] 系统已恢复蓝牙状态（后台自动发现运行中）")
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        isConnected = true
        connectedAt = Date()
        onLog?("[link] 已连接，发现服务")
        onConnected?()
        logWiFiState()
        peripheral.discoverServices([Link.serviceUUID])
    }

    func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        onFailure?(error ?? LinkError.notConnected)
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        let elapsed = connectedAt.map { String(format: "%.1f", Date().timeIntervalSince($0)) } ?? "?"
        isConnected = false
        if stopping {
            onLog?("[link] 本地关闭连接（App 主动 stop，维持 \(elapsed) 秒）")
        } else if let e = error {
            let ne = e as NSError
            onLog?("[link] 连接断开（维持 \(elapsed) 秒，错误）：\(ne.localizedDescription) [\(ne.domain) \(ne.code)]")
            onFailure?(e)
        } else {
            // error=nil 且非本地 stop 的断开 = 对端主动关闭：车机侧自己结束了这条链路
            onLog?("[link] 车机主动断开（链路维持 \(elapsed) 秒，无错误——对端优雅关闭）")
        }
        self.peripheral = nil
        phoneCharacteristic = nil
        headUnitCharacteristic = nil
        connectedAt = nil
    }
}

// MARK: - CBPeripheralDelegate

extension LinkBootstrap: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error { onFailure?(error); return }
        guard let service = peripheral.services?.first(where: { $0.uuid == Link.serviceUUID }) else {
            onFailure?(LinkError.characteristicMissing("service"))
            return
        }
        onLog?("[link] 发现服务，找特征")
        peripheral.discoverCharacteristics(
            [Link.phoneCharacteristicUUID, Link.headUnitCharacteristicUUID],
            for: service
        )
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        if let error { onFailure?(error); return }
        guard let characteristics = service.characteristics else { return }

        for c in characteristics {
            switch c.uuid {
            case Link.phoneCharacteristicUUID:
                phoneCharacteristic = c
                onLog?("[link] 手机特征就绪 \(c.uuid)（属性 \(c.properties.rawValue)）")
            case Link.headUnitCharacteristicUUID:
                headUnitCharacteristic = c
                onLog?("[link] 对端特征就绪 \(c.uuid)（属性 \(c.properties.rawValue)）")
            default:
                break
            }
        }

        // b125：干净验证 CCCD-first——先订阅，等确认后再写 Client Info。
        // b107 当年只等 2 秒就 fallback 写入，污染了队列，不能作为结论。
        if let c = headUnitCharacteristic {
            peripheral.discoverDescriptors(for: c)
            cccdEnabled = true
            enableHeadUnitNotifications(on: c, via: peripheral)
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self, self.replyPending == false, self.cccdConfirmed == false, self.isConnected else { return }
                self.onLog?("[link] ⚠️ CCCD-first 15 秒无确认——本车机 iOS 订阅不可用")
            }
        } else {
            requestCredentials()
        }
    }

    /// 连接建立时的 Wi-Fi 状态诊断。
    ///
    /// OpenXPlay 0.4.0/428 明确记录：**iPhone 还连着之前的车机 Wi-Fi 时，车机会
    /// 连续拒绝连接**。他们的对策是提示用户关闭后重开 Wi-Fi。iOS 读不到当前 SSID
    /// （需要定位授权），但能判断"是否在某个 Wi-Fi 上"——这足以给用户 actionable 提示。
    private func logWiFiState() {
        if let ip = WiFiJoiner.currentLocalIPv4() {
            onLog?("[link] ⚠️ iPhone 当前已连接 Wi-Fi（本机地址 \(ip)）。若这是之前那台车机的 Wi-Fi，车机可能连续拒绝连接——OpenXPlay 的对策是关闭 Wi-Fi 后重开，再试")
        } else {
            onLog?("[link] iPhone 当前未连接 Wi-Fi（连接车机前的推荐状态）")
        }
    }

    /// 描述符发现结果——只记日志。订阅放到写入之后（见 didWriteValueFor）。
    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverDescriptorsFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard characteristic.uuid == Link.headUnitCharacteristicUUID else { return }
        if let error {
            onLog?("[link] 描述符发现失败：\(error.localizedDescription)；保留当前请求，不重复写入")
            return
        }
        let names = characteristic.descriptors?.map { $0.uuid.uuidString } ?? []
        onLog?("[link] 对端特征描述符：[\(names.joined(separator: ", "))]")

        // ⚠️ **绝不用 `peripheral.writeValue(_:for: CBDescriptor)` 直接写 CCCD。**
        // b77 与 b85 两次都在这一行之后立刻闪退；b78 删掉"重复 selector 的委托方法"
        // 后仍然崩——所以根因就是描述符写本身（在 didDiscoverDescriptorsFor 回调里
        // 直接写 CBDescriptor 会崩）。
        //
        // 只记录。订阅放到写入之后（见 didWriteValueFor）。
    }

    /// 订阅对端特征的通知（标准 API）。
    private func enableHeadUnitNotifications(on characteristic: CBCharacteristic, via peripheral: CBPeripheral) {
        if characteristic.properties.contains(.notify) {
            // b126：iOS 会缓存上一次连接成功的 CCCD 订阅状态；缓存为"已订阅"时，
            // 再次 setNotifyValue(true) 会被 CoreBluetooth 直接跳过——既不写
            // CCCD、也不回调，而车机侧订阅已在断开时清零 → 永远收不到通知。
            // 先强制关闭一次（写 CCCD=0x0000），再重新开启，逼出真实写入。
            onLog?("[link] 强制重置订阅状态：setNotifyValue(false) → (true)，绕过 iOS CCCD 缓存")
            peripheral.setNotifyValue(false, for: characteristic)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.isConnected else { return }
                self.onLog?("[link] setNotifyValue(true)（订阅通知，CCCD 0x0001）")
                self.peripheral?.setNotifyValue(true, for: characteristic)
            }
            // b115：3 秒仍无 CCCD 确认 = 车机没应答描述符写 → 订阅挂起。
            // 若车机"只在收到 Client Info 时推一次 Server Info"，这次推送因 iOS
            // 未订阅会直接丢弃（xhcoding 手册：它不重发）。
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, !self.cccdConfirmed, self.isConnected else { return }
                self.onLog?("[link] ⚠️ CCCD 3 秒无确认——车机未应答描述符写，订阅可能挂起（若车机只推一次 Server Info，此轮已被丢弃）")
            }
        } else {
            onLog?("[link] 对端特征无 notify 属性（属性 \(characteristic.properties.rawValue)），无法订阅；直接写 Client Info")
            requestCredentials()
        }
    }

    /// 描述符读/写结果（setNotifyValue 不走这里，仅记录直接写描述符的情况）
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor descriptor: CBDescriptor, error: Error?) {
        guard descriptor.uuid == Link.cccdUUID else { return }
        let valueHex = (descriptor.value as? Data)?.hexString ?? "nil"
        onLog?("[link] CCCD 值 = \(valueHex)（0x0100=notify / 0x0200=indicate）")
    }

    /// CCCD 订阅结果（setNotifyValue 路径；仅记录 + 补发请求）
    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard characteristic.uuid == Link.headUnitCharacteristicUUID else { return }
        if let error {
            let ne = error as NSError
            onLog?("[link] CCCD 订阅失败：\(ne.localizedDescription) [\(ne.domain) \(ne.code)] → 兼容路径直写 PhoneRequest")
            requestCredentials()
        } else if !characteristic.isNotifying {
            // b126：这是强制 setNotifyValue(false) 的回调，继续等 true 的回调
            onLog?("[link] CCCD 已关闭（重置缓存）")
        } else {
            cccdConfirmed = true
            onLog?("[link] ✅ CCCD 订阅已确认（isNotifying=\(characteristic.isNotifying)）")
            cccdEnabled = characteristic.isNotifying
            // b125：订阅确认后才写 Client Info
            if !credentialWriteStarted {
                onLog?("[link] 订阅确认 → 写入 Client Info")
                requestCredentials()
            }
        }
    }

    /// 车机通过通知/读取返回凭证；请求只在特征发现时发送一次。
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Link.headUnitCharacteristicUUID else { return }
        if let error {
            onLog?("[link] 读取 9102 失败：\(error.localizedDescription)（第 \(readPolls) 次）")
            return
        }
        guard let data = characteristic.value, !data.isEmpty else {
            onLog?("[link] 读取 9102 返回空值（第 \(readPolls) 次）")
            return
        }

        replyPending = false
        onLog?("[link] ← HeadUnitReply (\(data.count) B；内容已隐藏)")

        do {
            let reply = try Link.HeadUnitReply.parse(data)
            onLog?("[link] 凭证：SSID=\(reply.ssid) freq=\(reply.freq) port=\(reply.port) MAC=\(reply.mac) type=\(reply.type)")
            onCredentials?(reply)
            // 后台自动发现：凭证到手 → 通知用户 + 置自动续连标志（打开 App 直接续连）
            if UIApplication.shared.applicationState != .active {
                LinkController.shared.autoConnectPending = true
                Self.postReadyNotification(reply)
            }
        } catch {
            onFailure?(error)
        }
    }

    /// 后台凭证到手时的本地通知（用户点一下即回到 App 完成连接）
    static func postReadyNotification(_ reply: Link.HeadUnitReply) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        let content = UNMutableNotificationContent()
        content.title = "车机已就绪"
        content.body = "发现 CarLink 车机（\(reply.ssid)）。打开 WePlay 按「启动」即可投屏。"
        content.sound = .default
        let request = UNNotificationRequest(identifier: "weplay.car.ready",
                                            content: content, trigger: nil)
        center.add(request)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard characteristic.uuid == Link.phoneCharacteristicUUID else { return }
        peripheral_ = peripheral
        if let error {
            onLog?("[link] 写特征失败：\(error.localizedDescription)")
            onFailure?(error)
            return
        }
        onLog?("[link] 写特征成功（车机 GATT 回了写确认）")
        // b125：CCCD 已在写入前订阅，这里不再重复。
    }

    /// b123：legacy 模式——不订阅，按 1.5 秒间隔补发 Client Info，最多 3 次；
    /// 8 秒仍无凭证再执行一次 setNotifyValue 作为兜底。
    private func scheduleLegacyResends(_ c: CBCharacteristic, _ p: CBPeripheral) {
        for (index, delay) in [1.5, 3.0, 4.5].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.replyPending, self.isConnected else { return }
                self.onLog?("[link] legacy：第 \(index + 1) 次补发 Client Info（未订阅）")
                self.requestCredentials(forceAfterPin: false, isResend: true)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [weak self] in
            guard let self, self.replyPending else { return }
            if !self.cccdEnabled {
                self.cccdEnabled = true
                self.onLog?("[link] legacy 8 秒无凭证 → 退回订阅")
                self.enableHeadUnitNotifications(on: c, via: p)
            }
        }
    }

    /// b121：轮询读取 9102，最多 8 次（约 4 秒）；仍无结果再退回订阅路径。
    private func startReadPolling(_ c: CBCharacteristic) {
        readPolls = 0
        pollRead(c)
    }

    private func pollRead(_ c: CBCharacteristic) {
        guard replyPending, isConnected else { return }
        readPolls += 1
        onLog?("[link] 读取 9102（第 \(readPolls)/8 次）")
        peripheral?.readValue(for: c)
        if readPolls >= 8 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.replyPending else { return }
                if !self.cccdEnabled, let c = self.headUnitCharacteristic, let p = self.peripheral_ {
                    self.cccdEnabled = true
                    self.onLog?("[link] 读取未拿到凭证 → 转入订阅路径")
                    self.enableHeadUnitNotifications(on: c, via: p)
                }
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.pollRead(c)
        }
    }

    /// b120：订阅后补发 Client Info。
    ///
    /// 车机建组成功后会在收到 Client Info 的瞬间推 Server Info；若此时 iOS 的
    /// CCCD 订阅还没生效，这一次推送会被丢弃（车机不重发），表现就是"写成功、
    /// DIRECT 热点已出现、但永远收不到凭证"。订阅发出后再补发一次/两次
    /// Client Info，车机会走 createGroupForClient 的"复用已有组"分支并重新
    /// 推送，这次通知就能落到已订阅的链路上。
    private func schedulePostSubscribeResend() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.replyPending, self.isConnected else { return }
            self.onLog?("[link] 订阅后 1.2 秒仍无凭证 → 补发 Client Info（让车机重推 Server Info）")
            self.requestCredentials(forceAfterPin: false, isResend: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self, self.replyPending, self.isConnected else { return }
                self.onLog?("[link] 第二次补发 Client Info")
                self.requestCredentials(forceAfterPin: false, isResend: true)
            }
        }
    }
}
