// Shows the planner as the desktop on the widest screen, and a clock and
// today's plan on the other screens. Reads only the files in the "desk" folder
// next to the app, plus planner-health.txt when the owner connects it.
import Cocoa
import EventKit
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

// Reads Apple Calendar and Reminders. Adds and edits simple events, adds reminders and
// ticks them off. It never deletes anything, and refuses repeating, shared or guest events.
final class Agenda: NSObject, WKScriptMessageHandlerWithReply {
  let store = EKEventStore()
  var allowed: Bool {
    EKEventStore.authorizationStatus(for: .event) == .fullAccess
      && EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
  }
  func locked(_ e: EKEvent) -> Bool {
    e.hasRecurrenceRules || e.hasAttendees || e.isAllDay || !e.calendar.allowsContentModifications
  }
  func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage,
                             replyHandler reply: @escaping (Any?, String?) -> Void) {
    let m = message.body as? [String: Any] ?? [:]
    let title = String((m["t"] as? String ?? "").prefix(200))
    let start = Date(timeIntervalSince1970: (m["start"] as? Double ?? 0) / 1000)
    let length = max(5, min(1440, m["len"] as? Double ?? 60)) * 60
    let op = m["op"] as? String ?? ""
    if op == "status" { return reply(["ok": allowed], nil) }
    if op == "ask" {
      store.requestFullAccessToEvents { _, _ in
        self.store.requestFullAccessToReminders { _, _ in
          DispatchQueue.main.async { self.store.reset(); reply(["ok": self.allowed], nil) }
        }
      }
      return
    }
    guard allowed else { return reply(nil, "Calendar is not connected") }
    do {
      switch op {
      case "read":
        read(m, reply)
        return
      case "add":
        guard !title.isEmpty, let home = store.defaultCalendarForNewEvents else { return reply(nil, "No calendar to add to") }
        let e = EKEvent(eventStore: store)
        e.calendar = home
        e.title = title
        e.startDate = start
        e.endDate = start.addingTimeInterval(length)
        try store.save(e, span: .thisEvent)
      case "edit":
        guard !title.isEmpty, let e = store.event(withIdentifier: m["id"] as? String ?? "") else { return reply(nil, "That event is gone") }
        guard !locked(e) else { return reply(nil, "Change this one in Calendar") }
        e.title = title
        e.startDate = start
        e.endDate = start.addingTimeInterval(length)
        try store.save(e, span: .thisEvent)
      case "radd":
        guard !title.isEmpty, let home = store.defaultCalendarForNewReminders() else { return reply(nil, "No reminders list to add to") }
        let r = EKReminder(eventStore: store)
        r.calendar = home
        r.title = title
        r.priority = m["p"] as? Int ?? 0
        try store.save(r, commit: true)
      case "rdone":
        guard let r = store.calendarItem(withIdentifier: m["id"] as? String ?? "") as? EKReminder else { return reply(nil, "That reminder is gone") }
        r.isCompleted = m["done"] as? Bool ?? true
        try store.save(r, commit: true)
      default:
        return reply(nil, "Unknown request")
      }
      reply(["ok": true], nil)
    } catch { reply(nil, error.localizedDescription) }
  }
  func read(_ m: [String: Any], _ reply: @escaping (Any?, String?) -> Void) {
    let from = Date(timeIntervalSince1970: (m["from"] as? Double ?? 0) / 1000)
    let to = Date(timeIntervalSince1970: (m["to"] as? Double ?? 0) / 1000)
    let events: [[String: Any]] = store.events(matching: store.predicateForEvents(withStart: from, end: to, calendars: nil))
      .filter { $0.status != .canceled }
      .map { ["id": $0.eventIdentifier ?? "", "title": $0.title ?? "Untitled", "all": $0.isAllDay, "ro": locked($0),
              "start": $0.startDate.timeIntervalSince1970 * 1000, "end": $0.endDate.timeIntervalSince1970 * 1000] }
    func pack(_ r: EKReminder) -> [String: Any] {
      var o: [String: Any] = ["id": r.calendarItemIdentifier, "t": r.title ?? "Untitled", "p": r.priority, "d": r.isCompleted]
      if let c = r.dueDateComponents, let d = Calendar.current.date(from: c) { o["due"] = d.timeIntervalSince1970 * 1000 }
      return o
    }
    let open = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
    let done = store.predicateForCompletedReminders(withCompletionDateStarting: Calendar.current.startOfDay(for: Date()), ending: nil, calendars: nil)
    store.fetchReminders(matching: open) { a in
      let first = (a ?? []).map(pack).sorted { ($0["due"] as? Double ?? .infinity) < ($1["due"] as? Double ?? .infinity) }
      self.store.fetchReminders(matching: done) { b in
        let all = first + (b ?? []).map(pack)
        DispatchQueue.main.async { reply(["events": events, "reminders": all], nil) }
      }
    }
  }
}

let bridge = """
window.deskCal=m=>webkit.messageHandlers.cal.postMessage(m);
window.claude={use:async n=>n!=='desktop'?null:{
  fs:{readFile:async()=>{const t=await webkit.messageHandlers.health.postMessage('');localStorage.setItem('desk-health','1');return t}},
  permissions:{state:async()=>localStorage.getItem('desk-health')?'granted':'prompt'},
  app:{dock:{setIcon:async()=>{}}}}};
"""

final class Delegate: NSObject, NSApplicationDelegate {
  var windows: [DeskWindow] = []
  var item: NSStatusItem!
  let files = Files(), healthHandler = Health(), agenda = Agenda()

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
    menu.addItem(withTitle: "Reload widgets", action: #selector(build), keyEquivalent: "").target = self
    menu.addItem(withTitle: "Turn off widgets", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
    item.menu = menu

    NotificationCenter.default.addObserver(self, selector: #selector(build),
      name: NSApplication.didChangeScreenParametersNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(agendaChanged),
      name: .EKEventStoreChanged, object: agenda.store)
    build()
    if CommandLine.arguments.contains("--snap") {
      DispatchQueue.main.asyncAfter(deadline: .now() + 7) { self.snap() }
    }
  }

  @objc func agendaChanged() {
    DispatchQueue.main.async {
      for w in self.windows { (w.contentView as? WKWebView)?.evaluateJavaScript("window.deskSync&&deskSync();0") }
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
        c.userContentController.addScriptMessageHandler(agenda, contentWorld: .page, name: "cal")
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
