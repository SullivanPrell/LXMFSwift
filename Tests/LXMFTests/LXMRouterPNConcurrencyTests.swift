//===----------------------------------------------------------------------===//
// Copyright (c) 2026 LXMFSwift contributors.
//
// Licensed under the Reticulum License. See LICENSE in the repository root for
// the full license text, and NOTICE for attribution of the upstream project
// this file is derived from.
//
// SPDX-License-Identifier: LicenseRef-Reticulum
//===----------------------------------------------------------------------===//

import ReticulumSwift
import XCTest

@testable import LXMF

/// Concurrent use of the router's propagation-node collections and of the peers' own state.
///
/// The PN request handlers (handleOfferRequest / handleMessageGetRequest /
/// handleInboundPropagationResource) run on RNS link-callback threads, concurrently with the
/// administrative and driver methods (addPeer / removePeer / flushPeerDistributionQueue / syncPeers
/// / cleanMessageStore / savePeers / saveNodeStats). Every worker drives all of them, so two
/// threads can be inside `peer.processQueues()`, `peer.sync()` or `peer.toBytes()` on the same peer
/// at once.
///
/// A lock-order inversion or a reentrant deadlock times out. A torn `Dictionary` access or a
/// `removeLast` on an empty queue crashes. An unsynchronized field is a ThreadSanitizer report:
/// `swift test -Xswiftc -sanitize=thread --filter LXMRouterPNConcurrencyTests`.
final class LXMRouterPNConcurrencyTests: XCTestCase {

  private var tempDir: String!

  override func setUp() {
    super.setUp()
    tempDir = NSTemporaryDirectory() + "lxmf_pnconc_\(UUID().uuidString)"
    try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
  }
  override func tearDown() {
    try? FileManager.default.removeItem(atPath: tempDir)
    super.tearDown()
  }

  private final class DummyLinkID {}

  func testConcurrentPNCollectionsDoNotCrashOrRace() throws {
    let router = LXMRouter(transport: Transport.unenforced())
    try router.enablePropagation(storagePath: tempDir)
    router.setMessageStorageLimit(megabytes: 100)

    // One shared delivery-destination hash so get-requests actually match entries.
    let destHash = Data(repeating: 0x11, count: LXMessage.destinationLength)

    // Pre-generate a pool of messages (some seeded up front, the rest added live).
    struct Msg {
      let lxmf: Data
      let tid: Data
      let stamp: Data
    }
    var pool: [Msg] = []
    for i in 0..<80 {
      let lxmf = destHash + Data((0..<40).map { UInt8(($0 &+ i) & 0xFF) }) + Data([UInt8(i & 0xFF)])
      let stamp = Data(repeating: UInt8(i & 0xFF), count: LXStamper.stampSize)
      pool.append(Msg(lxmf: lxmf, tid: Hashes.fullHash(lxmf), stamp: stamp))
    }
    for m in pool.prefix(20) {
      router.addToMessageStore(lxmfData: m.lxmf, transientID: m.tid, stampValue: 5, stamp: m.stamp)
    }
    for p in 0..<8 {
      router.addPeer(
        destinationHash: Data(
          [UInt8(p)] + Data(repeating: 0xEE, count: LXMessage.destinationLength - 1)))
    }
    let linkPool = (0..<8).map { _ in DummyLinkID() }
    let peerHashes = (0..<8).map { p in
      Data([UInt8(p)] + Data(repeating: 0xEE, count: LXMessage.destinationLength - 1))
    }

    let done = expectation(description: "PN stress")
    let workers = 8
    let iterations = 1500

    // NO single-driver constraint: EVERY worker concurrently (a) drives a
    // peer-touching operation—flush/sync/addPeer/removePeer/savePeers, which mutate
    // per-peer internal state (queues + count caches + sync state machine)—AND
    // (b) hammers the ROUTER PN collections via the request handlers + message store.
    // Multiple workers therefore land inside the same peer object's
    // processQueues()/sync()/toBytes() at once; only the per-peer lock keeps that
    // from racing/crashing. The router-collection coverage of the original test is
    // retained by (b).
    DispatchQueue.global().async {
      DispatchQueue.concurrentPerform(iterations: workers) { w in
        for i in 0..<iterations {
          let m = pool[(w &* 7 &+ i) % pool.count]
          let tid = m.tid

          // (a) Peer-touching driver op—run by ALL workers (was worker-0 only).
          switch (w &+ i) % 5 {
          case 0:
            router.enqueueForPeerDistribution(transientID: tid)
            router.flushPeerDistributionQueue()
          case 1: router.syncPeers()
          case 2: router.addPeer(destinationHash: peerHashes[(w &+ i) % peerHashes.count])
          case 3:
            if (w &+ i) % 9 == 0 {
              router.removePeer(destinationHash: peerHashes[(w &+ i) % peerHashes.count])
            }
          default: router.savePeers()
          }

          // (b) ROUTER-collection op—concurrent with every other worker's (a).
          switch (w &* 3 &+ i) % 8 {
          case 0:
            router.addToMessageStore(
              lxmfData: m.lxmf, transientID: tid, stampValue: 5, stamp: m.stamp)
          case 1: _ = router.ingestPropagatedLXM(lxmfData: m.lxmf, stampValue: 5, stamp: m.stamp)
          case 2:
            _ = router.handleMessageGetRequest(
              data: .array([.array([.bytes(tid)]), .nil]), remoteDeliveryHash: destHash)
          case 3:
            _ = router.handleMessageGetRequest(
              data: .array([.nil, .array([.bytes(tid)])]), remoteDeliveryHash: destHash)
          case 4:
            _ = router.handleOfferRequest(
              data: .array([.bytes(Data([0x01])), .array([.bytes(tid)])]),
              remoteIdentityHash: Data(repeating: 0x77, count: 16),
              propagationHash: Data(repeating: 0x78, count: 16),
              linkID: ObjectIdentifier(linkPool[(w &+ i) % linkPool.count]))
          case 5: router.enqueueForPeerDistribution(transientID: tid)
          case 6: router.saveNodeStats()
          default:
            _ = router.messageStorageSize()
            _ = router.getStampValue(transientID: tid)
          }
        }
      }
      done.fulfill()
    }
    wait(for: [done], timeout: 120)
    _ = router.messageStorageSize()
  }

  // MARK: - The property surface

  /// Reads the router's properties the way an application does: straight off the object, on a
  /// different thread from the router's own writes.
  ///
  /// The test above calls only router methods, and each of those takes `lock` on the way in, so it
  /// can't show an unlocked property. Run this one under ThreadSanitizer (`swift test -Xswiftc
  /// -sanitize=thread --filter LXMRouterPNConcurrencyTests`). A `Dictionary` write isn't atomic, so
  /// an unlocked reader can see a partly rehashed table.
  func testDirectPropertyReadsRaceTheRoutersOwnWrites() throws {
    let router = LXMRouter(transport: Transport.unenforced())
    try router.enablePropagation(storagePath: tempDir)
    router.setMessageStorageLimit(megabytes: 100)

    let destHash = Data(repeating: 0x11, count: LXMessage.destinationLength)
    struct Msg {
      let lxmf: Data
      let tid: Data
      let stamp: Data
    }
    let pool: [Msg] = (0..<60).map { i in
      let lxmf = destHash + Data((0..<40).map { UInt8(($0 &+ i) & 0xFF) }) + Data([UInt8(i & 0xFF)])
      return Msg(
        lxmf: lxmf, tid: Hashes.fullHash(lxmf),
        stamp: Data(
          repeating: UInt8(i & 0xFF),
          count: LXStamper.stampSize))
    }
    for p in 0..<6 {
      router.addPeer(
        destinationHash: Data(
          [UInt8(p)]
            + Data(
              repeating: 0xEE,
              count: LXMessage.destinationLength - 1)))
    }

    let done = expectation(description: "direct-read stress")
    let iterations = 1200

    DispatchQueue.global().async {
      DispatchQueue.concurrentPerform(iterations: 4) { w in
        for i in 0..<iterations {
          let m = pool[(w &* 7 &+ i) % pool.count]

          if w == 0 {
            // The reader: an application rendering a node screen. No lock is
            // available to it, because the properties are plain stored `var`s.
            var bytes = 0
            for (_, e) in router.propagationEntries { bytes &+= e.msgSize }
            XCTAssertGreaterThanOrEqual(bytes, 0)

            var peerCount = 0
            for (_, p) in router.peers { peerCount &+= p.destinationHash.count }
            XCTAssertGreaterThanOrEqual(peerCount, 0)

            let stats =
              router.clientPropagationMessagesReceived
              &+ router.clientPropagationMessagesServed
              &+ router.unpeeredPropagationIncoming
              &+ router.unpeeredPropagationRxBytes
            XCTAssertGreaterThanOrEqual(stats, 0)

            XCTAssertGreaterThanOrEqual(router.peerDistributionQueue.count, 0)
            XCTAssertGreaterThanOrEqual(router.throttledPeers.count, 0)
            XCTAssertGreaterThanOrEqual(router.activePropagationLinks.count, 0)
            XCTAssertGreaterThanOrEqual(router.validatedPeerLinks.count, 0)
            XCTAssertGreaterThanOrEqual(router.staticPeers.count, 0)
          } else {
            // The writers: the router's own paths, each correctly taking `lock`.
            switch (w &+ i) % 4 {
            case 0:
              router.addToMessageStore(
                lxmfData: m.lxmf, transientID: m.tid,
                stampValue: 5, stamp: m.stamp)
            case 1: _ = router.ingestPropagatedLXM(lxmfData: m.lxmf, stampValue: 5, stamp: m.stamp)
            case 2: router.enqueueForPeerDistribution(transientID: m.tid)
            default: router.flushPeerDistributionQueue()
            }
          }
        }
      }
      done.fulfill()
    }
    wait(for: [done], timeout: 180)
  }

  /// The same check for `LXMPeer`, whose `sync()` writes `state`, `nextSyncAttempt` and
  /// `syncBackoff` under `peerLock`.
  ///
  /// A caller that reads `peer.state` to render a peer list runs concurrently with it.
  ///
  /// These are scalars and an enum, so an unlocked read doesn't crash. Only ThreadSanitizer reports
  /// it.
  func testDirectPeerPropertyReadsRaceTheSyncMachine() throws {
    let router = LXMRouter(transport: Transport.unenforced())
    try router.enablePropagation(storagePath: tempDir)

    let peerHashes = (0..<6).map { p in
      Data([UInt8(p)] + Data(repeating: 0xEE, count: LXMessage.destinationLength - 1))
    }
    // Resolved once, up front. Looking peers up inside the loop would touch `router.peers`
    // concurrently with the router's own writes, and TSan reports only the first race it
    // finds—the router-table one would mask the peer-property one this test is for.
    let peerObjects: [LXMPeer] = peerHashes.map { router.addPeer(destinationHash: $0) }

    let done = expectation(description: "peer-property stress")
    let iterations = 1500

    DispatchQueue.global().async {
      DispatchQueue.concurrentPerform(iterations: 4) { w in
        for i in 0..<iterations {
          let peer = peerObjects[(w &+ i) % peerObjects.count]

          if w == 0 {
            // The reader: a peer-list screen. No lock is reachable from here.
            var acc = 0
            // `lastSyncAttempt` first: `sync()` writes it under `peerLock` on every
            // call, before any guard (`LXMPeer.swift:753`), so it races whatever the
            // sync machine does or does not go on to do. The other reads depend on
            // the machine getting further than its entry guards.
            acc &+= Int(peer.lastSyncAttempt)
            acc &+= peer.state == .idle ? 1 : 0
            acc &+= peer.alive ? 1 : 0
            acc &+= Int(peer.nextSyncAttempt)
            acc &+= peer.offered
            acc &+= peer.txBytes
            acc &+= peer.outgoing
            acc &+= Int(peer.lastHeard)
            acc &+= Int(peer.syncBackoff)
            XCTAssertGreaterThanOrEqual(acc, Int.min)
          } else {
            // The writers: the sync machine, correctly taking `peerLock`.
            switch (w &+ i) % 3 {
            case 0: router.syncPeers()
            case 1: peer.processQueues()
            default: peer.sync()
            }
          }
        }
      }
      done.fulfill()
    }
    wait(for: [done], timeout: 180)
  }
}
