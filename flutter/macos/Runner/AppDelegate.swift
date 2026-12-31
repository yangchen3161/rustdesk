import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
    var launched = false

    private static let backgroundHelperFlags: Set<String> = [
        "--server",
        "--media-worker",
        "--cm",
        "--tray",
        "--service",
        "--whiteboard",
        "--install",
        "--uninstall",
        "--silent-install",
        "--install-service",
        "--uninstall-service",
        "--update",
        "--remove",
        "--import-config",
        "--version",
        "--build-date",
        "--check-hwcodec-config",
        "--password",
        "--set-unlock-pin",
        "--get-id",
        "--set-id",
        "--config",
        "--option",
        "--assign",
        "--deploy",
    ]

    static func isHeadlessSmokeProcess() -> Bool {
        return ProcessInfo.processInfo.environment["KAPIDESK_SMOKE_HEADLESS"] == "1"
    }

    static func isBackgroundHelperProcess() -> Bool {
        return isHeadlessSmokeProcess()
            || CommandLine.arguments.dropFirst().contains { backgroundHelperFlags.contains($0) }
    }

    static func activateCurrentApplication() {
        if #available(macOS 14.0, *) {
            NSApplication.shared.activate()
        } else {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }

    static func ensureRegularPolicyAndActivate() {
        let work = {
            if !isBackgroundHelperProcess() && NSApplication.shared.activationPolicy() != .regular {
                NSApplication.shared.setActivationPolicy(.regular)
            }
            activateCurrentApplication()
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    static func bringMainWindowToFront(_ preferredWindow: NSWindow? = nil) {
        let work = {
            if !isBackgroundHelperProcess() && NSApplication.shared.activationPolicy() != .regular {
                NSApplication.shared.setActivationPolicy(.regular)
            }
            let targetWindow = preferredWindow
                ?? (NSApplication.shared.delegate as? FlutterAppDelegate)?.mainFlutterWindow
                ?? NSApplication.shared.mainWindow
                ?? NSApplication.shared.windows.first(where: { $0 is MainFlutterWindow })
                ?? NSApplication.shared.windows.first
            if let window = targetWindow {
                if window.isMiniaturized {
                    window.deminiaturize(nil)
                }
                window.setIsVisible(true)
                window.makeKeyAndOrderFront(nil)
            }
            activateCurrentApplication()
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        dummy_method_to_enforce_bundling()
        // https://github.com/leanflutter/window_manager/issues/214
        return false
    }

    override func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        if launched {
            if !Self.isBackgroundHelperProcess() {
                Self.bringMainWindowToFront(mainFlutterWindow)
            } else {
                handle_applicationShouldOpenUntitledFile()
            }
        }
        return false
    }

    override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !launched {
            return true
        }
        if !Self.isBackgroundHelperProcess() {
            if flag {
                // Respect active remote/file-transfer sub-windows: activate the app
                // without forcibly unhiding a deliberately hidden main window or
                // stealing key focus from an active sub-window.
                Self.ensureRegularPolicyAndActivate()
            } else {
                Self.bringMainWindowToFront(mainFlutterWindow)
            }
        } else {
            handle_applicationShouldOpenUntitledFile()
        }
        // Returning false prevents AppKit from immediately firing a duplicate
        // applicationShouldOpenUntitledFile(_:) when hasVisibleWindows is false.
        return false
    }

    override func applicationDidFinishLaunching(_ aNotification: Notification) {
        launched = true
        if !Self.isBackgroundHelperProcess() {
            NSApplication.shared.setActivationPolicy(.regular)
            Self.activateCurrentApplication()
        }
    }
}
