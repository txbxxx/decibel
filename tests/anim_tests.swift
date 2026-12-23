import Foundation
import AppKit
import ImageIO
import AVFoundation
import CoreVideo
import UniformTypeIdentifiers

@main
struct AnimTests {
    static func main() async {
        var checks = 0
        func check(_ cond: Bool, _ msg: String) {
            if !cond { FileHandle.standardError.write(Data("FAIL: \(msg)\n".utf8)); exit(1) }
            checks += 1
        }

        let def = BTDeviceConfig()
        check(def.style == .symbol, "default style")
        check(def.showName && def.showType && def.showBattery, "default content flags")
        check(def.holdSeconds == 2.5, "default hold")

        let cfg = BTAnimConfig()
        check(cfg.config(for: "unknown") == def, "unknown device falls back to default")
        check(cfg.devices.isEmpty, "no devices by default")

        var custom = BTAnimConfig()
        var c = BTDeviceConfig()
        c.style = .symbol
        c.showBattery = false
        c.holdSeconds = 4
        c.icon = "🎵"
        custom.devices["Yuandao"] = c
        check(custom.config(for: "Yuandao").style == .symbol, "per-device style")
        check(custom.config(for: "Yuandao").icon == "🎵", "per-device icon")
        check(BTDeviceConfig.defaultIcon(forType: "蓝牙耳机") == "🎧", "default headphone emoji")
        check(BTDeviceConfig.defaultIcon(forType: "蓝牙音箱") == "🔊", "default speaker emoji")
        var noIcon = BTDeviceConfig()
        check(noIcon.resolvedIcon(forType: "蓝牙耳机") == "🎧", "resolved default icon")
        noIcon.icon = "  "
        check(noIcon.resolvedIcon(forType: "蓝牙音箱") == "🔊", "blank icon falls back to default")
        noIcon.icon = "🐱"
        check(noIcon.resolvedIcon(forType: "蓝牙耳机") == "🐱", "custom icon wins")

        // --- 原生 emoji 目录
        check(EmojiCatalog.all.count > 800, "emoji catalog size")
        check(EmojiCatalog.all.contains("🎧") && EmojiCatalog.all.contains("🐱"), "emoji catalog contains common emoji")
        check(Set(EmojiCatalog.all).count == EmojiCatalog.all.count, "emoji catalog is unique")
        check(EmojiCatalog.search("cat").contains("🐱"), "emoji search by name")
        let head = Set(EmojiCatalog.all.prefix(20))
        check(head.contains("🎧") && head.contains("🎵"), "audio emoji come first")
        check(EmojiCatalog.search("").count == EmojiCatalog.all.count, "empty emoji search returns all")

        // --- 输出设备名到自定义图标的匹配
        var iconCfg = BTAnimConfig()
        var ic1 = BTDeviceConfig()
        ic1.icon = "🎧"
        iconCfg.devices["YUANDAO OriG in"] = ic1
        check(iconCfg.icon(forDeviceName: "YUANDAO OriG in") == "🎧", "icon exact match")
        check(iconCfg.icon(forDeviceName: "yuandao orig in") == "🎧", "icon case-insensitive match")
        check(iconCfg.icon(forDeviceName: "YUANDAO OriG in 立体声") == "🎧", "icon prefix match")
        check(iconCfg.icon(forDeviceName: "Other") == nil, "icon unrelated device nil")
        var blankCfg = BTAnimConfig()
        var ic2 = BTDeviceConfig()
        ic2.icon = "  "
        blankCfg.devices["X"] = ic2
        check(blankCfg.icon(forDeviceName: "X") == nil, "blank icon ignored")
        check(custom.config(for: "Yuandao").showBattery == false, "per-device flags")
        check(custom.config(for: "Yuandao").holdSeconds == 4, "per-device hold")
        check(custom.config(for: "other") == def, "other device unaffected")

        // --- remembered devices
        var known = BTAnimConfig()
        check(known.remember("A"), "first remember succeeds")
        check(!known.remember("A"), "duplicate remember is a no-op")
        check(!known.remember(""), "empty name ignored")
        _ = known.remember("B")
        check(known.known == ["A", "B"], "known list keeps order")

        let data = try! JSONEncoder().encode(custom)
        let back = try! JSONDecoder().decode(BTAnimConfig.self, from: data)
        check(back == custom, "codable round trip")

        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("anim-tests-\(ProcessInfo.processInfo.processIdentifier).json")
        BTAnimStore.save(custom, to: tmp)
        check(BTAnimStore.load(from: tmp) == custom, "store round trip")
        try? FileManager.default.removeItem(at: tmp)
        check(BTAnimStore.load(from: tmp) == BTAnimConfig(), "missing file yields defaults")

        // --- pet sprites (bundled CC0 frames)
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let petDir = repo.appendingPathComponent("VolumeMixerSwift/Resources/pet")
        for kind in ["cat", "dog"] {
            let frames = PetSprite.frames(kind: kind, in: petDir.appendingPathComponent(kind))
            check(frames.count == 10, "\(kind) frame count")
            check(frames.allSatisfy { $0.size.width > 0 }, "\(kind) frames decoded")
        }
        check(PetSprite.frames(kind: "missing", in: petDir.appendingPathComponent("missing")).isEmpty, "missing sprite dir is empty")
        let smallPet = PetSprite.frames(kind: "cat", in: petDir.appendingPathComponent("cat"), maxPixel: PetSprite.maxPixel)
        check(smallPet.count == 10, "downscaled pet frame count")
        check(smallPet.allSatisfy { max($0.size.width, $0.size.height) <= CGFloat(PetSprite.maxPixel) }, "pet frames decode within maxPixel")

        // --- 涟漪相位（同心、连续、不越界）
        check(BTRipple.phase(elapsed: 0, index: 0) == 0, "ripple starts at 0")
        check(abs(BTRipple.phase(elapsed: 0.425, index: 0) - 0.5) < 1e-9, "ripple half period")
        check(BTRipple.phase(elapsed: BTRipple.period, index: 0) == 0, "ripple wraps")
        check(abs(BTRipple.phase(elapsed: 0, index: 1) - 1.0 / 3.0) < 1e-9, "rings offset by 1/3")
        let all = (0...40).map { BTRipple.phase(elapsed: Double($0) * 0.1, index: $0 % 3) }
        check(all.allSatisfy { $0 >= 0 && $0 < 1 }, "ripple phase stays in 0..1")

        // --- frame index wraps around the cycle
        check(PetSprite.frameIndex(elapsed: 0, count: 10) == 0, "frame 0")
        check(PetSprite.frameIndex(elapsed: 0.5, count: 10) == 4, "frame at 0.5s")
        check(PetSprite.frameIndex(elapsed: 1.25, count: 10) == 0, "frame wraps after cycle")
        check(PetSprite.frameIndex(elapsed: 2.5, count: 10) == 0, "frame wraps after two cycles")
        check(PetSprite.frameIndex(elapsed: -0.25, count: 10) == 8, "negative time stays in range")
        check(PetSprite.frameIndex(elapsed: 1, count: 0) == 0, "no frames is index 0")

        // --- 用户上传的自定义动效
        check(def.customAsset == nil, "no custom asset by default")
        // 老配置里没有 customAsset 字段时仍要能解码，否则整个 animations.json 会退回默认值
        let legacyDevice = Data(#"{"style":"cat","showName":true,"showType":true,"showBattery":true,"holdSeconds":3}"#.utf8)
        let legacyCfg = try! JSONDecoder().decode(BTDeviceConfig.self, from: legacyDevice)
        check(legacyCfg.customAsset == nil, "legacy device config decodes")
        check(legacyCfg.holdSeconds == 3, "legacy device config keeps fields")
        let legacyAnim = Data(#"{"devices":{"D":{"style":"cat","showName":true,"showType":true,"showBattery":true,"holdSeconds":3}},"known":["D"]}"#.utf8)
        check(try! JSONDecoder().decode(BTAnimConfig.self, from: legacyAnim).devices["D"]?.holdSeconds == 3, "legacy anim config decodes")

        // 帧序号：按各帧延时累加并循环
        check(CustomAsset.index(elapsed: 0, delays: [0.1, 0.2]) == 0, "custom frame 0")
        check(CustomAsset.index(elapsed: 0.15, delays: [0.1, 0.2]) == 1, "custom frame in second")
        check(CustomAsset.index(elapsed: 0.35, delays: [0.1, 0.2]) == 0, "custom frame wraps")
        check(CustomAsset.index(elapsed: 5, delays: []) == 0, "custom empty delays is 0")
        check(CustomFrameStore.shared.pack(nil).images.isEmpty, "no asset id yields no frames")

        // 导入一组 PNG：拆成序列帧后能读回来
        let catDir = petDir.appendingPathComponent("cat")
        let catFiles = ((try? FileManager.default.contentsOfDirectory(at: catDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "png" }
        check(catFiles.count == 10, "cat png files available for import")
        if let imported = await CustomAsset.importFiles(catFiles) {
            let pack = CustomFrameStore.shared.pack(imported)
            check(pack.images.count == 10, "imported png sequence frame count")
            check(pack.delays.count == 10, "imported png sequence delays")
            check(pack.images.allSatisfy { max($0.size.width, $0.size.height) <= CGFloat(CustomAsset.maxPixel) }, "imported png sequence is downscaled")
            try? FileManager.default.removeItem(at: CustomAsset.dir(imported))
        } else {
            check(false, "import png sequence")
        }
        check(await CustomAsset.importFiles([]) == nil, "import with no file fails")
        check(await CustomAsset.importFiles([URL(fileURLWithPath: "/tmp/does-not-exist.gif")]) == nil, "import of missing gif fails")

        // --- 动图(GIF)与视频(.mov)导入：现场造样本再走真实导入链路
        func solidImage(_ color: CGColor, size: Int) -> CGImage? {
            guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else { return nil }
            ctx.setFillColor(color)
            ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
            return ctx.makeImage()
        }
        func makeGIF(at url: URL, frames n: Int, size: Int = 8) -> Bool {
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, n, nil) else { return false }
            for i in 0..<n {
                guard let cg = solidImage(CGColor(red: 0.2 + 0.2 * Double(i), green: 0.5, blue: 0.9, alpha: 1), size: size) else { continue }
                let props: [CFString: Any] = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]]
                CGImageDestinationAddImage(dest, cg, props as CFDictionary)
            }
            return CGImageDestinationFinalize(dest)
        }
        func makeVideo(at url: URL, frames n: Int, width: Int, height: Int) -> Bool {
            guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return false }
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width, AVVideoHeightKey: height
            ])
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ])
            guard writer.canAdd(input) else { return false }
            writer.add(input)
            guard writer.startWriting() else { return false }
            writer.startSession(atSourceTime: .zero)
            for i in 0..<n {
                while !input.isReadyForMoreMediaData { usleep(2000) }
                guard let pool = adaptor.pixelBufferPool else { return false }
                var pb: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let buffer = pb else { return false }
                CVPixelBufferLockBaseAddress(buffer, [])
                if let base = CVPixelBufferGetBaseAddress(buffer),
                   let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                       bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                       space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) {
                    ctx.setFillColor(CGColor(red: 0.9, green: 0.3 + 0.15 * Double(i), blue: 0.2, alpha: 1))
                    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                adaptor.append(buffer, withPresentationTime: CMTime(seconds: Double(i) * 0.1, preferredTimescale: 600))
            }
            input.markAsFinished()
            let sem = DispatchSemaphore(value: 0)
            writer.finishWriting { sem.signal() }
            sem.wait()
            return writer.status == .completed
        }

        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("anim-assets-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let gifURL = tmpDir.appendingPathComponent("a.gif")
        check(makeGIF(at: gifURL, frames: 3), "gif sample generated")
        if let id = await CustomAsset.importFiles([gifURL]) {
            let pack = CustomFrameStore.shared.pack(id)
            check(pack.images.count == 3, "imported gif frame count")
            check(pack.delays.count == 3, "imported gif delay count")
            try? FileManager.default.removeItem(at: CustomAsset.dir(id))
        } else {
            check(false, "import gif")
        }
        let bigGIF = tmpDir.appendingPathComponent("big.gif")
        check(makeGIF(at: bigGIF, frames: 4, size: 320), "large gif sample generated")
        if let id = await CustomAsset.importFiles([bigGIF]) {
            let pack = CustomFrameStore.shared.pack(id)
            check(pack.images.count == 4, "large gif frame count")
            check(pack.images.allSatisfy { max($0.size.width, $0.size.height) <= CGFloat(CustomAsset.maxPixel) }, "imported large gif is downscaled")
            try? FileManager.default.removeItem(at: CustomAsset.dir(id))
        } else {
            check(false, "import large gif")
        }
        let movURL = tmpDir.appendingPathComponent("a.mov")
        check(makeVideo(at: movURL, frames: 3, width: 320, height: 240), "mov sample generated")
        if let id = await CustomAsset.importFiles([movURL]) {
            let pack = CustomFrameStore.shared.pack(id)
            check(pack.images.count == 3, "imported video frame count")
            check(pack.delays.count == 3, "imported video delay count")
            check(pack.images.allSatisfy { max($0.size.width, $0.size.height) <= CGFloat(CustomAsset.maxPixel) }, "imported video is downscaled")
            try? FileManager.default.removeItem(at: CustomAsset.dir(id))
        } else {
            check(false, "import video")
        }

        // PNG 序列也要封顶，否则一次选几百张图会整批常驻内存
        let manyDir = tmpDir.appendingPathComponent("many")
        try? FileManager.default.createDirectory(at: manyDir, withIntermediateDirectories: true)
        var many: [URL] = []
        for i in 0..<(CustomAsset.maxFrames + 5) {
            let u = manyDir.appendingPathComponent(String(format: "%03d.png", i))
            guard let cg = solidImage(CGColor(red: 0.4, green: 0.6, blue: 0.9, alpha: 1), size: 8),
                  let dest = CGImageDestinationCreateWithURL(u as CFURL, UTType.png.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(dest, cg, nil)
            if CGImageDestinationFinalize(dest) { many.append(u) }
        }
        check(many.count == CustomAsset.maxFrames + 5, "png sequence sample generated")
        if let id = await CustomAsset.importFiles(many) {
            let pack = CustomFrameStore.shared.pack(id)
            check(pack.images.count == CustomAsset.maxFrames, "png sequence is capped")
            try? FileManager.default.removeItem(at: CustomAsset.dir(id))
        } else {
            check(false, "import capped png sequence")
        }
        try? FileManager.default.removeItem(at: tmpDir)

        print("OK: \(checks) anim checks passed")
    }
}
