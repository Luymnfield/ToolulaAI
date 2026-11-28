import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import UniformTypeIdentifiers

/// 修图引擎: Core Image 渲染所有参数
/// 色调/白平衡/HSL/饱和度/颜色分级/去朦胧 -> 一个 3D LUT; 曝光/清晰度/纹理/暗角/颗粒 -> Core Image 滤镜
final class Renderer: @unchecked Sendable {
    static let shared = Renderer()

    let context: CIContext = {
        let cs = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        return CIContext(options: [.workingColorSpace: cs, .cacheIntermediates: false])
    }()
    let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    static let rawExtensions: Set<String> = ["cr2", "cr3", "crw", "nef", "nrw", "arw", "srf", "sr2", "raf", "orf", "rw2",
                                             "pef", "srw", "x3f", "3fr", "iiq", "erf", "mef", "mos", "rwl", "kdc", "dcr", "dng"]
    static let imageExtensions: Set<String> = rawExtensions.union(["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "webp"])

    static func isRaw(_ url: URL) -> Bool { rawExtensions.contains(url.pathExtension.lowercased()) }

    // MARK: 读取

    /// RAW「底片」向 Lightroom 看齐: 苹果的 RAW 解码比 Lightroom (Adobe Standard 配置文件) 更浓、对比更强.
    /// 同样的参数发到 Lightroom 后效果要和这里看到的一样, 所以起点也要一样 (数值用 Lightroom 实际渲染的照片对比校准).
    /// 可以用 defaults 覆盖 (校准时用): rawLookBoost / rawLookSaturation / rawLookExposure
    struct RawLook: Equatable {
        var boost: Double = 1, saturation: Double = 1, exposure: Double = 0
        /// 亮度降噪: 苹果默认 0.64 (画面偏糊), Lightroom 默认 0
        var noiseReduction: Double = 0
        /// 2026-11 用 Lightroom Classic 14.3 (Adobe Standard) 渲染的两张 Sony RAW 校准: 起点色差 ΔE 3.8 -> 2.6
        static let lightroom = RawLook(boost: 1, saturation: 0.815, exposure: -0.05, noiseReduction: 0)
        nonisolated(unsafe) static var override: RawLook?   // 校准时临时指定
        static var current: RawLook {
            if let o = override { return o }
            let d = UserDefaults.standard
            var l = lightroom
            if d.object(forKey: "rawLookBoost") != nil { l.boost = d.double(forKey: "rawLookBoost") }
            if d.object(forKey: "rawLookSaturation") != nil { l.saturation = d.double(forKey: "rawLookSaturation") }
            if d.object(forKey: "rawLookExposure") != nil { l.exposure = d.double(forKey: "rawLookExposure") }
            return l
        }
    }

    /// 读取原图 (RAW 用系统的 RAW 解码, 再调成 Lightroom 的起点)
    func loadFull(_ url: URL) -> CIImage? {
        if Renderer.isRaw(url), let raw = CIRAWFilter(imageURL: url) {
            let look = RawLook.current
            raw.boostAmount = Float(look.boost)
            if raw.isLuminanceNoiseReductionSupported { raw.luminanceNoiseReductionAmount = Float(look.noiseReduction) }
            if look.exposure != 0 { raw.exposure = Float(look.exposure) }
            guard var img = raw.outputImage else { return nil }
            if look.saturation != 1 {
                let f = CIFilter.colorControls()
                f.inputImage = img
                f.saturation = Float(look.saturation)
                img = f.outputImage ?? img
            }
            return img
        }
        return CIImage(contentsOf: url, options: [.applyOrientationProperty: true])
    }

    /// 缩小到长边 maxSide 并"冻结"成位图 (调滑块时不用每次重新解码 RAW)
    func loadPreviewBase(_ url: URL, maxSide: CGFloat) -> CIImage? {
        guard let full = loadFull(url) else { return nil }
        let scaled = scale(full, maxSide: maxSide)
        guard let cg = context.createCGImage(scaled, from: scaled.extent, format: .RGBAh, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)) else { return nil }
        return CIImage(cgImage: cg)
    }

    func scale(_ img: CIImage, maxSide: CGFloat) -> CIImage {
        let long = max(img.extent.width, img.extent.height)
        guard long > maxSide else { return img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY)) }
        let f = CIFilter.lanczosScaleTransform()
        f.inputImage = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        f.scale = Float(maxSide / long)
        f.aspectRatio = 1
        return f.outputImage ?? img
    }

    // MARK: 渲染

    func apply(_ lrSettings: Settings, to input: CIImage) -> CIImage {
        let settings = SliderCalibration.map(lrSettings)
        let extent = input.extent
        let long = max(extent.width, extent.height)
        var img = input
        func v(_ k: String) -> Double { settings[k] ?? 0 }

        // 1. 曝光 (线性空间)
        let ev = v("Exposure2012")
        if ev != 0 {
            let f = CIFilter.exposureAdjust()
            f.inputImage = img
            f.ev = Float(ev)
            img = f.outputImage ?? img
        }

        // 1b. 去朦胧 (局部): 暗通道估计每个地方有多少雾 (远处、天边多, 近处清楚的地方几乎没有), 有雾的地方多去一点.
        //     Lightroom 的去朦胧也是按区域的; 整张图统一抬黑点和它差得远 (实测)
        let dehaze = v("Dehaze") / 100
        if dehaze > 0 && LUT.tv("dehaze.local") > 0 {
            img = localDehaze(img, amount: dehaze, long: long)
        }

        // 2. 颜色 / 色调 LUT
        if LUT.needed(settings) {
            let f = CIFilter.colorCubeWithColorSpace()
            f.inputImage = img
            f.cubeDimension = Float(LUT.size)
            f.cubeData = LUT.build(settings)
            f.colorSpace = sRGB
            img = f.outputImage ?? img
        }

        // 3. 清晰度 (大半径反锐化) / 纹理 (小半径)
        let clarity = v("Clarity2012")
        if clarity != 0 {
            let f = CIFilter.unsharpMask()
            f.inputImage = img.clampedToExtent()
            f.radius = Float(long * 0.012)
            f.intensity = Float(clarity / 100 * 0.55)
            img = (f.outputImage ?? img).cropped(to: extent)
        }
        let texture = v("Texture")
        if texture != 0 {
            let f = CIFilter.unsharpMask()
            f.inputImage = img.clampedToExtent()
            f.radius = Float(max(1, long * 0.0018))
            f.intensity = Float(texture / 100 * 0.9)
            img = (f.outputImage ?? img).cropped(to: extent)
        }

        // 4. 暗角: 按 Lightroom 实测的形状 (中间约 30% 不变, 往外快速变暗; -50 时四角约 -3 档)
        let vig = v("PostCropVignetteAmount")
        if vig != 0 {
            img = applyVignette(img, amount: vig)
        }

        // 5. 颗粒
        let grain = v("GrainAmount")
        if grain > 0, let noise = CIFilter.randomGenerator().outputImage {
            let size = max(1, long / 1400)  // 颗粒大小跟随图片尺寸
            // 灰色噪点, 以 0 为中心 (可正可负), 直接加到图片上
            let k = CGFloat(grain / 100 * 0.16)
            let mono = noise
                .transformed(by: CGAffineTransform(scaleX: size, y: size))
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: k, y: 0, z: 0, w: 0),
                    "inputBVector": CIVector(x: k, y: 0, z: 0, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBiasVector": CIVector(x: -k / 2, y: -k / 2, z: -k / 2, w: 0),
                ])
                .cropped(to: extent)
            img = mono.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: img]).cropped(to: extent)
        }
        return img
    }

    /// 局部去朦胧: 雾 = 暗通道 (RGB 最小值, 取局部最小再模糊) × 强度; 结果 = (原图 - 雾) / (1 - 雾)
    private func localDehaze(_ img: CIImage, amount: Double, long: CGFloat) -> CIImage {
        let extent = img.extent
        let k = min(0.85, amount * LUT.tv("dehaze.lk"))
        let radius = Float(max(1, long * LUT.tv("dehaze.radius")))
        var dark = img.applyingFilter("CIMinimumComponent")
        dark = dark.clampedToExtent().applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: radius])
        dark = dark.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius * 2]).cropped(to: extent)
        let haze = dark.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: k, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: k, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
        let oneMinus = haze.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: -1, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: -1, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: -1, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: 1, y: 1, z: 1, w: 0)])
        let num = haze.applyingFilter("CISubtractBlendMode", parameters: [kCIInputBackgroundImageKey: img])
        let out = oneMinus.applyingFilter("CIDivideBlendMode", parameters: [kCIInputBackgroundImageKey: num])
        return out.applyingFilter("CIColorClamp").cropped(to: extent)
    }

    /// 暗角系数图: 每个点的亮度倍数 (线性). 形状来自 Lightroom 渲染的对比测量:
    /// -50 时 1 - 0.89 × smoothstep(0.33, 0.9, r), r = 到中心的距离 (四角 = 1, 按画面宽高各自归一化, 所以是椭圆);
    /// 强度按「档」缩放: 倍数 = (-50 时的倍数) 的 |amount|/50 次方. 正值 (变亮) 用一半的强度往反方向.
    static func vignetteFactor(r: Double, amount: Double) -> Double {
        let t = min(1, max(0, (r - 0.33) / (0.9 - 0.33)))
        let s = t * t * (3 - 2 * t)
        let base = 1 - 0.89 * s
        let k = abs(amount) / 50
        return amount < 0 ? pow(base, k) : pow(base, -k * 0.5)
    }

    private func applyVignette(_ img: CIImage, amount: Double) -> CIImage {
        let extent = img.extent
        let n = 256
        var px = [Float](repeating: 1, count: n * n * 4)
        for y in 0..<n {
            for x in 0..<n {
                let dx = (Double(x) + 0.5) / Double(n) * 2 - 1, dy = (Double(y) + 0.5) / Double(n) * 2 - 1
                let f = Float(Self.vignetteFactor(r: sqrt(dx * dx + dy * dy) / sqrt(2), amount: amount))
                let i = (y * n + x) * 4
                px[i] = f; px[i + 1] = f; px[i + 2] = f
            }
        }
        let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
        let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        let map = CIImage(bitmapData: data, bytesPerRow: n * 16, size: CGSize(width: n, height: n), format: .RGBAf, colorSpace: linear)
            .transformed(by: CGAffineTransform(scaleX: extent.width / CGFloat(n), y: extent.height / CGFloat(n))
                .concatenating(CGAffineTransform(translationX: extent.minX, y: extent.minY)))
            .clampedToExtent().cropped(to: extent)
        return img.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: map]).cropped(to: extent)
    }

    func makeNSImage(_ img: CIImage) -> NSImage? {
        guard let cg = context.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: sRGB) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: img.extent.width, height: img.extent.height))
    }

    func writeJPEG(_ img: CIImage, to url: URL, quality: Double = 0.92) throws {
        try context.writeJPEGRepresentation(of: img, to: url, colorSpace: sRGB,
                                            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality])
    }

    /// 拍摄时间 (用来按场景分组)
    static func captureDate(_ url: URL) -> Date? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any],
              let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any],
              let s = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String else { return nil }
        let f = DateFormatter()
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f.date(from: s)
    }
}

// MARK: - 滑块校准

/// 参数都是 Lightroom 的数值 (界面显示、发给 Lightroom 的都是这个); 渲染前换算成本引擎要用的强度,
/// 让同一个数值在这里和在 Lightroom 里看起来一样 (系数用 Lightroom 自己渲染的参考图对比得出).
/// 校准时可以用 defaults 覆盖: calib.<参数>+ / calib.<参数>- (正值 / 负值的系数)
enum SliderCalibration {
    /// 参数 -> (正值系数, 负值系数); 没列出的不变
    /// 只收了「明显更接近、又不是极端值」的. 高光/阴影/白色/黑色已经改成按 Lightroom 实测的曲线 (lightroomToneTable), 不在这里
    static let gains: [String: (pos: Double, neg: Double)] = [
        "Exposure2012": (1.0, 1.2),
        "Vibrance": (1.0, 1.2),
        "SplitToningHighlightSaturation": (0.85, 1.0),
        "SplitToningShadowSaturation": (0.85, 1.0),
    ]

    nonisolated(unsafe) static var overrides: [String: Double] = [:]   // 校准时临时指定, 键 "Contrast2012+"

    static func gain(_ key: String, positive: Bool) -> Double {
        let o = "calib.\(key)" + (positive ? "+" : "-")
        if let v = overrides[key + (positive ? "+" : "-")] { return v }
        if UserDefaults.standard.object(forKey: o) != nil { return UserDefaults.standard.double(forKey: o) }
        guard let g = gains[key] else { return 1 }
        return positive ? g.pos : g.neg
    }

    static func map(_ s: Settings) -> Settings {
        var out = s
        for (k, v) in s where v != 0 && !Params.noBlend.contains(k) {
            out[k] = v * gain(k, positive: v > 0)
        }
        return out
    }
}

// MARK: - 3D LUT

enum LUT {
    static let size = 33
    static let lutKeys: [String] = {
        var k = ["IncrementalTemperature", "IncrementalTint", "Contrast2012", "Highlights2012", "Shadows2012",
                 "Whites2012", "Blacks2012", "Dehaze", "Vibrance", "Saturation",
                 "ParametricHighlights", "ParametricLights", "ParametricDarks", "ParametricShadows",
                 "SplitToningShadowSaturation", "SplitToningHighlightSaturation"]
        for c in Params.colors { k += ["HueAdjustment\(c.key)", "SaturationAdjustment\(c.key)", "LuminanceAdjustment\(c.key)"] }
        return k
    }()

    static func needed(_ s: Settings) -> Bool { lutKeys.contains { (s[$0] ?? 0) != 0 } }

    @inline(__always) static func toLinear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    @inline(__always) static func toGamma(_ c: Double) -> Double {
        let x = max(0, c)
        return x <= 0.0031308 ? x * 12.92 : 1.055 * pow(x, 1 / 2.4) - 0.055
    }
    @inline(__always) static func lum(_ r: Double, _ g: Double, _ b: Double) -> Double { 0.2126 * r + 0.7152 * g + 0.0722 * b }
    @inline(__always) static func bell(_ x: Double, _ c: Double, _ w: Double) -> Double { let d = (x - c) / w; return exp(-d * d) }

    /// Lightroom (PV2012, Adobe Standard) 的高光 / 阴影 / 白色 / 黑色滑块: 每单位滑块 (滑块值 / 100) 让每个亮度 (sRGB 亮度 0, 0.05 … 1) 变化多少.
    /// 来自同一张照片在 Lightroom 里 ±50 / ±60 的实际渲染和原图逐像素对比 (两张校准照片的平均, ~/Toolula/Data/LightroomCalibrate).
    /// 以前用的是手写的钟形曲线, 作用范围太窄: 例如黑色 -50 在 Lightroom 里让 10%~15% 亮度的地方暗 0.08, 以前只暗 0.014.
    /// 键: 滑块 + 方向 + 力度 (25 / 50 / 100), 例 "Blacks2012-50". 中间的力度按两边的表插值 (Lightroom 的滑块不是线性的).
    nonisolated(unsafe) static var lightroomToneTable: [String: [Double]] = [
        "Highlights2012+25": [0.0011, 0.0029, 0.0050, 0.0080, 0.0120, 0.0172, 0.0242, 0.0355, 0.0543, 0.0786, 0.1026, 0.1241, 0.1440, 0.1610, 0.1725, 0.1757, 0.1693, 0.1535, 0.1249, 0.0887, 0.0000],
        "Highlights2012+50": [0.0008, 0.0025, 0.0047, 0.0079, 0.0121, 0.0174, 0.0245, 0.0361, 0.0550, 0.0793, 0.1028, 0.1233, 0.1420, 0.1570, 0.1647, 0.1636, 0.1532, 0.1341, 0.1056, 0.0741, 0.0000],
        "Highlights2012+100": [0.0008, 0.0025, 0.0048, 0.0080, 0.0122, 0.0177, 0.0252, 0.0371, 0.0562, 0.0800, 0.1022, 0.1206, 0.1360, 0.1461, 0.1482, 0.1430, 0.1310, 0.1106, 0.0826, 0.0556, 0.0000],
        "Highlights2012-25": [0.0014, 0.0036, 0.0058, 0.0086, 0.0123, 0.0174, 0.0242, 0.0350, 0.0524, 0.0754, 0.0994, 0.1203, 0.1385, 0.1566, 0.1703, 0.1722, 0.1653, 0.1524, 0.1236, 0.0837, 0.0000],
        "Highlights2012-50": [0.0011, 0.0030, 0.0052, 0.0081, 0.0120, 0.0171, 0.0237, 0.0343, 0.0513, 0.0740, 0.0980, 0.1196, 0.1391, 0.1584, 0.1738, 0.1786, 0.1759, 0.1670, 0.1404, 0.0999, 0.0000],
        "Highlights2012-100": [0.0009, 0.0027, 0.0049, 0.0078, 0.0117, 0.0167, 0.0232, 0.0333, 0.0495, 0.0710, 0.0944, 0.1169, 0.1383, 0.1598, 0.1775, 0.1857, 0.1871, 0.1820, 0.1596, 0.1225, 0.0000],
        "Shadows2012+25": [0.0318, 0.0714, 0.0859, 0.0935, 0.0898, 0.0790, 0.0689, 0.0616, 0.0568, 0.0540, 0.0451, 0.0295, 0.0188, 0.0149, 0.0125, 0.0101, 0.0077, 0.0057, 0.0041, 0.0026, 0.0000],
        "Shadows2012+50": [0.0371, 0.0817, 0.0947, 0.0997, 0.0936, 0.0816, 0.0708, 0.0631, 0.0577, 0.0544, 0.0451, 0.0294, 0.0187, 0.0149, 0.0125, 0.0099, 0.0073, 0.0051, 0.0032, 0.0018, 0.0000],
        "Shadows2012+100": [0.0488, 0.1034, 0.1119, 0.1114, 0.1015, 0.0872, 0.0749, 0.0658, 0.0591, 0.0549, 0.0452, 0.0293, 0.0185, 0.0148, 0.0124, 0.0097, 0.0071, 0.0047, 0.0028, 0.0014, 0.0000],
        "Shadows2012-25": [0.0224, 0.0525, 0.0676, 0.0772, 0.0773, 0.0715, 0.0649, 0.0591, 0.0550, 0.0524, 0.0430, 0.0279, 0.0184, 0.0152, 0.0127, 0.0094, 0.0061, 0.0030, 0.0007, -0.0004, 0.0000],
        "Shadows2012-50": [0.0193, 0.0461, 0.0613, 0.0719, 0.0738, 0.0695, 0.0636, 0.0581, 0.0543, 0.0519, 0.0428, 0.0279, 0.0185, 0.0153, 0.0128, 0.0097, 0.0066, 0.0038, 0.0015, 0.0004, 0.0000],
        "Shadows2012-100": [0.0147, 0.0367, 0.0515, 0.0629, 0.0669, 0.0652, 0.0610, 0.0560, 0.0526, 0.0506, 0.0421, 0.0278, 0.0186, 0.0154, 0.0129, 0.0099, 0.0069, 0.0041, 0.0019, 0.0008, 0.0000],
        "Whites2012+25": [0.0006, 0.0020, 0.0044, 0.0082, 0.0132, 0.0192, 0.0264, 0.0354, 0.0455, 0.0545, 0.0632, 0.0729, 0.0823, 0.0906, 0.0981, 0.1038, 0.1082, 0.1129, 0.1142, 0.1082, 0.0000],
        "Whites2012+50": [0.0013, 0.0043, 0.0093, 0.0171, 0.0273, 0.0394, 0.0538, 0.0719, 0.0907, 0.1046, 0.1164, 0.1305, 0.1444, 0.1561, 0.1655, 0.1718, 0.1732, 0.1661, 0.1444, 0.1125, 0.0000],
        "Whites2012+100": [0.0077, 0.0242, 0.0486, 0.0836, 0.1259, 0.1738, 0.2239, 0.2710, 0.3020, 0.3064, 0.3017, 0.3055, 0.3087, 0.3014, 0.2803, 0.2444, 0.1995, 0.1510, 0.1037, 0.0667, 0.0000],
        "Whites2012-25": [0.0005, 0.0020, 0.0047, 0.0086, 0.0134, 0.0191, 0.0263, 0.0350, 0.0452, 0.0565, 0.0680, 0.0784, 0.0870, 0.0940, 0.0998, 0.1051, 0.1103, 0.1141, 0.1119, 0.1007, 0.0000],
        "Whites2012-50": [0.0003, 0.0013, 0.0031, 0.0058, 0.0093, 0.0137, 0.0193, 0.0263, 0.0348, 0.0447, 0.0553, 0.0656, 0.0749, 0.0835, 0.0917, 0.0995, 0.1072, 0.1134, 0.1128, 0.1031, 0.0000],
        "Whites2012-100": [0.0002, 0.0007, 0.0016, 0.0031, 0.0051, 0.0076, 0.0109, 0.0152, 0.0206, 0.0272, 0.0347, 0.0426, 0.0505, 0.0589, 0.0680, 0.0782, 0.0895, 0.1013, 0.1092, 0.1087, 0.0000],
        "Blacks2012+25": [0.0296, 0.0594, 0.0592, 0.0576, 0.0545, 0.0505, 0.0468, 0.0440, 0.0417, 0.0393, 0.0362, 0.0321, 0.0276, 0.0233, 0.0190, 0.0149, 0.0111, 0.0076, 0.0045, 0.0021, 0.0000],
        "Blacks2012+50": [0.0253, 0.0550, 0.0647, 0.0728, 0.0768, 0.0777, 0.0774, 0.0768, 0.0758, 0.0729, 0.0676, 0.0603, 0.0520, 0.0437, 0.0353, 0.0270, 0.0193, 0.0125, 0.0070, 0.0033, 0.0000],
        "Blacks2012+100": [0.0259, 0.0589, 0.0735, 0.0853, 0.0912, 0.0937, 0.0944, 0.0936, 0.0907, 0.0852, 0.0773, 0.0679, 0.0577, 0.0476, 0.0379, 0.0288, 0.0205, 0.0132, 0.0072, 0.0034, 0.0000],
        "Blacks2012-25": [0.0598, 0.1319, 0.1458, 0.1394, 0.1225, 0.1054, 0.0911, 0.0813, 0.0739, 0.0668, 0.0594, 0.0513, 0.0428, 0.0347, 0.0275, 0.0211, 0.0156, 0.0107, 0.0070, 0.0051, 0.0000],
        "Blacks2012-50": [0.0388, 0.0977, 0.1320, 0.1454, 0.1372, 0.1212, 0.1060, 0.0950, 0.0872, 0.0801, 0.0722, 0.0630, 0.0532, 0.0435, 0.0347, 0.0268, 0.0198, 0.0135, 0.0088, 0.0066, 0.0000],
        "Blacks2012-100": [0.0209, 0.0587, 0.0992, 0.1444, 0.1799, 0.1956, 0.1905, 0.1748, 0.1594, 0.1466, 0.1338, 0.1191, 0.1026, 0.0851, 0.0682, 0.0526, 0.0386, 0.0263, 0.0184, 0.0179, 0.0000],
        "Contrast2012+25": [-0.0236, -0.0571, -0.0763, -0.0900, -0.0944, -0.0914, -0.0838, -0.0720, -0.0513, -0.0199, 0.0143, 0.0435, 0.0657, 0.0806, 0.0896, 0.0932, 0.0897, 0.0787, 0.0610, 0.0426, 0.0000],
        "Contrast2012+50": [-0.0220, -0.0547, -0.0754, -0.0901, -0.0950, -0.0921, -0.0839, -0.0715, -0.0510, -0.0200, 0.0140, 0.0431, 0.0656, 0.0808, 0.0899, 0.0933, 0.0896, 0.0786, 0.0611, 0.0427, 0.0000],
        "Contrast2012+100": [-0.0181, -0.0478, -0.0711, -0.0888, -0.0954, -0.0930, -0.0838, -0.0699, -0.0489, -0.0186, 0.0146, 0.0434, 0.0659, 0.0813, 0.0901, 0.0928, 0.0890, 0.0783, 0.0611, 0.0431, 0.0000],
        "Contrast2012-25": [-0.0250, -0.0576, -0.0725, -0.0831, -0.0857, -0.0823, -0.0752, -0.0637, -0.0446, -0.0174, 0.0119, 0.0379, 0.0581, 0.0721, 0.0813, 0.0855, 0.0835, 0.0746, 0.0597, 0.0436, 0.0000],
        "Contrast2012-50": [-0.0268, -0.0609, -0.0749, -0.0842, -0.0854, -0.0813, -0.0738, -0.0618, -0.0429, -0.0175, 0.0099, 0.0348, 0.0549, 0.0694, 0.0794, 0.0851, 0.0845, 0.0768, 0.0624, 0.0462, 0.0000],
        "Contrast2012-100": [-0.0300, -0.0664, -0.0783, -0.0850, -0.0842, -0.0788, -0.0702, -0.0573, -0.0389, -0.0152, 0.0095, 0.0316, 0.0502, 0.0649, 0.0762, 0.0837, 0.0854, 0.0799, 0.0668, 0.0510, 0.0000],
    ]

    /// 每单位滑块的亮度变化. amount = 滑块值 / 100 (带正负)
    @inline(__always) static func lightroomTone(_ key: String, amount: Double, _ x: Double) -> Double {
        let sign = amount > 0 ? "+" : "-", mag = min(100, abs(amount) * 100)
        func at(_ m: Int) -> Double {
            guard let t = lightroomToneTable[key + sign + String(m)] else { return 0 }
            let p = min(1, max(0, x)) * 20
            let i = min(19, Int(p)), f = p - Double(i)
            return t[i] * (1 - f) + t[i + 1] * f
        }
        if mag <= 25 { return at(25) }
        if mag <= 50 { let f = (mag - 25) / 25; return at(25) * (1 - f) + at(50) * f }
        let f = (mag - 50) / 50; return at(50) * (1 - f) + at(100) * f
    }

    /// 色调曲线 (输入/输出都是 0~1 的亮度)
    static func toneCurve(_ x: Double, _ s: Settings) -> Double {
        func v(_ k: String) -> Double { (s[k] ?? 0) / 100 }
        var y = x
        // 高光 / 阴影 / 白色 / 黑色: 用 Lightroom 实际渲染量出来的曲线 (见 lightroomTone)
        for k in ["Contrast2012", "Highlights2012", "Shadows2012", "Whites2012", "Blacks2012"] {
            let t = v(k)
            if t != 0 { y += t * lightroomTone(k, amount: t, x) }
        }
        y += v("ParametricHighlights") * 0.08 * bell(x, 0.88, 0.10)
        y += v("ParametricLights") * 0.08 * bell(x, 0.63, 0.12)
        y += v("ParametricDarks") * 0.08 * bell(x, 0.37, 0.12)
        y += v("ParametricShadows") * 0.08 * bell(x, 0.13, 0.10)
        return min(1, max(0, y))
    }

    static func hueRGB(_ h: Double) -> (Double, Double, Double) {
        // 纯色 (饱和度 1, 亮度 0.5)
        let hh = (h.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) / 60
        let x = 1 - abs(hh.truncatingRemainder(dividingBy: 2) - 1)
        switch Int(hh) {
        case 0: return (1, x, 0)
        case 1: return (x, 1, 0)
        case 2: return (0, 1, x)
        case 3: return (0, x, 1)
        case 4: return (x, 0, 1)
        default: return (1, 0, x)
        }
    }

    static func rgbToHsl(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let mx = max(r, g, b), mn = min(r, g, b)
        let l = (mx + mn) / 2
        guard mx - mn > 1e-6 else { return (0, 0, l) }
        let d = mx - mn
        let s = l > 0.5 ? d / (2 - mx - mn) : d / (mx + mn)
        var h: Double
        if mx == r { h = (g - b) / d + (g < b ? 6 : 0) } else if mx == g { h = (b - r) / d + 2 } else { h = (r - g) / d + 4 }
        h *= 60
        return (h, s, l)
    }

    static func hslToRgb(_ h: Double, _ s: Double, _ l: Double) -> (Double, Double, Double) {
        guard s > 1e-6 else { return (l, l, l) }
        func f(_ p: Double, _ q: Double, _ t0: Double) -> Double {
            var t = t0
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6 { return p + (q - p) * 6 * t }
            if t < 0.5 { return q }
            if t < 2.0 / 3 { return p + (q - p) * (2.0 / 3 - t) * 6 }
            return p
        }
        let q = l < 0.5 ? l * (1 + s) : l + s - l * s
        let p = 2 * l - q
        let hh = h / 360
        return (f(p, q, hh + 1.0 / 3), f(p, q, hh), f(p, q, hh - 1.0 / 3))
    }

    /// 和 Lightroom 对齐的几个系数 (校准时可以临时替换, 见 SelfTest 的 --calib-batch)
    nonisolated(unsafe) static var tune: [String: Double] = [:]
    static let tuneDefaults: [String: Double] = [
        "tone.ratio": 0.5,      // 色调曲线提亮时: 0 = 三个通道加同样的亮度 (颜色变淡), 1 = 按比例放大 (保持饱和度, 像 Lightroom)
        "tone.ratioDown": 0,    // 压暗时同上
        "hsl.width": 42,        // HSL 每个颜色影响的色相范围 (度, 两边各)
        "hsl.sat": 1,           // HSL 饱和度的力度
        "hsl.lum": 0.22,        // HSL 明亮度的力度
        "hsl.hue": 35,          // HSL 色相每单位转多少度
        "hsl.lumSat": 1,        // 1 = 明亮度只对有颜色的像素起作用 (灰的几乎不动)
        "dehaze.k": 0.10,       // 去朦胧: 黑点往上抬多少
        "dehaze.sat": 0,        // 去朦胧: 加多少饱和度 (按区域去朦胧时不用另外加, 实测)
        "dehaze.local": 1,      // 1 = 按区域去朦胧 (暗通道, 和 Lightroom 差距 6.7 -> 5.0), 0 = 整张图抬黑点
        "dehaze.lk": 0.9,       // 按区域去朦胧的力度
        "dehaze.radius": 0.01,  // 暗通道的范围 (占长边的比例)
        "vib.pow": 1,           // 自然饱和度: 已经很鲜艳的颜色少加多少 ((1 - 饱和度) 的次方, 越小越接近一视同仁)
        "vib.k": 0.9,           // 自然饱和度的力度
        "order.colorFirst": 0,  // 1 = 先做颜色 (HSL / 饱和度) 再做色调曲线
        "sat.mode": 0,          // 1 = 饱和度以亮度为中心放大 (亮度不变), 0 = 在 HSL 里乘
    ]
    @inline(__always) static func tv(_ k: String) -> Double { tune[k] ?? tuneDefaults[k] ?? 0 }

    static func build(_ s: Settings) -> Data {
        func v(_ k: String) -> Double { (s[k] ?? 0) / 100 }
        let toneRatio = tv("tone.ratio"), toneRatioDown = tv("tone.ratioDown"), hslWidth = tv("hsl.width"), hslSat = tv("hsl.sat"), hslLum = tv("hsl.lum")
        let hslHue = tv("hsl.hue"), hslLumSat = tv("hsl.lumSat"), dehazeK = tv("dehaze.k"), dehazeSat = tv("dehaze.sat")
        let vibPow = tv("vib.pow"), vibK = tv("vib.k")
        let colorFirst = tv("order.colorFirst") > 0, satMode = tv("sat.mode"), dehazeLocal = tv("dehaze.local") > 0
        let n = size
        var data = [Float](repeating: 0, count: n * n * n * 4)
        let temp = v("IncrementalTemperature"), tint = v("IncrementalTint")
        let dehaze = v("Dehaze"), vib = v("Vibrance"), sat = v("Saturation")
        let hueAdj = Params.colors.map { v("HueAdjustment\($0.key)") }
        let satAdj = Params.colors.map { v("SaturationAdjustment\($0.key)") }
        let lumAdj = Params.colors.map { v("LuminanceAdjustment\($0.key)") }
        let hasHSL = (hueAdj + satAdj + lumAdj).contains { $0 != 0 }
        let shHue = s["SplitToningShadowHue"] ?? 0, shSat = v("SplitToningShadowSaturation")
        let hiHue = s["SplitToningHighlightHue"] ?? 0, hiSat = v("SplitToningHighlightSaturation")
        let balance = v("SplitToningBalance")
        let shCol = hueRGB(shHue), hiCol = hueRGB(hiHue)
        // 白平衡通道倍数
        let wr = 1 + 0.28 * temp, wb = 1 - 0.28 * temp, wg = 1 - 0.18 * tint

        // 预先算好色调曲线
        let curveN = 1024
        let curve = (0...curveN).map { toneCurve(Double($0) / Double(curveN), s) }
        func applyCurve(_ x: Double) -> Double {
            let p = min(1, max(0, x)) * Double(curveN)
            let i = Int(p), f = p - Double(i)
            return i >= curveN ? curve[curveN] : curve[i] * (1 - f) + curve[i + 1] * f
        }

        // 色调曲线 (作用在亮度上, 保持色相)
        func tone(_ r: inout Double, _ g: inout Double, _ b: inout Double) {
            let L = lum(r, g, b)
            let dL = applyCurve(L) - L
            let ratio = dL > 0 ? toneRatio : toneRatioDown
            if ratio > 0 && L > 0.002 {
                // 按比例放大 / 缩小 (保持饱和度) 和加同样的亮度按 ratio 混合
                let k = (L + dL) / L
                r = (1 - ratio) * (r + dL) + ratio * r * k
                g = (1 - ratio) * (g + dL) + ratio * g * k
                b = (1 - ratio) * (b + dL) + ratio * b * k
            } else {
                r += dL; g += dL; b += dL
            }
            r = min(1, max(0, r)); g = min(1, max(0, g)); b = min(1, max(0, b))
        }
        // HSL / 自然饱和度 / 饱和度
        func color(_ r: inout Double, _ g: inout Double, _ b: inout Double) {
            var (h, sl, l) = rgbToHsl(r, g, b)
            if hasHSL && sl > 0.001 {
                var dh = 0.0, ds = 0.0, dl = 0.0
                for (i, c) in Params.colors.enumerated() {
                    var dist = abs(h - c.hue)
                    if dist > 180 { dist = 360 - dist }
                    let w = max(0, 1 - dist / hslWidth)
                    if w > 0 { dh += w * hueAdj[i]; ds += w * satAdj[i]; dl += w * lumAdj[i] }
                }
                h = (h + dh * hslHue + 360).truncatingRemainder(dividingBy: 360)
                sl *= max(0, 1 + ds * hslSat)
                l += dl * hslLum * (hslLumSat > 0 ? min(1, sl * 2) : 1) * (1 - abs(2 * l - 1) * 0.5)
            }
            var f = 1.0   // 自然饱和度 / 饱和度 / 去朦胧 合起来的饱和度倍数
            if vib != 0 { f *= max(0, 1 + vib * (vib > 0 ? pow(max(0, 1 - sl), vibPow) * vibK : 0.8)) }
            if sat != 0 { f *= max(0, 1 + sat) }
            if dehaze > 0 { f *= 1 + dehaze * dehazeSat }
            if satMode > 0 {
                // 先做 HSL, 再以亮度为中心放大颜色 (亮度不变, 暗的颜色也能变浓)
                sl = min(1, max(0, sl)); l = min(1, max(0, l))
                (r, g, b) = hslToRgb(h, sl, l)
                let Y = lum(r, g, b)
                r = Y + (r - Y) * f; g = Y + (g - Y) * f; b = Y + (b - Y) * f
                r = min(1, max(0, r)); g = min(1, max(0, g)); b = min(1, max(0, b))
            } else {
                sl = min(1, max(0, sl * f)); l = min(1, max(0, l))
                (r, g, b) = hslToRgb(h, sl, l)
            }
        }

        var idx = 0
        for bi in 0..<n {
            for gi in 0..<n {
                for ri in 0..<n {
                    var r = Double(ri) / Double(n - 1), g = Double(gi) / Double(n - 1), b = Double(bi) / Double(n - 1)

                    // 白平衡 (线性空间, 保持亮度)
                    if temp != 0 || tint != 0 {
                        var lr = toLinear(r), lg = toLinear(g), lb = toLinear(b)
                        let y0 = lum(lr, lg, lb)
                        lr *= wr; lg *= wg; lb *= wb
                        let y1 = lum(lr, lg, lb)
                        if y1 > 1e-6 { let k = y0 / y1; lr *= k; lg *= k; lb *= k }
                        r = toGamma(lr); g = toGamma(lg); b = toGamma(lb)
                    }

                    // 去朦胧
                    if dehaze > 0 && !dehazeLocal {
                        let d = min(0.6, dehazeK * dehaze)
                        r = (r - d) / (1 - d); g = (g - d) / (1 - d); b = (b - d) / (1 - d)
                    } else if dehaze < 0 {
                        let d = -dehaze * 0.30
                        r = r * (1 - d) + 0.78 * d; g = g * (1 - d) + 0.78 * d; b = b * (1 - d) + 0.80 * d
                    }

                    if colorFirst { color(&r, &g, &b); tone(&r, &g, &b) } else { tone(&r, &g, &b); color(&r, &g, &b) }

                    // 颜色分级 (阴影/高光上色)
                    if shSat > 0 || hiSat > 0 {
                        let LL = lum(r, g, b)
                        let mid = 0.5 + balance * 0.3
                        let wsh = shSat * 0.22 * pow(max(0, 1 - LL / max(0.05, mid * 2)), 1.5)
                        let whi = hiSat * 0.22 * pow(max(0, (LL - (1 - (1 - mid) * 2)) / max(0.05, (1 - mid) * 2)), 1.5)
                        r += (shCol.0 - 0.5) * wsh + (hiCol.0 - 0.5) * whi
                        g += (shCol.1 - 0.5) * wsh + (hiCol.1 - 0.5) * whi
                        b += (shCol.2 - 0.5) * wsh + (hiCol.2 - 0.5) * whi
                    }

                    data[idx] = Float(min(1, max(0, r)))
                    data[idx + 1] = Float(min(1, max(0, g)))
                    data[idx + 2] = Float(min(1, max(0, b)))
                    data[idx + 3] = 1
                    idx += 4
                }
            }
        }
        return data.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}
