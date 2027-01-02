import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

/// Background, non-focus Safari DOM reader & executor using hardcoded JS templates over Apple Events.
/// Never accepts arbitrary JS strings from models/MCP, blocks auth/payment/password DOM mutations,
/// aligns screen coordinates via `AXWebArea`, pins `(windowID, tabIndex)` during tasks,
/// and falls back to `AX` for native file sheets and elements it cannot reach. A sent click is never repeated.
final class SafariBridge {
    static let shared = SafariBridge()

    struct DOMItem {
        let uid: String
        let tag: String
        let axRole: String
        let label: String
        let isFileTrigger: Bool
        let frame: CGRect
        /// The label is typed or field content, not the name of a control.
        var fromValue = false
    }

    struct PinnedTab: Equatable {
        let windowID: Int
        let tabIndex: Int
        var host: String
    }

    private let stateLock = NSLock()
    private var pinnedTab: PinnedTab?
    private var cachedOrder: [DOMItem] = []
    /// An action found another element than the one observed: nothing was done, observe again.
    static let staleError = "Safari element changed before the action"

    /// The one way an element is named: the collector and the check before an action must agree.
    private static let elementNameJS = """
    function apName(el) {
      var isPwd = (el.tagName === 'INPUT' && (el.getAttribute('type') || '').toLowerCase() === 'password')
        || (el.getAttribute('autocomplete') || '').toLowerCase().indexOf('password') !== -1;
      var named = el.getAttribute('aria-label') || el.getAttribute('aria-placeholder') || el.getAttribute('placeholder') || el.getAttribute('title') || '';
      return (named || el.innerText || (isPwd ? 'Password' : (el.value || ''))).trim().replace(/\\s+/g, ' ').slice(0, 80);
    }
    """

    /// Pierces Shadow DOM to locate the real active element and finds the root contenteditable host.
    private static let deepActiveJS = """
    function deepActive() {
      var a = document.activeElement;
      while (a && a.shadowRoot && a.shadowRoot.activeElement) { a = a.shadowRoot.activeElement; }
      return a;
    }
    function editableRoot(el) {
      var cur = el;
      while (cur && cur.parentElement && cur.parentElement.isContentEditable) { cur = cur.parentElement; }
      return cur;
    }
    """

    private init() {}

    static func isSafari(_ app: NSRunningApplication?) -> Bool {
        (app?.bundleIdentifier ?? "").caseInsensitiveCompare("com.apple.Safari") == .orderedSame
    }

    func clearPin() {
        stateLock.lock()
        pinnedTab = nil
        cachedOrder = []
        stateLock.unlock()
    }

    func cachedItem(matchingPoint pt: CGPoint) -> DOMItem? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedOrder.first { $0.frame.insetBy(dx: -4, dy: -4).contains(pt) }
    }

    // MARK: - Safe JSON Literal & Sensitive URL Guard

    static func jsonLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes]),
              let arrStr = String(data: data, encoding: .utf8),
              arrStr.count >= 2 else {
            return "\"\""
        }
        let start = arrStr.index(after: arrStr.startIndex)
        let end = arrStr.index(before: arrStr.endIndex)
        return String(arrStr[start..<end])
    }

    static func isAuthOrSensitiveURL(_ rawURL: String) -> Bool {
        guard let u = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        let host = (u.host ?? "").lowercased()
        let path = u.path.lowercased()
        let sensitiveHosts = [
            "accounts.google.com", "appleid.apple.com", "idmsa.apple.com",
            "challenges.cloudflare.com", "checkout.stripe.com", "paypal.com"
        ]
        if sensitiveHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return true
        }
        let sensitivePaths = ["/signin", "/login", "/oauth", "/authorize", "/checkout", "/payment", "/captcha", "/verify"]
        return sensitivePaths.contains { path.contains($0) }
    }

    // MARK: - Native Sheet / Minimized / AXWebArea Geometry

    func hasNativeSheetOrMinimized(
        safariPID: pid_t,
        preferredWindowID: CGWindowID?
    ) -> (hasSheet: Bool, isMinimized: Bool, axWindow: AXUIElement?, webAreaFrame: CGRect?) {
        let root = AXUIElementCreateApplication(safariPID)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &ref) == .success,
              let axWins = ref as? [AXUIElement], !axWins.isEmpty else {
            return (false, false, nil, nil)
        }

        var hasSheet = false
        for w in axWins {
            let role = AX.string(w, kAXRoleAttribute) ?? ""
            let subrole = AX.string(w, kAXSubroleAttribute) ?? ""
            if role == "AXSheet" || subrole == "AXDialog" || subrole == "AXSheet" {
                hasSheet = true
            }
            for child in AX.children(w) {
                let cr = AX.string(child, kAXRoleAttribute) ?? ""
                if cr == "AXSheet" || cr == "AXDialog" {
                    hasSheet = true
                }
            }
        }

        var matchedWin: AXUIElement? = nil
        if let wid = preferredWindowID,
           let bounds = ScopeLock.onScreenWindows().first(where: { $0.windowID == wid })?.bounds {
            matchedWin = axWins.first { w in
                guard let f = AX.frame(w) else { return false }
                return abs(f.origin.x - bounds.origin.x) <= 16 &&
                       abs(f.origin.y - bounds.origin.y) <= 16 &&
                       abs(f.width - bounds.width) <= 16 &&
                       abs(f.height - bounds.height) <= 16
            }
        }
        if matchedWin == nil {
            matchedWin = axWins.first {
                let r = AX.string($0, kAXRoleAttribute) ?? ""
                let sr = AX.string($0, kAXSubroleAttribute) ?? ""
                return r == "AXWindow" && sr != "AXDialog" && sr != "AXSheet"
            } ?? axWins.first
        }

        guard let win = matchedWin else {
            return (hasSheet, false, nil, nil)
        }

        var minRef: CFTypeRef?
        let isMinimized = (AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minRef) == .success)
            && ((minRef as? Bool) == true)

        var webAreaFrame: CGRect? = nil
        var queue = [win]
        var idx = 0
        var seen = 0
        while idx < queue.count && seen < 160 {
            let el = queue[idx]; idx += 1; seen += 1
            if AX.string(el, kAXRoleAttribute) == "AXWebArea" {
                webAreaFrame = AX.frame(el)
                break
            }
            queue.append(contentsOf: AX.children(el))
        }
        return (hasSheet, isMinimized, win, webAreaFrame)
    }

    // MARK: - Timeout-Protected AppleScript Runner

    private func runAppleScript(_ source: String, timeout: TimeInterval = 4.5) -> (output: String?, error: String?) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        // Drains both pipes while it runs and kills a script that ignores the deadline.
        let res: ProcessRunner.Output
        do {
            res = try ProcessRunner.run(p, input: Data(source.utf8), timeout: timeout)
        } catch {
            return (nil, "Failed to run osascript: \(error.localizedDescription)")
        }
        if res.timedOut { return (nil, "Safari AppleScript timed out.") }

        let outStr = String(data: res.stdout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let errStr = String(data: res.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if res.status != 0 {
            if errStr.contains("-1743") {
                return (nil, "Allow Autopilot to control Safari in System Settings > Privacy & Security > Automation.")
            }
            if errStr.contains("Allow JavaScript from Apple Events") {
                return (nil, "Enable Safari > Develop > Allow JavaScript from Apple Events.")
            }
            return (nil, errStr.isEmpty ? "Safari AppleScript failed (\(res.status))." : errStr)
        }
        return (outStr, nil)
    }

    private func resolveActiveTab(preferredWindowID: CGWindowID?, enforceTaskPin: Bool) -> (pin: PinnedTab?, url: String, title: String, error: String?) {
        let winLookup: String
        if let wid = preferredWindowID {
            winLookup = "set w to window id \(wid)"
        } else {
            winLookup = "set w to front window"
        }
        let script = """
        tell application "Safari"
            if (count of windows) = 0 then error "No Safari window open"
            \(winLookup)
            set wid to id of w
            set tidx to index of current tab of w
            set u to URL of current tab of w
            set t to name of current tab of w
            return (wid as text) & "\\n" & (tidx as text) & "\\n" & u & "\\n" & t
        end tell
        """
        let (out, err) = runAppleScript(script)
        guard let out = out, err == nil else {
            return (nil, "", "", err ?? "Could not inspect Safari tab.")
        }
        let lines = out.components(separatedBy: "\n")
        guard lines.count >= 3,
              let wid = Int(lines[0].trimmingCharacters(in: .whitespaces)),
              let tidx = Int(lines[1].trimmingCharacters(in: .whitespaces)) else {
            return (nil, "", "", "Unexpected Safari tab metadata.")
        }
        let url = lines[2].trimmingCharacters(in: .whitespaces)
        let title = lines.count >= 4 ? lines[3...].joined(separator: " ") : ""
        let host = URL(string: url)?.host?.lowercased() ?? ""

        stateLock.lock()
        let currentPin = pinnedTab
        if enforceTaskPin, let existing = currentPin {
            if existing.windowID != wid || existing.tabIndex != tidx {
                stateLock.unlock()
                return (nil, url, title, "Safari tab changed during task (expected tab \(existing.tabIndex), now \(tidx)).")
            }
        } else if enforceTaskPin {
            pinnedTab = PinnedTab(windowID: wid, tabIndex: tidx, host: host)
        }
        stateLock.unlock()

        return (PinnedTab(windowID: wid, tabIndex: tidx, host: host), url, title, nil)
    }

    private func doJavaScript(_ js: String, inTab pin: PinnedTab) -> (result: String?, error: String?) {
        let script = """
        on run
            set jsCode to \(Self.jsonLiteral(js))
            tell application "Safari"
                return do JavaScript jsCode in tab \(pin.tabIndex) of window id \(pin.windowID)
            end tell
        end run
        """
        let res = runAppleScript(script)
        return (res.output, res.error)
    }

    // MARK: - DOM Collector (Shadow DOM + AXWebArea + Iframe Rects)

    func collectElements(
        app: NSRunningApplication,
        enforceTaskPin: Bool
    ) -> (items: [DOMItem], windowTitle: String, iframeRects: [CGRect], error: String?)? {
        // Whatever happens below, the previous observation's elements are no longer current.
        stateLock.lock()
        cachedOrder = []
        stateLock.unlock()
        let preferredWID = ScopeLock.shared.current?.windowID
        let axState = hasNativeSheetOrMinimized(safariPID: app.processIdentifier, preferredWindowID: preferredWID)
        if axState.hasSheet {
            return nil // Native macOS file picker / sheet is open; fall back to AX.
        }
        if axState.isMinimized {
            return ([], "Minimized", [], "Safari window is minimized in Dock — unminimize it (it can stay behind other windows).")
        }

        let tabInfo = resolveActiveTab(preferredWindowID: preferredWID, enforceTaskPin: enforceTaskPin)
        guard let pin = tabInfo.pin, tabInfo.error == nil else {
            return ([], tabInfo.title, [], tabInfo.error)
        }
        if Self.isAuthOrSensitiveURL(tabInfo.url) {
            return nil // Protect login/verify/payment pages with read-only AX + Guard instead of synthetic JS.
        }

        let (rawJSON, jsErr) = doJavaScript(Self.collectorJS(pass: String(UUID().uuidString.prefix(8))), inTab: pin)
        guard let jsonStr = rawJSON, jsErr == nil,
              let data = jsonStr.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let innerW = (parsed["innerW"] as? Double) ?? 0
        let pageTitle = (parsed["title"] as? String) ?? tabInfo.title
        let webArea: CGRect
        if let wa = axState.webAreaFrame, wa.width > 10, wa.height > 10 {
            webArea = wa
        } else if let wf = axState.axWindow.flatMap({ AX.frame($0) }), wf.width > 20, wf.height > 60 {
            webArea = CGRect(x: wf.minX, y: wf.minY + 52, width: wf.width, height: wf.height - 52)
        } else {
            return nil
        }

        let zoom = (innerW > 0 && webArea.width > 0) ? (webArea.width / innerW) : 1.0
        func mapRect(_ d: [String: Any]) -> CGRect {
            let x = (d["x"] as? Double) ?? 0
            let y = (d["y"] as? Double) ?? 0
            let w = (d["w"] as? Double) ?? 0
            let h = (d["h"] as? Double) ?? 0
            return CGRect(
                x: webArea.minX + x * zoom,
                y: webArea.minY + y * zoom,
                width: w * zoom,
                height: h * zoom
            )
        }

        var out: [DOMItem] = []
        for entry in (parsed["items"] as? [[String: Any]] ?? []) {
            guard let uid = entry["uid"] as? String,
                  let tag = entry["tag"] as? String,
                  let axRole = entry["axRole"] as? String else { continue }
            let label = (entry["label"] as? String) ?? ""
            let isFile = (entry["isFile"] as? Bool) ?? false
            let frame = mapRect(entry)
            out.append(DOMItem(uid: uid, tag: tag, axRole: axRole, label: label, isFileTrigger: isFile, frame: frame,
                              fromValue: (entry["fromValue"] as? Bool) ?? false))
        }

        let iframes = (parsed["iframes"] as? [[String: Any]] ?? []).map { mapRect($0) }

        stateLock.lock()
        cachedOrder = out
        stateLock.unlock()

        return (out, pageTitle.isEmpty ? tabInfo.title : pageTitle, iframes, nil)
    }

    // MARK: - Double-Checked Non-Mouse Execution

    /// With `ok`, a non-nil `error` means the action was sent but its effect could not be confirmed.
    /// `isCancelled` must be thread-safe; after it turns true nothing more is sent to the page.
    func executeAction(
        _ action: AgentAction,
        domItem: DOMItem?,
        safariPID: pid_t,
        enforceTaskPin: Bool,
        isCancelled: () -> Bool
    ) -> (ok: Bool, needsAXFallback: Bool, error: String?) {
        if isCancelled() { return (false, false, nil) }
        if domItem?.isFileTrigger == true {
            return (false, true, nil)
        }
        let preferredWID = ScopeLock.shared.current?.windowID
        let tabInfo = resolveActiveTab(preferredWindowID: preferredWID, enforceTaskPin: enforceTaskPin)
        guard let pin = tabInfo.pin, tabInfo.error == nil else {
            return (false, false, tabInfo.error ?? "Safari tab unavailable.")
        }
        if Self.isAuthOrSensitiveURL(tabInfo.url) {
            return (false, true, nil)
        }
        // Looking up the tab can take seconds; every branch below changes the page.
        if isCancelled() { return (false, false, nil) }

        switch action.kind {
        case .click, .doubleClick, .rightClick:
            guard let item = domItem else {
                return (false, true, nil)
            }
            let js = """
            (function(){
              var uid = \(Self.jsonLiteral(item.uid));
              var expectedTag = \(Self.jsonLiteral(item.tag));
              var expectedLabel = \(Self.jsonLiteral(item.label));
              var expectedRole = \(Self.jsonLiteral(item.axRole));
              \(Self.elementNameJS)
              \(Self.deepActiveJS)
              var isDouble = \(action.kind == .doubleClick ? "true" : "false");
              var isRight = \(action.kind == .rightClick ? "true" : "false");
              function findByUID(root) {
                if (!root) return null;
                var direct = root.querySelector ? root.querySelector('[data-ap-uid="' + uid + '"]') : null;
                if (direct) return direct;
                var all = root.querySelectorAll ? root.querySelectorAll('*') : [];
                for (var i = 0; i < all.length; i++) {
                  if (all[i].shadowRoot) {
                    var found = findByUID(all[i].shadowRoot);
                    if (found) return found;
                  }
                }
                return null;
              }
              function domSig() {
                var da = deepActive();
                var focusSig = da ? (da.tagName + ':' + (da.getAttribute('data-ap-uid') || '')) : '';
                return [
                  location.href,
                  document.querySelectorAll('[role="dialog"],dialog,[aria-modal="true"]').length,
                  document.body ? document.body.innerText.length : 0,
                  focusSig
                ].join('|');
              }
              var el = findByUID(document);
              if (!el) return JSON.stringify({ok:false, reason:'missing'});
              var r = el.getBoundingClientRect();
              if (r.width < 2 || r.height < 2) return JSON.stringify({ok:false, reason:'hidden'});
              if (el.tagName === 'INPUT' && (el.type || '').toLowerCase() === 'password') return JSON.stringify({ok:false, reason:'password'});
              if (el.disabled || (el.getAttribute('aria-disabled') || '').toLowerCase() === 'true') return JSON.stringify({ok:false, reason:'disabled'});
              if (el.tagName === 'INPUT' && (el.type || '').toLowerCase() === 'file') return JSON.stringify({ok:false, isFile:true});
              if (el.tagName !== expectedTag) return JSON.stringify({ok:false, reason:'tag_changed'});
              if ((apName(el) || expectedRole) !== expectedLabel) return JSON.stringify({ok:false, reason:'label_changed'});
              var beforeSig = domSig() + '|' + (el.getAttribute('aria-expanded')||'') + '|' + (el.getAttribute('aria-checked')||'') + '|' + (el.getAttribute('aria-selected')||'') + '|' + (!!el.disabled);
              el.scrollIntoView({block:'nearest', inline:'nearest'});
              try { el.focus({preventScroll:true}); } catch(e) {}
              var cx = r.left + r.width / 2, cy = r.top + r.height / 2;
              if (isRight) {
                var ropts = {bubbles:true, cancelable:true, view:window, clientX:cx, clientY:cy, button:2, buttons:2};
                el.dispatchEvent(new PointerEvent('pointerdown', ropts));
                el.dispatchEvent(new MouseEvent('mousedown', ropts));
                el.dispatchEvent(new PointerEvent('pointerup', ropts));
                el.dispatchEvent(new MouseEvent('mouseup', ropts));
                el.dispatchEvent(new MouseEvent('contextmenu', ropts));
              } else {
                var opts = {bubbles:true, cancelable:true, view:window, clientX:cx, clientY:cy};
                el.dispatchEvent(new PointerEvent('pointerdown', opts));
                el.dispatchEvent(new MouseEvent('mousedown', opts));
                el.dispatchEvent(new PointerEvent('pointerup', opts));
                el.dispatchEvent(new MouseEvent('mouseup', opts));
                el.click();
                if (isDouble) {
                  el.click();
                  el.dispatchEvent(new MouseEvent('dblclick', opts));
                }
                if (el.isContentEditable && window.getSelection) {
                  var sel = window.getSelection();
                  if (sel && (sel.rangeCount === 0 || !el.contains(sel.anchorNode))) {
                    var cr = document.createRange();
                    cr.selectNodeContents(el);
                    cr.collapse(false);
                    sel.removeAllRanges();
                    sel.addRange(cr);
                  }
                }
              }
              return JSON.stringify({ok:true, beforeSig:beforeSig});
            })()
            """
            let (raw, err) = doJavaScript(js, inTab: pin)
            guard let raw = raw, err == nil,
                  let data = raw.data(using: .utf8),
                  let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                // The script may have run before the reply was lost: a fallback click could press it twice.
                return (false, false, err ?? "Safari did not confirm the click. Check the page before retrying.")
            }
            if (j["isFile"] as? Bool) == true {
                return (false, true, nil)
            }
            guard (j["ok"] as? Bool) == true else {
                let reason = (j["reason"] as? String) ?? "verify failed"
                if reason == "disabled" {
                    return (false, false, "Target control “\(item.label)” is currently disabled on the page.")
                }
                if reason == "password" { return (false, false, "Safari password fields are not touched.") }
                return (false, false, "\(Self.staleError) (\(reason)).")
            }

            // Protection #2: check that the DOM changed. No change is reported as unverified, never pressed again.
            let beforeSig = (j["beforeSig"] as? String) ?? ""
            Thread.sleep(forTimeInterval: 0.22)
            let sigJS = """
            (function(){
              var uid = \(Self.jsonLiteral(item.uid));
              \(Self.deepActiveJS)
              function findByUID(root) {
                if (!root) return null;
                var d = root.querySelector ? root.querySelector('[data-ap-uid="' + uid + '"]') : null;
                if (d) return d;
                var all = root.querySelectorAll ? root.querySelectorAll('*') : [];
                for (var i = 0; i < all.length; i++) {
                  if (all[i].shadowRoot) { var f = findByUID(all[i].shadowRoot); if (f) return f; }
                }
                return null;
              }
              var el = findByUID(document);
              var da = deepActive();
              var focusSig = da ? (da.tagName + ':' + (da.getAttribute('data-ap-uid') || '')) : '';
              var base = [location.href, document.querySelectorAll('[role="dialog"],dialog,[aria-modal="true"]').length, document.body ? document.body.innerText.length : 0, focusSig].join('|');
              if (!el) return base + '|gone';
              return base + '|' + (el.getAttribute('aria-expanded')||'') + '|' + (el.getAttribute('aria-checked')||'') + '|' + (el.getAttribute('aria-selected')||'') + '|' + (!!el.disabled);
            })()
            """
            let (afterSig, _) = doJavaScript(sigJS, inTab: pin)
            let changed = afterSig != nil && !beforeSig.isEmpty && afterSig != beforeSig
            return (true, false, changed ? nil : "Click sent, but the page showed no change.")

        case .type:
            guard let item = domItem else {
                return (false, true, nil)
            }
            let js = """
            (function(){
              var uid = \(Self.jsonLiteral(item.uid));
              var txt = \(Self.jsonLiteral(action.text));
              var expectedTag = \(Self.jsonLiteral(item.tag));
              var expectedLabel = \(Self.jsonLiteral(item.label));
              var expectedRole = \(Self.jsonLiteral(item.axRole));
              \(Self.elementNameJS)
              function findByUID(root) {
                if (!root) return null;
                var d = root.querySelector ? root.querySelector('[data-ap-uid="' + uid + '"]') : null;
                if (d) return d;
                var all = root.querySelectorAll ? root.querySelectorAll('*') : [];
                for (var i = 0; i < all.length; i++) {
                  if (all[i].shadowRoot) { var f = findByUID(all[i].shadowRoot); if (f) return f; }
                }
                return null;
              }
              var el = findByUID(document);
              if (!el) return JSON.stringify({ok:false, reason:'missing'});
              if (el.tagName === 'INPUT' && (el.type || '').toLowerCase() === 'password') return JSON.stringify({ok:false, reason:'password'});
              if (el.disabled || (el.getAttribute('aria-disabled') || '').toLowerCase() === 'true') return JSON.stringify({ok:false, reason:'disabled'});
              if (el.tagName !== expectedTag) return JSON.stringify({ok:false, reason:'tag_changed'});
              if ((apName(el) || expectedRole) !== expectedLabel) return JSON.stringify({ok:false, reason:'label_changed'});
              el.scrollIntoView({block:'nearest', inline:'nearest'});
              try { el.focus({preventScroll:true}); } catch(e) {}
              if (el.isContentEditable) {
                var sel = window.getSelection ? window.getSelection() : null;
                if (sel) {
                  var range = document.createRange();
                  range.selectNodeContents(el);
                  sel.removeAllRanges();
                  sel.addRange(range);
                } else {
                  document.execCommand('selectAll', false, null);
                }
                var inserted = false;
                try { inserted = !!document.execCommand('insertText', false, txt); } catch(e) { inserted = false; }
                if (!inserted) {
                  el.dispatchEvent(new InputEvent('beforeinput', {bubbles:true, cancelable:true, data:txt, inputType:'insertText'}));
                  el.textContent = txt;
                  el.dispatchEvent(new InputEvent('input', {bubbles:true, data:txt, inputType:'insertText'}));
                }
                el.dispatchEvent(new Event('change', {bubbles:true}));
                return JSON.stringify({ok:true});
              } else if (el.tagName === 'TEXTAREA') {
                var desc = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value');
                if (desc && desc.set) desc.set.call(el, txt); else el.value = txt;
              } else {
                var desc2 = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
                if (desc2 && desc2.set) desc2.set.call(el, txt); else el.value = txt;
              }
              el.dispatchEvent(new InputEvent('input', {bubbles:true, data:txt, inputType:'insertText'}));
              el.dispatchEvent(new Event('change', {bubbles:true}));
              return JSON.stringify({ok:true});
            })()
            """
            let (raw, err) = doJavaScript(js, inTab: pin)
            guard let raw = raw, err == nil,
                  let data = raw.data(using: .utf8),
                  let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return (false, false, err ?? "Could not type into Safari element.")
            }
            guard (j["ok"] as? Bool) == true else {
                let reason = j["reason"] as? String ?? ""
                return (false, false, ["missing", "tag_changed", "label_changed"].contains(reason)
                    ? "\(Self.staleError) (\(reason))." : "Could not type into Safari element.")
            }
            return (true, false, nil)

        case .scroll:
            let scrollY = (action.dy == 0 && action.dx == 0) ? -360 : action.dy
            let js = """
            (function(){
              window.scrollBy({left: \(-action.dx), top: \(-scrollY), behavior: 'smooth'});
              return 'ok';
            })()
            """
            let (_, err) = doJavaScript(js, inTab: pin)
            return (err == nil, false, err)

        case .hover:
            if let item = domItem {
                let js = """
                (function(){
                  var uid = \(Self.jsonLiteral(item.uid));
                  function findByUID(root) {
                    if (!root) return null;
                    var d = root.querySelector ? root.querySelector('[data-ap-uid="' + uid + '"]') : null;
                    if (d) return d;
                    var all = root.querySelectorAll ? root.querySelectorAll('*') : [];
                    for (var i = 0; i < all.length; i++) {
                      if (all[i].shadowRoot) { var f = findByUID(all[i].shadowRoot); if (f) return f; }
                    }
                    return null;
                  }
                  var el = findByUID(document);
                  if (el) {
                    el.dispatchEvent(new MouseEvent('mouseover', {bubbles:true}));
                    el.dispatchEvent(new MouseEvent('mouseenter', {bubbles:false}));
                  }
                  return 'ok';
                })()
                """
                _ = doJavaScript(js, inTab: pin)
            }
            return (true, false, nil)

        case .key:
            guard let combo = KeyCombo(action.text) else {
                return (false, false, "Unknown key combination \(action.text).")
            }
            let norm = combo.canonical

            if norm == "cmd+r" {
                let (_, err) = doJavaScript("location.reload(); 'ok';", inTab: pin)
                return (err == nil, false, err)
            }
            if norm == "cmd+a" {
                let js = """
                (function(){
                  \(Self.deepActiveJS)
                  var el = deepActive();
                  if (el && typeof el.select === 'function') {
                    el.select();
                  } else if (el && el.isContentEditable && window.getSelection) {
                    var ed = editableRoot(el);
                    var sel = window.getSelection();
                    var range = document.createRange();
                    range.selectNodeContents(ed);
                    sel.removeAllRanges();
                    sel.addRange(range);
                  } else {
                    document.execCommand('selectAll', false, null);
                  }
                  return 'ok';
                })()
                """
                let (_, err) = doJavaScript(js, inTab: pin)
                return (err == nil, false, err)
            }
            if norm == "cmd+v" {
                let clip = Guard.validateClipboardPaste()
                guard clip.ok else {
                    return (false, false, "Blocked paste: \(clip.reason)")
                }
                let pasteStr = NSPasteboard.general.string(forType: .string) ?? ""
                let js = """
                (function(){
                  \(Self.deepActiveJS)
                  var txt = \(Self.jsonLiteral(pasteStr));
                  var el = deepActive();
                  if (!el) return JSON.stringify({ok:false, reason:'no_focus'});
                  var isPwd = (el.tagName === 'INPUT' && (el.type||'').toLowerCase() === 'password')
                    || (el.getAttribute && (el.getAttribute('autocomplete')||'').toLowerCase().indexOf('password') !== -1);
                  if (isPwd) return JSON.stringify({ok:false, reason:'password'});
                  var isEd = el.isContentEditable || el.tagName === 'TEXTAREA' || el.tagName === 'INPUT';
                  if (!isEd) return JSON.stringify({ok:false, reason:'not_editable'});
                  if (el.isContentEditable) {
                    var ed = editableRoot(el);
                    var sel = window.getSelection ? window.getSelection() : null;
                    if (sel && (sel.rangeCount === 0 || !ed.contains(sel.anchorNode))) {
                      var cr = document.createRange();
                      cr.selectNodeContents(ed);
                      cr.collapse(false);
                      sel.removeAllRanges();
                      sel.addRange(cr);
                    }
                    var ins = false;
                    try { ins = !!document.execCommand('insertText', false, txt); } catch(e) { ins = false; }
                    if (!ins) {
                      el.dispatchEvent(new InputEvent('input', {bubbles:true, data:txt, inputType:'insertFromPaste'}));
                    }
                    el.dispatchEvent(new Event('change', {bubbles:true}));
                    return JSON.stringify({ok:true});
                  }
                  var val = el.value || '';
                  var s = (typeof el.selectionStart === 'number') ? el.selectionStart : val.length;
                  var e = (typeof el.selectionEnd === 'number') ? el.selectionEnd : s;
                  var nextVal = val.slice(0, s) + txt + val.slice(e);
                  var pos = s + txt.length;
                  var proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
                  var desc = Object.getOwnPropertyDescriptor(proto, 'value');
                  if (desc && desc.set) desc.set.call(el, nextVal); else el.value = nextVal;
                  try { if (typeof el.setSelectionRange === 'function') el.setSelectionRange(pos, pos); } catch(err) {}
                  el.dispatchEvent(new InputEvent('input', {bubbles:true, data:txt, inputType:'insertFromPaste'}));
                  el.dispatchEvent(new Event('change', {bubbles:true}));
                  return JSON.stringify({ok:true});
                })()
                """
                let (raw, err) = doJavaScript(js, inTab: pin)
                guard let raw = raw, err == nil,
                      let data = raw.data(using: .utf8),
                      let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    // It may have pasted already: a fallback cmd+v could paste twice.
                    return (false, false, err ?? "Safari did not confirm the paste.")
                }
                if (j["reason"] as? String) == "password" {
                    return (false, false, "Safari password fields are not touched.")
                }
                // ok:false means the script touched nothing, so the native paste is safe to try.
                return (j["ok"] as? Bool) == true ? (true, false, nil) : (false, true, nil)
            }
            if ["left", "right", "up", "down", "home", "end"].contains(combo.key), !combo.ctrl {
                let js = """
                (function(){
                  \(Self.deepActiveJS)
                  var key = \(Self.jsonLiteral(combo.key));
                  var cmd = \(combo.cmd ? "true" : "false");
                  var alt = \(combo.alt ? "true" : "false");
                  var shift = \(combo.shift ? "true" : "false");
                  var el = deepActive();
                  var isPwd = el && ((el.tagName === 'INPUT' && (el.type||'').toLowerCase() === 'password')
                    || (el.getAttribute && (el.getAttribute('autocomplete')||'').toLowerCase().indexOf('password') !== -1));
                  if (isPwd) return JSON.stringify({ok:false, reason:'password'});
                  function isWordChar(ch) { return !/[\\s.,;:!?()\\[\\]{}"'`\\/\\\\-]/.test(ch); }
                  function prevWord(v, pos) {
                    var i = pos;
                    while (i > 0 && !isWordChar(v[i - 1])) i--;
                    while (i > 0 && isWordChar(v[i - 1])) i--;
                    return i;
                  }
                  function nextWord(v, pos) {
                    var i = pos, n = v.length;
                    while (i < n && !isWordChar(v[i])) i++;
                    while (i < n && isWordChar(v[i])) i++;
                    return i;
                  }
                  function lineStart(v, pos) {
                    if (pos <= 0) return 0;
                    var i = v.lastIndexOf('\\n', pos - 1);
                    return i === -1 ? 0 : i + 1;
                  }
                  function lineEnd(v, pos) {
                    var i = v.indexOf('\\n', pos);
                    return i === -1 ? v.length : i;
                  }
                  var inputType = el && el.tagName === 'INPUT' ? ((el.getAttribute('type')||'').toLowerCase()) : '';
                  var isTextInput = el && (el.tagName === 'TEXTAREA' || (el.tagName === 'INPUT' && ['text','search','url','tel',''].indexOf(inputType) !== -1));
                  if (isTextInput) {
                    var val = el.value || '';
                    var len = val.length;
                    var s = (typeof el.selectionStart === 'number') ? el.selectionStart : len;
                    var e = (typeof el.selectionEnd === 'number') ? el.selectionEnd : s;
                    var curDir = el.selectionDirection === 'backward' ? 'backward' : 'forward';
                    var anchor = curDir === 'backward' ? e : s;
                    var focus = curDir === 'backward' ? s : e;
                    var nf = focus;
                    if (key === 'up') {
                      if (cmd) nf = 0;
                      else {
                        var ls = lineStart(val, focus);
                        if (ls === 0) nf = 0;
                        else {
                          var col = focus - ls;
                          var pls = lineStart(val, ls - 1);
                          nf = Math.min(ls - 1, pls + col);
                        }
                      }
                    } else if (key === 'down') {
                      if (cmd) nf = len;
                      else {
                        var le = lineEnd(val, focus);
                        if (le >= len) nf = len;
                        else {
                          var ls2 = lineStart(val, focus);
                          var col2 = focus - ls2;
                          var nls = le + 1;
                          nf = Math.min(lineEnd(val, nls), nls + col2);
                        }
                      }
                    } else if (key === 'home') {
                      nf = cmd ? 0 : lineStart(val, focus);
                    } else if (key === 'end') {
                      nf = cmd ? len : lineEnd(val, focus);
                    } else if (key === 'left') {
                      if (cmd) nf = lineStart(val, focus);
                      else if (alt) nf = prevWord(val, focus);
                      else if (!shift && s !== e) nf = s;
                      else nf = Math.max(0, focus - 1);
                    } else if (key === 'right') {
                      if (cmd) nf = lineEnd(val, focus);
                      else if (alt) nf = nextWord(val, focus);
                      else if (!shift && s !== e) nf = e;
                      else nf = Math.min(len, focus + 1);
                    }
                    if (shift) {
                      if (nf < anchor) el.setSelectionRange(nf, anchor, 'backward');
                      else el.setSelectionRange(anchor, nf, 'forward');
                    } else {
                      el.setSelectionRange(nf, nf, 'none');
                    }
                    return JSON.stringify({ok:true});
                  }
                  if (el && el.isContentEditable && window.getSelection) {
                    var ed = editableRoot(el);
                    var sel = window.getSelection();
                    if (!sel) return JSON.stringify({ok:false, reason:'no_selection'});
                    if (sel.rangeCount === 0 || !ed.contains(sel.anchorNode)) {
                      var r0 = document.createRange();
                      r0.selectNodeContents(ed);
                      r0.collapse(key === 'up' || key === 'home');
                      sel.removeAllRanges();
                      sel.addRange(r0);
                    }
                    if (cmd && (key === 'down' || key === 'up')) {
                      if (key === 'down') {
                        if (shift && typeof sel.extend === 'function') {
                          sel.extend(ed, ed.childNodes.length);
                        } else {
                          var rd = document.createRange();
                          rd.selectNodeContents(ed);
                          if (!shift) rd.collapse(false);
                          sel.removeAllRanges();
                          sel.addRange(rd);
                        }
                      } else {
                        if (shift && typeof sel.extend === 'function') {
                          sel.extend(ed, 0);
                        } else {
                          var ru = document.createRange();
                          ru.selectNodeContents(ed);
                          ru.collapse(true);
                          sel.removeAllRanges();
                          sel.addRange(ru);
                        }
                      }
                      return JSON.stringify({ok:true});
                    }
                    var dir = (key === 'left' || key === 'up' || key === 'home') ? 'backward' : 'forward';
                    var gran = 'character';
                    if (key === 'left' || key === 'right') gran = cmd ? 'lineboundary' : (alt ? 'word' : 'character');
                    else if (key === 'home' || key === 'end') gran = cmd ? 'documentboundary' : 'lineboundary';
                    else if (key === 'up' || key === 'down') gran = 'line';
                    if (typeof sel.modify === 'function') {
                      sel.modify(shift ? 'extend' : 'move', dir, gran);
                    }
                    return JSON.stringify({ok:true});
                  }
                  if (key === 'down') {
                    if (cmd) window.scrollTo(0, document.documentElement.scrollHeight);
                    else window.scrollBy(0, 120);
                  } else if (key === 'up') {
                    if (cmd) window.scrollTo(0, 0);
                    else window.scrollBy(0, -120);
                  } else if (key === 'home') {
                    window.scrollTo(0, 0);
                  } else if (key === 'end') {
                    window.scrollTo(0, document.documentElement.scrollHeight);
                  }
                  return JSON.stringify({ok:true});
                })()
                """
                let (raw, err) = doJavaScript(js, inTab: pin)
                guard let raw = raw, err == nil,
                      let data = raw.data(using: .utf8),
                      let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return (false, false, err ?? "Could not navigate in Safari.")
                }
                if (j["reason"] as? String) == "password" {
                    return (false, false, "Safari password fields are not touched.")
                }
                return ((j["ok"] as? Bool) == true, false, nil)
            }
            if ["delete", "forwarddelete", "return", "esc", "tab", "space"].contains(combo.key), !combo.cmd, !combo.ctrl {
                let js = """
                (function(){
                  \(Self.deepActiveJS)
                  var key = \(Self.jsonLiteral(combo.key));
                  var alt = \(combo.alt ? "true" : "false");
                  var shift = \(combo.shift ? "true" : "false");
                  var el = deepActive();
                  var isPwd = el && ((el.tagName === 'INPUT' && (el.type||'').toLowerCase() === 'password')
                    || (el.getAttribute && (el.getAttribute('autocomplete')||'').toLowerCase().indexOf('password') !== -1));
                  if (isPwd) return JSON.stringify({ok:false, reason:'password'});
                  function isWordChar(ch) { return !/[\\s.,;:!?()\\[\\]{}"'`\\/\\\\-]/.test(ch); }
                  function prevWord(v, pos) {
                    var i = pos;
                    while (i > 0 && !isWordChar(v[i - 1])) i--;
                    while (i > 0 && isWordChar(v[i - 1])) i--;
                    return i;
                  }
                  function nextWord(v, pos) {
                    var i = pos, n = v.length;
                    while (i < n && !isWordChar(v[i])) i++;
                    while (i < n && isWordChar(v[i])) i++;
                    return i;
                  }
                  function spliceValue(target, ins, delStart, delEnd, inputType) {
                    var val = target.value || '';
                    var nextVal = val.slice(0, delStart) + ins + val.slice(delEnd);
                    var pos = delStart + ins.length;
                    var proto = target.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
                    var desc = Object.getOwnPropertyDescriptor(proto, 'value');
                    if (desc && desc.set) desc.set.call(target, nextVal); else target.value = nextVal;
                    try { if (typeof target.setSelectionRange === 'function') target.setSelectionRange(pos, pos); } catch(err) {}
                    target.dispatchEvent(new InputEvent('input', {bubbles:true, data:ins || null, inputType:inputType}));
                    target.dispatchEvent(new Event('change', {bubbles:true}));
                  }
                  var inputType = el && el.tagName === 'INPUT' ? ((el.getAttribute('type')||'').toLowerCase()) : '';
                  var role = el && el.getAttribute ? ((el.getAttribute('role')||'').toLowerCase()) : '';
                  var isTextInput = el && (el.tagName === 'TEXTAREA' || (el.tagName === 'INPUT' && ['button','submit','reset','checkbox','radio','file','hidden'].indexOf(inputType) === -1));
                  if (key === 'delete' || key === 'forwarddelete') {
                    var isForward = key === 'forwarddelete';
                    if (isTextInput) {
                      var val = el.value || '';
                      var len = val.length;
                      var s = (typeof el.selectionStart === 'number') ? el.selectionStart : len;
                      var e = (typeof el.selectionEnd === 'number') ? el.selectionEnd : s;
                      var ds = s, de = e;
                      if (s === e) {
                        if (isForward) de = alt ? nextWord(val, s) : Math.min(len, s + 1);
                        else ds = alt ? prevWord(val, s) : Math.max(0, s - 1);
                      }
                      spliceValue(el, '', ds, de, isForward ? 'deleteContentForward' : 'deleteContentBackward');
                      return JSON.stringify({ok:true});
                    }
                    if (el && el.isContentEditable) {
                      var ed = editableRoot(el);
                      var sel = window.getSelection ? window.getSelection() : null;
                      if (sel && (sel.rangeCount === 0 || !ed.contains(sel.anchorNode))) {
                        var cr = document.createRange();
                        cr.selectNodeContents(ed);
                        cr.collapse(false);
                        sel.removeAllRanges();
                        sel.addRange(cr);
                      }
                      if (alt && sel && sel.isCollapsed && typeof sel.modify === 'function') {
                        sel.modify('extend', isForward ? 'forward' : 'backward', 'word');
                      }
                      document.execCommand(isForward ? 'forwardDelete' : 'delete', false, null);
                      el.dispatchEvent(new Event('change', {bubbles:true}));
                      return JSON.stringify({ok:true});
                    }
                    return JSON.stringify({ok:true});
                  }
                  if (key === 'return') {
                    if (el && el.tagName === 'TEXTAREA') {
                      var vs = (typeof el.selectionStart === 'number') ? el.selectionStart : (el.value || '').length;
                      var ve = (typeof el.selectionEnd === 'number') ? el.selectionEnd : vs;
                      spliceValue(el, '\\n', vs, ve, 'insertLineBreak');
                    } else if (el && el.isContentEditable) {
                      document.execCommand(shift ? 'insertLineBreak' : 'insertParagraph', false, null);
                    } else if (el && el.tagName === 'INPUT') {
                      var kd = new KeyboardEvent('keydown', {key:'Enter', code:'Enter', bubbles:true, cancelable:true});
                      var cont = el.dispatchEvent(kd);
                      el.dispatchEvent(new KeyboardEvent('keyup', {key:'Enter', code:'Enter', bubbles:true}));
                      if (cont && el.form && typeof el.form.requestSubmit === 'function') el.form.requestSubmit();
                    } else if (el && (el.tagName === 'BUTTON' || el.tagName === 'A' || role === 'button' || role === 'link')) {
                      el.click();
                    }
                    return JSON.stringify({ok:true});
                  }
                  if (key === 'space') {
                    if (isTextInput) {
                      var ss = (typeof el.selectionStart === 'number') ? el.selectionStart : (el.value || '').length;
                      var se = (typeof el.selectionEnd === 'number') ? el.selectionEnd : ss;
                      spliceValue(el, ' ', ss, se, 'insertText');
                    } else if (el && el.isContentEditable) {
                      document.execCommand('insertText', false, ' ');
                    } else if (el && (el.tagName === 'BUTTON' || (el.tagName === 'INPUT' && ['button','submit','reset','checkbox','radio'].indexOf(inputType) !== -1) || ['button','checkbox','radio','switch'].indexOf(role) !== -1)) {
                      el.click();
                    } else {
                      window.scrollBy(0, shift ? -320 : 320);
                    }
                    return JSON.stringify({ok:true});
                  }
                  if (key === 'esc') {
                    var target = el || document.body;
                    if (target) {
                      target.dispatchEvent(new KeyboardEvent('keydown', {key:'Escape', code:'Escape', bubbles:true, cancelable:true}));
                      target.dispatchEvent(new KeyboardEvent('keyup', {key:'Escape', code:'Escape', bubbles:true}));
                    }
                    return JSON.stringify({ok:true});
                  }
                  if (key === 'tab') {
                    var tabSel = 'button, a[href], input:not([type="hidden"]), textarea, select, [tabindex]:not([tabindex="-1"]), [contenteditable="true"]';
                    var list = [];
                    var seen = new Set();
                    function collectTab(root) {
                      if (!root) return;
                      var kids = root.children || [];
                      for (var i = 0; i < kids.length; i++) {
                        var node = kids[i];
                        if (!seen.has(node) && node.matches && node.matches(tabSel) && !node.disabled && (node.getAttribute('aria-disabled') || '').toLowerCase() !== 'true') {
                          var st = window.getComputedStyle(node);
                          var r = node.getBoundingClientRect();
                          if (st && st.display !== 'none' && st.visibility !== 'hidden' && r.width > 0 && r.height > 0) {
                            seen.add(node);
                            list.push(node);
                          }
                        }
                        if (node.shadowRoot) collectTab(node.shadowRoot);
                        collectTab(node);
                      }
                    }
                    collectTab(document);
                    if (list.length > 0) {
                      var idx = el ? list.indexOf(el) : -1;
                      var nextIdx = (idx + (shift ? -1 : 1) + list.length) % list.length;
                      try { list[nextIdx].focus(); } catch(err) {}
                    }
                    return JSON.stringify({ok:true});
                  }
                  return JSON.stringify({ok:true});
                })()
                """
                let (raw, err) = doJavaScript(js, inTab: pin)
                guard let raw = raw, err == nil,
                      let data = raw.data(using: .utf8),
                      let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return (false, false, err ?? "Could not send key in Safari.")
                }
                if (j["reason"] as? String) == "password" {
                    return (false, false, "Safari password fields are not touched.")
                }
                return ((j["ok"] as? Bool) == true, false, nil)
            }
            if combo.cmd {
                return (false, true, nil)
            }
            if !combo.hasModifiers, let code = simpleKeyCode(for: combo.key) {
                if let src = CGEventSource(stateID: .hidSystemState),
                   let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true),
                   let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) {
                    down.setIntegerValueField(.eventSourceUserData, value: ActionRunner.syntheticTag)
                    up.setIntegerValueField(.eventSourceUserData, value: ActionRunner.syntheticTag)
                    down.postToPid(safariPID)
                    up.postToPid(safariPID)
                    return (true, false, nil)
                }
            }
            let js = """
            (function(){
              \(Self.deepActiveJS)
              var k = \(Self.jsonLiteral(action.text));
              var el = deepActive() || document.body;
              if (el) {
                el.dispatchEvent(new KeyboardEvent('keydown', {key:k, bubbles:true}));
                el.dispatchEvent(new KeyboardEvent('keyup', {key:k, bubbles:true}));
              }
              return 'ok';
            })()
            """
            let (_, err) = doJavaScript(js, inTab: pin)
            return (err == nil, false, err)

        case .wait, .done, .askUser:
            return (true, false, nil)

        case .drag:
            return (false, true, nil)
        }
    }

    /// Keys that can be posted straight to Safari; `key` is a `KeyCombo.key` name.
    private func simpleKeyCode(for key: String) -> CGKeyCode? {
        let map: [String: Int] = [
            "return": kVK_Return, "esc": kVK_Escape, "tab": kVK_Tab, "space": kVK_Space, "delete": kVK_Delete,
            "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow
        ]
        return map[key].map { CGKeyCode($0) }
    }

    // MARK: - Hardcoded Read-Only Collector JS

    private static func collectorJS(pass: String) -> String {
        """
    (function(){
      \(elementNameJS)
      // marks from earlier observations must not answer for this one
      function clearMarks(root) {
        if (!root) return;
        var old = root.querySelectorAll ? root.querySelectorAll('[data-ap-uid]') : [];
        for (var i = 0; i < old.length; i++) old[i].removeAttribute('data-ap-uid');
        var all = root.querySelectorAll ? root.querySelectorAll('*') : [];
        for (var j = 0; j < all.length; j++) if (all[j].shadowRoot) clearMarks(all[j].shadowRoot);
      }
      clearMarks(document);
      var selector = 'button, a[href], input, textarea, select, summary, [role="button"], [role="link"], [role="tab"], [role="radio"], [role="checkbox"], [role="menuitem"], [role="option"], [role="switch"], [role="combobox"], [role="textbox"], [contenteditable="true"]';
      var candidates = [];
      var iframes = [];
      var seen = new Set();
      var uidCounter = 1;
      var vw = window.innerWidth || 1000;
      var vh = window.innerHeight || 800;

      function consider(el) {
        if (candidates.length >= 260 || seen.has(el)) return;
        seen.add(el);
        var st = window.getComputedStyle(el);
        if (!st || st.display === 'none' || st.visibility === 'hidden' || parseFloat(st.opacity || '1') < 0.05) return;
        var r = el.getBoundingClientRect();
        if (r.width < 4 || r.height < 4) return;
        if (r.bottom < 0 || r.top > vh || r.right < 0 || r.left > vw) return;

        var tag = el.tagName || 'DIV';
        var type = (el.getAttribute('type') || '').toLowerCase();
        var auto = (el.getAttribute('autocomplete') || '').toLowerCase();
        var roleAttr = (el.getAttribute('role') || '').toLowerCase();
        var isPwd = (tag === 'INPUT' && type === 'password') || auto.indexOf('password') !== -1;
        var isFile = (tag === 'INPUT' && type === 'file');

        var axRole = 'AXButton';
        if (isPwd) axRole = 'AXSecureTextField';
        else if (tag === 'A' || roleAttr === 'link') axRole = 'AXLink';
        else if (tag === 'TEXTAREA' || el.isContentEditable || roleAttr === 'textbox') axRole = 'AXTextArea';
        else if (tag === 'INPUT') {
          if (type === 'checkbox' || roleAttr === 'checkbox' || roleAttr === 'switch') axRole = 'AXCheckBox';
          else if (type === 'radio' || roleAttr === 'radio') axRole = 'AXRadioButton';
          else if (type === 'submit' || type === 'button' || type === 'reset' || type === 'file') axRole = 'AXButton';
          else axRole = 'AXTextField';
        } else if (tag === 'SELECT' || roleAttr === 'combobox') axRole = 'AXComboBox';
        else if (roleAttr === 'tab') axRole = 'AXTab';
        else if (roleAttr === 'menuitem' || roleAttr === 'option') axRole = 'AXMenuItem';
        else if (roleAttr === 'radio') axRole = 'AXRadioButton';
        else if (roleAttr === 'checkbox' || roleAttr === 'switch') axRole = 'AXCheckBox';

        var named = el.getAttribute('aria-label') || el.getAttribute('aria-placeholder') || el.getAttribute('placeholder') || el.getAttribute('title') || '';
        var label = apName(el);
        // Text the user typed, or a field's value, is content; a button's value is its name.
        var isButtonInput = tag === 'INPUT' && (type === 'submit' || type === 'button' || type === 'reset');
        var fromValue = !named && !isPwd && !isButtonInput &&
          (el.isContentEditable || tag === 'TEXTAREA' || roleAttr === 'textbox' || (!el.innerText && !!el.value));

        if (!label && axRole === 'AXButton') return;

        candidates.push({
          el: el,
          isLink: axRole === 'AXLink',
          tag: tag,
          axRole: axRole,
          label: label || axRole,
          fromValue: fromValue && !!label,
          isFile: isFile,
          x: r.left,
          y: r.top,
          w: r.width,
          h: r.height
        });
      }

      function walk(root) {
        if (!root || (candidates.length >= 260 && iframes.length >= 30)) return;
        var kids = root.children || [];
        for (var i = 0; i < kids.length; i++) {
          if (candidates.length >= 260 && iframes.length >= 30) break;
          var el = kids[i];
          if (el.tagName === 'IFRAME' && iframes.length < 30) {
            var fr = el.getBoundingClientRect();
            if (fr.width > 20 && fr.height > 20 && fr.bottom > 0 && fr.top < vh) {
              iframes.push({x: fr.left, y: fr.top, w: fr.width, h: fr.height});
            }
          }
          if (candidates.length < 260 && el.matches && el.matches(selector)) {
            consider(el);
          }
          if (el.shadowRoot) walk(el.shadowRoot);
          walk(el);
        }
      }

      walk(document);

      var chosen;
      if (candidates.length <= 90) {
        chosen = candidates;
      } else {
        var keep = new Set();
        for (var a = 0; a < candidates.length && keep.size < 90; a++) {
          if (!candidates[a].isLink) keep.add(a);
        }
        for (var b = 0; b < candidates.length && keep.size < 90; b++) {
          if (candidates[b].isLink) keep.add(b);
        }
        chosen = [];
        for (var c = 0; c < candidates.length; c++) {
          if (keep.has(c)) chosen.push(candidates[c]);
        }
      }

      var out = [];
      for (var k = 0; k < chosen.length; k++) {
        var item = chosen[k];
        var uid = 'ap-\(pass)-' + (uidCounter++);
        item.el.setAttribute('data-ap-uid', uid);
        out.push({
          uid: uid,
          tag: item.tag,
          axRole: item.axRole,
          label: item.label,
          fromValue: item.fromValue,
          isFile: item.isFile,
          x: item.x,
          y: item.y,
          w: item.w,
          h: item.h
        });
      }

      return JSON.stringify({
        innerW: vw,
        innerH: vh,
        title: document.title || '',
        items: out,
        iframes: iframes
      });
    })()
    """
    }
}
