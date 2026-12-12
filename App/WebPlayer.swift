import SwiftUI
import WebKit
import os

/// Hosts the FreeTube-style web player (App/Player: YouTube.js + BotGuard PO tokens + SABR + Shaka Player).
/// The page is loaded with base URL https://www.youtube.com, so its InnerTube/BotGuard/googlevideo requests are
/// the same-origin and CORS-allowed ones YouTube's own site makes. Cookies are blocked for every request and the
/// data store is in-memory only, so nothing persists between videos or launches.
///
/// One player for the app: SwiftUI can rebuild a WatchView (e.g. on rotation), and a per-view player would then
/// start a second page and stream twice. Whichever WatchView is showing attaches the web view.
@MainActor @Observable
final class WebPlayer: NSObject {
    static let shared = WebPlayer()

    /// App-controlled fullscreen (see `exitFullscreen`); survives a rebuilt WatchView.
    private(set) var isFullscreen = false
    /// Bumped once a rotation has settled; WatchView re-lays its page out with it (SwiftUI kept the page at the
    /// landscape width after leaving fullscreen).
    private(set) var layoutTick = 0
    /// Video currently loaded in the page.
    @ObservationIgnored private(set) var videoId: String?
    /// WatchViews on screen; the player pauses once none is.
    @ObservationIgnored var holders = 0

    @ObservationIgnored let webView: WKWebView
    @ObservationIgnored var onMessage: ([String: Any]) -> Void = { _ in }
    @ObservationIgnored private var booted = false
    @ObservationIgnored private var queued: [String] = []
    @ObservationIgnored private var started = false

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        // Same user agent as Mobile Safari. The web view's default lacks "Version/… Safari/…", so YouTube would see
        // a client that matches no real browser.
        let os = UIDevice.current.systemVersion.split(separator: ".").prefix(2).joined(separator: ".")
        config.applicationNameForUserAgent = "Version/\(os) Mobile/15E148 Safari/604.1"
        webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        super.init()
        config.userContentController.add(MessageProxy(self), name: "ft")
    }

    /// Moves the web view into `container` (the showing WatchView's player slot).
    /// Pinned with constraints, not a copied frame: the container can still have its old (landscape) size at
    /// attach time, and a stale frame left the page laid out landscape-wide after leaving fullscreen.
    func attach(to container: UIView) {
        guard webView.superview !== container else { return }
        if webView.superview != nil { onMessage(["type": "log", "level": "info", "msg": "player view moved to a new slot"]) }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }

    /// Player fullscreen is app-controlled (iPhone WebKit only offers the AVKit video view, which drops Shaka's UI
    /// and ignores the app's orientation). `ftFullscreen(false)` tells the page it ended.
    func exitFullscreen() { run("ftFullscreen(false)") }

    func start() async {
        guard !started else { return }
        started = true
        let ucc = webView.configuration.userContentController
        let noCookies = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block-cookies"}}]"#
        do {
            if let rules = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "ft-no-cookies", encodedContentRuleList: noCookies) {
                ucc.add(rules)
            }
        } catch {
            emit("log", "content rules failed: \(error.localizedDescription)")
        }
        guard let html = Self.resource("player", "html"), let js = Self.resource("player", "js") else {
            return emit("error", "player files missing from the app bundle")
        }
        ucc.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        webView.loadHTMLString(html, baseURL: URL(string: "https://www.youtube.com/")!)
    }

    /// `invidious`: instance the player falls back to (its `local=true` proxy) when YouTube withholds media.
    func load(videoId: String, start: Double, invidious: URL?) {
        self.videoId = videoId
        run("ftLoad(\(Self.json(["videoId": videoId, "start": start, "segments": [], "invidious": invidious?.absoluteString ?? ""])))")
    }

    func setSegments(_ segments: [SponsorBlock.Segment]) {
        let list = segments.map { ["start": $0.start, "end": $0.end, "category": $0.category] as [String: Any] }
        run("ftSegments(\(Self.json(list)))")
    }

    func pause() { run("ftPause()") }

    /// Fullscreen of a wide video is landscape-only, even with portrait orientation lock on (the app forces the
    /// rotation; the lock only stops rotation from device motion). Leaving fullscreen goes back to portrait.
    /// Fullscreen enter/exit can report more than once while WebKit animates; rotate once, after it settles,
    /// to one fixed orientation so the system does not bounce between candidates.
    private static var pendingRotation: DispatchWorkItem?
    static func setLandscape(_ landscape: Bool) {
        pendingRotation?.cancel()
        let work = DispatchWorkItem {
            let mask: UIInterfaceOrientationMask = landscape ? .landscapeRight : .allButUpsideDown
            guard AppDelegate.orientations != mask else { return }
            AppDelegate.orientations = mask
            for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
                // Mask first: UIKit rejects a request for an orientation the view controllers do not yet allow
                // (that is why leaving fullscreen stayed landscape).
                scene.windows.forEach { $0.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations() }
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscapeRight : .portrait)) { error in
                    Logger(subsystem: "FreeTube", category: "player").error("rotation failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        pendingRotation = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { shared.layoutTick += 1; shared.relayout() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { shared.relayout() }
    }

    /// After a rotation the web view can keep its old (landscape) layout; force a fresh one and log the sizes.
    func relayout() {
        webView.superview?.layoutIfNeeded()
        webView.setNeedsLayout()
        webView.layoutIfNeeded()
        webView.scrollView.setZoomScale(1, animated: false)
        let win = webView.window?.bounds.size ?? .zero
        let native = "window \(Int(win.width))x\(Int(win.height)), slot \(Int(webView.superview?.bounds.width ?? -1))x\(Int(webView.superview?.bounds.height ?? -1)), web view \(Int(webView.bounds.width))x\(Int(webView.bounds.height)), zoom \(webView.scrollView.zoomScale)"
        webView.evaluateJavaScript("window.dispatchEvent(new Event('resize')); ftRedrawVideo(); `page ${innerWidth}x${innerHeight}, video ${document.getElementById('video').clientWidth}`") { [weak self] result, _ in
            self?.onMessage(["type": "log", "level": "info", "msg": "layout: \(native), \(result as? String ?? "?")"])
        }
    }

    private func run(_ js: String) {
        if booted { webView.evaluateJavaScript(js) } else { queued.append(js) }
    }

    fileprivate func received(_ body: Any) {
        guard let m = body as? [String: Any] else { return }
        if m["type"] as? String == "fullscreen" {
            let on = m["on"] as? Bool ?? false, wide = m["wide"] as? Bool ?? true
            onMessage(["type": "log", "level": "info", "msg": "fullscreen \(on ? "on" : "off")\(wide ? "" : " (tall video)")"])
            isFullscreen = on
            Self.setLandscape(on && wide)
        }
        if m["type"] as? String == "boot" {
            booted = true
            queued.forEach { webView.evaluateJavaScript($0) }
            queued = []
        }
        onMessage(m)
    }

    private func emit(_ type: String, _ msg: String) { onMessage(["type": type, "msg": msg]) }

    private static func resource(_ name: String, _ ext: String) -> String? {
        Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Player")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    private static func json(_ o: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: o)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }
}

/// WKUserContentController retains its handlers; this keeps it from retaining the player.
private final class MessageProxy: NSObject, WKScriptMessageHandler {
    weak var target: WebPlayer?
    init(_ target: WebPlayer) { self.target = target }

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = message.body
        MainActor.assumeIsolated { target?.received(body) }
    }
}

/// A slot the shared player's web view is attached to. Only a slot that is on screen claims it: a closing
/// WatchView used to grab it back after the returning one had, leaving it off-window, where iOS throttles the page
/// (PO token minting took 21 s). `attachTick` changes re-claim it (WatchView bumps it on appear).
struct WebPlayerView: UIViewRepresentable {
    let player: WebPlayer
    var attachTick = 0

    final class Slot: UIView {
        weak var player: WebPlayer?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { player?.attach(to: self) }
        }
    }

    func makeUIView(context: Context) -> Slot {
        let v = Slot()
        v.backgroundColor = .black
        v.player = player
        return v
    }
    func updateUIView(_ view: Slot, context: Context) {
        if view.window != nil { player.attach(to: view) }
    }
}
