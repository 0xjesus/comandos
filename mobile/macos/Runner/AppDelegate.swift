import Cocoa
import Darwin
import FlutterMacOS
import UserNotifications

@main
class AppDelegate: FlutterAppDelegate, UNUserNotificationCenterDelegate {
  override func applicationDidFinishLaunching(_ notification: Notification) {
    super.applicationDidFinishLaunching(notification)
    setupNotificationCenter()
    MacNotifyLoopbackServer.shared.start()
  }

  override func applicationWillTerminate(_ notification: Notification) {
    MacNotifyLoopbackServer.shared.stop()
    super.applicationWillTerminate(notification)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  private func setupNotificationCenter() {
    let center = UNUserNotificationCenter.current()
    center.delegate = self

    let approveAction = UNNotificationAction(
      identifier: "COMANDOS_APPROVE",
      title: "Aprobar 1 vez",
      options: []
    )
    let denyAction = UNNotificationAction(
      identifier: "COMANDOS_DENY",
      title: "Rechazar",
      options: [.destructive]
    )
    let openAction = UNNotificationAction(
      identifier: "COMANDOS_OPEN",
      title: "Abrir",
      options: [.foreground]
    )

    let approvalCategory = UNNotificationCategory(
      identifier: "COMANDOS_HUB_APPROVAL",
      actions: [approveAction, denyAction, openAction],
      intentIdentifiers: [],
      options: []
    )
    let waitingCategory = UNNotificationCategory(
      identifier: "COMANDOS_WAITING",
      actions: [openAction],
      intentIdentifiers: [],
      options: []
    )
    center.setNotificationCategories([approvalCategory, waitingCategory])
    center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    if #available(macOS 11.0, *) {
      completionHandler([.banner, .sound, .list])
    } else {
      completionHandler([.alert, .sound])
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let info = response.notification.request.content.userInfo
    let session = info["session"] as? String ?? ""
    let pane = info["pane"] as? String ?? ""
    let eventId = info["eventId"] as? String ?? ""

    switch response.actionIdentifier {
    case "COMANDOS_APPROVE":
      if !eventId.isEmpty {
        MacNotifyLoopbackServer.postDash(
          path: "/api/hub/approval-decide",
          body: ["id": eventId, "decision": "approve"]
        )
      }
    case "COMANDOS_DENY":
      if !eventId.isEmpty {
        MacNotifyLoopbackServer.postDash(
          path: "/api/hub/approval-decide",
          body: ["id": eventId, "decision": "deny"]
        )
      }
    default:
      DispatchQueue.main.async {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first?.makeKeyAndOrderFront(nil)
      }
      if !session.isEmpty {
        var payload: [String: Any] = ["session": session]
        if pane.hasPrefix("%") { payload["pane"] = pane }
        MacNotifyLoopbackServer.postDash(path: "/focus", body: payload)
      }
    }
    completionHandler()
  }
}

/// Loopback-only POSIX HTTP bridge (`127.0.0.1:4778`) accepting `POST /notify`
/// and `POST /dismiss` from `cc-dash` / hooks and presenting native macOS
/// actionable notifications via `UNUserNotificationCenter`.
final class MacNotifyLoopbackServer {
  static let shared = MacNotifyLoopbackServer(port: 4778)

  private let port: UInt16
  private var listenFd: Int32 = -1
  private var running = false
  private let lock = NSLock()
  private let acceptQueue = DispatchQueue(label: "app.comandos.notifyd-mac.accept", qos: .utility)
  private let workerQueue = DispatchQueue(label: "app.comandos.notifyd-mac.worker", qos: .utility, attributes: .concurrent)

  init(port: UInt16) {
    self.port = port
  }

  func start() {
    lock.lock()
    if running {
      lock.unlock()
      return
    }
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else {
      lock.unlock()
      return
    }
    var reuse: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let bound = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bound == 0, Darwin.listen(fd, 16) == 0 else {
      Darwin.close(fd)
      lock.unlock()
      return
    }
    self.listenFd = fd
    self.running = true
    lock.unlock()

    acceptQueue.async { [weak self] in
      while let self = self, self.running {
        var clientAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let cfd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
          ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.accept(fd, sa, &len)
          }
        }
        if cfd < 0 {
          if !self.running { break }
          continue
        }
        self.workerQueue.async {
          self.handleClient(cfd)
        }
      }
    }
  }

  func stop() {
    running = false
    if listenFd >= 0 {
      Darwin.close(listenFd)
      listenFd = -1
    }
  }

  private func handleClient(_ fd: Int32) {
    defer { Darwin.close(fd) }
    var tv = timeval(tv_sec: 3, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var acc = Data()
    var buf = [UInt8](repeating: 0, count: 8192)
    var expectedTotal: Int? = nil
    while acc.count <= 200_000 {
      let n = Darwin.recv(fd, &buf, buf.count, 0)
      if n <= 0 { break }
      acc.append(buf, count: n)
      if expectedTotal == nil, let sep = acc.range(of: Data("\r\n\r\n".utf8)) {
        let headerText = String(data: acc[..<sep.lowerBound], encoding: .utf8) ?? ""
        let cl = parseContentLength(headerText)
        expectedTotal = sep.upperBound + cl
      }
      if let total = expectedTotal, acc.count >= total {
        break
      }
    }
    if acc.count > 200_000 {
      sendResponse(fd: fd, status: "413 Payload Too Large", body: "{\"ok\":false}")
      return
    }
    guard let sep = acc.range(of: Data("\r\n\r\n".utf8)) else {
      sendResponse(fd: fd, status: "400 Bad Request", body: "{\"ok\":false}")
      return
    }
    let headerText = String(data: acc[..<sep.lowerBound], encoding: .utf8) ?? ""
    let cl = parseContentLength(headerText)
    let bodyStart = sep.upperBound
    let bodyEnd = min(acc.count, bodyStart + cl)
    let bodyData = cl > 0 ? acc.subdata(in: bodyStart..<bodyEnd) : Data()
    dispatch(fd: fd, headerText: headerText, bodyData: bodyData)
  }

  private func parseContentLength(_ headerText: String) -> Int {
    for line in headerText.split(separator: "\r\n") {
      if line.lowercased().hasPrefix("content-length:") {
        let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
        return max(0, min(Int(val) ?? 0, 200_000))
      }
    }
    return 0
  }

  private func dispatch(fd: Int32, headerText: String, bodyData: Data) {
    let lines = headerText.split(separator: "\r\n")
    guard let first = lines.first else {
      sendResponse(fd: fd, status: "400 Bad Request", body: "{\"ok\":false}")
      return
    }
    for line in lines.dropFirst() {
      if line.lowercased().hasPrefix("origin:") {
        let origin = line.dropFirst("origin:".count).trimmingCharacters(in: .whitespaces).lowercased()
        if !(origin.hasPrefix("http://127.0.0.1") || origin.hasPrefix("http://localhost")) {
          sendResponse(fd: fd, status: "403 Forbidden", body: "{\"ok\":false}")
          return
        }
      }
    }
    let parts = first.split(separator: " ")
    guard parts.count >= 2 else {
      sendResponse(fd: fd, status: "400 Bad Request", body: "{\"ok\":false}")
      return
    }
    let method = String(parts[0])
    let path = String(parts[1]).split(separator: "?").first.map(String.init) ?? ""
    if method == "GET" && (path == "/health" || path == "/") {
      sendResponse(fd: fd, status: "200 OK", body: "{\"ok\":true,\"platform\":\"macos\"}")
      return
    }
    guard method == "POST", (path == "/notify" || path == "/dismiss") else {
      sendResponse(fd: fd, status: "404 Not Found", body: "{\"ok\":false}")
      return
    }
    guard let obj = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any] else {
      sendResponse(fd: fd, status: "400 Bad Request", body: "{\"ok\":false}")
      return
    }

    if path == "/dismiss" {
      let eventId = obj["eventId"] as? String ?? ""
      let session = obj["session"] as? String ?? ""
      let pane = obj["pane"] as? String ?? ""
      let ids = [eventId, "\(session)|\(pane)", session].filter { !$0.isEmpty }
      if !ids.isEmpty {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
      }
      sendResponse(fd: fd, status: "200 OK", body: "{\"ok\":true}")
      return
    }

    let kind = obj["kind"] as? String ?? "done"
    let title = obj["title"] as? String ?? "ComandOS"
    let project = obj["project"] as? String ?? ""
    let body = obj["body"] as? String ?? ""
    let full = obj["full"] as? String ?? ""
    let session = obj["session"] as? String ?? ""
    let pane = obj["pane"] as? String ?? ""
    let eventId = obj["eventId"] as? String ?? ""

    let content = UNMutableNotificationContent()
    content.title = project.isEmpty ? title : "\(project) · \(title)"
    let text = !body.isEmpty ? body : full
    content.body = String(text.prefix(520))
    content.sound = .default
    if kind == "hub_approval" {
      content.categoryIdentifier = "COMANDOS_HUB_APPROVAL"
    } else if kind == "waiting" || kind == "context_limit" {
      content.categoryIdentifier = "COMANDOS_WAITING"
    }
    content.userInfo = [
      "session": session,
      "pane": pane,
      "eventId": eventId,
      "kind": kind,
    ]

    let identifier: String
    if !eventId.isEmpty {
      identifier = eventId
    } else if !session.isEmpty {
      identifier = pane.isEmpty ? session : "\(session)|\(pane)"
    } else {
      identifier = UUID().uuidString
    }
    let req = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
    UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    sendResponse(fd: fd, status: "200 OK", body: "{\"ok\":true}")
  }

  private func sendResponse(fd: Int32, status: String, body: String) {
    let payload = "HTTP/1.0 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    let bytes = Array(payload.utf8)
    _ = bytes.withUnsafeBytes { ptr in
      Darwin.send(fd, ptr.baseAddress, bytes.count, 0)
    }
  }

  private static func resolveDashConfig() -> (baseUrl: String, token: String) {
    let env = ProcessInfo.processInfo.environment
    let host = (env["COMANDOS_DASH_HOST"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let port = (env["COMANDOS_DASH_PORT"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let schemeRaw = (env["COMANDOS_DASH_SCHEME"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let scheme = (schemeRaw == "https" || schemeRaw == "http") ? schemeRaw : "http"
    let resolvedHost = host.isEmpty ? "127.0.0.1" : host
    let resolvedPort = port.isEmpty ? (scheme == "https" ? "" : "4777") : port
    let baseUrl = resolvedPort.isEmpty ? "\(scheme)://\(resolvedHost)" : "\(scheme)://\(resolvedHost):\(resolvedPort)"

    var token = (env["COMANDOS_DASH_TOKEN"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if token.isEmpty {
      let tokenPath = (NSHomeDirectory() as NSString).appendingPathComponent(".claude/hooks/dash-token")
      if let raw = try? String(contentsOfFile: tokenPath, encoding: .utf8) {
        token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }
    return (baseUrl, token)
  }

  static func postDash(path: String, body: [String: Any]) {
    let cfg = resolveDashConfig()
    guard let url = URL(string: "\(cfg.baseUrl)\(path)"),
          let data = try? JSONSerialization.data(withJSONObject: body) else { return }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if !cfg.token.isEmpty {
      req.setValue("Bearer \(cfg.token)", forHTTPHeaderField: "Authorization")
    }
    req.httpBody = data
    req.timeoutInterval = 5
    URLSession.shared.dataTask(with: req) { _, resp, err in
      let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
      if err != nil || status < 200 || status >= 300 {
        DispatchQueue.main.async {
          NSApp.activate(ignoringOtherApps: true)
          NSApp.windows.first?.makeKeyAndOrderFront(nil)
        }
      }
    }.resume()
  }
}
