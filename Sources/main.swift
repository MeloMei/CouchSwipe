import AppKit
import ApplicationServices
import CoreAudio
import CoreImage
import Foundation
import SwiftUI

// MARK: - Headless CLI & Shared HTTP/Node Test Helpers

private func printJSON(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
          let text = String(data: data, encoding: .utf8) else { fputs("{\"error\":\"json_encode_failed\"}\n", stderr); exit(1) }
    print(text)
}

private func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw NSError(domain: "SmokeTest", code: 3, userInfo: [NSLocalizedDescriptionKey: message]) }
}

private func waitUntil(_ seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline { if condition() { return true }; Thread.sleep(forTimeInterval: 0.005) }
    return condition()
}

private struct HTTPResp {
    let statusCode: Int; let headers: [String: String]; let body: Data
    var json: [String: Any]? { try? JSONSerialization.jsonObject(with: body) as? [String: Any] }
}

/// Raw HTTP/1.1 TCP socket shared by single-shot API tests and persistent keep-alive tests.
private final class RawHTTPConnection {
    private let fd: Int32
    private var pending = Data(), peerClosed = false

    init(port: Int) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var one: Int32 = 1; setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in(sin_len: 0, sin_family: sa_family_t(AF_INET), sin_port: in_port_t(UInt16(port).bigEndian),
                               sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard fd >= 0, rc == 0 else { throw NSError(domain: "SmokeTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法连接自检服务"]) }
    }
    deinit { Darwin.close(fd) }
    func send(_ text: String) { let b = Array(text.utf8); _ = Darwin.send(fd, b, b.count, 0) }
    func close() { Darwin.close(fd) }

    func readResponse(timeout: TimeInterval, headOnly: Bool = false) -> HTTPResp? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let sep = pending.range(of: Data("\r\n\r\n".utf8)) {
                let lines = String(decoding: pending[pending.startIndex..<sep.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let headers = Dictionary(lines.dropFirst().compactMap { l -> (String, String)? in
                    guard let c = l.firstIndex(of: ":") else { return nil }
                    return (l[..<c].lowercased(), String(l[l.index(after: c)...]).trimmed)
                }, uniquingKeysWith: { _, b in b })
                let end = sep.upperBound + (headOnly ? 0 : (headers["content-length"].flatMap(Int.init) ?? 0))
                if pending.endIndex >= end {
                    let parts = lines[0].split(separator: " ")
                    let resp = HTTPResp(statusCode: parts.count > 1 ? Int(parts[1]) ?? 0 : 0, headers: headers, body: pending.subdata(in: sep.upperBound..<end))
                    pending = pending.subdata(in: end..<pending.endIndex); return resp
                }
            }
            let rem = deadline.timeIntervalSinceNow
            guard rem > 0, receive(timeout: rem) else { return nil }
        }
    }

    func closesWithoutMore(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !peerClosed {
            let rem = deadline.timeIntervalSinceNow
            guard rem > 0, pending.isEmpty else { return false }
            if !receive(timeout: rem) && !peerClosed { return false }
        }
        return pending.isEmpty
    }

    static func request(port: Int, path: String, method: String = "GET", headers: [String: String] = [:],
                        body: [String: Any]? = nil, timeout: TimeInterval = 5.0) throws -> HTTPResp {
        let conn = try RawHTTPConnection(port: port)
        let data = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
        var req = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n" + headers.map { "\($0.key): \($0.value)\r\n" }.joined()
        if body != nil { req += "Content-Type: application/json\r\nContent-Length: \(data.count)\r\n" }
        conn.send(req + "\r\n")
        if !data.isEmpty { data.withUnsafeBytes { _ = Darwin.send(conn.fd, $0.baseAddress, data.count, 0) } }
        guard let resp = conn.readResponse(timeout: timeout, headOnly: method == "HEAD") else {
            throw NSError(domain: "SmokeTest", code: 2, userInfo: [NSLocalizedDescriptionKey: "HTTP 请求超时: \(path)"])
        }
        return resp
    }

    private func receive(timeout: TimeInterval) -> Bool {
        guard !peerClosed else { return false }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = recv(fd, &buf, buf.count, 0); if n == 0 { peerClosed = true }
        guard n > 0 else { return false }
        pending.append(contentsOf: buf[0..<n]); return true
    }
}

private func txt(_ s: String, _ f: CGRect? = nil) -> CommentNode { CommentNode(role: "AXStaticText", text: s, frame: f) }
private func img(_ url: String? = nil, _ text: String = "", _ f: CGRect? = nil) -> CommentNode { CommentNode(role: "AXImage", text: text, url: url, frame: f) }
private func btn(_ text: String = "", id: String = "", cls: [String] = [], f: CGRect? = nil, kids: [CommentNode] = [], press: Bool = false) -> CommentNode {
    CommentNode(role: "AXButton", domID: id, classes: cls, text: text, frame: f, children: kids, pressable: press)
}
private func grp(_ kids: [CommentNode], id: String = "", cls: [String] = [], f: CGRect? = nil, press: Bool = false) -> CommentNode {
    CommentNode(domID: id, classes: cls, frame: f, children: kids, pressable: press)
}

// MARK: - Unit Checks

private func checkLaunchHitsAndBatchAX() throws {
    let flag = "ELECTRON_RUN_AS_NODE", initial = ProcessInfo.processInfo.environment
    try check(getenv(flag) == nil && initial[flag] == nil && setenv(flag, "1", 1) == 0, "启动环境前置检查失败")
    defer { unsetenv(flag) }
    let cfg = DouyinController.douyinLaunchConfiguration()
    try check(getenv(flag) == nil && ProcessInfo.processInfo.environment == initial && cfg.environment.isEmpty, "启动配置应只清 ELECTRON_RUN_AS_NODE")

    var pid = 1, exited = false, lookups = 0
    let stopped: Result<Int, DouyinWindowError> = DouyinController.waitForWindow(of: &pid, until: Date().addingTimeInterval(0.3), isTerminated: { _ in exited },
        runningApp: { lookups += 1; return nil }, findWindow: { _ in exited = true; return nil })
    let handoff = DouyinController.waitForWindow(of: &pid, until: Date().addingTimeInterval(0.3), isTerminated: { $0 == 1 },
        runningApp: { 2 }, findWindow: { $0 == 2 ? "推荐窗口" : nil })
    let timeout: Result<Int, DouyinWindowError> = DouyinController.waitForWindow(of: &pid, until: .distantPast, isTerminated: { _ in false },
        runningApp: { lookups += 1; return nil }, findWindow: { _ in nil })
    try check(stopped == .failure(.exited) && lookups == 1 && DouyinWindowError.exited.rawValue == "抖音启动后意外退出，请重试" &&
              handoff == .success("推荐窗口") && pid == 2 && timeout == .failure(.notReady), "等待窗口状态机失败")

    let reader = CommentReader(deadline: .now() + 1), vp = CGRect(x: 1800, y: 100, width: 650, height: 900)
    let frame = CGRect(x: 1848, y: 378, width: 567, height: 21), pt = CGPoint(x: 1933, y: 388)
    let target = btn(cls: ["comment-reply-expand-btn"], f: frame, kids: [
        txt("展开", CGRect(x: 1883, y: 380, width: 30, height: 16)), txt("15", CGRect(x: 1913, y: 380, width: 20, height: 16)), txt("条回复", CGRect(x: 1933, y: 380, width: 50, height: 16))
    ])
    let overlay = CommentNode(classes: ["gPhgMdcA", "fullscreen_capture_feedback"]), popup = CommentNode(classes: ["modal"])
    try check(try reader.expandButton(target)?.clickPoint(in: vp) == pt &&
              reader.allowsFeedbackHit(overlay, depth: 0, at: pt, target: target) && reader.allowsFeedbackHit(overlay, depth: 1, at: pt, target: target) &&
              !reader.allowsFeedbackHit(overlay, depth: 3, at: pt, target: target) && !reader.allowsFeedbackHit(popup, depth: 0, at: pt, target: target) &&
              !reader.allowsFeedbackHit(overlay, depth: 0, at: pt, target: CommentNode(frame: frame.offsetBy(dx: 0, dy: 30))) &&
              !reader.allowsFeedbackHit(overlay, depth: 0, at: pt, target: CommentNode()), "评论命中测试失败")

    let winEntry = { (p: pid_t, b: CGRect, l: Int) -> [String: Any] in [kCGWindowOwnerPID as String: p, kCGWindowLayer as String: l, kCGWindowBounds as String: b.dictionaryRepresentation] }
    let main = winEntry(1, vp, 0), other = winEntry(2, frame, 0)
    let clear = DouyinController.DouyinWindow.main(pid: 1, mainFrame: vp, windows: [winEntry(2, frame, 1), main, other, winEntry(1, vp.insetBy(dx: -100, dy: -100), 0)])
    let covered = DouyinController.DouyinWindow.main(pid: 1, mainFrame: vp, windows: [other, main])
    try check(clear?.isVisible(at: pt) == true && clear?.isVisible(at: .zero) == false && covered?.isVisible(at: pt) == false && covered?.isVisible(at: vp.origin) == true, "窗口遮挡检测失败")

    var e1 = AXError.noValue, e2 = AXError.attributeUnsupported, e3 = AXError.cannotComplete
    let filtered = try CommentReader.filterBatchValues(["AXButton", AXValueCreate(.axError, &e1)!, AXValueCreate(.axError, &e2)!, 42])
    var threw = false; do { _ = try CommentReader.filterBatchValues(["AXButton", AXValueCreate(.axError, &e3)!]) } catch CommentFailure.unknown { threw = true }
    try check(filtered[0] as? String == "AXButton" && filtered[1] == nil && filtered[2] == nil && filtered[3] as? Int == 42 && threw, "批量 AX 错误过滤失败")
}

private func checkCommentsParsing() throws {
    let win = CGRect(x: 0, y: 0, width: 1440, height: 900), vp = CGRect(x: 900, y: 60, width: 540, height: 710)
    let label = "展开1条回复", splitTitle = [txt("全部评论("), txt("82"), txt(")")]
    func ex(_ path: String) -> String { "https://example.com/\(path)" }
    func row(_ author: String, _ body: String, y: CGFloat, tags: [String] = [], replies: [CommentNode] = [],
             expand: Bool = true, meta: String = "10小时前·江西", blocks: [CommentNode]? = nil) -> CommentNode {
        let av = CommentNode(role: "AXLink", text: author + "头像", children: [grp([img(ex("avatar.jpg"))])])
        let badges = tags.map { grp([txt($0)], cls: ["comment-item-tag"]) }
        let link = CommentNode(role: "AXLink", text: author + tags.joined(), children: expand && !tags.isEmpty ? [txt(author)] + badges : badges)
        let content = grp([grp([grp([link])]), grp([grp([txt("..."), txt("举报")], id: "tooltip_123")])] +
                          (blocks ?? [grp([txt("..."), txt(body), img(ex("think.png"), "[思考]", CGRect(x: 0, y: 0, width: 24, height: 24))])]) +
                          [grp([txt(meta)]), grp([txt("88"), btn("回复")])])
        var parts = [grp([av]), content]
        if !replies.isEmpty { parts.append(grp(replies, cls: ["replyContainer"])) }
        if expand { parts.append(btn(label, cls: ["comment-reply-expand-btn"])) }
        return grp(parts, f: CGRect(x: 920, y: y, width: 490, height: 240))
    }
    let panel = { (rows: [CommentNode], title: [CommentNode]) in grp([grp(title), grp(rows, cls: ["comment-mainContent"], f: vp)], id: "merge-all-comment-container", f: vp) }
    let page = { (cards: [CommentNode]) in CommentNode(role: "AXWindow", frame: win, children: [grp([CommentNode(role: "AXWebArea", url: "https://www.douyin.com/?recommend=1", frame: win, children: cards)])]) }
    let reader = CommentReader(deadline: .now() + 2)
    func snapOf(_ rows: [CommentNode], title: [CommentNode] = splitTitle, sel: CommentSelector? = nil) throws -> DouyinCommentsSnapshot {
        try reader.snapshot(panel: panel(rows, title), viewport: vp, seeking: sel)
    }

    let reply = row("严枫说剧", "说得对", y: 180, tags: ["作者"], expand: false)
    let first = row("年少有为。", "这段好看...", y: 90, replies: [reply], meta: "59分钟前·江西")
    let second = row("年少有为。", "这段好笑", y: 420, tags: ["置顶"])
    let root = panel([first, second], splitTitle), card = grp([grp([root], id: "relatedVideoCard", f: vp)], id: "videoSideCard", f: vp)
    let bar = grp([root], id: "videoSideBar", f: CGRect(x: 900, y: 60, width: 1, height: 710)), preload = grp([root], cls: ["videoSideCard"], f: vp.offsetBy(dx: 1600, dy: 0))
    var multi = page([bar, preload, card]); multi.children.insert(contentsOf: page([bar]).children, at: 0)
    guard case .closed = reader.locate(in: page([bar, preload])),
          case .indeterminate = reader.locate(in: CommentNode(role: "AXWindow", frame: win)),
          case .indeterminate = CommentReader(deadline: .now()).locate(in: page([card])),
          case .indeterminate = CommentReader(deadline: .now() + 1, limit: 3).locate(in: page([card])),
          case .open(let found, let bounds) = reader.locate(in: multi) else { throw CommentFailure.unknown }
    var clsPanel = root; clsPanel.domID = ""; clsPanel.classes = ["merge-all-comment-container"]
    guard case .open = reader.locate(in: page([grp([clsPanel], cls: ["relatedVideoCard"], f: vp)])) else { throw CommentFailure.unknown }

    let snap = try reader.snapshot(panel: found, viewport: bounds), a = snap.comments[0], b = snap.comments[1]
    try check(snap.open && snap.totalText == "82" && snap.comments.count == 2 && a.author == "年少有为。" && a.avatarUrl == ex("avatar.jpg") &&
              a.meta == "59分钟前·江西" && a.likes == "88" && a.expandLabel == label && a.text == "这段好看...[思考]" &&
              a.segments == [.text("这段好看..."), .emoji(alt: "[思考]", url: ex("think.png"))] &&
              a.replies.count == 1 && a.replies[0].author == "严枫说剧" && a.replies[0].tags == ["作者"] && a.replies[0].text == "说得对[思考]" &&
              b.tags == ["置顶"], "一级评论或回复解析失败")
    let refreshed = try snapOf([row("年少有为。", "这段好看...", y: 90, replies: [reply], meta: "1小时前·江西"), second])
    try check(refreshed.comments.first?.meta == "1小时前·江西" && refreshed.comments.first?.id == a.id &&
              CommentSelector(["author": a.author, "textPrefix": "这段", "expandLabel": label])?.unique(in: snap.comments) == nil &&
              CommentSelector(["author": a.author, "textPrefix": "这段好笑", "expandLabel": label])?.unique(in: snap.comments)?.id == b.id &&
              CommentSelector(["id": a.id])?.unique(in: snap.comments)?.id == a.id &&
              CommentSelector(["id": a.id])?.unique(in: [a, a]) == nil && CommentSelector(["id": "stale"])?.unique(in: snap.comments) == nil, "选择器与相对时间校验失败")
    for t in ["全部评论(82)", "82条评论"] { let s = try snapOf([txt("暂无评论，来抢首评吧")], title: [txt(t)]); try check(s.totalText == "82" && s.comments.isEmpty && s.error == nil, "空评论标题失败") }

    let old = (1...60).map { row("旧评论", "\($0)", y: -CGFloat($0 * 300)) }, scrolled = old + [second, first, row("下一屏", "后续", y: 930)]
    let oldSel = CommentSelector(["author": "旧评论", "textPrefix": "35[思考]", "expandLabel": label])
    let dec = try JSONSerialization.jsonObject(with: try JSONSerialization.data(withJSONObject: snap.toDictionary())) as? [String: Any]
    try check(try CommentReader(deadline: .now() + 1, limit: 160).snapshot(panel: panel(scrolled, splitTitle), viewport: vp).comments.map(\.id) == [a.id, b.id] &&
              oldSel?.unique(in: try snapOf(scrolled, sel: oldSel).comments)?.text == "35[思考]" &&
              (try snapOf([CommentNode(role: "AXList", children: [first])]).comments.map(\.id) == [a.id]) &&
              (dec?["comments"] as? [[String: Any]])?.count == 2 && ((dec?["comments"] as? [[String: Any]])?.first?["images"] as? [Any])?.isEmpty == true, "预算/滚动/JSON 编码失败")

    let sentence = "我觉得作者回复过挺好的"
    let pTag = try snapOf([row("标签", "", y: 80, tags: ["置顶"], blocks: [
        grp([txt(sentence)]), grp([txt(" · "), txt(" 作者回复过 • ")]), grp([grp([txt("作者"), txt("赞过")]), txt("热评"), grp([txt("好友")], cls: ["comment-item-tag"]), txt("置顶")])
    ])]).comments.first
    try check(pTag?.tags == ["置顶", "作者回复过", "作者赞过", "热评", "好友"] && pTag?.segments == [.text(sentence)], "状态标签去重失败")

    let photoURL = ex("photo.jpg"), tiny = CGRect(x: 0, y: 0, width: 20, height: 20)
    let photo = img(photoURL, "评论图片", CGRect(x: 0, y: 0, width: 136, height: 96)), small = img(ex("smile.png"), "[笑哭]", tiny)
    let sticker = img(ex("sticker.png"), "[大笑]", CGRect(x: 0, y: 0, width: 26, height: 38))
    let media = try snapOf([
        row("图文", "", y: 80, blocks: [grp([txt("看图"), small, photo, sticker]), grp([photo]), grp([small])]),
        row("同一人", "", y: 320, blocks: [grp([img(photoURL, "[图片]")])]), row("同一人", "", y: 580, blocks: [img("http://example.com/other.jpg")])
    ])
    let smile = DouyinCommentSegment.emoji(alt: "[笑哭]", url: ex("smile.png"))
    let combined = media.comments[0], imgOnly = media.comments[1], imgJ = (imgOnly.toDictionary()["images"] as? [[String: Any]])?.first
    try check(media.comments.count == 3 && combined.segments == [.text("看图"), smile, smile] &&
              combined.images == [DouyinCommentImage(url: photoURL, alt: "评论图片", width: 136, height: 96), DouyinCommentImage(url: ex("sticker.png"), alt: "[大笑]", width: 26, height: 38)] &&
              imgOnly.segments.isEmpty && imgJ?["url"] as? String == photoURL && imgJ?["width"] is NSNull && imgOnly.id != media.comments[2].id &&
              CommentSelector(["id": imgOnly.id, "author": "同一人", "textPrefix": "", "expandLabel": label])?.unique(in: media.comments)?.id == imgOnly.id &&
              CommentSelector(["author": "同一人", "textPrefix": "", "expandLabel": label]) == nil, "图文与纯图评论失败")

    let path = "/photo~tplv-medium-webp:248:332:q75.webp?biz_tag=aweme_comment"
    let initial = try snapOf([row("首帧", "", y: 80, blocks: [grp([
        txt("看图"), img("https://example.com" + path, path, .zero), img(photoURL + "?biz_tag=aweme_comment", "", tiny),
        img(photoURL, photoURL, tiny), img(ex("Comment_Sticker.GIF"), "[大笑]", tiny), img(ex("emoticon/smile.png"), "[笑哭]", tiny)
    ])])]).comments.first
    try check(initial?.segments == [.text("看图"), .emoji(alt: "[笑哭]", url: ex("emoticon/smile.png"))] &&
              initial?.images.count == 4 && initial?.images.allSatisfy { $0.width == nil && $0.height == nil } == true, "首帧配图与动图解析失败")

    let nested = btn(cls: ["comment-reply-expand-btn"], f: CGRect(x: 990, y: 756, width: 140, height: 16), kids: [grp([txt("查看展开", CGRect(x: 1000, y: 766, width: 30, height: 6)), txt("1条回复")])])
    let collapse = btn("收起已展开回复", cls: ["comment-reply-expand-btn"])
    var withBtn = row(b.author, "这段好笑", y: 420, expand: false)
    withBtn.children.append(grp([grp([grp([nested, collapse], cls: ["comment-reply-expand-btn-wrapper"])], cls: ["replyContainer"])]))
    let changed = try snapOf([withBtn]), eb = changed.comments.first?.expandButton
    try check(eb?.label == "查看展开1条回复" && eb?.clickPoint(in: vp) == CGPoint(x: 1015, y: 768) &&
              eb?.clickPoint(in: vp.insetBy(dx: 0, dy: 2)) == CGPoint(x: 1015, y: 767) && eb?.clickPoint(in: vp.insetBy(dx: 0, dy: 3)) == nil, "嵌套按钮裁剪失败")
    let older = (1...32).map { row("楼中楼", "\($0)", y: -CGFloat($0 * 300), expand: false) }
    for footer in [nested, grp([nested, collapse])] {
        let p = try CommentReader(deadline: .now() + 1, limit: 160).snapshot(
            panel: panel([row(b.author, "这段好笑", y: 420, replies: older + [reply, footer], expand: false)], splitTitle), viewport: vp).comments.first
        try check(p?.expandLabel == eb?.label && p?.replies.last?.author == "严枫说剧", "底部按钮扫描不应消耗屏外预算")
    }

    let passes = [[second], [row(b.author, "这段好笑", y: 420, expand: false)],
                  [row(b.author, "这段好笑", y: -600, replies: [row("严枫说剧", "说得对", y: -510, expand: false)], expand: false), old[0]]]
    let sel = CommentSelector(["id": b.id, "author": b.author, "textPrefix": b.text, "expandLabel": label])
    let polling = CommentReader(deadline: .now() + 2, limit: 128); for _ in 0..<128 { _ = try polling.read(CommentNode()) }
    var polls = 0
    try polling.confirm(after: 0, within: 1) {
        guard polls < passes.count else { throw CommentFailure.unconfirmed }
        let w = page([panel(passes[polls], splitTitle)]); polls += 1
        guard case .open(let f, let bnd) = try polling.locate(in: polling.read(w)) else { throw CommentFailure.unknown }
        return try polling.snapshot(panel: f, viewport: bnd, seeking: sel).expanded(b)
    }
    try check(polls == passes.count && changed.expanded(b) && !DouyinCommentsSnapshot(comments: [b, b]).expanded(b), "评论展开轮询失败")
}

private final class SmokeSeriesPanel: SeriesControls {
    enum Tab { case closed, comments, series }
    var tab = Tab.closed, entryText = "合集：《博斯》第一季解说", entryHeight: CGFloat = 25, entryPressable = true, playing = 1, loaded = 2, inputs: [String] = []
    private(set) var lastReadWidth: CGFloat = 0
    private var closing = false, loading = false, pendingEpisode: Int?
    private let bounds = CGRect(x: 100, y: 100, width: 1600, height: 1200), listFrame = CGRect(x: 1300, y: 200, width: 400, height: 1100)

    func window() -> CommentNode {
        let w: CGFloat = tab == .closed ? (closing ? 70 : 1) : 400; lastReadWidth = w
        let frame = CGRect(x: bounds.maxX - w, y: 100, width: w, height: 1200)
        func player(_ t: String, _ h: CGFloat, _ f: CGRect, _ p: Bool) -> CommentNode {
            grp([grp([txt("合集：错位", f)], press: true), grp([grp([grp([img(), txt(t, CGRect(x: 173, y: 1235, width: 207, height: h))], id: "entry", press: p)], id: "video-info-wrap")], cls: ["playerContainer"])], id: "sliderVideo", cls: ["sliderVideo"], f: f)
        }
        let rows = (1...loaded).map { i -> CommentNode in
            let t = ["第一集", "第二集", "第三集"][i - 1]
            return grp([grp([img(i == 2 ? "file:///invalid" : "https://example.com/\(i).jpg", t), txt(i == playing && i != 1 ? "播放中" : "32:16"),
                             CommentNode(role: "AXHeading", text: i == 3 ? "" : t)], id: "episode-\(i)", cls: i == playing && i != 2 ? ["video-playing-item"] : [], press: true)], cls: ["related-list-item-in-small-card"])
        }
        var header: [CommentNode] = [
            CommentNode(role: "AXRadioButton", domID: "tab", text: "合集", selected: tab != .comments, pressable: true),
            CommentNode(role: "AXImage", domID: "wrong", frame: CGRect(x: 1320, y: 112, width: 24, height: 24), pressable: true),
            btn(id: "close", f: CGRect(x: 1656, y: 112, width: 28, height: 28), press: true)
        ]
        header += tab == .comments ? [grp([CommentNode(role: "AXList")], id: "merge-all-comment-container")]
            : [CommentNode(role: "AXLink", text: "合集·《博斯》第一季解说")] + ["更新至第", "3", "集"].map { txt($0) } + [CommentNode(role: "AXList", frame: listFrame, children: rows)]
        let page = CommentNode(role: "AXWebArea", url: "https://www.douyin.com/?recommend=1", frame: bounds, children: [
            player("合集：屏幕外", 25, bounds.offsetBy(dx: 0, dy: -1200), true), player("合集：预加载", 1, bounds, true), player(entryText, entryHeight, bounds, entryPressable),
            grp([grp(header, id: "relatedVideoCard", f: frame)], id: "videoSideCard", f: frame)
        ])
        if let p = pendingEpisode { playing = p; pendingEpisode = nil }; if loading { loaded = 3; loading = false }; closing = false
        return CommentNode(role: "AXWindow", frame: bounds, children: [page])
    }

    func press(_ node: CommentNode) throws {
        guard node.pressable else { throw CommentFailure.input }; inputs.append(node.domID)
        switch node.domID {
        case "entry", "tab": tab = .series
        case "close": tab = .closed; closing = true
        default: guard let i = Int(node.domID.dropFirst("episode-".count)), (1...loaded).contains(i) else { throw CommentFailure.input }; pendingEpisode = i
        }
    }
    func scroll(_ node: CommentNode, in vp: CGRect, delta: Int32) throws {
        guard node.role == "AXList", vp == listFrame, delta > 0 else { throw CommentFailure.changed }; inputs.append("scroll"); loading = true
    }
}

private func checkSeriesAndRecommendCards() throws {
    let panel = SmokeSeriesPanel(), reader = CommentReader(deadline: .now() + 1, limit: 220)
    for p in ["合集：", "合集:", "合集·"] {
        panel.entryText = p + "  《博斯》第一季解说 "; let probed = try reader.probeFeed(in: panel.window(), includeSeries: true)
        try check(probed.state == .recommend && probed.seriesTitle == "《博斯》第一季解说", "单次遍历合集/推荐识别错误")
    }
    panel.entryHeight = 1; try check(try reader.visibleSeriesTitle(in: panel.window()) == nil, "1pt 预加载应忽略")
    panel.entryHeight = 25; panel.entryPressable = false; try check(try reader.visibleSeriesTitle(in: panel.window()) == nil, "不可按应忽略")
    let ctrl = DouyinController(configStore: ConfigStore(ephemeralForSmokeTest: true), isDryRunSmokeTest: true, dryRunSeries: panel)
    try check(ctrl.seriesSnapshot(.open).error == "当前视频没有合集" && panel.inputs.isEmpty, "无入口不应操作")
    panel.entryPressable = true; panel.tab = .comments
    let s1 = ctrl.seriesSnapshot(.open), s2 = ctrl.seriesSnapshot(.next)
    try check(s1.open && s1.title == "《博斯》第一季解说" && s1.totalText == "更新至第3集" && s1.currentIndex == 1 && s1.hasNext && s1.episodes.count == 2 &&
              s1.episodes[0].id == "s_7898c705e1c1e350" && s1.episodes[0].coverUrl == "https://example.com/1.jpg" && s1.episodes[1].duration == "32:16" && s1.episodes[1].coverUrl == nil &&
              s2.open && s2.currentIndex == 2 && s2.hasNext && panel.inputs == ["tab", "episode-2"], "合集打开或下一集失败")
    panel.tab = .closed; panel.inputs = []; let s3 = ctrl.seriesSnapshot(.next)
    try check(!s3.open && s3.currentIndex == 3 && !s3.hasNext && s3.episodes.last?.title == "第三集" && panel.inputs == ["entry", "scroll", "episode-3", "close"], "末尾滚动切集失败")
    panel.inputs = []; let end = ctrl.seriesSnapshot(.next)
    try check(end.error == "已是合集最新一集" && !end.open && panel.inputs == ["entry", "scroll", "close"], "末集保护失败")

    let win = CGRect(x: 284, y: 1473, width: 1470, height: 923), vis = CGRect(x: 444, y: 1529, width: 1242, height: 856)
    let zero = CGRect(x: 444, y: 2396, width: 1242, height: 0), fs = CGRect(x: 1638, y: 2345, width: 32, height: 32)
    let slide = { (f: CGRect, c: CommentNode) in grp([c], cls: ["dySwiperSlide", "page-recommend-container"], f: f) }
    let feed = { (s: [CommentNode]) in grp([grp(s)], id: "slidelist", cls: ["slidelist", "recommend-slidelist"], f: vis) }
    let live = grp([grp([], cls: ["LivePlayer_Preview"], f: vis)], id: "slider-card", cls: ["MediaNotSupportStyleFullScreen"], f: vis)
    let pre = grp([grp([], cls: ["xgplayer-fullscreen"], f: CGRect(x: 1638, y: 2396, width: 32, height: 0))], id: "sliderVideo", cls: ["sliderVideo"], f: zero)
    let vid = grp([grp([grp([], cls: ["xgplayer-fullscreen"], f: fs)], cls: ["basePlayerContainer", "MediaNotSupportStyle"], f: vis)], id: "sliderVideo", cls: ["sliderVideo"], f: vis)
    let hyb = grp([grp([], cls: ["xgplayer-fullscreen"], f: fs)], id: "slider-card", cls: ["MediaNotSupportStyleFullScreen"], f: vis)
    try check(DouyinController.recommendMediaCardKind(in: feed([slide(vis, live), slide(zero, pre), slide(CGRect(x: 444, y: 2500, width: 1242, height: 856), pre)]), windowFrame: win) == .livePreview &&
              DouyinController.recommendMediaCardKind(in: feed([slide(vis, vid), slide(zero, live)]), windowFrame: win) == .video &&
              DouyinController.recommendMediaCardKind(in: feed([slide(vis, hyb)]), windowFrame: win) == .video &&
              DouyinController.recommendMediaCardKind(in: grp([], id: "other", f: win), windowFrame: win) == .unknown &&
              DouyinController.recommendMediaCardKind(in: feed([slide(vis, live)]), windowFrame: win, reader: CommentReader(deadline: .now())) == .unknown &&
              !DouyinController.needsDownArrowAfterNextPress(.cannotComplete) && !DouyinController.needsDownArrowAfterNextPress(.success) &&
              !DouyinController.needsDownArrowAfterNextPress(.failure) && DouyinController.needsDownArrowAfterNextPress(.actionUnsupported) &&
              DouyinController.needsDownArrowAfterNextPress(nil), "推荐卡片识别失败")
}

private func checkOTAAndGlassConfig() throws {
    try check(UpdateManager.isVersionNewer("1.10.0", than: "1.2.0") && !UpdateManager.isVersionNewer("1.2.0", than: "1.10.0") &&
              ["", "latest", "1.3", "1.3.0.1", "1.3.0abc", "1.3.0-beta.1", "1.3.0+build", "v1.3.0", "01.3.0", "1..0", "1.3.0 "].allSatisfy { UpdateManager.parseSemVer($0) == nil } &&
              UpdateManager.matchesRelease("1.3.0", target: "1.3.0", current: "1.2.0") && !UpdateManager.matchesRelease("1.4.0", target: "1.3.0", current: "1.2.0") &&
              !UpdateManager.matchesRelease("1.3.0abc", target: "1.3.0", current: "1.2.0") && !UpdateManager.matchesRelease("1.3.0", target: "1.3.0", current: "1.3.0"), "SemVer 校验失败")
    func rel(tag: String = "v1.3.0", draft: Bool = false, pre: Bool = false, asset: String = UpdateManager.expectedAssetName, url: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["tag_name": tag, "draft": draft, "prerelease": pre,
            "html_url": "https://github.com/MeloMei/CouchSwipe/releases/tag/\(tag)", "assets": [["name": asset, "browser_download_url": url]]])
    }
    let aURL = "https://github.com/MeloMei/CouchSwipe/releases/download/v1.3.0/CouchSwipe-macOS-arm64.zip"
    let validGH = try rel(url: aURL), same = try rel(tag: "v1.2.0", url: aURL), missing = try rel(asset: "CouchSwipe.apk", url: aURL)
    for d in [validGH, try rel(tag: "1.3.0", url: "https://objects.githubusercontent.com/r/123/CouchSwipe-macOS-arm64.zip")] {
        guard case .available(let i) = UpdateManager.parseGitHubRelease(data: d, currentVersion: "1.2.0"), i.version == "1.3.0" else { throw UpdateManager.makeError("合法包解析失败") }
    }
    for d in [try rel(draft: true, url: aURL), try rel(pre: true, url: aURL), same] { try check(UpdateManager.parseGitHubRelease(data: d, currentVersion: "1.2.0") == .upToDate, "应跳过") }
    for d in [missing, try rel(tag: "v1.3.0abc", url: aURL), try rel(tag: "v1.3.0-beta.1", url: aURL), try rel(tag: "vv1.3.0", url: aURL),
              try rel(url: "http://github.com/a.zip"), try rel(url: "https://evil.example.com/a.zip"), try rel(url: "https://evilgithubusercontent.com/a.zip")] {
        guard case .invalidRelease = UpdateManager.parseGitHubRelease(data: d, currentVersion: "1.2.0") else { throw UpdateManager.makeError("非法包未拒") }
    }
    var reqs = [UpdateManager.ReleaseResponse](), mgr = UpdateManager(currentVersion: "1.2.0") { _, d in reqs.append(d) }
    let ok = HTTPURLResponse(url: UpdateManager.latestReleaseAPIURL, statusCode: 200, httpVersion: nil, headerFields: nil)
    mgr.checkForUpdates(manual: false); mgr.checkForUpdates(manual: true); try check(reqs.count == 1, "应复用自动检查")
    reqs.removeFirst()(same, ok, nil); try check(mgr.state == .upToDate, "升级手动应示最新")
    mgr.checkForUpdates(manual: true); reqs.removeFirst()(validGH, ok, nil); try check(mgr.state.candidate?.version == "1.3.0", "应存候选")
    mgr.checkForUpdates(manual: true); try check(mgr.state.candidate == nil, "新检查应清候选")
    reqs.removeFirst()(nil, nil, URLError(.notConnectedToInternet))
    guard case .checkFailed = mgr.state, mgr.state.candidate == nil else { throw UpdateManager.makeError("失败不应留候选") }
    mgr.retry(); try check(reqs.count == 1 && mgr.state == .checking(manual: true), "重试应重查"); reqs.removeFirst()(missing, ok, nil)
    guard case .checkFailed = mgr.state, mgr.releasePageURL == UpdateManager.releasesPageURL else { throw UpdateManager.makeError("缺包应提示失败") }
    let dry = UpdateManager(isDryRunSmokeTest: true); dry.checkForUpdates(manual: true); dry.installUpdate(); try check(dry.state == .idle, "dry-run 错")

    let cand = URL(fileURLWithPath: "/tmp/CouchSwipe-candidate.app"), pinned = "identifier \"com.melomei.couchswipe\" and certificate leaf = H\"0123456789abcdef0123456789abcdef01234567\""
    func sig(_ r: RunningSignature, _ ok: (String?) -> Bool) -> (Bool, [String?]) { var s = [String?](); return (UpdateManager.validateUpdateSignature(of: cand, running: r) { _, q in s.append(q); return ok(q) } != nil, s) }
    try check(!sig(.adhoc) { $0 == nil }.0 && sig(.adhoc) { _ in false }.0 && !sig(.signed(designatedRequirement: pinned)) { $0 == pinned }.0 &&
              sig(.signed(designatedRequirement: pinned)) { _ in false }.0 && sig(.unreadable) { _ in true }.1.isEmpty &&
              RunningSignature.classify(signatureFlags: SecCodeSignatureFlags.adhoc.rawValue, designatedRequirement: "cdhash H\"00\"") == .adhoc &&
              RunningSignature.classify(signatureFlags: 0, designatedRequirement: pinned) == .signed(designatedRequirement: pinned) &&
              RunningSignature.classify(signatureFlags: 0, designatedRequirement: nil) == .unreadable &&
              RunningSignature.classify(signatureFlags: nil, designatedRequirement: pinned) == .unreadable, "签名门禁失败")
    if case .success = UpdateManager.verifyWritableAppBundle(bundleURL: URL(fileURLWithPath: "/tmp/CouchSwipe")) { throw UpdateManager.makeError("非 .app 应拒绝") }

    let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent("CouchSwipeSwap-\(UUID().uuidString)")
    try fm.createDirectory(at: root, withIntermediateDirectories: false); defer { try? fm.removeItem(at: root) }
    let target = root.appendingPathComponent("躺刷.app"), staged = root.appendingPathComponent(".staged.app"), hasOld = { (u: URL) in fm.fileExists(atPath: u.appendingPathComponent("old").path) }
    try fm.createDirectory(at: target.appendingPathComponent("old"), withIntermediateDirectories: true)
    for succeeds in [false, true] {
        try fm.createDirectory(at: staged, withIntermediateDirectories: false); var launches = [Bool]()
        let done = UpdateManager.swapAndRelaunch(target: target, staged: staged) { app in launches.append(hasOld(app)); return hasOld(app) || (succeeds && hasOld(staged)) }
        try check(done == succeeds && launches == (succeeds ? [false] : [false, true]) && hasOld(target) == !succeeds && !fm.fileExists(atPath: staged.path), "原子替换回滚失败")
    }

    let mem = ConfigStore(ephemeralForSmokeTest: true), cfgURL = root.appendingPathComponent("config.json"), tok = "0123456789abcdef0123456789abcdef"
    try check(AppConfig.defaultGlassOpacity == 50 && AppConfig.glassOpacityRange == 15...95 && mem.glassOpacity == 50, "玻璃默认值错误")
    mem.setGlassOpacity(200); try check(mem.glassOpacity == 95, "上限失败"); mem.setGlassOpacity(-5); try check(mem.glassOpacity == 15, "下限失败"); mem.setGlassOpacity(80); try check(mem.glassOpacity == 80, "保存失败")
    try JSONSerialization.data(withJSONObject: ["port": 17890, "token": tok, "quitDouyinOnSleep": false]).write(to: cfgURL)
    let legacy = ConfigStore(configURL: cfgURL); try check(legacy.glassOpacity == 50 && legacy.token == tok && !legacy.quitDouyinOnSleep, "旧配置兼容失败")
    legacy.setGlassOpacity(25); try check(ConfigStore(configURL: cfgURL).glassOpacity == 25 && ConfigStore(configURL: cfgURL).token == tok, "持久化失败")
    try JSONSerialization.data(withJSONObject: ["port": 17890, "token": tok, "quitDouyinOnSleep": true, "glassOpacity": 400]).write(to: cfgURL)
    let clear = GlassLevel(percent: 15), std = GlassLevel(percent: 50), frost = GlassLevel(percent: 95)
    try check(ConfigStore(configURL: cfgURL).glassOpacity == 95 && ((try JSONSerialization.jsonObject(with: Data(contentsOf: cfgURL)) as? [String: Any])?["glassOpacity"] as? Int) == 95 &&
              GlassLevel.snapped(48.6) == 50 && GlassLevel.snapped(27) == 25 && GlassLevel.snapped(40) == 40 &&
              abs(clear.tintOpacity - 0.08) < 0.001 && abs(frost.tintOpacity - 0.92) < 0.001 &&
              clear.isClear && clear.name == "清透" && !std.isClear && std.name == "标准" && frost.name == "磨砂", "玻璃配置映射失败")
}

private func checkAudioCacheAndAsyncKeyTap() throws {
    var dev = AudioHAL.Output(id: 10, name: "Speakers", volumeAdjustable: true, hasMute: true), level: Float32 = 0.5, muted = false, reads = 0, allow = true, changes = 0
    var blocks: [String: (DispatchQueue, AudioObjectPropertyListenerBlock)] = [:], active = Set<String>()
    let hal = AudioHAL(
        defaultOutput: { dev }, readState: { out in reads += 1; return (out.volumeAdjustable ? level : nil, out.hasMute ? muted : level == 0) },
        writeVolume: { v, _ in level = v; return true }, writeMute: { m, _ in muted = m; return true },
        setListener: { obj, addr, q, cb, add in
            let k = "\(obj):\(addr.mSelector)"
            if add { guard allow else { return false }; blocks[k] = (q, cb); active.insert(k); return true }
            blocks.removeValue(forKey: k); active.remove(k); return true
        }
    )
    func fire(_ obj: AudioObjectID, _ prop: AudioObjectPropertyAddress) { if let (q, cb) = blocks["\(obj):\(prop.mSelector)"] { var a = prop; q.sync { cb(1, &a) } } }
    let audio = SystemAudio(hal: hal); audio.startMonitoring { changes += 1 }
    let r0 = reads; let s1 = audio.state(), s2 = audio.state()
    try check(s1.volume == 50 && !s1.muted && s1.audioDevice == "Speakers" && s1 == s2 && reads == r0 &&
              audio.apply(.set(80)) && audio.state().volume == 80 && audio.setMuted(true) && audio.state().muted, "SystemAudio 缓存/写透失败")
    level = 0.35; muted = false; fire(10, SystemAudio.Property.volume)
    try check(audio.state().volume == 35 && !audio.state().muted && changes >= 1, "属性回调更新失败")
    dev = AudioHAL.Output(id: 20, name: "HDMI", volumeAdjustable: false, hasMute: false); fire(AudioObjectID(kAudioObjectSystemObject), SystemAudio.Property.defaultOutputDevice)
    try check(audio.state().audioDevice == "HDMI" && !audio.state().volumeAdjustable && !active.contains("10:\(SystemAudio.Property.volume.mSelector)"), "切 HDMI 解绑失败")
    dev = AudioHAL.Output(id: 30, name: "Headphones", volumeAdjustable: true, hasMute: true); level = 0.6; fire(AudioObjectID(kAudioObjectSystemObject), SystemAudio.Property.defaultOutputDevice)
    try check(audio.state().audioDevice == "Headphones" && audio.state().volume == 60 && active.contains("30:\(SystemAudio.Property.volume.mSelector)"), "新设备重绑失败")
    allow = false; let fb = SystemAudio(hal: hal); let rFB = reads; level = 0.42
    try check(fb.state().volume == 42 && reads > rFB, "监听失败应回退直读")

    let lock = NSLock(); var events: [(CGKeyCode, Bool)] = []
    let tapCtrl = DouyinController(configStore: ConfigStore(ephemeralForSmokeTest: true), isDryRunSmokeTest: true) { c, d, _ in lock.withLock { events.append((c, d)) }; return true }
    let t0 = DispatchTime.now().uptimeNanoseconds, r1 = tapCtrl.handleAction(payload: ["action": "next"])
    try check(r1.ok && Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000.0 < 5_000 && lock.withLock({ events.count == 1 && events[0] == (125, true) }), "应立刻 keyDown 返回")
    try check(waitUntil(0.1) { lock.withLock { events.count == 2 && events[1] == (125, false) } }, "12ms 后应异步 keyUp")
    lock.withLock { events.removeAll() }
    for act in ["next", "prev", "like"] { try check(tapCtrl.handleAction(payload: ["action": act]).ok, "连发失败"); Thread.sleep(forTimeInterval: 0.001) }
    try check(waitUntil(0.1) { lock.withLock { events.count == 6 } }, "连发应产生 6 事件"); Thread.sleep(forTimeInterval: 0.03)
    let seq = lock.withLock { events }, exp: [(CGKeyCode, Bool)] = [(125, true), (125, false), (126, true), (126, false), (6, true), (6, false)]
    try check(seq.count == exp.count && zip(seq, exp).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }, "连发按键必须严格有序且不重复")
}

private func checkFeedSettlingAndRevisions() throws {
    let timing = FeedSettler.Timing(firstDelay: 0.05, recheckInterval: 0.03, maxReadings: 4), pid: pid_t = 4242
    let a = DouyinFeedReading(state: .recommend, seriesTitle: "合集甲"), b = DouyinFeedReading(state: .recommend, seriesTitle: "合集乙"), bare = DouyinFeedReading(state: .recommend, seriesTitle: nil)
    var st = FeedSettler(timing: timing), flap = FeedSettler(timing: timing)
    try check(st.accept(a) == .recheck(after: 0.03) && st.accept(b) == .recheck(after: 0.03) && st.accept(b) == .settled(b), "稳定判定失败")
    let fv = [a, b, a, b].map { flap.accept($0) }; try check(fv.last == .gaveUp(b) && fv.dropLast().allSatisfy { $0 == .recheck(after: 0.03) }, "上限放弃失败")

    let lock = NSLock(); var script: [DouyinFeedReading] = [], last = a, probes = 0
    let play = { (r: [DouyinFeedReading]) in lock.withLock { script = r } }
    let probe: (pid_t?, Bool) -> DouyinFeedReading = { _, _ in lock.withLock { probes += 1; if !script.isEmpty { last = script.removeFirst() }; return last } }
    let mkCtrl = { (p: @escaping (pid_t?, Bool) -> DouyinFeedReading, s: SeriesControls?) in
        DouyinController(configStore: ConfigStore(ephemeralForSmokeTest: true), isDryRunSmokeTest: true, dryRunSeries: s, dryRunFeed: DryRunFeed(pid: pid, probe: p, timing: timing))
    }
    let ctrl = mkCtrl(probe, nil), title = { ctrl.cachedFeedStateNonBlocking(for: pid, trusted: true).seriesTitle }
    ctrl.refreshFeedStateAsync(for: pid, trusted: true); try check(waitUntil(1) { title() == "合集甲" }, "基线失败")
    let p0 = lock.withLock { probes }; ctrl.refreshFeedStateAsync(for: pid, trusted: true); Thread.sleep(forTimeInterval: 0.05); try check(lock.withLock { probes } == p0, "新鲜跳过失败")
    play([a, b, b]); let p1 = lock.withLock { probes }, r0 = ctrl.currentStatusRevision
    try check(ctrl.handleAction(payload: ["action": "next"]).ok && title() == nil && ctrl.currentStatusRevision > r0, "划走清合集失败")
    let r1 = ctrl.currentStatusRevision; for _ in 0..<5 { ctrl.refreshFeedStateAsync(for: pid, trusted: true) }; Thread.sleep(forTimeInterval: 0.01); try check(lock.withLock { probes } == p1, "过渡不应探测")
    var seen = Set<String>(); try check(waitUntil(2) { if let t = title() { seen.insert(t) }; return title() == "合集乙" } && !seen.contains("合集甲") && lock.withLock { probes } - p1 == 3 && ctrl.currentStatusRevision > r1, "稳定探测失败")
    play([bare, bare]); let p2 = lock.withLock { probes }; _ = ctrl.handleAction(payload: ["action": "next"]); _ = ctrl.handleAction(payload: ["action": "prev"])
    try check(waitUntil(2) { lock.withLock { probes } - p2 == 2 && title() == nil }, "连续划动失败"); Thread.sleep(forTimeInterval: 0.15); try check(lock.withLock { probes } - p2 == 2, "旧探测泄漏")
    play([a, a]); let p3 = lock.withLock { probes }; _ = ctrl.handleAction(payload: ["action": "next"]); _ = ctrl.handleAction(payload: ["action": "launch_douyin"]); Thread.sleep(forTimeInterval: 0.3); try check(lock.withLock { probes } == p3, "开刷取代失败")

    var sp = 0, ss = [a, a], sl = b
    let sCtrl = mkCtrl({ _, _ in lock.withLock { sp += 1; if !ss.isEmpty { sl = ss.removeFirst() }; return sl } }, SmokeSeriesPanel())
    try check(sCtrl.handleAction(payload: ["action": "series_open"]).ok, "series_open 失败"); Thread.sleep(forTimeInterval: 0.2); try check(lock.withLock { sp } == 0, "打开选集不应探测")
    try check(sCtrl.handleAction(payload: ["action": "series_next"]).ok, "series_next 失败"); sCtrl.refreshFeedStateAsync(for: pid, trusted: true); Thread.sleep(forTimeInterval: 0.01)
    try check(lock.withLock { sp } == 0 && waitUntil(2) { lock.withLock { sp } == 2 && sCtrl.cachedFeedStateNonBlocking(for: pid, trusted: true).seriesTitle == "合集甲" }, "合集切集稳定失败")

    let churn = mkCtrl(probe, nil); play([a, b, a, b]); let p4 = lock.withLock { probes }; _ = churn.handleAction(payload: ["action": "prev"])
    try check(waitUntil(2) { lock.withLock { probes } - p4 == 4 }, "上限未满"); Thread.sleep(forTimeInterval: 0.05)
    try check(churn.cachedFeedStateNonBlocking(for: pid, trusted: true).seriesTitle == "合集乙", "未交出最后读数")
    let p5 = lock.withLock { probes }; churn.refreshFeedStateAsync(for: pid, trusted: true); try check(waitUntil(1) { lock.withLock { probes } > p5 }, "未稳定不应缓存")

    let rc = DouyinController(configStore: ConfigStore(ephemeralForSmokeTest: true), isDryRunSmokeTest: true), future = Date().addingTimeInterval(120)
    var wakes = 0; rc.onStatusRevisionAdvance = { wakes += 1 }
    try check(rc.currentStatusRevision > 1_600_000_000_000, "修订号起点错误")
    rc.observeHost(app: nil, trusted: true); let rs = rc.currentStatusRevision; rc.observeHost(app: nil, trusted: true); try check(rc.currentStatusRevision == rs, "未变不应前进")
    rc.observeHost(app: nil, trusted: false); try check(rc.currentStatusRevision > rs, "授权变应前进")
    let rb = rc.currentStatusRevision, g1 = rc.startSleepTimer(seconds: 300), rStart = rc.currentStatusRevision
    for _ in 0..<3 { _ = rc.sleepTimerDidFire(generation: g1, at: Date()) }
    rc.cancelSleepTimer(); let rCanc = rc.currentStatusRevision, g2 = rc.startSleepTimer(seconds: 300), r2 = rc.currentStatusRevision
    _ = rc.sleepTimerDidFire(generation: g2, at: Date().addingTimeInterval(900))
    rc.recordClientHeartbeat(); rc.recordRemoteAction("点赞"); let rAct = rc.currentStatusRevision; rc.recordClientHeartbeat(); rc.recordRemoteAction("点赞")
    try check(rStart > rb && rCanc > rStart && r2 > rCanc && rc.currentStatusRevision > r2 && wakes > 0 && rc.currentStatusRevision == rAct && !rc.remoteActivity().clientConnected(at: future), "修订号规则失败")
    rc.beginHeldClientRequest(); try check(rc.remoteActivity().clientConnected(at: future), "挂起在线错误")
    rc.endHeldClientRequest(); try check(!rc.remoteActivity().clientConnected(at: future), "结束挂起错误")
}

private func checkLongPollingAndKeepAlive(server: HttpServer, controller: DouyinController, port: Int, token: String) throws {
    let auth = ["X-Auth-Token": token], future = Date().addingTimeInterval(120), rev = { (r: HTTPResp?) in (r?.json?["rev"] as? NSNumber)?.uint64Value }
    func getStatus(_ q: String, h: [String: String]? = nil) throws -> (HTTPResp, TimeInterval) {
        let t0 = Date(); return (try RawHTTPConnection.request(port: port, path: "/api/status\(q)", headers: h ?? auth), Date().timeIntervalSince(t0))
    }
    let (plain, pDt) = try getStatus(""); guard let cur = rev(plain) else { throw NSError(domain: "SmokeTest", code: 4, userInfo: [NSLocalizedDescriptionKey: "缺 rev"]) }
    try check(plain.statusCode == 200 && pDt < 0.5 && server.heldRequestCount == 0, "普通请求失败")
    for q in ["?wait=5", "?rev=1", "?wait=abc&rev=1", "?wait=0&rev=\(cur)", "?wait=-3&rev=\(cur)", "?wait=5&rev=x"] {
        let (r, dt) = try getStatus(q); try check(r.statusCode == 200 && dt < 0.5 && server.heldRequestCount == 0, "无效参数: \(q)")
    }
    let (beh, bDt) = try getStatus("?wait=10&rev=\(cur - 1)"), (den, dDt) = try getStatus("?wait=10&rev=\(cur)", h: [:])
    try check(bDt < 0.5 && rev(beh) == cur && den.statusCode == 401 && dDt < 0.5 && server.heldRequestCount == 0, "落后或未授权长轮询失败")

    var held: (HTTPResp, TimeInterval)?; let sem = DispatchSemaphore(value: 0)
    DispatchQueue.global().async { held = try? getStatus("?wait=10&rev=\(cur)"); sem.signal() }
    try check(waitUntil(2) { server.heldRequestCount == 1 } && sem.wait(timeout: .now() + 0.3) == .timedOut && controller.remoteActivity().clientConnected(at: future), "长轮询挂起失败")
    controller.startSleepTimer(seconds: 600)
    try check(sem.wait(timeout: .now() + 2) == .success && held?.0.statusCode == 200 && (rev(held?.0) ?? 0) > cur && held?.0.json?["sleepTimerTotalSec"] as? Int == 600 &&
              (held?.1 ?? 9) < 1.5 && waitUntil(1) { server.heldRequestCount == 0 } && !controller.remoteActivity().clientConnected(at: future), "唤醒失败")
    controller.cancelSleepTimer()

    let latest = rev(try getStatus("").0) ?? cur, (toR, toDt) = try getStatus("?wait=1&rev=\(latest)")
    try check(toDt >= 0.9 && toDt < 2.5 && rev(toR) == latest && waitUntil(1) { server.heldRequestCount == 0 }, "超时返回失败")
    let rawHold = "GET /api/status?wait=20&rev=\(latest) HTTP/1.1\r\nHost: x\r\nX-Auth-Token: \(token)\r\n\r\n"
    let leaver = try RawHTTPConnection(port: port); leaver.send(rawHold)
    try check(waitUntil(2) { server.heldRequestCount == 1 }, "原始挂起失败"); leaver.close()
    try check(waitUntil(2) { server.heldRequestCount == 0 } && !controller.remoteActivity().clientConnected(at: future), "断连清理失败")
    var crowd: [RawHTTPConnection] = []
    for i in 0...HttpServer.maxHeldRequests {
        let c = try RawHTTPConnection(port: port); c.send(rawHold); crowd.append(c)
        try check(waitUntil(2) { server.heldRequestCount == min(i + 1, HttpServer.maxHeldRequests) }, "上限错误")
    }
    let ev = crowd[0].readResponse(timeout: 1)
    try check(ev?.statusCode == 200 && rev(ev) == latest && crowd[1].readResponse(timeout: 0.2) == nil && server.heldRequestCount == HttpServer.maxHeldRequests, "挤出最老失败")
    crowd.forEach { $0.close() }; try check(waitUntil(2) { server.heldRequestCount == 0 }, "清零失败")

    let actReq = { (n: String, t: String) in let b = "{\"action\":\"\(n)\"}"; return "POST /api/action?t=\(t) HTTP/1.1\r\nHost: x\r\nContent-Type: text/plain;charset=UTF-8\r\nContent-Length: \(b.utf8.count)\r\n\r\n\(b)" }
    let stReq = { (q: String, c: String?) in "GET /api/status?t=\(token)\(q) HTTP/1.1\r\nHost: x\r\n" + (c.map { "Connection: \($0)\r\n" } ?? "") + "\r\n" }
    let kept = { (r: HTTPResp?) in r?.headers["connection"] == "keep-alive" && r?.headers["keep-alive"] == "timeout=\(Int(HttpServer.idleTimeout))" }
    let before = server.acceptedConnectionCount, phone = try RawHTTPConnection(port: port)
    for (n, lbl) in [("next", "上滑 · 下一条"), ("fullscreen", "全屏"), ("next", "上滑 · 下一条")] {
        phone.send(actReq(n, token)); let r = phone.readResponse(timeout: 2)
        try check(r?.statusCode == 200 && r?.json?["ok"] as? Bool == true && kept(r) && r?.headers["access-control-allow-origin"] == "*" && controller.remoteActivity().actionLabel == lbl, "Keep-Alive 动作失败")
        phone.send(stReq("", nil)); let p = phone.readResponse(timeout: 2); try check(p?.statusCode == 200 && rev(p) != nil && kept(p), "Keep-Alive 状态失败")
    }
    phone.send(actReq("next", token) + stReq("", nil)); try check(phone.readResponse(timeout: 2)?.json?["ok"] as? Bool == true && rev(phone.readResponse(timeout: 2)) != nil, "粘包失败")
    let split = actReq("fullscreen", token), cut = split.index(split.endIndex, offsetBy: -6)
    phone.send(String(split[..<cut])); try check(phone.readResponse(timeout: 0.2) == nil, "半包不应响应")
    phone.send(String(split[cut...])); try check(phone.readResponse(timeout: 2)?.json?["ok"] as? Bool == true, "分片失败")
    phone.send(actReq("next", "00000000000000000000000000000000")); try check(phone.readResponse(timeout: 2)?.statusCode == 401, "错 token 应 401")
    phone.send("HEAD /api/status HTTP/1.1\r\nHost: x\r\n\r\n" + stReq("", nil))
    let hd = phone.readResponse(timeout: 2, headOnly: true), ah = phone.readResponse(timeout: 2)
    try check(hd?.statusCode == 401 && kept(hd) && ah?.statusCode == 200 && rev(ah) != nil, "HEAD 401 守卫失败")
    phone.send(String(repeating: stReq("", nil), count: 140) + "HEAD / HTTP/1.1\r\nHost: x\r\n\r\n" + stReq("", nil))
    for _ in 0..<140 { try check(phone.readResponse(timeout: 3)?.statusCode == 200, "长流水线游标失败") }
    let hr = phone.readResponse(timeout: 2, headOnly: true), ar = phone.readResponse(timeout: 2)
    try check(hr?.statusCode == 200 && (hr?.headers["content-length"].flatMap(Int.init) ?? 0) > 0 && hr?.body.isEmpty == true && ar?.statusCode == 200, "HEAD / 静态缓存失败")
    phone.send(stReq("", nil)); let cr = rev(phone.readResponse(timeout: 2)) ?? 0; phone.send(stReq("&wait=10&rev=\(cr)", nil))
    try check(waitUntil(2) { server.heldRequestCount == 1 } && phone.readResponse(timeout: 0.3) == nil, "同连接长轮询失败")
    controller.startSleepTimer(seconds: 600); let wk = phone.readResponse(timeout: 2); controller.cancelSleepTimer()
    try check(wk?.statusCode == 200 && (rev(wk) ?? 0) > cr && kept(wk) && waitUntil(1) { server.heldRequestCount == 0 }, "同连接唤醒失败")
    phone.send(actReq("next", token)); try check(phone.readResponse(timeout: 2)?.json?["ok"] as? Bool == true && server.acceptedConnectionCount == before + 1, "连接复用计数错")
    phone.send(stReq("", "close")); let bye = phone.readResponse(timeout: 2)
    try check(bye?.statusCode == 200 && bye?.headers["connection"] == "close" && bye?.headers["keep-alive"] == nil && phone.closesWithoutMore(timeout: 1), "close 失败")
    let leg = try RawHTTPConnection(port: port); leg.send("GET /api/status?t=\(token) HTTP/1.0\r\nHost: x\r\n\r\n"); let lr = leg.readResponse(timeout: 2)
    try check(lr?.statusCode == 200 && lr?.headers["connection"] == "close" && leg.closesWithoutMore(timeout: 1), "HTTP/1.0 失败")
}

private func checkStabilityAndDesktopPolish(liveServerPort: Int, controller: DouyinController) throws {
    // 1. 2.0x speed hold lifecycle guards: action interrupt, focus loss, system rest, shutdown, client disconnect, network switch.
    let keyLock = NSLock(); var recordedKeys: [(CGKeyCode, Bool)] = []
    func drainKeys() -> [(CGKeyCode, Bool)] { keyLock.withLock { defer { recordedKeys.removeAll() }; return recordedKeys } }
    let speedCfg = ConfigStore(ephemeralForSmokeTest: true)
    let speedCtrl = DouyinController(configStore: speedCfg, isDryRunSmokeTest: true) { code, down, _ in
        keyLock.withLock { recordedKeys.append((code, down)) }; return true
    }
    try check(speedCtrl.handleAction(payload: ["action": "speed_down"]).ok && speedCtrl.isSpeedHolding &&
              drainKeys().elementsEqual([(124, true)], by: ==), "speed_down 应进入按住态")
    try check(speedCtrl.handleAction(payload: ["action": "like"]).ok && !speedCtrl.isSpeedHolding &&
              waitUntil(0.1) { keyLock.withLock { recordedKeys.count == 3 } }, "其他按键应先释放倍速")
    let interruptSeq = drainKeys()
    try check(interruptSeq.count == 3 && interruptSeq[0] == (124, false) && interruptSeq[1] == (6, true) && interruptSeq[2] == (6, false), "打断顺序错误")

    try check(speedCtrl.handleAction(payload: ["action": "speed_down"]).ok && speedCtrl.isSpeedHolding, "二次倍速失败")
    _ = drainKeys(); speedCtrl.observeHost(app: nil, trusted: true)
    try check(waitUntil(0.5) { !speedCtrl.isSpeedHolding } && drainKeys().elementsEqual([(124, false)], by: ==), "失焦/退出未释放倍速")

    try check(speedCtrl.handleAction(payload: ["action": "speed_down"]).ok && speedCtrl.isSpeedHolding, "三次倍速失败")
    _ = drainKeys(); _ = speedCtrl.handleSystemRestEvent()
    try check(waitUntil(0.5) { !speedCtrl.isSpeedHolding } && drainKeys().elementsEqual([(124, false)], by: ==), "系统休眠未释放倍速")

    try check(speedCtrl.handleAction(payload: ["action": "speed_down"]).ok && speedCtrl.isSpeedHolding, "四次倍速失败")
    _ = drainKeys(); speedCtrl.shutdown()
    try check(!speedCtrl.isSpeedHolding && drainKeys().elementsEqual([(124, false)], by: ==), "退出躺刷未同步释放倍速")

    let speedSrv = HttpServer(configStore: speedCfg, controller: speedCtrl, enableBonjour: false)
    let spPort = try speedSrv.start(port: 0, timeoutSec: 5.0); defer { speedSrv.stop() }
    let spTok = speedCfg.token
    let spClient = try RawHTTPConnection(port: spPort)
    let holdBody = "{\"action\":\"speed_down\"}"
    spClient.send("POST /api/action?t=\(spTok) HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: \(holdBody.utf8.count)\r\n\r\n\(holdBody)")
    try check(spClient.readResponse(timeout: 2)?.json?["ok"] as? Bool == true && speedCtrl.isSpeedHolding, "Keep-Alive 倍速启动失败")
    _ = drainKeys(); spClient.close()
    try check(waitUntil(1.0) { !speedCtrl.isSpeedHolding } && drainKeys().elementsEqual([(124, false)], by: ==), "客户端全断连未释放倍速")

    let rev0 = speedCtrl.currentStatusRevision
    let netClient = try RawHTTPConnection(port: spPort)
    netClient.send("GET /api/status?t=\(spTok)&wait=20&rev=\(rev0) HTTP/1.1\r\nHost: x\r\n\r\n")
    try check(waitUntil(1.5) { speedSrv.heldRequestCount == 1 } && speedCtrl.remoteActivity().clientConnected(at: Date().addingTimeInterval(60)), "网络切换前挂起失败")
    speedCtrl.handleLANAddressChange(to: "192.168.99.8")
    let netResp = netClient.readResponse(timeout: 2)
    try check(speedCtrl.currentStatusRevision > rev0 && waitUntil(1.0) { speedSrv.heldRequestCount == 0 } &&
              netResp?.statusCode == 200 && netResp?.headers["connection"] == "close" &&
              !speedCtrl.remoteActivity().clientConnected(), "切换网络应递增修订号并优雅断开旧网段挂起连接")
    netClient.close()

    // 2. Sleep timer cancellation on system sleep/lock and monotonic wake drift guard.
    let t0 = Date(), m0: UInt64 = 10_000_000_000_000
    let gRest = speedCtrl.startSleepTimer(seconds: 300, now: t0, uptimeNs: m0)
    try check(speedCtrl.sleepTimerSnapshot(uptimeNs: m0 + 5_000_000_000).remainingSec == 295 && speedCtrl.handleSystemRestEvent(uptimeNs: m0 + 6_000_000_000), "系统休眠应取消激活定时")
    let revAfterRest = speedCtrl.currentStatusRevision
    try check(speedCtrl.sleepTimerSnapshot(uptimeNs: m0 + 7_000_000_000).totalSec == 0 &&
              !speedCtrl.sleepTimerDidFire(generation: gRest, at: t0.addingTimeInterval(400), uptimeNs: m0 + 400_000_000_000) &&
              !speedCtrl.handleSystemRestEvent(uptimeNs: m0 + 8_000_000_000) && speedCtrl.currentStatusRevision == revAfterRest, "无激活定时不应误递增代际")

    let gWake = speedCtrl.startSleepTimer(seconds: 300, now: t0, uptimeNs: m0 + 20_000_000_000)
    try check(!speedCtrl.sleepTimerDidFire(generation: gWake, at: t0.addingTimeInterval(28_800), uptimeNs: m0 + 140_000_000_000) &&
              speedCtrl.sleepTimerSnapshot(uptimeNs: m0 + 140_000_000_000).totalSec == 0, "掀盖唤醒跨夜漂移必须取消过期定时")

    let gOverdue = speedCtrl.startSleepTimer(seconds: 300, now: t0, uptimeNs: m0 + 200_000_000_000)
    try check(!speedCtrl.sleepTimerDidFire(generation: gOverdue, at: t0.addingTimeInterval(330), uptimeNs: m0 + 530_000_000_000) &&
              speedCtrl.sleepTimerSnapshot(uptimeNs: m0 + 530_000_000_000).totalSec == 0, "超期补触发必须拦截")

    // 3. Bluetooth delayed volume capability recovery, non-quit sleep playback/mute restoration, and HDMI fallback.
    var btDev = AudioHAL.Output(id: 77, name: "AirPods Pro", volumeAdjustable: false, hasMute: false)
    var btLevel: Float32 = 0.65, btMuted = false, btChanges = 0
    let btHAL = AudioHAL(
        defaultOutput: { btDev },
        readState: { out in (out.volumeAdjustable ? btLevel : nil, out.hasMute ? btMuted : btLevel == 0) },
        writeVolume: { v, _ in btLevel = v; return true },
        writeMute: { m, _ in btMuted = m; return true },
        setListener: { _, _, _, _, _ in true }
    )
    let btAudio = SystemAudio(hal: btHAL, reprobeDelays: [0.015, 0.045])
    btAudio.startMonitoring { btChanges += 1 }
    try check(!btAudio.state().volumeAdjustable && btAudio.state().volume == nil, "蓝牙切入初态应不可调")
    btDev = AudioHAL.Output(id: 77, name: "AirPods Pro", volumeAdjustable: true, hasMute: true)
    try check(waitUntil(0.5) { btAudio.state().volumeAdjustable && btAudio.state().volume == 65 } && btChanges >= 1, "蓝牙音量能力延迟就绪未恢复")

    let vpWin = CGRect(x: 0, y: 0, width: 1280, height: 800)
    let pausedTree = grp([grp([], cls: ["xgplayer-paused"], f: vpWin)], id: "sliderVideo", f: vpWin)
    let playingTree = grp([grp([], cls: ["xgplayer-playing"], f: vpWin)], id: "sliderVideo", f: vpWin)
    let zeroCardRect = CGRect(x: 0, y: 800, width: 1280, height: 0)
    let preloadPausedSlide = grp([grp([grp([], cls: ["xgplayer-paused"], f: zeroCardRect)], id: "sliderVideo", cls: ["sliderVideo"], f: zeroCardRect)],
                                 cls: ["dySwiperSlide", "page-recommend-container"], f: zeroCardRect)
    let activePlayingSlide = grp([grp([grp([], cls: ["xgplayer-playing"], f: vpWin)], id: "sliderVideo", cls: ["sliderVideo"], f: vpWin)],
                                 cls: ["dySwiperSlide", "page-recommend-container"], f: vpWin)
    let partialPausedRect = CGRect(x: 0, y: 0, width: 1280, height: 180)
    let mainPlayingRect = CGRect(x: 0, y: 180, width: 1280, height: 620)
    let partialPausedSlide = grp([grp([grp([], cls: ["xgplayer-paused"], f: partialPausedRect)], id: "sliderVideo", cls: ["sliderVideo"], f: partialPausedRect)],
                                 cls: ["dySwiperSlide", "page-recommend-container"], f: partialPausedRect)
    let mainPlayingSlide = grp([grp([grp([], cls: ["xgplayer-playing"], f: mainPlayingRect)], id: "sliderVideo", cls: ["sliderVideo"], f: mainPlayingRect)],
                               cls: ["dySwiperSlide", "page-recommend-container"], f: mainPlayingRect)
    let slideListWithPreload = grp([grp([preloadPausedSlide, activePlayingSlide])], id: "slidelist", cls: ["slidelist", "recommend-slidelist"], f: vpWin)
    let slideListWithTransition = grp([grp([partialPausedSlide, mainPlayingSlide, preloadPausedSlide])], id: "slidelist", cls: ["slidelist", "recommend-slidelist"], f: vpWin)
    let slideListPreloadOnly = grp([grp([preloadPausedSlide])], id: "slidelist", cls: ["slidelist", "recommend-slidelist"], f: vpWin)
    try check(DouyinController.classifyPlayerPlaybackState(in: pausedTree, windowFrame: vpWin) == .paused &&
              DouyinController.classifyPlayerPlaybackState(in: playingTree, windowFrame: vpWin) == .playing &&
              DouyinController.classifyPlayerPlaybackState(in: slideListWithPreload, windowFrame: vpWin) == .playing &&
              DouyinController.classifyPlayerPlaybackState(in: slideListWithTransition, windowFrame: vpWin) == .playing &&
              DouyinController.classifyPlayerPlaybackState(in: slideListPreloadOnly, windowFrame: vpWin) == .unknown, "播放器暂停/播放态识别失败")

    var spkDev = AudioHAL.Output(id: 88, name: "Built-in", volumeAdjustable: true, hasMute: true)
    var spkLevel: Float32 = 0.5, spkMuted = false, douyinPlaying = false
    let spkHAL = AudioHAL(
        defaultOutput: { spkDev },
        readState: { out in (out.volumeAdjustable ? spkLevel : nil, out.hasMute ? spkMuted : false) },
        writeVolume: { v, _ in spkLevel = v; return true },
        writeMute: { m, _ in spkMuted = m; return true },
        setListener: { _, _, _, _, _ in true },
        isProcessOutputRunning: { _, _ in douyinPlaying }
    )
    var audioKeys: [(CGKeyCode, Bool)] = []
    let spkAudio = SystemAudio(hal: spkHAL, reprobeDelays: [])
    let muteCtrl = DouyinController(configStore: ConfigStore(ephemeralForSmokeTest: true), isDryRunSmokeTest: true, systemAudio: spkAudio) { c, d, _ in
        keyLock.withLock { audioKeys.append((c, d)) }; return true
    }
    func takeAudioKeys() -> [(CGKeyCode, Bool)] { keyLock.withLock { defer { audioKeys.removeAll() }; return audioKeys } }

    douyinPlaying = false
    try check(muteCtrl.handleSleep(payload: ["mode": "now", "quitDouyin": false]).ok &&
              !takeAudioKeys().contains(where: { $0.0 == 49 }) && spkAudio.state().muted, "已暂停时收工绝不能盲按空格")
    muteCtrl.handleSystemWakeEvent(unlocked: true)
    try check(!spkAudio.state().muted, "解锁后应自动恢复收工前的非静音状态")

    douyinPlaying = true
    try check(muteCtrl.handleSleep(payload: ["mode": "now", "quitDouyin": false]).ok &&
              takeAudioKeys().contains(where: { $0.0 == 49 && $0.1 }) && spkAudio.state().muted, "播放中收工应暂停并系统静音")
    douyinPlaying = false
    try check(muteCtrl.handleAction(payload: ["action": "next"]).ok && !spkAudio.state().muted, "主动操作抖音应自动解除收工静音")
    _ = waitUntil(0.1) { keyLock.withLock { audioKeys.count >= 2 } }; _ = takeAudioKeys()

    _ = spkAudio.setMuted(true)
    try check(muteCtrl.handleSleep(payload: ["mode": "now", "quitDouyin": false]).ok && spkAudio.state().muted, "原本已静音收工失败")
    muteCtrl.handleSystemWakeEvent(unlocked: true)
    _ = muteCtrl.handleAction(payload: ["action": "play_pause"])
    try check(spkAudio.state().muted, "用户手动静音不应被收工恢复误解除")
    _ = waitUntil(0.1) { keyLock.withLock { audioKeys.count >= 2 } }; _ = takeAudioKeys()

    spkDev = AudioHAL.Output(id: 89, name: "LG HDMI", volumeAdjustable: false, hasMute: false)
    let hdmiAudio = SystemAudio(hal: spkHAL, reprobeDelays: [])
    let hdmiCtrl = DouyinController(configStore: ConfigStore(ephemeralForSmokeTest: true), isDryRunSmokeTest: true, systemAudio: hdmiAudio) { c, d, _ in
        keyLock.withLock { audioKeys.append((c, d)) }; return true
    }
    try check(hdmiCtrl.handleAction(payload: ["action": "volume_up"]).ok &&
              takeAudioKeys().contains(where: { $0.0 == 24 && $0.1 }), "HDMI 音量+应回退 Shift+=")
    try check(hdmiCtrl.handleAction(payload: ["action": "volume_down"]).ok &&
              takeAudioKeys().contains(where: { $0.0 == 27 && $0.1 }), "HDMI 音量-应回退 Shift+-")
    douyinPlaying = false
    try check(hdmiCtrl.handleSleep(payload: ["mode": "now", "quitDouyin": false]).ok, "HDMI 收工失败")
    let duckDownCount = takeAudioKeys().filter { $0.0 == 27 && $0.1 }.count
    try check(duckDownCount > 0, "HDMI 收工应回退应用内降音")
    try check(hdmiCtrl.handleAction(payload: ["action": "play_pause"]).ok, "HDMI 恢复操作失败")
    _ = waitUntil(0.1) { keyLock.withLock { audioKeys.contains { $0.0 == 49 && !$0.1 } } }
    let restoreUpCount = takeAudioKeys().filter { $0.0 == 24 && $0.1 }.count
    try check(restoreUpCount == duckDownCount, "HDMI 再次操作应闭环恢复应用内音量步数")

    // 4. Input focus escape before letter/space hotkeys & external display fullscreen guard.
    for role in ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"] {
        try check(DouyinController.isTextInputFocusChain([(role: role, subrole: nil, editable: false)]), "\(role) 应识别为输入框")
    }
    try check(DouyinController.isTextInputFocusChain([(role: "AXStaticText", subrole: nil, editable: false), (role: "AXGroup", subrole: nil, editable: false), (role: "AXTextArea", subrole: nil, editable: false)]) &&
              DouyinController.isTextInputFocusChain([(role: "AXGroup", subrole: "AXSearchField", editable: false)]) &&
              !DouyinController.isTextInputFocusChain([(role: "AXWebArea", subrole: nil, editable: false)]), "嵌套输入焦点链识别失败")

    var inInput = true, focusLog: [String] = []
    let focusCtrl = DouyinController(
        configStore: ConfigStore(ephemeralForSmokeTest: true), isDryRunSmokeTest: true,
        focusInspector: .init(isTextInputFocused: { inInput }, escapeFocus: { keyLock.withLock { focusLog.append("escape") }; inInput = false }),
        keyEventSink: { c, d, _ in if d { keyLock.withLock { focusLog.append("key:\(c)") } }; return true }
    )
    for (act, code) in [("like", 6), ("comment", 7), ("favorite", 8), ("fullscreen", 4), ("clear_screen", 38), ("web_fullscreen", 16), ("play_pause", 49)] as [(String, CGKeyCode)] {
        inInput = true; keyLock.withLock { focusLog.removeAll() }
        try check(focusCtrl.handleAction(payload: ["action": act]).ok, "\(act) 焦点逃逸动作失败")
        let snapLog = keyLock.withLock { focusLog }
        try check(snapLog == ["escape", "key:\(code)"], "\(act) 应先脱离输入框再发快捷键")
    }
    inInput = false; keyLock.withLock { focusLog.removeAll() }
    try check(focusCtrl.handleAction(payload: ["action": "like"]).ok && keyLock.withLock({ focusLog }) == ["key:6"], "非输入焦点不应触发逃逸")

    let builtin = DouyinController.DisplayDescriptor(id: 1, builtin: true, main: true, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982))
    let badTiny = DouyinController.DisplayDescriptor(id: 2, builtin: false, main: false, bounds: CGRect(x: 1512, y: 0, width: 320, height: 240))
    let badSleep = DouyinController.DisplayDescriptor(id: 3, builtin: false, main: false, asleep: true, bounds: CGRect(x: 1512, y: 0, width: 3840, height: 2160))
    let badMirror = DouyinController.DisplayDescriptor(id: 4, builtin: false, main: false, mirrored: true, bounds: CGRect(x: 1512, y: 0, width: 3840, height: 2160))
    let tv4K = DouyinController.DisplayDescriptor(id: 5, builtin: false, main: false, bounds: CGRect(x: 1512, y: 0, width: 3840, height: 2160))
    try check(DouyinController.selectExternalDisplayPlacement(displays: [builtin, badTiny, badSleep, badMirror], windowFrame: CGRect(x: 100, y: 100, width: 1200, height: 800), isAXFullScreen: false).resizeTo == nil, "异常外接显示器不应投放")
    try check(DouyinController.selectExternalDisplayPlacement(displays: [builtin, tv4K], windowFrame: tv4K.bounds, isAXFullScreen: true).resizeTo == nil &&
              DouyinController.selectExternalDisplayPlacement(displays: [builtin, tv4K], windowFrame: tv4K.bounds, isAXFullScreen: false).resizeTo == nil &&
              DouyinController.selectExternalDisplayPlacement(displays: [builtin, tv4K], windowFrame: CGRect(x: 100, y: 100, width: 1200, height: 800), isAXFullScreen: false).resizeTo == CGRect(x: 1512, y: 28, width: 3840, height: 2132), "全屏保护与有效大屏定位失败")

    // 5. Same-name (`momo`) comment ID disambiguation & 120-episode virtual/long series viewport cropping.
    let cVP = CGRect(x: 900, y: 60, width: 540, height: 710)
    func momoRow(_ avatarURL: String, _ text: String, y: CGFloat) -> CommentNode {
        let av = CommentNode(role: "AXLink", text: "momo头像", children: [grp([img(avatarURL)])])
        let link = CommentNode(role: "AXLink", text: "momo", children: [txt("momo")])
        let content = grp([grp([grp([link])]), grp([txt(text)]), grp([txt("刚刚·广东")]), grp([txt("3"), btn("回复")])])
        return grp([grp([av]), content, btn("展开2条回复", cls: ["comment-reply-expand-btn"])], f: CGRect(x: 920, y: y, width: 490, height: 120))
    }
    let momoPanel = { (rows: [CommentNode]) in grp([grp([txt("全部评论(9)")]), grp(rows, cls: ["comment-mainContent"], f: cVP)], id: "merge-all-comment-container", f: cVP) }
    let cReader = CommentReader(deadline: .now() + 1)
    let diffSnap = try cReader.snapshot(panel: momoPanel([
        momoRow("https://p3-pc.douyinpic.com/aweme/100x100/aweme-avatar/u_alpha~tplv-100.webp?x-expires=1", "哈哈", y: 80),
        momoRow("https://p9-pc.douyinpic.com/aweme/100x100/aweme-avatar/u_beta~tplv-100.webp?x-expires=2", "哈哈", y: 220)
    ]), viewport: cVP)
    let rotatedSnap = try cReader.snapshot(panel: momoPanel([
        momoRow("https://p6-pc.douyinpic.com/aweme/100x100/aweme-avatar/u_alpha~tplv-200.jpeg?x-expires=999", "哈哈", y: 80)
    ]), viewport: cVP)
    try check(diffSnap.comments.count == 2 && diffSnap.comments[0].id != diffSnap.comments[1].id &&
              rotatedSnap.comments.first?.id == diffSnap.comments[0].id, "不同头像同名评论消歧或 CDN 路径稳定化失败")

    let defaultAv = "https://p3-pc.douyinpic.com/aweme-avatar/default_momo.png"
    let sameSnap = try cReader.snapshot(panel: momoPanel([
        momoRow(defaultAv, "沙发", y: 80), momoRow(defaultAv, "沙发", y: 220), momoRow(defaultAv, "沙发", y: 360)
    ]), viewport: cVP)
    let ids = sameSnap.comments.map(\.id)
    try check(Set(ids).count == 3 && CommentSelector(["id": ids[1]])?.unique(in: sameSnap.comments)?.id == ids[1] &&
              CommentSelector(["id": ids[2]])?.unique(in: sameSnap.comments)?.id == ids[2], "相同默认头像同名短评序号消歧失败")

    let placeholderRow = { (y: CGFloat) in grp([txt("加载占位")], f: CGRect(x: 920, y: y, width: 490, height: 48)) }
    let mixedSnap = try CommentReader(deadline: .now() + 1).snapshot(panel: momoPanel([
        placeholderRow(70),
        momoRow(defaultAv, "沙发", y: 130),
        placeholderRow(260),
        momoRow(defaultAv, "沙发", y: 320),
        placeholderRow(820),
        momoRow(defaultAv, "沙发", y: 1200)
    ]), viewport: cVP, seeking: CommentSelector(["id": ids[2]]))
    try check(mixedSnap.comments.map(\.id) == ids, "夹杂占位 AXGroup 时评论索引配对错位")

    try check(CommentReader.parseExplicitEpisodeNumber("第一百零八集") == 108 &&
              CommentReader.parseExplicitEpisodeNumber("EP09") == 9 &&
              CommentReader.parseExplicitEpisodeNumber("65集") == 65, "分集号解析失败")

    let sBounds = CGRect(x: 0, y: 0, width: 1600, height: 1000), sSide = CGRect(x: 1200, y: 0, width: 400, height: 1000), sListVP = CGRect(x: 1200, y: 120, width: 400, height: 640)
    let longRows = (1...120).map { i -> CommentNode in
        let y = CGFloat(120 + (i - 52) * 76)
        let f = CGRect(x: 1210, y: y, width: 380, height: 68)
        return grp([grp([img("https://example.com/\(i).jpg", "第\(i)集"), txt(i == 55 ? "播放中" : "02:10"),
                         CommentNode(role: "AXHeading", text: "第\(i)集")], id: "ep-\(i)", cls: i == 55 ? ["video-playing-item"] : [], press: true)],
                   cls: ["related-list-item-in-small-card"], f: f)
    }
    let makeSeriesWindow = { (rows: [CommentNode], total: String) -> CommentNode in
        let header: [CommentNode] = [
            CommentNode(role: "AXRadioButton", text: "合集", selected: true, pressable: true),
            CommentNode(role: "AXLink", text: "合集·百集短剧"), txt(total),
            CommentNode(role: "AXList", frame: sListVP, children: rows)
        ]
        let page = CommentNode(role: "AXWebArea", url: "https://www.douyin.com/?recommend=1", frame: sBounds,
                               children: [grp([grp(header, id: "relatedVideoCard", f: sSide)], id: "videoSideCard", f: sSide)])
        return CommentNode(role: "AXWindow", frame: sBounds, children: [page])
    }
    struct StaticSeriesControls: SeriesControls {
        let win: CommentNode
        func window() throws -> CommentNode { win }
        func press(_ node: CommentNode) throws {}
        func scroll(_ node: CommentNode, in viewport: CGRect, delta: Int32) throws {}
    }
    var longSnap = DouyinSeriesSnapshot()
    let tightReader = CommentReader(deadline: .now() + 1.0, limit: 260)
    try tightReader.performSeriesAction(.open, selector: nil, controls: StaticSeriesControls(win: makeSeriesWindow(longRows, "共120集")), result: &longSnap)
    try check(longSnap.open && longSnap.currentIndex == 55 && longSnap.hasNext && longSnap.episodes.count < 32 &&
              longSnap.episodes.contains(where: { $0.index == 55 && $0.playing }), "百集短剧按视口裁剪读取失败")

    final class ScrolledLongSeriesControls: SeriesControls {
        var playing = 55, pressed: [String] = []
        let makeWin: ([CommentNode], String) -> CommentNode
        init(makeWin: @escaping ([CommentNode], String) -> CommentNode) { self.makeWin = makeWin }
        func window() throws -> CommentNode {
            let rows = (1...120).map { i -> CommentNode in
                let y = CGFloat(120 + (i - 1) * 76)
                let f = CGRect(x: 1210, y: y, width: 380, height: 68)
                return grp([grp([img("https://example.com/\(i).jpg", "第\(i)集"), txt(i == playing ? "播放中" : "02:10"),
                                 CommentNode(role: "AXHeading", text: "第\(i)集")], id: "ep-\(i)", cls: i == playing ? ["video-playing-item"] : [], press: true)],
                           cls: ["related-list-item-in-small-card"], f: f)
            }
            return makeWin(rows, "共120集")
        }
        func press(_ node: CommentNode) throws {
            pressed.append(node.domID)
            if let idx = Int(node.domID.dropFirst(3)) { playing = idx }
        }
        func scroll(_ node: CommentNode, in viewport: CGRect, delta: Int32) throws {}
    }
    let scrolledControls = ScrolledLongSeriesControls(makeWin: makeSeriesWindow)
    var nextAfterScroll = DouyinSeriesSnapshot()
    try CommentReader(deadline: .now() + 1.5).performSeriesAction(.next, selector: nil, controls: scrolledControls, result: &nextAfterScroll)
    try check(nextAfterScroll.error == nil && nextAfterScroll.currentIndex == 56 && scrolledControls.pressed == ["ep-56"],
              "长合集滑离当前集后点下一集不应误报末集")

    let virtRows = (51...65).map { i -> CommentNode in
        grp([grp([img("https://example.com/\(i).jpg", "第\(i)集"), txt(i == 58 ? "播放中" : "01:45"),
                  CommentNode(role: "AXHeading", text: "第\(i)集")], id: "vep-\(i)", cls: i == 58 ? ["video-playing-item"] : [], press: true)],
            cls: ["related-list-item-in-small-card"])
    }
    var virtSnap = DouyinSeriesSnapshot()
    try CommentReader(deadline: .now() + 1.0).performSeriesAction(.open, selector: nil, controls: StaticSeriesControls(win: makeSeriesWindow(virtRows, "共120集")), result: &virtSnap)
    try check(virtSnap.open && virtSnap.episodes.first?.index == 51 && virtSnap.episodes.last?.index == 65 &&
              virtSnap.currentIndex == 58 && virtSnap.hasNext, "虚拟列表稳定集号锚定失败")

    // 6. Pairing offline/port-failure QR guard, auto-collapse on connect, and `--check` diagnostics.
    let uiCfg = ConfigStore(ephemeralForSmokeTest: true), uiCtrl = DouyinController(configStore: uiCfg, isDryRunSmokeTest: true)
    let vm = MainWindowViewModel(configStore: uiCfg, controller: uiCtrl, runningSignature: .adhoc, loadsLiveState: false)
    vm.commit { $0.pairingVisible = true; $0.serverRunning = true; $0.lanIP = "127.0.0.1" }
    try check(vm.state.qrCode == nil && !vm.state.canPairOverLAN && vm.state.isAdhocSigned, "127.0.0.1 断网时不应生成失效二维码")
    vm.commit { $0.lanIP = "192.168.1.23"; $0.serverRunning = false }
    try check(vm.state.qrCode == nil && !vm.state.canPairOverLAN, "端口未就绪时不应生成失效二维码")
    vm.commit { $0.serverRunning = true }
    try check(vm.state.qrCode != nil && vm.state.canPairOverLAN && vm.state.pairingVisible, "局域网与端口就绪后应生成二维码")
    uiCtrl.recordClientHeartbeat(); vm.refreshSnapshot()
    try check(vm.state.phoneConnected && !vm.state.pairingVisible, "手机扫码连上后应自动收起配对抽屉")

    let diag = controller.checkReportDictionary(port: liveServerPort)
    let webAssets = diag["webAssets"] as? [String: Any]
    try check(diag["portListening"] as? Bool == true && diag["portStatus"] as? String == "listening" &&
              ["signed", "adhoc", "unreadable"].contains(diag["codeSignature"] as? String ?? "") &&
              diag["loopbackOnly"] is Bool && (diag["networkWarning"] is String || diag["networkWarning"] is NSNull) &&
              diag["webAssetsComplete"] as? Bool == true && (webAssets?["files"] as? [String: Int])?.count == 3 &&
              diag["warnings"] is [String] && DouyinController.probeTCPPortStatus(0) == (false, "invalid_port"), "--check 诊断字段校验失败")
}

// MARK: - Smoke Test Entry

private func runSmokeTestMode() -> Never {
    let configStore = ConfigStore(ephemeralForSmokeTest: true), panel = SmokeSeriesPanel()
    let controller = DouyinController(configStore: configStore, isDryRunSmokeTest: true, dryRunSeries: panel)
    let server = HttpServer(configStore: configStore, controller: controller, enableBonjour: false)
    do {
        try checkLaunchHitsAndBatchAX(); try checkCommentsParsing(); try checkSeriesAndRecommendCards()
        try checkOTAAndGlassConfig(); try checkAudioCacheAndAsyncKeyTap(); try checkFeedSettlingAndRevisions()
        let ast = { (v: Int, m: Bool) in AudioState(volume: v, muted: m, volumeAdjustable: true, audioDevice: "Test") }
        try check(ast(100, true).applying(.step(6)) == (100, true) && ast(100, true).applying(.set(100)) == (100, true) &&
                  !ast(100, false).applying(.step(6)).unmutes && !ast(40, true).applying(.set(0)).unmutes, "音量解静音逻辑失败")

        let port = try server.start(port: 0, timeoutSec: 5.0); defer { controller.cancelSleepTimer(notify: false); server.stop() }
        let tok = configStore.token, auth = ["X-Auth-Token": tok], bad = ["X-Auth-Token": "00000000000000000000000000000000"]
        func call(_ m: String, _ p: String, h: [String: String]? = nil, b: [String: Any]? = nil) throws -> HTTPResp {
            try RawHTTPConnection.request(port: port, path: p, method: m, headers: h ?? auth, body: b)
        }
        func post(_ p: String, _ b: [String: Any]) throws -> [String: Any] {
            let r = try call("POST", p, b: b); try check(r.statusCode == 200, "POST \(p) 非 200"); return r.json ?? [:]
        }
        for (m, p, h, b) in [("GET", "/api/status", [:], nil), ("GET", "/api/comments", [:], nil), ("GET", "/api/series", [:], nil),
                             ("GET", "/api/status", bad, nil), ("GET", "/api/comments", bad, nil),
                             ("POST", "/api/action", [:], ["action": "comments_open"])] as [(String, String, [String: String], [String: Any]?)] {
            try check(try call(m, p, h: h, b: b).statusCode == 401, "\(m) \(p) 应 401")
        }
        try check(!controller.remoteActivity().clientConnected(), "未鉴权不应记心跳")

        let stResp = try call("GET", "/api/status"), st = stResp.json ?? [:], report = controller.checkReportDictionary()
        try check(stResp.statusCode == 200 && st["ok"] as? Bool == true && st["port"] as? Int == port &&
                  st["appVersion"] as? String == controller.appVersion && !controller.appVersion.isEmpty && report["appVersion"] as? String == controller.appVersion &&
                  st["host"] is String && st["ip"] is String && st["accessibility"] is Bool && st["douyinRunning"] is Bool && st["douyinFrontmost"] is Bool &&
                  st["hasSeries"] as? Bool == false && st["seriesTitle"] is NSNull &&
                  (st["douyinFeedState"] as? String).flatMap(DouyinFeedState.init(rawValue:)) != nil && st["douyinOpening"] as? Bool == false &&
                  st["douyinFeedError"] is NSNull && st["volumeAdjustable"] is Bool && st["sleepTimerRemainingSec"] as? Int == 0 &&
                  st["sleepTimerTotalSec"] as? Int == 0 && st["customSleepMinutes"] is NSNull && controller.remoteActivity().clientConnected(), "/api/status 字段失败")
        for (u, sl, exp) in [("https://www.douyin.com/?recommend=1", false, DouyinFeedState.recommend),
                             ("https://www.douyin.com/?recommend=1&from_nav=1", false, .recommend), ("https://www.douyin.com/jingxuan", false, .discover),
                             ("https://www.douyin.com/follow", false, .other), ("https://www.douyin.com/?recommend=10", false, .other),
                             ("about:blank", false, .unknown), (nil, false, .unknown), ("https://www.douyin.com/", true, .recommend)] as [(String?, Bool, DouyinFeedState)] {
            try check(DouyinController.classifyFeedState(urlString: u, hasSlideList: sl) == exp, "分类错误")
        }
        try check(DouyinController.verifiedDouyinVersions == ["8.8.1"] && DouyinController.isVerifiedDouyinVersion("8.8.1") &&
                  !DouyinController.isVerifiedDouyinVersion("8.8.2") && !DouyinController.isVerifiedDouyinVersion(nil), "版本表错误")
        for src in [st, report] {
            let v = src["douyinVersion"] as? String
            try check((v != nil || src["douyinVersion"] is NSNull) && src["douyinVersionVerified"] as? Bool == DouyinController.isVerifiedDouyinVersion(v) &&
                      (FileManager.default.fileExists(atPath: DouyinController.douyinAppPath) || v == nil), "版本字段错误")
        }

        func sleepPost(_ b: [String: Any]) throws -> (Bool, [String: Any]) { let r = try post("/api/sleep", b); return (r["ok"] as? Bool == true, r["status"] as? [String: Any] ?? [:]) }
        let (ok5, t5s) = try sleepPost(["mode": "timer", "minutes": 5, "quitDouyin": true])
        let (ok180, t180s) = try sleepPost(["mode": "timer", "minutes": 180]), (_, t30s) = try sleepPost(["mode": "timer", "minutes": 30])
        let (ok181, _) = try sleepPost(["mode": "timer", "minutes": 181]), (okHuge, hs) = try sleepPost(["mode": "timer", "minutes": 1e30, "quitDouyin": false])
        let (okCanc, cs) = try sleepPost(["mode": "cancel"])
        try check(ok5 && (1...300).contains(t5s["sleepTimerRemainingSec"] as? Int ?? 0) && t5s["sleepTimerTotalSec"] as? Int == 300 && t5s["customSleepMinutes"] as? Int == 5 &&
                  ok180 && t180s["sleepTimerTotalSec"] as? Int == 10_800 && t180s["customSleepMinutes"] as? Int == 180 &&
                  t30s["sleepTimerTotalSec"] as? Int == 1_800 && t30s["customSleepMinutes"] as? Int == 180 && !ok181 && !okHuge &&
                  hs["sleepAction"] as? String == "quit" && hs["sleepTimerTotalSec"] as? Int == 1_800 && hs["customSleepMinutes"] as? Int == 180 &&
                  okCanc && cs["sleepTimerRemainingSec"] as? Int == 0 && cs["sleepTimerTotalSec"] as? Int == 0 && controller.remoteActivity().actionLabel == "取消定时", "定时收工接口失败")
        let gOld = controller.startSleepTimer(seconds: 300), gNew = controller.startSleepTimer(seconds: 600), expAt = Date().addingTimeInterval(900)
        try check(!controller.sleepTimerDidFire(generation: gOld, at: expAt) && controller.sleepTimerSnapshot().totalSec == 600, "旧代际应忽略")
        controller.cancelSleepTimer(); try check(!controller.sleepTimerDidFire(generation: gNew, at: expAt) && controller.sleepTimerSnapshot().totalSec == 0, "取消应忽略")
        let gAct = controller.startSleepTimer(seconds: 300); try check(controller.sleepTimerDidFire(generation: gAct, at: expAt) && !controller.sleepTimerDidFire(generation: gAct, at: expAt), "单次触发失败")

        try checkLongPollingAndKeepAlive(server: server, controller: controller, port: port, token: tok)
        for p in ["/", "/manifest.webmanifest", "/icon.svg"] { try check(try call("GET", p, h: [:]).statusCode == 200, "静态资源 \(p) 失败") }
        try check(server.staticCacheEntryCount >= 3, "静态缓存未生效")

        for (a, l) in [("next", "上滑 · 下一条"), ("fullscreen", "全屏")] { try check((try post("/api/action", ["action": a]))["ok"] as? Bool == true && controller.remoteActivity().actionLabel == l, "\(a) 失败") }
        let cj = try call("GET", "/api/comments").json ?? [:]
        try check(cj["ok"] as? Bool == true && cj["open"] as? Bool == false && (cj["comments"] as? [Any])?.isEmpty == true && cj["totalText"] is NSNull && cj["error"] is NSNull, "/api/comments 失败")
        for (b, open, lbl) in [
            (["action": "comments_open"], true, "打开评论"), (["action": "comments_more"], true, "加载更多评论"), (["action": "comments_expand", "id": "c_123"], true, "展开回复"),
            (["action": "comments_expand", "id": "c_123", "author": "张三", "textPrefix": "", "expandLabel": "展开1条回复"], true, "展开回复"),
            (["action": "comments_expand", "author": "张三", "textPrefix": "正文", "expandLabel": "展开5条回复"], true, "展开回复"),
            (["action": "comments_close"], false, "收起评论"), (["action": "comment"], false, "评论模式")
        ] as [([String: Any], Bool, String)] {
            let r = try post("/api/action", b), act = b["action"] as? String ?? ""
            try check(r["ok"] as? Bool == true && controller.remoteActivity().actionLabel == lbl, "\(act) 失败")
            if act != "comment" { let c = r["comments"] as? [String: Any]; try check(c?["open"] as? Bool == open && c?["comments"] is [Any] && r["receipt"] as? String == lbl, "\(act) 快照错") }
        }
        for var inv in [[:], ["id": 42], ["id": "  "], ["expandLabel": "展开1条回复"], ["author": "甲", "expandLabel": "展开1条回复", "textPrefix": ""],
                        ["author": "甲", "expandLabel": "展开1条回复", "textPrefix": false], ["id": NSNull(), "author": "甲", "textPrefix": "好", "expandLabel": "展开1条回复"]] as [[String: Any]] {
            inv["action"] = "comments_expand"; let r = try post("/api/action", inv)
            try check(r["ok"] as? Bool == false && (r["comments"] as? [String: Any])?["error"] is String && r["receipt"] == nil && controller.remoteActivity().actionLabel == "评论模式", "非法展开未拒")
        }

        let scj = try call("GET", "/api/series").json ?? [:]
        try check(scj["ok"] as? Bool == true && scj["open"] as? Bool == false && scj["currentIndex"] is NSNull && scj["totalText"] is NSNull && scj["error"] is NSNull && (scj["episodes"] as? [Any])?.isEmpty == true && panel.inputs.isEmpty, "GET /api/series 失败")
        func postS(_ act: String, _ f: [String: Any] = [:], receipt: String? = nil) throws -> [String: Any] {
            var p = f; p["action"] = act; let r = try post("/api/action", p), s = r["series"] as? [String: Any] ?? [:]
            try check(r["ok"] as? Bool == (receipt != nil) && r["receipt"] as? String == receipt && s["episodes"] is [Any], "\(act) 失败")
            if let receipt { try check(s["error"] is NSNull && controller.remoteActivity().actionLabel == receipt, "\(act) 回执错") }
            else { try check(s["error"] is String && s["error"] as? String == r["error"] as? String, "\(act) 错误错") }
            return s
        }
        let sOpen = try postS("series_open", receipt: "打开选集"), sRead = try call("GET", "/api/series").json ?? [:]
        let sNext = try postS("series_next", receipt: "合集 · 下一集"), sMore = try postS("series_more", receipt: "加载更多选集")
        try check(sOpen["open"] as? Bool == true && sRead["currentIndex"] as? Int == 1 && (sRead["episodes"] as? [[String: Any]])?.last?["coverUrl"] is NSNull &&
                  sNext["currentIndex"] as? Int == 2 && (sMore["episodes"] as? [Any])?.count == 3, "合集操作失败")
        for (f, idx) in [(["id": "s_7898c705e1c1e350"] as [String: Any], 1), (["index": 2], 2), (["title": "第三集"], 3)] {
            let sel = try postS("series_select", f, receipt: "切换合集分集"); try check(sel["currentIndex"] as? Int == idx && sel["open"] as? Bool == true, "选集失败")
        }
        let sLast = try postS("series_next"); try check(sLast["open"] as? Bool == true && sLast["error"] as? String == "已是合集最新一集", "末集错")
        let prior = panel.inputs; for inv in [[:], ["index": true], ["index": 0], ["title": " "], ["id": "stale", "index": 1]] as [[String: Any]] { _ = try postS("series_select", inv) }
        try check(panel.inputs == prior && controller.remoteActivity().actionLabel == "切换合集分集", "非法选集误操作")
        let sEnd = try postS("series_close", receipt: "收起选集")
        try check(sEnd["open"] as? Bool == false && panel.tab == .closed && panel.inputs.last == "close" && panel.lastReadWidth == 1, "关选集失败")

        for act in ["launch_douyin", "start_watching"] {
            let l = try post("/api/action", ["action": act]), ls = l["status"] as? [String: Any]
            try check(l["ok"] as? Bool == true && l["pending"] as? Bool == true && ls?["douyinOpening"] as? Bool == true && ls?["douyinFeedError"] is NSNull, "\(act) 初始错")
            var done: [String: Any] = [:]; _ = waitUntil(2) { done = (try? call("GET", "/api/status").json) ?? [:]; return done["douyinOpening"] as? Bool == false }
            try check(done["douyinOpening"] as? Bool == false && done["douyinFeedState"] as? String == DouyinFeedState.notRunning.rawValue &&
                      done["douyinFeedError"] as? String == "自检模拟抖音未能启动" && controller.remoteActivity().actionLabel == "一键开刷", "\(act) 终态错")
        }
        let quit = try post("/api/action", ["action": "quit_douyin"]), qs = quit["status"] as? [String: Any]
        try check(quit["ok"] as? Bool == true && controller.remoteActivity().actionLabel == "退出抖音" && qs?["douyinRunning"] as? Bool == false &&
                  qs?["douyinFeedState"] as? String == DouyinFeedState.notRunning.rawValue && qs?["douyinOpening"] as? Bool == false && qs?["douyinFeedError"] is NSNull, "退出失败")
        configStore.setQuitDouyinOnSleep(false); let (okNow, pws) = try sleepPost(["mode": "now", "quitDouyin": true])
        try check(okNow && controller.remoteActivity().actionLabel == "锁屏关屏" && pws["sleepAction"] as? String == "mute", "立即收工错")
        try checkStabilityAndDesktopPolish(liveServerPort: port, controller: controller)

        let passed = [
            "missingTokenReturns401", "wrongTokenReturns401", "statusJsonValid", "sleepTimerSetAndCancel",
            "staleSleepTimerCallbacksIgnored", "hugeSleepDurationRejectedWithoutChangingConfig",
            "customSleepMinutesRememberedAndBounded", "statusReportsSleepTotalAndCustom", "remoteHeartbeatAndReceipt",
            "staticWebRoutes200", "feedStatusFields", "feedClassification", "launchDryRunAndReceipt",
            "coldLaunchPendingAndFailure", "douyinLaunchEnvironment", "windowWaitExitHandoffAndTimeout",
            "actionDryRun", "commentsAuthAndEndpoint", "commentsActionsDryRunAndReceipts", "commentsHitTestingUnitTests",
            "commentsParserUnitTests", "commentsExpansionPolling", "seriesStatusAndVisibleEntry", "seriesEpisodeParsing",
            "seriesNextAndLastEpisode", "seriesAuthAndReadOnlyEndpoint", "seriesActionsDryRunAndReceipts",
            "recommendCardKindUnitTests", "quitDouyinDryRunAndReceipt", "lockAndDisplaySleepDryRunAndReceipt",
            "sleepNowPreservesSleepAction", "otaUpdateUnitTests", "glassOpacityConfigUnitTests", "volumeUnmutesAtMaximum",
            "statusReportsAppVersion", "feedSettlingAfterSwipe", "statusRevisionRules", "douyinVersionFields",
            "statusLongPolling", "httpKeepAliveSimpleRequests", "audioEventDrivenCache", "asyncOrderedKeyTap",
            "axBatchErrorFiltering", "httpCursorAndStaticCache", "speedHoldLifecycleGuards",
            "sleepTimerSystemRestAndWakeGuard", "bluetoothDelayedVolumeCapability", "hdmiFallbackAndSleepMuteLoop",
            "inputFocusEscapeBeforeHotkeys", "externalDisplayFullscreenGuard", "commentIdDisambiguation",
            "longSeriesViewportCropping", "pairingOfflineGuardAndAutoCollapse", "networkSwitchEvictsHeldRequests",
            "checkDiagnosticsFields"
        ]
        var checks = Dictionary(uniqueKeysWithValues: passed.map { ($0, true) })
        checks["canResolveLockScreenSymbol"] = DouyinController.canResolveLockScreenSymbol()
        printJSON(["ok": true, "boundPort": port, "checks": checks]); exit(0)
    } catch { fputs("Smoke test failed: \(error.localizedDescription)\n", stderr); exit(1) }
}

// MARK: - Offscreen Previews & Dock AppDelegate

@MainActor
private func runRenderPreviewMode(outputPath: String) -> Never {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let outDir = URL(fileURLWithPath: (outputPath as NSString).expandingTildeInPath, isDirectory: true)
    do { try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true) }
    catch { fputs("无法创建预览目录: \(error.localizedDescription)\n", stderr); exit(1) }

    func wallpaper(blur: Double) -> Image? {
        let bg = ZStack {
            LinearGradient(colors: [Color(red: 0.98, green: 0.84, blue: 0.62), Color(red: 0.86, green: 0.36, blue: 0.42), Color(red: 0.16, green: 0.18, blue: 0.36)],
                           startPoint: .topTrailing, endPoint: .bottomLeading)
            Circle().fill(Color.white.opacity(0.85)).frame(width: 260).offset(x: -150, y: -260).blur(radius: 40)
            Circle().fill(Color(red: 0.07, green: 0.08, blue: 0.12)).frame(width: 300).offset(x: 170, y: 120).blur(radius: 50)
            Circle().fill(Color(red: 0.55, green: 0.85, blue: 0.95).opacity(0.8)).frame(width: 220).offset(x: 120, y: 380).blur(radius: 40)
        }.frame(width: MainWindowLayout.width + 56, height: 860)
        let r = ImageRenderer(content: bg); r.scale = 2; guard let sharp = r.cgImage else { return nil }
        let src = CIImage(cgImage: sharp), out = blur > 0 ? src.clampedToExtent().applyingGaussianBlur(sigma: blur * 2).cropped(to: src.extent) : src
        return CIContext().createCGImage(out, from: src.extent).map { Image(decorative: $0, scale: 2) }
    }
    guard let base = wallpaper(blur: 0), let clear = wallpaper(blur: 3), let frost = wallpaper(blur: 20) else { fputs("无法渲染预览壁纸\n", stderr); exit(1) }
    let cfg = ConfigStore(ephemeralForSmokeTest: true), ctrl = DouyinController(configStore: cfg, isDryRunSmokeTest: true)
    var written: [String: Any] = [:]
    for scene in MainWindowPreviewScene.allCases {
        let vm = MainWindowViewModel(configStore: cfg, controller: ctrl, loadsLiveState: false); scene.configure(vm)
        let content = MainWindowView(viewModel: vm)
            .background(alignment: .topLeading) { (GlassLevel(percent: vm.glassOpacity).isClear ? clear : frost).offset(x: -28, y: -28) }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous)).padding(28).background(alignment: .topLeading) { base }
            .environment(\.colorScheme, scene.colorScheme).environment(\.displayScale, 2).environment(\.isSnapshot, true)
        let r = ImageRenderer(content: content); r.scale = 2; let url = outDir.appendingPathComponent(scene.fileName, isDirectory: false)
        guard let img = r.cgImage, let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) else { fputs("渲染失败\n", stderr); exit(1) }
        do { try png.write(to: url, options: .atomic) } catch { fputs("写入失败\n", stderr); exit(1) }
        written[scene.fileName] = ["path": url.path, "pixelWidth": img.width, "pixelHeight": img.height, "bytes": png.count]
    }
    printJSON(["ok": true, "previews": written]); exit(0)
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSToolbarDelegate {
    private static let pairingItemID = NSToolbarItem.Identifier("com.melomei.couchswipe.pairing")
    private let configStore = ConfigStore()
    private lazy var controller = DouyinController(configStore: configStore)
    private lazy var server = HttpServer(configStore: configStore, controller: controller, enableBonjour: true)
    private lazy var viewModel = MainWindowViewModel(configStore: configStore, controller: controller)
    private var window: NSWindow!, dockBadgeTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular); NSApp.mainMenu = buildMainMenu()
        controller.onStateDidChange = { [weak self] in
            guard let self else { return }
            self.updateDockBadge(); if self.isWindowVisible { self.viewModel.refreshSnapshot() }
        }
        controller.startAudioMonitoring()
        do { viewModel.setServerState(running: true, port: try server.start(port: configStore.port), error: nil) }
        catch { viewModel.setServerState(running: false, port: configStore.port, error: error.localizedDescription) }
        window = buildMainWindow(); showMainWindow(); updateDockBadge()
        dockBadgeTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in self?.updateDockBadge() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { if !flag { showMainWindow() }; return true }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) { dockBadgeTimer?.invalidate(); viewModel.stopLivePolling(); controller.shutdown(); server.stop() }
    func windowDidChangeOcclusionState(_ notification: Notification) { isWindowVisible ? viewModel.startLivePolling() : viewModel.stopLivePolling() }
    private var isWindowVisible: Bool { window?.occlusionState.contains(.visible) == true }
    @objc private func showMainWindow() { if window.isMiniaturized { window.deminiaturize(nil) }; window.makeKeyAndOrderFront(nil); viewModel.startLivePolling() }
    @objc private func togglePairing() { viewModel.pairingVisible ? viewModel.hidePairing() : viewModel.showPairing() }
    @objc private func checkForUpdatesFromMenu() { viewModel.checkForUpdatesManually(); showMainWindow() }

    private func buildMainWindow() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: MainWindowLayout.width, height: 600),
                         styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = "躺刷"; w.titleVisibility = .hidden; w.titlebarAppearsTransparent = true
        let tb = NSToolbar(identifier: "com.melomei.couchswipe.main")
        tb.delegate = self; tb.displayMode = .iconOnly; tb.allowsUserCustomization = false
        w.toolbar = tb; w.toolbarStyle = .unifiedCompact
        w.isOpaque = false; w.backgroundColor = .clear; w.hasShadow = true; w.isMovableByWindowBackground = false
        w.tabbingMode = .disallowed; w.isExcludedFromWindowsMenu = true; w.isReleasedWhenClosed = false
        let hv = NSHostingView(rootView: MainWindowView(viewModel: viewModel, titlebarHeight: w.frame.height - w.contentLayoutRect.height))
        hv.sizingOptions = [.minSize, .intrinsicContentSize, .maxSize]
        w.contentView = hv; w.setContentSize(hv.fittingSize); w.delegate = self; w.center()
        return w
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace, Self.pairingItemID] }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard id == Self.pairingItemID else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.image = NSImage(systemSymbolName: "qrcode", accessibilityDescription: "手机扫码配对")
        item.label = "配对"; item.toolTip = "手机扫码配对"; item.isBordered = true; item.target = self; item.action = #selector(togglePairing)
        return item
    }

    private func buildMainMenu() -> NSMenu {
        func mi(_ t: String, _ a: Selector, _ k: String = "", _ m: NSEvent.ModifierFlags = [], own: Bool = false) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k)
            if !m.isEmpty { i.keyEquivalentModifierMask = m }; if own { i.target = self }; return i
        }
        let defs: [(String, [NSMenuItem])] = [
            ("躺刷", [mi("关于躺刷", #selector(NSApplication.orderFrontStandardAboutPanel(_:))), mi("检查更新…", #selector(checkForUpdatesFromMenu), own: true), .separator(),
                      mi("隐藏躺刷", #selector(NSApplication.hide(_:)), "h"), mi("隐藏其他", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
                      mi("全部显示", #selector(NSApplication.unhideAllApplications(_:))), .separator(), mi("退出躺刷", #selector(NSApplication.terminate(_:)), "q")]),
            ("编辑", [mi("撤销", Selector(("undo:")), "z"), mi("重做", Selector(("redo:")), "z", [.command, .shift]), .separator(),
                      mi("剪切", #selector(NSText.cut(_:)), "x"), mi("拷贝", #selector(NSText.copy(_:)), "c"), mi("粘贴", #selector(NSText.paste(_:)), "v"), mi("全选", #selector(NSText.selectAll(_:)), "a")]),
            ("窗口", [mi("最小化", #selector(NSWindow.performMiniaturize(_:)), "m"), mi("关闭窗口", #selector(NSWindow.performClose(_:)), "w"), .separator(),
                      mi("躺刷", #selector(showMainWindow), "0", own: true), .separator(), mi("前置全部窗口", #selector(NSApplication.arrangeInFront(_:)))])
        ]
        let main = NSMenu()
        for (title, items) in defs {
            let sub = NSMenu(title: title); items.forEach(sub.addItem)
            let root = NSMenuItem(title: title, action: nil, keyEquivalent: ""); root.submenu = sub; main.addItem(root)
            if title == "窗口" { NSApp.windowsMenu = sub }
        }
        return main
    }

    private func updateDockBadge() {
        let rem = controller.sleepTimerSnapshot().remainingSec
        NSApp.dockTile.badgeLabel = rem > 0 ? "\(max(1, Int(ceil(Double(rem) / 60.0))))分" : nil
    }
}

// MARK: - Entry Point

unsetenv("ELECTRON_RUN_AS_NODE")
let args = CommandLine.arguments
if args.dropFirst().first == "--install-staged-update" {
    guard args.count == 4, let pid = pid_t(args[2]), let id = UUID(uuidString: args[3]) else { exit(2) }
    exit(UpdateManager.installStagedUpdate(oldPID: pid, stagingID: id) ? EXIT_SUCCESS : EXIT_FAILURE)
} else if args.contains("--check") {
    printJSON(DouyinController(configStore: ConfigStore()).checkReportDictionary()); exit(0)
} else if args.contains("--smoke-test") {
    runSmokeTestMode()
} else if let idx = args.firstIndex(of: "--render-preview") {
    guard idx + 1 < args.count else { fputs("用法: --render-preview <输出目录>\n", stderr); exit(2) }
    MainActor.assumeIsolated { runRenderPreviewMode(outputPath: args[idx + 1]) }
} else {
    let app = NSApplication.shared, delegate = AppDelegate()
    app.delegate = delegate; app.run()
}
