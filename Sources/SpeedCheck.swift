import Foundation
import ImageCaptureCore
import Darwin

enum SpeedSample: Equatable {
    case measured(bytes: Int, seconds: Double)
    case timedOut
    case unavailable

    var rate: Double? {
        guard case let .measured(bytes, seconds) = self, seconds > 0 else { return nil }
        return Double(bytes) / seconds / 1_000_000
    }

    var label: String {
        switch self {
        case .timedOut: return "Timed out"
        case .unavailable: return "Unavailable"
        case .measured: return String(format: "%.1f MB/s", rate ?? 0)
        }
    }

    var small: Bool {
        if case let .measured(bytes, _) = self { return bytes < 1_048_576 }
        return false
    }

    var slow: Bool {
        // On tiny transfers device request latency can dominate actual I/O.
        guard !small, let rate else { return false }
        return rate < 10
    }
}

struct SpeedReport {
    let read: SpeedSample
    let write: SpeedSample

    var warning: String? {
        if read.slow && write.slow { return "Both connections seem slow" }
        if read.slow { return "Source reads seem slow" }
        if write.slow { return "Destination writes seem slow" }
        if read.rate == nil || write.rate == nil { return "Speed check incomplete" }
        return nil
    }
}

enum SpeedCheck {
    static let limit = 8 * 1024 * 1024

    // The camera API has no cancellation handle for range reads. A one-result
    // stream lets Stop and the deadline win even if a driver never calls back.
    static func sample(timeout: DispatchTimeInterval = .seconds(5),
                       _ start: @escaping (@escaping (SpeedSample) -> Void) throws -> Void) async throws -> SpeedSample {
        try Task.checkCancellation()
        let (stream, sink) = AsyncStream<SpeedSample>.makeStream(bufferingPolicy:.bufferingOldest(1))
        let work = DispatchWorkItem {
            do { try start { sink.yield($0); sink.finish() } }
            catch { sink.yield(.unavailable); sink.finish() }
        }
        let timer = DispatchWorkItem { sink.yield(.timedOut); sink.finish() }
        defer { work.cancel(); timer.cancel(); sink.finish() }
        DispatchQueue.global(qos:.utility).async(execute:work)
        DispatchQueue.global().asyncAfter(deadline:.now() + timeout, execute:timer)
        var iterator = stream.makeAsyncIterator()
        let result = await iterator.next()
        try Task.checkCancellation()
        return result ?? .unavailable
    }

    static func run(_ catalog: Catalog, destination: BackupFolder,
                    writing: @escaping @MainActor (SpeedSample) -> Void) async throws -> SpeedReport {
        try Task.checkCancellation()
        let item = catalog.items.max { $0.bytes < $1.bytes }
        let size = Int(min(Int64(limit), max(0, item?.bytes ?? 0)))
        let read = try await sample { finish in
            guard let item, size > 0 else { finish(.unavailable); return }
            switch item.input {
            case .camera(let file):
                let start = ProcessInfo.processInfo.systemUptime
                file.requestReadData(atOffset:0, length:Int64(size)) { data, error in
                    guard error == nil, data?.count == size else { finish(.unavailable); return }
                    finish(.measured(bytes:size, seconds:ProcessInfo.processInfo.systemUptime - start))
                }
            case .file(let url):
                let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                guard fd >= 0 else { finish(.unavailable); return }
                defer { close(fd) }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { finish(.unavailable); return }
                let handle = FileHandle(fileDescriptor:fd, closeOnDealloc:false)
                _ = fcntl(fd, F_NOCACHE, 1)
                let start = ProcessInfo.processInfo.systemUptime
                let data = try handle.read(upToCount:size)
                guard data?.count == size else { finish(.unavailable); return }
                finish(.measured(bytes:size, seconds:ProcessInfo.processInfo.systemUptime - start))
            case .custom: finish(.unavailable)
            }
        }
        try Task.checkCancellation()
        await writing(read)
        let write = try await sample { finish in
            let count = size == 0 ? limit : size
            var data = Data(count:count)
            data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, count) }
            try destination.check()
            var path = destination.root.appendingPathComponent(".ipb-speed-XXXXXX").path.utf8CString
            let fd = path.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
            guard fd >= 0 else { finish(.unavailable); return }
            let file = path.withUnsafeBufferPointer { String(cString:$0.baseAddress!) }
            // Unlink the open scratch file immediately, including on Stop or a stalled flush.
            let removed = unlink(file) == 0
            let seconds: Double
            do {
                defer { close(fd); if !removed { unlink(file) } }
                let handle = FileHandle(fileDescriptor:fd, closeOnDealloc:false)
                _ = fcntl(fd, F_NOCACHE, 1)
                let start = ProcessInfo.processInfo.systemUptime
                try handle.write(contentsOf:data)
                try handle.synchronize()
                seconds = ProcessInfo.processInfo.systemUptime - start
            }
            finish(.measured(bytes:count, seconds:seconds))
        }
        return SpeedReport(read:read, write:write)
    }
}
