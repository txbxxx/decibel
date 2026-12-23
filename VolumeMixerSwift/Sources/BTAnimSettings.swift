import SwiftUI
import AppKit
import UniformTypeIdentifiers

// 样式卡片里的实时动效预览
struct StylePreview: View {
    let style: BTAnimStyle
    let assetID: String?
    let icon: String?
    @State private var start = Date()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { ctx in
            let elapsed = ctx.date.timeIntervalSince(start)
            BTConnectArt(style: style, type: "蓝牙耳机", t: min(elapsed / 1.6, 1), elapsed: elapsed,
                         assetID: assetID, icon: icon)
                .frame(width: 64, height: 64)
                .clipped()
        }
    }
}

// 原生 emoji 网格选择器（数据来自系统 Apple Color Emoji 字体）。
struct EmojiPickerPopover: View {
    let onPick: (String) -> Void
    @State private var query = ""
    private let columns = Array(repeating: GridItem(.fixed(28), spacing: 2), count: 9)

    var body: some View {
        VStack(spacing: 6) {
            TextField("搜索 emoji（英文名，如 cat）", text: $query)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
            ScrollView {
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(EmojiCatalog.search(query), id: \.self) { e in
                        Button {
                            onPick(e)
                        } label: {
                            Text(e)
                                .font(.system(size: 20))
                                .frame(width: 28, height: 28)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(10)
        .frame(width: 292, height: 292)
    }
}

// Pick a remembered device on the left, then configure its connection animation on the right.
struct BTAnimSettingsView: View {
    @ObservedObject var store: Store
    @State private var config: BTAnimConfig
    @State private var selected: String = ""
    @State private var newName: String = ""
    @State private var status: String = ""
    @State private var previewStart = Date()
    @State private var showEmojiPicker = false

    init(store: Store) {
        self.store = store
        _config = State(initialValue: store.animConfig)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("连接动画")
                .font(.system(size: 14, weight: .bold))
            Text("蓝牙设备连接时弹出的动画与显示内容，按设备单独设置。连接过的设备会自动记在这里。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            HStack(alignment: .top, spacing: 12) {
                deviceList
                Divider()
                configPane
            }
            .frame(height: 450)

            HStack(spacing: 6) {
                TextField("手动添加设备名", text: $newName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                    .frame(width: 160)
                Button("添加") {
                    let n = newName.trimmingCharacters(in: .whitespaces)
                    guard !n.isEmpty else { return }
                    config.known.append(n)
                    selected = n
                    newName = ""
                }
                .font(.system(size: 11))
                .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                Spacer()
                Text(status).font(.system(size: 11)).foregroundStyle(.secondary)
                Button("全部恢复默认") {
                    config = withKnownMerged(BTAnimConfig(known: config.known))
                    store.animConfig = config
                    BTAnimStore.save(config)
                    status = "已恢复默认"
                }
                .font(.system(size: 11))
                Button("保存") {
                    let merged = withKnownMerged(config)
                    store.animConfig = merged
                    BTAnimStore.save(merged)
                    config = merged
                    status = "已保存"
                }
                .font(.system(size: 11))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 540)
        .onChange(of: selected) { _, _ in previewStart = Date() }
    }

    private var deviceList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("设备").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(config.known, id: \.self) { name in
                        Button {
                            selected = name
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: selected == name ? "largecircle.fill.circle" : "circle")
                                    .font(.system(size: 10))
                                Text(name).font(.system(size: 12, weight: selected == name ? .semibold : .regular))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(selected == name ? Color.accentColor.opacity(0.15) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if config.known.isEmpty {
                        Text("还没有连接过蓝牙设备")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                    }
                }
            }
        }
        .frame(width: 170)
    }

    @ViewBuilder
    private var configPane: some View {
        if !selected.isEmpty {
            let name = selected
            let cur = config.devices[name] ?? BTDeviceConfig()
            VStack(alignment: .leading, spacing: 10) {
                Text(name).font(.system(size: 12.5, weight: .bold)).lineLimit(1)

                // 弹窗实际外观预览
                ZStack {
                    if cur.style == .none {
                        Text("该设备连接时不弹窗")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    } else {
                        BTConnectAnimationView(device: BTDevice(name: name, type: deviceType(name), battery: 50),
                                               config: cur, start: previewStart)
                            .frame(width: 300, height: 124)
                    }
                }
                .frame(width: 300, height: 124)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                Text("动画样式").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    ForEach([BTAnimStyle.custom, .symbol, .cat, .dog], id: \.self) { s in
                        styleCard(s, name: name)
                    }
                }
                .id(cur.style)   // 换样式时让卡片动画重播

                iconRow(name: name, type: deviceType(name))

                HStack(spacing: 10) {
                    flag("名称", on: cur.showName) { update(name) { $0.showName.toggle() } }
                    flag("类型", on: cur.showType) { update(name) { $0.showType.toggle() } }
                    flag("电量", on: cur.showBattery) { update(name) { $0.showBattery.toggle() } }
                    Button {
                        update(name) { $0.style = ($0.style == .none) ? .symbol : .none }
                        previewStart = Date()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: cur.style == .none ? "checkmark.square.fill" : "square")
                                .font(.system(size: 11))
                            Text("不弹窗").font(.system(size: 11))
                        }
                        .foregroundStyle(cur.style == .none ? Color.primary : Color.secondary)
                    }
                    .buttonStyle(.plain)
                }

                Stepper(value: Binding(
                    get: { cur.holdSeconds },
                    set: { v in update(name) { $0.holdSeconds = v } }
                ), in: 1...10, step: 0.5) {
                    Text("停留 \(cur.holdSeconds, specifier: "%.1f")s")
                        .font(.system(size: 11)).monospacedDigit()
                }
                .frame(width: 220, alignment: .leading)

                if cur.style == .custom {
                    customRow(name: name)
                }

                HStack(spacing: 8) {
                    Button("重置该设备") {
                        update(name) { _ = $0 }
                        config.devices.removeValue(forKey: name)
                        status = "已重置 \(name)"
                    }
                    .font(.system(size: 11))
                    Button("忘记该设备") {
                        config.devices.removeValue(forKey: name)
                        config.known.removeAll { $0 == name }
                        selected = ""
                        status = "已移除 \(name)"
                    }
                    .font(.system(size: 11))
                }
            }
            .frame(width: 320, alignment: .leading)
        } else {
            Text("在左边选一个设备来配置它的连接动画。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // 每张卡片实时播放该样式的动效，选中的高亮
    private func styleCard(_ s: BTAnimStyle, name: String) -> some View {
        let cfg = config.devices[name] ?? BTDeviceConfig()
        let on = cfg.style == s
        return Button {
            update(name) { $0.style = s }
            previewStart = Date()
        } label: {
            VStack(spacing: 2) {
                StylePreview(style: s, assetID: cfg.customAsset, icon: cfg.resolvedIcon(forType: deviceType(name)))
                Text(styleTitle(s)).font(.system(size: 9.5))
            }
            .padding(.vertical, 4)
            .frame(width: 72, height: 96)
            .background(on ? Color.accentColor.opacity(0.14) : Color.clear)
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(on ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: on ? 1.5 : 1))
        }
        .buttonStyle(.plain)
    }

    private func styleTitle(_ s: BTAnimStyle) -> String {
        switch s {
        case .custom: return "自定义"
        case .symbol: return "图标脉冲"
        case .cat: return "小猫"
        case .dog: return "小狗"
        case .none: return "不弹窗"
        }
    }

    private func deviceType(_ name: String) -> String {
        store.btDevices.first { $0.name == name }?.type ?? "蓝牙耳机"
    }

    // 每个设备一个 emoji/短文字图标；点击图标或选择器直接挑系统原生 emoji。
    private func iconRow(name: String, type: String) -> some View {
        let defaultIcon = BTDeviceConfig.defaultIcon(forType: type)
        let shown = config.devices[name]?.icon ?? defaultIcon
        return HStack(spacing: 6) {
            Text("图标").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            Button {
                showEmojiPicker = true
            } label: {
                Text(shown)
                    .font(.system(size: 17))
                    .frame(width: 34, height: 26)
                    .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.18)))
            }
            .buttonStyle(.plain)
            .help("从 emoji 选择器里挑一个图标")
            .popover(isPresented: $showEmojiPicker, arrowEdge: .bottom) {
                EmojiPickerPopover { e in
                    update(name) { $0.icon = e }
                    previewStart = Date()
                    showEmojiPicker = false
                }
            }
            TextField("粘贴", text: Binding(
                get: { config.devices[name]?.icon ?? "" },
                set: { v in
                    let t = String(v.prefix(4))
                    update(name) { $0.icon = t.isEmpty ? nil : t }
                }
            ))
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12))
            .frame(width: 56)
            .help("也可以直接粘贴 emoji 或输入短文字（组合 emoji、国旗等）")
            Button("默认") {
                update(name) { $0.icon = nil }
                previewStart = Date()
            }
            .font(.system(size: 10))
            .help("按设备类型用默认图标（耳机 🎧 / 音箱 🔊）")
        }
        .frame(width: 320, alignment: .leading)
    }

    // 自定义动效：上传 GIF 或一组 PNG，导入后统一存成 PNG 序列帧。
    @ViewBuilder
    private func customRow(name: String) -> some View {
        let pack = CustomFrameStore.shared.pack(config.devices[name]?.customAsset)
        HStack(spacing: 8) {
            if let first = pack.images.first {
                Image(nsImage: first)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 44, height: 44)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(pack.images.isEmpty ? "尚未上传动效文件" : "已上传 \(pack.images.count) 帧")
                    .font(.system(size: 11))
                    .foregroundStyle(pack.images.isEmpty ? Color.secondary : Color.primary)
                HStack(spacing: 6) {
                    Button(pack.images.isEmpty ? "选择动效文件…" : "更换文件…") { pickFiles(name) }
                        .font(.system(size: 11))
                    if !pack.images.isEmpty {
                        Button("移除") {
                            update(name) { $0.customAsset = nil; $0.style = .symbol }
                        }
                        .font(.system(size: 11))
                    }
                }
                Text("格式：.gif / .webp / .mov / .mp4，或多选一组 .png")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func pickFiles(_ name: String) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        var types: [UTType] = [.gif, .png, .movie]
        if let webp = UTType(filenameExtension: "webp") { types.append(webp) }
        panel.allowedContentTypes = types
        panel.message = "支持 GIF / WebP 动图、MOV / MP4 视频，或一次多选一组 PNG 帧（按文件名排序）"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        Task { @MainActor in
            guard let id = await CustomAsset.importFiles(panel.urls) else {
                status = "导入失败：只支持 GIF / WebP / MOV / MP4 / PNG"
                return
            }
            update(name) { $0.customAsset = id; $0.style = .custom }
            previewStart = Date()
            status = "已导入 \(name) 的自定义动效"
        }
    }

    // SwiftUI's Toggle writes back to its binding on appear, which silently overwrote saved flags; use an explicit button.
    private func flag(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: on ? "checkmark.square.fill" : "square")
                    .font(.system(size: 11))
                Text(title).font(.system(size: 11))
            }
            .foregroundStyle(on ? Color.primary : Color.secondary)
        }
        .buttonStyle(.plain)
    }

    // 窗口开着期间可能有新设备连上并被记入 store 的 known，保存/恢复默认时补回来，别让本地副本覆盖掉。
    private func withKnownMerged(_ c: BTAnimConfig) -> BTAnimConfig {
        var m = c
        for k in store.animConfig.known where !m.known.contains(k) { m.known.append(k) }
        return m
    }

    private func update(_ name: String, _ change: (inout BTDeviceConfig) -> Void) {
        var c = config.devices[name] ?? BTDeviceConfig()
        change(&c)
        config.devices[name] = c
    }
}

final class BTAnimSettingsController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var host: NSHostingView<BTAnimSettingsView>?

    func show(store: Store) {
        if window == nil {
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 620),
                               styleMask: [.titled, .closable], backing: .buffered, defer: false)
            win.title = "连接动画设置"
            // 系统默认会在关闭时额外 release 一次窗口，但 controller 还持有它 → 悬垂指针，所以关掉这个行为。
            win.isReleasedWhenClosed = false
            win.delegate = self
            window = win
        }
        guard let win = window else { return }
        // 新建 NSWindow 自带一个空 NSView，所以不能拿 contentView == nil 当判据，要自己记住宿主视图。
        if host == nil {
            let h = NSHostingView(rootView: BTAnimSettingsView(store: store))
            host = h
            win.contentView = h
        }
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // 关窗就拆掉 SwiftUI 视图树：里面的 4 张卡片 + 大预览都是 TimelineView，留着会一直跑动效、占内存。
    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        host = nil
    }
}
