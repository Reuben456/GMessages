import Cocoa
import WebKit
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - Settings

enum Pref {
    static let badge = "badgeEnabled"
    static let sound = "notificationSound"      // "default", "none", or a sound file name like "Glass.aiff"
    static let autoCopy = "autoCopyCodes"
    static let bounce = "dockBounce"            // 0 off, 1 once, 2 until opened
    static let downloads = "downloadFolder"
    static let followSpace = "followActiveSpace"
    static let zoom = "zoom"

    static func register() {
        UserDefaults.standard.register(defaults: [
            badge: true, sound: "default", autoCopy: false, bounce: 1,
            downloads: FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].path,
            followSpace: false, zoom: 1.0,
            // WebKit reads these for spell check / autocorrect in text fields.
            "WebContinuousSpellCheckingEnabled": true,
            "WebAutomaticSpellingCorrectionEnabled": true,
            "WebGrammarCheckingEnabled": false,
        ])
    }
    static var d: UserDefaults { .standard }
}

let homeURL = URL(string: "https://messages.google.com/web/conversations")!

// Hosts that stay inside the app when a link is clicked; everything else opens in the browser.
func isInternalHost(_ host: String?) -> Bool {
    guard let h = host?.lowercased() else { return true }
    return h == "messages.google.com" || h == "accounts.google.com" || h.hasSuffix(".accounts.google.com")
}

// MARK: - App

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate,
    WKScriptMessageHandler, WKDownloadDelegate, NSUserNotificationCenterDelegate, NSMenuDelegate {

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    var window: NSWindow!
    var webView: WKWebView!
    var popups: [NSWindow] = []
    var activity: NSObjectProtocol?
    var unread = 0
    var downloadTargets: [ObjectIdentifier: URL] = [:]
    var jsToNotification: [String: NSUserNotification] = [:]
    // The modern UserNotifications framework refuses apps that aren't signed with an
    // Apple developer certificate, so this uses the older API, which still works.
    let center = NSUserNotificationCenter.default

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        Pref.register()
        buildMenus()
        setupNotifications()
        buildWindow()
        // Keep receiving messages while the window is closed (no App Nap).
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep], reason: "Receive new messages in the background")
        webView.load(URLRequest(url: homeURL))
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let m = NSMenu()
        m.addItem(withTitle: "New Conversation", action: #selector(newConversation), keyEquivalent: "")
        if !window.isVisible { m.addItem(withTitle: "Show Messages", action: #selector(showWindowAction), keyEquivalent: "") }
        return m
    }

    // MARK: Window + web view

    func buildWindow() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
        config.mediaTypesRequiringUserActionForPlayback = []
        let prefs = config.preferences
        prefs.javaScriptCanOpenWindowsAutomatically = true
        prefs.isElementFullscreenEnabled = true
        // Don't let WebKit throttle or suspend the page while the window is hidden,
        // otherwise new messages (and notifications) stop arriving.
        setPrivatePref(prefs, "pageVisibilityBasedProcessSuppressionEnabled", false)
        setPrivatePref(prefs, "hiddenPageDOMTimerThrottlingEnabled", false)
        setPrivatePref(prefs, "hiddenPageDOMTimerThrottlingAutoIncreases", false)

        let ucc = config.userContentController
        if let url = Bundle.main.url(forResource: "inject", withExtension: "js"),
           let js = try? String(contentsOf: url, encoding: .utf8) {
            ucc.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        ucc.add(self, name: "gm")

        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = true
        webView.isInspectable = true
        webView.pageZoom = CGFloat(Pref.d.double(forKey: Pref.zoom))

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "Messages"
        window.minSize = NSSize(width: 480, height: 420)
        window.contentView = webView
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = false
        window.tabbingMode = .disallowed
        window.center()
        window.setFrameAutosaveName("MainWindow")
        applySpaceBehavior()
        window.makeKeyAndOrderFront(nil)
    }

    func setPrivatePref(_ prefs: WKPreferences, _ key: String, _ value: Bool) {
        let sel = NSSelectorFromString("_set" + key.prefix(1).uppercased() + key.dropFirst() + ":")
        if prefs.responds(to: sel) { prefs.setValue(value, forKey: key) }
    }

    func applySpaceBehavior() {
        window.collectionBehavior = Pref.d.bool(forKey: Pref.followSpace)
            ? [.moveToActiveSpace, .fullScreenPrimary] : [.managed, .fullScreenPrimary]
    }

    // Closing the window only hides it, so messages keep coming in.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === window { window.orderOut(nil); return false }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        if let w = notification.object as? NSWindow { popups.removeAll { $0 === w } }
    }

    @objc func showWindowAction() { showWindow() }

    func showWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func js(_ code: String) { webView.evaluateJavaScript(code, completionHandler: nil) }

    // MARK: Navigation

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.shouldPerformDownload { decisionHandler(.download); return }
        let url = action.request.url
        if let url, let scheme = url.scheme?.lowercased(), !["http", "https", "about", "blob", "data"].contains(scheme) {
            NSWorkspace.shared.open(url)   // tel:, sms:, mailto:, etc.
            decisionHandler(.cancel); return
        }
        // A popup that wanders off Google's sign-in pages goes to the browser instead.
        if webView !== self.webView, action.targetFrame?.isMainFrame ?? true, let url,
           ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
           !["google", "youtube", "gstatic"].contains(where: { (url.host ?? "").contains($0) }) {
            NSWorkspace.shared.open(url)
            popups.first(where: { $0.contentView === webView })?.close()
            decisionHandler(.cancel); return
        }
        if action.navigationType == .linkActivated, action.targetFrame?.isMainFrame ?? true,
           let url, !isInternalHost(url.host) {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel); return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if let http = response.response as? HTTPURLResponse,
           let cd = http.value(forHTTPHeaderField: "Content-Disposition"), cd.lowercased().hasPrefix("attachment") {
            decisionHandler(.download); return
        }
        decisionHandler(response.canShowMIMEType ? .allow : .download)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    // Reload automatically if the page's process crashes.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === self.webView { webView.reload() }
    }

    // MARK: Popups, file picker, dialogs, permissions

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, !url.absoluteString.isEmpty, url.absoluteString != "about:blank",
           !isInternalHost(url.host) {
            NSWorkspace.shared.open(url)
            return nil
        }
        // Google sign-in style popups stay in the app.
        do {
            let child = WKWebView(frame: .zero, configuration: configuration)
            child.uiDelegate = self
            child.navigationDelegate = self
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 680),
                             styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            w.contentView = child
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            w.makeKeyAndOrderFront(nil)
            popups.append(w)
            return child
        }
    }

    func webViewDidClose(_ webView: WKWebView) {
        if let w = popups.first(where: { $0.contentView === webView }) { w.close() }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.message = "Choose files to send"
        let host = webView.window ?? window!
        panel.beginSheetModal(for: host) { completionHandler($0 == .OK ? panel.urls : nil) }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = NSAlert()
        a.messageText = message
        a.runModal()
        completionHandler()
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let a = NSAlert()
        a.messageText = message
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        completionHandler(a.runModal() == .alertFirstButtonReturn)
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(origin.host == "messages.google.com" ? .grant : .deny)
    }

    // MARK: Downloads

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let folder = URL(fileURLWithPath: Pref.d.string(forKey: Pref.downloads) ?? NSHomeDirectory())
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = suggestedFilename.isEmpty ? "Download" : suggestedFilename
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var dest = folder.appendingPathComponent(name)
        var i = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            i += 1
            dest = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(i)" : "\(base) \(i).\(ext)")
        }
        downloadTargets[ObjectIdentifier(download)] = dest
        completionHandler(dest)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let dest = downloadTargets.removeValue(forKey: ObjectIdentifier(download)) else { return }
        DistributedNotificationCenter.default().post(name: .init("com.apple.DownloadFileFinished"), object: dest.path)
        notify("Download complete", dest.lastPathComponent, userInfo: ["download": dest.path])
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let dest = downloadTargets.removeValue(forKey: ObjectIdentifier(download))
        notify("Download failed", dest?.lastPathComponent ?? error.localizedDescription)
    }

    // MARK: Messages from the page

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "notify":
            postMessageNotification(id: body["id"] as? String ?? "", title: body["title"] as? String ?? "",
                                    body: body["body"] as? String ?? "", silent: body["silent"] as? Bool ?? false)
        case "close":
            if let id = body["id"] as? String, let n = jsToNotification.removeValue(forKey: id) {
                center.removeDeliveredNotification(n)
            }
        case "unread":
            unread = body["count"] as? Int ?? 0
            updateBadge()
        default: break
        }
    }

    func updateBadge() {
        NSApp.dockTile.badgeLabel = Pref.d.bool(forKey: Pref.badge) && unread > 0 ? "\(unread)" : nil
    }

    // MARK: Notifications

    func setupNotifications() {
        center.delegate = self
    }

    func notify(_ title: String, _ body: String, userInfo: [String: Any] = [:]) {
        let n = NSUserNotification()
        n.title = title
        n.informativeText = body
        n.userInfo = userInfo
        center.deliver(n)
    }

    func soundName() -> String? {
        switch Pref.d.string(forKey: Pref.sound) ?? "default" {
        case "none": return nil
        case "default": return NSUserNotificationDefaultSoundName
        case let name: return name
        }
    }

    func postMessageNotification(id: String, title: String, body: String, silent: Bool) {
        let n = NSUserNotification()
        n.identifier = "msg-\(UUID().uuidString)"
        n.title = title
        n.informativeText = body
        n.soundName = silent ? nil : soundName()
        n.hasReplyButton = true
        n.responsePlaceholder = "Message"
        let code = extractCode(body)
        if let code {
            n.additionalActions = [NSUserNotificationAction(identifier: "COPY_CODE", title: "Copy Code \(code)")]
            if Pref.d.bool(forKey: Pref.autoCopy) {
                copyToClipboard(code)
                n.subtitle = "Code \(code) copied"
            }
        }
        n.userInfo = ["jsId": id, "title": title, "code": code ?? ""]
        jsToNotification[id] = n
        if jsToNotification.count > 300 { jsToNotification.removeAll() }
        center.deliver(n)

        if !NSApp.isActive {
            switch Pref.d.integer(forKey: Pref.bounce) {
            case 1: NSApp.requestUserAttention(.informationalRequest)
            case 2: NSApp.requestUserAttention(.criticalRequest)
            default: break
            }
        }
    }

    func extractCode(_ text: String) -> String? {
        let lower = text.lowercased()
        let words = ["code", "otp", "passcode", "pin", "verif", "one-time", "one time", "2fa", "login", "log in",
                     "sign in", "sign-in", "security", "authenticat", "token", "password", "código", "codigo"]
        guard words.contains(where: { lower.contains($0) }) else { return nil }
        let patterns = [#"(?<!\d)(?<!\d[.,:/-])(\d{4,8})(?!\d)(?![.,:/-]\d)"#,
                        #"(?<!\d)(?<!\d[.,:/-])(\d{3})[- ](\d{3})(?!\d)(?![.,:/-]\d)"#]
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p),
                  let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { continue }
            return (1..<m.numberOfRanges).compactMap { Range(m.range(at: $0), in: text).map { String(text[$0]) } }.joined()
        }
        return nil
    }

    func copyToClipboard(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    func userNotificationCenter(_ center: NSUserNotificationCenter, shouldPresent notification: NSUserNotification) -> Bool {
        true
    }

    func userNotificationCenter(_ center: NSUserNotificationCenter, didActivate notification: NSUserNotification) {
        let info = notification.userInfo ?? [:]
        let jsId = info["jsId"] as? String ?? ""
        let title = info["title"] as? String ?? ""
        switch notification.activationType {
        case .replied:
            if let text = notification.response?.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                sendReply(jsId: jsId, title: title, text: text)
            }
        case .additionalActionClicked:
            if notification.additionalActivationAction?.identifier == "COPY_CODE",
               let code = info["code"] as? String, !code.isEmpty { copyToClipboard(code) }
        default:
            if let path = info["download"] as? String {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            } else if info["jsId"] != nil {
                showWindow()
                webView.callAsyncJavaScript("return await window.__gm.openFor(id, title);",
                                            arguments: ["id": jsId, "title": title],
                                            in: nil, in: .page, completionHandler: nil)
            } else {
                showWindow()
            }
        }
        center.removeDeliveredNotification(notification)
    }

    func sendReply(jsId: String, title: String, text: String) {
        webView.callAsyncJavaScript("return await window.__gm.reply(id, title, text);",
                                    arguments: ["id": jsId, "title": title, "text": text],
                                    in: nil, in: .page) { [self] result in
            var reason = "error"
            if case .success(let value) = result, let dict = value as? [String: Any] {
                if dict["ok"] as? Bool == true { return }
                reason = dict["reason"] as? String ?? reason
            }
            if reason == "not-confirmed" {
                notify("Couldn't confirm your reply to \(title) was sent", "Check the conversation before sending it again.")
            } else {
                copyToClipboard(text)
                notify("Couldn't send your reply to \(title)", "Your message was copied to the clipboard.")
            }
            showWindow()
        }
    }

    // MARK: Menus

    func buildMenus() {
        let main = NSMenu()

        // App menu
        let app = NSMenu()
        app.addItem(withTitle: "About GMessages", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        let settings = NSMenu(title: "Settings")
        settings.delegate = self
        settingsMenu = settings
        let settingsItem = app.addItem(withTitle: "Settings", action: nil, keyEquivalent: "")
        settingsItem.submenu = settings
        app.addItem(.separator())
        let services = NSMenu()
        app.addItem(withTitle: "Services", action: nil, keyEquivalent: "").submenu = services
        NSApp.servicesMenu = services
        app.addItem(.separator())
        app.addItem(withTitle: "Hide GMessages", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]))
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit GMessages", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(withTitle: "GMessages", action: nil, keyEquivalent: "").submenu = app

        // File
        let file = NSMenu(title: "File")
        file.addItem(item("New Conversation", #selector(newConversation), "n"))
        file.addItem(.separator())
        file.addItem(item("Close Window", #selector(NSWindow.performClose(_:)), "w"))
        main.addItem(withTitle: "File", action: nil, keyEquivalent: "").submenu = file

        // Edit
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(item("Redo", Selector(("redo:")), "z", [.command, .shift]))
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(item("Paste and Match Style", #selector(NSTextView.pasteAsPlainText(_:)), "v", [.command, .option, .shift]))
        edit.addItem(withTitle: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        let spelling = NSMenu(title: "Spelling and Grammar")
        spelling.addItem(withTitle: "Show Spelling and Grammar", action: #selector(NSText.showGuessPanel(_:)), keyEquivalent: ":")
        spelling.addItem(withTitle: "Check Document Now", action: #selector(NSText.checkSpelling(_:)), keyEquivalent: ";")
        spelling.addItem(.separator())
        spelling.addItem(withTitle: "Check Spelling While Typing", action: #selector(NSTextView.toggleContinuousSpellChecking(_:)), keyEquivalent: "")
        spelling.addItem(withTitle: "Check Grammar With Spelling", action: #selector(NSTextView.toggleGrammarChecking(_:)), keyEquivalent: "")
        spelling.addItem(withTitle: "Correct Spelling Automatically", action: #selector(NSTextView.toggleAutomaticSpellingCorrection(_:)), keyEquivalent: "")
        edit.addItem(withTitle: "Spelling and Grammar", action: nil, keyEquivalent: "").submenu = spelling
        edit.addItem(.separator())
        edit.addItem(item("Emoji & Symbols", #selector(NSApplication.orderFrontCharacterPalette(_:)), " ", [.command, .control]))
        main.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit

        // View
        let view = NSMenu(title: "View")
        view.addItem(item("Reload", #selector(reload), "r"))
        view.addItem(.separator())
        view.addItem(item("Actual Size", #selector(zoomReset), "0"))
        view.addItem(item("Zoom In", #selector(zoomIn), "="))
        let plus = item("Zoom In", #selector(zoomIn), "+")
        plus.isHidden = true                      // lets ⌘+ (with shift) zoom too
        plus.allowsKeyEquivalentWhenHidden = true
        view.addItem(plus)
        view.addItem(item("Zoom Out", #selector(zoomOut), "-"))
        view.addItem(.separator())
        view.addItem(item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]))
        main.addItem(withTitle: "View", action: nil, keyEquivalent: "").submenu = view

        // Window
        let win = NSMenu(title: "Window")
        win.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        win.addItem(.separator())
        win.addItem(item("Messages", #selector(showWindowAction), "1"))
        win.addItem(.separator())
        win.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        main.addItem(withTitle: "Window", action: nil, keyEquivalent: "").submenu = win
        NSApp.windowsMenu = win

        NSApp.mainMenu = main
    }

    var settingsMenu: NSMenu?

    func item(_ title: String, _ action: Selector?, _ key: String, _ mods: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods
        return i
    }

    // Settings menu is rebuilt each time it opens so checkmarks are current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === settingsMenu else { return }
        menu.removeAllItems()
        let d = Pref.d

        let login = menu.addItem(withTitle: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())

        menu.addItem(withTitle: "Notification Sound", action: nil, keyEquivalent: "").submenu = soundMenu()
        let auto = menu.addItem(withTitle: "Auto-Copy Verification Codes", action: #selector(toggleAutoCopy), keyEquivalent: "")
        auto.state = d.bool(forKey: Pref.autoCopy) ? .on : .off
        menu.addItem(withTitle: "Send Test Notification", action: #selector(testNotification), keyEquivalent: "")
        menu.addItem(withTitle: "macOS Notification Settings…", action: #selector(openNotificationSettings), keyEquivalent: "")
        menu.addItem(.separator())

        let badge = menu.addItem(withTitle: "Show Unread Count on Dock Icon", action: #selector(toggleBadge), keyEquivalent: "")
        badge.state = d.bool(forKey: Pref.badge) ? .on : .off
        let bounce = NSMenu()
        for (i, t) in ["Don't Bounce", "Bounce Once", "Bounce Until Opened"].enumerated() {
            let b = bounce.addItem(withTitle: t, action: #selector(setBounce(_:)), keyEquivalent: "")
            b.tag = i
            b.state = d.integer(forKey: Pref.bounce) == i ? .on : .off
        }
        menu.addItem(withTitle: "Dock Icon on New Message", action: nil, keyEquivalent: "").submenu = bounce
        menu.addItem(.separator())

        let folder = URL(fileURLWithPath: d.string(forKey: Pref.downloads) ?? "").lastPathComponent
        menu.addItem(withTitle: "Download Folder: \(folder)…", action: #selector(chooseDownloadFolder), keyEquivalent: "")
        let space = menu.addItem(withTitle: "Window Follows Active Space", action: #selector(toggleSpace), keyEquivalent: "")
        space.state = d.bool(forKey: Pref.followSpace) ? .on : .off
        let zoomItem = menu.addItem(withTitle: "Zoom: \(Int((webView.pageZoom * 100).rounded()))%", action: nil, keyEquivalent: "")
        zoomItem.isEnabled = false
    }

    func soundMenu() -> NSMenu {
        let m = NSMenu()
        let current = Pref.d.string(forKey: Pref.sound) ?? "default"
        var options: [(String, String)] = [("None", "none"), ("Default", "default")]
        let system = ((try? FileManager.default.contentsOfDirectory(atPath: "/System/Library/Sounds")) ?? [])
            .map { ($0 as NSString).deletingPathExtension }.sorted()
        options += system.map { ($0, $0) }
        for (i, (title, value)) in options.enumerated() {
            if i == 2 { m.addItem(.separator()) }
            let it = m.addItem(withTitle: title, action: #selector(setSound(_:)), keyEquivalent: "")
            it.representedObject = value
            it.state = value == current ? .on : .off
        }
        return m
    }

    // MARK: Actions

    @objc func newConversation() {
        showWindow()
        js("window.__gm && window.__gm.newConversation()")
    }

    @objc func reload() { webView.reload() }

    func setZoom(_ z: CGFloat) {
        let clamped = min(2.0, max(0.5, (z * 20).rounded() / 20))
        webView.pageZoom = clamped
        Pref.d.set(Double(clamped), forKey: Pref.zoom)
    }
    @objc func zoomIn() { setZoom(webView.pageZoom + 0.1) }
    @objc func zoomOut() { setZoom(webView.pageZoom - 0.1) }
    @objc func zoomReset() { setZoom(1.0) }

    @objc func toggleLogin() {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled { try svc.unregister() } else { try svc.register() }
        } catch {
            let a = NSAlert()
            a.messageText = "Couldn't change the login item"
            a.informativeText = error.localizedDescription
            a.runModal()
        }
    }

    @objc func toggleAutoCopy() { Pref.d.set(!Pref.d.bool(forKey: Pref.autoCopy), forKey: Pref.autoCopy) }

    @objc func toggleBadge() {
        Pref.d.set(!Pref.d.bool(forKey: Pref.badge), forKey: Pref.badge)
        updateBadge()
    }

    @objc func setBounce(_ sender: NSMenuItem) { Pref.d.set(sender.tag, forKey: Pref.bounce) }

    @objc func toggleSpace() {
        Pref.d.set(!Pref.d.bool(forKey: Pref.followSpace), forKey: Pref.followSpace)
        applySpaceBehavior()
    }

    @objc func setSound(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String else { return }
        Pref.d.set(value, forKey: Pref.sound)
        if value != "none" && value != "default" {
            NSSound(named: value)?.play()
        }
    }

    @objc func testNotification() {
        postMessageNotification(id: "", title: "GMessages", body: "Notifications are working. Your code is 123456.", silent: false)
    }

    @objc func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func chooseDownloadFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose where downloaded attachments are saved"
        panel.directoryURL = URL(fileURLWithPath: Pref.d.string(forKey: Pref.downloads) ?? NSHomeDirectory())
        if panel.runModal() == .OK, let url = panel.url { Pref.d.set(url.path, forKey: Pref.downloads) }
    }
}
