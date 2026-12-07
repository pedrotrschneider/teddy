import Foundation

/// Keep a system-sleep latch through maintenance wakes with sleeping displays.
/// Turning off a display by itself does not stop an awake Mac's transfers.
struct TeddyWakePolicy {
  private(set) var networkAllowed: Bool
  init(displayAwake: Bool) { networkAllowed = displayAwake }
  mutating func willSleep() { networkAllowed = false }
  mutating func didWake(displayAwake: Bool) {
    if displayAwake { networkAllowed = true }
  }
  mutating func screensDidWake() { networkAllowed = true }
}

#if canImport(FlutterMacOS)
import Cocoa
import FlutterMacOS

final class TeddySystemActivity: NSObject, FlutterPlugin {
  private let channel: FlutterMethodChannel
  private var policy = TeddyWakePolicy(displayAwake: CGDisplayIsAsleep(CGMainDisplayID()) == 0)
  private var sequence = 0
  private var observers: [NSObjectProtocol] = []

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
    let center = NSWorkspace.shared.notificationCenter
    for (name, reason) in [
      (NSWorkspace.willSleepNotification, "system_sleep"),
      (NSWorkspace.didWakeNotification, "system_wake"),
      (NSWorkspace.screensDidSleepNotification, "display_sleep"),
      (NSWorkspace.screensDidWakeNotification, "display_wake"),
    ] {
      observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        guard let self = self else { return }
        switch reason {
        case "system_sleep": self.policy.willSleep()
        case "system_wake": self.policy.didWake(displayAwake: CGDisplayIsAsleep(CGMainDisplayID()) == 0)
        case "display_wake": self.policy.screensDidWake()
        default: break
        }
        self.sequence += 1
        self.channel.invokeMethod("systemActivityChanged", arguments: self.snapshot(reason))
      })
    }
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "com.entertainmentdistrict.teddy/system_activity", binaryMessenger: registrar.messenger)
    registrar.addMethodCallDelegate(TeddySystemActivity(channel: channel), channel: channel)
  }

  private func snapshot(_ reason: String) -> [String: Any] {
    ["allowed": policy.networkAllowed, "sequence": sequence, "reason": reason]
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    if call.method == "getSystemActivity" { result(snapshot("snapshot")) }
    else { result(FlutterMethodNotImplemented) }
  }

  deinit {
    for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
  }
}
#endif
