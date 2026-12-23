import AetherEngine
import Foundation

/// 蓝光碟的发行区域。盘内菜单会比对播放器区域，不一致时可能拒绝播放。
public enum DiscRegion: String, CaseIterable, Sendable {
    case automatic, a = "A", b = "B", c = "C"

    public static let defaultsKey = "disc.region"

    public static var current: DiscRegion {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(DiscRegion.init) ?? .automatic
    }

    var code: String { self == .automatic ? Self.code(for: Locale.current.region?.identifier) : rawValue }

    /// A：美洲、日韩、港台和东南亚。C：中国大陆、俄罗斯、中亚和南亚。其余是 B。
    static func code(for region: String?) -> String {
        guard let region else { return "A" }
        if ["CN", "RU", "IN", "PK", "BD", "NP", "LK", "MN", "KZ", "UZ", "TM", "KG", "TJ", "AF",
            "BY", "UA", "MD", "AM", "AZ", "GE"].contains(region) { return "C" }
        if ["AL", "AD", "AT", "BE", "BA", "BG", "HR", "CY", "CZ", "DK", "EE", "FI", "FR", "DE", "GR", "HU", "IS",
            "IE", "IT", "LV", "LI", "LT", "LU", "MK", "MT", "MC", "ME", "NL", "NO", "PL", "PT", "RO", "SM", "RS",
            "SK", "SI", "ES", "SE", "CH", "GB", "VA", "TR", "AU", "NZ", "AE", "BH", "EG", "IL", "IQ", "IR", "JO",
            "KW", "LB", "OM", "QA", "SA", "SY", "YE", "ZA", "NG", "KE", "MA", "DZ", "TN", "LY", "GH", "ET"]
            .contains(region) { return "B" }
        return "A"
    }
}

/// 本地的 BDMV 文件夹。正片由引擎按文件读取，菜单进程按虚拟扇区读取，两边共用这份清单。
public final class LocalDiscFolder: DiscDirectoryReader, @unchecked Sendable {
    let root: URL
    public let discFiles: [(path: String, size: Int64)]
    public var preferredPlaylist: String? { nil }

    /// 选中光盘根目录或其中的 BDMV 都可以。不是蓝光文件夹时返回 nil。
    public static func root(of url: URL) -> URL? {
        guard url.isFileURL else { return nil }
        let candidates = url.lastPathComponent.uppercased() == "BDMV" ? [url.deletingLastPathComponent()] : [url]
        return candidates.first {
            var isDirectory: ObjCBool = false
            let playlist = $0.appendingPathComponent("BDMV/PLAYLIST").path
            return FileManager.default.fileExists(atPath: playlist, isDirectory: &isDirectory) && isDirectory.boolValue
        }
    }

    init?(_ url: URL) {
        guard let root = Self.root(of: url)?.resolvingSymlinksInPath() else { return nil }
        self.root = root
        var files: [(path: String, size: Int64)] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        for name in ["BDMV", "CERTIFICATE"] {
            let base = root.appendingPathComponent(name)
            guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: keys) else { continue }
            for case let file as URL in walker {
                guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                      let size = values.fileSize else { continue }
                let depth = walker.level
                let path = ([name] + file.pathComponents.suffix(depth)).joined(separator: "/")
                guard !path.contains("\n") else { continue }
                files.append((path, Int64(size)))
            }
        }
        guard !files.isEmpty else { return nil }
        discFiles = files.sorted { $0.path < $1.path }
    }

    public func openDiscFile(_ path: String) -> IOReader? {
        guard let file = discFiles.first(where: { $0.path.caseInsensitiveCompare(path) == .orderedSame }),
              let handle = try? FileHandle(forReadingFrom: root.appendingPathComponent(file.path)) else { return nil }
        return DiscFileReader(handle: handle, size: file.size)
    }

    // 文件夹本身没有字节，引擎只会调用 openDiscFile。
    public func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 { -1 }
    public func seek(offset: Int64, whence: Int32) -> Int64 { -1 }
    public func close() {}
    public func makeIndependentReader() -> IOReader? { self }
}

private final class DiscFileReader: IOReader, @unchecked Sendable {
    let discImageProbeEnabled = false
    private let handle: FileHandle
    private let size: Int64
    private let lock = NSLock()
    private var position: Int64 = 0

    init(handle: FileHandle, size: Int64) {
        self.handle = handle
        self.size = size
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return -1 }
        lock.lock(); defer { lock.unlock() }
        let count = pread(handle.fileDescriptor, buffer, Int(size), position)
        if count > 0 { position += Int64(count) }
        return Int32(count)
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        let target: Int64
        switch whence {
        case 65536: return size
        case SEEK_SET: target = offset
        case SEEK_CUR: target = position &+ offset
        case SEEK_END: target = size &+ offset
        default: return -1
        }
        guard target >= 0 else { return -1 }
        position = target
        return target
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        try? handle.close()
    }
}

/// 菜单进程读取的扇区，来自本地 ISO、远程 ISO 或文件夹。
final class DiscSectors {
    private enum Storage {
        case file(FileHandle)
        case remote(DiscRangeReader)
        case folder(LocalDiscFolder, starts: [Int64])
    }

    private let storage: Storage
    private var opened: (index: Int, handle: FileHandle)?

    init(url: URL, headers: [String: String], shared: RemoteDiscSource?) throws {
        if let shared {
            storage = .remote(DiscRangeReader(source: shared))
        } else if !url.isFileURL {
            storage = .remote(DiscRangeReader(source: try RemoteDiscSource(url: url, headers: headers)))
        } else if let folder = LocalDiscFolder(url) {
            var next: Int64 = 0
            storage = .folder(folder, starts: folder.discFiles.map { file in
                defer { next += (file.size + 2047) / 2048 }
                return next
            })
        } else {
            storage = .file(try FileHandle(forReadingFrom: url))
        }
    }

    var remote: DiscRangeReader? {
        if case .remote(let reader) = storage { reader } else { nil }
    }

    /// 每行是起始扇区、字节数和路径。镜像不需要清单。
    var manifest: String? {
        guard case .folder(let folder, let starts) = storage else { return nil }
        return zip(starts, folder.discFiles).map { "\($0) \($1.size) \($1.path)\n" }.joined()
    }

    func read(sector: Int64, count: Int) throws -> Data {
        switch storage {
        case .file(let handle):
            try handle.seek(toOffset: UInt64(sector) * 2048)
            return try handle.read(upToCount: count * 2048) ?? Data()
        case .remote(let reader):
            guard reader.seek(offset: sector * 2048, whence: SEEK_SET) >= 0 else { return Data() }
            var bytes = Data(count: count * 2048)
            let got = bytes.withUnsafeMutableBytes { raw in
                var total = 0
                while total < count * 2048 {
                    let n = reader.read(raw.bindMemory(to: UInt8.self).baseAddress! + total, size: Int32(count * 2048 - total))
                    if n <= 0 { break }
                    total += Int(n)
                }
                return total
            }
            bytes.count = got
            return bytes
        case .folder(let folder, let starts):
            // 找到最后一个起点不超过该扇区的文件。空文件和后一个文件起点相同，会自然被跳过。
            var low = 0, high = starts.count
            while low < high {
                let middle = (low + high) / 2
                if starts[middle] <= sector { low = middle + 1 } else { high = middle }
            }
            guard low > 0 else { return Data() }
            let index = low - 1, file = folder.discFiles[index]
            let sectors = min(Int64(count), (file.size + 2047) / 2048 - (sector - starts[index]))
            guard sectors > 0 else { return Data() }
            if opened?.index != index {
                try? opened?.handle.close()
                opened = nil
                opened = (index, try FileHandle(forReadingFrom: folder.root.appendingPathComponent(file.path)))
            }
            guard let handle = opened?.handle else { return Data() }
            try handle.seek(toOffset: UInt64(sector - starts[index]) * 2048)
            var bytes = try handle.read(upToCount: Int(sectors) * 2048) ?? Data()
            // 文件末尾不足一个扇区时补零，菜单进程按清单里的字节数截断。
            bytes.append(Data(count: (2048 - bytes.count % 2048) % 2048))
            return bytes
        }
    }

    func close() {
        switch storage {
        case .file(let handle): try? handle.close()
        case .remote(let reader): reader.close()
        case .folder: try? opened?.handle.close()
        }
    }
}
