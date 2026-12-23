import SwiftUI
import AppKit
import Foundation
import ImageIO
import AVFoundation
import CoreImage
import CoreVideo
import UniformTypeIdentifiers
import CoreText

struct BTDevice: Decodable, Equatable {
    let name: String
    let type: String
    let battery: Int
}

// 系统原生 emoji 目录：从 Apple Color Emoji 字体里枚举，供图标选择器使用。
enum EmojiCatalog {
    static let all: [String] = {
        let font = CTFontCreateWithName("AppleColorEmoji" as CFString, 24, nil)
        let charset = CTFontCopyCharacterSet(font) as CharacterSet
        var items: [(Int, UInt32, String)] = []
        for plane in 0...16 {
            let start = UInt32(plane) << 16
            for v in start...(start + 0xFFFF) {
                guard let s = Unicode.Scalar(v), charset.contains(s) else { continue }
                guard s.properties.isEmoji, !s.isASCII else { continue }
                if (0x1F3FB...0x1F3FF).contains(v) || (0x1F1E6...0x1F1FF).contains(v) { continue }
                let text = s.properties.isEmojiPresentation ? String(s) : String(s) + "\u{FE0F}"
                items.append((priority(v), v, text))
            }
        }
        return items.sorted { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }.map { $0.2 }
    }()

    static func search(_ query: String) -> [String] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return all }
        return all.filter { e in
            guard let s = e.unicodeScalars.first else { return false }
            return (s.properties.name ?? "").lowercased().contains(q)
        }
    }

    // 声音/设备相关的 emoji 排最前（这个选择器主要用来区分耳机），其余按表情→动物→自然→…排。
    private static func priority(_ v: UInt32) -> Int {
        switch v {
        case 0x1F3A7, 0x1F3B5...0x1F3B9, 0x1F3BC, 0x1F3A4, 0x1F4FB...0x1F4FE, 0x1F508...0x1F50A,
             0x1F3A7...0x1F3A7, 0x1F399...0x1F399, 0x1F3F9, 0x1F4BB, 0x1F5A5, 0x1F4F1, 0x1F4DF, 0x231A:
            return -1
        case 0x1F600...0x1F64F, 0x1F910...0x1F92F, 0x1F970...0x1F97F, 0x2639...0x263A: return 0
        case 0x1F400...0x1F43F, 0x1F980...0x1F9AE: return 1
        case 0x1F300...0x1F32C, 0x2600...0x26FF: return 2
        case 0x1F32D...0x1F37F, 0x1F950...0x1F96F: return 3
        case 0x1F3E0...0x1F3F0, 0x1F680...0x1F6FF: return 5
        case 0x1F3A0...0x1F3DF: return 4
        case 0x1F4A0...0x1F4FF, 0x1F50A...0x1F5FF: return 6
        default: return 7
        }
    }
}

enum BTAnimStyle: String, Codable, CaseIterable {
    case custom    // 用户上传的动效（GIF / PNG 序列）
    case symbol    // 设备图标脉冲
    case cat       // 像素小猫（OpenGameArt CC0 素材）
    case dog       // 像素小狗（OpenGameArt CC0 素材）
    case none      // 不弹窗
}

struct BTDeviceConfig: Codable, Equatable {
    var style: BTAnimStyle = .symbol
    var showName: Bool = true
    var showType: Bool = true
    var showBattery: Bool = true
    var holdSeconds: Double = 2.5
    var customAsset: String? = nil   // 用户上传的动效素材 id
    var icon: String? = nil          // 每个设备的图标：emoji 或短文字

    static func defaultIcon(forType type: String) -> String {
        type.contains("音箱") ? "🔊" : "🎧"
    }

    // 没设图标时按设备类型给默认 emoji，弹窗默认动效（图标脉冲）就用它。
    func resolvedIcon(forType type: String) -> String {
        if let icon, !icon.trimmingCharacters(in: .whitespaces).isEmpty { return icon }
        return BTDeviceConfig.defaultIcon(forType: type)
    }
}

struct BTAnimConfig: Codable, Equatable {
    var devices: [String: BTDeviceConfig] = [:]
    var known: [String] = []   // 曾经连接过的设备

    func config(for name: String) -> BTDeviceConfig {
        devices[name] ?? BTDeviceConfig()
    }

    mutating func remember(_ name: String) -> Bool {
        guard !name.isEmpty, !known.contains(name) else { return false }
        known.append(name)
        return true
    }

    // 输出设备名可能和蓝牙设备名有大小写/后缀差异（如 "… 立体声"），先精确匹配，再按最长前缀匹配。
    func icon(forDeviceName name: String) -> String? {
        let lower = name.lowercased()
        let withIcons = devices.compactMap { key, cfg -> (String, String)? in
            guard let i = cfg.icon, !i.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return (key.lowercased(), i)
        }
        if let hit = withIcons.first(where: { $0.0 == lower }) { return hit.1 }
        return withIcons
            .sorted { $0.0.count > $1.0.count }
            .first { !$0.0.isEmpty && (lower.hasPrefix($0.0) || $0.0.hasPrefix(lower)) }?.1
    }
}

enum BTAnimStore {
    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/VolumeMixer/animations.json")
    }

    static func load(from url: URL = BTAnimStore.url) -> BTAnimConfig {
        guard let data = try? Data(contentsOf: url),
              let c = try? JSONDecoder().decode(BTAnimConfig.self, from: data) else { return BTAnimConfig() }
        return c
    }

    static func save(_ config: BTAnimConfig, to url: URL = BTAnimStore.url) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(config) else { return }
        try? data.write(to: url)
    }
}

// Frame player for the bundled pet sprites (OpenGameArt "Cat & Dog - Free Sprites", CC0).
enum PetSprite {
    static let fps: Double = 8
    static let maxPixel = 192   // 弹窗里动效区 104pt，Retina 下 84pt 图形只需 168px

    static func frames(kind: String, in dir: URL, maxPixel: Int? = nil) -> [NSImage] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension.lowercased() == "png" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { url in
                guard let maxPixel, let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                    return NSImage(contentsOf: url)
                }
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                    kCGImageSourceCreateThumbnailWithTransform: true
                ]
                guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
    }

    static func frameIndex(elapsed: Double, count: Int, fps: Double = PetSprite.fps) -> Int {
        guard count > 0 else { return 0 }
        let i = Int(elapsed * fps)
        return ((i % count) + count) % count
    }
}

final class PetFrameStore {
    static let shared = PetFrameStore()
    private var cache: [String: [NSImage]] = [:]

    func frames(kind: String) -> [NSImage] {
        if let cached = cache[kind] { return cached }
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("pet").appendingPathComponent(kind) else { return [] }
        let loaded = PetSprite.frames(kind: kind, in: dir, maxPixel: PetSprite.maxPixel)
        cache[kind] = loaded
        return loaded
    }
}

// Timeline-driven vector animation: earbuds rise out of the case, sound waves spread.
struct BTConnectArt: View {
    let style: BTAnimStyle
    let type: String
    let t: Double
    let elapsed: Double
    var assetID: String? = nil
    var icon: String? = nil

    var body: some View {
        switch style {
        case .custom: CustomArt(assetID: assetID, elapsed: elapsed)
        case .symbol: SymbolArt(type: type, t: t, elapsed: elapsed, icon: icon)
        case .cat: PetArt(kind: "cat", t: t, elapsed: elapsed)
        case .dog: PetArt(kind: "dog", t: t, elapsed: elapsed)
        case .none: EmptyView()
        }
    }
}

private func smooth(_ x: Double) -> Double {
    let c = min(max(x, 0), 1)
    return c * c * (3 - 2 * c)
}

private func phase(_ t: Double, _ start: Double, _ len: Double) -> Double {
    smooth((t - start) / len)
}

// 同心涟漪：以图形中心为圆心，铺在图形下方。
// 旧的“侧边声波”用 trim 截一段圆弧再平移，缩放后必然偏心、发斜并被裁切，故改为整圆缩放。
struct BTRipple: View {
    let elapsed: Double
    var tint: Color = .accentColor
    static let period: Double = 0.85

    /// 第 index 圈涟漪的进度（0…1），三圈错开 1/3 周期连续发射。
    static func phase(elapsed: Double, index: Int, period: Double = BTRipple.period) -> Double {
        let raw = elapsed / period + Double(index) / 3.0
        return (raw.truncatingRemainder(dividingBy: 1.0) + 1.0).truncatingRemainder(dividingBy: 1.0)
    }

    var body: some View {
        ForEach(0..<3, id: \.self) { i in
            let w = BTRipple.phase(elapsed: elapsed, index: i)
            let s = 0.26 + 0.52 * w
            Circle()
                .stroke(tint.opacity(0.5), lineWidth: 1.6 / s)
                .scaleEffect(s)
                .opacity(0.6 * (1 - w))
        }
    }
}

struct PetArt: View {
    let kind: String
    let t: Double
    let elapsed: Double

    private var pop: Double { phase(t, 0.05, 0.35) }

    var body: some View {
        let frames = PetFrameStore.shared.frames(kind: kind)
        let image = frames.isEmpty ? nil : frames[PetSprite.frameIndex(elapsed: elapsed, count: frames.count)]
        ZStack {
            BTRipple(elapsed: elapsed)
                .zIndex(-1)
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 78, height: 78)
                    .scaleEffect(0.35 + 0.65 * pop)
                    .offset(y: 8 - 10 * pop)
                    .zIndex(1)
            } else {
                Image(systemName: kind)
                    .font(.system(size: 54, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .frame(width: 104, height: 104)
    }
}

struct SymbolArt: View {
    let type: String
    let t: Double
    let elapsed: Double
    let icon: String?

    private var pulse: Double { 1 + 0.10 * sin(min(t, 1) * .pi * 3) }

    var body: some View {
        ZStack {
            BTRipple(elapsed: elapsed)
                .zIndex(-1)
            Text(icon ?? BTDeviceConfig.defaultIcon(forType: type))
                .font(.system(size: 38))
                .scaleEffect(pulse)
                .zIndex(1)
        }
        .frame(width: 104, height: 104)
    }
}

// 用户上传的动效素材：导入时统一拆成 PNG 序列帧存到 Application Support，
// 运行期只有一条读图路径；GIF 每帧延时记在 meta.json 里。
enum CustomAsset {
    struct Pack {
        var images: [NSImage] = []
        var delays: [Double] = []
    }

    static let maxFrames = 60     // shortcut: 60 帧上限, 长视频需要更完整的动作时改成按总时长抽帧
    static let maxPixel = 192     // 与 PetSprite.maxPixel 对齐：只保留弹窗实际需要的分辨率

    static var root: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/VolumeMixer/assets")
    }

    static func dir(_ id: String) -> URL { root.appendingPathComponent(id) }

    /// 当前帧：按各帧延时累加，循环播放。
    static func index(elapsed: Double, delays: [Double]) -> Int {
        guard !delays.isEmpty else { return 0 }
        let total = delays.reduce(0, +)
        guard total > 0 else { return 0 }
        var t = elapsed.truncatingRemainder(dividingBy: total)
        if t < 0 { t += total }
        var i = 0
        while i < delays.count - 1 && t >= delays[i] {
            t -= delays[i]
            i += 1
        }
        return i
    }

    /// 导入：动图文件（GIF / WebP）、视频（.mov / .mp4）或一组 PNG（按文件名排序）。返回素材 id。
    static func importFiles(_ urls: [URL]) async -> String? {
        let animated = urls.first { ["gif", "webp"].contains($0.pathExtension.lowercased()) }
        let video = urls.first { ["mov", "mp4", "m4v"].contains($0.pathExtension.lowercased()) }
        let pngs = urls.filter { $0.pathExtension.lowercased() == "png" }
        let id = UUID().uuidString
        let framesDir = dir(id).appendingPathComponent("frames")
        try? FileManager.default.createDirectory(at: framesDir, withIntermediateDirectories: true)
        var frames: [CGImage] = []
        var delays: [Double] = []

        if let animated {
            (frames, delays) = imageioFrames(animated)
        } else if let video {
            (frames, delays) = await videoFrames(video)
        } else {
            for u in pngs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).prefix(maxFrames) {
                if let cg = downscaled(u) { frames.append(cg) }
            }
            delays = frames.map { _ in 1.0 / 8.0 }
        }
        guard !frames.isEmpty else {
            try? FileManager.default.removeItem(at: dir(id))
            return nil
        }
        for (i, f) in frames.enumerated() {
            writePNG(f, to: framesDir.appendingPathComponent(String(format: "%04d.png", i)))
        }
        if let data = try? JSONSerialization.data(withJSONObject: ["delays": delays]) {
            try? data.write(to: dir(id).appendingPathComponent("meta.json"))
        }
        return id
    }

    private static func writePNG(_ image: CGImage, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }

    /// 单张静态图（PNG 序列）按最大边长解码，避免整幅原图占内存。
    private static func downscaled(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// ImageIO 能解的动图（GIF / WebP 等）：逐帧取出，延时从帧属性里读。
    private static func imageioFrames(_ url: URL) -> ([CGImage], [Double]) {
        var frames: [CGImage] = []
        var delays: [Double] = []
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return (frames, delays) }
        let count = CGImageSourceGetCount(src)
        guard count > 0 else { return (frames, delays) }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        for i in 0..<min(count, maxFrames) {
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, i, opts as CFDictionary) else { continue }
            frames.append(cg)
            let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]
            delays.append(frameDelay(props))
        }
        return (frames, delays)
    }

    /// 帧延时：GIF / WebP 的延时键名各不一样，直接在属性字典里找 DelayTime。
    private static func frameDelay(_ props: [CFString: Any]?, fallback: Double = 0.125) -> Double {
        guard let props, let d = searchDelay(props, depth: 0) else { return fallback }
        return d
    }

    private static func searchDelay(_ dict: [CFString: Any], depth: Int) -> Double? {
        for (k, v) in dict {
            if (k as String).lowercased().contains("delaytime"), let d = v as? Double, d > 0 {
                return min(d, 1.0)
            }
        }
        guard depth < 2 else { return nil }
        for (_, v) in dict {
            if let sub = v as? [CFString: Any], let d = searchDelay(sub, depth: depth + 1) { return d }
        }
        return nil
    }

    /// 视频（.mov / .mp4）：用 AVFoundation 抽帧，延时按真实时间戳。
    private static func videoFrames(_ url: URL) async -> ([CGImage], [Double]) {
        var frames: [CGImage] = []
        var times: [Double] = []
        let asset = AVURLAsset(url: url)
        guard let track = (try? await asset.loadTracks(withMediaType: .video))?.first,
              let reader = try? AVAssetReader(asset: asset) else { return (frames, []) }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB
        ])
        guard reader.canAdd(output) else { return (frames, []) }
        reader.add(output)
        reader.startReading()
        let ctx = CIContext()
        while let sample = output.copyNextSampleBuffer() {
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let ci = CIImage(cvPixelBuffer: buffer)
            // 抽帧时立刻缩到弹窗需要的尺寸，否则 60 帧 1080p 会把内存顶到几百 MB
            let scale = min(1, CGFloat(maxPixel) / max(ci.extent.width, ci.extent.height))
            let scaled = scale < 1 ? ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : ci
            guard let cg = ctx.createCGImage(scaled, from: scaled.extent) else { continue }
            frames.append(cg)
            times.append(pts)
            if frames.count >= maxFrames { break }
        }
        reader.cancelReading()
        var delays: [Double] = []
        for i in frames.indices {
            let next = i + 1 < times.count ? times[i + 1] - times[i] : (i > 0 ? times[i] - times[i - 1] : 1.0 / 30.0)
            delays.append(max(next, 1.0 / 60.0))
        }
        return (frames, delays)
    }
}

final class CustomFrameStore {
    static let shared = CustomFrameStore()
    private var cache: [String: CustomAsset.Pack] = [:]
    private var order: [String] = []
    private let maxPacks = 2   // 只留最近用到的素材，避免每上传/预览一个新素材就常驻一份序列帧

    func pack(_ id: String?) -> CustomAsset.Pack {
        guard let id, !id.isEmpty else { return CustomAsset.Pack() }
        if let c = cache[id] {
            if let i = order.firstIndex(of: id) {
                order.remove(at: i)
                order.append(id)
            }
            return c
        }
        let dir = CustomAsset.dir(id)
        var p = CustomAsset.Pack()
        p.images = PetSprite.frames(kind: "", in: dir.appendingPathComponent("frames"), maxPixel: PetSprite.maxPixel)
        var delays: [Double] = []
        if let data = try? Data(contentsOf: dir.appendingPathComponent("meta.json")),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let arr = obj["delays"] as? [Double] {
            delays = arr
        }
        p.delays = (delays.count == p.images.count && !delays.isEmpty) ? delays : p.images.map { _ in 1.0 / 8.0 }
        cache[id] = p
        order.append(id)
        while order.count > maxPacks {
            let old = order.removeFirst()
            cache.removeValue(forKey: old)
        }
        return p
    }
}

struct CustomArt: View {
    let assetID: String?
    let elapsed: Double

    var body: some View {
        let pack = CustomFrameStore.shared.pack(assetID)
        let image = pack.images.isEmpty ? nil : pack.images[CustomAsset.index(elapsed: elapsed, delays: pack.delays)]
        ZStack {
            BTRipple(elapsed: elapsed)
                .zIndex(-1)
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 84, height: 84)
                    .zIndex(1)
            } else {
                Image(systemName: "photo.on.rectangle")
                    .font(.system(size: 34))
                    .foregroundStyle(Color.secondary)
                    .zIndex(1)
            }
        }
        .frame(width: 104, height: 104)
    }
}

// Full toast: art on the left, device info on the right.
struct BTConnectAnimationView: View {
    let device: BTDevice
    let config: BTDeviceConfig
    let start: Date

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
            let elapsed = ctx.date.timeIntervalSince(start)
            let t = min(elapsed / 1.6, 1)
            HStack(spacing: 12) {
                BTConnectArt(style: config.style, type: device.type, t: t, elapsed: elapsed,
                            assetID: config.customAsset, icon: config.resolvedIcon(forType: device.type))
                    .frame(width: 104, height: 104)
                    .clipped()
                VStack(alignment: .leading, spacing: 3) {
                    if config.showName {
                        HStack(spacing: 4) {
                            if config.style != .symbol, let ic = config.icon, !ic.isEmpty {
                                Text(ic).font(.system(size: 13))
                            }
                            Text(device.name)
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(1)
                        }
                    }
                    if config.showType || (config.showBattery && device.battery >= 0) {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text("已连接")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if config.showType { parts.append(device.type) }
        if config.showBattery && device.battery >= 0 { parts.append("电量 \(device.battery)%") }
        return parts.joined(separator: " · ")
    }
}
