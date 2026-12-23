import Cocoa
import FlutterMacOS
import ServiceManagement
import window_manager

/// Built-in Launch-at-Login helper supporting macOS 11 Big Sur through macOS 26 Tahoe
/// without external SPM dependencies.
///
/// Uses a unified user LaunchAgent at
/// `~/Library/LaunchAgents/com.github.igoogolx.lux.login.plist` with
/// `RunAtLoad: true`, `ProcessType: Interactive`, and `LimitLoadToSessionType: Aqua`
/// so `launchd` starts Lux at the very beginning of `gui/<uid>` bootstrap — before
/// `loginwindow` restores other user apps and before `SMAppService.mainApp` Login Items.
private enum LuxLaunchAtLogin {
  private static let agentLabel = "com.github.igoogolx.lux.login"
  private static let legacyBootLabel = "io.github.lux.boot"

  private static var launchAgentsDir: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library", isDirectory: true)
      .appendingPathComponent("LaunchAgents", isDirectory: true)
  }

  private static var agentURL: URL {
    launchAgentsDir.appendingPathComponent("\(agentLabel).plist", isDirectory: false)
  }

  private static var legacyBootURL: URL {
    launchAgentsDir.appendingPathComponent("\(legacyBootLabel).plist", isDirectory: false)
  }

  private static func cleanupLegacyEntries() {
    try? FileManager.default.removeItem(at: legacyBootURL)
    if #available(macOS 13.0, *) {
      if SMAppService.mainApp.status == .enabled {
        try? SMAppService.mainApp.unregister()
      }
    }
  }

  static var isEnabled: Bool {
    get {
      guard FileManager.default.fileExists(atPath: agentURL.path),
            let data = try? Data(contentsOf: agentURL),
            let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
            (plist["ProcessType"] as? String) == "Interactive",
            let args = plist["ProgramArguments"] as? [String],
            args.contains("launch_from_startup") else {
        return false
      }
      return true
    }
    set {
      let fm = FileManager.default
      let url = agentURL
      cleanupLegacyEntries()
      if newValue {
        let exePath = Bundle.main.executablePath ?? "/Applications/Lux.app/Contents/MacOS/Lux"
        let bundleId = Bundle.main.bundleIdentifier ?? "com.github.igoogolx.lux"
        let plist: [String: Any] = [
          "Label": agentLabel,
          "AssociatedBundleIdentifiers": [bundleId],
          "ProgramArguments": [exePath, "launch_from_startup"],
          "RunAtLoad": true,
          "KeepAlive": false,
          "ProcessType": "Interactive",
          "LimitLoadToSessionType": "Aqua",
        ]
        do {
          try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
          let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
          try data.write(to: url, options: .atomic)
        } catch {
          NSLog("[LuxLaunchAtLogin] LaunchAgent write error: %@", error.localizedDescription)
        }
      } else {
        try? fm.removeItem(at: url)
      }
    }
  }
}

/// Passive behind-window vibrancy backdrop that never intercepts mouse events.
private final class PassThroughVisualEffectView: NSVisualEffectView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }
}

/// Passive macOS 26+ Liquid Glass sidebar backdrop that never intercepts clicks.
@available(macOS 26.0, *)
private final class PassThroughGlassEffectView: NSGlassEffectView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }
}

class MainFlutterWindow: NSWindow {

  private var quickEditChannel: FlutterMethodChannel?
  private var surfaceChannel: FlutterMethodChannel?
  private var quickEditPanel: NSPanel?
  private var windowBackdropView: NSVisualEffectView?
  private var sidebarBackdropView: NSView?
  private var sidebarWidthConstraint: NSLayoutConstraint?
  private var flutterVC: FlutterViewController?
  private var accessibilityObserver: NSObjectProtocol?
  private var windowObservers: [NSObjectProtocol] = []
  private var lastReportedVisibility: Bool?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.flutterVC = flutterViewController
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    self.minSize = NSSize(width: 640, height: 480)

    // Native unified toolbar positions macOS traffic lights at (19, 19),
    // vertically centered with our 52px header bar and nestled cleanly inside
    // the inset Liquid Glass sidebar pill without touching its rounded border.
    if #available(macOS 11.0, *) {
      let toolbar = NSToolbar(identifier: "LuxUnifiedToolbar")
      self.toolbar = toolbar
      self.toolbarStyle = .unified
    }

    // Configure native macOS glass/vibrancy surface with graceful fallback
    // for macOS 12-15 (NSVisualEffectView) and Reduce Transparency (opaque).
    setupWindowSurface(for: flutterViewController)

    // Window surface channel: reports live capability tier to Flutter and
    // syncs NSAppearance / sidebar glass width.
    let surfChannel = FlutterMethodChannel(
      name: "lux_window_surface",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    self.surfaceChannel = surfChannel
    surfChannel.setMethodCallHandler { [weak self] (call, result) in
      guard let self = self else {
        result("opaque")
        return
      }
      switch call.method {
      case "getSurfaceTier":
        result(self.currentSurfaceTier())
      case "isWindowVisible":
        result(self.isEffectivelyVisible())
      case "setAppearance":
        let mode = (call.arguments as? [String: Any])?["mode"] as? String ?? "system"
        DispatchQueue.main.async {
          self.applyWindowAppearance(mode)
        }
        result(nil)
      case "setSidebarWidth":
        let width = (call.arguments as? [String: Any])?["width"] as? Double ?? 180.0
        DispatchQueue.main.async {
          self.updateSidebarBackdropWidth(CGFloat(width))
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self = self else { return }
      self.refreshSurfaceTransparency()
      self.surfaceChannel?.invokeMethod("onSurfaceTierChanged", arguments: self.currentSurfaceTier())
    }

    setupVisibilityObservers()

    // LaunchAtLogin channel (SMAppService on macOS 13+, LaunchAgent on macOS 11–12)
    FlutterMethodChannel(
      name: "launch_at_startup",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    ).setMethodCallHandler { (_ call: FlutterMethodCall, result: @escaping FlutterResult) in
      switch call.method {
      case "launchAtStartupIsEnabled":
        result(LuxLaunchAtLogin.isEnabled)
      case "launchAtStartupSetEnabled":
        if let arguments = call.arguments as? [String: Any],
           let enabled = arguments["setEnabledValue"] as? Bool {
          LuxLaunchAtLogin.isEnabled = enabled
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    // Native quick-edit panel channel
    let channel = FlutterMethodChannel(
      name: "lux_quick_edit",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    self.quickEditChannel = channel
    channel.setMethodCallHandler { [weak self] (call, result) in
      guard let self = self else { return }
      switch call.method {
      case "showNearMenubar":
        guard let args = call.arguments as? [String: Any],
              let proxies = args["proxies"] as? [[String: Any]],
              let selectedId = args["selectedId"] as? String else {
          result(FlutterError(code: "INVALID_ARGS", message: nil, details: nil))
          return
        }
        DispatchQueue.main.async { self.showPanel(proxies: proxies, selectedId: selectedId) }
        result(nil)
      case "hide":
        DispatchQueue.main.async { self.quickEditPanel?.close() }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    RegisterGeneratedPlugins(registry: flutterViewController)
    super.awakeFromNib()
  }

  // MARK: - Native floating panel

  private func showPanel(proxies: [[String: Any]], selectedId: String) {
    // Close existing panel
    quickEditPanel?.close()

    let vc = QuickEditViewController()
    vc.proxies = proxies
    vc.selectedProxyId = selectedId
    vc.onSave = { [weak self] proxyId, username, password, passwordMode, ttlMinutes in
      self?.quickEditPanel?.close()
      self?.quickEditChannel?.invokeMethod("onSave", arguments: [
        "proxyId": proxyId,
        "username": username,
        "password": password,
        "passwordMode": passwordMode,
        "ttlMinutes": ttlMinutes
      ])
    }
    vc.onCancel = { [weak self] in
      self?.quickEditPanel?.close()
    }

    let panelWidth: CGFloat = 300
    let panelHeight: CGFloat = 200

    // Try to find the tray icon button position
    var panelX: CGFloat = 0
    var panelY: CGFloat = 0
    var foundTrayButton = false

    // Walk all status items to find our icon
    for window in NSApp.windows {
      if NSStringFromClass(type(of: window)) == "NSStatusBarWindow" {
        // Get frame in screen coordinates
        let windowFrame = window.frame
        // Position panel below this status bar window
        panelX = windowFrame.midX - panelWidth / 2
        panelY = windowFrame.minY - panelHeight
        foundTrayButton = true
        break
      }
    }

    if !foundTrayButton {
      // Fallback: position near top-right
      let screenFrame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
      panelX = screenFrame.maxX - panelWidth - 8
      panelY = screenFrame.maxY - 24 - panelHeight
    }

    let panel = NSPanel(
      contentRect: NSRect(x: panelX, y: panelY, width: panelWidth, height: panelHeight),
      styleMask: [.nonactivatingPanel, .titled, .closable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    panel.titlebarAppearsTransparent = true
    panel.titleVisibility = .hidden
    panel.isMovableByWindowBackground = true
    panel.level = .statusBar
    panel.backgroundColor = NSColor.windowBackgroundColor
    panel.isReleasedWhenClosed = false
    panel.contentViewController = vc

    // Close when focus lost (click outside)
    NotificationCenter.default.addObserver(
      forName: NSWindow.didResignKeyNotification,
      object: panel,
      queue: .main
    ) { [weak panel] _ in
      panel?.close()
    }

    // Animate in: slide down from menubar
    panel.setFrame(NSRect(x: panelX, y: panelY + 12, width: panelWidth, height: panelHeight), display: false)
    panel.alphaValue = 0
    panel.makeKeyAndOrderFront(nil)
    NSAnimationContext.runAnimationGroup { ctx in
      ctx.duration = 0.2
      ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
      panel.animator().setFrame(NSRect(x: panelX, y: panelY, width: panelWidth, height: panelHeight), display: true)
      panel.animator().alphaValue = 1.0
    }
    self.quickEditPanel = panel
  }

  override public func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
    super.order(place, relativeTo: otherWin)
    hiddenWindowAtLaunch()
  }

  deinit {
    if let obs = accessibilityObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(obs)
    }
    let nc = NotificationCenter.default
    for obs in windowObservers {
      nc.removeObserver(obs)
    }
    windowObservers.removeAll()
  }

  private func isEffectivelyVisible() -> Bool {
    if NSApp.isHidden || self.isMiniaturized || !self.isVisible {
      return false
    }
    return self.occlusionState.contains(.visible)
  }

  private func reportVisibilityIfChanged() {
    let visible = isEffectivelyVisible()
    guard lastReportedVisibility != visible else { return }
    lastReportedVisibility = visible
    surfaceChannel?.invokeMethod("onWindowVisibilityChanged", arguments: visible)
  }

  private func setupVisibilityObservers() {
    let nc = NotificationCenter.default
    let windowNotifications: [Notification.Name] = [
      NSWindow.didChangeOcclusionStateNotification,
      NSWindow.didMiniaturizeNotification,
      NSWindow.didDeminiaturizeNotification,
      NSWindow.didBecomeKeyNotification,
    ]
    for name in windowNotifications {
      let token = nc.addObserver(forName: name, object: self, queue: .main) { [weak self] _ in
        self?.reportVisibilityIfChanged()
      }
      windowObservers.append(token)
    }
    let appNotifications: [Notification.Name] = [
      NSApplication.didHideNotification,
      NSApplication.didUnhideNotification,
    ]
    for name in appNotifications {
      let token = nc.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
        self?.reportVisibilityIfChanged()
      }
      windowObservers.append(token)
    }
  }

  // MARK: - Native macOS Liquid Glass / Vibrancy surface

  /// Older Intel Macs (e.g. 2013–2015 MacBook Air/Pro with Intel HD/Iris GPUs)
  /// and macOS 11–12 run much cooler and smoother without multi-layer
  /// behind-window NSVisualEffectView blur compositing underneath Flutter.
  private var isLegacyGraphicsMac: Bool {
    #if arch(x86_64)
    return true
    #else
    return ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 13
    #endif
  }

  private func currentSurfaceTier() -> String {
    if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency || isLegacyGraphicsMac {
      return "opaque"
    }
    if #available(macOS 26.0, *) {
      return "liquid_glass"
    }
    return "vibrancy"
  }

  private func applyWindowAppearance(_ mode: String) {
    switch mode {
    case "dark":
      self.appearance = NSAppearance(named: .darkAqua)
    case "light":
      self.appearance = NSAppearance(named: .aqua)
    default:
      self.appearance = nil
    }
  }

  private func setupWindowSurface(for controller: FlutterViewController) {
    // CRITICAL: Keep `self.contentViewController = controller` intact!
    // Replacing `self.contentView` detaches `contentViewController` (nil), which
    // breaks FlutterViewController's AppKit lifecycle (`viewWillAppear` /
    // `configureTrackingArea`) and stops pointer/click events from reaching
    // Flutter. Instead, insert passive pass-through backdrop views directly
    // inside `controller.view` positioned strictly BELOW `FlutterView`.
    let wrapper = controller.view
    let flutterMetalView = wrapper.subviews.first

    let baseBackdrop = PassThroughVisualEffectView(frame: wrapper.bounds)
    baseBackdrop.autoresizingMask = [.width, .height]
    baseBackdrop.material = .underWindowBackground
    baseBackdrop.blendingMode = .behindWindow
    baseBackdrop.state = .followsWindowActiveState
    wrapper.addSubview(baseBackdrop, positioned: .below, relativeTo: flutterMetalView)
    self.windowBackdropView = baseBackdrop

    let sidebarView: NSView
    if #available(macOS 26.0, *) {
      let glass = PassThroughGlassEffectView(frame: .zero)
      glass.style = .regular
      glass.cornerRadius = 16
      glass.translatesAutoresizingMaskIntoConstraints = false
      wrapper.addSubview(glass, positioned: .below, relativeTo: flutterMetalView)
      let widthConstraint = glass.widthAnchor.constraint(equalToConstant: 164)
      self.sidebarWidthConstraint = widthConstraint
      NSLayoutConstraint.activate([
        glass.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 8),
        glass.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 8),
        glass.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -8),
        widthConstraint,
      ])
      sidebarView = glass
    } else {
      let vibrancy = PassThroughVisualEffectView(frame: .zero)
      vibrancy.material = .sidebar
      vibrancy.blendingMode = .behindWindow
      vibrancy.state = .followsWindowActiveState
      vibrancy.translatesAutoresizingMaskIntoConstraints = false
      wrapper.addSubview(vibrancy, positioned: .below, relativeTo: flutterMetalView)
      let widthConstraint = vibrancy.widthAnchor.constraint(equalToConstant: 176)
      self.sidebarWidthConstraint = widthConstraint
      NSLayoutConstraint.activate([
        vibrancy.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
        vibrancy.topAnchor.constraint(equalTo: wrapper.topAnchor),
        vibrancy.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
        widthConstraint,
      ])
      sidebarView = vibrancy
    }
    self.sidebarBackdropView = sidebarView

    refreshSurfaceTransparency()
  }

  private func updateSidebarBackdropWidth(_ totalSidebarWidth: CGFloat) {
    if #available(macOS 26.0, *) {
      // Liquid Glass pill is inset 8px on left and right.
      sidebarWidthConstraint?.constant = max(120, totalSidebarWidth - 16)
    } else {
      sidebarWidthConstraint?.constant = max(120, totalSidebarWidth)
    }
  }

  private func refreshSurfaceTransparency() {
    let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency || isLegacyGraphicsMac
    if reduced {
      self.isOpaque = true
      self.backgroundColor = .windowBackgroundColor
      self.flutterVC?.backgroundColor = .windowBackgroundColor
      self.windowBackdropView?.isHidden = true
      self.sidebarBackdropView?.isHidden = true
    } else {
      self.isOpaque = false
      self.backgroundColor = .clear
      self.flutterVC?.backgroundColor = .clear
      self.windowBackdropView?.isHidden = false
      self.sidebarBackdropView?.isHidden = false
    }
  }
}
