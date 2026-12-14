import UIKit
import WebKit

// Capture contacts before WKWebView can also deliver them as browser gestures.
private final class TouchSurface: UIView {
    weak var browser: WKWebView?
    private var ids: [ObjectIdentifier: Int] = [:]
    private var nextID = 2

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        isOpaque = false
        backgroundColor = .clear
        NotificationCenter.default.addObserver(self, selector: #selector(cancelAll),
            name: UIApplication.willResignActiveNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc func cancelAll() {
        guard !ids.isEmpty else { return }
        ids.removeAll()
        lastSample.removeAll()
        browser?.evaluateJavaScript("window.__fullViewInput?.('cancel', [])", completionHandler: nil)
    }

    // Each UIKit callback can contain several hardware samples per finger.
    // Pass them across the WebKit boundary together, without a display timer.
    private enum Phase: Int { case start, move, end, cancel }
    private var lastSample: [Int: TimeInterval] = [:]

    private func send(_ phase: Phase, _ touches: Set<UITouch>, _ event: UIEvent?) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        var rows = [[Double]]()
        for touch in touches {
            let key = ObjectIdentifier(touch)
            if phase == .start {
                ids[key] = nextID
                nextID += 1
            }
            guard let id = ids[key] else { continue }
            var samples = event?.coalescedTouches(for: touch) ?? []
            if samples.isEmpty || samples.last!.timestamp < touch.timestamp {
                samples.append(touch)
            }
            for (index, sample) in samples.enumerated() {
                let kind: Phase
                if phase == .start && index == 0 {
                    kind = .start
                } else if (phase == .end || phase == .cancel) && index == samples.count - 1 {
                    kind = phase
                } else {
                    kind = .move
                    if let previous = lastSample[id], sample.timestamp <= previous { continue }
                }
                let p = sample.preciseLocation(in: self)
                let pressure = sample.maximumPossibleForce > 0 ? sample.force / sample.maximumPossibleForce : 0.5
                rows.append([Double(id), Double(p.x / bounds.width), Double(p.y / bounds.height),
                             Double(sample.majorRadius / bounds.width), Double(pressure),
                             sample.timestamp * 1000, Double(kind.rawValue)])
                lastSample[id] = sample.timestamp
            }
            if phase == .end || phase == .cancel {
                ids.removeValue(forKey: key)
                lastSample.removeValue(forKey: id)
            }
        }
        guard !rows.isEmpty, let data = try? JSONSerialization.data(withJSONObject: rows) else { return }
        let json = String(decoding: data, as: UTF8.self)
        browser?.evaluateJavaScript("window.__fullViewSamples?.(\(json))", completionHandler: nil)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { send(.start, touches, event) }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { send(.move, touches, event) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { send(.end, touches, event) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { send(.cancel, touches, event) }

    static let script = #"""
(() => {
  const active = new Map();
  const opts = { bubbles: true, composed: true, cancelable: true };
  function hit(x, y) {
    let win = window, target, ox = 0, oy = 0;
    for (;;) {
      const doc = win.document;
      target = doc.elementFromPoint(x - ox, y - oy) || doc.documentElement;
      if (!target || target.tagName !== 'IFRAME' || !target.contentDocument) break;
      const rect = target.getBoundingClientRect();
      ox += rect.left + target.clientLeft;
      oy += rect.top + target.clientTop;
      win = target.contentWindow;
    }
    return {win, target, ox, oy};
  }

  // Some WebKit versions expose TouchEvent without a usable constructor.
  function touchEvent(win, type, fields) {
    try {
      const e = new win.TouchEvent(type, {...opts, ...fields});
      if (e.changedTouches.length) return e;
    } catch {}
    const e = new win.Event(type, opts);
    for (const [key, list] of Object.entries(fields)) {
      list.item = i => list[i] || null;
      Object.defineProperty(e, key, {value: list});
    }
    return e;
  }

  // Dispatch every real sample once, including to clients that only listen
  // for pointermove. Keep simultaneous fingers in one changedTouches list.
  const phases = ['start', 'move', 'end', 'cancel'];
  window.__fullViewSamples = rows => {
    rows.sort((a,b) => a[5] - b[5] || a[6] - b[6] || a[0] - b[0]);
    for (let i = 0; i < rows.length;) {
      const time = rows[i][5], kind = rows[i][6];
      let j = i + 1;
      while (j < rows.length && rows[j][5] === time && rows[j][6] === kind) ++j;
      window.__fullViewInput(phases[kind], rows.slice(i, j));
      i = j;
    }
  };

  window.__fullViewInput = (phase, rows) => {
    const ending = phase === 'end' || phase === 'cancel';
    const viewport = window.visualViewport;
    const w = viewport?.width || innerWidth, h = viewport?.height || innerHeight;
    const groups = new Map(), now = performance.now();
    if (phase === 'cancel' && !rows.length) rows = Array.from(active.values(), s => s.row);
    for (const row of rows) {
      const [id, u, v, radius, force, nativeTime] = row;
      const x = u * w, y = v * h;
      if (phase === 'start') {
        const s = hit(x, y);
        if (!s.target) continue;
        for (const other of active.values()) other.tap = false;
        Object.assign(s, {x, y, start: now, primary: !active.size, tap: !active.size});
        active.set(id, s);
      }
      const s = active.get(id);
      if (!s) continue;
      const {target, win, ox, oy} = s;
      s.row = row;
      if (Math.hypot(x-s.x, y-s.y) > 10) s.tap = false;
      const clientX = x - ox, clientY = y - oy;
      const pos = {clientX, clientY, screenX: x, screenY: y};
      const r = Math.max(1, radius * w);
      const point = {...pos, identifier: id, target, pageX: clientX + win.scrollX,
        pageY: clientY + win.scrollY, radiusX: r, radiusY: r, rotationAngle: 0,
        force: ending ? 0 : force};
      try { s.touch = new win.Touch(point); } catch { s.touch = point; }
      if (ending) active.delete(id);
      if (!groups.has(target)) groups.set(target, []);
      groups.get(target).push(s);
      const type = {start:'pointerdown', move:'pointermove', end:'pointerup', cancel:'pointercancel'}[phase];
      if (win.PointerEvent) {
        const e = new win.PointerEvent(type, {...opts, ...pos, pointerId: id, pointerType:'touch',
          isPrimary: s.primary, width: r*2, height: r*2, pressure: point.force,
          buttons: ending ? 0 : 1, button: phase === 'move' ? -1 : 0});
        Object.defineProperty(e, "nativeTimeStamp", {value: nativeTime});
        if (!target.dispatchEvent(e)) s.tap = false;
      }
    }
    for (const [target, changed] of groups) {
      const {win} = changed[0];
      const touches = Array.from(active.values()).filter(s => s.win === win).map(s => s.touch);
      const e = touchEvent(win, 'touch' + phase, {touches,
        targetTouches: touches.filter(t => t.target === target),
        changedTouches: changed.map(s => s.touch)});
      Object.defineProperty(e, 'nativeTimeStamp', {value: Math.max(...changed.map(s => s.row[5]))});
      if (!target.dispatchEvent(e)) for (const s of changed) s.tap = false;
      for (const s of changed) {
        if (phase === 'end' && s.tap && now - s.start < 600 && target.isConnected) {
          target.dispatchEvent(new win.MouseEvent('click', {...opts, view: win, detail: 1,
            clientX: s.touch.clientX, clientY: s.touch.clientY, button: 0}));
        }
      }
    }
  };
  window.addEventListener('pagehide', () => active.clear());
})();
"""#
}

// MARK: –– 浏览器控制器
class BrowserViewController: UIViewController, WKNavigationDelegate, UITextFieldDelegate {
    private let surface = TouchSurface(frame: .zero)
    private var webView: WKWebView!
    private var urlTextField: UITextField!

    // 1. 隐藏状态栏
    override var prefersStatusBarHidden: Bool { true }

    // 2. 延迟底部手势
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { return [.top, .bottom] }

    override func viewDidLoad() {
        super.viewDidLoad()

        // 3. 全屏创建 WKWebView
        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(WKUserScript(source: TouchSurface.script,
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: view.bounds, configuration: config)
        webView.navigationDelegate = self
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]

        // 4. 取消 Safe Area 对 content 的自动 inset
        if #available(iOS 11.0, *) {
            webView.scrollView.contentInsetAdjustmentBehavior = .never
        } else {
            automaticallyAdjustsScrollViewInsets = false
        }
        view.addSubview(webView)
        surface.frame = view.bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        surface.browser = webView
        view.addSubview(surface)

        // —— 新增：在中间创建一个 UITextField —— //
        urlTextField = UITextField()
        urlTextField.borderStyle = .roundedRect
        urlTextField.placeholder = "https://example.com"
        urlTextField.keyboardType = .URL
        urlTextField.clearButtonMode = .whileEditing
        urlTextField.textAlignment = .center
        urlTextField.delegate = self
        urlTextField.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(urlTextField)

        // 5. 约束：宽 250，高 40，水平垂直居中
        NSLayoutConstraint.activate([
            urlTextField.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            urlTextField.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            urlTextField.widthAnchor.constraint(equalToConstant: 250),
            urlTextField.heightAnchor.constraint(equalToConstant: 40)
        ])
    }

    func toggleInput() {
        guard urlTextField.alpha == 0 else { return }
        surface.cancelAll()
        surface.isHidden.toggle()
        let label = UILabel()
        label.text = surface.isHidden ? "  WebKit 触控  " : "  原生触控  "
        label.textColor = .white
        label.backgroundColor = UIColor.black.withAlphaComponent(0.75)
        label.sizeToFit()
        label.center = view.center
        view.addSubview(label)
        UIView.animate(withDuration: 0.3, delay: 0.8, options: [], animations: {
            label.alpha = 0
        }, completion: { _ in label.removeFromSuperview() })
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        surface.cancelAll()
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
            decisionHandler(.cancel)
        } else {
            decisionHandler(.allow)
        }
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 6. 通知系统更新手势延迟
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
    }

    // MARK: –– UITextFieldDelegate
    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()

        // 7. 读取输入，补全协议头并加载
        if var input = textField.text?.trimmingCharacters(in: .whitespacesAndNewlines),
           !input.isEmpty {
            if !input.hasPrefix("http://") && !input.hasPrefix("https://") {
                input = "https://\(input)"
            }
            if let url = URL(string: input) {
                webView.load(URLRequest(url: url))
            }
        }

        // 8. 输入完后隐藏文本框（可根据需求改为保留或再次显示）
        UIView.animate(withDuration: 0.25) {
            textField.alpha = 0
        }
        return true
    }
}

// Observe after normal dispatch. No recognizer competes with gameplay or delays touches.
final class FullViewWindow: UIWindow {
    private var corners: [ObjectIdentifier: CGPoint] = [:]
    private var firstDown: TimeInterval = 0
    private var pending: Timer?

    private func resetHold() {
        pending?.invalidate()
        pending = nil
        corners.removeAll()
    }

    override func sendEvent(_ event: UIEvent) {
        super.sendEvent(event)
        guard event.type == .touches, let touches = event.allTouches else { return }
        if corners.isEmpty && !touches.contains(where: { $0.phase == .began }) { return }
        guard touches.count <= 2 else { resetHold(); return }

        for touch in touches {
            let key = ObjectIdentifier(touch)
            let p = touch.location(in: self)
            guard touch.type == .direct, p.y <= 48, p.x <= 48 || p.x >= bounds.width - 48 else {
                resetHold()
                return
            }
            switch touch.phase {
            case .began:
                if corners.isEmpty { firstDown = touch.timestamp }
                guard abs(touch.timestamp - firstDown) <= 0.35 else { resetHold(); return }
                corners[key] = p
            case .stationary, .moved:
                guard let start = corners[key], hypot(p.x - start.x, p.y - start.y) <= 8 else {
                    resetHold()
                    return
                }
            default:
                resetHold()
                return
            }
        }
        guard corners.count == 2, pending == nil else { return }
        let mid = bounds.midX
        guard corners.values.contains(where: { $0.x < mid }),
              corners.values.contains(where: { $0.x > mid }) else { resetHold(); return }
        pending = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.resetHold()
            guard UIApplication.shared.applicationState == .active else { return }
            (self.rootViewController as? BrowserViewController)?.toggleInput()
        }
    }
}

// MARK: –– 应用入口
@main
class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(
      _ application: UIApplication,
      didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        window = FullViewWindow(frame: UIScreen.main.bounds)
        window?.rootViewController = BrowserViewController()
        window?.makeKeyAndVisible()
        return true
    }
}
