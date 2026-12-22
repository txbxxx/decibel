import SwiftUI
import AppKit
import UniformTypeIdentifiers

// Pick a remembered device on the left, then configure its connection animation on the right.
struct BTAnimSettingsView: View {
    @ObservedObject var store: Store
    @State private var config: BTAnimConfig
    @State private var selected: String = ""
    @State private var newName: String = ""
    @State private var status: String = ""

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
            .frame(height: 250)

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
                    config = BTAnimConfig(known: config.known)
                    store.animConfig = config
                    BTAnimStore.save(config)
                    status = "已恢复默认"
                }
                .font(.system(size: 11))
                Button("保存") {
                    store.animConfig = config
                    BTAnimStore.save(config)
                    status = "已保存"
                }
                .font(.system(size: 11))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 460)
        .onAppear { config = store.animConfig }
        .onChange(of: store.animConfig) { _, new in config = new }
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
            VStack(alignment: .leading, spacing: 8) {
                Text(name).font(.system(size: 12.5, weight: .bold)).lineLimit(1)
                Picker("动画样式", selection: Binding(
                    get: { config.devices[name]?.style ?? .cat },
                    set: { v in update(name) { $0.style = v } }
                )) {
                    Text("自定义（上传）").tag(BTAnimStyle.custom)
                    Text("图标脉冲").tag(BTAnimStyle.symbol)
                    Text("小猫").tag(BTAnimStyle.cat)
                    Text("小狗").tag(BTAnimStyle.dog)
                    Text("不弹窗").tag(BTAnimStyle.none)
                }
                .font(.system(size: 11))
                .frame(width: 220)

                HStack(spacing: 10) {
                    flag("名称", on: config.devices[name]?.showName ?? true) { update(name) { $0.showName.toggle() } }
                    flag("类型", on: config.devices[name]?.showType ?? true) { update(name) { $0.showType.toggle() } }
                    flag("电量", on: config.devices[name]?.showBattery ?? true) { update(name) { $0.showBattery.toggle() } }
                }

                Stepper(value: Binding(
                    get: { config.devices[name]?.holdSeconds ?? 2.5 },
                    set: { v in update(name) { $0.holdSeconds = v } }
                ), in: 1...10, step: 0.5) {
                    Text("停留 \(config.devices[name]?.holdSeconds ?? 2.5, specifier: "%.1f")s")
                        .font(.system(size: 11)).monospacedDigit()
                }
                .frame(width: 220)

                if (config.devices[name]?.style ?? .cat) == .custom {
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
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text("在左边选一个设备来配置它的连接动画。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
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

    private func update(_ name: String, _ change: (inout BTDeviceConfig) -> Void) {
        var c = config.devices[name] ?? BTDeviceConfig()
        change(&c)
        config.devices[name] = c
    }
}

final class BTAnimSettingsController {
    private var window: NSWindow?

    func show(store: Store) {
        let win: NSWindow
        if let existing = window {
            win = existing
        } else {
            win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 430),
                           styleMask: [.titled, .closable], backing: .buffered, defer: false)
            win.title = "连接动画设置"
            window = win
        }
        win.contentView = NSHostingView(rootView: BTAnimSettingsView(store: store))
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
