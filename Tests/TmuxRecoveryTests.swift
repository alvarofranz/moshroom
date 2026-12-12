// Copyright (C) 2026 Moshroom. Licensed under GPLv3; see COPYING.
import Foundation

@main
struct TmuxRecoveryTests {
  static func main() {
    var tab = TmuxRecovery()
    var other = TmuxRecovery()
    other.painted(now: 0)

    tab.begin(interactive: false, now: 0)
    precondition(tab.wake(now: 1) == .none)
    precondition(!tab.joinTimedOut(now: 19))
    precondition(tab.joinTimedOut(now: 20))

    // A long outage must remain recoverable without a key press.
    for (n, delay) in [0.5, 1, 2, 4, 8, 15, 30, 60, 60, 60].enumerated() {
      let now = Double(n * 100)
      tab.lost(now: now)
      precondition(tab.waiting(now: now + delay - 0.01))
      precondition(!tab.waiting(now: now + delay))
      tab.begin(interactive: false, now: now + delay)
    }
    tab.lost(now: 1000)
    precondition(tab.wake(now: 1002) == .retry)
    precondition(!tab.waiting(now: 1002))
    precondition(tab.wake(now: 1002) == .none)
    precondition(other.wake(now: 1002) == .probe)

    // Successful SSH, followed by a stalled screen refill.
    tab.begin(interactive: false, now: 1010)
    tab.attached(now: 1028)
    precondition(!tab.joinTimedOut(now: 1031))
    precondition(tab.joinTimedOut(now: 1048))
    tab.painted(now: 1041)
    precondition(!tab.joinTimedOut(now: 1100))
    precondition(tab.wake(now: 1100) == .probe)
    tab.lost(now: 1101)
    precondition(!tab.waiting(now: 1101.5))

    tab.refused()
    precondition(tab.wake(now: 1200) == .none)
    precondition(tab.wake(now: 1800) == .none)
    tab.begin(interactive: true, now: 2000)
    precondition(!tab.joinTimedOut(now: 2300))
    tab.attached(now: 2301)
    precondition(tab.joinTimedOut(now: 2321))
    // A reselected tab should send one read-only probe. Repeated taps
    // must not postpone detection of a server which has stopped responding.
    tab.painted(now: 2400)
    precondition(tab.heartbeat(now: 2401, bytes: 42, readingScreen: false) == .none)
    precondition(tab.wake(now: 2402) == .probe)
    precondition(tab.heartbeat(now: 2402, bytes: 42, readingScreen: false) == .send)
    for i in 1...4 {
      let now = 2402 + Double(i)
      precondition(tab.wake(now: now) == .probe)
      precondition(tab.heartbeat(now: now, bytes: 42, readingScreen: false) == .none)
    }
    precondition(tab.heartbeat(now: 2407, bytes: 42, readingScreen: false) == .timedOut)
    tab.begin(interactive: false, now: 2408)
    precondition(tab.heartbeat(now: 2409, bytes: 0, readingScreen: false) == .none)
    tab.painted(now: 2410)
    precondition(tab.heartbeat(now: 2425, bytes: 80, readingScreen: true) == .none)
    precondition(tab.heartbeat(now: 2426, bytes: 82, readingScreen: false) == .none)
    tab.answered(now: 2427)
    precondition(tab.heartbeat(now: 2441, bytes: 90, readingScreen: false) == .none)
    precondition(tab.heartbeat(now: 2442, bytes: 90, readingScreen: false) == .send)
    precondition(tab.heartbeat(now: 2460, bytes: 90, readingScreen: false) == .none)
    for i in 1...9 {
      precondition(tab.heartbeat(now: 2460 + Double(i), bytes: 90, readingScreen: false) == .none)
    }
    precondition(tab.heartbeat(now: 2470, bytes: 90, readingScreen: false) == .timedOut)
    print("tmux recovery passed (outage, focus, path, attach, refusal, isolation, heartbeat, suspension)")
  }
}
