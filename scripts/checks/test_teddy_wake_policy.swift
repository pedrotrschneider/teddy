import Foundation

@main struct WakePolicyChecks {
  static func main() {
    var policy = TeddyWakePolicy(displayAwake: true)
    precondition(policy.networkAllowed)
    // A display going dark without system sleep must preserve background work.
    policy.didWake(displayAwake: false)
    precondition(policy.networkAllowed)
    policy.willSleep()
    for _ in 0..<3 {
      policy.didWake(displayAwake: false)
      precondition(!policy.networkAllowed)
    }
    policy.screensDidWake()
    precondition(policy.networkAllowed)
    policy.willSleep()
    policy.didWake(displayAwake: true)
    precondition(policy.networkAllowed)
    var launchedDuringSleep = TeddyWakePolicy(displayAwake: false)
    precondition(!launchedDuringSleep.networkAllowed)
    launchedDuringSleep.screensDidWake()
    precondition(launchedDuringSleep.networkAllowed)
    print("Teddy wake policy checks passed")
  }
}
