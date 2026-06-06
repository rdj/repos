#!/usr/bin/env swift
// This can be run as a script, but using a version compiled with
// swiftc yields significantly better performance.

import AppKit

private let applicationsOfInterest = Set([
  "1Password",
  "Calendar",
  "ChatGPT",
  "Chromium",
  "Codex",
  "Discord",
  "Firefox",
  "Google Chrome",
  "Google Chrome Canary",
  "kitty",
  "Mail",
  "Mailplane",
  "Messages",
  "Safari",
  "Slack",
  "Things",
  "Weather",
  "Xcode",
])

private let menuBarHeight: CGFloat = 33
private let dockHeight: CGFloat = 75

private struct Display {
  let width: CGFloat
  let height: CGFloat

  var maximumWindowHeight: CGFloat {
    height - menuBarHeight - dockHeight
  }

  func centered(width windowWidth: CGFloat, height windowHeight: CGFloat) -> CGRect {
    CGRect(
      x: (width - windowWidth) / 2,
      y: menuBarHeight + (maximumWindowHeight - windowHeight) / 2,
      width: windowWidth,
      height: windowHeight
    )
  }
}

private struct ScreenConfiguration {
  let defaultFrame: CGRect
  let framesByApplication: [String: CGRect]

  func frame(for applicationName: String) -> CGRect {
    framesByApplication[applicationName] ?? defaultFrame
  }
}

private let configurationByScreenWidth: [CGFloat: ScreenConfiguration] = [
  2560: {
    let display = Display(width: 2560, height: 1440)

    return ScreenConfiguration(
      defaultFrame: display.centered(width: 1600, height: 1200),
      framesByApplication: [
        "Things": display.centered(width: 768, height: 512),
        "Messages": display.centered(width: 1024, height: 768),
        "Slack": CGRect(
          x: 0,
          y: menuBarHeight,
          width: 834,
          height: display.maximumWindowHeight
        ),
        "kitty": CGRect(
          x: 694,
          y: menuBarHeight,
          width: 1202,
          height: 1341
        ),
        "Weather": CGRect(x: 1841, y: 100, width: 1048, height: 800),
      ]
    )
  }(),
  1512: {
    let display = Display(width: 1512, height: 982)

    return ScreenConfiguration(
      defaultFrame: display.centered(
        width: display.width,
        height: display.maximumWindowHeight
      ),
      framesByApplication: [
        "Things": display.centered(width: 768, height: 512),
        "Slack": CGRect(
          x: 0,
          y: menuBarHeight,
          width: 834,
          height: display.maximumWindowHeight
        ),
        "Messages": display.centered(width: 768, height: 512),
        "kitty": display.centered(
          width: 900,
          height: display.maximumWindowHeight
        ),
      ]
    )
  }(),
]

private enum ReposError: LocalizedError {
  case accessibilityPermissionRequired
  case noMainScreen
  case unsupportedScreenWidth(CGFloat)

  var errorDescription: String? {
    switch self {
    case .accessibilityPermissionRequired:
      return """
        Accessibility permission is required. Enable this utility in \
        System Settings > Privacy & Security > Accessibility.
        """
    case .noMainScreen:
      return "No main screen is available."
    case .unsupportedScreenWidth(let width):
      return "No configuration exists for screen width \(Int(width))."
    }
  }
}

private struct AccessibilityWindow {
  let element: AXUIElement

  var canMoveAndResize: Bool {
    isSettable(kAXPositionAttribute) && isSettable(kAXSizeAttribute)
  }

  var frame: CGRect? {
    guard
      let position = pointValue(for: kAXPositionAttribute),
      let size = sizeValue(for: kAXSizeAttribute)
    else {
      return nil
    }

    return CGRect(origin: position, size: size)
  }

  var title: String? {
    var value: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(
        element,
        kAXTitleAttribute as CFString,
        &value
      ) == .success
    else {
      return nil
    }

    return value as? String
  }

  @discardableResult
  func setFrame(_ frame: CGRect) -> Bool {
    var position = frame.origin
    var size = frame.size

    guard
      let positionValue = AXValueCreate(.cgPoint, &position),
      let sizeValue = AXValueCreate(.cgSize, &size)
    else {
      return false
    }

    let positionResult = AXUIElementSetAttributeValue(
      element,
      kAXPositionAttribute as CFString,
      positionValue
    )
    let sizeResult = AXUIElementSetAttributeValue(
      element,
      kAXSizeAttribute as CFString,
      sizeValue
    )

    return positionResult == .success && sizeResult == .success
  }

  private func isSettable(_ attribute: String) -> Bool {
    var isSettable = DarwinBoolean(false)
    let result = AXUIElementIsAttributeSettable(
      element,
      attribute as CFString,
      &isSettable
    )
    return result == .success && isSettable.boolValue
  }

  private func axValue(for attribute: String) -> AXValue? {
    var copiedValue: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(
        element,
        attribute as CFString,
        &copiedValue
      ) == .success,
      let copiedValue,
      CFGetTypeID(copiedValue) == AXValueGetTypeID()
    else {
      return nil
    }

    return (copiedValue as! AXValue)
  }

  private func pointValue(for attribute: String) -> CGPoint? {
    guard let value = axValue(for: attribute) else {
      return nil
    }

    var point = CGPoint.zero
    return AXValueGetValue(value, .cgPoint, &point) ? point : nil
  }

  private func sizeValue(for attribute: String) -> CGSize? {
    guard let value = axValue(for: attribute) else {
      return nil
    }

    var size = CGSize.zero
    return AXValueGetValue(value, .cgSize, &size) ? size : nil
  }
}

private struct AccessibilityApplication {
  private static let maximumWindowCount = 20

  let processIdentifier: pid_t

  var windows: [AccessibilityWindow] {
    let application = AXUIElementCreateApplication(processIdentifier)
    var values: CFArray?
    let result = AXUIElementCopyAttributeValues(
      application,
      kAXWindowsAttribute as CFString,
      0,
      Self.maximumWindowCount,
      &values
    )

    guard result == .success, let elements = values as? [AXUIElement] else {
      return []
    }

    return
      elements
      .map(AccessibilityWindow.init)
      .filter(\.canMoveAndResize)
  }
}

private struct Repos {
  private let screenSize: CGSize

  init() throws {
    guard let screenSize = NSScreen.main?.frame.size else {
      throw ReposError.noMainScreen
    }
    self.screenSize = screenSize
  }

  func run(arguments: [String]) throws {
    guard AXIsProcessTrusted() else {
      throw ReposError.accessibilityPermissionRequired
    }

    if arguments.contains("-q") {
      query()
    } else {
      try positionWindows()
      runEmacsClient()
    }
  }

  private var runningApplications: [(name: String, application: NSRunningApplication)] {
    NSWorkspace.shared.runningApplications.compactMap { application in
      guard
        let name = application.localizedName,
        applicationsOfInterest.contains(name)
      else {
        return nil
      }
      return (name, application)
    }
  }

  private func query() {
    var currentFrames: [(name: String, frame: CGRect)] = []

    for (name, application) in runningApplications {
      let accessibilityApplication = AccessibilityApplication(
        processIdentifier: application.processIdentifier
      )
      if let frame = accessibilityApplication.windows.first?.frame {
        currentFrames.append((name, frame))
      }
    }

    let frameDescriptions =
      currentFrames
      .sorted { $0.name < $1.name }
      .map { "\"\($0.name)\": \($0.frame)" }
      .joined(separator: ", ")

    print("[\(screenSize.width): [\(frameDescriptions)]]")
  }

  private func positionWindows() throws {
    guard let configuration = configurationByScreenWidth[screenSize.width] else {
      throw ReposError.unsupportedScreenWidth(screenSize.width)
    }

    for (name, application) in runningApplications {
      let frame = configuration.frame(for: name)
      let accessibilityApplication = AccessibilityApplication(
        processIdentifier: application.processIdentifier
      )

      for window in accessibilityApplication.windows where !window.setFrame(frame) {
        let description = window.title.map { " \"\($0)\"" } ?? ""
        fputs("Could not position \(name)\(description).\n", stderr)
      }
    }
  }

  private func runEmacsClient() {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["emacsclient", "-e", "(rdj-smartsize-frame)"]

    do {
      try process.run()
    } catch {
      fputs("Could not run emacsclient: \(error.localizedDescription)\n", stderr)
    }
  }
}

do {
  try Repos().run(arguments: Array(CommandLine.arguments.dropFirst()))
} catch {
  fputs("repos: \(error.localizedDescription)\n", stderr)
  exit(EXIT_FAILURE)
}
