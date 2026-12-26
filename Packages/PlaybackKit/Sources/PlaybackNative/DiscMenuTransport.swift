import AetherEngine
import CoreGraphics
import Foundation
import Synchronization

/// 盘内视频是连续的 M2TS 流。按解码器需求读取，避免菜单还没显示就预读到下一段。
final class MenuStream: IOReader, @unchecked Sendable {
    let serial: UInt32
    let uhdHEVC: Bool
    let discImageProbeEnabled = false
    private let request: @Sendable () -> Void
    private let lock = NSCondition()
    private var data = Data()
    private var ended = false
    private var suspended = false
    private let readTimeout: TimeInterval
    private var requested = true  // 切换播放列表时首包与通知一起送达

    init(serial: UInt32, uhdHEVC: Bool = false, readTimeout: TimeInterval = 25, request: @Sendable @escaping () -> Void) {
        self.serial = serial
        self.uhdHEVC = uhdHEVC
        self.readTimeout = readTimeout
        self.request = request
    }

    func setSuspended(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        suspended = value
        lock.broadcast()
    }

    func supply(_ bytes: Data) {
        lock.lock(); defer { lock.unlock() }
        guard !ended else { return }
        // 读空后换成新的一包。接着往旧缓冲追加会一直带着已读部分，长花絮能占用数 GB。
        if data.isEmpty { data = bytes } else { data.append(bytes) }
        requested = false
        lock.signal()
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return -1 }
        lock.lock(); defer { lock.unlock() }
        while data.isEmpty && !ended {
            // 返回正片时菜单进程会暂停，用户看电影的时间不能算作读盘超时。
            if suspended { lock.wait(); continue }
            if !requested {
                requested = true
                request()
            }
            if !lock.wait(until: Date().addingTimeInterval(readTimeout)), !suspended && data.isEmpty && !ended { return -1 }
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
    case image(background: Bool, frame: CGImage?)

    /// 在读盘线程准备好图层，主线程只替换当前画面。
    static func image(width: Int, height: Int, background: Bool, bytes: Data) -> DiscMessage {
        // Java 菜单在片头前后都可能送来全透明帧，空画布不能当作可操作的菜单。
        let visible = bytes.withUnsafeBytes { (pixels: UnsafeRawBufferPointer) in
            for i in stride(from: 3, to: pixels.count, by: 4) where pixels[i] != 0 { return true }
            return false
        }
        guard width > 0, height > 0, visible, let provider = CGDataProvider(data: bytes as CFData) else {
            return .image(background: background, frame: nil)
        }
        let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                                | CGBitmapInfo.byteOrder32Little.rawValue),
                            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        return .image(background: background, frame: image)
    }

    /// `title` 是播放器的标题编号：-1 表示这段不是标题，nil 表示菜单进程没有提供。
    case playlist(MenuStream, duration: Double, start: Double, title: Int?)
    case end(still: Bool, seconds: Int)
    case tracks(audio: Int, subtitle: Int?)
    /// 菜单内的单项变动。nil 表示未改，字幕 0 表示关闭。
    case selection(audio: Int?, subtitle: Int?)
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
    private let region: DiscRegion
    private let receive: @MainActor @Sendable (DiscMessage) -> Void

    init(contents: URL, region: DiscRegion = .automatic, receive: @escaping @MainActor @Sendable (DiscMessage) -> Void) {
        self.contents = contents
        self.region = region
        self.receive = receive
    }

    /// `shared` 是正片已经打开的数据源，沿用它的直链和块缓存。调用方已为这里增加一次引用。
    func start(url: URL, headers: [String: String], shared: RemoteDiscSource? = nil) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let disc: DiscSectors
            do { disc = try DiscSectors(url: url, headers: headers, shared: shared) }
            catch {
                publish(.failure("无法读取原盘文件，已返回正片"))
                return
            }
            defer { disc.close() }
            do { try run(disc: disc) }
            catch { publish(.failure("无法打开原盘菜单，已返回正片")) }
        }
    }

    private func publish(_ message: DiscMessage) {
        if case .image(let bg, _) = message {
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

    // 优先用随应用附带的精简 Java。开发构建没有附带时，再找系统位置安装的 Java 17。
    private static func javaHome(contents: URL) -> String {
        #if arch(arm64)
        let bundled = contents.appendingPathComponent("Resources/DiscMenu/jre-arm64")
        #else
        let bundled = contents.appendingPathComponent("Resources/DiscMenu/jre-x86_64")
        #endif
        if FileManager.default.fileExists(atPath: bundled.appendingPathComponent("lib/server/libjvm.dylib").path) {
            return bundled.resolvingSymlinksInPath().path
        }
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

    static func failureText(_ reason: UInt32) -> String {
        switch reason {
        case 1: "此原盘的菜单需要 Java，当前无法启动，已返回正片"
        case 2: "原盘仍有加密，无法打开菜单，已返回正片"
        case 3: "读取原盘数据失败，已返回正片"
        case 4: "原盘的 Java 菜单运行出错，已返回正片"
        case 5: "原盘菜单运行出错，已返回正片"
        default: "此原盘没有可用菜单，已返回正片"
        }
    }

    func send(_ code: UInt32, _ x: UInt32 = 0, _ y: UInt32 = 0) {
        commandQueue.async { [self] in
            guard !cancelled.withLock({ $0 }) else { return }
            let data = [code,x,y].withUnsafeBytes { Data($0) }
            try? commands.fileHandleForWriting.write(contentsOf: data)
        }
    }

    // 只暂停本次打开的菜单子进程，避免后台继续读盘或执行盘内定时跳转。
    @MainActor private(set) var suspended = false

    @MainActor func suspend() -> Bool {
        guard !suspended, process.isRunning, process.suspend() else { return false }
        suspended = true
        activeStream.withLock { $0 }?.setSuspended(true)
        return true
    }

    @MainActor func resume() -> Bool {
        guard suspended, process.isRunning, process.resume() else { return false }
        suspended = false
        activeStream.withLock { $0 }?.setSuspended(false)
        return true
    }

    @MainActor func stop() {
        cancelled.withLock { $0 = true }
        if suspended { _ = resume() }
        activeStream.withLock { $0 }?.close()
        activeReader.withLock { $0 }?.cancel()
        if process.isRunning { process.terminate() }
    }

    private func run(disc: DiscSectors) throws {
        let input = Pipe(), output = Pipe()
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: tmp) }
        if let manifest = disc.manifest {
            try manifest.write(to: tmp.appendingPathComponent("files"), atomically: false, encoding: .utf8)
        }
        process.executableURL = contents.appendingPathComponent("Helpers/PixonDisc")
        let jars = contents.appendingPathComponent("Resources/DiscMenu").resolvingSymlinksInPath().path
        let home = tmp.resolvingSymlinksInPath().path
        process.environment = ["LIBBLURAY_CP": jars + "/", "TMPDIR": home, "HOME": home,
                               "JAVA_HOME": Self.javaHome(contents: contents), "DISC_REGION": region.code]
        process.currentDirectoryURL = tmp
        process.standardInput = input
        process.standardOutput = output
        process.standardError = commands.fileHandleForReading
        for pipe in [input, commands] {
            _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        }
        guard !cancelled.withLock({ $0 }) else { return }
        try process.run()
        // 等网络时照常接收按钮画面和菜单事件。进程同一时刻只等一次扇区，串行队列即可保证次序。
        let reads = DispatchQueue(label: "app.elenglish.disc-read", qos: .userInitiated)
        nonisolated(unsafe) let sectors = disc
        defer {
            activeStream.withLock { $0 }?.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            disc.remote?.cancel()
            reads.sync {}
        }
        try commands.fileHandleForReading.close()
        guard !cancelled.withLock({ $0 }) else { return }
        activeReader.withLock { $0 = disc.remote }
        let pipe = output.fileHandleForReading
        var stream: MenuStream?
        var title: Int?
        var uhdHEVC = false
        var canvases: [UInt32: Data] = [:]
        while !cancelled.withLock({ $0 }) {
            let header = try pipe.readPacket(20)
            let fields = header.withUnsafeBytes { raw in
                (0..<5).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self) }
            }
            let a = fields[1], b = fields[2], c = fields[3], length = Int(fields[4])
            switch fields[0] {
            case 1:
                guard b > 0, b <= 512 else { throw DiscRangeError.unavailable }
                reads.async { [process] in
                    do {
                        let bytes = try sectors.read(sector: Int64(a), count: Int(b))
                        var count = UInt32(bytes.count / 2048)
                        try input.fileHandleForWriting.write(contentsOf: withUnsafeBytes(of: &count) { Data($0) })
                        try input.fileHandleForWriting.write(contentsOf: bytes.prefix(Int(count) * 2048))
                    } catch {
                        // 进程退出后，主循环会按读盘失败返回正片。
                        if process.isRunning { process.terminate() }
                    }
                }
            case 2:
                guard a <= 4096, b <= 2160 else { throw DiscRangeError.unavailable }
                let bytes = try Self.apply(try pipe.readPacket(min(length, 16 + 4096 * 2160 * 4)),
                                           to: canvases[c], width: Int(a), height: Int(b))
                canvases[c] = bytes
                publish(.image(width: Int(a), height: Int(b), background: c == 1, bytes: bytes))
            case 3:
                reads.async { sectors.remote?.beginMenuVideo() }
                stream?.close()
                let next = MenuStream(serial: a, uhdHEVC: uhdHEVC) { [weak self, weak reader = disc.remote] in
                    guard let reader else { self?.send(1, a); return }
                    reader.scheduleMenuRead(size: DiscRangeReader.menuPacketSize) { [weak self] in self?.send(1, a) }
                }
                stream = next
                activeStream.withLock { $0 = next }
                publish(.playlist(next, duration: Double(b)/1000, start: Double(c)/1000, title: title))
                title = nil
                uhdHEVC = false
            case 4:
                guard length > 0, length <= 61440, stream?.serial == a else { throw DiscRangeError.unavailable }
                stream?.supply(try pipe.readPacket(length))
            case 5:
                stream?.close()
                publish(.end(still: b != 0, seconds: Int(c)))
            case 6:
                publish(.failure(Self.failureText(a)))
                return
            case 7: publish(.tracks(audio: Int(a), subtitle: c == 0 ? nil : Int(b)))
            case 8: publish(.menu(a != 0))
            case 9:
                guard length > 0, length <= 512 * 1024, b <= 255 else { throw DiscRangeError.unavailable }
                stream?.close()
                publish(.dvdStill(serial: a, seconds: Int(b), bytes: try pipe.readPacket(length)))
            case 10:
                title = Int(Int32(bitPattern: a))
                uhdHEVC = b == 1
            case 11: publish(.selection(audio: a == 0 ? nil : Int(a), subtitle: c == 0 ? nil : Int(b)))
            default: throw DiscRangeError.unavailable
            }
        }
    }

    /// 菜单进程只发变化的区域，前 16 字节是区域的位置和大小。
    static func apply(_ packet: Data, to canvas: Data?, width: Int, height: Int) throws -> Data {
        guard width > 0, height > 0 else { return Data() }
        guard packet.count >= 16 else { throw DiscRangeError.unavailable }
        let rect = packet.withUnsafeBytes { raw in
            (0..<4).map { Int(raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) }
        }
        let (x, y, w, h) = (rect[0], rect[1], rect[2], rect[3])
        guard x <= width, w <= width - x, y <= height, h <= height - y,
              packet.count == 16 + w * h * 4 else { throw DiscRangeError.unavailable }
        if w == width, h == height { return Data(packet.dropFirst(16)) }
        let size = width * height * 4
        var result = canvas?.count == size ? canvas! : Data(count: size)
        guard w > 0, h > 0 else { return result }
        result.withUnsafeMutableBytes { target in
            packet.withUnsafeBytes { source in
                for row in 0..<h {
                    memcpy(target.baseAddress! + ((y + row) * width + x) * 4,
                           source.baseAddress! + 16 + row * w * 4, w * 4)
                }
            }
        }
        return result
    }
}

private extension FileHandle {
    func readPacket(_ length: Int) throws -> Data {
        // 整屏图层有 8 MB，直接读进一块缓冲，避免每 64 KB 分配和拼接一次。
        var result = Data(count: length)
        try result.withUnsafeMutableBytes { buffer in
            var done = 0
            while done < length {
                let count = Darwin.read(fileDescriptor, buffer.baseAddress! + done, length - done)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw DiscRangeError.unavailable }
                done += count
            }
        }
        return result
    }
}
