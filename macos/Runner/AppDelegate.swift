import Cocoa
import Darwin
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {

  override func applicationWillFinishLaunching(_ notification: Notification) {
    // macOS GUI apps launched via LaunchServices inherit a soft RLIMIT_NOFILE
    // of just 256, which can be exhausted under active sockets/updates and
    // trigger `ProcessException: Too many open files` when spawning helpers
    // (xattr, hdiutil, ditto). Raise the soft limit to 10240 (capped by hard limit).
    var rl = rlimit()
    if getrlimit(RLIMIT_NOFILE, &rl) == 0 {
      let target: rlim_t = 10240
      let desired = rl.rlim_max > 0 ? min(target, rl.rlim_max) : target
      if rl.rlim_cur < desired {
        rl.rlim_cur = desired
        setrlimit(RLIMIT_NOFILE, &rl)
      }
    }
    super.applicationWillFinishLaunching(notification)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }


    override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
      return true
    }

        override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
            if !flag {
                for window in NSApp.windows {
                    if !window.isVisible {
                        window.setIsVisible(true)
                    }
                    window.makeKeyAndOrderFront(self)
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
            return true
        }

}
