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
      var named = el.getAttribute('aria-label') || el.getAttribute('placeholder') || el.getAttribute('title') || '';
      return (named || el.innerText || (isPwd ? 'Password' : (el.value || ''))).trim().replace(/\\s+/g, ' ').slice(0, 80);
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
              var isDouble = \(action.kind == .doubleClick ? "true" : "false");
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
                return [
                  location.href,
                  document.querySelectorAll('[role="dialog"],dialog,[aria-modal="true"]').length,
                  document.body ? document.body.innerText.length : 0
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
              var base = [location.href, document.querySelectorAll('[role="dialog"],dialog,[aria-modal="true"]').length, document.body ? document.body.innerText.length : 0].join('|');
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
                document.execCommand('selectAll', false, null);
                document.execCommand('insertText', false, txt);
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
                  var el = document.querySelector('[data-ap-uid="' + uid + '"]');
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
                  var el = document.activeElement;
                  if (el && typeof el.select === 'function') { el.select(); }
                  else { document.execCommand('selectAll', false, null); }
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
                  var txt = \(Self.jsonLiteral(pasteStr));
                  var el = document.activeElement;
                  if (!el) return JSON.stringify({ok:false, reason:'no_focus'});
                  var isEd = el.isContentEditable || el.tagName === 'TEXTAREA' || (el.tagName === 'INPUT' && (el.type||'').toLowerCase() !== 'password');
                  if (!isEd) return JSON.stringify({ok:false, reason:'not_editable'});
                  if (el.isContentEditable) {
                    document.execCommand('insertText', false, txt);
                  } else if (el.tagName === 'TEXTAREA') {
                    var d1 = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value');
                    if (d1 && d1.set) d1.set.call(el, txt); else el.value = txt;
                  } else {
                    var d2 = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
                    if (d2 && d2.set) d2.set.call(el, txt); else el.value = txt;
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
                    // It may have pasted already: a fallback cmd+v could paste twice.
                    return (false, false, err ?? "Safari did not confirm the paste.")
                }
                // ok:false means the script touched nothing, so the native paste is safe to try.
                return (j["ok"] as? Bool) == true ? (true, false, nil) : (false, true, nil)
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
              var k = \(Self.jsonLiteral(action.text));
              var el = document.activeElement || document.body;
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
        var old = root.querySelectorAll('[data-ap-uid]');
        for (var i = 0; i < old.length; i++) old[i].removeAttribute('data-ap-uid');
        var all = root.querySelectorAll('*');
        for (var j = 0; j < all.length; j++) if (all[j].shadowRoot) clearMarks(all[j].shadowRoot);
      }
      clearMarks(document);
      var selector = 'button, a[href], input, textarea, select, summary, [role="button"], [role="link"], [role="tab"], [role="radio"], [role="checkbox"], [role="menuitem"], [role="option"], [role="switch"], [role="combobox"], [role="textbox"], [contenteditable="true"]';
      var out = [];
      var iframes = [];
      var seen = new Set();
      var uidCounter = 1;
      var vw = window.innerWidth || 1000;
      var vh = window.innerHeight || 800;

      function walk(root) {
        if (!root) return;
        var list = root.querySelectorAll ? root.querySelectorAll(selector) : [];
        for (var i = 0; i < list.length && out.length < 90; i++) {
          var el = list[i];
          if (seen.has(el)) continue;
          seen.add(el);
          var st = window.getComputedStyle(el);
          if (!st || st.display === 'none' || st.visibility === 'hidden' || parseFloat(st.opacity || '1') < 0.05) continue;
          var r = el.getBoundingClientRect();
          if (r.width < 4 || r.height < 4) continue;
          if (r.bottom < 0 || r.top > vh || r.right < 0 || r.left > vw) continue;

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

          var named = el.getAttribute('aria-label') || el.getAttribute('placeholder') || el.getAttribute('title') || '';
          var label = apName(el);
          // Text the user typed, or a field's value, is content; a button's value is its name.
          var isButtonInput = tag === 'INPUT' && (type === 'submit' || type === 'button' || type === 'reset');
          var fromValue = !named && !isPwd && !isButtonInput &&
            (el.isContentEditable || tag === 'TEXTAREA' || roleAttr === 'textbox' || (!el.innerText && !!el.value));

          if (!label && axRole === 'AXButton') continue;

          var uid = 'ap-\(pass)-' + (uidCounter++);
          el.setAttribute('data-ap-uid', uid);
          out.push({
            uid: uid,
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

        var frames = root.querySelectorAll ? root.querySelectorAll('iframe') : [];
        for (var f = 0; f < frames.length && iframes.length < 30; f++) {
          var fr = frames[f].getBoundingClientRect();
          if (fr.width > 20 && fr.height > 20 && fr.bottom > 0 && fr.top < vh) {
            iframes.push({x: fr.left, y: fr.top, w: fr.width, h: fr.height});
          }
        }

        var all = root.querySelectorAll ? root.querySelectorAll('*') : [];
        for (var j = 0; j < all.length && out.length < 90; j++) {
          if (all[j].shadowRoot) walk(all[j].shadowRoot);
        }
      }

      walk(document);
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
