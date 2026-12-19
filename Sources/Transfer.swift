import Foundation
import CryptoKit
import ImageCaptureCore

/// One owner for completion, cancellation and the inactivity timer. Never wait
/// on a stuck device delegate or let a late callback publish a partial file.
final class Transfer: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var waiter: CheckedContinuation<String?,Error>?
    private var timer: Task<Void,Never>?
    private var handle: Progress?
    private var current: Int64 = 0
    private var expected: Int64 = 0
    private var lastChange = ContinuousClock.now
    private var progressCount: Int64 = 0
    private var path: URL?
    private var report: ((Int64) -> Void)?

    func run(_ item: Media, in folder: URL, timeout: Duration,
             report: @escaping (Int64) -> Void) async throws -> String? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let file = folder.appendingPathComponent(item.name)
                lock.lock()
                if done { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                lastChange = .now
                self.report = report
                expected = item.bytes
                path = file
                waiter = continuation
                timer = Task.detached { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: min(.milliseconds(250),timeout)) } catch { return }
                        guard let self, self.tick(timeout) else { return }
                    }
                }
                lock.unlock()
                DispatchQueue.global(qos: .utility).async { [self] in
                    guard !finished else { return }
                    do {
                        switch item.input {
                        case .file(let url): try stream(url, file)
                        case .custom(let start): try start(file, self)
                        case .camera(let camera):
                            let options: [ICDownloadOption:Any] = [
                                .downloadsDirectoryURL:folder, .saveAsFilename:item.name,
                                .overwrite:false, .deleteAfterSuccessfulDownload:false, .sidecarFiles:false
                            ]
                            let progress = camera.requestDownload(options: options) { [weak self] saved,error in
                                if let error { self?.finish(.failure(error)) }
                                else if saved == item.name { self?.finish(.success(nil)) }
                                else { self?.finish(.failure(Problem("Unexpected download name."))) }
                            }
                            lock.lock()
                            let cancel = done
                            if !done { handle = progress }
                            lock.unlock()
                            if cancel { progress?.cancel() }
                        }
                    } catch { finish(.failure(error)) }
                }
            }
        } onCancel: { self.finish(.failure(CancellationError()), cancel: true) }
    }

    private var finished: Bool { lock.withLock { done } }
    private func tick(_ timeout: Duration) -> Bool {
        let (handle,path) = lock.withLock { (self.handle,self.path) }
        let units = handle?.completedUnitCount ?? 0
        let fraction = handle?.fractionCompleted ?? 0
        let length = path.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? NSNumber }?.int64Value ?? 0
        lock.lock()
        guard !done else { lock.unlock(); return false }
        if units > progressCount || length > current {
            progressCount = units
            current = max(length,current)
            lastChange = .now
        }
        let expired = ContinuousClock.now - lastChange >= timeout
        let callback = report
        let bytes = max(current, fraction.isFinite ? Int64(Double(expected) * min(1,max(0,fraction))) : 0)
        lock.unlock()
        if expired { finish(.failure(Problem("No progress before timeout.")), cancel:true); return false }
        callback?(bytes)
        return true
    }

    private func stream(_ source: URL, _ target: URL) throws {
        let fm = FileManager.default
        guard try fm.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType == .typeRegular,
              fm.createFile(atPath:target.path, contents:nil) else { throw Problem("Cannot open file.") }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        var hash = SHA256()
        while !finished, let bytes = try input.read(upToCount: 1024*1024), !bytes.isEmpty {
            try output.write(contentsOf: bytes)
            hash.update(data:bytes)
            lock.withLock { current += Int64(bytes.count); lastChange = .now }
        }
        guard !finished else { return }
        try output.synchronize()
        try output.close()
        finish(.success(hash.finalize().hex))
    }

    func finish(_ result: Result<String?,Error>, cancel: Bool = false) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        let continuation = waiter, progress = handle
        waiter = nil; handle = nil; report = nil
        timer?.cancel(); timer = nil
        lock.unlock()
        continuation?.resume(with: result)
        if cancel, let progress {
            DispatchQueue.global(qos:.utility).async { progress.cancel() }
        }
    }
}
