import Darwin
import Foundation

/// 正片、菜单和字幕共享一个匿名临时文件。所有访问由 RemoteDiscSource 的锁串行保护。
final class DiscBlockCache {
    private struct Block {
        var slot: Int
        let length: Int
        var lastUsed: UInt64
    }

    private static let size = RemoteDiscSource.blockSize
    private var file = tmpfile()
    private var blocks: [Int64: Block] = [:]
    private var counter: UInt64 = 0
    private var free: [Int] = []
    private var capacity = 0

    init() {
        if let file { _ = fcntl(fileno(file), F_SETFD, FD_CLOEXEC) }
    }

    deinit { close() }

    func close() {
        if let file { fclose(file) }
        file = nil
        blocks.removeAll()
    }

    var fileSize: Int64 { file.map { lseek(fileno($0), 0, SEEK_END) } ?? 0 }

    func contains(_ start: Int64) -> Bool { blocks[start] != nil }

    func read(at offset: Int64, length: Int) -> Data? {
        let start = RemoteDiscSource.blockStart(of: offset)
        let inner = Int(offset - start)
        guard let file, var block = blocks[start], inner < block.length else { return nil }
        let count = min(length, block.length - inner)
        var data = Data(count: count)
        let bytes = data.withUnsafeMutableBytes {
            pread(fileno(file), $0.baseAddress, count, Int64(block.slot * Self.size + inner))
        }
        guard bytes == count else { close(); return nil }
        counter += 1
        block.lastUsed = counter
        blocks[start] = block
        return data
    }

    /// 一次最多写入一个预读窗口。复用淘汰的数据块位置，不按原盘文件长度分配空间。
    func store(_ data: Data, at start: Int64, limit: Int, keepHead: Int64, keep: Range<Int64>? = nil,
               ahead: Range<Int64>? = nil) {
        guard let file, !data.isEmpty else { return }
        let fd = fileno(file)
        let offsets = stride(from: 0, to: data.count, by: Self.size)
        let added = offsets.count { blocks[start + Int64($0)] == nil }
        let overflow = blocks.count + added - limit
        if overflow > 0 {
            let end = start + Int64(data.count)
            let candidates = blocks.lazy.filter {
                $0.key >= keepHead && !(start..<end).contains($0.key) && keep?.contains($0.key) != true
            }
            func older(_ a: (key: Int64, value: Block), _ b: (key: Int64, value: Block)) -> Bool {
                let aPending = ahead?.contains(a.key) == true
                let bPending = ahead?.contains(b.key) == true
                return aPending == bPending ? a.value.lastUsed < b.value.lastUsed : !aPending
            }
            // 连续预读每次只需腾一个位置，不必在读盘锁内排序整个缓存。
            let oldest = overflow == 1 ? candidates.min(by: older).map { [$0] } ?? []
                                        : Array(candidates.sorted(by: older).prefix(overflow))
            for (key, block) in oldest {
                blocks[key] = nil
                free.append(block.slot)
            }
        }
        if capacity != limit {
            let occupied = Set(blocks.values.map(\.slot))
            free = (0..<limit).reversed().filter { !occupied.contains($0) }
            if capacity > limit {
                // 调小上限时把仍在使用的块移入保留区，再截短磁盘文件。
                for (key, block) in blocks where block.slot >= limit {
                    guard let slot = free.popLast() else { close(); return }
                    var bytes = Data(count: block.length)
                    guard bytes.withUnsafeMutableBytes({ buffer in
                        pread(fd, buffer.baseAddress, block.length, Int64(block.slot * Self.size)) == block.length &&
                        pwrite(fd, buffer.baseAddress, block.length, Int64(slot * Self.size)) == block.length
                    }) else { close(); return }
                    blocks[key]?.slot = slot
                }
                let maximum = Int64(limit * Self.size)
                if fileSize > maximum && ftruncate(fd, maximum) != 0 { close(); return }
            }
            capacity = limit
        }
        data.withUnsafeBytes { bytes in
            for index in offsets {
                let key = start + Int64(index)
                let length = min(Self.size, data.count - index)
                guard let slot = blocks[key]?.slot ?? free.popLast(),
                      pwrite(fd, bytes.baseAddress?.advanced(by: index), length, Int64(slot * Self.size)) == length
                else { close(); return }
                counter += 1
                blocks[key] = Block(slot: slot, length: length, lastUsed: counter)
            }
        }
    }
}
