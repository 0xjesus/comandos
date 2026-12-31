import AVFoundation
import Flutter
import UIKit
import UniformTypeIdentifiers
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var nativeBridge: ComandosNativeBridge?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    if let controller = window?.rootViewController as? FlutterViewController {
      let bridge = ComandosNativeBridge(controller: controller)
      nativeBridge = bridge
      UNUserNotificationCenter.current().delegate = bridge
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}

/// iOS native counterpart to Android's `NativeBridge.kt` (`comandos/native`).
/// Implements QR scanning (`AVFoundation`), local notifications (`UserNotifications`),
/// app settings deep-link, and external URL opening without extra third-party pods.
final class ComandosNativeBridge: NSObject, UNUserNotificationCenterDelegate, UIDocumentPickerDelegate {
  private weak var controller: FlutterViewController?
  private let channel: FlutterMethodChannel
  private var pendingTap: [String: String]?
  private var pickFileResult: FlutterResult?
  private static let maxPickBytes: Int64 = 100 * 1024 * 1024

  init(controller: FlutterViewController) {
    self.controller = controller
    self.channel = FlutterMethodChannel(
      name: "comandos/native",
      binaryMessenger: controller.binaryMessenger
    )
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "scanQr":
      presentQrScanner(result: result)

    case "notificationsAllowed":
      UNUserNotificationCenter.current().getNotificationSettings { settings in
        let ok = settings.authorizationStatus == .authorized
          || settings.authorizationStatus == .provisional
          || settings.authorizationStatus == .ephemeral
        DispatchQueue.main.async { result(ok) }
      }

    case "requestNotifications":
      UNUserNotificationCenter.current().requestAuthorization(
        options: [.alert, .sound, .badge]
      ) { granted, _ in
        DispatchQueue.main.async { result(granted) }
      }

    case "notify":
      postLocalNotification(args: args, result: result)

    case "cancel":
      if let tag = args["tag"] as? String, !tag.isEmpty {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [tag])
        center.removeDeliveredNotifications(withIdentifiers: [tag])
      }
      result(nil)

    case "cancelAll":
      let center = UNUserNotificationCenter.current()
      center.removeAllPendingNotificationRequests()
      center.removeAllDeliveredNotifications()
      result(nil)

    case "takeTap":
      let tap = pendingTap
      pendingTap = nil
      result(tap)

    case "openSettings":
      if let url = URL(string: UIApplication.openSettingsURLString) {
        DispatchQueue.main.async {
          UIApplication.shared.open(url, options: [:]) { _ in result(nil) }
        }
      } else {
        result(nil)
      }

    case "openUrl":
      guard let raw = args["url"] as? String,
            let url = URL(string: raw),
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https" || scheme == "mailto" else {
        result(false)
        return
      }
      DispatchQueue.main.async {
        UIApplication.shared.open(url, options: [:]) { ok in result(ok) }
      }

    case "pickFile":
      presentDocumentPicker(result: result)

    case "prepareMediaPlayback":
      do {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try audio.setActive(true)
        result(true)
      } catch {
        result(false)
      }

    // Android-only foreground/Auto services: degrade cleanly on iOS.
    case "watchStart", "watchRunning", "watchTakeLost", "dictationStart", "callStart", "requestBluetooth":
      result(false)
    case "watchStop", "dictationStop", "callStop", "callUpdateNotice",
         "carCallState", "carTheme", "carReplied":
      result(nil)
    case "callSetSpeaker", "callRoute":
      result("none")
    case "takeCarReplies":
      result([])

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Local Notifications

  private func postLocalNotification(args: [String: Any], result: @escaping FlutterResult) {
    let tag = (args["tag"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let id = (tag?.isEmpty == false) ? tag! : UUID().uuidString
    let title = (args["title"] as? String) ?? "ComandOS"
    let body = (args["body"] as? String) ?? ""
    let urgent = (args["urgent"] as? Bool) ?? false

    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = urgent ? .default : nil
    var info: [AnyHashable: Any] = [:]
    if let session = args["session"] as? String, !session.isEmpty {
      info["session"] = session
    }
    if let pane = args["pane"] as? String, !pane.isEmpty {
      info["pane"] = pane
    }
    content.userInfo = info

    let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request) { _ in
      DispatchQueue.main.async { result(nil) }
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    if #available(iOS 14.0, *) {
      completionHandler([.banner, .list, .sound])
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
    var payload: [String: String] = [:]
    if let session = info["session"] as? String, !session.isEmpty {
      payload["session"] = session
    }
    if let pane = info["pane"] as? String, !pane.isEmpty {
      payload["pane"] = pane
    }
    if !payload.isEmpty {
      pendingTap = payload
      DispatchQueue.main.async { [weak self] in
        self?.channel.invokeMethod("tap", arguments: payload)
      }
    }
    completionHandler()
  }

  // MARK: - Native AVFoundation QR Scanner

  private func presentQrScanner(result: @escaping FlutterResult) {
    guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
      result(["error": "failed"])
      return
    }
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
      launchQrController(result: result)
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
        DispatchQueue.main.async {
          if granted {
            self?.launchQrController(result: result)
          } else {
            result(["error": "denied"])
          }
        }
      }
    case .denied, .restricted:
      result(["error": "denied"])
    @unknown default:
      result(["error": "failed"])
    }
  }

  private func launchQrController(result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let host = self?.topViewController() else {
        result(["error": "failed"])
        return
      }
      var settled = false
      let scanner = QrScannerViewController { payload in
        guard !settled else { return }
        settled = true
        result(payload)
      }
      scanner.modalPresentationStyle = .fullScreen
      host.present(scanner, animated: true)
    }
  }

  // MARK: - Native Document Picker (`pickFile`)

  private func presentDocumentPicker(result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      guard self.pickFileResult == nil else {
        result(["error": "File picker already open"])
        return
      }
      guard let host = self.topViewController() else {
        result(["error": "No active window to pick a file"])
        return
      }
      self.pickFileResult = result
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.item], asCopy: true)
      picker.delegate = self
      picker.allowsMultipleSelection = false
      host.present(picker, animated: true)
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let cb = pickFileResult
    pickFileResult = nil
    cb?(nil)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    let cb = pickFileResult
    pickFileResult = nil
    guard let cb, let srcUrl = urls.first else {
      cb?(nil)
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let accessing = srcUrl.startAccessingSecurityScopedResource()
      defer { if accessing { srcUrl.stopAccessingSecurityScopedResource() } }
      do {
        let displayName = srcUrl.lastPathComponent.isEmpty ? "file" : srcUrl.lastPathComponent
        let safeName = String(
          displayName.map { ($0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0))) ? $0 : "_" }
        ).trimmingCharacters(in: CharacterSet(charactersIn: ".")).prefix(100)
        let finalName = safeName.isEmpty ? "file" : String(safeName)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("picked_uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dstUrl = dir.appendingPathComponent("\(Int(Date().timeIntervalSince1970 * 1000))_\(finalName)")
        if FileManager.default.fileExists(atPath: dstUrl.path) {
          try FileManager.default.removeItem(at: dstUrl)
        }
        try FileManager.default.copyItem(at: srcUrl, to: dstUrl)
        let attrs = try FileManager.default.attributesOfItem(atPath: dstUrl.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        if size <= 0 {
          try? FileManager.default.removeItem(at: dstUrl)
          DispatchQueue.main.async { cb(["error": "Selected file is empty"]) }
          return
        }
        if size > ComandosNativeBridge.maxPickBytes {
          try? FileManager.default.removeItem(at: dstUrl)
          DispatchQueue.main.async { cb(["error": "File exceeds 100 MB limit"]) }
          return
        }
        let mime = UTType(filenameExtension: srcUrl.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        DispatchQueue.main.async {
          cb([
            "path": dstUrl.path,
            "name": displayName,
            "mime": mime,
            "size": size,
          ])
        }
      } catch {
        DispatchQueue.main.async { cb(["error": error.localizedDescription]) }
      }
    }
  }

  private func topViewController() -> UIViewController? {
    var top: UIViewController? = controller
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }
}

private final class QrScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
  private let onFinish: ([String: String]) -> Void
  private let session = AVCaptureSession()
  private var previewLayer: AVCaptureVideoPreviewLayer?
  private var completed = false

  init(onFinish: @escaping ([String: String]) -> Void) {
    self.onFinish = onFinish
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

  override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = UIColor(red: 10/255, green: 13/255, blue: 19/255, alpha: 1)
    configureCapture()
    configureOverlay()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    previewLayer?.frame = view.bounds
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    if session.isRunning {
      DispatchQueue.global(qos: .userInitiated).async { [session] in
        session.stopRunning()
      }
    }
  }

  private func configureCapture() {
    guard let device = AVCaptureDevice.default(for: .video),
          let input = try? AVCaptureDeviceInput(device: device),
          session.canAddInput(input) else {
      finish(with: ["error": "failed"])
      return
    }
    session.addInput(input)

    let output = AVCaptureMetadataOutput()
    guard session.canAddOutput(output) else {
      finish(with: ["error": "failed"])
      return
    }
    session.addOutput(output)
    output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
    output.metadataObjectTypes = [.qr]

    let preview = AVCaptureVideoPreviewLayer(session: session)
    preview.videoGravity = .resizeAspectFill
    preview.frame = view.bounds
    view.layer.addSublayer(preview)
    previewLayer = preview

    DispatchQueue.global(qos: .userInitiated).async { [session] in
      session.startRunning()
    }
  }

  private func configureOverlay() {
    let frameBox = UIView()
    frameBox.translatesAutoresizingMaskIntoConstraints = false
    frameBox.layer.borderColor = UIColor(red: 139/255, green: 124/255, blue: 255/255, alpha: 0.95).cgColor
    frameBox.layer.borderWidth = 2.5
    frameBox.layer.cornerRadius = 18
    frameBox.backgroundColor = .clear
    view.addSubview(frameBox)

    let isEs = Locale.preferredLanguages.first?.lowercased().hasPrefix("es") == true
    let titleLabel = UILabel()
    titleLabel.translatesAutoresizingMaskIntoConstraints = false
    titleLabel.text = isEs ? "Escanea el QR de ComandOS" : "Scan the ComandOS QR code"
    titleLabel.textColor = UIColor(red: 234/255, green: 240/255, blue: 251/255, alpha: 1)
    titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
    titleLabel.textAlignment = .center
    view.addSubview(titleLabel)

    let closeBtn = UIButton(type: .system)
    closeBtn.translatesAutoresizingMaskIntoConstraints = false
    closeBtn.setTitle(isEs ? "Cancelar" : "Cancel", for: .normal)
    closeBtn.setTitleColor(.white, for: .normal)
    closeBtn.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
    closeBtn.backgroundColor = UIColor(red: 10/255, green: 13/255, blue: 19/255, alpha: 0.82)
    closeBtn.layer.cornerRadius = 20
    closeBtn.layer.borderWidth = 1
    closeBtn.layer.borderColor = UIColor.white.withAlphaComponent(0.18).cgColor
    closeBtn.contentEdgeInsets = UIEdgeInsets(top: 10, left: 22, bottom: 10, right: 22)
    closeBtn.addTarget(self, action: #selector(onCancel), for: .touchUpInside)
    view.addSubview(closeBtn)

    NSLayoutConstraint.activate([
      frameBox.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      frameBox.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -16),
      frameBox.widthAnchor.constraint(equalToConstant: 250),
      frameBox.heightAnchor.constraint(equalToConstant: 250),

      titleLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      titleLabel.bottomAnchor.constraint(equalTo: frameBox.topAnchor, constant: -24),

      closeBtn.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      closeBtn.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -28),
    ])
  }

  @objc private func onCancel() {
    finish(with: ["error": "cancelled"])
  }

  func metadataOutput(
    _ output: AVCaptureMetadataOutput,
    didOutput metadataObjects: [AVMetadataObject],
    from connection: AVCaptureConnection
  ) {
    guard !completed,
          let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
          let value = obj.stringValue,
          !value.isEmpty else {
      return
    }
    UINotificationFeedbackGenerator().notificationOccurred(.success)
    finish(with: ["text": value])
  }

  private func finish(with payload: [String: String]) {
    guard !completed else { return }
    completed = true
    if session.isRunning {
      DispatchQueue.global(qos: .userInitiated).async { [session] in
        session.stopRunning()
      }
    }
    dismiss(animated: true) { [onFinish] in
      onFinish(payload)
    }
  }
}
