import Foundation
import os

/// Timing marks for one HTTP request, from its first byte to the moment the reply is handed to the
/// network stack. Each request on a kept-alive connection gets its own trace, labelled `c<connection>#<n>`,
/// so `#1` rode a fresh TCP connection and anything higher a reused one. Marks are monotonic timestamps
/// and cost next to nothing; the summary is logged at debug level, which macOS drops unless someone is
/// streaming it, so the trace is off and readable only on this Mac by default:
///
///     log stream --level debug --style compact \
///       --predicate 'subsystem == "com.melomei.couchswipe" AND category == "latency"'
///
/// A request reaches a mark only after the previous one (serverQueue, then requestQueue, then
/// actionQueue, then the send completion), so marks are never written concurrently.
final class RequestTrace {
    static let log = Logger(subsystem: "com.melomei.couchswipe", category: "latency")

    private let startedAt = DispatchTime.now().uptimeNanoseconds
    private let label: String
    private var marks: [(name: StaticString, at: UInt64)] = []
    private var subject = ""

    init(connection: Int, request: Int) {
        label = "c\(connection)#\(request)"
    }

    func mark(_ name: StaticString) {
        marks.append((name, DispatchTime.now().uptimeNanoseconds))
    }

    /// What the request was, without its query: the token may travel there.
    func describe(method: String, path: String, detail: String? = nil) {
        subject = [method, path, detail].compactMap { $0 }.joined(separator: " ")
    }

    func finish(status: Int) {
        mark("sent")
        let steps = marks.map { "\($0.name) \(Self.milliseconds($0.at - startedAt))" }.joined(separator: " ")
        let line = "\(label) \(subject.isEmpty ? "?" : subject) → \(status) | \(steps)"
        Self.log.debug("\(line, privacy: .public)")
    }

    static func milliseconds(_ nanoseconds: UInt64) -> String {
        String(format: "%.2f", Double(nanoseconds) / 1_000_000)
    }
}
