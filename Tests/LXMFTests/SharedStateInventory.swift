//===----------------------------------------------------------------------===//
// Copyright (c) 2026 LXMFSwift contributors.
//
// Licensed under the Reticulum License. See LICENSE in the repository root for
// the full license text, and NOTICE for attribution of the upstream project
// this file is derived from.
//
// SPDX-License-Identifier: LicenseRef-Reticulum
//===----------------------------------------------------------------------===//

import XCTest

@testable import LXMF

/// The list of lock-guarded shared state.
///
/// `SharedStateEncapsulationGuardTests` enforces its rule over exactly this set, and checks the
/// list itself. A name listed here that isn't lock-protected would demand encapsulation for no
/// reason, and a missing name is a property the guard never looks at. The check derives lock state
/// from the source with brace-depth tracking (see `isUnderLock`).
///
/// ## The criterion: accessed under the lock
///
/// "Mutated under the lock" is too narrow. `LXMRouter.staticPeers` and `LXMPeer.syncStrategy` are
/// read under their owner's lock on every use and written only by consumers, so a consumer write
/// would race an owner read.
enum SharedStateInventory {

  /// One inventoried property, and what it holds.
  ///
  /// It carries no line numbers, because every edit shifts them. The check searches the source for
  /// an access under the owner's lock. `note` is for the reader and is never asserted.
  struct Entry {
    let name: String
    let note: String

    init(_ name: String, _ note: String) {
      self.name = name
      self.note = note
    }
  }

  /// Properties of `LXMRouter` that the router accesses under `LXMRouter.lock`.
  static let router: [Entry] = [
    Entry("propagationEntries", "the message store, keyed by transient ID"),
    Entry("peers", "the peer table, keyed by destination hash"),
    Entry("staticPeers", "operator configuration; read under the lock, written by consumers"),
    Entry("throttledPeers", "remotes whose offers are refused until a deadline"),
    Entry("activePropagationLinks", "inbound propagation links"),
    Entry("validatedPeerLinks", "link IDs authenticated as peers"),
    Entry("peerDistributionQueue", "transient IDs awaiting fan-out, with their origin peer"),
    Entry("clientPropagationMessagesReceived", "counter; incremented on the inbound path"),
    Entry("clientPropagationMessagesServed", "counter; incremented when serving a get-request"),
    Entry("unpeeredPropagationIncoming", "counter; unpeered inbound messages"),
    Entry("unpeeredPropagationRxBytes", "counter; unpeered inbound bytes"),
    Entry("maxPeers", "peer-table bound; configuration, but read under the lock at both use sites"),
    Entry(
      "pendingOutbound",
      "the outbound delivery queue; mutated under the lock on the send, process and cancel paths"
    ),
    Entry(
      "outboundPropagationNode",
      "set by the app's UI, read by the delivery and sync paths on transport threads"),
    Entry(
      "propagationTransferState",
      "the client sync state; written by link callbacks, the path-wait job and cancel, read by the app's UI"
    ),
    Entry("propagationTransferProgress", "as above"),
    Entry("propagationTransferSize", "as above"),
    Entry("propagationTransferMaxMessages", "as above"),
    Entry(
      "wantsDownloadOnPathAvailableFrom",
      "download intent; the path-wait job reads it while cancel clears it"),
    Entry("wantsDownloadOnPathAvailableTo", "as above; an `Identity` reference"),
    Entry("wantsDownloadOnPathAvailableTimeout", "as above"),
  ]

  /// Properties of `LXMPeer` that the peer accesses under `LXMPeer.peerLock`.
  static let peer: [Entry] = [
    Entry("state", "the sync state machine's current state"),
    Entry("syncStrategy", "configuration; read under the lock"),
    Entry("alive", "whether the peer has been heard from"),
    Entry("lastHeard", "when it was last heard from"),
    Entry("nextSyncAttempt", "the backoff deadline"),
    Entry("lastSyncAttempt", "written under the lock before every guard in sync()"),
    Entry("syncBackoff", "the current backoff interval"),
    Entry("propagationTransferLimit", "announced term; read under the lock in sync()"),
    Entry("propagationSyncLimit", "announced term; read under the lock in sync()"),
    Entry("propagationStampCost", "announced term; gates sync()"),
    Entry("propagationStampCostFlexibility", "announced term; gates sync()"),
    Entry("peeringCost", "announced term; gates peering-key generation"),
    Entry("offered", "count of messages offered"),
    Entry("outgoing", "count of messages sent"),
    Entry("txBytes", "bytes sent"),
    Entry("incoming", "count of messages received"),
    Entry("rxBytes", "bytes received"),
    Entry("metadata", "announced metadata"),
    Entry("peeringTimebase", "announced timebase"),
  ]
}

// MARK: - Source access and lock-state derivation

extension SharedStateInventory {

  /// `Sources/LXMF/<name>.swift`, resolved from this test file rather than from the working
  /// directory, so the check does not depend on how the suite was launched.
  static func sourceLines(_ fileName: String) throws -> [String] {
    let packageRoot = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()  // LXMFTests
      .deletingLastPathComponent()  // Tests
      .deletingLastPathComponent()  // package root
    let url =
      packageRoot
      .appendingPathComponent("Sources/LXMF")
      .appendingPathComponent(fileName)
    return try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
  }

  /// Whether the access at `line`/`column` sits in a region that holds `lockName`.
  ///
  /// Scans from the start of the enclosing member, tracking brace depth and a stack of the
  /// depths at which the lock was acquired. The depth is what makes this correct where line
  /// counting is not:
  ///
  /// ```swift
  /// lock.lock()                                   // acquired at depth d
  /// if let existing = entries[id] {
  ///     lock.unlock()                             // released at depth d+1—one branch only
  ///     return existing
  /// }
  /// entries[id] = entry                           // still holds the lock
  /// ```
  ///
  /// A naive counter reads that `unlock()` as balancing the `lock()` and calls the last line
  /// unguarded. It is guarded: the release belongs to a branch that returns.
  static func isUnderLock(_ lines: [String], line: Int, column: Int, lockName: String) -> Bool {
    let idx = line - 1
    guard idx >= 0, idx < lines.count else { return false }

    var start = idx
    while start > 0 {
      if lines[start].range(
        of:
          #"^  (@discardableResult\s+)?(public |internal |private |fileprivate )?(static )?(func |init\(|deinit)"#,
        options: .regularExpression) != nil
      {
        break
      }
      start -= 1
    }

    var depth = 0
    var acquiredAt: [Int] = []
    var deferredRelease = false

    for i in start...idx {
      var text = i == idx ? String(lines[i].prefix(column)) : stripComment(lines[i])

      // `defer { lock.unlock() }` holds for the remainder of the member.
      if text.contains("defer { \(lockName).unlock() }") {
        deferredRelease = true
        depth += text.filter { $0 == "{" }.count - text.filter { $0 == "}" }.count
        continue
      }

      var cursor = text.startIndex
      while cursor < text.endIndex {
        let rest = text[cursor...]
        let candidates: [(Range<String.Index>, String)] = [
          rest.range(of: "{").map { ($0, "{") },
          rest.range(of: "}").map { ($0, "}") },
          rest.range(of: "\(lockName).lock()").map { ($0, "lock") },
          rest.range(of: "\(lockName).unlock()").map { ($0, "unlock") },
        ].compactMap { $0 }

        guard let next = candidates.min(by: { $0.0.lowerBound < $1.0.lowerBound }) else { break }
        switch next.1 {
        case "{": depth += 1
        case "}": depth -= 1
        case "lock": acquiredAt.append(depth)
        default:
          // Only a release at the same depth as the acquisition ends it; a deeper one
          // belongs to a branch and leaves the fall-through path holding the lock.
          if let top = acquiredAt.last, depth <= top { acquiredAt.removeLast() }
        }
        cursor = next.0.upperBound
      }
    }
    return deferredRelease || !acquiredAt.isEmpty
  }

  /// A line with any `//` comment removed.
  ///
  /// Comments have to go before either the name match or the brace counting: `LXMPeer.swift:501`
  /// is a doc comment mentioning `metadata` inside a `peerLock` region, and taking it as an
  /// access made the property look guarded when nothing guards it. Braces inside comments would
  /// skew the depth for the same reason.
  static func stripComment(_ line: String) -> String {
    guard let r = line.range(of: "//") else { return line }
    return String(line[line.startIndex..<r.lowerBound])
  }

  /// A regular expression alternation matching both spellings of `name`: the accessor and the backing store.
  ///
  /// Encapsulating a property leaves `name` as a lock-taking computed accessor and moves the
  /// storage to `unsafeName`, whose prefix records that reaching it does not take the lock. A
  /// check that looked only for the accessor spelling would report the state as unguarded the
  /// moment it became guarded.
  static func spellings(_ name: String) -> String {
    "(?:\(name)|\(store(name)))"
  }

  /// The backing store's spelling of `name`: `unsafeName`.
  static func store(_ name: String) -> String {
    "unsafe\(name.prefix(1).uppercased())\(name.dropFirst())"
  }

  /// The first access to `name`—or to its backing store—in `lines` at `line`, as a column,
  /// or `nil` if neither is there.
  static func accessColumn(_ lines: [String], line: Int, property name: String) -> Int? {
    guard line - 1 >= 0, line - 1 < lines.count else { return nil }
    let l = stripComment(lines[line - 1])
    guard let r = l.range(of: #"(?<![\w])\#(spellings(name))\b"#, options: .regularExpression)
    else { return nil }
    return l.distance(from: l.startIndex, to: r.lowerBound)
  }

  /// The 1-based lines declaring `name` and, if it exists, its backing store.
  static func declarationLines(_ lines: [String], property name: String) -> [Int] {
    lines.indices.filter {
      stripComment(lines[$0]).range(
        of:
          #"^\s*(@Locked )?(public |internal |private |fileprivate )?(private\(set\) |internal\(set\) )?var \#(spellings(name))\b"#,
        options: .regularExpression) != nil
    }.map { $0 + 1 }
  }

  /// The 1-based line declaring `name` (public spelling preferred), or `nil`.
  static func declarationLine(_ lines: [String], property name: String) -> Int? {
    declarationLines(lines, property: name).first
  }

  /// Every 1-based line where `name` is touched under `lockName`, ignoring its own declaration.
  ///
  /// The whole-file search is the point: the invariant is that the owner treats this as
  /// lock-protected state *somewhere*, not that it does so at one blessed coordinate.
  static func lockedAccessLines(_ lines: [String], property name: String, lockName: String) -> [Int]
  {
    let decls = Set(declarationLines(lines, property: name))
    var hits: [Int] = []
    for i in lines.indices where !decls.contains(i + 1) {
      guard let col = accessColumn(lines, line: i + 1, property: name) else { continue }
      if isUnderLock(lines, line: i + 1, column: col, lockName: lockName) { hits.append(i + 1) }
    }
    return hits
  }
}

// MARK: - The inventory checks itself

final class SharedStateInventoryTests: XCTestCase {

  private typealias Owner = (
    label: String, file: String, lock: String, entries: [SharedStateInventory.Entry]
  )

  private let owners: [Owner] = [
    ("LXMRouter", "LXMRouter.swift", "lock", SharedStateInventory.router),
    ("LXMPeer", "LXMPeer.swift", "peerLock", SharedStateInventory.peer),
  ]

  func testEveryInventoriedPropertyIsAccessedUnderItsLock() throws {
    for o in owners {
      XCTAssertFalse(
        o.entries.isEmpty,
        """
        the \(o.label) inventory is empty. The structural guard test enforces the \
        rule over exactly this set, so an empty inventory passes vacuously.
        """)

      let lines = try SharedStateInventory.sourceLines(o.file)

      for e in o.entries {
        XCTAssertNotNil(
          SharedStateInventory.declarationLine(lines, property: e.name),
          "\(o.label).\(e.name) is inventoried but no longer declared — it was renamed or removed")

        let sites = SharedStateInventory.lockedAccessLines(
          lines, property: e.name,
          lockName: o.lock)
        XCTAssertFalse(
          sites.isEmpty,
          """
          \(o.label).\(e.name) (\(e.note)) is never accessed under `\(o.lock)`. Either \
          it is not lock-protected and does not belong in the inventory — encapsulating \
          it would impose a cost with no race to prevent — or the last edit removed the \
          synchronization that made it safe.
          """)
      }
    }
  }

  func testTheInventoriesAreDisjointAndDuplicateFree() {
    let routerNames = Set(SharedStateInventory.router.map(\.name))
    let peerNames = Set(SharedStateInventory.peer.map(\.name))

    XCTAssertTrue(
      routerNames.intersection(peerNames).isEmpty,
      """
      \(routerNames.intersection(peerNames).sorted()) appear in both owners' \
      inventories. The two owners have different locks; a name in both means the \
      guard cannot tell which lock a violation is about.
      """)

    XCTAssertEqual(
      SharedStateInventory.router.count, routerNames.count, "duplicate in router inventory")
    XCTAssertEqual(SharedStateInventory.peer.count, peerNames.count, "duplicate in peer inventory")
  }

  /// Pins the derivation itself. `isUnderLock` is the only reason to believe any of the above,
  /// and the naive version of it got four `LXMRouter` sites wrong.
  func testLockDetectionHandlesTheThreePatternsThatFooledTheSurvey() {
    let src = [
      "    func a() {",  // 1
      "        lock.lock(); x = 1; lock.unlock()",  // 2  same-line
      "        lock.lock()",  // 3
      "        if let e = t[k] {",  // 4
      "            lock.unlock()",  // 5  branch release
      "            return e",  // 6
      "        }",  // 7
      "        y = 2",  // 8  still held
      "        lock.unlock()",  // 9
      "        z = 3",  // 10 released
      "    }",  // 11
      "    func b() {",  // 12
      "        lock.lock(); defer { lock.unlock() }",  // 13
      "        w = 4",  // 14 held via defer
      "    }",  // 15
    ]
    func under(_ line: Int, _ col: Int) -> Bool {
      SharedStateInventory.isUnderLock(src, line: line, column: col, lockName: "lock")
    }
    XCTAssertTrue(under(2, 21), "same-line lock/mutate/unlock must read as held")
    XCTAssertFalse(under(2, 0), "before the lock() on that line it is not yet held")
    XCTAssertTrue(
      under(8, 8), "an unlock inside a returning branch must not release the fall-through path")
    XCTAssertFalse(under(10, 8), "a same-depth unlock does release it")
    XCTAssertTrue(under(14, 8), "defer { unlock } holds for the rest of the member")
  }
}
