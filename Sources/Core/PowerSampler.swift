//
//  PowerSampler.swift
//  Zest
//
//  整机功耗、电源/电池功率与 Apple Silicon SoC 分项功耗（CPU / GPU / ANE / DRAM）。
//  - 整机与供电信息通过 IOKit 只读 AppleSmartBattery 获取，无电池机型由 SMC PSTR 兜底。
//  - CPU / GPU / ANE / DRAM 分项功耗在 Apple Silicon 上通过动态加载 libIOReport.dylib 获取：
//    macOS 27+ 优先订阅 AppleCLPC 聚合能量通道；macOS 13–26 订阅 Energy Model 通道。
//  - 全部免 root、无后台进程；读不到的项返回 nil，绝不编造估算值。
//

import CoreFoundation
import Darwin
import Foundation
import IOKit

struct PowerReading: Equatable {
    /// 整机实时功耗（W）。
    var systemWatts: Double?
    /// SoC 分项实时功耗（W）。
    var cpuWatts: Double?
    var gpuWatts: Double?
    var aneWatts: Double?
    var dramWatts: Double?
    var packageWatts: Double?

    /// 电源适配器实时输入与电池充放电（仅笔记本可用）。
    var inputWatts: Double?
    var inputVoltage: Double?
    var inputCurrent: Double?
    /// 电池端实时功率（W）：正数=充电，负数=放电。
    var batteryWatts: Double?
    var adapterWatts: Int?
    var isExternalConnected: Bool
    var isCharging: Bool
    var batteryPercent: Int?

    var availability: SensorAvailability

    var hasBreakdown: Bool {
        cpuWatts != nil || gpuWatts != nil || aneWatts != nil || dramWatts != nil
    }
}

/// 纯函数解析与换算逻辑，便于单元测试覆盖。
enum PowerMath {
    /// 将 IOKit 字典中的无符号/补码整数解码为有符号 Int64（处理负电流/负功率）。
    static func signedInt64(_ raw: Any?) -> Int64? {
        if let n = raw as? NSNumber {
            return Int64(bitPattern: n.uint64Value)
        }
        return nil
    }

    static func doubleValue(_ raw: Any?) -> Double? {
        (raw as? NSNumber)?.doubleValue
    }

    static func boolValue(_ raw: Any?) -> Bool? {
        (raw as? NSNumber)?.boolValue
    }

    /// 根据 IOReport 单位标签将能量增量换算为焦耳（J）。未知单位返回 nil。
    static func energyToJoules(_ delta: Int64, unit: String) -> Double? {
        guard delta >= 0 else { return nil }
        switch unit.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "nJ": return Double(delta) / 1e9
        case "uJ", "µJ": return Double(delta) / 1e6
        case "mJ": return Double(delta) / 1e3
        case "J": return Double(delta)
        default: return nil
        }
    }

    /// 校验功耗读数是否在合理范围内，过滤异常跳变或冻结后补记尖峰。
    static func isPlausibleWatts(_ w: Double, maxWatts: Double = 350) -> Bool {
        w.isFinite && w >= 0 && w <= maxWatts
    }

    /// 趋势图四等分纵轴上限：常规固定 100W（四条线为 25W / 50W / 75W / 100W），
    /// 仅当峰值超过 100W 时按 100W 向上取整（如 200W -> 50W / 100W / 150W / 200W）。
    static func chartCeiling(for values: [Double]) -> Double {
        let peak = values.filter(\.isFinite).max() ?? 0
        if peak <= 100 { return 100 }
        return ceil(peak / 100.0) * 100.0
    }

    /// 解析 AppleSmartBattery 属性字典中的电源/电池数据。
    static func parseBatteryProperties(_ props: [String: Any]) -> BatteryPowerSnapshot {
        let telemetry = props["PowerTelemetryData"] as? [String: Any]
        let adapter = props["AdapterDetails"] as? [String: Any]

        let isExternal = boolValue(props["ExternalConnected"]) ?? false
        let isCharging = boolValue(props["IsCharging"]) ?? false
        let batteryPercent = (props["CurrentCapacity"] as? NSNumber)?.intValue
        let adapterWatts = (adapter?["Watts"] as? NSNumber)?.intValue

        var systemLoadW: Double?
        if let rawLoad = signedInt64(telemetry?["SystemLoad"]), rawLoad > 0 {
            let w = Double(rawLoad) / 1000.0
            if isPlausibleWatts(w) { systemLoadW = w }
        }

        var inputW: Double?
        if isExternal, let rawIn = signedInt64(telemetry?["SystemPowerIn"]), rawIn >= 0 {
            let w = Double(rawIn) / 1000.0
            if isPlausibleWatts(w) { inputW = w }
        }
        let inputV = isExternal ? doubleValue(telemetry?["SystemVoltageIn"]).map { $0 / 1000.0 } : nil
        let inputA = isExternal ? doubleValue(telemetry?["SystemCurrentIn"]).map { $0 / 1000.0 } : nil

        // 电池功率优先用 Voltage × InstantAmperage（符号清晰且 Intel/Apple Silicon 通用），缺失时回退 Telemetry BatteryPower。
        var batteryW: Double?
        if let v = doubleValue(props["Voltage"]), v > 0,
           let rawA = signedInt64(props["InstantAmperage"] ?? props["Amperage"]) {
            let w = (v / 1000.0) * (Double(rawA) / 1000.0)
            if abs(w) <= 350 { batteryW = w }
        } else if let rawBat = signedInt64(telemetry?["BatteryPower"]) {
            let w = Double(rawBat) / 1000.0
            if abs(w) <= 350 { batteryW = w }
        }

        return BatteryPowerSnapshot(
            systemLoadWatts: systemLoadW,
            inputWatts: inputW,
            inputVoltage: inputV.flatMap { $0 > 0 ? $0 : nil },
            inputCurrent: inputA.flatMap { $0 >= 0 ? $0 : nil },
            batteryWatts: batteryW,
            adapterWatts: adapterWatts.flatMap { $0 > 0 ? $0 : nil },
            isExternalConnected: isExternal,
            isCharging: isCharging,
            batteryPercent: batteryPercent
        )
    }

    /// 合并电池遥测、SMC 整机功耗与 IOReport 分项数据。
    /// 整机功耗优先取实时更新的 SMC PSTR，缺失时再回退 AppleSmartBattery.SystemLoad。
    static func combine(battery: BatteryPowerSnapshot?, smcSystemPower: Double?, soc: SoCPowerSnapshot?) -> PowerReading {
        var systemWatts: Double?
        if let smc = smcSystemPower, isPlausibleWatts(smc), smc > 0 {
            systemWatts = smc
        } else if let load = battery?.systemLoadWatts {
            systemWatts = load
        }
        if systemWatts == nil, let b = battery, !b.isExternalConnected, let bw = b.batteryWatts, bw < 0 {
            let discharge = -bw
            if isPlausibleWatts(discharge) { systemWatts = discharge }
        }
        if systemWatts == nil, let pkg = soc?.packageWatts, isPlausibleWatts(pkg), pkg > 0 {
            systemWatts = pkg
        }

        // 过滤 IOReport 异常补记尖峰（远高于整机功耗）。
        func filterSpike(_ value: Double?) -> Double? {
            guard let v = value, isPlausibleWatts(v) else { return nil }
            if let sys = systemWatts, sys > 0, v > sys * 10 + 100 { return nil }
            return v
        }

        let cpuW = filterSpike(soc?.cpuWatts)
        let gpuW = filterSpike(soc?.gpuWatts)
        let aneW = filterSpike(soc?.aneWatts)
        let dramW = filterSpike(soc?.dramWatts)
        let pkgW = filterSpike(soc?.packageWatts)

        let hasAny = systemWatts != nil || cpuW != nil || gpuW != nil || battery?.inputWatts != nil || battery?.batteryWatts != nil
        let availability: SensorAvailability = hasAny ? .available : (battery == nil && soc == nil ? .noSensor : .unavailable)

        return PowerReading(
            systemWatts: systemWatts,
            cpuWatts: cpuW,
            gpuWatts: gpuW,
            aneWatts: aneW,
            dramWatts: dramW,
            packageWatts: pkgW,
            inputWatts: battery?.inputWatts,
            inputVoltage: battery?.inputVoltage,
            inputCurrent: battery?.inputCurrent,
            batteryWatts: battery?.batteryWatts,
            adapterWatts: battery?.adapterWatts,
            isExternalConnected: battery?.isExternalConnected ?? false,
            isCharging: battery?.isCharging ?? false,
            batteryPercent: battery?.batteryPercent,
            availability: availability
        )
    }
}

struct BatteryPowerSnapshot: Equatable {
    var systemLoadWatts: Double?
    var inputWatts: Double?
    var inputVoltage: Double?
    var inputCurrent: Double?
    var batteryWatts: Double?
    var adapterWatts: Int?
    var isExternalConnected: Bool
    var isCharging: Bool
    var batteryPercent: Int?
}

struct SoCPowerSnapshot: Equatable {
    var cpuWatts: Double?
    var gpuWatts: Double?
    var aneWatts: Double?
    var dramWatts: Double?
    var packageWatts: Double?
}

// MARK: - 主采集器

final class PowerSampler {
    private var batteryChecked = false
    private var hasBattery = false
    #if arch(arm64)
    private lazy var ioReport = IOReportEnergySampler()
    #endif

    /// 是否检测到笔记本电池服务；台式 Mac 为 false，需要靠 SMC PSTR 兜底。
    var hasBatteryService: Bool {
        if !batteryChecked {
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
            if service != 0 {
                hasBattery = true
                IOObjectRelease(service)
            } else {
                hasBattery = false
            }
            batteryChecked = true
        }
        return hasBattery
    }

    func reset() {
        #if arch(arm64)
        ioReport.reset()
        #endif
    }

    func sample(smcSystemPower: Double?) -> PowerReading {
        let battery = readBattery()
        #if arch(arm64)
        let soc = ioReport.sample()
        #else
        let soc: SoCPowerSnapshot? = nil
        #endif
        return PowerMath.combine(battery: battery, smcSystemPower: smcSystemPower, soc: soc)
    }

    private func readBattery() -> BatteryPowerSnapshot? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else {
            batteryChecked = true
            hasBattery = false
            return nil
        }
        defer { IOObjectRelease(service) }
        batteryChecked = true
        hasBattery = true

        var unmanagedProps: Unmanaged<CFMutableDictionary>?
        let kr = IORegistryEntryCreateCFProperties(service, &unmanagedProps, kCFAllocatorDefault, 0)
        guard kr == KERN_SUCCESS, let dict = unmanagedProps?.takeRetainedValue() as? [String: Any] else {
            return nil
        }
        // 部分台式机或虚拟化环境可能存在节点但 BatteryInstalled = false，此时仍可读 PowerTelemetryData（如有）。
        return PowerMath.parseBatteryProperties(dict)
    }
}

// MARK: - Apple Silicon IOReport 能量通道采集

#if arch(arm64)
private final class IOReportEnergySampler {
    private typealias CopyChannelsInGroupFn = @convention(c) (CFString, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFDictionary>?
    private typealias CreateSubscriptionFn = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> UnsafeMutableRawPointer?
    private typealias CreateSamplesFn = @convention(c) (UnsafeMutableRawPointer, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias CreateSamplesDeltaFn = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias ChannelGetStringFn = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias SimpleGetIntFn = @convention(c) (CFDictionary, Int32) -> Int64
    private typealias IterateFn = @convention(c) (CFDictionary, @convention(block) (CFDictionary) -> Int32) -> Int32

    private struct API {
        let handle: UnsafeMutableRawPointer
        let copyChannelsInGroup: CopyChannelsInGroupFn
        let createSubscription: CreateSubscriptionFn
        let createSamples: CreateSamplesFn
        let createSamplesDelta: CreateSamplesDeltaFn
        let channelGetName: ChannelGetStringFn
        let channelGetUnit: ChannelGetStringFn
        let simpleGetInt: SimpleGetIntFn
        let iterate: IterateFn
    }

    private struct CLPCKeys {
        let bundle: String
        let cpu: UInt32
        let gpu: UInt32
        let ane: UInt32
        let ram: UInt32
        let dcs: UInt32
        let chip: UInt32
    }

    // macOS 27 AppleCLPC 聚合能量计数器表（覆盖 M1–M6 系列芯片）。
    // 参考自 vladkens/macmon (MIT License) 中提取的 AppleCLPC 驱动报告 ID。
    private static let clpcKeys27: [CLPCKeys] = [
        .init(bundle: "com.apple.driver.AppleT6000CLPCv3", cpu: 0x4747_9059, gpu: 0x4519_bf1e, ane: 0x9aaa_17f8, ram: 0xd6ca_0cfb, dcs: 0x05ca_c729, chip: 0x3c7a_f4b5),
        .init(bundle: "com.apple.driver.AppleT6002CLPC",   cpu: 0xb501_816b, gpu: 0x9e2c_3e8b, ane: 0x14d5_a574, ram: 0x7670_4b08, dcs: 0x2d7b_7fb2, chip: 0xe16c_1380),
        .init(bundle: "com.apple.driver.AppleT6020CLPC",   cpu: 0xe301_cd75, gpu: 0x8f34_cc7a, ane: 0x7415_fb0f, ram: 0x2624_4bb6, dcs: 0x5f31_a20f, chip: 0x9877_104c),
        .init(bundle: "com.apple.driver.AppleT6022CLPC",   cpu: 0x76f5_fd21, gpu: 0x9062_4499, ane: 0x3c09_7307, ram: 0xe8f2_ddf9, dcs: 0xfa86_5a91, chip: 0xef56_ddf3),
        .init(bundle: "com.apple.driver.AppleT6030CLPC",   cpu: 0xbe03_a01a, gpu: 0x472d_6c9c, ane: 0xb899_0c38, ram: 0x2380_9c0f, dcs: 0xb594_4c6a, chip: 0xd9ac_8450),
        .init(bundle: "com.apple.driver.AppleT6031CLPC",   cpu: 0xd81e_0084, gpu: 0x1085_f98b, ane: 0x313a_3be1, ram: 0x65ff_699d, dcs: 0x10cb_1f6a, chip: 0xfc3f_ce99),
        .init(bundle: "com.apple.driver.AppleT6032CLPC",   cpu: 0xf4a2_1308, gpu: 0x85e8_0513, ane: 0x63dc_8e25, ram: 0x63dc_aae5, dcs: 0x8cc1_3c13, chip: 0xfaa8_ecc3),
        .init(bundle: "com.apple.driver.AppleT6041CLPC",   cpu: 0x263c_f1f0, gpu: 0x22e4_cf59, ane: 0x7849_fb5c, ram: 0xfe93_2624, dcs: 0x8fc8_575c, chip: 0xf708_48a3),
        .init(bundle: "com.apple.driver.AppleT6050CLPC",   cpu: 0xd3ab_60bb, gpu: 0x27cd_4ce5, ane: 0x8c0f_1c59, ram: 0xf3c8_1737, dcs: 0x3d89_affa, chip: 0x958c_fda5),
        .init(bundle: "com.apple.driver.AppleT6050dCLPC",  cpu: 0x18b3_010e, gpu: 0xedec_a11a, ane: 0x188b_d883, ram: 0xa331_96f9, dcs: 0x0b3c_717e, chip: 0x9ee7_9a95),
        .init(bundle: "com.apple.driver.AppleT8103CLPCv3", cpu: 0x2cdd_31f2, gpu: 0x21be_cf42, ane: 0x0667_fb81, ram: 0xc0c2_0839, dcs: 0x31d3_e1e7, chip: 0xd685_8d06),
        .init(bundle: "com.apple.driver.AppleT8112CLPC",   cpu: 0xb543_5137, gpu: 0x638d_9d52, ane: 0xea08_9c36, ram: 0x8b6e_0faa, dcs: 0x9a6e_145a, chip: 0x824b_cad4),
        .init(bundle: "com.apple.driver.AppleT8122CLPC",   cpu: 0x54b5_1c99, gpu: 0xce2d_d9dc, ane: 0x960a_fe2f, ram: 0x0b96_41d3, dcs: 0x0d80_2b66, chip: 0x9709_cb31),
        .init(bundle: "com.apple.driver.AppleT8132CLPC",   cpu: 0x4a85_4d94, gpu: 0x3b3e_3b79, ane: 0x1ff4_a9ec, ram: 0x9a44_d225, dcs: 0xe340_48d2, chip: 0x6ab9_90d0),
        .init(bundle: "com.apple.driver.AppleT8140CLPC",   cpu: 0x9bf5_4436, gpu: 0xef70_589c, ane: 0x569d_941b, ram: 0x035f_5005, dcs: 0x5344_2391, chip: 0x7f14_616c),
        .init(bundle: "com.apple.driver.AppleT8142CLPC",   cpu: 0x4370_8744, gpu: 0x6a01_0933, ane: 0xbc5e_fdf0, ram: 0xe136_33aa, dcs: 0x2b8d_7fec, chip: 0xa65a_b9a8),
        .init(bundle: "com.apple.driver.AppleT8152CLPC",   cpu: 0x485d_4bfc, gpu: 0x1178_4654, ane: 0x9380_c6bb, ram: 0xe17c_13bf, dcs: 0x4e80_dc41, chip: 0xf6ed_063b),
    ]

    private var initialized = false
    private var api: API?
    private var subscription: AnyObject?
    private var subscribedChannels: CFMutableDictionary?
    private var previousSample: CFDictionary?
    private var previousTime: UInt64 = 0

    deinit {
        previousSample = nil
        subscribedChannels = nil
        subscription = nil
        if let handle = api?.handle {
            dlclose(handle)
        }
    }

    func reset() {
        previousSample = nil
        previousTime = 0
    }

    func sample() -> SoCPowerSnapshot? {
        if !initialized {
            setup()
            initialized = true
        }
        guard let api, let sub = subscription, let subbed = subscribedChannels else { return nil }
        guard let current = api.createSamples(Unmanaged.passUnretained(sub).toOpaque(), subbed, nil)?.takeRetainedValue() else { return nil }
        let now = DispatchTime.now().uptimeNanoseconds

        defer {
            previousSample = current
            previousTime = now
        }

        guard let prev = previousSample, now > previousTime else { return nil }
        let dt = Double(now - previousTime) / 1e9
        guard dt >= 0.05 else { return nil }

        guard let delta = api.createSamplesDelta(prev, current, nil)?.takeRetainedValue() else { return nil }

        var cpuW: Double?
        var gpuW: Double?
        var aneW: Double?
        var dramW: Double?
        var packageW: Double?

        _ = api.iterate(delta) { channel in
            guard let nameRef = api.channelGetName(channel)?.takeUnretainedValue(),
                  let unitRef = api.channelGetUnit(channel)?.takeUnretainedValue() else { return 0 }
            let name = nameRef as String
            let unit = unitRef as String
            let raw = api.simpleGetInt(channel, 0)
            guard let joules = PowerMath.energyToJoules(raw, unit: unit) else { return 0 }
            let watts = joules / dt
            guard PowerMath.isPlausibleWatts(watts) else { return 0 }

            switch name {
            case "CPU Energy":
                cpuW = (cpuW ?? 0) + watts
            case "GPU Energy":
                gpuW = (gpuW ?? 0) + watts
            case "ANE", "ANE0":
                aneW = (aneW ?? 0) + watts
            case "DRAM", "DRAM0":
                dramW = (dramW ?? 0) + watts
            case "Package Energy":
                packageW = (packageW ?? 0) + watts
            default:
                break
            }
            return 0
        }

        if cpuW == nil && gpuW == nil && aneW == nil && dramW == nil && packageW == nil {
            return nil
        }
        return SoCPowerSnapshot(cpuWatts: cpuW, gpuWatts: gpuW, aneWatts: aneW, dramWatts: dramW, packageWatts: packageW)
    }

    private func setup() {
        guard let handle = dlopen("/usr/lib/libIOReport.dylib", RTLD_LAZY) else { return }
        func sym<T>(_ name: String) -> T? {
            guard let ptr = dlsym(handle, name) else { return nil }
            return unsafeBitCast(ptr, to: T.self)
        }
        guard let copyChannelsInGroup: CopyChannelsInGroupFn = sym("IOReportCopyChannelsInGroup"),
              let createSubscription: CreateSubscriptionFn = sym("IOReportCreateSubscription"),
              let createSamples: CreateSamplesFn = sym("IOReportCreateSamples"),
              let createSamplesDelta: CreateSamplesDeltaFn = sym("IOReportCreateSamplesDelta"),
              let channelGetName: ChannelGetStringFn = sym("IOReportChannelGetChannelName"),
              let channelGetUnit: ChannelGetStringFn = sym("IOReportChannelGetUnitLabel"),
              let simpleGetInt: SimpleGetIntFn = sym("IOReportSimpleGetIntegerValue"),
              let iterate: IterateFn = sym("IOReportIterate") else {
            dlclose(handle)
            return
        }
        let loaded = API(
            handle: handle,
            copyChannelsInGroup: copyChannelsInGroup,
            createSubscription: createSubscription,
            createSamples: createSamples,
            createSamplesDelta: createSamplesDelta,
            channelGetName: channelGetName,
            channelGetUnit: channelGetUnit,
            simpleGetInt: simpleGetInt,
            iterate: iterate
        )

        // macOS 27+ 优先尝试 AppleCLPC 聚合能量通道；失败或旧系统回退 Energy Model。
        let osMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        if osMajor >= 27, let clpcDict = makeCLPCChannelRequest(), subscribe(api: loaded, channels: clpcDict) {
            self.api = loaded
            return
        }

        if let energy = loaded.copyChannelsInGroup("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue(),
           let mutable = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, energy),
           subscribe(api: loaded, channels: mutable) {
            self.api = loaded
            return
        }

        dlclose(handle)
    }

    private func subscribe(api: API, channels: CFMutableDictionary) -> Bool {
        var subbed: Unmanaged<CFMutableDictionary>?
        guard let sub = api.createSubscription(nil, channels, &subbed, 0, nil),
              let subscribedDict = subbed?.takeRetainedValue() else {
            return false
        }
        subscription = Unmanaged<AnyObject>.fromOpaque(sub).takeRetainedValue()
        subscribedChannels = subscribedDict
        return true
    }

    private func makeCLPCChannelRequest() -> CFMutableDictionary? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleCLPC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var driverID: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(service, &driverID) == KERN_SUCCESS else { return nil }

        var unmanagedProps: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &unmanagedProps, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let props = unmanagedProps?.takeRetainedValue() as? [String: Any],
              let bundle = props["CFBundleIdentifier"] as? String,
              let keys = Self.clpcKeys27.first(where: { $0.bundle == bundle }) else {
            return nil
        }

        let specs: [(UInt32, UInt32, String)] = [
            (16, keys.cpu, "CPU Energy"),
            (25, keys.gpu, "GPU Energy"),
            (24, keys.ane, "ANE"),
            (26, keys.ram, "DRAM"),
            (9,  keys.chip, "Package Energy"),
        ]

        let array = NSMutableArray(capacity: specs.count)
        let channelType: Int64 = 1 | (2 << 16) | (1 << 32)
        let unitNJ: Int64 = (3 << 56) | (118 << 32)

        for (index, key, name) in specs {
            let reportID = (UInt64(index) << 32) | UInt64(key)
            let channel = NSMutableDictionary(capacity: 6)
            channel["DriverID"] = NSNumber(value: Int64(bitPattern: driverID))
            channel["DriverName"] = "AppleCLPC"
            channel["IOReportGroupName"] = "CLPC"
            channel["IOReportSubGroupName"] = "Energy Counters"
            channel["IOReportChannelInfo"] = ["IOReportChannelUnit": NSNumber(value: unitNJ)]
            channel["LegendChannel"] = [
                NSNumber(value: Int64(bitPattern: reportID)),
                NSNumber(value: channelType),
                name,
            ]
            array.add(channel)
        }

        let req = NSMutableDictionary(capacity: 1)
        req["IOReportChannels"] = array
        return req as CFMutableDictionary
    }
}
#endif
