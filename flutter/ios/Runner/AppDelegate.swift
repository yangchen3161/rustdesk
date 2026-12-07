import UIKit
import Flutter
import AVFoundation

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
      LumeVideoTextureManager.shared.attach(to: registrar)
    } else if let controller = window?.rootViewController as? FlutterViewController {
      LumeBackgroundKeepaliveManager.shared.attach(messenger: controller.binaryMessenger)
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
    super.applicationDidEnterBackground(application)
  }

  override func applicationWillEnterForeground(_ application: UIApplication) {
    LumeBackgroundKeepaliveManager.shared.handleWillEnterForeground()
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
