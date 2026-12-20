import Foundation
import os

/// Per-request monotonic timing marks logged at debug level (`subsystem == "com.melomei.couchswipe" AND category == "latency"`).
final class RequestTrace {
    static let log = Logger(subsystem: "com.melomei.couchswipe", category: "latency")
    private let startedAt = DispatchTime.now().uptimeNanoseconds
    private let label: String
    private var marks: [(name: StaticString, at: UInt64)] = []
    private var subject = ""

    init(connection: Int, request: Int) { label = "c\(connection)#\(request)" }
    func mark(_ name: StaticString) { marks.append((name, DispatchTime.now().uptimeNanoseconds)) }

    func describe(method: String, path: String, detail: String? = nil) {
        subject = [method, path, detail].compactMap { $0 }.joined(separator: " ")
    }

    func finish(status: Int) {
        mark("sent")
        let steps = marks.map { "\($0.name) \(Self.milliseconds($0.at - startedAt))" }.joined(separator: " ")
        let line = "\(label) \(subject.isEmpty ? "?" : subject) → \(status) | \(steps)"
        Self.log.debug("\(line, privacy: .public)")
    }

    static func milliseconds(_ nanoseconds: UInt64) -> String { String(format: "%.2f", Double(nanoseconds) / 1_000_000) }
}
