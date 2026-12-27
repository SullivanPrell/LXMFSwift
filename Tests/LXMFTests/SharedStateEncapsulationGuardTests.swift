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

/// Enforces how `LXMRouter` and `LXMPeer` expose lock-guarded state.
///
/// The rule covers both owners, because each one's state is read from the other's callback threads.
final class SharedStateEncapsulationGuardTests: XCTestCase {

  private typealias Owner = (label: String, file: String, lock: String, names: [String])

  private var owners: [Owner] {
    [
      ("LXMRouter", "LXMRouter.swift", "lock", SharedStateInventory.router.map(\.name)),
      ("LXMPeer", "LXMPeer.swift", "peerLock", SharedStateInventory.peer.map(\.name)),
    ]
  }

  /// A `public var` with a setter, that is, a stored property or a computed one with a `set` block.
  ///
  /// A read-only computed property is `public var name: T {` followed by a body with no `set`.
  /// A stored one is `public var name: T = …` or `public var name: T` with no brace.
  private func publiclySettable(_ lines: [String], property name: String) -> String? {
    for (i, raw) in lines.enumerated() {
      let l = SharedStateInventory.stripComment(raw)
      guard l.range(of: #"^\s*public\s+var\s+\#(name)\b"#, options: .regularExpression) != nil
      else { continue }

      // Stored: no opening brace on the declaration line.
      guard l.contains("{") else {
        return "line \(i + 1): stored `public var` — \(l.trimmingCharacters(in: .whitespaces))"
      }

      // Computed: look for a `set` accessor before the closing brace.
      var depth = 0
      for j in i..<lines.count {
        let body = SharedStateInventory.stripComment(lines[j])
        depth += body.filter { $0 == "{" }.count - body.filter { $0 == "}" }.count
        if j > i, body.range(of: #"^\s*(nonmutating\s+)?set\b"#, options: .regularExpression) != nil
        {
          return "line \(j + 1): computed property with a public setter"
        }
        // A brace can also open property observers: still stored, still publicly settable.
        if j > i, body.range(of: #"^\s*(didSet|willSet)\b"#, options: .regularExpression) != nil {
          return "line \(j + 1): stored `public var` with an observer"
        }
        if depth <= 0 && j > i { break }
      }
      return nil
    }
    return nil  // not declared as `public var` at all—private storage, or a `func`
  }

  // MARK: - Setters

  func testNoLockGuardedPropertyIsPubliclySettable() throws {
    for o in owners {
      let lines = try SharedStateInventory.sourceLines(o.file)
      XCTAssertFalse(
        o.names.isEmpty, "the \(o.label) inventory is empty — this guard would pass vacuously")

      var offenders: [String] = []
      for name in o.names {
        if let why = publiclySettable(lines, property: name) {
          offenders.append("\(o.label).\(name) — \(why)")
        }
      }

      XCTAssertTrue(
        offenders.isEmpty,
        """
        these are mutated by \(o.label) under `\(o.lock)` and publicly settable:

        \(offenders.joined(separator: "\n"))

        A consumer assigning to one races the owner's own writes, and a Swift \
        `Dictionary` write is not atomic — the reader can observe a partially \
        rehashed table, which is a segfault rather than a stale value. Make it \
        private storage behind a lock-taking accessor; if it must stay writable, \
        give it a lock-taking method the way `staticPeers` has `setStaticPeers`.
        """)
    }
  }

  /// The guard must be seen to fail.
  ///
  /// This runs its own logic against a synthetic source rather
  /// than mutating the real one, so the demonstration is part of the suite instead of a note
  /// somebody has to trust.
  func testTheGuardActuallyFiresOnAPubliclySettableProperty() {
    let stored = [
      "final class Thing {",
      "    public var propagationEntries: [Data: Int] = [:]",
      "}",
    ]
    XCTAssertNotNil(
      publiclySettable(stored, property: "propagationEntries"),
      "a stored `public var` must be reported")

    let computedWithSetter = [
      "final class Thing {",
      "    public var peers: [Data: Int] {",
      "        get { lock.lock(); defer { lock.unlock() }; return unsafePeers }",
      "        set { lock.lock(); unsafePeers = newValue; lock.unlock() }",
      "    }",
      "    private var unsafePeers: [Data: Int] = [:]",
      "}",
    ]
    XCTAssertNotNil(
      publiclySettable(computedWithSetter, property: "peers"),
      "a computed property with a public setter must be reported — it is still an external write path"
    )

    let readOnly = [
      "final class Thing {",
      "    public var peers: [Data: Int] {",
      "        lock.lock(); defer { lock.unlock() }",
      "        return unsafePeers",
      "    }",
      "    private var unsafePeers: [Data: Int] = [:]",
      "}",
    ]
    XCTAssertNil(
      publiclySettable(readOnly, property: "peers"),
      "a read-only locked accessor is the shape being asked for and must pass")

    let privateOnly = [
      "final class Thing {", "    private var unsafePeers: [Data: Int] = [:]", "}",
    ]
    XCTAssertNil(publiclySettable(privateOnly, property: "peers"))
  }

  // MARK: - 7.2—the inventory and the source must agree in both directions

  /// Properties that are `public var` on an owner and deliberately **not** guarded by the owner's
  /// lock.
  ///
  /// Most settings keep their value in `@Locked` storage of their own.
  ///
  /// Without this, a lock-guarded property that nobody adds to the inventory is invisible to
  /// the guard, which only looks at names it is given. Every `public var` therefore has to be either
  /// inventoried or exempt, with the reason stated here.
  private static let exemptions: [String: [String: String]] = [
    "LXMRouter.swift": [
      "onMessageReceived": "callback slot; set once at wiring time",
      "deliveryPerTransferLimit": "configuration",
      "retainSyncedOnNode": "configuration",
      "name": "configuration",
      "enforceRatchets": "configuration",
      "storagePath": "configuration; its `didSet` loads persisted state",
      "messagePath": "configuration",
      "messageStorageLimit": "configuration",
      "propagationPerTransferLimit": "configuration",
      "propagationPerSyncLimit": "configuration",
      "propagationSequentialValidation": "configuration",
      "propagationStaticPeerSequential": "configuration",
      "propagationMaxInboundSyncs": "configuration",
      "propagationStampCost":
        "configuration — the ROUTER's own, distinct from LXMPeer's announced term of the same name",
      "propagationStampCostFlexibility": "configuration — as above",
      "peeringCost": "configuration — as above",
      "autopeer": "configuration",
      "maxPeeringCost": "configuration",
      "pnStampThrottle": "configuration",
      "prioritiseRotatingUnreachablePeers": "configuration",
      "autopeerMaxdepth": "configuration",
    ],
    "LXMPeer.swift": [
      "msgSize":
        "field of `PropagationEntry`, a struct — reached only through the router's locked accessors, so a snapshot copies it",
      "handledPeers": "as above",
      "unhandledPeers": "as above",
    ],
  ]

  func testEveryPublicVarIsEitherInventoriedOrExempt() throws {
    for o in owners {
      let lines = try SharedStateInventory.sourceLines(o.file)
      let inventoried = Set(o.names)
      let exempt = Set(Self.exemptions[o.file]?.keys ?? [:].keys)

      var unclassified: [String] = []
      for (i, raw) in lines.enumerated() {
        let l = SharedStateInventory.stripComment(raw)
        guard
          let m = l.range(
            of: #"^\s*public\s+(private\(set\)\s+|internal\(set\)\s+)?var\s+\w+"#,
            options: .regularExpression)
        else { continue }
        // `public private(set) var` has no external write path; it is not a hazard.
        if l.contains("private(set)") || l.contains("internal(set)") { continue }
        let name = String(l[m].split(separator: " ").last!)
        if inventoried.contains(name) || exempt.contains(name) { continue }
        // A read-only computed property is already the shape the rule asks for. It is not
        // exempt from scrutiny—it can still read guarded storage without the lock, which
        // is what `name` did—but that is
        // `testEveryComputedAccessorThatReadsGuardedStorageTakesTheLock`'s question, not
        // this one.
        if publiclySettable(lines, property: name) == nil && l.contains("{") { continue }
        unclassified.append("\(o.file):\(i + 1): \(name)")
      }

      XCTAssertTrue(
        unclassified.isEmpty,
        """
        these are `public var` on \(o.label) and are neither in the inventory nor \
        on the exemption list:

        \(unclassified.joined(separator: "\n"))

        Decide which. If \(o.label) ever touches it under `\(o.lock)` it belongs in \
        the inventory, which requires it to be encapsulated; if it is \
        configuration the owner never locks, add it to `exemptions` with the \
        reason. The setter check only covers names it is given.
        """)
    }
  }

  /// A public accessor that reads lock-guarded storage must take the lock.
  ///
  /// Encapsulating a stored property isn't enough: a computed property such as `LXMPeer.name` can
  /// still read the storage without the lock, while the router writes it from the announce-callback
  /// thread.
  ///
  /// An accessor that reaches guarded state indirectly, by calling a method that locks, is fine.
  /// It's recognized by delegating instead of naming the storage.
  func testEveryComputedAccessorThatReadsGuardedStorageTakesTheLock() throws {
    for o in owners {
      let lines = try SharedStateInventory.sourceLines(o.file)
      var offenders: [String] = []

      for (i, raw) in lines.enumerated() {
        let head = SharedStateInventory.stripComment(raw)
        guard
          head.range(
            of: #"^\s*public\s+(private\(set\)\s+|internal\(set\)\s+)?var\s+\w+.*\{\s*$"#,
            options: .regularExpression) != nil
        else { continue }
        let name = head.replacingOccurrences(
          of: #"^\s*public\s+(private\(set\)\s+|internal\(set\)\s+)?var\s+"#,
          with: "", options: .regularExpression
        )
        .prefix(while: { $0 != ":" && $0 != " " })

        // Body of this accessor.
        var depth = 0
        var body: [String] = []
        for j in i..<lines.count {
          let l = SharedStateInventory.stripComment(lines[j])
          depth += l.filter { $0 == "{" }.count - l.filter { $0 == "}" }.count
          if j > i { body.append(l) }
          if depth <= 0 && j > i { break }
        }
        let text = body.joined(separator: "\n")

        let reads = o.names.filter {
          // its own backing store is expected; any OTHER guarded store is the question
          $0 != String(name)
            && text.range(
              of: #"(?<![\w])\#(SharedStateInventory.store($0))\b"#, options: .regularExpression)
              != nil
        }
        // Reading its own `unsafeName` counts too—that is the whole point of the accessor.
        let readsOwn =
          text.range(
            of: #"(?<![\w])\#(SharedStateInventory.store(String(name)))\b"#,
            options: .regularExpression)
          != nil
        guard readsOwn || !reads.isEmpty else { continue }
        guard o.names.contains(String(name)) || !reads.isEmpty || readsOwn else { continue }

        if !text.contains("\(o.lock).lock()") {
          offenders.append(
            "\(o.file):\(i + 1): `\(name)` reads guarded storage \(reads.isEmpty ? SharedStateInventory.store(String(name)) : reads.map(SharedStateInventory.store).joined(separator: ", ")) without taking `\(o.lock)`"
          )
        }
      }

      XCTAssertTrue(
        offenders.isEmpty,
        """
        \(offenders.joined(separator: "\n"))

        Encapsulating a property moves its storage behind a lock; every accessor \
        that reads that storage has to take the lock too, or the read is the \
        same race the encapsulation removed.
        """)
    }
  }

  /// Every access to an `unsafe`-prefixed backing store must hold the owner's lock, or be on a
  /// construction path where the object is not yet reachable from another thread.
  ///
  /// This is the broadest of the guards. It covers accesses that are neither setters nor computed
  /// properties, such as `toBytes()` and `sync()` reading several fields, and a local variable that
  /// shadows a backing store.
  ///
  /// `isUnderLock` tracks brace depth, so a same-line `lock(); x; unlock()` or an `unlock()` inside
  /// a branch that returns doesn't mislead it.
  func testEveryBackingStoreAccessIsUnderTheLockOrOnAConstructionPath() throws {
    // Members that run before the object is reachable from any other thread. `enablePropagation`
    // is the router's setup: it loads persisted peers and stats before the job loop starts.
    let constructionPaths = ["init(", "from(bytes:", "enablePropagation("]

    for o in owners {
      let lines = try SharedStateInventory.sourceLines(o.file)
      var offenders: [String] = []

      for (i, raw) in lines.enumerated() {
        let l = SharedStateInventory.stripComment(raw)
        for name in o.names {
          guard
            let r = l.range(
              of: #"(?<![\w])\#(SharedStateInventory.store(name))\b"#, options: .regularExpression)
          else { continue }
          // The declaration of the backing store itself.
          if l.range(
            of: #"^\s*private\s+var\s+\#(SharedStateInventory.store(name))\b"#,
            options: .regularExpression) != nil
          {
            continue
          }

          let col = l.distance(from: l.startIndex, to: r.lowerBound)
          if SharedStateInventory.isUnderLock(lines, line: i + 1, column: col, lockName: o.lock) {
            continue
          }

          // Which member is it in?
          var enclosing = "<file scope>"
          var k = i
          while k > 0 {
            if lines[k].range(
              of:
                #"^  (@discardableResult\s+)?(public |internal |private |fileprivate )?(static )?(func |init\(|deinit)"#,
              options: .regularExpression) != nil
            {
              enclosing = lines[k].trimmingCharacters(in: .whitespaces)
              break
            }
            k -= 1
          }
          if constructionPaths.contains(where: { enclosing.contains($0) }) { continue }

          offenders.append(
            "\(o.file):\(i + 1) in `\(enclosing.prefix(60))`: \(l.trimmingCharacters(in: .whitespaces).prefix(70))"
          )
        }
      }

      XCTAssertTrue(
        offenders.isEmpty,
        """
        these read or write `\(o.label)` backing storage without holding \
        `\(o.lock)`, outside any construction path:

        \(offenders.joined(separator: "\n"))

        Encapsulation moves the storage behind the lock; a `_x` reached without \
        it is the same race the encapsulation removed. If the site genuinely \
        runs before the object is shared, add its member to `constructionPaths` \
        and say why.
        """)
    }
  }

  /// The exemption list must not outlive the properties it excuses.
  func testNoExemptionNamesAPropertyThatIsGone() throws {
    for (file, entries) in Self.exemptions {
      let lines = try SharedStateInventory.sourceLines(file)
      for (name, reason) in entries {
        XCTAssertFalse(
          SharedStateInventory.declarationLines(lines, property: name).isEmpty,
          "\(file) exempts `\(name)` (\(reason)) but no longer declares it — a ledger that outlives its entries stops being a record"
        )
      }
    }
  }

  /// The three names that exist on both an owner and something else.
  ///
  /// Three names exist both on `LXMPeer`, where they are lock-guarded, and on another type, where
  /// they aren't: `router.peeringCost` is the router's configuration, and `msg.state` belongs to an
  /// `LXMessage`. The tests assign to the second kind, and the compiler rejects an assignment to
  /// the first, because every inventoried property is get-only.
  ///
  /// This pins that split. If one of the router's scalars becomes lock-guarded, this fails and
  /// those assignments need another look.
  func testTheCollidingNamesAreGuardedOnThePeerAndExemptOnTheRouter() {
    let colliding = ["propagationStampCost", "propagationStampCostFlexibility", "peeringCost"]
    let peerNames = Set(SharedStateInventory.peer.map(\.name))
    let routerExempt = Set(Self.exemptions["LXMRouter.swift"]?.keys ?? [:].keys)
    let routerNames = Set(SharedStateInventory.router.map(\.name))

    for name in colliding {
      XCTAssertTrue(peerNames.contains(name), "\(name) should be an inventoried LXMPeer property")
      XCTAssertTrue(
        routerExempt.contains(name), "\(name) should be an exempt LXMRouter configuration scalar")
      XCTAssertFalse(
        routerNames.contains(name),
        """
        `LXMRouter.\(name)` is now lock-guarded. The test suite still assigns to \
        it directly in several places, which were safe only while it was \
        unguarded configuration — revisit them.
        """)
    }
  }
}
