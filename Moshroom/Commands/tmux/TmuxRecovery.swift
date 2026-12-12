// Copyright (C) 2026 Moshroom. Licensed under GPLv3; see COPYING.

import Foundation

/// One per tmux child, owned by its run loop. All timestamps use system uptime.
/// An SSH handshake alone doesn't mean the user has a usable terminal.
struct TmuxRecovery {
  enum Wake { case probe, retry, none }
  enum Heartbeat { case none, send, timedOut }
  private enum Phase {
    case joining(deadline: TimeInterval?)
    case live
    case waiting(until: TimeInterval)
    case refused
  }

  private var phase = Phase.joining(deadline: nil)
  private var failures = 0
  private var nextProbe: TimeInterval = 0
  private var lastTick: TimeInterval = 0
  private var timeout: TimeInterval = 10
  private var outstanding: (started: TimeInterval, bytes: Int)?
  private static let delays: [TimeInterval] = [0.5, 1, 2, 4, 8, 15, 30, 60]
  static let joinTimeout: TimeInterval = 20

  mutating func begin(interactive: Bool, now: TimeInterval) {
    // A user answering an authentication prompt owns the clock until tmux attaches.
    phase = .joining(deadline: interactive ? nil : now + Self.joinTimeout)
  }

  mutating func attached(now: TimeInterval) {
    phase = .joining(deadline: now + Self.joinTimeout)
  }

  mutating func painted(now: TimeInterval) {
    answered(now: now)
    failures = 0
    phase = .live
  }

  mutating func answered(now: TimeInterval) {
    outstanding = nil
    nextProbe = now + 15
    timeout = 10
  }

  /// A pending screen read already checks the channel. Data arriving ahead of
  /// its reply, or a suspended run loop, must not look like a network outage.
  mutating func heartbeat(now: TimeInterval, bytes: Int, readingScreen: Bool) -> Heartbeat {
    guard case .live = phase else { return .none }
    defer { lastTick = now }
    if let pending = outstanding {
      if bytes != pending.bytes || now - lastTick > 3 {
        outstanding = (now, bytes)
      } else if now - pending.started >= timeout {
        return .timedOut
      }
      return .none
    }
    guard now >= nextProbe else { return .none }
    outstanding = (now, bytes)
    return readingScreen ? .none : .send
  }

  mutating func lost(now: TimeInterval) {
    phase = .waiting(until: now + Self.delays[failures])
    failures = min(failures + 1, Self.delays.count - 1)
  }

  mutating func refused() {
    phase = .refused
  }

  func joinTimedOut(now: TimeInterval) -> Bool {
    guard case .joining(let deadline?) = phase else { return false }
    return now >= deadline
  }

  func waiting(now: TimeInterval) -> Bool {
    guard case .waiting(let until) = phase else { return false }
    return now < until
  }

  /// A focus or network event can shorten a delay, never start a parallel dial,
  /// interrupt authentication, or tear down a working connection.
  mutating func wake(now: TimeInterval) -> Wake {
    switch phase {
    case .live:
      nextProbe = now
      timeout = 5
      return .probe
    case .waiting(let until) where until > now:
      phase = .waiting(until: now)
      return .retry
    default: return .none
    }
  }
}
