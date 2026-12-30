// Shows the planner as the desktop on the widest screen, and a clock and
// today's plan on the other screens. Reads only the files in the "desk" folder
// next to the app, plus planner-health.txt when the owner connects it.
import Cocoa
import WebKit

let root = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("desk")
let health = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
  "Library/Mobile Documents/iCloud~is~workflow~my~workflows/Documents/planner-health.txt")

final class DeskWindow: NSWindow {
  var takesKeys = false
  override var canBecomeKey: Bool { takesKeys }
}

final class Files: NSObject, WKURLSchemeHandler {
  func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
    let url = task.request.url!
    let name = url.lastPathComponent
    let types = ["html": "text/html; charset=utf-8", "jpg": "image/jpeg"]
    guard !name.hasPrefix("."), let type = types[url.pathExtension],
      let data = try? Data(contentsOf: root.appendingPathComponent(name)),
      let reply = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": type, "Content-Length": String(data.count), "Cache-Control": "no-store"])
    else {
      task.didFailWithError(URLError(.fileDoesNotExist))
      return
    }
    task.didReceive(reply)
    task.didReceive(data)
    task.didFinish()
  }
  func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

final class Health: NSObject, WKScriptMessageHandlerWithReply {
  func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage,
                             replyHandler: @escaping (Any?, String?) -> Void) {
    do { replyHandler(try String(contentsOf: health, encoding: .utf8), nil) }
    catch {
      let missing = !FileManager.default.fileExists(atPath: health.path)
      replyHandler(nil, missing ? "ENOENT: no file" : "EPERM: \(error.localizedDescription)")
    }
  }
}

let bridge = """
window.claude={use:async n=>n!=='desktop'?null:{
  fs:{readFile:async()=>{const t=await webkit.messageHandlers.health.postMessage('');localStorage.setItem('desk-health','1');return t}},
  permissions:{state:async()=>localStorage.getItem('desk-health')?'granted':'prompt'},
  app:{dock:{setIcon:async()=>{}}}}};
"""

final class Delegate: NSObject, NSApplicationDelegate {
  var windows: [DeskWindow] = []
  var item: NSStatusItem!
  let files = Files(), healthHandler = Health()

  func applicationDidFinishLaunching(_ n: Notification) {
    let edit = NSMenu(title: "Edit")
    edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    let bar = NSMenu(), holder = NSMenuItem()
    bar.addItem(NSMenuItem())
    holder.submenu = edit
    bar.addItem(holder)
    NSApp.mainMenu = bar

    item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    item.button?.image = NSImage(systemSymbolName: "gauge.with.needle", accessibilityDescription: "Desk")
    let menu = NSMenu()
    menu.addItem(withTitle: "Reload desktop", action: #selector(build), keyEquivalent: "").target = self
    menu.addItem(withTitle: "Turn off desktop dashboard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
    item.menu = menu

    NotificationCenter.default.addObserver(self, selector: #selector(build),
      name: NSApplication.didChangeScreenParametersNotification, object: nil)
    build()
    if CommandLine.arguments.contains("--snap") {
      DispatchQueue.main.asyncAfter(deadline: .now() + 7) { self.snap() }
    }
  }

  @objc func build() {
    windows.forEach { $0.close() }
    windows = []
    let screens = NSScreen.screens.sorted { $0.frame.minX < $1.frame.minX }
    guard let wide = screens.max(by: { $0.frame.width < $1.frame.width }) else { return }
    var side = 0
    for s in screens {
      let isMain = s == wide
      let page = isMain ? "desk://app/index.html" : "desk://app/side.html" + (side == 0 ? "#left" : "#middle")
      if !isMain { side += 1 }
      let w = DeskWindow(contentRect: s.frame, styleMask: .borderless, backing: .buffered, defer: false)
      w.isReleasedWhenClosed = false
      w.takesKeys = isMain
      w.ignoresMouseEvents = !isMain
      // Side screens sit under the desktop icons. The planner sits above them so it can be clicked.
      w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(isMain ? .desktopIconWindow : .desktopWindow)) + 1)
      w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
      w.backgroundColor = .black
      w.hasShadow = false
      let c = WKWebViewConfiguration()
      c.setURLSchemeHandler(files, forURLScheme: "desk")
      if isMain {
        c.userContentController.addUserScript(WKUserScript(source: bridge, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        c.userContentController.addScriptMessageHandler(healthHandler, contentWorld: .page, name: "health")
      }
      let v = WKWebView(frame: NSRect(origin: .zero, size: s.frame.size), configuration: c)
      v.autoresizingMask = [.width, .height]
      v.load(URLRequest(url: URL(string: page)!))
      w.contentView = v
      w.setFrame(s.frame, display: true)
      w.orderFront(nil)
      windows.append(w)
    }
  }

  // Pictures of our own pages only, never of the screen.
  func snap() {
    for (i, w) in windows.enumerated() {
      (w.contentView as? WKWebView)?.takeSnapshot(with: nil) { image, _ in
        guard let t = image?.tiffRepresentation, let b = NSBitmapImageRep(data: t),
          let j = b.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else { return }
        try? j.write(to: root.appendingPathComponent("snap-\(i).jpg"))
      }
    }
  }
}

let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
