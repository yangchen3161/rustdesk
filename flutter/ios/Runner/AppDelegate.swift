import UIKit
import Flutter
import AVFoundation
import CoreMotion
import Network

@main
@objc class AppDelegate: FlutterAppDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    do {
      // Mix remote audio with other apps while still respecting silent mode.
      try AVAudioSession.sharedInstance().setCategory(.ambient)
    } catch {
      NSLog("Failed to configure audio mixing: %@", error.localizedDescription)
    }
    dummyMethodToEnforceBundling();
    LumeVideoTextureManager.shared.registerRustCallbacks()
    if let controller = window?.rootViewController as? FlutterViewController {
      LumeBackgroundKeepaliveManager.shared.attach(messenger: controller.binaryMessenger)
      LumeNetworkPathMonitor.shared.attach(messenger: controller.binaryMessenger)
      LumeClipboardBridge.shared.attach(messenger: controller.binaryMessenger)
      LumeDeviceOrientationMonitor.shared.attach(messenger: controller.binaryMessenger)
      LumeAudioSessionManager.shared.attach(messenger: controller.binaryMessenger)
      LumeFileShareBridge.shared.attach(messenger: controller.binaryMessenger)
      if let registry = controller.engine?.textureRegistry {
        LumeVideoTextureManager.shared.attach(
          messenger: controller.binaryMessenger,
          textureRegistry: registry
        )
      }
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  // With the UIScene life cycle, the FlutterViewController only exists once the scene
  // connects, and FlutterAppDelegate reaches its engine through `window`. A launch URL
  // also arrives with the scene instead of in launchOptions, so forward it to plugins here.
  func sceneWillConnect(window: UIWindow?, launchURL: URL?) {
    self.window = window
    GeneratedPluginRegistrant.register(with: self)
    if let registrar = self.registrar(forPlugin: "LumeVideoTextureManager") {
      LumeBackgroundKeepaliveManager.shared.attach(messenger: registrar.messenger())
      LumeNetworkPathMonitor.shared.attach(messenger: registrar.messenger())
      LumeClipboardBridge.shared.attach(messenger: registrar.messenger())
      LumeDeviceOrientationMonitor.shared.attach(messenger: registrar.messenger())
      LumeAudioSessionManager.shared.attach(messenger: registrar.messenger())
      LumeFileShareBridge.shared.attach(messenger: registrar.messenger())
      LumeVideoTextureManager.shared.attach(to: registrar)
    } else if let controller = window?.rootViewController as? FlutterViewController {
      LumeBackgroundKeepaliveManager.shared.attach(messenger: controller.binaryMessenger)
      LumeNetworkPathMonitor.shared.attach(messenger: controller.binaryMessenger)
      LumeClipboardBridge.shared.attach(messenger: controller.binaryMessenger)
      LumeDeviceOrientationMonitor.shared.attach(messenger: controller.binaryMessenger)
      LumeAudioSessionManager.shared.attach(messenger: controller.binaryMessenger)
      LumeFileShareBridge.shared.attach(messenger: controller.binaryMessenger)
      if let registry = controller.engine?.textureRegistry {
        LumeVideoTextureManager.shared.attach(
          messenger: controller.binaryMessenger,
          textureRegistry: registry
        )
      }
    }
    var launchOptions: [UIApplication.LaunchOptionsKey: Any] = [:]
    if let launchURL = launchURL {
      launchOptions[.url] = launchURL
    }
    _ = super.application(UIApplication.shared, didFinishLaunchingWithOptions: launchOptions)
  }

  override func applicationDidEnterBackground(_ application: UIApplication) {
    LumeBackgroundKeepaliveManager.shared.handleDidEnterBackground()
    LumeDeviceOrientationMonitor.shared.handleDidEnterBackground()
    super.applicationDidEnterBackground(application)
  }

  override func applicationWillEnterForeground(_ application: UIApplication) {
    LumeBackgroundKeepaliveManager.shared.handleWillEnterForeground()
    LumeDeviceOrientationMonitor.shared.handleWillEnterForeground()
    super.applicationWillEnterForeground(application)
  }

  public func dummyMethodToEnforceBundling() {
      dummy_method_to_enforce_bundling();
    session_get_rgba(nil, 0);
  }
}

@MainActor
final class LumeBackgroundKeepaliveManager {
  static let shared = LumeBackgroundKeepaliveManager()
  private var activeSessions = Set<String>()
  private var isInBackground = false
  private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
  private var channel: FlutterMethodChannel?

  func attach(messenger: FlutterBinaryMessenger) {
    channel?.setMethodCallHandler(nil)
    channel = FlutterMethodChannel(
      name: "com.orbilume.lumedesk/background_keepalive", binaryMessenger: messenger)
    channel?.setMethodCallHandler { call, result in
      guard call.method == "beginSession" || call.method == "endSession" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let args = call.arguments as? [String: Any], let id = args["sessionId"] as? String else {
        result(FlutterError(code: "invalid_session", message: "Expected sessionId", details: nil))
        return
      }
      if call.method == "beginSession" {
        self.activeSessions.insert(id)
        if self.isInBackground || UIApplication.shared.applicationState == .background {
          self.beginBackgroundTaskIfNeeded()
        }
      } else {
        self.activeSessions.remove(id)
        if self.activeSessions.isEmpty {
          self.endBackgroundTask()
        }
      }
      result(nil)
    }
  }

  func handleDidEnterBackground() {
    isInBackground = true
    beginBackgroundTaskIfNeeded()
  }

  private func beginBackgroundTaskIfNeeded() {
    guard !activeSessions.isEmpty, backgroundTaskId == .invalid else { return }
    var taskId: UIBackgroundTaskIdentifier = .invalid
    taskId = UIApplication.shared.beginBackgroundTask(
      withName: "com.orbilume.lumedesk.remote_keepalive"
    ) {
      let expire: @MainActor () -> Void = {
        guard self.backgroundTaskId == taskId else { return }
        self.endBackgroundTask()
      }
      // UIKit requires the task to end before its expiration handler returns.
      if Thread.isMainThread {
        MainActor.assumeIsolated { expire() }
      } else {
        DispatchQueue.main.sync { expire() }
      }
    }
    backgroundTaskId = taskId
  }

  func handleWillEnterForeground() {
    isInBackground = false
    endBackgroundTask()
  }

  private func endBackgroundTask() {
    guard backgroundTaskId != .invalid else { return }
    UIApplication.shared.endBackgroundTask(backgroundTaskId)
    backgroundTaskId = .invalid
  }
}

@MainActor
final class LumeNetworkPathMonitor {
  static let shared = LumeNetworkPathMonitor()

  private let queue = DispatchQueue(label: "com.orbilume.lumedesk.network_readiness")
  private var monitor: NWPathMonitor?
  private var monitorGeneration: Int = 0
  private var channel: FlutterMethodChannel?
  private var hasObservedPath = false
  private var localReachable = true
  private var satisfied = true
  private var interfaceType = "unknown"
  private var epoch = 0

  func attach(messenger: FlutterBinaryMessenger) {
    channel?.setMethodCallHandler(nil)
    let methodChannel = FlutterMethodChannel(
      name: "com.orbilume.lumedesk/network_readiness",
      binaryMessenger: messenger
    )
    methodChannel.setMethodCallHandler { call, result in
      switch call.method {
      case "getSnapshot":
        result(self.snapshotPayload())
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    channel = methodChannel
    restartMonitor()
  }

  private func restartMonitor() {
    monitor?.cancel()
    monitorGeneration = Int(DispatchTime.now().uptimeNanoseconds)
    hasObservedPath = false
    let generation = monitorGeneration
    let nextMonitor = NWPathMonitor()
    nextMonitor.pathUpdateHandler = { [weak self] path in
      let nextSatisfied = path.status == .satisfied
      let nextLocal = nextSatisfied || path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
      let nextInterface = Self.interfaceName(for: path)
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          self?.applyPathUpdate(
            generation: generation,
            satisfied: nextSatisfied,
            localReachable: nextLocal,
            interfaceType: nextInterface
          )
        }
      }
    }
    monitor = nextMonitor
    nextMonitor.start(queue: queue)
  }

  private func applyPathUpdate(
    generation: Int,
    satisfied nextSatisfied: Bool,
    localReachable nextLocal: Bool,
    interfaceType nextInterface: String
  ) {
    guard generation == monitorGeneration else { return }
    let changed = !hasObservedPath || satisfied != nextSatisfied
      || localReachable != nextLocal || interfaceType != nextInterface
    hasObservedPath = true
    guard changed else { return }
    localReachable = nextLocal
    satisfied = nextSatisfied
    interfaceType = nextInterface
    epoch += 1
    channel?.invokeMethod("onPathChanged", arguments: snapshotPayload())
  }

  private func snapshotPayload() -> [String: Any] {
    return [
      "satisfied": satisfied,
      "localReachable": localReachable,
      "monitorId": monitorGeneration,
      "interface": interfaceType,
      "epoch": epoch,
    ]
  }

  private nonisolated static func interfaceName(for path: NWPath) -> String {
    if path.usesInterfaceType(.wifi) { return "wifi" }
    if path.usesInterfaceType(.wiredEthernet) { return "wired" }
    guard path.status == .satisfied else { return "none" }
    if path.usesInterfaceType(.cellular) { return "cellular" }
    if path.usesInterfaceType(.other) { return "other" }
    return "other"
  }
}

private final class LumeClipboardStore: @unchecked Sendable {
  var lastRemoteWriteChangeCount: Int?
  var lastRemoteWriteSessionId: String?
}

@MainActor
final class LumeClipboardBridge {
  static let shared = LumeClipboardBridge()
  private nonisolated static let maxTextBytes = 800 * 1024

  private let queue = DispatchQueue(
    label: "com.orbilume.lumedesk.clipboard",
    qos: .userInitiated
  )
  private let store = LumeClipboardStore()
  private var channel: FlutterMethodChannel?

  func attach(messenger: FlutterBinaryMessenger) {
    channel?.setMethodCallHandler(nil)
    let methodChannel = FlutterMethodChannel(
      name: "com.orbilume.lumedesk/clipboard",
      binaryMessenger: messenger
    )
    methodChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(nil)
        return
      }
      let args = call.arguments as? [String: Any]
      switch call.method {
      case "getStatus":
        let sessionId = args?["sessionId"] as? String
        self.handleGetStatus(sessionId: sessionId, result: result)
      case "readTextIfChanged":
        let lastKnown = (args?["lastKnownChangeCount"] as? NSNumber)?.intValue
        let sessionId = args?["sessionId"] as? String
        self.handleReadTextIfChanged(
          lastKnownChangeCount: lastKnown,
          sessionId: sessionId,
          result: result
        )
      case "writeRemoteText":
        guard let text = args?["text"] as? String else {
          result(FlutterError(code: "invalid_args", message: "Expected text", details: nil))
          return
        }
        let sessionId = args?["sessionId"] as? String
        self.handleWriteRemoteText(text: text, sessionId: sessionId, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    channel = methodChannel
  }

  private func handleGetStatus(sessionId: String?, result: @escaping FlutterResult) {
    queue.async { [store] in
      let pb = UIPasteboard.general
      let currentCount = pb.changeCount
      let hasStrings = pb.hasStrings
      let isRemoteEcho =
        store.lastRemoteWriteChangeCount == currentCount
        && (sessionId == nil || store.lastRemoteWriteSessionId == sessionId)
      DispatchQueue.main.async {
        result([
          "changeCount": currentCount,
          "hasStrings": hasStrings,
          "isRemoteEcho": isRemoteEcho,
        ])
      }
    }
  }

  private func handleReadTextIfChanged(
    lastKnownChangeCount: Int?,
    sessionId: String?,
    result: @escaping FlutterResult
  ) {
    queue.async { [store] in
      let pb = UIPasteboard.general
      let currentCount = pb.changeCount
      let hasStrings = pb.hasStrings
      if store.lastRemoteWriteChangeCount == currentCount
        && (sessionId == nil || store.lastRemoteWriteSessionId == sessionId)
      {
        DispatchQueue.main.async {
          result([
            "status": "remote_echo",
            "changeCount": currentCount,
            "hasStrings": hasStrings,
          ])
        }
        return
      }
      if let known = lastKnownChangeCount, known == currentCount {
        DispatchQueue.main.async {
          result([
            "status": "unchanged",
            "changeCount": currentCount,
            "hasStrings": hasStrings,
          ])
        }
        return
      }
      guard hasStrings else {
        DispatchQueue.main.async {
          result([
            "status": "empty",
            "changeCount": currentCount,
            "hasStrings": false,
          ])
        }
        return
      }
      let text = pb.string
      let afterCount = pb.changeCount
      if store.lastRemoteWriteChangeCount == afterCount
        && (sessionId == nil || store.lastRemoteWriteSessionId == sessionId)
      {
        DispatchQueue.main.async {
          result([
            "status": "remote_echo",
            "changeCount": afterCount,
            "hasStrings": pb.hasStrings,
          ])
        }
        return
      }
      guard let text, !text.isEmpty else {
        DispatchQueue.main.async {
          result([
            "status": "denied_or_empty",
            "changeCount": afterCount,
            "hasStrings": hasStrings,
          ])
        }
        return
      }
      if text.utf8.count > Self.maxTextBytes {
        DispatchQueue.main.async {
          result([
            "status": "too_large",
            "changeCount": afterCount,
            "hasStrings": true,
          ])
        }
        return
      }
      DispatchQueue.main.async {
        result([
          "status": "ok",
          "changeCount": afterCount,
          "hasStrings": true,
          "text": text,
        ])
      }
    }
  }

  private func handleWriteRemoteText(
    text: String,
    sessionId: String?,
    result: @escaping FlutterResult
  ) {
    queue.async { [store] in
      let pb = UIPasteboard.general
      let beforeCount = pb.changeCount
      pb.string = text
      let afterCount = pb.changeCount
      // On iOS, pasteboardd silently ignores writes from backgrounded apps and
      // leaves changeCount untouched. Only mark this changeCount as a remote
      // echo when our write actually took effect.
      if afterCount != beforeCount {
        store.lastRemoteWriteChangeCount = afterCount
        store.lastRemoteWriteSessionId = sessionId
      }
      DispatchQueue.main.async {
        result([
          "changeCount": afterCount,
          "applied": afterCount != beforeCount,
        ])
      }
    }
  }
}

/// Physical gravity-orientation sensor that works even when iOS Portrait Orientation
/// Lock is enabled, matching UU Remote's seamless auto-rotation behavior.
@MainActor
final class LumeDeviceOrientationMonitor {
  static let shared = LumeDeviceOrientationMonitor()

  private let motionManager = CMMotionManager()
  private let motionQueue: OperationQueue = {
    let q = OperationQueue()
    q.name = "com.orbilume.lumedesk.device_orientation"
    q.maxConcurrentOperationCount = 1
    q.qualityOfService = .userInitiated
    return q
  }()

  private var channel: FlutterMethodChannel?
  private var isMonitoringRequested = false
  private var isBackgrounded = false
  private var monitorGeneration = 0
  private var lastConfirmed: String?
  private var pendingCandidate: String?
  private var debounceWorkItem: DispatchWorkItem?

  func attach(messenger: FlutterBinaryMessenger) {
    stopMonitoring()
    channel?.setMethodCallHandler(nil)
    let methodChannel = FlutterMethodChannel(
      name: "com.orbilume.lumedesk/device_orientation",
      binaryMessenger: messenger
    )
    methodChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(nil)
        return
      }
      switch call.method {
      case "start":
        self.startMonitoring()
        result(self.motionManager.isAccelerometerAvailable)
      case "stop":
        self.stopMonitoring()
        result(nil)
      case "getLastOrientation":
        result(self.lastConfirmed)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    channel = methodChannel
  }

  func handleDidEnterBackground() {
    isBackgrounded = true
    pauseUpdates()
  }

  func handleWillEnterForeground() {
    isBackgrounded = false
    if isMonitoringRequested {
      resumeUpdates()
    }
  }

  private func startMonitoring() {
    isMonitoringRequested = true
    if !isBackgrounded {
      resumeUpdates()
    }
  }

  private func stopMonitoring() {
    isMonitoringRequested = false
    lastConfirmed = nil
    pauseUpdates()
  }

  private func pauseUpdates() {
    monitorGeneration += 1
    debounceWorkItem?.cancel()
    debounceWorkItem = nil
    pendingCandidate = nil
    if motionManager.isAccelerometerActive {
      motionManager.stopAccelerometerUpdates()
    }
  }

  private func resumeUpdates() {
    guard motionManager.isAccelerometerAvailable else { return }
    pauseUpdates()
    let generation = monitorGeneration
    motionManager.accelerometerUpdateInterval = 0.10
    motionManager.startAccelerometerUpdates(to: motionQueue) { [weak self] data, _ in
      guard let accel = data?.acceleration else { return }
      let candidate = Self.classify(x: accel.x, y: accel.y, z: accel.z)
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          self?.handleSample(candidate: candidate, generation: generation)
        }
      }
    }
  }

  private func handleSample(candidate: String?, generation: Int) {
    guard generation == monitorGeneration, isMonitoringRequested, !isBackgrounded else {
      return
    }
    guard let candidate else {
      debounceWorkItem?.cancel()
      debounceWorkItem = nil
      pendingCandidate = nil
      return
    }
    if candidate == lastConfirmed {
      debounceWorkItem?.cancel()
      debounceWorkItem = nil
      pendingCandidate = nil
      return
    }
    if candidate == pendingCandidate {
      return
    }
    pendingCandidate = candidate
    debounceWorkItem?.cancel()
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        guard let self,
          generation == self.monitorGeneration,
          self.isMonitoringRequested,
          !self.isBackgrounded,
          self.pendingCandidate == candidate
        else {
          return
        }
        self.pendingCandidate = nil
        self.debounceWorkItem = nil
        self.lastConfirmed = candidate
        self.channel?.invokeMethod("onOrientationChanged", arguments: [
          "orientation": candidate,
        ])
      }
    }
    debounceWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.26, execute: work)
  }

  /// Classifies raw CoreMotion gravity vectors with a flat-surface deadband
  /// (`|z| > 0.78`) and 1.25x axis-dominance hysteresis to eliminate jitter.
  private nonisolated static func classify(x: Double, y: Double, z: Double) -> String? {
    if abs(z) > 0.78 {
      return nil
    }
    let ax = abs(x)
    let ay = abs(y)
    guard max(ax, ay) >= 0.45 else {
      return nil
    }
    if ax > ay * 1.25 {
      // Flutter iOS FlutterPlatformPlugin maps DeviceOrientation.landscapeLeft ->
      // UIInterfaceOrientationMaskLandscapeLeft (UIDeviceOrientationLandscapeRight, notch right, x > 0)
      // and DeviceOrientation.landscapeRight ->
      // UIInterfaceOrientationMaskLandscapeRight (UIDeviceOrientationLandscapeLeft, notch left, x < 0).
      return x < 0 ? "landscapeRight" : "landscapeLeft"
    }
    if ay > ax * 1.25 && y < 0 {
      return "portrait"
    }
    return nil
  }
}

/// Switches iOS AVAudioSession between `.playback` (remote audio active, plays even
/// when the hardware ringer switch is muted while mixing with other apps) and `.ambient`.
@MainActor
final class LumeAudioSessionManager {
  static let shared = LumeAudioSessionManager()
  private var channel: FlutterMethodChannel?

  func attach(messenger: FlutterBinaryMessenger) {
    channel?.setMethodCallHandler(nil)
    let methodChannel = FlutterMethodChannel(
      name: "com.orbilume.lumedesk/audio_session",
      binaryMessenger: messenger
    )
    methodChannel.setMethodCallHandler { call, result in
      guard call.method == "setRemoteAudioActive" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let args = call.arguments as? [String: Any]
      let active = args?["active"] as? Bool ?? false
      do {
        let session = AVAudioSession.sharedInstance()
        if active {
          try session.setCategory(.playback, options: [.mixWithOthers])
          do {
            try session.setActive(true)
          } catch {
            try? session.setCategory(.ambient)
            throw error
          }
        } else {
          try session.setCategory(.ambient)
          try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
        result(true)
      } catch {
        NSLog("Failed to update AVAudioSession (active=%d): %@", active ? 1 : 0, error.localizedDescription)
        result(false)
      }
    }
    channel = methodChannel
  }
}

/// Presents native iOS UIActivityViewController for downloaded files so users
/// can save photos/videos to Photos, export to Files, AirDrop, or forward to
/// Feishu/WeChat in one tap.
@MainActor
final class LumeFileShareBridge {
  static let shared = LumeFileShareBridge()
  private var channel: FlutterMethodChannel?

  func attach(messenger: FlutterBinaryMessenger) {
    channel?.setMethodCallHandler(nil)
    let methodChannel = FlutterMethodChannel(
      name: "com.orbilume.lumedesk/file_share",
      binaryMessenger: messenger
    )
    methodChannel.setMethodCallHandler { call, result in
      MainActor.assumeIsolated {
        guard call.method == "shareFile" else {
          result(FlutterMethodNotImplemented)
          return
        }
        var isDir: ObjCBool = false
        guard let args = call.arguments as? [String: Any],
              let path = args["path"] as? String,
              !path.isEmpty,
              FileManager.default.fileExists(atPath: path, isDirectory: &isDir),
              !isDir.boolValue else {
          result(false)
          return
        }
        guard let presenter = Self.topViewController(),
              !(presenter is UIActivityViewController),
              !presenter.isBeingPresented,
              !presenter.isBeingDismissed,
              presenter.presentedViewController == nil,
              presenter.view.window != nil else {
          result(false)
          return
        }
        let fileURL = URL(fileURLWithPath: path)
        let activityVC = UIActivityViewController(
          activityItems: [fileURL],
          applicationActivities: nil
        )
        if let popover = activityVC.popoverPresentationController {
          popover.sourceView = presenter.view
          popover.sourceRect = CGRect(
            x: presenter.view.bounds.midX,
            y: presenter.view.bounds.midY,
            width: 1,
            height: 1
          )
          popover.permittedArrowDirections = []
        }
        presenter.present(activityVC, animated: true) {
          result(true)
        }
      }
    }
    channel = methodChannel
  }

  private static func topViewController() -> UIViewController? {
    let windowScenes = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
    let activeWindows = windowScenes
      .filter { $0.activationState == .foregroundActive }
      .flatMap { $0.windows }
    let fallbackWindows = windowScenes.flatMap { $0.windows }
    let keyWindow = activeWindows.first(where: { $0.isKeyWindow })
      ?? fallbackWindows.first(where: { $0.isKeyWindow })
      ?? activeWindows.first
      ?? fallbackWindows.first
    var top = keyWindow?.rootViewController
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }
}
