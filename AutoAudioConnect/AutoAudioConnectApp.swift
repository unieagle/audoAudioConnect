import SwiftUI
import AppKit
import CoreGraphics
import CoreAudio
import AudioToolbox
import Combine
import ServiceManagement

// MARK: - App Entry

@main
struct VisionProAirPodsMenuBarApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuPanel()
                .environmentObject(model)
                .frame(width: 380, height: 360)
        } label: {
            Image(systemName: model.isVisionProActive ? "headphones" : "headphones.circle")
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - UI

struct MenuPanel: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Toggle("启用自动切换音频到 AirPods", isOn: $model.enabled)
                Spacer()
            }
            HStack {
                Toggle("开机自动启动", isOn: $model.launchAtLogin)
                Spacer()
            }

            HStack(spacing: 8) {
                Text("AirPods 名称关键字：")
                TextField("例如 AirPods", text: $model.airPodsNameKeyword)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Vision Pro 虚拟显示器：")
                    Text(model.isVisionProActive ? "已连接" : "未连接")
                        .fontWeight(.semibold)
                }

                HStack {
                    Text("当前输出设备：")
                    Text(model.currentOutputName.isEmpty ? "（未知）" : model.currentOutputName)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                HStack(spacing: 8) {
                    Button("立即检测") { model.checkNow() }
                    Button("切到 AirPods") { model.switchAudioToAirPodsNow() }
                    Button("清空日志") { model.clearLogs() }
                    Spacer()
                    Button("退出") { NSApp.terminate(nil) }
                }
            }

            Divider()

            Text("日志")
                .font(.headline)

            ScrollView {
                Text(model.logs.joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .padding(12)
        .onAppear {
            // Ensure the app runs as a menu bar accessory without Dock icon; do this after NSApplication exists
            _ = NSApplication.shared
            NSApplication.shared.setActivationPolicy(.accessory)
            model.start()
        }
    }
}

// MARK: - Model

@MainActor
final class AppModel: ObservableObject {
    @Published var enabled: Bool = true
    @Published var launchAtLogin: Bool = false {
        didSet { applyLaunchAtLogin(launchAtLogin) }
    }
    @Published var airPodsNameKeyword: String = "AirPods"
    @Published var isVisionProActive: Bool = false
    @Published var currentOutputName: String = ""
    @Published var logs: [String] = []

    private var watcher: DisplayWatcher?
    private var pendingWorkItem: DispatchWorkItem?
    private var lastSwitchAt: Date = .distantPast

    func start() {
        if watcher != nil { return }

        // 同步登录启动状态（读取系统实际状态）
        launchAtLogin = SMAppService.mainApp.status == .enabled

        log("启动：注册显示器变更回调（事件驱动）")
        watcher = DisplayWatcher { [weak self] flags in
            self?.onDisplayChanged(flags: flags)
        }

        refreshCurrentOutput()
        checkNow()
    }

    func clearLogs() { logs.removeAll() }

    private func applyLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
                log("[设置] 已开启开机自动启动")
            } else {
                try SMAppService.mainApp.unregister()
                log("[设置] 已关闭开机自动启动")
            }
        } catch {
            log("[错误] 设置开机自启失败：\(error.localizedDescription)")
            // 回滚 UI 状态以反映系统真实状态
            let actual = (SMAppService.mainApp.status == .enabled)
            if actual != launchAtLogin { launchAtLogin = actual }
        }
    }

    func checkNow() {
        debounceEvaluate(reason: "手动检测")
    }

    func switchAudioToAirPodsNow() {
        Task { await switchAudioToAirPods(force: true) }
    }

    private func onDisplayChanged(flags: CGDisplayChangeSummaryFlags) {
        // beginConfigurationFlag 通常是变化开始的“中间态”，忽略，等结束再做判断
        if flags.contains(.beginConfigurationFlag) { return }
        debounceEvaluate(reason: "显示器变更回调 flags=\(flags.rawValue)")
    }

    private func debounceEvaluate(reason: String) {
        pendingWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            Task { await self.evaluate(reason: reason) }
        }
        pendingWorkItem = item
        // 稍微延迟一下，等系统显示器信息稳定（仍然不是轮询）
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: item)
    }

    private func evaluate(reason: String) async {
        log("[检测] \(reason) …")
        refreshCurrentOutput()

        let active = await detectVisionProVirtualDisplay()

        let prev = isVisionProActive
        isVisionProActive = active
        log("[结果] VisionProActive=\(active)")

        // 仅在 “未连接 -> 已连接” 这个沿触发自动切音频
        if enabled && active && !prev {
            await switchAudioToAirPods(force: false)
        }
    }

    private func switchAudioToAirPods(force: Bool) async {
        // 防抖：避免同一次连接过程中多次回调导致重复切换
        let now = Date()
        if !force, now.timeIntervalSince(lastSwitchAt) < 6 {
            log("[跳过] 距离上次切换太近（<6s）")
            return
        }
        lastSwitchAt = now

        let keyword = airPodsNameKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let match = keyword.isEmpty ? "AirPods" : keyword

        log("[动作] 尝试将默认输出切换到名称包含「\(match)」的设备")

        do {
            let ok = try AudioSwitcher.setDefaultOutputDevice(containing: match)
            refreshCurrentOutput()
            log(ok ? "[成功] 已切换输出到：\(currentOutputName)" :
                     "[失败] 未找到匹配设备或设置失败（AirPods 可能不在可用状态）")
        } catch {
            log("[错误] \(error.localizedDescription)")
        }
    }

    private func refreshCurrentOutput() {
        currentOutputName = (try? AudioSwitcher.currentDefaultOutputName()) ?? ""
    }

    private func log(_ s: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        logs.append("[\(ts)] \(s)")
        if logs.count > 400 { logs.removeFirst(logs.count - 400) }
    }
}

/// 后台检测 Vision Pro 虚拟显示器状态（脱离主 actor）
func detectVisionProVirtualDisplay() async -> Bool {
    await Task.detached(priority: .utility) {
        await VisionProDetector.isVisionProVirtualDisplayActive()
    }.value
}

// MARK: - Display watcher (event-driven)

fileprivate func DisplayWatcherCallback(_ display: CGDirectDisplayID, _ flags: CGDisplayChangeSummaryFlags, _ userInfo: UnsafeMutableRawPointer?) {
    DisplayWatcher.shared?.handler(flags)
}

final class DisplayWatcher {
    fileprivate let handler: (CGDisplayChangeSummaryFlags) -> Void

    init(handler: @escaping (CGDisplayChangeSummaryFlags) -> Void) {
        self.handler = handler
        DisplayWatcher.shared = self
        CGDisplayRegisterReconfigurationCallback(DisplayWatcherCallback, nil)
    }

    deinit {
        CGDisplayRemoveReconfigurationCallback(DisplayWatcherCallback, nil)
    }

    fileprivate static var shared: DisplayWatcher?
}

// MARK: - Vision Pro detector (system_profiler parsing)
//
// 匹配条件严格只用你指定的三行：
//   Main Display: Yes
//   Connection Type: AirPlay
//   Virtual Device: Yes

enum VisionProDetector {
    nonisolated static func isVisionProVirtualDisplayActive() async -> Bool {
        let (code, out, err) = await Shell.run("/usr/sbin/system_profiler", ["SPDisplaysDataType"])
        guard code == 0 else { _ = err; return false }
        return parseDisplays(out)
    }

    nonisolated private static func parseDisplays(_ text: String) -> Bool {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var inDisplays = false
        var current: [String: String] = [:]

        func matches(_ dict: [String: String]) -> Bool {
            let main = dict["Main Display"]?.lowercased() == "yes"
            let conn = dict["Connection Type"]?.lowercased() == "airplay"
            let virt = dict["Virtual Device"]?.lowercased() == "yes"
            return main && conn && virt
        }

        for raw in lines {
            let line = raw

            if line.contains("Displays:") {
                inDisplays = true
                continue
            }
            if !inDisplays { continue }

            // 新显示器块通常是以 ":" 结尾的一行（比如 "Sidecar Display:"）
            // 我们遇到新的块时，先判断上一个块是否匹配
            if line.trimmingCharacters(in: .whitespaces).hasSuffix(":"),
               line.contains(":"),
               line.trimmingCharacters(in: .whitespaces).count > 1,
               !line.trimmingCharacters(in: .whitespaces).contains("Displays:") {

                if !current.isEmpty, matches(current) { return true }
                current.removeAll()
                continue
            }

            // 解析 "Key: Value"
            if let idx = line.firstIndex(of: ":") {
                let key = String(line[..<idx]).trimmingCharacters(in: .whitespaces)
                let val = String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
                if !key.isEmpty { current[key] = val }
            }
        }

        // 最后一个块
        if !current.isEmpty, matches(current) { return true }
        return false
    }
}

// MARK: - Audio switcher (CoreAudio)
// 等价于你在菜单栏声音里点选输出设备：设置 Default Output Device
enum AudioSwitcherError: Error, LocalizedError {
    case noMatchingDevice
    case coreAudio(OSStatus)

    var errorDescription: String? {
        switch self {
        case .noMatchingDevice:
            return "未找到匹配的输出设备"
        case .coreAudio(let s):
            return "CoreAudio 调用失败（OSStatus=\(s)）"
        }
    }
}

enum AudioSwitcher {
    static func setDefaultOutputDevice(containing nameSubstr: String) throws -> Bool {
        let system = AudioObjectID(kAudioObjectSystemObject)

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size)
        guard status == noErr else { throw AudioSwitcherError.coreAudio(status) }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        status = AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids)
        guard status == noErr else { throw AudioSwitcherError.coreAudio(status) }

        // 找第一个名字匹配的输出设备
        for id in ids {
            guard deviceHasOutput(id) else { continue }
            guard let name = deviceName(id) else { continue }
            if name.localizedCaseInsensitiveContains(nameSubstr) {
                try setDefaultOutput(id)
                return true
            }
        }

        return false
    }

    static func currentDefaultOutputName() throws -> String {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &deviceID)
        guard status == noErr else { throw AudioSwitcherError.coreAudio(status) }

        return deviceName(deviceID) ?? ""
    }

    private static func setDefaultOutput(_ id: AudioDeviceID) throws {
        var dev = id
        let system = AudioObjectID(kAudioObjectSystemObject)
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)

        // 默认输出（媒体音频）
        var outAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectSetPropertyData(system, &outAddr, 0, nil, size, &dev)
        guard status == noErr else { throw AudioSwitcherError.coreAudio(status) }

        // 可选：系统提示音也跟随（你不需要可以删掉）
        var sysAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectSetPropertyData(system, &sysAddr, 0, nil, size, &dev)
    }

    private static func deviceName(_ id: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var size: UInt32 = 0
        let status1 = AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size)
        guard status1 == noErr else { return nil }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<UInt8>.alignment)
        defer { buffer.deallocate() }
        let status2 = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, buffer)
        guard status2 == noErr else { return nil }
        let cfStr = buffer.bindMemory(to: CFString.self, capacity: 1).pointee
        return cfStr as String
    }

    private static func deviceHasOutput(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr else { return false }

        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }

        let abl = raw.assumingMemoryBound(to: AudioBufferList.self)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, abl) == noErr else { return false }

        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        let channels = buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
        return channels > 0
    }
}

// MARK: - Shell helper

enum Shell {
    @discardableResult
    static func run(_ executable: String, _ args: [String]) async -> (Int32, String, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args

        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe

        do {
            // Launch the process on the main actor to satisfy API isolation, then continue off-main.
            try await MainActor.run {
                try p.run()
            }
        } catch {
            return (127, "", "Failed to run \(executable): \(error)")
        }

        // Perform blocking reads off the main actor.
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()

        return (p.terminationStatus,
                String(data: outData, encoding: .utf8) ?? "",
                String(data: errData, encoding: .utf8) ?? "")
    }
}

