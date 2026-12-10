import AppKit
import SwiftUI

// 硬盘上的全部模型: 对话 (LM Studio / 内置引擎 / Ollama)、MTP 预测模块、ComfyUI 图片和视频模型文件、
// 修图组件、~/Toolula/Models 里的其他东西。统一显示大小和位置, 都可以删除 (先卸载, 再移到废纸篓)。

struct DiskModel: Identifiable, Hashable {
    enum Kind: Int, CaseIterable, Hashable {
        case lmstudio, mtp, builtin, ollama, comfy, component, other

        var title: LocalizedStringKey {
            switch self {
            case .lmstudio: return "对话模型（LM Studio / MLX）"
            case .mtp: return "MTP 预测模块"
            case .builtin: return "对话模型（内置引擎）"
            case .ollama: return "对话模型（Ollama）"
            case .comfy: return "图片和视频模型文件（ComfyUI）"
            case .component: return "修图组件"
            case .other: return "其他模型文件"
            }
        }
        var icon: String {
            switch self {
            case .lmstudio: return "bubble.left.and.text.bubble.right"
            case .mtp: return "bolt"
            case .builtin: return "cpu"
            case .ollama: return "shippingbox"
            case .comfy: return "photo.on.rectangle.angled"
            case .component: return "puzzlepiece.extension"
            case .other: return "folder"
            }
        }
    }

    let id: String
    let name: String
    let kind: Kind
    /// 要移到废纸篓的文件或文件夹 (Ollama 的模型由 Ollama 自己删, 这里为空)
    let urls: [URL]
    let bytes: Int64
    /// 显示给用户的位置
    let location: URL
    /// 谁在用 (例如 ComfyUI 文件被哪些图片 / 视频模型用到)
    var usedBy: [String] = []
    var lmKey: String?          // LM Studio 的 modelKey
    var ollamaName: String?
    var builtinName: String?
    var mtpKey: String?
    /// 一项里包含的文件名 (ComfyUI 的图片 / 视频模型一次删掉所有自己的文件)
    var parts: [String] = []

    /// 小文件也显示准确 (234 MB、2.1 GB), 和访达一样用十进制
    static func size(_ bytes: Int64) -> String {
        if bytes >= 10_000_000_000 { return SystemInfo.size(bytes) }
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: bytes)
    }
}

@MainActor
final class ModelInventory: ObservableObject {
    static let shared = ModelInventory()

    @Published var items: [DiskModel] = []
    @Published var scanning = false
    @Published var deleting: String?
    @Published var error: String?

    nonisolated static let ollamaBase = URL(string: "http://127.0.0.1:11434")!
    nonisolated static let ollamaDir = URL(fileURLWithPath: NSHomeDirectory() + "/.ollama/models")
    nonisolated static var ollamaCLI: String? {
        ["/usr/local/bin/ollama", "/opt/homebrew/bin/ollama", "/Applications/Ollama.app/Contents/Resources/ollama"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    var totalBytes: Int64 { items.reduce(0) { $0 + $1.bytes } }

    func scan() {
        guard !scanning else { return }
        scanning = true
        let roots = VideoModels.modelRoots
        Task {
            let ollama = await Self.ollamaModels()
            let found = await Task.detached(priority: .utility) { Self.find(comfyRoots: roots, ollama: ollama) }.value
            items = found
            scanning = false
        }
    }

    // MARK: 扫描

    nonisolated static func find(comfyRoots: [URL], ollama: [DiskModel]) -> [DiskModel] {
        let fm = FileManager.default
        var out: [DiskModel] = []
        var covered = Set<String>()   // 已经算进某个模型的文件夹

        // 1) LM Studio (MLX / GGUF)
        let lmRoot = ModelFiles.lmRoot
        if fm.isExecutableFile(atPath: ModelManager.lms) {
            let (code, text) = Exporter.shell(ModelManager.lms, ["ls", "--json"])
            if code == 0, let i = text.firstIndex(of: "["), let data = String(text[i...]).data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for m in arr {
                    guard let key = m["modelKey"] as? String, let path = m["path"] as? String else { continue }
                    let urls = ModelFiles.resolve(path)
                    guard !urls.isEmpty else { continue }   // LM Studio 自带的 (例如嵌入模型) 不在这里
                    urls.forEach { covered.insert($0.standardizedFileURL.path) }
                    let name = (m["displayName"] as? String) ?? key
                    let main = urls.first { $0.path.hasPrefix(lmRoot.path) } ?? urls[0]
                    out.append(DiskModel(id: "lms:" + key, name: name, kind: .lmstudio, urls: urls,
                                         bytes: urls.reduce(0) { $0 + ModelFiles.folderSize($1) }, location: main, lmKey: key))
                }
            }
        }
        // LM Studio 文件夹里 lms 不认识的模型文件夹 (下载了一半、手动放进去的)
        for pub in (try? fm.contentsOfDirectory(atPath: lmRoot.path)) ?? [] where !pub.hasPrefix(".") {
            let pdir = lmRoot.appendingPathComponent(pub)
            guard isDir(pdir) else { continue }
            for repo in (try? fm.contentsOfDirectory(atPath: pdir.path)) ?? [] where !repo.hasPrefix(".") {
                let u = pdir.appendingPathComponent(repo)
                guard isDir(u), !covered.contains(u.standardizedFileURL.path) else { continue }
                out.append(DiskModel(id: "lmdir:" + u.path, name: repo, kind: .lmstudio, urls: [u],
                                     bytes: ModelFiles.folderSize(u), location: u))
            }
        }

        // 2) MTP 预测模块 (~/Toolula/Engines/mtp/<key>)
        let mtpRoot = EnginePaths.root.appendingPathComponent("mtp")
        for key in (try? fm.contentsOfDirectory(atPath: mtpRoot.path)) ?? [] where !key.hasPrefix(".") {
            let u = mtpRoot.appendingPathComponent(key)
            guard isDir(u) else { continue }
            let pair = MTPPair.all.first { $0.key == key }
            var m = DiskModel(id: "mtp:" + key, name: (pair?.name ?? key) + " MTP", kind: .mtp, urls: [u],
                              bytes: ModelFiles.folderSize(u), location: u, mtpKey: key)
            m.usedBy = [String(localized: "MTP 加速引擎")]
            out.append(m)
        }
        // MTP 加速引擎用的 LM Studio 模型文件
        for p in MTPPair.all {
            guard let t = p.target?.standardizedFileURL.path else { continue }
            for i in out.indices where out[i].urls.contains(where: { $0.standardizedFileURL.path == t }) {
                out[i].usedBy.append(String(localized: "MTP 加速引擎"))
                out[i].mtpKey = p.key
            }
        }

        // 3) 内置引擎 (~/Toolula/Models/Chat)
        for name in BuiltinEngine.modelFolders {
            let u = EnginePaths.models.appendingPathComponent(name)
            out.append(DiskModel(id: "builtin:" + name, name: name, kind: .builtin, urls: [u],
                                 bytes: ModelFiles.folderSize(u), location: u, builtinName: name))
        }

        // 4) Ollama
        out += ollama

        // 5) ComfyUI 的图片 / 视频模型: 只属于一个模型的文件合成一项, 一次删干净;
        //    几个模型共用的文件和不认识的文件单独列出, 删一个模型时不会误删别的模型要用的文件
        var seen = Set<String>()
        var groups: [String: [(URL, Int64)]] = [:]
        var groupOrder: [String] = []
        for root in comfyRoots {
            for sub in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where !sub.hasPrefix(".") {
                let d = root.appendingPathComponent(sub)
                guard isDir(d), let e = fm.enumerator(at: d, includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey],
                                                       options: [.skipsHiddenFiles]) else { continue }
                for case let f as URL in e {
                    let v = try? f.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey])
                    guard v?.isRegularFile == true else { continue }
                    let size = Int64(v?.totalFileAllocatedSize ?? 0)
                    guard size > 1_000_000 else { continue }
                    let real = f.resolvingSymlinksInPath().path
                    guard seen.insert(real).inserted else { continue }
                    let users = comfyUsers(dir: sub, file: f.lastPathComponent)
                    if users.count == 1 {
                        if groups[users[0]] == nil { groupOrder.append(users[0]) }
                        groups[users[0], default: []].append((f, size))
                    } else {
                        var m = DiskModel(id: "comfy:" + real, name: f.lastPathComponent, kind: .comfy, urls: [f], bytes: size, location: f)
                        m.usedBy = users
                        out.append(m)
                    }
                }
            }
        }
        for label in groupOrder {
            let files = groups[label] ?? []
            var m = DiskModel(id: "comfygroup:" + label, name: label, kind: .comfy, urls: files.map(\.0),
                              bytes: files.reduce(0) { $0 + $1.1 }, location: files[0].0.deletingLastPathComponent().deletingLastPathComponent())
            m.usedBy = [label]
            m.parts = files.map { $0.0.lastPathComponent }
            out.append(m)
        }

        // 6) 修图组件
        let comps: [(String, URL)] = [(String(localized: "语义分割模型（DETR）"), SceneSegmenter.dir),
                                      (String(localized: "AI 消除模型（LaMa）"), Inpainter.dir)]
        for (name, u) in comps where fm.fileExists(atPath: u.path) {
            var m = DiskModel(id: "comp:" + u.lastPathComponent, name: name, kind: .component, urls: [u],
                              bytes: ModelFiles.folderSize(u), location: u)
            m.usedBy = [String(localized: "修图")]
            out.append(m)
        }

        // 7) ~/Toolula/Models 里的其他东西
        let known: Set<String> = [EnginePaths.models.lastPathComponent, SceneSegmenter.dir.lastPathComponent, Inpainter.dir.lastPathComponent]
        for name in (try? fm.contentsOfDirectory(atPath: AppPaths.models.path)) ?? [] where !name.hasPrefix(".") && !known.contains(name) {
            let u = AppPaths.models.appendingPathComponent(name)
            let size = isDir(u) ? ModelFiles.folderSize(u) : Int64((try? u.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
            out.append(DiskModel(id: "other:" + name, name: name, kind: .other, urls: [u], bytes: size, location: u))
        }

        return out.sorted { $0.kind.rawValue != $1.kind.rawValue ? $0.kind.rawValue < $1.kind.rawValue : $0.bytes > $1.bytes }
    }

    nonisolated static func isDir(_ u: URL) -> Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: u.path, isDirectory: &d) && d.boolValue
    }

    /// 这个 ComfyUI 文件被哪些图片 / 视频模型用到
    nonisolated static func comfyUsers(dir: String, file: String) -> [String] {
        func uses(_ files: [VideoModelFile]) -> Bool {
            files.contains { f in
                let dirs = f.dir == "diffusion_models" ? ["diffusion_models", "unet"] : f.dir == "text_encoders" ? ["text_encoders", "clip"] : [f.dir]
                return dirs.contains(dir) && f.names.contains(file)
            }
        }
        let video = VideoModelSpec.all.filter { uses($0.files) }.map { String(localized: "视频：\($0.name)") }
        let image = ImageModelSpec.all.filter { uses($0.files) }.map { String(localized: "图片：\($0.name)") }
        return image + video
    }

    /// Ollama: 优先问正在运行的 Ollama; 没在运行就读它的清单文件
    static func ollamaModels() async -> [DiskModel] {
        var req = URLRequest(url: ollamaBase.appendingPathComponent("api/tags"))
        req.timeoutInterval = 2
        if let (d, _) = try? await URLSession.shared.data(for: req),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let list = j["models"] as? [[String: Any]] {
            return list.compactMap { m in
                guard let name = m["name"] as? String else { return nil }
                return DiskModel(id: "ollama:" + name, name: name, kind: .ollama, urls: [], bytes: (m["size"] as? NSNumber)?.int64Value ?? 0,
                                 location: ollamaDir, ollamaName: name)
            }
        }
        return await Task.detached { offlineOllama() }.value
    }

    nonisolated static func offlineOllama() -> [DiskModel] {
        let root = ollamaDir.appendingPathComponent("manifests")
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        var out: [DiskModel] = []
        for case let f as URL in e {
            guard (try? f.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let d = try? Data(contentsOf: f), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            let layers = (j["layers"] as? [[String: Any]] ?? []) + [j["config"] as? [String: Any] ?? [:]]
            let size = layers.reduce(Int64(0)) { $0 + ((($1["size"] as? NSNumber)?.int64Value) ?? 0) }
            // manifests/<仓库>/<命名空间>/<模型>/<标签>
            let parts = f.path.dropFirst(root.path.count + 1).split(separator: "/").map(String.init)
            guard parts.count >= 4 else { continue }
            let ns = parts[1], model = parts[2], tag = parts[3]
            let name = (ns == "library" ? model : "\(ns)/\(model)") + ":" + tag
            out.append(DiskModel(id: "ollama:" + name, name: name, kind: .ollama, urls: [], bytes: size, location: ollamaDir, ollamaName: name))
        }
        return out
    }

    // MARK: 状态

    /// 是否在内存里
    func loaded(_ m: DiskModel) -> Bool {
        let mm = ModelManager.shared
        switch m.kind {
        case .lmstudio:
            if let k = m.lmKey, mm.models.contains(where: { $0.id == k && $0.loaded }) { return true }
            if let t = MLXEngine.shared.loadedTarget, m.urls.contains(where: { $0.path == t }) { return true }
            return false
        case .mtp: return MLXEngine.shared.online
        case .builtin: return mm.models.contains { $0.id == m.id && $0.loaded }
        default: return false
        }
    }

    /// 正在被 App 用 (对话默认、修图、快速模型、MTP 引擎、当前选中的图片 / 视频模型)
    func inUse(_ m: DiskModel) -> Bool {
        let mm = ModelManager.shared
        var ids: [String] = []
        if let k = m.lmKey { ids.append(k) }
        if m.kind == .builtin { ids.append(m.id) }
        if let k = m.mtpKey { ids.append("mlx:" + k) }
        if ids.contains(where: { [mm.chatModel, mm.photoModel, mm.fastModel].contains($0) }) { return true }
        if m.kind == .comfy {
            return m.usedBy.contains(String(localized: "视频：\(VideoModels.shared.selected.name)"))
                || m.usedBy.contains(String(localized: "图片：\(ImageModels.shared.selected.name)"))
        }
        return false
    }

    /// 删除前要提醒的: 正在用 / App 需要它
    func warnings(_ m: DiskModel) -> [String] {
        let mm = ModelManager.shared
        var w: [String] = []
        var ids: [String] = []
        switch m.kind {
        case .lmstudio: if let k = m.lmKey { ids.append(k) }
        case .builtin: ids.append(m.id)
        case .ollama: break
        default: break
        }
        if let k = m.mtpKey { ids.append("mlx:" + k) }
        if ids.contains(mm.chatModel) { w.append(String(localized: "这是当前的对话默认模型，删除后对话会自动换成别的模型（没有其他本地模型时只能用云端）。")) }
        if ids.contains(mm.photoModel) { w.append(String(localized: "这是当前的修图模型，删除后修图会换成别的能看图的模型。")) }
        if !mm.fastModel.isEmpty, ids.contains(mm.fastModel) { w.append(String(localized: "这是「快慢模型自动分流」里的快速模型。")) }
        if m.kind == .mtp || (m.kind == .lmstudio && m.mtpKey != nil) {
            w.append(String(localized: "MTP 加速引擎会停止并且不能再用；需要时要重新下载。"))
        }
        if m.kind == .lmstudio, ids.isEmpty == false, mm.localChatModels.filter({ !$0.isMLX }).count <= 1 {
            w.append(String(localized: "这是这台电脑上唯一的本地对话模型。"))
        }
        if m.kind == .comfy {
            let vsel = VideoModels.shared.selected.name, isel = ImageModels.shared.selected.name
            if m.usedBy.contains(String(localized: "视频：\(vsel)")) { w.append(String(localized: "当前选中的视频模型「\(vsel)」需要这个文件，删除后要重新下载才能生成视频。")) }
            if m.usedBy.contains(String(localized: "图片：\(isel)")) { w.append(String(localized: "当前选中的图片模型「\(isel)」需要这个文件，删除后要重新下载才能生成图片。")) }
        }
        if m.kind == .comfy && m.usedBy.count > 1 {
            w.append(String(localized: "这个文件由 \(m.usedBy.joined(separator: "、")) 共用，删除后这些模型都要重新下载它。"))
        }
        if m.kind == .component { w.append(String(localized: "修图里用到它的功能会用不了，需要时可以重新下载。")) }
        if loaded(m) { w.append(String(localized: "这个模型正在内存里，会先卸载。")) }
        return w
    }

    // MARK: 删除

    func delete(_ m: DiskModel) {
        guard deleting == nil else { return }
        deleting = m.id
        error = nil
        Task {
            do {
                try await unloadAndRemove(m)
            } catch {
                self.error = error.localizedDescription
            }
            deleting = nil
            ModelManager.shared.refresh()
            ModelFiles.shared.scan()
            VideoModels.shared.scan()
            ImageModels.shared.scan()
            scan()
        }
    }

    private func unloadAndRemove(_ m: DiskModel) async throws {
        switch m.kind {
        case .builtin:
            if let n = m.builtinName { await BuiltinEngine.shared.delete(n); return }
        case .ollama:
            if let n = m.ollamaName { try await Self.ollamaRemove(n); return }
        case .lmstudio:
            if m.mtpKey != nil { MLXEngine.shared.stop() }
            if let k = m.lmKey {
                await Task.detached {
                    if FileManager.default.isExecutableFile(atPath: ModelManager.lms) { _ = Exporter.shell(ModelManager.lms, ["unload", k]) }
                }.value
            }
        case .mtp:
            MLXEngine.shared.stop()
        case .comfy:
            await ComfyEngine.shared.free()
        case .component:
            SceneSegmenter.shared.unload()
            Inpainter.shared.unload()
        case .other:
            break
        }
        let urls = m.urls
        try await Task.detached {
            for u in urls where FileManager.default.fileExists(atPath: u.path) {
                try FileManager.default.trashItem(at: u, resultingItemURL: nil)
            }
        }.value
    }

    /// Ollama 自己的删除方式: 先从内存卸载, 再 DELETE /api/delete (没在运行就用 ollama rm)
    static func ollamaRemove(_ name: String) async throws {
        func post(_ path: String, _ method: String, _ body: [String: Any]) async -> Int? {
            var req = URLRequest(url: ollamaBase.appendingPathComponent(path))
            req.httpMethod = method
            req.timeoutInterval = 10
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            return ((try? await URLSession.shared.data(for: req))?.1 as? HTTPURLResponse)?.statusCode
        }
        _ = await post("api/generate", "POST", ["model": name, "keep_alive": 0])
        if await post("api/delete", "DELETE", ["model": name]) == 200 { return }
        guard let cli = ollamaCLI else { throw EngineError(String(localized: "Ollama 没有运行，请先打开 Ollama 再删除。")) }
        let (code, text) = await Task.detached { Exporter.shell(cli, ["rm", name]) }.value
        if code != 0 { throw EngineError(String(localized: "ollama rm 失败：\(text.trimmingCharacters(in: .whitespacesAndNewlines))")) }
    }
}

// MARK: - 界面: 模型页「全部模型」

struct AllModelsPage: View {
    @ObservedObject var inv = ModelInventory.shared
    @ObservedObject var models = ModelManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("这台 Mac 上的全部模型").font(.title3.bold())
                    Text("共 \(inv.items.count) 个，占用 \(DiskModel.size(inv.totalBytes))").foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                if inv.scanning { ProgressView().controlSize(.small) }
                Button { inv.scan() } label: { Label("重新扫描", systemImage: "arrow.clockwise") }.disabled(inv.scanning)
            }
            if let e = inv.error {
                Label(e, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
            }
            if inv.items.isEmpty && !inv.scanning {
                Text("硬盘上没有找到模型。").foregroundStyle(.secondary)
            }
            ForEach(DiskModel.Kind.allCases, id: \.self) { kind in
                let list = inv.items.filter { $0.kind == kind }
                if !list.isEmpty {
                    ModelCard(title: kind.title, icon: kind.icon) {
                        HStack {
                            Text("\(list.count) 个 · \(DiskModel.size(list.reduce(0) { $0 + $1.bytes }))")
                                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                            Spacer()
                        }
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, m in
                            if i > 0 { Divider() }
                            DiskModelRow(model: m)
                        }
                    }
                }
            }
            Text("删除会先把模型从内存卸载（或停掉用它的引擎），再把文件移到废纸篓；清空废纸篓后才真正释放硬盘空间。Ollama 的模型由 Ollama 自己删除，不经过废纸篓。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 1100)
        .frame(maxWidth: .infinity)
        .onAppear { inv.scan() }
    }
}

struct DiskModelRow: View {
    @ObservedObject var inv = ModelInventory.shared
    @ObservedObject var models = ModelManager.shared
    @State private var confirm = false
    let model: DiskModel

    var body: some View {
        let warnings = inv.warnings(model)
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(model.name).bold().lineLimit(1).truncationMode(.middle)
                    pill("占用 \(DiskModel.size(model.bytes))", .gray)
                    if inv.loaded(model) { pill("已加载到内存", .green) }
                    if inv.inUse(model) { pill("正在使用", .orange) }
                }
                Text(verbatim: (model.location.path as NSString).abbreviatingWithTildeInPath)
                    .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
                if !model.parts.isEmpty {
                    Text("包含 \(model.parts.count) 个文件：\(model.parts.joined(separator: "、"))")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if !model.usedBy.isEmpty {
                    Text("用于：\(model.usedBy.joined(separator: "、"))").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            HStack(spacing: 6) {
                Button { NSWorkspace.shared.activateFileViewerSelecting(model.urls.isEmpty ? [model.location] : model.urls) } label: { Image(systemName: "folder") }
                    .help(Text("在访达中显示"))
                Button(role: .destructive) { confirm = true } label: {
                    if inv.deleting == model.id { HStack(spacing: 4) { ProgressView().controlSize(.mini); Text("删除中…") } }
                    else { Label("删除", systemImage: "trash") }
                }
                .disabled(inv.deleting != nil)
            }
            .controlSize(.small)
        }
        .padding(.vertical, 3)
        .confirmationDialog(Text("删除「\(model.name)」？"), isPresented: $confirm) {
            Button((model.kind == .ollama ? "用 Ollama 删除" : "移到废纸篓").locKey, role: .destructive) { inv.delete(model) }
        } message: {
            Text(message(warnings))
        }
    }

    func message(_ warnings: [String]) -> String {
        var p: [String] = []
        if !warnings.isEmpty { p.append(warnings.map { "⚠︎ " + $0 }.joined(separator: "\n")) }
        if model.kind == .ollama {
            p.append(String(localized: "会用 Ollama 删除这个模型，释放约 \(DiskModel.size(model.bytes))（和其他 Ollama 模型共用的部分不会删）。不经过废纸篓，删除后不能找回，需要时可以重新下载。"))
        } else {
            p.append(String(localized: "会把 \(DiskModel.size(model.bytes)) 的文件移到废纸篓。清空废纸篓后才真正释放硬盘空间；需要时可以重新下载。"))
        }
        return p.joined(separator: "\n\n")
    }
}
