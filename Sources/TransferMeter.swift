import Foundation

/// One meter per backup. Sample cumulative byte counts at a fixed UI cadence,
/// independent of file boundaries and the camera's progress callback frequency.
final class TransferMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var read: Int64 = 0
    private var written: Int64 = 0
    private typealias Point = (time: TimeInterval, read: Int64, written: Int64)
    private var history: [Point]

    init(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        history = [(now, 0, 0)]
    }

    func add(read: Int64, written: Int64) {
        lock.withLock {
            self.read += read
            self.written += written
        }
    }

    func sample(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> SpeedReport {
        lock.withLock {
            // Keep the sample immediately before the five-second boundary.
            while history.count > 1 && history[1].time <= now - 5 { history.removeFirst() }
            let start = history[0]
            let elapsed = now - start.time
            guard elapsed > 0 else { return SpeedReport() }
            history.append((now, read, written))
            return SpeedReport(read:.measured(bytes:Int(read - start.read),seconds:elapsed),
                               write:.measured(bytes:Int(written - start.written),seconds:elapsed))
        }
    }
}
