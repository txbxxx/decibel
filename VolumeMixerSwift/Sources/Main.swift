import SwiftUI
import AppKit
import Darwin
import ApplicationServices

struct AppItem: Decodable, Equatable, Identifiable {
    let pid: Int32
    let name: String
    let volume: Double
    let muted: Bool
    let playing: Bool
    let device: String
    var id: Int32 { pid }
}

struct Snapshot: Decodable {
    let output: String
    let error: String
    let perm: Int
    let apps: [AppItem]
}

struct OutputDevice: Decodable, Identifiable {
    let uid: String
    let name: String
    let current: Bool
    let kind: String?   // 引擎按传输方式/数据源归类："headphones" | "speaker"
    var id: String { uid }
    var symbolName: String { kind == "headphones" ? "headphones" : "hifispeaker.fill" }
}

enum SortMode: String, CaseIterable, Identifiable {
    case frequent, az, za, recent
    var id: String { rawValue }
    var title: String {
        switch self {
        case .frequent: return "常用优先"
        case .az: return "名称 A → Z"
        case .za: return "名称 Z → A"
        case .recent: return "最近播放"
        }
    }
}

final class Store: ObservableObject {
    @Published var apps: [AppItem] = []
    @Published var output: String = "输出设备"
    @Published var errorText: String = ""
    @Published var perm: Int = 0
    @Published var icons: [Int32: NSImage] = [:]
    @Published var query: String = ""
    @Published var sortMode: SortMode = SortMode(rawValue: UserDefaults.standard.string(forKey: "sortMode") ?? "") ?? .frequent
    @Published var outputs: [OutputDevice] = []
    @Published var showOutputs: Bool = false
    @Published var nowPlaying: AppItem?
    @Published var axTrusted: Bool = AXIsProcessTrusted()
    @Published var btBattery: [String: Int] = [:]
    @Published var btDevices: [BTDevice] = []
    @Published var animConfig: BTAnimConfig = BTAnimConfig()
    var onBTConnected: ((BTDevice) -> Void)?
    var onOpenAnimSettings: (() -> Void)?
    private var btKnown: Set<String>?
    private var btFetchedAt: Double = 0
    private var btBatteryFetchedAt: Double = 0
    private var btFetching = false
    private var btRetries: [String: Int] = [:]
    private var usage: [String: Int] = (UserDefaults.standard.dictionary(forKey: "usage") as? [String: Int]) ?? [:]
    private var lastPlayed: [String: Double] = (UserDefaults.standard.dictionary(forKey: "lastPlayed") as? [String: Double]) ?? [:]
    private var timer: Timer?
    private var outputsFetchedAt: Double = 0

    init() {
        animConfig = BTAnimStore.load()
        vm_start()
        vm_request_permission()
        refresh()
        refreshOutputs()
        refreshBT()
        let t = Timer(timeInterval: 0.45, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    var visibleApps: [AppItem] {
        var list = apps
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { list = list.filter { $0.name.localizedCaseInsensitiveContains(q) } }
        switch sortMode {
        case .az:
            list.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .za:
            list.sort { $0.name.localizedStandardCompare($1.name) == .orderedDescending }
        case .recent:
            list.sort { a, b in
                let ta = lastPlayed[a.name] ?? 0, tb = lastPlayed[b.name] ?? 0
                if ta != tb { return ta > tb }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        case .frequent:
            list.sort { a, b in
                let ua = usage[a.name] ?? 0, ub = usage[b.name] ?? 0
                if ua != ub { return ua > ub }
                let ta = lastPlayed[a.name] ?? 0, tb = lastPlayed[b.name] ?? 0
                if ta != tb { return ta > tb }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
        return list
    }

    func setSort(_ m: SortMode) {
        sortMode = m
        UserDefaults.standard.set(m.rawValue, forKey: "sortMode")
    }

    func bumpUsage(_ name: String) {
        usage[name, default: 0] += 1
        UserDefaults.standard.set(usage, forKey: "usage")
    }

    func refresh() {
        guard let cstr = vm_snapshot_json() else { return }
        defer { vm_free(cstr) }
        let data = Data(String(cString: cstr).utf8)
        guard let snap = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }
        if snap.output != output { output = snap.output }
        if snap.error != errorText { errorText = snap.error }
        if snap.perm != perm { perm = snap.perm }
        if snap.apps != apps { apps = snap.apps }
        let now = Date().timeIntervalSince1970
        var lpChanged = false
        for a in snap.apps where a.playing {
            if now - (lastPlayed[a.name] ?? 0) > 5 { lastPlayed[a.name] = now; lpChanged = true }
        }
        if lpChanged { UserDefaults.standard.set(lastPlayed, forKey: "lastPlayed") }
        let np = snap.apps.filter { $0.playing }.max { a, b in
            let ta = lastPlayed[a.name] ?? 0, tb = lastPlayed[b.name] ?? 0
            if ta != tb { return ta < tb }
            return a.name < b.name
        }
        if np?.pid != nowPlaying?.pid { nowPlaying = np }
        let ax = AXIsProcessTrusted()
        if ax != axTrusted { axTrusted = ax }
        var fresh: [Int32: NSImage] = [:]
        for a in snap.apps {
            if let ic = icons[a.pid] { fresh[a.pid] = ic }
            else if let ra = NSRunningApplication(processIdentifier: a.pid), let ic = ra.icon { fresh[a.pid] = ic }
            else if let ic = ownerAppIcon(a.pid) { fresh[a.pid] = ic }
        }
        if Set(fresh.keys) != Set(icons.keys) { icons = fresh }
        if now - outputsFetchedAt > 3 { refreshOutputs() }
        if now - btFetchedAt > 1 { refreshBT() }
    }

    func refreshBT() {
        btFetchedAt = Date().timeIntervalSince1970
        guard let c = vm_bt_devices_json() else { return }
        defer { vm_free(c) }
        guard let raw = try? JSONDecoder().decode([BTDevice].self, from: Data(String(cString: c).utf8)) else { return }
        // In-process battery goes stale (stays 0 after a reconnect), so live values come from a short-lived child process.
        let list = raw.map { BTDevice(name: $0.name, type: $0.type, battery: btBattery[$0.name] ?? -1) }
        if btDevices != list { btDevices = list }
        var remembered = false
        for d in list where animConfig.remember(d.name) { remembered = true }
        if remembered { BTAnimStore.save(animConfig) }
        let names = Set(list.map { $0.name })
        if let known = btKnown {
            for d in list where !known.contains(d.name) {
                btRetries[d.name] = 0
                onBTConnected?(d)
            }
        }
        btKnown = names
        let pending = raw.contains { btBattery[$0.name] == nil && (btRetries[$0.name] ?? 0) < 4 }
        if Date().timeIntervalSince1970 - btBatteryFetchedAt > (pending ? 2 : 15) { fetchBTBattery() }
    }

    private func fetchBTBattery() {
        guard !btFetching, let exe = Bundle.main.executableURL else { return }
        btFetching = true
        btBatteryFetchedAt = Date().timeIntervalSince1970
        DispatchQueue.global(qos: .utility).async {
            let p = Process()
            p.executableURL = exe
            p.arguments = ["--bt-json"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            let out = (try? p.run()) != nil ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
            if p.isRunning { p.waitUntilExit() }
            let list = (try? JSONDecoder().decode([BTDevice].self, from: out)) ?? []
            DispatchQueue.main.async {
                var m: [String: Int] = [:]
                for d in list where d.battery >= 0 { m[d.name] = d.battery }
                if self.btBattery != m { self.btBattery = m }
                for d in self.btDevices {
                    if m[d.name] == nil { self.btRetries[d.name, default: 0] += 1 } else { self.btRetries[d.name] = 0 }
                }
                self.btFetching = false
                // Pull freshly fetched battery into the published device list for the panel and toast.
                let merged = self.btDevices.map { BTDevice(name: $0.name, type: $0.type, battery: m[$0.name] ?? -1) }
                if self.btDevices != merged { self.btDevices = merged }
            }
        }
    }

    func setVolume(_ pid: Int32, _ v: Double) {
        if let cur = apps.first(where: { $0.pid == pid }), cur.muted { vm_set_muted(pid, 0) }
        vm_set_volume(pid, v)
        if let i = apps.firstIndex(where: { $0.pid == pid }) {
            var copy = apps
            copy[i] = AppItem(pid: pid, name: copy[i].name, volume: (v * 1000).rounded() / 1000, muted: false, playing: copy[i].playing, device: copy[i].device)
            apps = copy
        }
    }

    func toggleMute(_ app: AppItem) {
        vm_set_muted(app.pid, app.muted ? 0 : 1)
        bumpUsage(app.name)
        if let i = apps.firstIndex(where: { $0.pid == app.pid }) {
            var copy = apps
            copy[i] = AppItem(pid: app.pid, name: app.name, volume: app.volume, muted: !app.muted, playing: app.playing, device: app.device)
            apps = copy
        }
    }

    // 默认输出卡片/跟随系统默认的应用行都显示当前默认设备的类型图标（耳机 or 喇叭）。
    var currentOutputSymbol: String {
        (outputs.first { $0.current } ?? outputs.first { $0.name == output })?.symbolName ?? "hifispeaker.fill"
    }

    func outputSymbol(for app: AppItem) -> String {
        if app.device.isEmpty { return currentOutputSymbol }
        return outputs.first { $0.uid == app.device }?.symbolName ?? "hifispeaker.fill"
    }

    func deviceEmoji(for deviceName: String) -> String? {
        animConfig.icon(forDeviceName: deviceName)
    }

    var currentOutputEmoji: String? { deviceEmoji(for: output) }

    func outputEmoji(for app: AppItem) -> String? {
        if app.device.isEmpty { return currentOutputEmoji }
        guard let d = outputs.first(where: { $0.uid == app.device }) else { return nil }
        return deviceEmoji(for: d.name)
    }

    // 输出菜单里每项前面给个能区分的图标：自定义 emoji 优先，否则按类型默认 🎧 / 🔊。
    func menuIcon(for d: OutputDevice) -> String {
        deviceEmoji(for: d.name) ?? (d.kind == "headphones" ? "🎧" : "🔊")
    }

    func refreshOutputs() {
        guard let c = vm_outputs_json() else { return }
        defer { vm_free(c) }
        if let d = try? JSONDecoder().decode([OutputDevice].self, from: Data(String(cString: c).utf8)) {
            outputs = d
            outputsFetchedAt = Date().timeIntervalSince1970
        }
    }

    func setOutput(_ uid: String) {
        if vm_set_output(uid) == 0 { showOutputs = false }
    }

    func setAppDevice(_ pid: Int32, _ uid: String) {
        vm_set_app_device(pid, uid)
        if let i = apps.firstIndex(where: { $0.pid == pid }) {
            var copy = apps
            copy[i] = AppItem(pid: pid, name: copy[i].name, volume: copy[i].volume, muted: copy[i].muted, playing: copy[i].playing, device: uid)
            apps = copy
        }
    }

    func activate(_ app: AppItem) {
        if let ra = NSRunningApplication(processIdentifier: app.pid) {
            ra.activate(options: [.activateAllWindows])
            return
        }
        // helper process representative: activate the owning .app bundle instead
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard proc_pidpath(app.pid, &buf, UInt32(buf.count)) > 0 else { return }
        let path = String(cString: buf)
        guard let r = path.range(of: ".app/") else { return }
        let appURL = URL(fileURLWithPath: String(path[..<r.lowerBound]) + ".app")
        NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
    }

    func media(_ cmd: Int32) {
        // Posting media keys requires Accessibility permission; without it the events are dropped silently.
        if !AXIsProcessTrusted() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
            return
        }
        _ = vm_media_command(cmd)
    }
}

private func openAXSettings() {
    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
        NSWorkspace.shared.open(u)
    }
}

// Helper processes (e.g. Chrome's audio helper) aren't in NSRunningApplication; walk the executable path up to the enclosing .app and take that icon.
private func ownerAppIcon(_ pid: Int32) -> NSImage? {
    var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
    let path = String(cString: buf)
    guard let r = path.range(of: ".app/") else { return nil }
    let appPath = String(path[..<r.lowerBound]) + ".app"
    guard FileManager.default.fileExists(atPath: appPath) else { return nil }
    return NSWorkspace.shared.icon(forFile: appPath)
}

struct PanelView: View {
    @ObservedObject var store: Store

    var body: some View {
        ZStack(alignment: .topTrailing) {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("声音")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.primary)
                Spacer()
                Menu {
                    ForEach(SortMode.allCases) { m in
                        Button { store.setSort(m) } label: {
                            if m == store.sortMode { Label(m.title, systemImage: "checkmark") } else { Text(m.title) }
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("排序方式")
                Button { store.onOpenAnimSettings?() } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("连接动画设置")
                Button { NSApp.terminate(nil) } label: {
                    Image(systemName: "power")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("退出分贝")
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 9)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField("搜索应用", text: $store.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                if !store.query.isEmpty {
                    Button { store.query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.45))
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .padding(.horizontal, 14)
            .padding(.bottom, 8)

            VStack(spacing: 0) {
                Button {
                    store.showOutputs.toggle()
                    if store.showOutputs { store.refreshOutputs() }
                } label: {
                    HStack(spacing: 10) {
                        Group {
                            if let e = store.currentOutputEmoji {
                                Text(e).font(.system(size: 17))
                            } else {
                                Image(systemName: store.currentOutputSymbol)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .frame(width: 30, height: 30)
                        .background(Color.accentColor.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(store.output)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(store.btBattery[store.output].map { "输出设备 · 电量 \($0)%" } ?? "输出设备")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: store.showOutputs ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if store.showOutputs {
                    Divider().opacity(0.5).padding(.horizontal, 10)
                    VStack(spacing: 0) {
                        ForEach(store.outputs) { d in
                            Button {
                                store.setOutput(d.uid)
                            } label: {
                                HStack(spacing: 8) {
                                    if let e = store.deviceEmoji(for: d.name) {
                                        Text(e).font(.system(size: 13)).frame(width: 18)
                                    } else {
                                        Image(systemName: d.symbolName)
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 18)
                                    }
                                    Text(d.name)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 0)
                                    if let b = store.btBattery[d.name] {
                                        Text("\(b)%")
                                            .font(.system(size: 10.5))
                                            .monospacedDigit()
                                            .foregroundStyle(.secondary)
                                    }
                                    if d.current {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .background(Color.white.opacity(0.45))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 14)
            .padding(.bottom, 8)

            mediaBar
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

            if store.perm == 1 {
                Text("还没有「系统音频录制」权限：到 系统设置 → 隐私与安全性 → 屏幕与系统音频录制 打开「分贝」，再重新打开应用。")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 6)
            }

            if !store.errorText.isEmpty {
                Text(store.errorText)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 6)
            }

            if store.apps.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "speaker.slash")
                        .font(.system(size: 20))
                        .foregroundStyle(.tertiary)
                    Text("现在没有可调节的应用")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 26)
            } else if store.visibleApps.isEmpty {
                Text("没有匹配的应用")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 22)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(store.visibleApps.enumerated()), id: \.element.id) { idx, app in
                            AppRow(app: app, icon: store.icons[app.pid], store: store, showDivider: idx > 0)
                        }
                    }
                }
                .frame(maxHeight: 300)
            }
        }
        }
        .frame(width: 312)
        .padding(.bottom, 10)
        .background(Color.clear)
    }

    private var mediaBar: some View {
        let playing = store.nowPlaying
        return HStack(spacing: 8) {
            Group {
                if let p = playing, let ic = store.icons[p.pid] {
                    Image(nsImage: ic).resizable()
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 20, height: 20)
            if store.axTrusted {
                Text(playing.map { "\($0.name) 正在播放" } ?? "未在播放")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(playing == nil ? Color.secondary : Color.primary)
                    .lineLimit(1)
            } else {
                Button("点此开启辅助功能权限") { openAXSettings() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .help("播放/切歌按钮需要「辅助功能」权限才能发送系统媒体键")
            }
            Spacer(minLength: 0)
            mediaButton("backward.fill", 2, "上一首")
            mediaButton(playing == nil ? "play.fill" : "pause.fill", 0, playing == nil ? "播放" : "暂停")
            mediaButton("forward.fill", 1, "下一首")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.45))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func mediaButton(_ symbol: String, _ cmd: Int32, _ help: String) -> some View {
        Button { store.media(cmd) } label: {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

struct AppRow: View {
    let app: AppItem
    let icon: NSImage?
    @ObservedObject var store: Store
    let showDivider: Bool

    private var deviceName: String {
        store.outputs.first(where: { $0.uid == app.device })?.name ?? "自定义设备"
    }

    var body: some View {
        HStack(spacing: 10) {
            Button { store.activate(app) } label: {
                iconView
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("切换到 \(app.name)")
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Button { store.activate(app) } label: {
                        Text(app.name)
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                            .opacity(app.muted ? 0.5 : 1)
                    }
                    .buttonStyle(.plain)
                    .help("切换到 \(app.name)")
                    Spacer(minLength: 0)
                    Text(app.muted ? "已静音" : "\(Int((app.volume * 100).rounded()))%")
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    Slider(value: Binding(
                        get: { app.volume },
                        set: { store.setVolume(app.pid, $0) }
                    ), in: 0...1, onEditingChanged: { editing in
                        if !editing { store.bumpUsage(app.name) }
                    })
                    .controlSize(.mini)
                    .tint(.accentColor)
                    Button(action: { store.toggleMute(app) }) {
                        Image(systemName: app.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 12, weight: .medium))
                            .frame(width: 24, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(app.muted ? Color.accentColor : Color.secondary)
                    .help(app.muted ? "取消静音" : "静音")
                    Menu {
                        Button { store.setAppDevice(app.pid, "") } label: {
                            if app.device.isEmpty { Label("跟随系统默认", systemImage: "checkmark") } else { Text("跟随系统默认") }
                        }
                        ForEach(store.outputs) { d in
                            Button { store.setAppDevice(app.pid, d.uid) } label: {
                                if app.device == d.uid {
                                    Label("\(store.menuIcon(for: d)) \(d.name)", systemImage: "checkmark")
                                } else {
                                    Text("\(store.menuIcon(for: d)) \(d.name)")
                                }
                            }
                        }
                    } label: {
                        Group {
                            if let e = store.outputEmoji(for: app) {
                                Text(e).font(.system(size: 14))
                            } else {
                                Image(systemName: store.outputSymbol(for: app))
                                    .font(.system(size: 12, weight: .medium))
                            }
                        }
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .foregroundStyle(app.device.isEmpty ? Color.secondary : Color.accentColor)
                    .help(app.device.isEmpty ? "输出：跟随系统（\(store.output)）" : "输出：\(deviceName)")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .overlay(alignment: .top) {
            if showDivider {
                Divider().opacity(0.5).padding(.horizontal, 16)
            }
        }
        .opacity(app.muted ? 0.8 : 1)
    }

    @ViewBuilder private var iconView: some View {
        if let icon {
            Image(nsImage: icon).resizable()
        } else {
            Image(systemName: "app.fill")
                .font(.system(size: 18))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.secondary.opacity(0.12))
        }
    }
}

struct BTToastView: View {
    @ObservedObject var store: Store
    let device: BTDevice
    let start: Date
    // Battery is often reported a moment after connect; observe the polled list so the toast fills it in.
    private var cur: BTDevice { store.btDevices.first(where: { $0.name == device.name }) ?? device }

    var body: some View {
        BTConnectAnimationView(device: cur, config: store.animConfig.config(for: cur.name), start: start)
            .frame(width: 300, height: 124)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
    }
}

// Connection toast sits below the menu bar without stealing focus; transient NSPanel avoids notification permissions.
final class BTToastController {
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    func show(_ device: BTDevice, store: Store) {
        let config = store.animConfig.config(for: device.name)
        if config.style == .none { return }
        let w: CGFloat = 300, h: CGFloat = 124
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.level = .statusBar
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel = p
        }
        guard let p = panel else { return }
        let start = Date()
        p.contentView = NSHostingView(rootView: BTToastView(store: store, device: device, start: start))
        p.setContentSize(NSSize(width: w, height: h))
        if let f = NSScreen.main?.visibleFrame {
            p.setFrameOrigin(NSPoint(x: f.maxX - w - 12, y: f.maxY - h - 12))
        }
        p.orderFrontRegardless()
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.panel?.orderOut(nil)
            self?.panel?.contentView = nil
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6 + config.holdSeconds, execute: work)
    }
}

@main
struct VolumeMixerMain {
    // NSApplication.delegate 是 weak 引用，这里必须自己强持有，
    // 否则 ARC 可能在 run() 之前就把 delegate 连带 store 一起释放掉。
    private static let delegate = AppDelegate()

    static func main() {
        if CommandLine.arguments.contains("--bt-json") {
            if let c = vm_bt_devices_json() { print(String(cString: c)); vm_free(c) }
            exit(0)
        }
        let app = NSApplication.shared
        app.delegate = VolumeMixerMain.delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    let popover = NSPopover()
    let store = Store()
    let btToast = BTToastController()
    let animSettings = BTAnimSettingsController()
    var monitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            let img = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: "音量")
            img?.isTemplate = true
            button.image = img
            button.toolTip = "分贝 · 按应用调音量"
            button.target = self
            button.action = #selector(togglePopover(_:))
        }
        popover.behavior = .transient
        popover.animates = true
        store.onOpenAnimSettings = { [weak self] in
            guard let self else { return }
            self.animSettings.show(store: self.store)
        }
        store.onBTConnected = { [weak self] dev in
            guard let self else { return }
            self.btToast.show(dev, store: self.store)
        }
        let hosting = NSHostingController(rootView: PanelView(store: store))
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.popover.performClose(nil)
        }
    }

    @objc func togglePopover(_ sender: Any?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        vm_shutdown()
    }
}
