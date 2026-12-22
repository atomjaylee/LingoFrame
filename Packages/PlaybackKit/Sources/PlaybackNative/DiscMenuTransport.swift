import AetherEngine
import Foundation
import Synchronization

/// 盘内视频是连续的 M2TS 流。按解码器需求读取，避免菜单还没显示就预读到下一段。
final class MenuStream: IOReader, @unchecked Sendable {
    let serial: UInt32
    let discImageProbeEnabled = false
    private let request: @Sendable () -> Void
    private let lock = NSCondition()
    private var data = Data()
    private var ended = false
    private var requested = true  // 切换播放列表时首包与通知一起送达

    init(serial: UInt32, request: @Sendable @escaping () -> Void) {
        self.serial = serial
        self.request = request
    }

    func supply(_ bytes: Data) {
        lock.lock(); defer { lock.unlock() }
        guard !ended else { return }
        data.append(bytes)
        requested = false
        lock.signal()
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return -1 }
        lock.lock(); defer { lock.unlock() }
        while data.isEmpty && !ended {
            if !requested {
                requested = true
                request()
            }
            if !lock.wait(until: Date().addingTimeInterval(25)) { return -1 }
        }
        let count = min(data.count, Int(size))
        if count > 0 {
            data.copyBytes(to: buffer, count: count)
            data.removeFirst(count)
        }
        return Int32(count)
    }

    func seek(offset: Int64, whence: Int32) -> Int64 { -1 }
    func cancel() { close() }
    func close() {
        lock.lock(); defer { lock.unlock() }
        ended = true
        lock.broadcast()
    }
}

/// DVD 静止菜单由一段短 MPEG 数据组成，解码器需要能回到开头读取首帧。
final class DVDMenuFrameReader: IOReader {
    let discImageProbeEnabled = false
    private let bytes: Data
    private let cursor = Mutex(0)

    init(_ bytes: Data) { self.bytes = bytes }

    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return -1 }
        return cursor.withLock { position in
            let count = min(bytes.count - position, Int(size))
            guard count > 0 else { return 0 }
            let start = bytes.startIndex + position
            bytes.copyBytes(to: UnsafeMutableBufferPointer(start: buffer, count: count), from: start..<(start + count))
            position += count
            return Int32(count)
        }
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        cursor.withLock { position in
            let base: Int
            switch whence {
            case 65536: return Int64(bytes.count)
            case SEEK_SET: base = 0
            case SEEK_CUR: base = position
            case SEEK_END: base = bytes.count
            default: return -1
            }
            guard offset >= -base, offset <= bytes.count - base else { return -1 }
            position = base + Int(offset)
            return Int64(position)
        }
    }

    func close() {}
}

enum DiscMessage: Sendable {
    case dvdStill(serial: UInt32, seconds: Int, bytes: Data)
    case image(width: Int, height: Int, background: Bool, bytes: Data)
    case playlist(MenuStream, duration: Double, start: Double)
    case end(still: Bool, seconds: Int)
    case tracks(audio: Int, subtitle: Int?)
    case menu(Bool)
    case failure(String)
}

/// 子进程只看到当前 ISO 的扇区。菜单控制与视频共用一个有序输出流，读取始终在后台进行。
final class DiscMenuTransport: @unchecked Sendable {
    private let process = Process()
    private let commands = Pipe()
    private let cancelled = Mutex(false)
    private let activeReader = Mutex<DiscRangeReader?>(nil)
    private let activeStream = Mutex<MenuStream?>(nil)
    // Java 动画可能比界面刷新快。每层只排队一帧，避免窗口拖动时积压整屏位图。
    private let frames = Mutex<[Bool: DiscMessage]>([:])
    private let commandQueue = DispatchQueue(label: "app.elenglish.disc-input")
    private let contents: URL
    private let receive: @MainActor @Sendable (DiscMessage) -> Void

    init(contents: URL, receive: @escaping @MainActor @Sendable (DiscMessage) -> Void) {
        self.contents = contents
        self.receive = receive
    }

    func start(url: URL, headers: [String: String]) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do { try run(url: url, headers: headers) }
            catch { publish(.failure("无法打开原盘菜单，已返回正片")) }
        }
    }

    private func publish(_ message: DiscMessage) {
        if case .image(_, _, let bg, _) = message {
            let scheduled = frames.withLock { $0.updateValue(message, forKey: bg) != nil }
            if scheduled { return }
            DispatchQueue.main.async { [self] in
                if let latest = frames.withLock({ $0.removeValue(forKey: bg) }), !cancelled.withLock({ $0 }) {
                    receive(latest)
                }
            }
        } else {
            DispatchQueue.main.async { [self] in
                if !cancelled.withLock({ $0 }) { receive(message) }
            }
        }
    }

    // 只使用系统位置安装的 Java 17。没有 Java 时，普通图形菜单仍可正常使用。
    private static func javaHome() -> String {
        let root = URL(fileURLWithPath: "/Library/Java/JavaVirtualMachines")
        let jdks = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for jdk in jdks where jdk.pathExtension == "jdk" {
            let home = jdk.appendingPathComponent("Contents/Home").resolvingSymlinksInPath()
            guard home.path.hasPrefix(root.path + "/"),
                  let info = try? String(contentsOf: home.appendingPathComponent("release"), encoding: .utf8),
                  info.contains("JAVA_VERSION=\"17.") else { continue }
            return home.path
        }
        return "/nonexistent"
    }

    func send(_ code: UInt32, _ x: UInt32 = 0, _ y: UInt32 = 0) {
        commandQueue.async { [self] in
            guard !cancelled.withLock({ $0 }) else { return }
            let data = [code,x,y].withUnsafeBytes { Data($0) }
            try? commands.fileHandleForWriting.write(contentsOf: data)
        }
    }

    func stop() {
        cancelled.withLock { $0 = true }
        activeStream.withLock { $0 }?.close()
        activeReader.withLock { $0 }?.cancel()
        if process.isRunning { process.terminate() }
    }

    private func run(url: URL, headers: [String: String]) throws {
        let input = Pipe(), output = Pipe()
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: tmp) }
        process.executableURL = contents.appendingPathComponent("Helpers/PixonDisc")
        let jars = contents.appendingPathComponent("Resources/DiscMenu").resolvingSymlinksInPath().path
        let home = tmp.resolvingSymlinksInPath().path
        process.environment = ["LIBBLURAY_CP": jars + "/", "TMPDIR": home, "HOME": home,
                               "JAVA_HOME": Self.javaHome()]
        process.currentDirectoryURL = tmp
        process.standardInput = input
        process.standardOutput = output
        process.standardError = commands.fileHandleForReading
        for pipe in [input, commands] {
            _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        }
        guard !cancelled.withLock({ $0 }) else { return }
        try process.run()
        defer {
            activeStream.withLock { $0 }?.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        try commands.fileHandleForReading.close()
        guard !cancelled.withLock({ $0 }) else { return }
        let local = url.isFileURL ? try FileHandle(forReadingFrom: url) : nil
        let remote = url.isFileURL ? nil : DiscRangeReader(source: try RemoteDiscSource(url: url, headers: headers))
        activeReader.withLock { $0 = remote }
        defer { remote?.close(); try? local?.close() }
        let pipe = output.fileHandleForReading
        var stream: MenuStream?
        while !cancelled.withLock({ $0 }) {
            let header = try pipe.readPacket(20)
            let fields = header.withUnsafeBytes { raw in
                (0..<5).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self) }
            }
            let a = fields[1], b = fields[2], c = fields[3], length = Int(fields[4])
            switch fields[0] {
            case 1:
                guard b > 0, b <= 512 else { throw DiscRangeError.unavailable }
                let offset = Int64(a) * 2048, count = Int(b) * 2048
                var bytes = Data()
                if let local {
                    try local.seek(toOffset: UInt64(offset))
                    bytes = try local.read(upToCount: count) ?? Data()
                } else if let remote, remote.seek(offset: offset, whence: SEEK_SET) == offset {
                    bytes = Data(count: count)
                    let got = bytes.withUnsafeMutableBytes { ptr in
                        var total = 0
                        while total < count {
                            let n = remote.read(ptr.bindMemory(to: UInt8.self).baseAddress! + total, size: Int32(count-total))
                            if n <= 0 { break }
                            total += Int(n)
                        }
                        return total
                    }
                    bytes.count = got
                }
                var sectors = UInt32(bytes.count / 2048)
                try input.fileHandleForWriting.write(contentsOf: withUnsafeBytes(of: &sectors) { Data($0) })
                try input.fileHandleForWriting.write(contentsOf: bytes.prefix(Int(sectors)*2048))
            case 2:
                guard a <= 4096, b <= 2160, length == Int(a*b)*4 else { throw DiscRangeError.unavailable }
                publish(.image(width: Int(a), height: Int(b), background: c != 0, bytes: try pipe.readPacket(length)))
            case 3:
                stream?.close()
                let next = MenuStream(serial: a) { [weak self] in self?.send(1, a) }
                stream = next
                activeStream.withLock { $0 = next }
                publish(.playlist(next, duration: Double(b)/1000, start: Double(c)/1000))
            case 4:
                guard length > 0, length <= 61440, stream?.serial == a else { throw DiscRangeError.unavailable }
                stream?.supply(try pipe.readPacket(length))
            case 5:
                stream?.close()
                publish(.end(still: b != 0, seconds: Int(c)))
            case 6:
                publish(.failure(a == 1 ? "此原盘的 Java 菜单不可用，已返回正片" : "此原盘没有可用菜单，已返回正片"))
                return
            case 7: publish(.tracks(audio: Int(a), subtitle: c == 0 ? nil : Int(b)))
            case 8: publish(.menu(a != 0))
            case 9:
                guard length > 0, length <= 512 * 1024, b <= 255 else { throw DiscRangeError.unavailable }
                stream?.close()
                publish(.dvdStill(serial: a, seconds: Int(b), bytes: try pipe.readPacket(length)))
            default: throw DiscRangeError.unavailable
            }
        }
    }
}

private extension FileHandle {
    func readPacket(_ length: Int) throws -> Data {
        var result = Data()
        while result.count < length {
            guard let chunk = try read(upToCount: length - result.count), !chunk.isEmpty else {
                throw DiscRangeError.unavailable
            }
            result.append(chunk)
        }
        return result
    }
}
