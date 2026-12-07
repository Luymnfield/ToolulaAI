import Foundation

/// 本地对话模型在硬盘上的文件: 显示占用空间, 删除 (移到废纸篓)
@MainActor
final class ModelFiles: ObservableObject {
    static let shared = ModelFiles()

    struct Entry { let urls: [URL]; let bytes: Int64 }

    /// LMModel.id -> 文件
    @Published var entries: [String: Entry] = [:]
    @Published var deleting: String?

    nonisolated static let lmRoot = URL(fileURLWithPath: NSHomeDirectory() + "/.lmstudio/models")
    nonisolated static let hubRoot = URL(fileURLWithPath: NSHomeDirectory() + "/.lmstudio/hub/models")

    func scan() {
        Task.detached(priority: .utility) {
            let found = Self.find()
            await MainActor.run { self.entries = found }
        }
    }

    nonisolated static func find() -> [String: Entry] {
        var out: [String: Entry] = [:]
        // 1) LM Studio
        if FileManager.default.isExecutableFile(atPath: ModelManager.lms) {
            let (code, text) = Exporter.shell(ModelManager.lms, ["ls", "--json"])
            if code == 0, let i = text.firstIndex(of: "["), let data = String(text[i...]).data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for m in arr {
                    guard let key = m["modelKey"] as? String, let path = m["path"] as? String else { continue }
                    let urls = resolve(path)
                    if !urls.isEmpty { out[key] = Entry(urls: urls, bytes: urls.reduce(0) { $0 + folderSize($1) }) }
                }
            }
        }
        // 2) 内置引擎
        for name in BuiltinEngine.modelFolders {
            let u = EnginePaths.models.appendingPathComponent(name)
            out["builtin:" + name] = Entry(urls: [u], bytes: folderSize(u))
        }
        return out
    }

    /// lms 给的相对路径 -> 要删的文件夹 (models/<发布者>/<仓库>; 或 hub 清单 + 它指向的文件夹)
    nonisolated static func resolve(_ path: String) -> [URL] {
        let fm = FileManager.default
        let parts = path.split(separator: "/").map(String.init)
        if parts.count >= 2, fm.fileExists(atPath: lmRoot.appendingPathComponent(path).path) {
            return [lmRoot.appendingPathComponent(parts[0]).appendingPathComponent(parts[1])]
        }
        let hub = hubRoot.appendingPathComponent(path)
        guard parts.count == 2, fm.fileExists(atPath: hub.path) else { return [] }
        var urls: [URL] = []
        if let data = try? Data(contentsOf: hub.appendingPathComponent("manifest.json")),
           let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for dep in j["dependencies"] as? [[String: Any]] ?? [] {
                for s in dep["sources"] as? [[String: Any]] ?? [] {
                    guard let user = s["user"] as? String, let repo = s["repo"] as? String else { continue }
                    if let u = existing(lmRoot.appendingPathComponent(user), repo), !urls.contains(u) { urls.append(u) }
                }
            }
        }
        return urls.isEmpty ? [] : urls + [hub]
    }

    /// 大小写不敏感地找子文件夹
    nonisolated static func existing(_ dir: URL, _ name: String) -> URL? {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return items.first { $0.lowercased() == name.lowercased() }.map { dir.appendingPathComponent($0) }
    }

    nonisolated static func folderSize(_ u: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
        var n: Int64 = 0
        for case let f as URL in e {
            n += Int64((try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
        }
        return n
    }

    /// 先从内存卸载, 再把文件移到废纸篓
    func delete(_ m: LMModel) {
        guard let e = entries[m.id] else { return }
        deleting = m.id
        Task {
            if m.isBuiltin {
                await BuiltinEngine.shared.delete(String(m.id.dropFirst(8)))
            } else {
                let id = m.id
                await Task.detached {
                    if FileManager.default.isExecutableFile(atPath: ModelManager.lms) { _ = Exporter.shell(ModelManager.lms, ["unload", id]) }
                    for u in e.urls { try? FileManager.default.trashItem(at: u, resultingItemURL: nil) }
                }.value
            }
            entries[m.id] = nil
            deleting = nil
            ModelManager.shared.refresh()
            scan()
        }
    }
}
