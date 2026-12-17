import AppKit
import CoreImage
import Foundation
import SwiftUI

// MARK: - Headless CLI Modes

private func printJSON(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
          let text = String(data: data, encoding: .utf8) else {
        fputs("{\"error\":\"json_encode_failed\"}\n", stderr)
        exit(1)
    }
    print(text)
}

private func runCheckMode() -> Never {
    let configStore = ConfigStore()
    let controller = DouyinController(configStore: configStore)
    let report = controller.checkReportDictionary()
    printJSON(report)
    exit(0)
}

private struct HTTPResponseSnapshot {
    let statusCode: Int
    let body: Data
    var json: [String: Any]? {
        try? JSONSerialization.jsonObject(with: body, options: []) as? [String: Any]
    }
}

private func performSyncHTTP(
    url: URL,
    method: String = "GET",
    headers: [String: String] = [:],
    bodyObject: [String: Any]? = nil
) throws -> HTTPResponseSnapshot {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5.0)
    request.httpMethod = method
    for (k, v) in headers {
        request.setValue(v, forHTTPHeaderField: k)
    }
    if let bodyObject = bodyObject {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: bodyObject, options: [])
    }

    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 5.0
    config.timeoutIntervalForResource = 5.0
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }

    let semaphore = DispatchSemaphore(value: 0)
    var outData: Data?
    var outResponse: HTTPURLResponse?
    var outError: Error?

    session.dataTask(with: request) { data, response, error in
        outData = data
        outResponse = response as? HTTPURLResponse
        outError = error
        semaphore.signal()
    }.resume()

    if semaphore.wait(timeout: .now() + 6.0) == .timedOut {
        throw NSError(domain: "SmokeTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "HTTP 请求超时: \(url.absoluteString)"])
    }
    if let err = outError {
        throw err
    }
    guard let httpResp = outResponse else {
        throw NSError(domain: "SmokeTest", code: 2, userInfo: [NSLocalizedDescriptionKey: "缺少 HTTP 响应"])
    }
    return HTTPResponseSnapshot(statusCode: httpResp.statusCode, body: outData ?? Data())
}

private func assertCondition(_ condition: Bool, _ message: String) throws {
    if !condition {
        throw NSError(domain: "SmokeTest", code: 3, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

private func checkDouyinLaunchEnvironment() throws {
    let flag = "ELECTRON_RUN_AS_NODE"
    let initial = ProcessInfo.processInfo.environment
    try assertCondition(getenv(flag) == nil && initial[flag] == nil, "进程入口应清除 Electron 的 Node 模式")
    try assertCondition(setenv(flag, "1", 1) == 0, "无法模拟 Electron 调用方")
    defer { unsetenv(flag) }

    let configuration = DouyinController.douyinLaunchConfiguration()
    try assertCondition(getenv(flag) == nil && ProcessInfo.processInfo.environment == initial,
                        "拉起抖音应只清除 ELECTRON_RUN_AS_NODE")
    try assertCondition(configuration.environment.isEmpty, "启动配置应保留系统默认的 GUI 环境")
}

private func checkDouyinWindowWait() throws {
    var pid = 1
    var exited = false
    var lookups = 0
    let stopped: Result<Int, DouyinWindowError> = DouyinController.waitForWindow(
        of: &pid, until: Date().addingTimeInterval(0.3), isTerminated: { _ in exited },
        runningApp: { lookups += 1; return nil },
        findWindow: { _ in exited = true; return nil }
    )
    try assertCondition(stopped == .failure(.exited) && lookups == 1 &&
                        DouyinWindowError.exited.rawValue == "抖音启动后意外退出，请重试",
                        "抖音在等待窗口时退出，应复查进程并报告启动后退出")

    let handoff = DouyinController.waitForWindow(
        of: &pid, until: Date().addingTimeInterval(0.3), isTerminated: { $0 == 1 },
        runningApp: { 2 }, findWindow: { $0 == 2 ? "推荐窗口" : nil }
    )
    try assertCondition(handoff == .success("推荐窗口") && pid == 2, "推荐流应使用接替进程的窗口和 PID")

    let timeout: Result<Int, DouyinWindowError> = DouyinController.waitForWindow(
        of: &pid, until: .distantPast, isTerminated: { _ in false },
        runningApp: { lookups += 1; return nil }, findWindow: { _ in nil }
    )
    try assertCondition(timeout == .failure(.notReady) && lookups == 1, "进程存活但窗口超时，应报告窗口尚未就绪")
}

private func checkDouyinCommentHits() throws {
    let reader = CommentReader(deadline: .now() + 1)
    let viewport = CGRect(x: 1800, y: 100, width: 650, height: 900)
    let frame = CGRect(x: 1848, y: 378, width: 567, height: 21)
    let target = CommentNode(role: "AXButton", classes: ["comment-reply-expand-btn"], frame: frame, children: [
        CommentNode(role: "AXStaticText", text: "展开", frame: CGRect(x: 1883, y: 380, width: 30, height: 16)),
        CommentNode(role: "AXStaticText", text: "15", frame: CGRect(x: 1913, y: 380, width: 20, height: 16)),
        CommentNode(role: "AXStaticText", text: "条回复", frame: CGRect(x: 1933, y: 380, width: 50, height: 16))
    ])
    let point = CGPoint(x: 1933, y: 388)
    let button = try reader.expandButton(target)
    try assertCondition(button?.clickPoint(in: viewport) == point, "宽按钮应点在三段展开文字的并集中心")

    let overlay = CommentNode(classes: ["gPhgMdcA", "IKKPgX9y", "fullscreen_capture_feedback", "wdr7VGHI"])
    let popup = CommentNode(classes: ["modal"])
    let moved = CommentNode(frame: frame.offsetBy(dx: 0, dy: 30))
    try assertCondition(reader.allowsFeedbackHit(overlay, depth: 0, at: point, target: target) &&
                        reader.allowsFeedbackHit(overlay, depth: 1, at: point, target: target) &&
                        !reader.allowsFeedbackHit(overlay, depth: 3, at: point, target: target) &&
                        !reader.allowsFeedbackHit(popup, depth: 0, at: point, target: target) &&
                        !reader.allowsFeedbackHit(overlay, depth: 0, at: point, target: moved) &&
                        !reader.allowsFeedbackHit(overlay, depth: 0, at: point, target: CommentNode()),
                        "仅允许命中透明反馈层及其近邻子节点，目标移位、消失或未知遮挡都应拒绝")

    func window(_ pid: pid_t, _ bounds: CGRect, layer: Int = 0) -> [String: Any] {
        [kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer,
         kCGWindowBounds as String: bounds.dictionaryRepresentation]
    }
    let main = window(1, viewport)
    let other = window(2, frame)
    let larger = window(1, viewport.insetBy(dx: -100, dy: -100))
    let clear = DouyinController.DouyinWindow.main(pid: 1, mainFrame: viewport,
                                                   windows: [window(2, frame, layer: 1), main, other, larger])
    let covered = DouyinController.DouyinWindow.main(pid: 1, mainFrame: viewport, windows: [other, main])
    try assertCondition(clear?.isVisible(at: point) == true && clear?.isVisible(at: .zero) == false &&
                        covered?.isVisible(at: point) == false && covered?.isVisible(at: viewport.origin) == true,
                        "仅可点击主窗口内未被上方其他应用常规窗口遮挡的点")
}

private func checkDouyinCommentsParsing() throws {
    typealias Node = CommentNode
    let window = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let viewport = CGRect(x: 900, y: 60, width: 540, height: 710)
    let label = "展开1条回复"
    func text(_ value: String) -> Node { Node(role: "AXStaticText", text: value) }
    func group(_ children: [Node]) -> Node { Node(children: children) }
    func row(_ author: String, _ body: String, y: CGFloat, tags: [String] = [],
             replies: [Node] = [], expand: Bool = true, meta: String = "10小时前·江西", blocks: [Node]? = nil) -> Node {
        let avatar = Node(role: "AXImage", url: "https://example.com/avatar.jpg")
        let avatarLink = Node(role: "AXLink", text: author + "头像", children: [group([avatar])])
        let badges = tags.map { Node(classes: ["comment-item-tag"], children: [text($0)]) }
        let link = Node(role: "AXLink", text: author + tags.joined(),
                        children: expand && !tags.isEmpty ? [text(author)] + badges : badges)
        let menu = Node(domID: "tooltip_123", children: [text("..."), text("举报")])
        let emoji = Node(role: "AXImage", text: "[思考]", url: "https://example.com/think.png",
                         frame: CGRect(x: 0, y: 0, width: 24, height: 24))
        let bodyBlocks = blocks ?? [group([text("..."), text(body), emoji])]
        let footer = group([text("88"), Node(role: "AXButton", text: "回复")])
        let content = group([group([group([link])]), group([menu])] + bodyBlocks + [group([text(meta)]), footer])
        var parts = [group([avatarLink]), content]
        if !replies.isEmpty { parts.append(Node(classes: ["replyContainer"], children: replies)) }
        if expand { parts.append(Node(role: "AXButton", classes: ["comment-reply-expand-btn"], text: label)) }
        return Node(frame: CGRect(x: 920, y: y, width: 490, height: 240), children: parts)
    }
    func panel(_ rows: [Node], title: [Node]) -> Node {
        Node(domID: "merge-all-comment-container", frame: viewport,
             children: [group(title), Node(classes: ["comment-mainContent"], frame: viewport, children: rows)])
    }
    func page(_ cards: [Node]) -> Node {
        let web = Node(role: "AXWebArea", url: "https://www.douyin.com/?recommend=1", frame: window, children: cards)
        return Node(role: "AXWindow", frame: window, children: [group([web])])
    }
    let reply = row("严枫说剧", "说得对", y: 180, tags: ["作者"], expand: false)
    let first = row("年少有为。", "这段好看...", y: 90, replies: [reply], meta: "59分钟前·江西")
    let second = row("年少有为。", "这段好笑", y: 420, tags: ["置顶"])
    let splitTitle = [text("全部评论("), text("82"), text(")")]
    let root = panel([first, second], title: splitTitle)
    let card = Node(domID: "videoSideCard", frame: viewport,
                    children: [Node(domID: "relatedVideoCard", frame: viewport, children: [root])])
    let bar = Node(domID: "videoSideBar", frame: CGRect(x: 900, y: 60, width: 1, height: 710), children: [root])
    let preload = Node(classes: ["videoSideCard"], frame: viewport.offsetBy(dx: 1600, dy: 0), children: [root])
    var multiplePages = page([bar, preload, card])
    multiplePages.children.insert(contentsOf: page([bar]).children, at: 0)
    let reader = CommentReader(deadline: .now() + 2)
    guard case .closed = reader.locate(in: page([bar, preload])),
          case .indeterminate = reader.locate(in: Node(role: "AXWindow", frame: window)),
          case .indeterminate = CommentReader(deadline: .now()).locate(in: page([card])),
          case .indeterminate = CommentReader(deadline: .now() + 1, limit: 3).locate(in: page([card])),
          case .open(let found, let bounds) = reader.locate(in: multiplePages) else {
        throw CommentFailure.unknown
    }
    var classPanel = root
    classPanel.domID = ""
    classPanel.classes = ["merge-all-comment-container"]
    guard case .open = reader.locate(in: page([Node(classes: ["relatedVideoCard"], frame: viewport, children: [classPanel])])) else {
        throw CommentFailure.unknown
    }
    let snapshot = try reader.snapshot(panel: found, viewport: bounds)
    try assertCondition(snapshot.open && snapshot.totalText == "82" && snapshot.comments.count == 2,
                        "拆分标题或完整一级评论组解析失败")
    let a = snapshot.comments[0], b = snapshot.comments[1]
    try assertCondition(a.author == "年少有为。" && a.avatarUrl == "https://example.com/avatar.jpg" &&
                        a.meta == "59分钟前·江西" && a.likes == "88" && a.expandLabel == label,
                        "头像、作者、属地、点赞和展开按钮应属于同一条评论")
    try assertCondition(a.segments == [.text("这段好看..."), .emoji(alt: "[思考]", url: "https://example.com/think.png")] &&
                        a.text == "这段好看...[思考]", "正文应保留文字和表情，排除菜单")
    try assertCondition(a.replies.count == 1 && a.replies.first?.author == "严枫说剧" &&
                        a.replies.first?.tags == ["作者"] && a.replies.first?.text == "说得对[思考]" &&
                        b.author == "年少有为。" && b.tags == ["置顶"], "嵌套标签不应进入昵称或正文")
    let later = row("年少有为。", "这段好看...", y: 90, replies: [reply], meta: "1小时前·江西")
    let refreshed = try reader.snapshot(panel: panel([later, second], title: splitTitle), viewport: viewport)
    try assertCondition(refreshed.comments.first?.meta == "1小时前·江西" && refreshed.comments.first?.id == a.id,
                        "相对时间跨小时后同一条评论的 id 应保持不变")
    let ambiguous = CommentSelector(["author": a.author, "textPrefix": "这段", "expandLabel": label])
    let precise = CommentSelector(["author": a.author, "textPrefix": "这段好笑", "expandLabel": label])
    try assertCondition(ambiguous != nil && ambiguous?.unique(in: snapshot.comments) == nil &&
                        precise?.unique(in: snapshot.comments)?.id == b.id &&
                        CommentSelector(["id": a.id])?.unique(in: snapshot.comments)?.id == a.id &&
                        CommentSelector(["id": a.id])?.unique(in: [a, a]) == nil &&
                        CommentSelector(["id": "stale"])?.unique(in: snapshot.comments) == nil,
                        "同名按钮或重复 id 必须拒绝歧义，只接受唯一目标")
    for title in ["全部评论(82)", "82条评论"] {
        let empty = panel([text("暂无评论，来抢首评吧")], title: [text(title)])
        let snap = try reader.snapshot(panel: empty, viewport: viewport)
        try assertCondition(snap.totalText == "82" && snap.comments.isEmpty && snap.error == nil, "单节点标题或空评论解析失败")
    }
    let old = (1...60).map { row("旧评论", "\($0)", y: -CGFloat($0 * 300)) }
    let scrolled = panel(old + [second, first, row("下一屏", "后续", y: 930)], title: splitTitle)
    let limited = CommentReader(deadline: .now() + 1, limit: 160)
    let current = try limited.snapshot(panel: scrolled, viewport: viewport)
    try assertCondition(current.comments.map(\.id) == [a.id, b.id], "60 条屏外旧评论不应耗尽正文预算，屏内评论应从上到下排列")
    let oldSelector = CommentSelector(["author": "旧评论", "textPrefix": "35[思考]", "expandLabel": label])
    let sought = try reader.snapshot(panel: scrolled, viewport: viewport, seeking: oldSelector)
    try assertCondition(oldSelector?.unique(in: sought.comments)?.text == "35[思考]", "展开时应能找到已滚出屏幕的渲染行")
    let wrapped = panel([Node(role: "AXList", children: [first])], title: splitTitle)
    let single = try reader.snapshot(panel: wrapped, viewport: viewport)
    try assertCondition(single.comments.map(\.id) == [a.id], "只展开列表包装层，不拆散单条评论")
    let encoded = try JSONSerialization.data(withJSONObject: snapshot.toDictionary())
    let decoded = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
    let decodedComments = decoded?["comments"] as? [[String: Any]]
    try assertCondition(decodedComments?.count == 2 && (decodedComments?.first?["images"] as? [Any])?.isEmpty == true,
                        "评论应可被 JSON 往返编码，无配图时 images 应为空数组")

    let sentence = "我觉得作者回复过挺好的"
    let tagged = row("标签", "", y: 80, tags: ["置顶"], blocks: [
        group([text(sentence)]), group([text(" · "), text(" 作者回复过 • ")]), group([
            group([text("作者"), text("赞过")]), text("热评"),
            Node(classes: ["comment-item-tag"], children: [text("好友")]), text("置顶")
        ])
    ])
    let parsed = try reader.snapshot(panel: panel([tagged], title: splitTitle), viewport: viewport).comments.first
    try assertCondition(parsed?.tags == ["置顶", "作者回复过", "作者赞过", "热评", "好友"] &&
                        parsed?.segments == [.text(sentence)] && parsed?.text == sentence,
                        "独立状态标签应按顺序去重，保留正文里包含标签字样的完整句子")

    let photoURL = "https://example.com/photo.jpg"
    let photo = Node(role: "AXImage", text: "评论图片", url: photoURL, frame: CGRect(x: 0, y: 0, width: 136, height: 96))
    let small = Node(role: "AXImage", text: "[笑哭]", url: "https://example.com/smile.png",
                     frame: CGRect(x: 0, y: 0, width: 20, height: 20))
    let sticker = Node(role: "AXImage", text: "[大笑]", url: "https://example.com/sticker.png",
                       frame: CGRect(x: 0, y: 0, width: 26, height: 38))
    let mixed = row("图文", "", y: 80, blocks: [group([text("看图"), small, photo, sticker]), group([photo]), group([small])])
    let pure = row("同一人", "", y: 320, blocks: [group([Node(role: "AXImage", text: "[图片]", url: photoURL)])])
    let another = row("同一人", "", y: 580, blocks: [Node(role: "AXImage", url: "http://example.com/other.jpg")])
    let media = try reader.snapshot(panel: panel([mixed, pure, another], title: splitTitle), viewport: viewport)
    try assertCondition(media.comments.count == 3, "纯图评论不能被当成空评论丢弃")
    let combined = media.comments[0], imageOnly = media.comments[1]
    let smile = DouyinCommentSegment.emoji(alt: "[笑哭]", url: "https://example.com/smile.png")
    try assertCondition(combined.segments == [.text("看图"), smile, smile] && combined.text == "看图[笑哭][笑哭]" &&
                        combined.images == [
                            DouyinCommentImage(url: photoURL, alt: "评论图片", width: 136, height: 96),
                            DouyinCommentImage(url: "https://example.com/sticker.png", alt: "[大笑]", width: 26, height: 38)
                        ], "大图和大表情应按网址去重，行内及独立的小表情应留在正文")
    let reread = try reader.snapshot(panel: panel([pure], title: splitTitle), viewport: viewport)
    let imageJSON = (imageOnly.toDictionary()["images"] as? [[String: Any]])?.first
    try assertCondition(imageOnly.segments.isEmpty && imageOnly.text.isEmpty && imageJSON?["url"] as? String == photoURL &&
                        imageJSON?["width"] is NSNull && imageJSON?["height"] is NSNull &&
                        imageOnly.id == reread.comments.first?.id && imageOnly.id != media.comments[2].id,
                        "缺尺寸的纯图应保留且尺寸为 null，同作者不同图片的 id 应稳定且不同")
    let byImage = CommentSelector(["id": imageOnly.id, "author": "同一人", "textPrefix": "", "expandLabel": label])
    try assertCondition(byImage?.unique(in: media.comments)?.id == imageOnly.id &&
                        CommentSelector(["author": "同一人", "textPrefix": "", "expandLabel": label]) == nil,
                        "只有携带有效 id 才能用空正文前缀展开纯图评论")

    let path = "/photo~tplv-medium-webp:248:332:q75.webp?biz_tag=aweme_comment"
    let pending = Node(role: "AXImage", text: path, url: "https://example.com" + path, frame: .zero)
    let tiny = CGRect(x: 0, y: 0, width: 20, height: 20)
    let urlOnly = Node(role: "AXImage", url: photoURL + "?biz_tag=aweme_comment", frame: tiny)
    let pathOnly = Node(role: "AXImage", text: "https://example.com/photo.jpg", url: photoURL, frame: tiny)
    let animated = Node(role: "AXImage", text: "[大笑]", url: "https://example.com/Comment_Sticker.GIF", frame: tiny)
    let named = Node(role: "AXImage", text: "[笑哭]", url: "https://example.com/emoticon/smile.png", frame: tiny)
    let loading = row("首帧", "", y: 80, blocks: [group([text("看图"), pending, urlOnly, pathOnly, animated, named])])
    let initial = try reader.snapshot(panel: panel([loading], title: splitTitle), viewport: viewport).comments.first
    try assertCondition(initial?.segments == [.text("看图"), .emoji(alt: "[笑哭]", url: "https://example.com/emoticon/smile.png")] &&
                        initial?.images == [
                            DouyinCommentImage(url: "https://example.com" + path, alt: "评论图片", width: nil, height: nil),
                            DouyinCommentImage(url: photoURL + "?biz_tag=aweme_comment", alt: "评论图片", width: nil, height: nil),
                            DouyinCommentImage(url: photoURL, alt: "评论图片", width: nil, height: nil),
                            DouyinCommentImage(url: "https://example.com/Comment_Sticker.GIF", alt: "[大笑]", width: nil, height: nil)
                        ], "配图与动画表情首帧应清理路径和占位尺寸，仅命名小表情保留在正文")

    let nested = Node(role: "AXButton", classes: ["comment-reply-expand-btn"],
                      frame: CGRect(x: 990, y: 756, width: 140, height: 16),
                      children: [group([Node(role: "AXStaticText", text: "查看展开",
                                            frame: CGRect(x: 1000, y: 766, width: 30, height: 6)), text("1条回复")])])
    var withButton = row(b.author, "这段好笑", y: 420, expand: false)
    let collapse = Node(role: "AXButton", classes: ["comment-reply-expand-btn"], text: "收起已展开回复")
    let buttonWrapper = Node(classes: ["comment-reply-expand-btn-wrapper"], children: [nested, collapse])
    withButton.children.append(group([Node(classes: ["replyContainer"], children: [buttonWrapper])]))
    let changed = try reader.snapshot(panel: panel([withButton], title: splitTitle), viewport: viewport)
    let button = changed.comments.first?.expandButton
    try assertCondition(button?.label == "查看展开1条回复" && button?.clickPoint(in: viewport) == CGPoint(x: 1015, y: 768) &&
                        button?.clickPoint(in: viewport.insetBy(dx: 0, dy: 2)) == CGPoint(x: 1015, y: 767) &&
                        button?.clickPoint(in: viewport.insetBy(dx: 0, dy: 3)) == nil,
                        "应拼接嵌套按钮文字、排除收起，优先点文字，裁剪后至少保留 12pt")
    let olderReplies = (1...32).map { row("楼中楼", "\($0)", y: -CGFloat($0 * 300), expand: false) }
    for footer in [nested, group([nested, collapse])] {
        let thread = row(b.author, "这段好笑", y: 420, replies: olderReplies + [reply, footer], expand: false)
        let compact = CommentReader(deadline: .now() + 1, limit: 160)
        let parsed = try compact.snapshot(panel: panel([thread], title: splitTitle), viewport: viewport).comments.first
        try assertCondition(parsed?.expandLabel == button?.label && parsed?.replies.last?.author == "严枫说剧",
                            "查找回复列表底部的展开按钮时，不能遍历屏外回复的正文")
    }

    let loadingReplies = row(b.author, "这段好笑", y: 420, expand: false)
    let movedReply = row("严枫说剧", "说得对", y: -510, expand: false)
    let moved = row(b.author, "这段好笑", y: -600, replies: [movedReply], expand: false)
    let passes = [[second], [loadingReplies], [moved, old[0]]]
    let selector = CommentSelector(["id": b.id, "author": b.author, "textPrefix": b.text, "expandLabel": label])
    let limit = 128
    let polling = CommentReader(deadline: .now() + 2, limit: limit)
    // The preceding pass used its last node. Even the next window read must get a fresh budget.
    for _ in 0..<limit { _ = try polling.read(Node()) }
    var polls = 0
    try polling.confirm(after: 0, within: 1) {
        guard polls < passes.count else { throw CommentFailure.unconfirmed }
        let window = page([panel(passes[polls], title: splitTitle)])
        polls += 1
        guard case .open(let found, let bounds) = try polling.locate(in: polling.read(window)) else {
            throw CommentFailure.unknown
        }
        return try polling.snapshot(panel: found, viewport: bounds, seeking: selector).expanded(b)
    }
    try assertCondition(polls == passes.count, "每轮重置节点额度，按钮消失后应按原 id 找到滚出屏幕的评论和回复")
    try assertCondition(changed.expanded(b) && !DouyinCommentsSnapshot(comments: [b, b]).expanded(b),
                        "同一条评论的展开文案变化也可确认，拒绝重复 id")
}

// The HTTP dry run uses the real parser, polling and action logic. Only AX and scrolling are simulated.
private final class SmokeSeriesPanel: SeriesControls {
    typealias Node = CommentNode
    enum Tab { case closed, comments, series }
    var tab = Tab.closed
    var entryText = "合集：《博斯》第一季解说"
    var entryHeight: CGFloat = 25
    var entryPressable = true
    var playing = 1
    var loaded = 2
    var inputs: [String] = []
    private(set) var lastReadWidth: CGFloat = 0
    private var closing = false
    private var loading = false
    private var pendingEpisode: Int?
    private let bounds = CGRect(x: 100, y: 100, width: 1600, height: 1200)
    private let listFrame = CGRect(x: 1300, y: 200, width: 400, height: 1100)

    private func player(_ text: String, height: CGFloat, frame: CGRect, pressable: Bool) -> Node {
        let entry = Node(domID: "entry", children: [
            Node(role: "AXImage"),
            Node(role: "AXStaticText", text: text, frame: CGRect(x: 173, y: 1235, width: 207, height: height))
        ], pressable: pressable)
        let info = Node(domID: "video-info-wrap", children: [entry])
        let unrelated = Node(children: [Node(role: "AXStaticText", text: "合集：错位", frame: frame)], pressable: true)
        return Node(domID: "sliderVideo", classes: ["sliderVideo"], frame: frame,
                    children: [unrelated, Node(classes: ["playerContainer"], children: [info])])
    }

    private func row(_ index: Int) -> Node {
        let title = ["第一集", "第二集", "第三集"][index - 1]
        let classes = index == playing && index != 2 ? ["video-playing-item"] : []
        let cover = index == 2 ? "file:///invalid" : "https://example.com/\(index).jpg"
        let group = Node(domID: "episode-\(index)", classes: classes, children: [
            Node(role: "AXImage", text: title, url: cover),
            Node(role: "AXStaticText", text: index == playing && index != 1 ? "播放中" : "32:16"),
            Node(role: "AXHeading", text: index == 3 ? "" : title)
        ], pressable: true)
        return Node(classes: ["related-list-item-in-small-card"], children: [group])
    }

    func window() -> Node {
        let width: CGFloat = tab == .closed ? (closing ? 70 : 1) : 400
        lastReadWidth = width
        let frame = CGRect(x: bounds.maxX - width, y: 100, width: width, height: 1200)
        var header = [
            Node(role: "AXRadioButton", domID: "tab", text: "合集", selected: tab != .comments, pressable: true),
            Node(role: "AXImage", domID: "wrong", frame: CGRect(x: 1320, y: 112, width: 24, height: 24), pressable: true),
            Node(role: "AXButton", domID: "close", frame: CGRect(x: 1656, y: 112, width: 28, height: 28), pressable: true)
        ]
        if tab == .comments {
            header.append(Node(domID: "merge-all-comment-container", children: [Node(role: "AXList")]))
        } else {
            header.append(Node(role: "AXLink", text: "合集·《博斯》第一季解说"))
            header += ["更新至第", "3", "集"].map { Node(role: "AXStaticText", text: $0) }
            header.append(Node(role: "AXList", frame: listFrame, children: (1...loaded).map(row)))
        }
        let side = Node(domID: "videoSideCard", frame: frame,
                        children: [Node(domID: "relatedVideoCard", frame: frame, children: header)])
        let page = Node(role: "AXWebArea", url: "https://www.douyin.com/?recommend=1", frame: bounds, children: [
            player("合集：屏幕外", height: 25, frame: bounds.offsetBy(dx: 0, dy: -1200), pressable: true),
            player("合集：预加载", height: 1, frame: bounds, pressable: true),
            player(entryText, height: entryHeight, frame: bounds, pressable: entryPressable), side
        ])
        // Leave one stale frame after each switch and one intermediate width during close.
        if let pendingEpisode { playing = pendingEpisode; self.pendingEpisode = nil }
        if loading { loaded = 3; loading = false }
        closing = false
        return Node(role: "AXWindow", frame: bounds, children: [page])
    }

    func press(_ node: Node) throws {
        guard node.pressable else { throw CommentFailure.input }
        inputs.append(node.domID)
        switch node.domID {
        case "entry", "tab": tab = .series
        case "close": tab = .closed; closing = true
        default:
            guard let index = Int(node.domID.dropFirst("episode-".count)), (1...loaded).contains(index) else {
                throw CommentFailure.input
            }
            pendingEpisode = index
        }
    }

    func scroll(_ node: Node, in viewport: CGRect, delta: Int32) throws {
        guard node.role == "AXList", viewport == listFrame, delta > 0 else { throw CommentFailure.changed }
        inputs.append("scroll")
        loading = true
    }
}

private func checkDouyinSeries() throws {
    let panel = SmokeSeriesPanel()
    let reader = CommentReader(deadline: .now() + 1, limit: 220)
    for prefix in ["合集：", "合集:", "合集·"] {
        panel.entryText = prefix + "  《博斯》第一季解说 "
        try assertCondition(try reader.visibleSeriesTitle(in: panel.window()) == "《博斯》第一季解说", "合集名或前缀解析错误")
    }
    panel.entryHeight = 1
    try assertCondition(try reader.visibleSeriesTitle(in: panel.window()) == nil, "裁成 1pt 的预加载合集不能被识别")
    panel.entryHeight = 25
    panel.entryPressable = false
    try assertCondition(try reader.visibleSeriesTitle(in: panel.window()) == nil, "不可按的合集文字不能算入口")
    let controller = DouyinController(configStore: ConfigStore(ephemeralForSmokeTest: true),
                                      isDryRunSmokeTest: true, dryRunSeries: panel)
    try assertCondition(controller.seriesSnapshot(.open).error == "当前视频没有合集" && panel.inputs.isEmpty,
                        "无可见入口时不能操作预加载视频")
    panel.entryPressable = true
    panel.tab = .comments
    let first = controller.seriesSnapshot(.open)
    try assertCondition(first.open && first.error == nil && panel.inputs == ["tab"] && first.title == "《博斯》第一季解说" &&
                        first.totalText == "更新至第3集" && first.currentIndex == 1 && first.hasNext && first.episodes.count == 2,
                        "应从评论切到合集并识别 video-playing-item 和分段总集数")
    let a = first.episodes[0], b = first.episodes[1]
    try assertCondition(a.title == "第一集" && a.index == 1 && a.id == "s_7898c705e1c1e350" &&
                        a.coverUrl == "https://example.com/1.jpg" && b.duration == "32:16" && b.coverUrl == nil,
                        "分集标题、稳定 id、封面协议或时长有误")
    let second = controller.seriesSnapshot(.next)
    try assertCondition(second.open && second.error == nil && second.currentIndex == 2 && second.hasNext &&
                        second.episodes.last?.id == b.id && panel.inputs == ["tab", "episode-2"],
                        "下一集必须确认播放中标记，保留已打开的选集并识别未加载的后续集")
    panel.tab = .closed
    panel.inputs = []
    let third = controller.seriesSnapshot(.next)
    try assertCondition(!third.open && third.error == nil && third.currentIndex == 3 && !third.hasNext &&
                        third.episodes.last?.title == "第三集" && panel.inputs == ["entry", "scroll", "episode-3", "close"],
                        "当前处于已加载列表末尾时应滚动一次，按下一行并自动收起")
    panel.inputs = []
    let end = controller.seriesSnapshot(.next)
    try assertCondition(end.error == "已是合集最新一集" && !end.open && panel.inputs == ["entry", "scroll", "close"],
                        "末集不能越界或重复切集，须恢复原来关闭的面板")
}

private func checkSeriesHTTP(base: String, token: String, controller: DouyinController, panel: SmokeSeriesPanel) throws {
    let headers = ["X-Auth-Token": token]
    let endpoint = URL(string: "\(base)/api/series")!
    let unauthorized = try performSyncHTTP(url: endpoint)
    let closed = try performSyncHTTP(url: endpoint, headers: headers)
    try assertCondition(unauthorized.statusCode == 401 && closed.statusCode == 200 && closed.json?["ok"] as? Bool == true &&
                        closed.json?["open"] as? Bool == false && closed.json?["currentIndex"] is NSNull &&
                        closed.json?["totalText"] is NSNull && closed.json?["error"] is NSNull &&
                        (closed.json?["episodes"] as? [Any])?.isEmpty == true && panel.inputs.isEmpty,
                        "GET /api/series 应鉴权且只读，不能展开残留宽度为 1pt 的面板")
    func post(_ action: String, _ fields: [String: Any] = [:], receipt: String? = nil) throws -> [String: Any] {
        var payload = fields
        payload["action"] = action
        let response = try performSyncHTTP(url: URL(string: "\(base)/api/action")!, method: "POST",
                                           headers: headers, bodyObject: payload)
        let snapshot = response.json?["series"] as? [String: Any]
        try assertCondition(response.statusCode == 200 && response.json?["ok"] as? Bool == (receipt != nil) &&
                            response.json?["receipt"] as? String == receipt && snapshot?["episodes"] is [Any],
                            "\(action) 应返回合集快照和正确的成功状态")
        if let receipt {
            try assertCondition(snapshot?["error"] is NSNull && controller.remoteActivity().actionLabel == receipt,
                                "\(action) 的 Mac 回执错误")
        } else {
            try assertCondition(snapshot?["error"] is String && snapshot?["error"] as? String == response.json?["error"] as? String,
                                "\(action) 失败时应同时报告快照错误")
        }
        return snapshot ?? [:]
    }
    let opened = try post("series_open", receipt: "打开选集")
    let read = try performSyncHTTP(url: endpoint, headers: headers)
    let episodes = read.json?["episodes"] as? [[String: Any]]
    try assertCondition(opened["open"] as? Bool == true && read.json?["currentIndex"] as? Int == 1 &&
                        episodes?.last?["coverUrl"] is NSNull && panel.inputs == ["entry"], "读取打开的选集不应再次按入口")
    let next = try post("series_next", receipt: "合集 · 下一集")
    let more = try post("series_more", receipt: "加载更多选集")
    try assertCondition(next["currentIndex"] as? Int == 2 && (more["episodes"] as? [Any])?.count == 3,
                        "下一集与加载更多应返回刷新后的列表")
    for (fields, index) in [(["id": "s_7898c705e1c1e350"] as [String: Any], 1), (["index": 2], 2), (["title": "第三集"], 3)] {
        let selected = try post("series_select", fields, receipt: "切换合集分集")
        try assertCondition(selected["currentIndex"] as? Int == index && selected["open"] as? Bool == true,
                            "按 id、序号或标题选集后应保持展开")
    }
    let last = try post("series_next")
    try assertCondition(last["open"] as? Bool == true && last["error"] as? String == "已是合集最新一集", "末集应保留原有抽屉")
    let prior = panel.inputs
    for invalid in [[:], ["index": true], ["index": 0], ["title": " "], ["id": "stale", "index": 1]] as [[String: Any]] {
        _ = try post("series_select", invalid)
    }
    try assertCondition(panel.inputs == prior && controller.remoteActivity().actionLabel == "切换合集分集",
                        "无效选择和末集错误不能产生成功回执或误按其他分集")
    let end = try post("series_close", receipt: "收起选集")
    try assertCondition(end["open"] as? Bool == false && panel.tab == .closed && panel.inputs.last == "close" &&
                        panel.lastReadWidth == 1,
                        "关闭选集须确认侧栏收起")
}

private func checkRecommendMediaCardDetection() throws {
    let win = CGRect(x: 284, y: 1473, width: 1470, height: 923), vis = CGRect(x: 444, y: 1529, width: 1242, height: 856)
    let zero = CGRect(x: 444, y: 2396, width: 1242, height: 0), off = CGRect(x: 444, y: 2500, width: 1242, height: 856)
    let fs = CGRect(x: 1638, y: 2345, width: 32, height: 32), zeroFs = CGRect(x: 1638, y: 2396, width: 32, height: 0)
    func slide(_ f: CGRect, _ c: CommentNode) -> CommentNode {
        CommentNode(classes: ["dySwiperSlide", "page-recommend-container"], frame: f, children: [c])
    }
    func feed(_ slides: [CommentNode]) -> CommentNode {
        CommentNode(domID: "slidelist", classes: ["slidelist", "recommend-slidelist"], frame: vis, children: [CommentNode(children: slides)])
    }
    let live = CommentNode(domID: "slider-card", classes: ["MediaNotSupportStyleFullScreen"], frame: vis,
                           children: [CommentNode(classes: ["LivePlayer_Preview"], frame: vis)])
    let preload = CommentNode(domID: "sliderVideo", classes: ["sliderVideo"], frame: zero,
                              children: [CommentNode(classes: ["xgplayer-fullscreen"], frame: zeroFs)])
    let video = CommentNode(domID: "sliderVideo", classes: ["sliderVideo"], frame: vis, children: [
        CommentNode(classes: ["basePlayerContainer", "MediaNotSupportStyle"], frame: vis,
                    children: [CommentNode(classes: ["xgplayer-fullscreen"], frame: fs)])
    ])
    let hybrid = CommentNode(domID: "slider-card", classes: ["MediaNotSupportStyleFullScreen"], frame: vis,
                             children: [CommentNode(classes: ["xgplayer-fullscreen"], frame: fs)])
    try assertCondition(
        DouyinController.recommendMediaCardKind(in: feed([slide(vis, live), slide(zero, preload), slide(off, preload)]), windowFrame: win) == .livePreview &&
        DouyinController.recommendMediaCardKind(in: feed([slide(vis, video), slide(zero, live)]), windowFrame: win) == .video &&
        DouyinController.recommendMediaCardKind(in: feed([slide(vis, hybrid)]), windowFrame: win) == .video &&
        DouyinController.recommendMediaCardKind(in: CommentNode(domID: "other", frame: win), windowFrame: win) == .unknown &&
        DouyinController.recommendMediaCardKind(in: feed([slide(vis, live)]), windowFrame: win, reader: CommentReader(deadline: .now())) == .unknown,
        "推荐流直播预览、普通视频与屏外预加载卡片识别失败"
    )
    try assertCondition(
        !DouyinController.needsDownArrowAfterNextPress(.cannotComplete) &&
        !DouyinController.needsDownArrowAfterNextPress(.success) &&
        !DouyinController.needsDownArrowAfterNextPress(.failure) &&
        DouyinController.needsDownArrowAfterNextPress(.actionUnsupported) &&
        DouyinController.needsDownArrowAfterNextPress(nil),
        "只有确定未执行切条时才能补发下方向键"
    )
}

private func checkOTAUpdateEngine() throws {
    try assertCondition(
        UpdateManager.isVersionNewer("1.10.0", than: "1.2.0") &&
        !UpdateManager.isVersionNewer("1.2.0", than: "1.10.0"),
        "SemVer 比较应按数字而非字典序"
    )
    for invalid in ["", "latest", "1.3", "1.3.0.1", "1.3.0abc", "1.3.0-beta.1", "1.3.0+build",
                    "v1.3.0", "01.3.0", "1..0", "1.3.0 "] {
        try assertCondition(UpdateManager.parseSemVer(invalid) == nil, "应用版本必须是纯数字三段版本号：\(invalid)")
    }
    try assertCondition(
        UpdateManager.matchesRelease("1.3.0", target: "1.3.0", current: "1.2.0") &&
        !UpdateManager.matchesRelease("1.4.0", target: "1.3.0", current: "1.2.0") &&
        !UpdateManager.matchesRelease("1.3.0abc", target: "1.3.0", current: "1.2.0") &&
        !UpdateManager.matchesRelease("1.3.0", target: "1.3.0", current: "1.3.0"),
        "更新包必须精确匹配发布版本且高于当前版本"
    )

    func releaseData(
        tag: String = "v1.3.0",
        draft: Bool = false,
        prerelease: Bool = false,
        assetName: String = UpdateManager.expectedAssetName,
        url: String
    ) throws -> Data {
        let obj: [String: Any] = [
            "tag_name": tag,
            "draft": draft,
            "prerelease": prerelease,
            "html_url": "https://github.com/MeloMei/CouchSwipe/releases/tag/\(tag)",
            "assets": [["name": assetName, "browser_download_url": url]]
        ]
        return try JSONSerialization.data(withJSONObject: obj, options: [])
    }

    func parse(_ data: Data) -> ReleaseCheckResult {
        UpdateManager.parseGitHubRelease(data: data, currentVersion: "1.2.0")
    }

    let assetURL = "https://github.com/MeloMei/CouchSwipe/releases/download/v1.3.0/CouchSwipe-macOS-arm64.zip"
    let validGitHub = try releaseData(url: assetURL)
    let validCDN = try releaseData(tag: "1.3.0", url: "https://objects.githubusercontent.com/github-production-release-asset/123/CouchSwipe-macOS-arm64.zip")
    for data in [validGitHub, validCDN] {
        guard case .available(let info) = parse(data), info.version == "1.3.0" else {
            throw UpdateManager.makeError("合法 GitHub 更新包应兼容带 v 和不带 v 的正式版本")
        }
    }

    let draft = try releaseData(draft: true, url: assetURL)
    let prerelease = try releaseData(prerelease: true, url: assetURL)
    let sameVersion = try releaseData(tag: "v1.2.0", url: assetURL)
    for data in [draft, prerelease, sameVersion] {
        try assertCondition(parse(data) == .upToDate, "草稿、预发布或相同版本必须跳过")
    }

    let missingAsset = try releaseData(assetName: "CouchSwipe.apk", url: assetURL)
    guard case .invalidRelease = parse(missingAsset) else {
        throw UpdateManager.makeError("新版缺少 macOS 更新包不能报已是最新")
    }
    for tag in ["v1.3.0abc", "v1.3.0-beta.1", "vv1.3.0"] {
        guard case .invalidRelease = parse(try releaseData(tag: tag, url: assetURL)) else {
            throw UpdateManager.makeError("非法正式版本标签必须拒绝：\(tag)")
        }
    }
    for badURL in [
        "http://github.com/MeloMei/CouchSwipe/releases/download/v1.3.0/CouchSwipe-macOS-arm64.zip",
        "https://evil.example.com/CouchSwipe-macOS-arm64.zip",
        "https://evilgithubusercontent.com/CouchSwipe-macOS-arm64.zip"
    ] {
        guard case .invalidRelease = parse(try releaseData(url: badURL)) else {
            throw UpdateManager.makeError("新版下载地址不可信时应明确提示异常：\(badURL)")
        }
    }

    var requests = [UpdateManager.ReleaseResponse]()
    let manager = UpdateManager(currentVersion: "1.2.0") { _, complete in requests.append(complete) }
    let ok = HTTPURLResponse(url: UpdateManager.latestReleaseAPIURL, statusCode: 200, httpVersion: nil, headerFields: nil)
    manager.checkForUpdates(manual: false)
    manager.checkForUpdates(manual: true)
    try assertCondition(requests.count == 1, "手动检查应复用进行中的自动检查")
    requests.removeFirst()(sameVersion, ok, nil)
    try assertCondition(manager.state == .upToDate, "升级成手动检查后必须展示已是最新")

    manager.checkForUpdates(manual: true)
    requests.removeFirst()(validGitHub, ok, nil)
    try assertCondition(manager.state.candidate?.version == "1.3.0", "应保存本轮候选版本")
    manager.checkForUpdates(manual: true)
    try assertCondition(manager.state.candidate == nil, "开始新检查时必须清空旧候选")
    requests.removeFirst()(nil, nil, URLError(.notConnectedToInternet))
    guard case .checkFailed = manager.state, manager.state.candidate == nil else {
        throw UpdateManager.makeError("检查失败不能保留可安装的旧候选")
    }
    manager.retry()
    try assertCondition(requests.count == 1 && manager.state == .checking(manual: true), "检查失败后重试只能重新检查")
    requests.removeFirst()(missingAsset, ok, nil)
    guard case .checkFailed = manager.state, manager.releasePageURL == UpdateManager.releasesPageURL else {
        throw UpdateManager.makeError("缺包时应提示检查失败并提供发布页")
    }

    let dryRunManager = UpdateManager(isDryRunSmokeTest: true)
    dryRunManager.checkForUpdates(manual: true)
    dryRunManager.installUpdate()
    try assertCondition(dryRunManager.state == .idle, "smoke-test dry-run 下绝不能发起更新请求或变更状态")

    let candidateApp = URL(fileURLWithPath: "/tmp/CouchSwipe-candidate.app")
    let pinnedRequirement = "identifier \"com.melomei.couchswipe\" and certificate leaf = H\"0123456789abcdef0123456789abcdef01234567\""
    func signatureOutcome(_ running: RunningSignature, validatorAccepts: (String?) -> Bool)
        -> (rejected: Bool, requirements: [String?]) {
        var seenRequirements = [String?]()
        let error = UpdateManager.validateUpdateSignature(of: candidateApp, running: running) { _, requirement in
            seenRequirements.append(requirement)
            return validatorAccepts(requirement)
        }
        return (error != nil, seenRequirements)
    }
    let adhocPass = signatureOutcome(.adhoc) { $0 == nil }
    let adhocFail = signatureOutcome(.adhoc) { _ in false }
    let signedPass = signatureOutcome(.signed(designatedRequirement: pinnedRequirement)) { $0 == pinnedRequirement }
    let signedOtherSigner = signatureOutcome(.signed(designatedRequirement: pinnedRequirement)) { _ in false }
    let unreadable = signatureOutcome(.unreadable) { _ in true }
    try assertCondition(
        !adhocPass.rejected && adhocPass.requirements == [nil] && adhocFail.rejected,
        "临时签名的当前应用只做完整性校验：通过时不带签名者要求，失败时必须拒绝"
    )
    try assertCondition(
        !signedPass.rejected && signedPass.requirements == [pinnedRequirement] &&
        signedOtherSigner.rejected && signedOtherSigner.requirements == [pinnedRequirement],
        "固定身份签名的当前应用必须要求更新包满足自己的 designated requirement"
    )
    try assertCondition(unreadable.rejected && unreadable.requirements.isEmpty, "读不到当前应用签名时必须拒绝且不放行校验器")
    try assertCondition(
        RunningSignature.classify(signatureFlags: SecCodeSignatureFlags.adhoc.rawValue, designatedRequirement: "cdhash H\"00\"") == .adhoc &&
        RunningSignature.classify(signatureFlags: 0, designatedRequirement: pinnedRequirement) == .signed(designatedRequirement: pinnedRequirement) &&
        RunningSignature.classify(signatureFlags: 0, designatedRequirement: nil) == .unreadable &&
        RunningSignature.classify(signatureFlags: nil, designatedRequirement: pinnedRequirement) == .unreadable,
        "当前应用签名分类错误"
    )

    if case .success = UpdateManager.verifyWritableAppBundle(bundleURL: URL(fileURLWithPath: "/tmp/CouchSwipe")) {
        throw NSError(domain: "SmokeTest", code: 4, userInfo: [NSLocalizedDescriptionKey: "非 .app 路径必须拒绝原地替换"])
    }

    // Exercise the actual filesystem swap while keeping Launch Services out of the smoke test.
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("CouchSwipeSwap-\(UUID().uuidString)")
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let target = root.appendingPathComponent("躺刷.app")
    let staged = root.appendingPathComponent(".staged.app")
    func hasOldBundle(_ url: URL) -> Bool {
        fm.fileExists(atPath: url.appendingPathComponent("old").path)
    }
    try fm.createDirectory(at: target.appendingPathComponent("old"), withIntermediateDirectories: true)
    for launchSucceeds in [false, true] {
        try fm.createDirectory(at: staged, withIntermediateDirectories: false)
        var launches = [Bool]()
        let installed = UpdateManager.swapAndRelaunch(target: target, staged: staged) { app in
            launches.append(hasOldBundle(app))
            return hasOldBundle(app) || (launchSucceeds && hasOldBundle(staged))
        }
        try assertCondition(installed == launchSucceeds && launches == (launchSucceeds ? [false] : [false, true]) &&
                            hasOldBundle(target) == !launchSucceeds && !fm.fileExists(atPath: staged.path),
                            "新版存活前必须保留旧版，启动失败应原子换回并拉起旧版")
    }
}

private func checkGlassOpacityConfig() throws {
    try assertCondition(AppConfig.defaultGlassOpacity == 50 && AppConfig.glassOpacityRange == 15...95, "玻璃透明度默认值或范围错误")
    let memory = ConfigStore(ephemeralForSmokeTest: true)
    try assertCondition(memory.glassOpacity == 50, "新配置的玻璃透明度应默认为 50")
    memory.setGlassOpacity(200)
    try assertCondition(memory.glassOpacity == 95, "玻璃透明度超上限应夹到 95")
    memory.setGlassOpacity(-5)
    try assertCondition(memory.glassOpacity == 15, "玻璃透明度低于下限应夹到 15")
    memory.setGlassOpacity(80)
    try assertCondition(memory.glassOpacity == 80, "合法玻璃透明度应原样保存")

    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("couchswipe-smoke-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let url = dir.appendingPathComponent("config.json", isDirectory: false)
    let legacyToken = "0123456789abcdef0123456789abcdef"

    // A config.json written by 1.2.0 has no glassOpacity; it must keep its token and fall back to 50.
    try JSONSerialization.data(withJSONObject: ["port": 17890, "token": legacyToken, "quitDouyinOnSleep": false]).write(to: url)
    let legacy = ConfigStore(configURL: url)
    try assertCondition(legacy.glassOpacity == 50, "旧配置缺少 glassOpacity 应回退为 50")
    try assertCondition(legacy.token == legacyToken && !legacy.quitDouyinOnSleep, "旧配置的配对码与开关不能被重置")
    legacy.setGlassOpacity(25)
    let reloaded = ConfigStore(configURL: url)
    try assertCondition(reloaded.glassOpacity == 25 && reloaded.token == legacyToken, "玻璃透明度应持久化到 config.json 且不影响配对码")

    try JSONSerialization.data(withJSONObject: [
        "port": 17890, "token": legacyToken, "quitDouyinOnSleep": true, "glassOpacity": 400
    ]).write(to: url)
    try assertCondition(ConfigStore(configURL: url).glassOpacity == 95, "磁盘上越界的玻璃透明度应夹到 95")
    let rewritten = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
    try assertCondition((rewritten?["glassOpacity"] as? Int) == 95, "夹取后的玻璃透明度应写回 config.json")

    try assertCondition(GlassLevel.snapped(48.6) == 50 && GlassLevel.snapped(27) == 25 && GlassLevel.snapped(40) == 40,
                        "玻璃滑块应只在三档 ±2% 内吸附")
    let clear = GlassLevel(percent: 15), standard = GlassLevel(percent: 50), frosted = GlassLevel(percent: 95)
    try assertCondition(abs(clear.tintOpacity - 0.08) < 0.001 && abs(frosted.tintOpacity - 0.92) < 0.001,
                        "玻璃底色不透明度应映射到 8%–92%")
    try assertCondition(clear.isClear && clear.name == "清透" && !standard.isClear && standard.name == "标准" && frosted.name == "磨砂",
                        "玻璃档名或材质切换阈值错误")
}

private func runSmokeTestMode() -> Never {
    let configStore = ConfigStore(ephemeralForSmokeTest: true)
    let panel = SmokeSeriesPanel()
    let controller = DouyinController(configStore: configStore, isDryRunSmokeTest: true, dryRunSeries: panel)
    let server = HttpServer(configStore: configStore, controller: controller, enableBonjour: false)

    do {
        try checkDouyinLaunchEnvironment()
        try checkDouyinWindowWait()
        try checkDouyinCommentHits()
        try checkDouyinCommentsParsing()
        try checkDouyinSeries()
        try checkRecommendMediaCardDetection()
        try checkOTAUpdateEngine()
        try checkGlassOpacityConfig()
        try checkFeedSettling()
        try checkStatusRevisionRules()
        let state = { (volume: Int, muted: Bool) in
            AudioState(volume: volume, muted: muted, volumeAdjustable: true, audioDevice: "Test")
        }
        for change in [AudioState.VolumeChange.step(6), .set(100)] {
            let plan = state(100, true).applying(change)
            try assertCondition(plan.level == 100 && plan.unmutes,
                                "静音且音量已到顶时，加音量或设为 100% 应解除系统静音")
        }
        try assertCondition(!state(100, false).applying(.step(6)).unmutes && !state(40, true).applying(.set(0)).unmutes,
                            "未静音或设为 0% 时不应改动静音状态")
        let port = try server.start(port: 0, timeoutSec: 5.0)
        defer {
            controller.cancelSleepTimer(notify: false)
            server.stop()
        }

        let base = "http://127.0.0.1:\(port)"
        let token = configStore.token
        let postSleep = { (body: [String: Any]) throws -> [String: Any] in
            let response = try performSyncHTTP(
                url: URL(string: "\(base)/api/sleep")!,
                method: "POST",
                headers: ["X-Auth-Token": token],
                bodyObject: body
            )
            try assertCondition(response.statusCode == 200, "POST /api/sleep 应返回 200，实际为 \(response.statusCode)")
            return response.json ?? [:]
        }

        // 1. Missing token -> 401
        let unauth = try performSyncHTTP(url: URL(string: "\(base)/api/status")!)
        try assertCondition(unauth.statusCode == 401, "无 token /api/status 应返回 401，实际为 \(unauth.statusCode)")
        let unauthComments = try performSyncHTTP(url: URL(string: "\(base)/api/comments")!)
        try assertCondition(unauthComments.statusCode == 401, "无 token /api/comments 应返回 401，实际为 \(unauthComments.statusCode)")

        // 2. Wrong token -> 401
        let wrong = try performSyncHTTP(
            url: URL(string: "\(base)/api/status")!,
            headers: ["X-Auth-Token": "00000000000000000000000000000000"]
        )
        try assertCondition(wrong.statusCode == 401, "错误 token /api/status 应返回 401，实际为 \(wrong.statusCode)")
        let wrongComments = try performSyncHTTP(
            url: URL(string: "\(base)/api/comments")!,
            headers: ["X-Auth-Token": "00000000000000000000000000000000"]
        )
        try assertCondition(wrongComments.statusCode == 401, "错误 token /api/comments 应返回 401，实际为 \(wrongComments.statusCode)")
        let unauthorizedAction = try performSyncHTTP(url: URL(string: "\(base)/api/action")!, method: "POST",
                                                    bodyObject: ["action": "comments_open"])
        try assertCondition(unauthorizedAction.statusCode == 401, "评论操作必须先鉴权")
        try assertCondition(!controller.remoteActivity().clientConnected(), "未鉴权请求不应记录手机心跳")

        // 3. Valid token -> 200 and full status JSON
        let statusResp = try performSyncHTTP(
            url: URL(string: "\(base)/api/status")!,
            headers: ["X-Auth-Token": token]
        )
        try assertCondition(statusResp.statusCode == 200, "有效 token /api/status 应返回 200，实际为 \(statusResp.statusCode)")
        let statusJSON = statusResp.json ?? [:]
        try assertCondition((statusJSON["ok"] as? Bool) == true, "/api/status ok 应为 true")
        try assertCondition((statusJSON["appVersion"] as? String) == controller.appVersion && !controller.appVersion.isEmpty,
                            "/api/status 缺少或错误的 appVersion")
        try assertCondition((controller.checkReportDictionary()["appVersion"] as? String) == controller.appVersion,
                            "--check 缺少 appVersion")
        try assertCondition((statusJSON["port"] as? Int) == port, "/api/status port 不匹配")
        try assertCondition(statusJSON["host"] is String, "/api/status 缺少 host")
        try assertCondition(statusJSON["ip"] is String, "/api/status 缺少 ip")
        try assertCondition(statusJSON["accessibility"] is Bool, "/api/status 缺少 accessibility")
        try assertCondition(statusJSON["douyinRunning"] is Bool, "/api/status 缺少 douyinRunning")
        try assertCondition(statusJSON["douyinFrontmost"] is Bool, "/api/status 缺少 douyinFrontmost")
        try assertCondition(statusJSON["hasSeries"] as? Bool == false && statusJSON["seriesTitle"] is NSNull,
                            "抖音未运行时应报告无合集")
        try assertCondition((statusJSON["douyinFeedState"] as? String).flatMap(DouyinFeedState.init(rawValue:)) != nil, "/api/status 推荐流状态无效")
        try assertCondition(statusJSON["douyinOpening"] as? Bool == false, "初始开刷状态应为 false")
        try assertCondition(statusJSON["douyinFeedError"] is NSNull, "初始开刷错误应为 null")
        let feedCases: [(String?, Bool, DouyinFeedState)] = [
            ("https://www.douyin.com/?recommend=1", false, .recommend),
            ("https://www.douyin.com/?recommend=1&from_nav=1", false, .recommend),
            ("https://www.douyin.com/jingxuan", false, .discover),
            ("https://www.douyin.com/follow", false, .other),
            ("https://www.douyin.com/?recommend=10", false, .other),
            ("about:blank", false, .unknown), (nil, false, .unknown),
            ("https://www.douyin.com/", true, .recommend)
        ]
        for (url, hasSlideList, expected) in feedCases {
            try assertCondition(DouyinController.classifyFeedState(urlString: url, hasSlideList: hasSlideList) == expected,
                                "页面分类错误：\(url ?? "nil")，应为 \(expected.rawValue)")
        }
        try checkDouyinVersionFields(statusJSON, report: controller.checkReportDictionary())
        try assertCondition(statusJSON["volumeAdjustable"] is Bool, "/api/status 缺少 volumeAdjustable")
        try assertCondition((statusJSON["sleepTimerRemainingSec"] as? Int) == 0, "初始 sleepTimerRemainingSec 应为 0")
        try assertCondition((statusJSON["sleepTimerTotalSec"] as? Int) == 0, "初始 sleepTimerTotalSec 应为 0")
        try assertCondition(statusJSON["customSleepMinutes"] is NSNull, "初始 customSleepMinutes 应为 null")
        try assertCondition(controller.remoteActivity().clientConnected(), "鉴权通过的 /api/status 应记录手机心跳")

        // 4. POST /api/sleep timer -> positive remaining seconds
        let timerResp = try performSyncHTTP(
            url: URL(string: "\(base)/api/sleep")!,
            method: "POST",
            headers: ["X-Auth-Token": token],
            bodyObject: ["mode": "timer", "minutes": 5, "quitDouyin": true]
        )
        try assertCondition(timerResp.statusCode == 200, "POST /api/sleep timer 应返回 200")
        let timerJSON = timerResp.json ?? [:]
        try assertCondition((timerJSON["ok"] as? Bool) == true, "POST /api/sleep timer ok 应为 true")
        let timerStatus = timerJSON["status"] as? [String: Any] ?? [:]
        let remAfterStart = timerStatus["sleepTimerRemainingSec"] as? Int ?? 0
        try assertCondition(remAfterStart > 0 && remAfterStart <= 300, "定时剩余秒数异常: \(remAfterStart)")
        try assertCondition((timerStatus["sleepTimerTotalSec"] as? Int) == 300, "5 分钟定时 sleepTimerTotalSec 应为 300")
        try assertCondition((timerStatus["customSleepMinutes"] as? Int) == 5, "非预设的 5 分钟应记为 customSleepMinutes")
        try assertCondition(controller.remoteActivity().actionLabel == "定时 5 分", "/api/sleep 应记录动作回执")

        // 4b. Custom durations: 180 accepted and remembered, a preset leaves the memory alone, 181 rejected.
        let longJSON = try postSleep(["mode": "timer", "minutes": 180])
        let longStatus = longJSON["status"] as? [String: Any] ?? [:]
        try assertCondition((longJSON["ok"] as? Bool) == true, "180 分钟定时应被接受")
        try assertCondition((longStatus["sleepTimerTotalSec"] as? Int) == 10_800, "180 分钟定时 sleepTimerTotalSec 应为 10800")
        try assertCondition((longStatus["customSleepMinutes"] as? Int) == 180, "180 分钟应记为 customSleepMinutes")

        let presetJSON = try postSleep(["mode": "timer", "minutes": 30])
        let presetStatus = presetJSON["status"] as? [String: Any] ?? [:]
        try assertCondition((presetStatus["sleepTimerTotalSec"] as? Int) == 1_800, "30 分钟定时 sleepTimerTotalSec 应为 1800")
        try assertCondition((presetStatus["customSleepMinutes"] as? Int) == 180, "预设时长不应覆盖已记住的自定义时长")

        let tooLongJSON = try postSleep(["mode": "timer", "minutes": 181])
        try assertCondition((tooLongJSON["ok"] as? Bool) == false, "181 分钟定时应被拒绝")

        let hugeJSON = try postSleep(["mode": "timer", "minutes": 1e30, "quitDouyin": false])
        let hugeStatus = hugeJSON["status"] as? [String: Any] ?? [:]
        try assertCondition((hugeJSON["ok"] as? Bool) == false, "超大数值应被拒绝")
        try assertCondition((hugeStatus["sleepAction"] as? String) == "quit", "无效时长不应改写休眠动作")
        try assertCondition((hugeStatus["sleepTimerTotalSec"] as? Int) == 1_800, "无效时长不应改写当前定时")
        try assertCondition((hugeStatus["customSleepMinutes"] as? Int) == 180, "无效时长不应改写自定义时长")

        // 5. POST /api/sleep cancel -> remaining seconds reset to 0
        let cancelResp = try performSyncHTTP(
            url: URL(string: "\(base)/api/sleep")!,
            method: "POST",
            headers: ["X-Auth-Token": token],
            bodyObject: ["mode": "cancel"]
        )
        try assertCondition(cancelResp.statusCode == 200, "POST /api/sleep cancel 应返回 200")
        let cancelJSON = cancelResp.json ?? [:]
        try assertCondition((cancelJSON["ok"] as? Bool) == true, "POST /api/sleep cancel ok 应为 true")
        let cancelStatus = cancelJSON["status"] as? [String: Any] ?? [:]
        try assertCondition((cancelStatus["sleepTimerRemainingSec"] as? Int) == 0, "取消后 sleepTimerRemainingSec 应归零")
        try assertCondition((cancelStatus["sleepTimerTotalSec"] as? Int) == 0, "取消后 sleepTimerTotalSec 应归零")

        let replacedGeneration = controller.startSleepTimer(seconds: 300)
        let newGeneration = controller.startSleepTimer(seconds: 600)
        let expiredAt = Date().addingTimeInterval(900)
        try assertCondition(!controller.sleepTimerDidFire(generation: replacedGeneration, at: expiredAt), "改设后的旧回调不应触发休眠")
        let replacement = controller.sleepTimerSnapshot()
        try assertCondition(replacement.remainingSec > 0 && replacement.totalSec == 600, "旧回调不应清除新定时")
        controller.cancelSleepTimer()
        try assertCondition(!controller.sleepTimerDidFire(generation: newGeneration, at: expiredAt), "取消后的旧回调不应触发休眠")
        let cancelled = controller.sleepTimerSnapshot()
        try assertCondition(cancelled.remainingSec == 0 && cancelled.totalSec == 0, "取消后的定时快照应归零")
        let activeGeneration = controller.startSleepTimer(seconds: 300)
        try assertCondition(controller.sleepTimerDidFire(generation: activeGeneration, at: expiredAt), "当前代际到期应触发休眠")
        try assertCondition(!controller.sleepTimerDidFire(generation: activeGeneration, at: expiredAt), "同一代际只能触发一次")

        try checkStatusLongPolling(server: server, controller: controller, port: port, token: token)
        try checkHTTPKeepAlive(server: server, controller: controller, port: port, token: token)

        // 6. Static web routes (index.html, manifest.webmanifest, icon.svg)
        let indexResp = try performSyncHTTP(url: URL(string: "\(base)/")!)
        try assertCondition(indexResp.statusCode == 200, "GET / 应返回 200，实际为 \(indexResp.statusCode)")
        let manifestResp = try performSyncHTTP(url: URL(string: "\(base)/manifest.webmanifest")!)
        try assertCondition(manifestResp.statusCode == 200, "GET /manifest.webmanifest 应返回 200，实际为 \(manifestResp.statusCode)")
        let iconResp = try performSyncHTTP(url: URL(string: "\(base)/icon.svg")!)
        try assertCondition(iconResp.statusCode == 200, "GET /icon.svg 应返回 200，实际为 \(iconResp.statusCode)")

        // 7. POST /api/action dry-run sanity check
        for (actName, label) in [("next", "上滑 · 下一条"), ("fullscreen", "全屏")] {
            let actResp = try performSyncHTTP(
                url: URL(string: "\(base)/api/action")!, method: "POST",
                headers: ["X-Auth-Token": token], bodyObject: ["action": actName]
            )
            try assertCondition(actResp.statusCode == 200 && (actResp.json?["ok"] as? Bool) == true, "POST /api/action dry-run 失败")
            try assertCondition(controller.remoteActivity().actionLabel == label, "/api/action 应记录动作回执")
        }

        // 7b. GET /api/comments & comment actions dry-run
        let commentsResp = try performSyncHTTP(
            url: URL(string: "\(base)/api/comments")!,
            headers: ["X-Auth-Token": token]
        )
        try assertCondition(commentsResp.statusCode == 200, "有效 token /api/comments 应返回 200，实际为 \(commentsResp.statusCode)")
        let commentsJSON = commentsResp.json ?? [:]
        try assertCondition((commentsJSON["ok"] as? Bool) == true, "/api/comments ok 应为 true")
        try assertCondition((commentsJSON["open"] as? Bool) == false, "dry-run /api/comments open 应为 false")
        try assertCondition((commentsJSON["comments"] as? [Any])?.isEmpty == true, "dry-run /api/comments comments 应为空数组")
        try assertCondition(commentsJSON["totalText"] is NSNull && commentsJSON["error"] is NSNull,
                            "dry-run /api/comments totalText 与 error 应为 null")

        let commentActions: [(body: [String: Any], expectedOpen: Bool, expectedReceipt: String)] = [
            (["action": "comments_open"], true, "打开评论"),
            (["action": "comments_more"], true, "加载更多评论"),
            (["action": "comments_expand", "id": "c_123"], true, "展开回复"),
            (["action": "comments_expand", "id": "c_123", "author": "张三", "textPrefix": "", "expandLabel": "展开1条回复"],
             true, "展开回复"),
            (["action": "comments_expand", "author": "张三", "textPrefix": "正文", "expandLabel": "展开5条回复"], true, "展开回复"),
            (["action": "comments_close"], false, "收起评论"),
            (["action": "comment"], false, "评论模式")
        ]
        for check in commentActions {
            let resp = try performSyncHTTP(
                url: URL(string: "\(base)/api/action")!,
                method: "POST",
                headers: ["X-Auth-Token": token],
                bodyObject: check.body
            )
            let actionName = check.body["action"] as? String ?? ""
            try assertCondition(resp.statusCode == 200 && (resp.json?["ok"] as? Bool) == true, "\(actionName) dry-run 失败")
            if actionName != "comment" {
                let c = resp.json?["comments"] as? [String: Any]
                try assertCondition((c?["open"] as? Bool) == check.expectedOpen && c?["comments"] is [Any] &&
                                    resp.json?["receipt"] as? String == check.expectedReceipt,
                                    "\(actionName) 应附带 comments 快照且 open=\(check.expectedOpen)")
            }
            try assertCondition(controller.remoteActivity().actionLabel == check.expectedReceipt,
                                "\(actionName) 回执应为 \(check.expectedReceipt)")
        }

        let invalidSelectors: [[String: Any]] = [
            [:], ["id": 42], ["id": "  "], ["expandLabel": "展开1条回复"],
            ["author": "甲", "expandLabel": "展开1条回复", "textPrefix": ""],
            ["author": "甲", "expandLabel": "展开1条回复", "textPrefix": false],
            ["id": NSNull(), "author": "甲", "textPrefix": "好", "expandLabel": "展开1条回复"]
        ]
        for var payload in invalidSelectors {
            payload["action"] = "comments_expand"
            let res = try performSyncHTTP(url: URL(string: "\(base)/api/action")!, method: "POST",
                                          headers: ["X-Auth-Token": token], bodyObject: payload)
            let snapshot = res.json?["comments"] as? [String: Any]
            try assertCondition(res.json?["ok"] as? Bool == false && snapshot?["error"] is String &&
                                res.json?["receipt"] == nil && controller.remoteActivity().actionLabel == "评论模式",
                                "无效展开参数应返回明确错误，不能产生成功回执")
        }

        try checkSeriesHTTP(base: base, token: token, controller: controller, panel: panel)
        for action in ["launch_douyin", "start_watching"] {
            let launch = try performSyncHTTP(url: URL(string: "\(base)/api/action")!, method: "POST",
                                             headers: ["X-Auth-Token": token], bodyObject: ["action": action])
            try assertCondition(launch.statusCode == 200 && launch.json?["ok"] as? Bool == true, "\(action) dry-run 失败")
            let accepted = launch.json?["status"] as? [String: Any]
            try assertCondition(launch.json?["pending"] as? Bool == true && accepted?["douyinOpening"] as? Bool == true,
                                "冷启动应先返回进行中的回执")
            try assertCondition(accepted?["douyinFeedError"] is NSNull, "重试时应清除上次错误")
            let deadline = Date().addingTimeInterval(2)
            var finished: [String: Any] = [:]
            repeat {
                let poll = try performSyncHTTP(url: URL(string: "\(base)/api/status")!, headers: ["X-Auth-Token": token])
                finished = poll.json ?? [:]
                if finished["douyinOpening"] as? Bool == false { break }
                Thread.sleep(forTimeInterval: 0.02)
            } while Date() < deadline
            try assertCondition(finished["douyinOpening"] as? Bool == false &&
                                finished["douyinFeedState"] as? String == DouyinFeedState.notRunning.rawValue &&
                                finished["douyinFeedError"] as? String == "自检模拟抖音未能启动", "模拟启动失败应回传真实状态和原因")
            try assertCondition(controller.remoteActivity().actionLabel == "一键开刷", "\(action) 应记录开刷回执")
        }

        let quit = try performSyncHTTP(url: URL(string: "\(base)/api/action")!, method: "POST",
                                       headers: ["X-Auth-Token": token], bodyObject: ["action": "quit_douyin"])
        let quitStatus = quit.json?["status"] as? [String: Any]
        try assertCondition(quit.statusCode == 200 && quit.json?["ok"] as? Bool == true &&
                            controller.remoteActivity().actionLabel == "退出抖音", "退出抖音应成功并记录回执")
        try assertCondition(quitStatus?["douyinRunning"] as? Bool == false &&
                            quitStatus?["douyinFeedState"] as? String == DouyinFeedState.notRunning.rawValue &&
                            quitStatus?["douyinOpening"] as? Bool == false && quitStatus?["douyinFeedError"] is NSNull,
                            "抖音未运行时退出应清除上次开刷状态")

        configStore.setQuitDouyinOnSleep(false)
        let power = try postSleep(["mode": "now", "quitDouyin": true])
        try assertCondition(power["ok"] as? Bool == true && controller.remoteActivity().actionLabel == "锁屏关屏",
                            "立即收工应成功并记录锁屏关屏回执")
        let powerStatus = power["status"] as? [String: Any]
        try assertCondition(powerStatus?["sleepAction"] as? String == "mute", "立即收工不应改写 Mac 的息屏偏好")

        printJSON([
            "ok": true,
            "boundPort": port,
            "checks": [
                "missingTokenReturns401": true,
                "wrongTokenReturns401": true,
                "statusJsonValid": true,
                "sleepTimerSetAndCancel": true,
                "staleSleepTimerCallbacksIgnored": true,
                "hugeSleepDurationRejectedWithoutChangingConfig": true,
                "customSleepMinutesRememberedAndBounded": true,
                "statusReportsSleepTotalAndCustom": true,
                "remoteHeartbeatAndReceipt": true,
                "staticWebRoutes200": true,
                "feedStatusFields": true,
                "feedClassification": true,
                "launchDryRunAndReceipt": true,
                "coldLaunchPendingAndFailure": true,
                "douyinLaunchEnvironment": true,
                "windowWaitExitHandoffAndTimeout": true,
                "actionDryRun": true,
                "commentsAuthAndEndpoint": true,
                "commentsActionsDryRunAndReceipts": true,
                "commentsHitTestingUnitTests": true,
                "commentsParserUnitTests": true,
                "commentsExpansionPolling": true,
                "seriesStatusAndVisibleEntry": true,
                "seriesEpisodeParsing": true,
                "seriesNextAndLastEpisode": true,
                "seriesAuthAndReadOnlyEndpoint": true,
                "seriesActionsDryRunAndReceipts": true,
                "recommendCardKindUnitTests": true,
                "quitDouyinDryRunAndReceipt": true,
                "lockAndDisplaySleepDryRunAndReceipt": true,
                "sleepNowPreservesSleepAction": true,
                "canResolveLockScreenSymbol": DouyinController.canResolveLockScreenSymbol(),
                "otaUpdateUnitTests": true,
                "glassOpacityConfigUnitTests": true,
                "volumeUnmutesAtMaximum": true,
                "statusReportsAppVersion": true,
                "feedSettlingAfterSwipe": true,
                "statusRevisionRules": true,
                "douyinVersionFields": true,
                "statusLongPolling": true,
                "httpKeepAliveSimpleRequests": true
            ]
        ])
        exit(0)
    } catch {
        fputs("Smoke test failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

// MARK: - Status Revision & Long Polling Checks

private func waitUntil(_ seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.005)
    }
    return condition()
}

private func checkDouyinVersionFields(_ status: [String: Any], report: [String: Any]) throws {
    try assertCondition(DouyinController.verifiedDouyinVersions == ["8.8.1"], "已验证的抖音版本目前只有 8.8.1")
    try assertCondition(DouyinController.isVerifiedDouyinVersion("8.8.1") &&
                        !DouyinController.isVerifiedDouyinVersion("8.8.2") && !DouyinController.isVerifiedDouyinVersion(nil),
                        "抖音版本核验应只认已验证列表")
    for (label, source) in [("/api/status", status), ("--check", report)] {
        let version = source["douyinVersion"] as? String
        try assertCondition(version != nil || source["douyinVersion"] is NSNull, "\(label) 的 douyinVersion 应为字符串或 null")
        try assertCondition(source["douyinVersionVerified"] as? Bool == DouyinController.isVerifiedDouyinVersion(version),
                            "\(label) 的 douyinVersionVerified 应与版本是否在已验证列表一致")
        if !FileManager.default.fileExists(atPath: DouyinController.douyinAppPath) {
            try assertCondition(version == nil, "\(label) 在抖音未安装时 douyinVersion 应为 null")
        }
    }
}

private final class ScriptedFeed {
    private let lock = NSLock()
    private var script: [DouyinFeedReading]
    private var last: DouyinFeedReading
    private var count = 0

    init(_ initial: DouyinFeedReading) { script = []; last = initial }

    var probes: Int { lock.withLock { count } }

    func play(_ readings: [DouyinFeedReading]) { lock.withLock { script = readings } }

    func read(_ pid: pid_t?, _ trusted: Bool) -> DouyinFeedReading {
        lock.withLock {
            count += 1
            if !script.isEmpty { last = script.removeFirst() }
            return last
        }
    }
}

private func checkFeedSettling() throws {
    let timing = FeedSettler.Timing(firstDelay: 0.05, recheckInterval: 0.03, maxReadings: 4)
    let a = DouyinFeedReading(state: .recommend, seriesTitle: "合集甲")
    let b = DouyinFeedReading(state: .recommend, seriesTitle: "合集乙")
    let bare = DouyinFeedReading(state: .recommend, seriesTitle: nil)

    // Pure verdicts: two equal readings in a row settle, a moving page is re-read, and it gives up at the cap.
    var settler = FeedSettler(timing: timing)
    try assertCondition(settler.accept(a) == .recheck(after: 0.03), "第一次读数不能直接当作稳定")
    try assertCondition(settler.accept(b) == .recheck(after: 0.03), "读数变化说明还在过渡")
    try assertCondition(settler.accept(b) == .settled(b), "连续两次一致应视为稳定")
    var flapping = FeedSettler(timing: timing)
    let verdicts = [a, b, a, b].map { flapping.accept($0) }
    try assertCondition(verdicts.last == .gaveUp(b) && verdicts.dropLast().allSatisfy { $0 == .recheck(after: 0.03) },
                        "一直不稳定时应在上限处放弃并交出最后一次读数")

    // Through the controller: a swipe hides the capsule at once, transitional readings are never shown or
    // cached as fresh, and a newer swipe or launch ends the run in flight.
    let pid: pid_t = 4242
    let feed = ScriptedFeed(a)
    let controller = DouyinController(
        configStore: ConfigStore(ephemeralForSmokeTest: true), isDryRunSmokeTest: true,
        dryRunFeed: DryRunFeed(pid: pid, probe: feed.read, timing: timing)
    )
    func title() -> String? { controller.cachedFeedStateNonBlocking(for: pid, trusted: true).seriesTitle }

    controller.refreshFeedStateAsync(for: pid, trusted: true)
    try assertCondition(waitUntil(1) { title() == "合集甲" }, "基线探测应读到合集")
    let beforeFresh = feed.probes
    controller.refreshFeedStateAsync(for: pid, trusted: true)
    Thread.sleep(forTimeInterval: 0.05)
    try assertCondition(feed.probes == beforeFresh, "刚读到的稳定读数应被当作新鲜值，不重复探测")

    feed.play([a, b, b])
    let beforeSwipe = feed.probes
    let revisionBeforeSwipe = controller.currentStatusRevision
    let swipe = controller.handleAction(payload: ["action": "next"])
    try assertCondition(swipe.ok && title() == nil, "划走的瞬间应先清掉旧合集")
    let revisionAfterClear = controller.currentStatusRevision
    try assertCondition(revisionAfterClear > revisionBeforeSwipe, "清掉合集是可见变化，修订号应前进")
    for _ in 0..<5 { controller.refreshFeedStateAsync(for: pid, trusted: true) }
    Thread.sleep(forTimeInterval: 0.01)
    try assertCondition(feed.probes == beforeSwipe, "画面过渡期间不应探测并缓存过渡中的读数")
    var seen = Set<String>()
    let settled = waitUntil(2) {
        if let t = title() { seen.insert(t) }
        return title() == "合集乙"
    }
    try assertCondition(settled && !seen.contains("合集甲"), "稳定后应只出现新视频的合集，不闪回旧合集")
    try assertCondition(feed.probes - beforeSwipe == 3, "应读到旧、新、新三次后停止，实际 \(feed.probes - beforeSwipe) 次")
    try assertCondition(controller.currentStatusRevision > revisionAfterClear, "新合集出现应让修订号前进")

    feed.play([bare, bare])
    let beforeDouble = feed.probes
    _ = controller.handleAction(payload: ["action": "next"])
    _ = controller.handleAction(payload: ["action": "prev"])
    try assertCondition(waitUntil(2) { feed.probes - beforeDouble == 2 && title() == nil }, "连续划动只应让最后一次稳定探测")
    Thread.sleep(forTimeInterval: 0.15)
    try assertCondition(feed.probes - beforeDouble == 2, "被新划动取代的探测不应再读取，实际读了 \(feed.probes - beforeDouble) 次")

    feed.play([a, a])
    let beforeLaunch = feed.probes
    _ = controller.handleAction(payload: ["action": "next"])
    _ = controller.handleAction(payload: ["action": "launch_douyin"])
    Thread.sleep(forTimeInterval: 0.3)
    try assertCondition(feed.probes == beforeLaunch, "新的开刷应取代进行中的稳定探测")

    // Switching episode moves the page without a swipe and settles the same way; opening the drawer does not.
    let seriesFeed = ScriptedFeed(b)
    let seriesController = DouyinController(
        configStore: ConfigStore(ephemeralForSmokeTest: true), isDryRunSmokeTest: true, dryRunSeries: SmokeSeriesPanel(),
        dryRunFeed: DryRunFeed(pid: pid, probe: seriesFeed.read, timing: timing)
    )
    seriesFeed.play([a, a])
    let opened = seriesController.handleAction(payload: ["action": "series_open"])
    Thread.sleep(forTimeInterval: 0.2)
    try assertCondition(opened.ok && seriesFeed.probes == 0, "打开选集不是切换，不应触发稳定探测")
    let advanced = seriesController.handleAction(payload: ["action": "series_next"])
    seriesController.refreshFeedStateAsync(for: pid, trusted: true)
    Thread.sleep(forTimeInterval: 0.01)
    try assertCondition(advanced.ok && seriesFeed.probes == 0, "合集切集后的过渡期不应探测")
    try assertCondition(waitUntil(2) { seriesFeed.probes == 2 &&
                                       seriesController.cachedFeedStateNonBlocking(for: pid, trusted: true).seriesTitle == "合集甲" },
                        "合集切集后应等画面稳定再读取")

    // A reading that never held still is published as the best guess but not trusted as fresh.
    let churn = DouyinController(
        configStore: ConfigStore(ephemeralForSmokeTest: true), isDryRunSmokeTest: true,
        dryRunFeed: DryRunFeed(pid: pid, probe: feed.read, timing: timing)
    )
    feed.play([a, b, a, b])
    let beforeChurn = feed.probes
    _ = churn.handleAction(payload: ["action": "prev"])
    try assertCondition(waitUntil(2) { feed.probes - beforeChurn == 4 }, "不稳定的画面应读满上限")
    Thread.sleep(forTimeInterval: 0.05)
    let published = churn.cachedFeedStateNonBlocking(for: pid, trusted: true).seriesTitle
    try assertCondition(published == "合集乙", "放弃时应交出最后一次读数")
    let beforeRetry = feed.probes
    churn.refreshFeedStateAsync(for: pid, trusted: true)
    try assertCondition(waitUntil(1) { feed.probes > beforeRetry }, "未稳定的读数不应被缓存为新鲜值，下一次应立即重新探测")
}

private func checkStatusRevisionRules() throws {
    let controller = DouyinController(configStore: ConfigStore(ephemeralForSmokeTest: true), isDryRunSmokeTest: true)
    func revision() -> UInt64 { controller.currentStatusRevision }

    var wakeCount = 0
    controller.onStatusRevisionAdvance = { wakeCount += 1 }
    let start = revision()
    try assertCondition(start > 1_600_000_000_000, "修订号应以启动时刻为起点，重启后不会比手机手里的旧")

    controller.observeHost(app: nil, trusted: true)
    let afterFirstSight = revision()
    controller.observeHost(app: nil, trusted: true)
    try assertCondition(revision() == afterFirstSight, "进程与授权没变时修订号不应前进")
    controller.observeHost(app: nil, trusted: false)
    try assertCondition(revision() > afterFirstSight, "辅助功能授权变化应让修订号前进")

    let before = revision()
    let generation = controller.startSleepTimer(seconds: 300)
    try assertCondition(revision() > before, "定时开始应让修订号前进")
    let afterStart = revision()
    for _ in 0..<3 { _ = controller.sleepTimerDidFire(generation: generation, at: Date()) }
    try assertCondition(revision() == afterStart, "剩余秒数自然流逝不应让修订号前进")
    controller.cancelSleepTimer()
    try assertCondition(revision() > afterStart, "定时取消应让修订号前进")
    let afterCancel = revision()
    let second = controller.startSleepTimer(seconds: 300)
    let afterSecond = revision()
    _ = controller.sleepTimerDidFire(generation: second, at: Date().addingTimeInterval(900))
    try assertCondition(revision() > afterSecond && afterSecond > afterCancel, "定时触发应让修订号前进")
    try assertCondition(wakeCount > 0, "每次修订号前进都应通知等待者")

    controller.recordClientHeartbeat()
    controller.recordRemoteAction("点赞")
    let afterActivity = revision()
    controller.recordClientHeartbeat()
    controller.recordRemoteAction("点赞")
    try assertCondition(revision() == afterActivity, "手机心跳与动作回执只刷新 Mac 窗口，不属于状态变化")

    try assertCondition(!controller.remoteActivity().clientConnected(at: Date().addingTimeInterval(120)), "没有挂起请求时应按心跳窗口判断在线")
    controller.beginHeldClientRequest()
    try assertCondition(controller.remoteActivity().clientConnected(at: Date().addingTimeInterval(120)), "挂着请求的手机应一直算在线")
    controller.endHeldClientRequest()
    try assertCondition(!controller.remoteActivity().clientConnected(at: Date().addingTimeInterval(120)), "请求结束后应回到心跳窗口判断")
}

private struct RawHTTPResponse {
    let statusCode: Int
    /// Keys lowercased.
    let headers: [String: String]
    let body: Data
    var json: [String: Any]? {
        try? JSONSerialization.jsonObject(with: body, options: []) as? [String: Any]
    }
}

/// A bare TCP socket speaking HTTP/1.1, so tests can see exactly which connection each request rides on.
private final class RawHTTPConnection {
    private let fd: Int32
    private var pending = Data()
    private var peerClosed = false

    init(port: Int) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard fd >= 0, connected == 0 else {
            throw NSError(domain: "SmokeTest", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法连接自检服务"])
        }
    }

    func send(_ text: String) {
        let bytes = Array(text.utf8)
        _ = Darwin.send(fd, bytes, bytes.count, 0)
    }

    /// The next response, framed by its Content-Length (or header-only for HEAD), or nil if none completed within `timeout`.
    func readResponse(timeout: TimeInterval, headOnly: Bool = false) -> RawHTTPResponse? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let response = takeResponse(headOnly: headOnly) { return response }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0, receive(timeout: remaining) else { return nil }
        }
    }

    /// True when the server hangs up within `timeout` without sending anything more.
    func closesWithoutMore(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !peerClosed {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0, pending.isEmpty else { return false }
            if !receive(timeout: remaining) && !peerClosed { return false }
        }
        return pending.isEmpty
    }

    func close() { Darwin.close(fd) }

    private func receive(timeout: TimeInterval) -> Bool {
        guard !peerClosed else { return false }
        var interval = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &interval, socklen_t(MemoryLayout<timeval>.size))
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = recv(fd, &buffer, buffer.count, 0)
        if count == 0 { peerClosed = true }
        guard count > 0 else { return false }
        pending.append(contentsOf: buffer[0..<count])
        return true
    }

    private func takeResponse(headOnly: Bool = false) -> RawHTTPResponse? {
        guard let separator = pending.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: pending[pending.startIndex..<separator.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let bodyBytes = headOnly ? 0 : (headers["content-length"].flatMap { Int($0) } ?? 0)
        let bodyEnd = separator.upperBound + bodyBytes
        guard pending.endIndex >= bodyEnd else { return nil }
        let statusParts = lines[0].split(separator: " ")
        let response = RawHTTPResponse(
            statusCode: statusParts.count > 1 ? Int(statusParts[1]) ?? 0 : 0,
            headers: headers,
            body: pending.subdata(in: separator.upperBound..<bodyEnd)
        )
        pending = pending.subdata(in: bodyEnd..<pending.endIndex)
        return response
    }
}

private func checkStatusLongPolling(server: HttpServer, controller: DouyinController, port: Int, token: String) throws {
    let base = "http://127.0.0.1:\(port)"
    let headers = ["X-Auth-Token": token]
    func status(_ query: String, token: [String: String]? = nil) throws -> (response: HTTPResponseSnapshot, elapsed: TimeInterval) {
        let started = Date()
        let response = try performSyncHTTP(url: URL(string: "\(base)/api/status\(query)")!, headers: token ?? headers)
        return (response, Date().timeIntervalSince(started))
    }
    func revision(of response: HTTPResponseSnapshot) -> UInt64? { (response.json?["rev"] as? NSNumber)?.uint64Value }

    // Requests without wait and rev behave exactly as before, only with the revision added.
    let plain = try status("")
    guard let current = revision(of: plain.response) else {
        throw NSError(domain: "SmokeTest", code: 4, userInfo: [NSLocalizedDescriptionKey: "/api/status 缺少 rev"])
    }
    try assertCondition(plain.response.statusCode == 200 && plain.elapsed < 0.5 && server.heldRequestCount == 0, "不带 wait 的请求应立即返回")
    for query in ["?wait=5", "?rev=1", "?wait=abc&rev=1", "?wait=0&rev=\(current)", "?wait=-3&rev=\(current)", "?wait=5&rev=x"] {
        let result = try status(query)
        try assertCondition(result.response.statusCode == 200 && result.elapsed < 0.5 && server.heldRequestCount == 0,
                            "参数不完整或无效的 \\(query) 应按普通请求立即返回")
    }

    // A phone that is behind is answered at once.
    let behind = try status("?wait=10&rev=\(current - 1)")
    try assertCondition(behind.elapsed < 0.5 && revision(of: behind.response) == current && server.heldRequestCount == 0,
                        "rev 落后时应立即返回当前状态")

    // Unauthorized never reaches the waiting room.
    let denied = try status("?wait=10&rev=\(current)", token: [:])
    try assertCondition(denied.response.statusCode == 401 && denied.elapsed < 0.5 && server.heldRequestCount == 0, "未授权的长轮询应立即 401")

    // Up to date: held until something visible changes.
    var held: (response: HTTPResponseSnapshot, elapsed: TimeInterval)?
    let answered = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        held = try? status("?wait=10&rev=\(current)")
        answered.signal()
    }
    try assertCondition(waitUntil(2) { server.heldRequestCount == 1 }, "rev 最新的请求应被挂起")
    try assertCondition(answered.wait(timeout: .now() + 0.3) == .timedOut, "没有变化时挂起的请求不应返回")
    try assertCondition(controller.remoteActivity().clientConnected(at: Date().addingTimeInterval(120)), "挂起期间手机应一直算在线")
    controller.startSleepTimer(seconds: 600)
    try assertCondition(answered.wait(timeout: .now() + 2) == .success, "状态变化后挂起的请求应返回")
    let woken = held?.response.json
    try assertCondition((held?.response.statusCode ?? 0) == 200 && (woken?["rev"] as? NSNumber)?.uint64Value ?? 0 > current &&
                        woken?["sleepTimerTotalSec"] as? Int == 600 && (held?.elapsed ?? 9) < 1.5,
                        "被唤醒的响应应带更大的 rev 和新的定时状态")
    try assertCondition(waitUntil(1) { server.heldRequestCount == 0 }, "返回后不应残留等待者")
    try assertCondition(!controller.remoteActivity().clientConnected(at: Date().addingTimeInterval(120)), "请求结束后应回到心跳窗口判断")
    controller.cancelSleepTimer()

    // Nothing changes: the request is answered when its wait runs out, with the same revision.
    let latest = revision(of: try status("").response) ?? current
    let timedOut = try status("?wait=1&rev=\(latest)")
    try assertCondition(timedOut.elapsed >= 0.9 && timedOut.elapsed < 2.5 && revision(of: timedOut.response) == latest &&
                        waitUntil(1) { server.heldRequestCount == 0 }, "没有变化时应在 wait 到点后返回且 rev 不变")

    // A peer that disappears mid-wait is cleaned up, not left to the timeout.
    let leaver = try RawHTTPConnection(port: port)
    leaver.send("GET /api/status?wait=20&rev=\(latest) HTTP/1.1\r\nHost: x\r\nX-Auth-Token: \(token)\r\n\r\n")
    try assertCondition(waitUntil(2) { server.heldRequestCount == 1 }, "原始连接的长轮询应被挂起")
    leaver.close()
    try assertCondition(waitUntil(2) { server.heldRequestCount == 0 }, "连接中途断开应立即清理等待者")
    try assertCondition(!controller.remoteActivity().clientConnected(at: Date().addingTimeInterval(120)), "断开后不应继续算在线")

    // Over the cap the oldest wait is answered so a live phone is never locked out by dead sockets.
    var crowd: [RawHTTPConnection] = []
    for index in 0...HttpServer.maxHeldRequests {
        let connection = try RawHTTPConnection(port: port)
        connection.send("GET /api/status?wait=20&rev=\(latest) HTTP/1.1\r\nHost: x\r\nX-Auth-Token: \(token)\r\n\r\n")
        crowd.append(connection)
        let expected = min(index + 1, HttpServer.maxHeldRequests)
        try assertCondition(waitUntil(2) { server.heldRequestCount == expected }, "等待者数应不超过上限 \(HttpServer.maxHeldRequests)")
    }
    let evicted = crowd[0].readResponse(timeout: 1)
    try assertCondition(evicted?.statusCode == 200 && (evicted?.json?["rev"] as? NSNumber)?.uint64Value == latest,
                        "超过上限时最老的等待者应立即得到当前状态")
    try assertCondition(crowd[1].readResponse(timeout: 0.2) == nil, "其余等待者应继续挂起")
    try assertCondition(server.heldRequestCount == HttpServer.maxHeldRequests, "挤掉最老的之后应保持在上限")
    crowd.forEach { $0.close() }
    try assertCondition(waitUntil(2) { server.heldRequestCount == 0 }, "全部断开后不应残留等待者")
}

/// The phone's requests ride one kept-alive TCP connection, in the shape the web client sends them:
/// a text/plain JSON body and the token in `?t=`, so no CORS preflight is ever needed.
private func checkHTTPKeepAlive(server: HttpServer, controller: DouyinController, port: Int, token: String) throws {
    func action(_ name: String, token: String) -> String {
        let body = "{\"action\":\"\(name)\"}"
        return "POST /api/action?t=\(token) HTTP/1.1\r\nHost: x\r\nContent-Type: text/plain;charset=UTF-8\r\n" +
            "Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
    }
    func status(_ query: String = "", connection: String? = nil) -> String {
        "GET /api/status?t=\(token)\(query) HTTP/1.1\r\nHost: x\r\n" + (connection.map { "Connection: \($0)\r\n" } ?? "") + "\r\n"
    }
    func revision(_ response: RawHTTPResponse?) -> UInt64? { (response?.json?["rev"] as? NSNumber)?.uint64Value }
    func keptAlive(_ response: RawHTTPResponse?) -> Bool {
        response?.headers["connection"] == "keep-alive" && response?.headers["keep-alive"] == "timeout=\(Int(HttpServer.idleTimeout))"
    }

    let acceptedBefore = server.acceptedConnectionCount
    let phone = try RawHTTPConnection(port: port)
    defer { phone.close() }

    for (name, label) in [("next", "上滑 · 下一条"), ("fullscreen", "全屏"), ("next", "上滑 · 下一条")] {
        phone.send(action(name, token: token))
        let reply = phone.readResponse(timeout: 2)
        try assertCondition(reply?.statusCode == 200 && reply?.json?["ok"] as? Bool == true && keptAlive(reply) &&
                            reply?.headers["access-control-allow-origin"] == "*" && controller.remoteActivity().actionLabel == label,
                            "text/plain + ?t= 的动作应在同一连接上成功并保持连接")
        phone.send(status())
        let polled = phone.readResponse(timeout: 2)
        try assertCondition(polled?.statusCode == 200 && revision(polled) != nil && keptAlive(polled), "同一连接上的 /api/status 应成功")
    }

    // Two requests in one write, then one request split mid-body across two writes.
    phone.send(action("next", token: token) + status())
    let first = phone.readResponse(timeout: 2), second = phone.readResponse(timeout: 2)
    try assertCondition(first?.json?["ok"] as? Bool == true && revision(second) != nil, "粘在一起的两个请求应依次各得一个响应")
    let split = action("fullscreen", token: token)
    let cut = split.index(split.endIndex, offsetBy: -6)
    phone.send(String(split[..<cut]))
    try assertCondition(phone.readResponse(timeout: 0.2) == nil, "请求体未收齐时不应响应")
    phone.send(String(split[cut...]))
    try assertCondition(phone.readResponse(timeout: 2)?.json?["ok"] as? Bool == true, "分两次到达的请求应在收齐后响应")

    // A rejected token answers 401 without costing the connection; HEAD errors must never emit a body that corrupts the next reply.
    phone.send(action("next", token: "00000000000000000000000000000000"))
    let denied = phone.readResponse(timeout: 2)
    try assertCondition(denied?.statusCode == 401 && keptAlive(denied), "错误 ?t= 应返回 401 且连接继续可用")
    phone.send("HEAD /api/status HTTP/1.1\r\nHost: x\r\n\r\n" + status())
    let headDenied = phone.readResponse(timeout: 2, headOnly: true)
    let afterHead = phone.readResponse(timeout: 2)
    try assertCondition(headDenied?.statusCode == 401 && keptAlive(headDenied) && afterHead?.statusCode == 200 && revision(afterHead) != nil,
                        "HEAD 401 不得发送正文，同一连接上的下一条 GET 响应应正常解析")

    // A long poll is held past nothing but its own wait, then the same connection carries the next action.
    phone.send(status())
    let latest = revision(phone.readResponse(timeout: 2)) ?? 0
    phone.send(status("&wait=10&rev=\(latest)"))
    try assertCondition(waitUntil(2) { server.heldRequestCount == 1 }, "同一连接上的长轮询应被挂起")
    try assertCondition(phone.readResponse(timeout: 0.3) == nil, "没有变化时长轮询不应返回")
    controller.startSleepTimer(seconds: 600)
    let woken = phone.readResponse(timeout: 2)
    controller.cancelSleepTimer()
    try assertCondition(woken?.statusCode == 200 && (revision(woken) ?? 0) > latest && keptAlive(woken), "状态变化后长轮询应返回且保持连接")
    try assertCondition(waitUntil(1) { server.heldRequestCount == 0 }, "长轮询返回后不应残留等待者")
    phone.send(action("next", token: token))
    try assertCondition(phone.readResponse(timeout: 2)?.json?["ok"] as? Bool == true, "长轮询返回后同一连接应能继续发动作")
    try assertCondition(server.acceptedConnectionCount == acceptedBefore + 1, "以上请求应全部复用同一条 TCP 连接")

    // The client may still end the connection itself.
    phone.send(status(connection: "close"))
    let farewell = phone.readResponse(timeout: 2)
    try assertCondition(farewell?.statusCode == 200 && farewell?.headers["connection"] == "close" && farewell?.headers["keep-alive"] == nil,
                        "Connection: close 的请求应正常响应并声明关闭")
    try assertCondition(phone.closesWithoutMore(timeout: 1), "Connection: close 响应后服务端应关闭连接")

    let legacy = try RawHTTPConnection(port: port)
    defer { legacy.close() }
    legacy.send("GET /api/status?t=\(token) HTTP/1.0\r\nHost: x\r\n\r\n")
    let legacyReply = legacy.readResponse(timeout: 2)
    try assertCondition(legacyReply?.statusCode == 200 && legacyReply?.headers["connection"] == "close" && legacy.closesWithoutMore(timeout: 1),
                        "未声明 keep-alive 的 HTTP/1.0 请求应在响应后关闭")
}

// MARK: - Offscreen Window Previews

/// Renders the main window states to 2x PNGs without creating a window, activating the app, or starting the server.
@MainActor
private func runRenderPreviewMode(outputPath: String) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)

    let outputDir = URL(fileURLWithPath: (outputPath as NSString).expandingTildeInPath, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
    } catch {
        fputs("无法创建预览目录: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

    let configStore = ConfigStore(ephemeralForSmokeTest: true)
    let controller = DouyinController(configStore: configStore, isDryRunSmokeTest: true)
    var written: [String: Any] = [:]
    guard let wallpaper = PreviewWallpaper.image(blurSigma: 0),
          let clearBackdrop = PreviewWallpaper.image(blurSigma: 3),
          let frostedBackdrop = PreviewWallpaper.image(blurSigma: 20) else {
        fputs("无法渲染预览壁纸\n", stderr)
        exit(1)
    }

    for scene in MainWindowPreviewScene.allCases {
        let viewModel = MainWindowViewModel(configStore: configStore, controller: controller, loadsLiveState: false)
        scene.configure(viewModel)
        let level = GlassLevel(percent: viewModel.glassOpacity)
        // Offscreen renders cannot sample a backdrop, so the wallpaper blurred like the chosen glass stands in for the desktop.
        let content = MainWindowView(viewModel: viewModel)
            .background(alignment: .topLeading) {
                (level.isClear ? clearBackdrop : frostedBackdrop)
                    .offset(x: -PreviewWallpaper.margin, y: -PreviewWallpaper.margin)
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(PreviewWallpaper.margin)
            .background(alignment: .topLeading) { wallpaper }
            .environment(\.colorScheme, scene.colorScheme)
            .environment(\.displayScale, 2)
            .environment(\.isSnapshot, true)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2

        let fileURL = outputDir.appendingPathComponent(scene.fileName, isDirectory: false)
        guard let cgImage = renderer.cgImage,
              let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
            fputs("渲染失败: \(scene.fileName)\n", stderr)
            exit(1)
        }
        do {
            try png.write(to: fileURL, options: .atomic)
        } catch {
            fputs("写入失败: \(fileURL.path) \(error.localizedDescription)\n", stderr)
            exit(1)
        }
        written[scene.fileName] = ["path": fileURL.path, "pixelWidth": cgImage.width, "pixelHeight": cgImage.height, "bytes": png.count]
    }

    printJSON(["ok": true, "previews": written])
    exit(0)
}

/// A deliberately busy desktop, bright highlights next to deep shadows, so text on the glass is tested against both.
private struct PreviewWallpaper: View {
    static let margin: CGFloat = 28
    static let canvas = CGSize(width: MainWindowLayout.width + margin * 2, height: 860)

    /// Core Image does the blur; SwiftUI's blur tiles badly inside `ImageRenderer` at this size.
    @MainActor
    static func image(blurSigma: Double) -> Image? {
        let renderer = ImageRenderer(content: PreviewWallpaper().frame(width: canvas.width, height: canvas.height))
        renderer.scale = 2
        guard let sharp = renderer.cgImage else { return nil }
        let source = CIImage(cgImage: sharp)
        let output = blurSigma > 0
            ? source.clampedToExtent().applyingGaussianBlur(sigma: blurSigma * 2).cropped(to: source.extent)
            : source
        guard let cgImage = CIContext().createCGImage(output, from: source.extent) else { return nil }
        return Image(decorative: cgImage, scale: 2)
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.98, green: 0.84, blue: 0.62), Color(red: 0.86, green: 0.36, blue: 0.42), Color(red: 0.16, green: 0.18, blue: 0.36)],
                startPoint: .topTrailing,
                endPoint: .bottomLeading
            )
            Circle().fill(Color.white.opacity(0.85)).frame(width: 260).offset(x: -150, y: -260).blur(radius: 40)
            Circle().fill(Color(red: 0.07, green: 0.08, blue: 0.12)).frame(width: 300).offset(x: 170, y: 120).blur(radius: 50)
            Circle().fill(Color(red: 0.55, green: 0.85, blue: 0.95).opacity(0.8)).frame(width: 220).offset(x: 120, y: 380).blur(radius: 40)
        }
    }
}

// MARK: - Dock Application Delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSToolbarDelegate {
    private static let pairingItemID = NSToolbarItem.Identifier("com.melomei.couchswipe.pairing")

    private let configStore = ConfigStore()
    private lazy var controller = DouyinController(configStore: configStore)
    private lazy var server = HttpServer(configStore: configStore, controller: controller, enableBonjour: true)
    private lazy var viewModel = MainWindowViewModel(configStore: configStore, controller: controller)

    private var window: NSWindow!
    private var dockBadgeTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.mainMenu = buildMainMenu()

        controller.onStateDidChange = { [weak self] in
            guard let self else { return }
            self.updateDockBadge()
            if self.isWindowVisible {
                self.viewModel.refreshSnapshot()
            }
        }
        controller.startAudioMonitoring()

        do {
            let bound = try server.start(port: configStore.port)
            viewModel.setServerState(running: true, port: bound, error: nil)
        } catch {
            viewModel.setServerState(running: false, port: configStore.port, error: error.localizedDescription)
        }

        window = buildMainWindow()
        showMainWindow()

        // The window is usually closed while the phone drives playback, so the sleep countdown lives on the Dock tile.
        updateDockBadge()
        dockBadgeTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.updateDockBadge()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showMainWindow()
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        dockBadgeTimer?.invalidate()
        viewModel.stopLivePolling()
        controller.cancelSleepTimer(notify: false)
        server.stop()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if isWindowVisible {
            viewModel.startLivePolling()
        } else {
            viewModel.stopLivePolling()
        }
    }

    private var isWindowVisible: Bool {
        window?.occlusionState.contains(.visible) == true
    }

    @objc private func showMainWindow() {
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        viewModel.startLivePolling()
    }

    private func buildMainWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: MainWindowLayout.width, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "躺刷"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // A compact toolbar gives the title strip room for the glass pairing button and centres the traffic lights in it.
        let toolbar = NSToolbar(identifier: "com.melomei.couchswipe.main")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
        // SwiftUI draws the glass base; a see-through window lets that glass sample the desktop behind it.
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        // Only the title strip drags the window, so the sliders never move it.
        window.isMovableByWindowBackground = false
        window.tabbingMode = .disallowed
        // The Window menu has its own ⌘0 item that also works while the window is closed.
        window.isExcludedFromWindowsMenu = true
        // Closing only hides the window; the remote server keeps serving the phone until ⌘Q.
        window.isReleasedWhenClosed = false

        let titlebarHeight = window.frame.height - window.contentLayoutRect.height
        let hostingView = NSHostingView(rootView: MainWindowView(viewModel: viewModel, titlebarHeight: titlebarHeight))
        // The root view fixes its width and hugs its height, so the window follows the content without animating.
        hostingView.sizingOptions = [.minSize, .intrinsicContentSize, .maxSize]
        window.contentView = hostingView
        window.setContentSize(hostingView.fittingSize)
        window.delegate = self
        window.center()
        return window
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.pairingItemID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard itemIdentifier == Self.pairingItemID else { return nil }
        // A plain bordered toolbar item becomes a native Liquid Glass button on macOS 26+.
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.image = NSImage(systemSymbolName: "qrcode", accessibilityDescription: "手机扫码配对")
        item.label = "配对"
        item.toolTip = "手机扫码配对"
        item.isBordered = true
        item.target = self
        item.action = #selector(togglePairing)
        return item
    }

    @objc private func togglePairing() {
        if viewModel.pairingVisible {
            viewModel.hidePairing()
        } else {
            viewModel.showPairing()
        }
    }

    @objc private func checkForUpdatesFromMenu() {
        viewModel.checkForUpdatesManually()
        showMainWindow()
    }

    private func buildMainMenu() -> NSMenu {
        let mainMenu = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于躺刷", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        let updateItem = appMenu.addItem(withTitle: "检查更新…", action: #selector(checkForUpdatesFromMenu), keyEquivalent: "")
        updateItem.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏躺刷", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "隐藏其他", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "全部显示", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出躺刷", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        addSubmenu(appMenu, titled: "躺刷", to: mainMenu)

        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        addSubmenu(editMenu, titled: "编辑", to: mainMenu)

        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(.separator())
        let showItem = windowMenu.addItem(withTitle: "躺刷", action: #selector(showMainWindow), keyEquivalent: "0")
        showItem.target = self
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "前置全部窗口", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        addSubmenu(windowMenu, titled: "窗口", to: mainMenu)
        NSApp.windowsMenu = windowMenu

        return mainMenu
    }

    private func addSubmenu(_ submenu: NSMenu, titled title: String, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        menu.addItem(item)
    }

    private func updateDockBadge() {
        let remaining = controller.sleepTimerSnapshot().remainingSec
        NSApp.dockTile.badgeLabel = remaining > 0 ? "\(max(1, Int(ceil(Double(remaining) / 60.0))))分" : nil
    }
}

// MARK: - Entry Point

// Electron hosts set this for their own helpers. CouchSwipe launches GUI applications.
unsetenv("ELECTRON_RUN_AS_NODE")
let arguments = CommandLine.arguments
if arguments.dropFirst().first == "--install-staged-update" {
    guard arguments.count == 4, let oldPID = pid_t(arguments[2]), let stagingID = UUID(uuidString: arguments[3]) else {
        exit(2)
    }
    exit(UpdateManager.installStagedUpdate(oldPID: oldPID, stagingID: stagingID) ? EXIT_SUCCESS : EXIT_FAILURE)
} else if arguments.contains("--check") {
    runCheckMode()
} else if arguments.contains("--smoke-test") {
    runSmokeTestMode()
} else if let flagIndex = arguments.firstIndex(of: "--render-preview") {
    guard flagIndex + 1 < arguments.count else {
        fputs("用法: --render-preview <输出目录>\n", stderr)
        exit(2)
    }
    MainActor.assumeIsolated {
        runRenderPreviewMode(outputPath: arguments[flagIndex + 1])
    }
} else {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
