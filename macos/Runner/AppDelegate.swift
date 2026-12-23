import Cocoa
import Darwin
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  private static var singleInstanceLockFd: Int32 = -1

  private static func tryLock(_ fd: Int32) -> Bool {
    var fl = Darwin.flock(
      l_start: 0,
      l_len: 0,
      l_pid: 0,
      l_type: Int16(F_WRLCK),
      l_whence: Int16(SEEK_SET)
    )
    return Darwin.fcntl(fd, F_SETLK, &fl) == 0
  }

  private func enforceSingleInstanceAtLaunch() {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser
    let lockDir = home
      .appendingPathComponent("Library", isDirectory: true)
      .appendingPathComponent("Application Support", isDirectory: true)
      .appendingPathComponent("com.github.igoogolx.lux", isDirectory: true)
      .appendingPathComponent("1.0", isDirectory: true)
    try? fm.createDirectory(at: lockDir, withIntermediateDirectories: true)
    let lockPath = lockDir.appendingPathComponent("lux_app.lock").path

    let fd = Darwin.open(lockPath, O_CREAT | O_RDWR, 0o644)
    guard fd >= 0 else { return }

    let myPid = ProcessInfo.processInfo.processIdentifier
    if !AppDelegate.tryLock(fd) {
      // Another live Lux instance holds the kernel lock.
      // If we are a background LaunchAgent auto-start, exit immediately before
      // starting Flutter or lux_core so we never run two instances.
      let startupArgs: Set<String> = ["launch_from_startup", "--autostart", "--startup"]
      if CommandLine.arguments.contains(where: { startupArgs.contains($0) }) {
        Darwin.close(fd)
        Darwin.exit(0)
      }

      // Interactive / updater launch: terminate any other running Lux instance(s)
      // so there is never more than 1 Lux process running.
      if let bundleId = Bundle.main.bundleIdentifier {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleId) {
          if app.processIdentifier != myPid {
            app.terminate()
          }
        }
      }
      var buf = [CChar](repeating: 0, count: 64)
      Darwin.lseek(fd, 0, SEEK_SET)
      let n = Darwin.read(fd, &buf, buf.count - 1)
      if n > 0 {
        let pidStr = String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
        if let oldPid = Int32(pidStr), oldPid > 1, oldPid != myPid {
          Darwin.kill(oldPid, SIGTERM)
        }
      }

      var locked = false
      for i in 0..<20 {
        usleep(100_000)
        if AppDelegate.tryLock(fd) {
          locked = true
          break
        }
        if i == 9, let bundleId = Bundle.main.bundleIdentifier {
          for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleId) {
            if app.processIdentifier != myPid {
              app.forceTerminate()
            }
          }
        }
      }
      if !locked {
        Darwin.close(fd)
        Darwin.exit(0)
      }
    }

    Darwin.ftruncate(fd, 0)
    Darwin.lseek(fd, 0, SEEK_SET)
    let pidData = "\(myPid)\n"
    _ = pidData.withCString { ptr in
      Darwin.write(fd, ptr, strlen(ptr))
    }
    AppDelegate.singleInstanceLockFd = fd
  }

  override func applicationWillFinishLaunching(_ notification: Notification) {
    enforceSingleInstanceAtLaunch()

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
