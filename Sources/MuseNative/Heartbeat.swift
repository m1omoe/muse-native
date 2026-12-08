import Combine
import Foundation
import UIKit

/// 心跳日志：每 30 秒往 Documents/heartbeat.log 追加一行
/// （时间 + App 状态 + 自由内存），并在界面上显示最近一次心跳时间。
/// 用途：真机验证后台是否被节流——锁屏放一夜后回看日志，
/// 相邻心跳间隔远大于 30s 的时段就是进程被挂起/节流的时段。
final class Heartbeat: ObservableObject {
    @Published var lastBeat: Date?
    @Published var beatCount: Int = 0

    private var timer: Timer?
    private let interval: TimeInterval = 30

    var logFileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("heartbeat.log")
    }

    func start() {
        guard timer == nil else { return }
        beat()
        let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) {
            [weak self] _ in self?.beat()
        }
        // 后台 Timer 靠 runloop 滚动才触发；加进 common modes 提高前台滚动时的存活
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func beat() {
        let now = Date()
        lastBeat = now
        beatCount += 1
        let state: String
        switch UIApplication.shared.applicationState {
        case .active: state = "active"
        case .background: state = "background"
        case .inactive: state = "inactive"
        @unknown default: state = "unknown"
        }
        let freeMB = os_proc_available_memory() / (1024 * 1024)
        let formatter = ISO8601DateFormatter()
        let line = "\(formatter.string(from: now)) state=\(state) freeMB=\(freeMB) beat=\(beatCount)\n"
        append(line)
    }

    private func append(_ line: String) {
        let url = logFileURL
        let fm = FileManager.default
        // 日志超过约 512KB 就重开，避免无限增长
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int, size > 512_000 {
            try? fm.removeItem(at: url)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            if let data = line.data(using: .utf8) {
                try? handle.write(contentsOf: data)
            }
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
