import SwiftUI
import AppKit
import CoreImage

/// 连接的修图软件
enum EditorApp: String, CaseIterable, Identifiable {
    case lightroom = "Lightroom Classic"
    case photoshop = "Photoshop"
    case luminar = "Luminar Neo"
    case toolula = "Toolula Image"
    var id: String { rawValue }

    var bundleIds: [String] {
        switch self {
        case .lightroom: return ["com.adobe.LightroomClassicCC7"]
        case .photoshop: return ["com.adobe.Photoshop"]
        case .luminar: return ["com.skylum.luminarneo", "com.skylum.LuminarNeo", "com.skylum.luminar-neo", "com.skylum.luminarneo.mas"]
        case .toolula: return ["com.toolula.image"]
        }
    }

    var nameHint: String {
        switch self {
        case .lightroom: return "Lightroom Classic"
        case .photoshop: return "Adobe Photoshop"
        case .luminar: return "Luminar Neo"
        case .toolula: return "Toolula Image"
        }
    }

    /// 找到这台电脑上安装的 App (找不到返回 nil)
    var url: URL? {
        for id in bundleIds {
            if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { return u }
        }
        // 按名字找 (Photoshop 的文件夹带年份, 例如 Adobe Photoshop 2026)
        let fm = FileManager.default
        for dir in ["/Applications", NSHomeDirectory() + "/Applications"] {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.localizedCaseInsensitiveContains(nameHint) {
                let path = (dir as NSString).appendingPathComponent(item)
                if item.hasSuffix(".app") { return URL(fileURLWithPath: path) }
                if let inner = try? fm.contentsOfDirectory(atPath: path),
                   let app = inner.first(where: { $0.hasSuffix(".app") && $0.localizedCaseInsensitiveContains(nameHint.components(separatedBy: " ").last ?? "") }) {
                    return URL(fileURLWithPath: (path as NSString).appendingPathComponent(app))
                }
            }
        }
        return nil
    }

    var installed: Bool { url != nil }
}

enum Integrations {
    static var baseFolder: URL {
        AppPaths.exports
    }

    static func stampFolder(_ name: String) -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HHmmss"
        let u = baseFolder.appendingPathComponent(name).appendingPathComponent(f.string(from: Date()))
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static func open(_ files: [URL], with app: EditorApp) -> Bool {
        guard let appURL = app.url, !files.isEmpty else { return false }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.open(files, withApplicationAt: appURL, configuration: cfg)
        return true
    }

    // MARK: Toolula Image: 原片 + 参数 (不复制、不改原片)

    /// Toolula Image 自带的命令行 (App 里的同一个程序, 不开窗口)
    static var toolulaCLI: URL? {
        guard let app = EditorApp.toolula.url else { return nil }
        let exe = app.appendingPathComponent("Contents/MacOS/toolula-image")
        return FileManager.default.isExecutableFile(atPath: exe.path) ? exe : nil
    }

    /// 把一张照片的调色交给 Toolula Image, 返回要在那边打开的文件.
    /// 只有全局调色: 参数写进 Toolula Image 自己的修图记录 (原片不动, 那边还能继续调).
    /// 有局部调整 / 人像精修 / AI 消除: 它的参数表达不了, 发修好的 16 位 TIFF.
    static func prepareForToolula(_ job: Exporter.Job, folder: URL) -> (URL?, String?) {
        guard !job.retouched, let cli = toolulaCLI else { return renderTIFF(job, to: folder) }
        let tmp = AIBridge.workDir.appendingPathComponent("ti_\(UUID().uuidString.prefix(6)).xmp")
        try? FileManager.default.createDirectory(at: AIBridge.workDir, withIntermediateDirectories: true)
        // 色温 / 色调保持相对值 (IncrementalTemperature), Toolula Image 按相对值读
        do { try Exporter.xmp(job.settings).write(to: tmp, atomically: true, encoding: .utf8) } catch {
            return (nil, String(localized: "写入失败：\(error.localizedDescription)"))
        }
        defer { try? FileManager.default.removeItem(at: tmp) }
        var args = ["apply", job.url.path, "--xmp", tmp.path, "--fresh"]
        if job.stars > 0 { args += ["--rating", String(job.stars)] }
        if !job.keywords.isEmpty { args += ["--keywords", job.keywords.joined(separator: ",")] }
        let (code, out) = Exporter.shell(cli.path, args)
        if code != 0 { return (nil, String(localized: "写入参数失败：\(out)")) }
        return (job.url, nil)
    }

    // MARK: Luminar Neo: 全尺寸 16 位 TIFF

    static func renderTIFF(_ job: Exporter.Job, to folder: URL) -> (URL?, String?) {
        let r = Renderer.shared
        guard var img = r.loadFull(job.url) else { return (nil, String(localized: "无法读取 \(job.url.lastPathComponent)")) }
        img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        let out = r.renderEdited(img, settings: job.settings, patches: job.patches, locals: job.locals, portrait: job.portrait, cache: MaskCache())
        let dest = Exporter.uniqueURL(folder, job.url.deletingPathExtension().lastPathComponent + ".tif")
        do {
            try r.context.writeTIFFRepresentation(of: out, to: dest, format: .RGBA16, colorSpace: r.sRGB, options: [:])
        } catch {
            return (nil, String(localized: "写入失败：\(error.localizedDescription)"))
        }
        if FileManager.default.fileExists(atPath: Exporter.exiftool) {
            Exporter.shell(Exporter.exiftool, ["-q", "-q", "-overwrite_original", "-tagsfromfile", job.url.path, "-all:all", "-unsafe",
                                               "-Orientation#=1", "-ThumbnailImage=", "-PreviewImage="] + Exporter.metadataArgs(job) + [dest.path])
        }
        return (dest, nil)
    }

    // MARK: LUT (.cube)

    /// 只包含颜色/色调的参数 (清晰度、纹理、暗角、颗粒这类和位置有关的效果放不进 LUT)
    static let lutKeysExcluded: Set<String> = ["Clarity2012", "Texture", "PostCropVignetteAmount", "GrainAmount"]

    /// 把一组参数做成 33×33×33 的 3D LUT
    static func cube(for settings: Settings, title: String, size n: Int = 33) -> String? {
        let s = settings.filter { !lutKeysExcluded.contains($0.key) }
        let r = Renderer.shared
        // 一张 n*n × n 的图, 每个像素是网格上的一个颜色 (sRGB 编码)
        let w = n * n, h = n
        var px = [Float](repeating: 1, count: w * h * 4)
        for b in 0..<n {
            for g in 0..<n {
                for rr in 0..<n {
                    let x = g * n + rr, y = b
                    let i = (y * w + x) * 4
                    px[i] = Float(rr) / Float(n - 1); px[i + 1] = Float(g) / Float(n - 1); px[i + 2] = Float(b) / Float(n - 1)
                }
            }
        }
        let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
        let input = CIImage(bitmapData: data, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: r.sRGB)
        let output = r.apply(s, to: input)
        var outPx = [Float](repeating: 0, count: w * h * 4)
        r.context.render(output, toBitmap: &outPx, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: r.sRGB)
        var lines = ["TITLE \"\(title.replacingOccurrences(of: "\"", with: "'"))\"", "# Toolula Core", "LUT_3D_SIZE \(n)",
                     "DOMAIN_MIN 0.0 0.0 0.0", "DOMAIN_MAX 1.0 1.0 1.0"]
        lines.reserveCapacity(n * n * n + 6)
        // .cube 顺序: 红色变化最快, 然后绿, 然后蓝
        // 输入和输出用同一种行顺序, 第 b 行就是蓝色第 b 档
        for b in 0..<n {
            for g in 0..<n {
                for rr in 0..<n {
                    let x = g * n + rr, row = b
                    let i = (row * w + x) * 4
                    func c(_ v: Float) -> String { String(format: "%.6f", min(1, max(0, v))) }
                    lines.append("\(c(outPx[i])) \(c(outPx[i + 1])) \(c(outPx[i + 2]))")
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func saveLUT(_ settings: Settings, name: String) -> (URL?, String?) {
        let dir = baseFolder.appendingPathComponent("LUTs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let dest = Exporter.uniqueURL(dir, safe + ".cube")
        guard let text = cube(for: settings, title: name) else { return (nil, String(localized: "生成 LUT 失败")) }
        do { try text.write(to: dest, atomically: true, encoding: .utf8) } catch { return (nil, error.localizedDescription) }
        return (dest, nil)
    }
}

// MARK: - 修图页的操作

extension Store {
    func sendToPhotoshop() {
        let items = selectedItems
        guard !items.isEmpty, !working else { return }
        guard EditorApp.photoshop.installed else { alert = String(localized: "没有找到 Photoshop。安装后这里会自动连接。"); return }
        let jobs = self.jobs(items)
        recordForLearning(items)
        let folder = Integrations.stampFolder("Photoshop")
        working = true
        Task {
            var outs: [URL] = [], errors: [String] = []
            for (i, job) in jobs.enumerated() {
                status = String(localized: "准备发送到 Photoshop \(i + 1)/\(jobs.count)")
                let (u, e) = await Task.detached { Exporter.prepareForLightroom(job, folder: folder) }.value
                if let u { outs.append(u) }
                if let e { errors.append(e) }
            }
            working = false
            if Integrations.open(outs, with: .photoshop) {
                status = String(localized: "已发送 \(outs.count) 张到 Photoshop（会在 Camera Raw 里打开，AI 的参数已经填好）")
            }
            if !errors.isEmpty { alert = errors.joined(separator: "\n") }
        }
    }

    func sendToLuminar() {
        let items = selectedItems
        guard !items.isEmpty, !working else { return }
        guard EditorApp.luminar.installed else { alert = String(localized: "没有找到 Luminar Neo。安装后这里会自动连接。"); return }
        let jobs = self.jobs(items)
        recordForLearning(items)
        let folder = Integrations.stampFolder("Luminar Neo")
        working = true
        Task {
            var outs: [URL] = [], errors: [String] = []
            for (i, job) in jobs.enumerated() {
                status = String(localized: "准备发送到 Luminar Neo \(i + 1)/\(jobs.count)（16 位 TIFF）")
                let (u, e) = await Task.detached { Integrations.renderTIFF(job, to: folder) }.value
                if let u { outs.append(u) }
                if let e { errors.append(e) }
            }
            working = false
            if Integrations.open(outs, with: .luminar) {
                status = String(localized: "已发送 \(outs.count) 张到 Luminar Neo（已带上 AI 的调色）")
            }
            if !errors.isEmpty { alert = errors.joined(separator: "\n") }
        }
    }

    /// Toolula Image: 原片不动, 把调色参数交给它 (在那边还能继续调); 有像素级修改的发修好的 16 位 TIFF
    func sendToToolula() {
        let items = selectedItems
        guard !items.isEmpty, !working else { return }
        guard EditorApp.toolula.installed else { alert = String(localized: "没有找到 Toolula Image。安装后这里会自动连接。"); return }
        let jobs = self.jobs(items)
        recordForLearning(items)
        let folder = Integrations.stampFolder("Toolula Image")
        working = true
        Task {
            var outs: [URL] = [], errors: [String] = []
            for (i, job) in jobs.enumerated() {
                status = String(localized: "准备发送到 Toolula Image \(i + 1)/\(jobs.count)")
                let (u, e) = await Task.detached { Integrations.prepareForToolula(job, folder: folder) }.value
                if let u { outs.append(u) }
                if let e { errors.append(e) }
            }
            working = false
            if Integrations.open(outs, with: .toolula) {
                status = String(localized: "已发送 \(outs.count) 张到 Toolula Image")
            }
            if !errors.isEmpty { alert = errors.joined(separator: "\n") }
        }
    }

    func exportLUT() {
        guard let item = current else { return }
        let name = "Toolula Core " + (item.url.deletingPathExtension().lastPathComponent)
        let settings = item.settings
        Task {
            let (u, e) = await Task.detached { Integrations.saveLUT(settings, name: name) }.value
            if let u {
                status = String(localized: "LUT 已保存：\(u.lastPathComponent)")
                alert = String(localized: "LUT 已保存到「~/Toolula/Exports/LUTs」。\n\n• Photoshop：图层 → 新建调整图层 → 颜色查找 → 载入 3D LUT\n• Luminar Neo：编辑 → LUT 映射 → 载入自定义 LUT\n\n清晰度、纹理、暗角、颗粒这类效果放不进 LUT。")
                NSWorkspace.shared.activateFileViewerSelecting([u])
            } else {
                alert = e
            }
        }
    }

    /// 存成 Camera Raw 预设: Lightroom Classic 和 Photoshop 共用同一个预设文件夹
    func savePresetForAdobe() {
        guard let item = current else { return }
        let a = NSAlert()
        a.messageText = String(localized: "存成 Lightroom / Photoshop 预设")
        a.informativeText = String(localized: "预设会出现在 Lightroom「修改照片 → 预设」和 Photoshop「Camera Raw → 预设」里（Toolula Core 修图 分组）。")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = "Toolula Core " + DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .short)
        a.accessoryView = field
        a.addButton(withTitle: String(localized: "保存"))
        a.addButton(withTitle: String(localized: "取消"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue
        let settings = AIBridge.numeric(item.settings)
        Task {
            let r = await Task.detached { AIBridge.run("preset", request: ["name": name, "settings": settings]) }.value
            if let e = r.error { alert = e } else {
                status = String(localized: "已存成预设「\(name)」（重启 Lightroom / Photoshop 后可见）")
            }
        }
    }
}

extension Store {
    /// 给 AI 工具用: 把刚修好的照片发送到指定软件
    func sendEdited(urls: [URL], to target: String) async -> String {
        let app: EditorApp
        switch target {
        case "lightroom": app = .lightroom
        case "photoshop": app = .photoshop
        case "luminar": app = .luminar
        case "toolula": app = .toolula
        default: return ""
        }
        guard app.installed else { return String(localized: "没有安装 \(app.rawValue)，没有发送。") }
        var expanded: [URL] = []
        for u in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue {
                expanded += (try? FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)) ?? []
            } else { expanded.append(u) }
        }
        let wanted = Set(expanded.map { $0.standardizedFileURL })
        let items = photos.filter { wanted.contains($0.url.standardizedFileURL) && $0.ai != nil }
        guard !items.isEmpty else { return String(localized: "没有修好的照片可以发送") }
        let jobs = self.jobs(items)
        if app == .toolula {
            let folder = Integrations.stampFolder(app.rawValue)
            var outs: [URL] = []
            for job in jobs {
                if let u = await Task.detached(operation: { Integrations.prepareForToolula(job, folder: folder).0 }).value { outs.append(u) }
            }
            _ = Integrations.open(outs, with: app)
            return String(localized: "已发送 \(outs.count) 张到 \(app.rawValue)")
        }
        let folder = Integrations.stampFolder(app.rawValue)
        var outs: [URL] = []
        for job in jobs {
            let r: (URL?, String?) = await Task.detached {
                app == .luminar ? Integrations.renderTIFF(job, to: folder) : Exporter.prepareForLightroom(job, folder: folder, masks: app == .lightroom)
            }.value
            if let u = r.0 { outs.append(u) }
        }
        _ = Integrations.open(outs, with: app)
        if app == .lightroom { LightroomSetup.wakePlugin() }
        return String(localized: "已发送 \(outs.count) 张到 \(app.rawValue)")
    }
}

/// 自动配置 Lightroom: App 里带着 Lightroom 插件, 启动时如果 Lightroom 装了就自动安装/更新
enum LightroomSetup {
    /// 叫醒 Lightroom 里的 Toolula Core 插件 (它在后台把局部调整做成蒙版). Lightroom 启动时不一定运行插件,
    /// 但开着时一定会收到这个链接; 刚启动的 Lightroom 可能还收不到, 所以 20 秒、60 秒后再叫一次
    static func wakePlugin() {
        let url = "lightroom://com.toolula.ai-photo-edit/wake"
        for delay in [0.0, 20, 60] {
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                Exporter.shell("/usr/bin/open", ["-g", url])
            }
        }
    }

    static var modulesDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Adobe/Lightroom/Modules")
    }

    /// 返回: nil = 不需要/没装 Lightroom, true = 已安装或更新, false = 失败
    @discardableResult
    static func syncPlugin() -> Bool? {
        guard EditorApp.lightroom.installed,
              let bundled = Bundle.main.url(forResource: "AIPhotoEdit", withExtension: "lrplugin") else { return nil }
        let fm = FileManager.default
        let dest = modulesDir.appendingPathComponent("AIPhotoEdit.lrplugin")
        let files = (try? fm.contentsOfDirectory(atPath: bundled.path)) ?? []
        let same = files.allSatisfy { f in
            fm.contentsEqual(atPath: bundled.appendingPathComponent(f).path, andPath: dest.appendingPathComponent(f).path)
        }
        if same && !files.isEmpty { return nil }
        do {
            try fm.createDirectory(at: modulesDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.copyItem(at: bundled, to: dest)
            return true
        } catch {
            return false
        }
    }
}

// MARK: - 「发送到」按钮

extension EditorApp {
    /// App 图标 (没装就用系统的通用图标, 显示成灰色)
    var icon: NSImage {
        let img: NSImage
        if let u = url { img = NSWorkspace.shared.icon(forFile: u.path) }
        else { img = NSWorkspace.shared.icon(for: .application) }
        img.size = NSSize(width: 18, height: 18)
        return img
    }

    var menuTitle: LocalizedStringKey {
        switch self {
        case .lightroom: return installed ? "Lightroom Classic（可调参数）" : "Lightroom Classic（未安装）"
        case .photoshop: return installed ? "Photoshop（Camera Raw，可调参数）" : "Photoshop（未安装）"
        case .luminar: return installed ? "Luminar Neo（调好色的 16 位 TIFF）" : "Luminar Neo（未安装）"
        case .toolula: return installed ? "Toolula Image（可调参数）" : "Toolula Image（未安装）"
        }
    }

    var shortName: String {
        switch self {
        case .lightroom: return "Lightroom"
        case .photoshop: return "Photoshop"
        case .luminar: return "Luminar Neo"
        case .toolula: return "Toolula Image"
        }
    }

    var downloadURL: URL {
        switch self {
        case .lightroom: return URL(string: "https://www.adobe.com/products/photoshop-lightroom-classic.html")!
        case .photoshop: return URL(string: "https://www.adobe.com/products/photoshop.html")!
        case .luminar: return URL(string: "https://skylum.com/luminar")!
        case .toolula: return URL(string: "https://toolula.com/apps")!
        }
    }
}

extension Store {
    func send(to app: EditorApp) {
        switch app {
        case .lightroom: sendToLightroom()
        case .photoshop: sendToPhotoshop()
        case .luminar: sendToLuminar()
        case .toolula: sendToToolula()
        }
    }
}
