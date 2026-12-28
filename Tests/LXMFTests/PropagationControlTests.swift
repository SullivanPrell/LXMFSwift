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

/// A propagation node's control destination, which `lxmd --status`, `--sync` and `--break` use.
///
/// `enable_propagation` creates `lxmf.propagation.control` and three `ALLOW_LIST` handlers on it
/// (`LXMRouter.py:769-773`), answered by `stats_get_request`, `peer_sync_request` and
/// `peer_unpeer_request` (`:937-965`).
final class PropagationControlTests: XCTestCase {

  private var tempDir: String!
  private var net: PeerOutboundSyncNetwork!

  override func setUpWithError() throws {
    tempDir = NSTemporaryDirectory() + "lxmf_pncontrol_\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    net = try PeerOutboundSyncNetwork(test: self, tempDir: tempDir, peeringCost: 2)
  }

  override func tearDown() {
    net = nil
    try? FileManager.default.removeItem(atPath: tempDir)
  }

  // MARK: - Requests

  /// A's answer from B's control destination, or nil when B sends none within `timeout`.
  private func ask(
    _ path: String, _ data: MsgPack.Value = .nil, as identity: Identity?, timeout: TimeInterval = 5
  ) throws -> MsgPack.Value? {
    let control = try Destination(
      identity: net.identityB, direction: .out, kind: .single, appName: appName,
      aspects: ["propagation", "control"])
    let link = try Link.initiate(destination: control, transport: net.transportA)
    XCTAssertTrue(net.waitUntil("control link up") { link.status == .active })
    if let identity { try link.identify(as: identity) }
    let answer = Locked<Data?>(wrappedValue: nil)
    _ = try link.request(
      path: path, nativeValue: data,
      responseCallback: { data, _ in answer.wrappedValue = data })
    net.waitUntil("an answer", timeout: timeout) { answer.wrappedValue != nil }
    try? link.teardown()
    return try answer.wrappedValue.map { try MsgPack.decode($0) }
  }

  func testAnAllowedIdentityReadsTheNodesStatistics() throws {
    net.routerB.allowControl(identityHash: net.identityA.hash)
    let tid = try net.storeMessage(in: net.routerB)

    let stats = try XCTUnwrap(ask("/pn/get/stats", as: net.identityA)?.asDictionary)
    XCTAssertEqual(stats["identity_hash"]?.asData, net.identityB.hash)
    XCTAssertEqual(stats["destination_hash"]?.asData, net.bPropagationHash)
    XCTAssertEqual(stats["messagestore"]?.asDictionary?["count"]?.asInt, 1)
    XCTAssertEqual(
      stats["messagestore"]?.asDictionary?["bytes"]?.asInt,
      try net.storedBytes(in: net.routerB, transientID: tid).count)
  }

  /// Python's link layer drops the request (`ALLOW_LIST`), so `lxmd` reports a timeout.
  func testAnIdentityOffTheListGetsNoAnswer() throws {
    XCTAssertNil(try ask("/pn/get/stats", as: net.identityA, timeout: 0.5))
    XCTAssertNil(try ask("/pn/get/stats", as: nil, timeout: 0.5), "nor does an unidentified link")

    net.routerB.allowControl(identityHash: net.identityA.hash)
    XCTAssertNotNil(try ask("/pn/get/stats", as: net.identityA), "the list is read per request")
    net.routerB.disallowControl(identityHash: net.identityA.hash)
    XCTAssertNil(try ask("/pn/get/stats", as: net.identityA, timeout: 0.5))
  }

  /// The operator holds the node's own identity (`LXMRouter.py:769`).
  func testTheNodesOwnIdentityIsAllowed() throws {
    XCTAssertNotNil(try ask("/pn/get/stats", as: net.identityB))
  }

  func testSyncAndUnpeerCheckTheirPeerHash() throws {
    try net.announceBToA()
    let node = net.routerA
    for path in [LXMRouter.syncRequestPath, LXMRouter.unpeerRequestPath] {
      func answer(_ data: MsgPack.Value) -> LXMPeerError? {
        LXMPeerError(msgPack: node.handleControlRequest(path: path, data: data) ?? .nil)
      }
      XCTAssertEqual(answer(.nil), .invalidData, path)
      XCTAssertEqual(answer(.bytes(Data(count: 15))), .invalidData, path)
      XCTAssertEqual(answer(.bytes(Data(count: 16))), .notFound, path)
    }
  }

  func testSyncStartsASyncWithThePeer() throws {
    let peer = try net.announceBToA()
    let before = peer.lastSyncAttempt
    let answer = net.routerA.handleControlRequest(
      path: LXMRouter.syncRequestPath, data: .bytes(net.bPropagationHash))
    XCTAssertEqual(answer, .bool(true))
    XCTAssertGreaterThan(peer.lastSyncAttempt, before)
  }

  func testUnpeerRemovesThePeer() throws {
    try net.announceBToA()
    let answer = net.routerA.handleControlRequest(
      path: LXMRouter.unpeerRequestPath, data: .bytes(net.bPropagationHash))
    XCTAssertEqual(answer, .bool(true))
    XCTAssertNil(net.routerA.peers[net.bPropagationHash])
  }

  func testADisabledNodeAnswersNothing() throws {
    net.routerB.disablePropagation()
    XCTAssertNil(net.routerB.compileStats())
    XCTAssertNil(try ask("/pn/get/stats", as: net.identityB, timeout: 0.5))
  }

  // MARK: - Statistics

  /// `lxmd` subscripts these keys without a default (`lxmd.py:680-860`), so a missing one is a
  /// `KeyError` in the operator's status command.
  func testTheStatisticsHoldEveryKeyPythonsDo() throws {
    try net.announceBToA()
    let stats = try XCTUnwrap(net.routerA.compileStats()?.asDictionary)
    XCTAssertEqual(
      Set(stats.keys),
      [
        "identity_hash", "destination_hash", "uptime", "delivery_limit", "propagation_limit",
        "sync_limit", "target_stamp_cost", "stamp_cost_flexibility", "peering_cost",
        "max_peering_cost", "autopeer_maxdepth", "from_static_only", "messagestore", "clients",
        "unpeered_propagation_incoming", "unpeered_propagation_rx_bytes", "static_peers",
        "discovered_peers", "total_peers", "max_peers", "peers",
      ])
    XCTAssertEqual(
      Set(try XCTUnwrap(stats["messagestore"]?.asDictionary).keys), ["count", "bytes", "limit"])
    XCTAssertEqual(
      Set(try XCTUnwrap(stats["clients"]?.asDictionary).keys),
      ["client_propagation_messages_received", "client_propagation_messages_served"])

    guard case .map(let peers) = stats["peers"], let (key, value) = peers.first else {
      return XCTFail("the node has one peer")
    }
    XCTAssertEqual(key, .bytes(net.bPropagationHash), "peers are keyed by their hash as bytes")
    let peer = try XCTUnwrap(value.asDictionary)
    XCTAssertEqual(
      Set(peer.keys),
      [
        "type", "state", "alive", "name", "remote_impl", "remote_vers", "last_heard",
        "next_sync_attempt", "last_sync_attempt", "sync_backoff", "peering_timebase", "ler", "str",
        "transfer_limit", "sync_limit", "target_stamp_cost", "stamp_cost_flexibility",
        "peering_cost", "peering_key", "network_distance", "rx_bytes", "tx_bytes",
        "acceptance_rate", "messages",
      ])
    XCTAssertEqual(peer["type"]?.asString, "discovered")
    XCTAssertEqual(peer["remote_impl"]?.asString, pnImplementationName)
    XCTAssertEqual(peer["remote_vers"]?.asString, lxmfSwiftVersion)
    XCTAssertEqual(peer["network_distance"]?.asInt, 1)
    XCTAssertEqual(
      Set(try XCTUnwrap(peer["messages"]?.asDictionary).keys),
      ["offered", "outgoing", "incoming", "unhandled"])
  }

  // MARK: - Static peers only (LXMRouter.py:389, :2546-2557, :2629-2632)

  func testAStaticOnlyNodeRefusesOtherPeers() throws {
    let node = net.routerB
    node.peeringCost = 0
    let offer = MsgPack.Value.array([
      .bytes(Data(count: 32)), .array([.bytes(Data(repeating: 9, count: 32))]),
    ])
    func answer() -> MsgPack.Value {
      node.handleOfferRequest(
        data: offer, remoteIdentityHash: net.identityA.hash, propagationHash: net.aPropagationHash,
        linkID: ObjectIdentifier(self))
    }
    XCTAssertEqual(answer(), .bool(true), "reference: any peer is served by default")

    node.fromStaticOnly = true
    XCTAssertEqual(LXMPeerError(msgPack: answer()), .noAccess)
    node.addStaticPeer(net.aPropagationHash)
    XCTAssertEqual(answer(), .bool(true))
  }

  func testAStaticOnlyNodeAnnouncesItselfAsClosed() throws {
    func announcedState() throws -> MsgPack.Value? {
      guard case .array(let items) = try MsgPack.decode(net.routerB.getPropagationNodeAppData())
      else { return nil }
      return items[2]
    }
    XCTAssertEqual(try announcedState(), .bool(true))
    net.routerB.fromStaticOnly = true
    XCTAssertEqual(try announcedState(), .bool(false))
  }

  /// A client's upload carries the app flag and is taken; a sync resource doesn't and isn't.
  func testAStaticOnlyNodeTakesClientUploadsAndRefusesSyncResources() throws {
    net.routerB.fromStaticOnly = true
    let node = try Destination(
      identity: net.identityB, direction: .out, kind: .single, appName: appName,
      aspects: ["propagation"])
    for (appFlag, expected) in [(false, false), (true, true)] {
      let link = try Link.initiate(destination: node, transport: net.transportA)
      XCTAssertTrue(net.waitUntil("link up") { link.status == .active })
      try link.identify(as: net.identityA)
      let body = Data((0..<600).map { _ in UInt8.random(in: 0...255) })
      let payload = MsgPack.encode(
        .array([.double(0), .array([.bytes(body + Data(count: 32))])]))
      let transfer = ResourceTransfer(link: link)
      try transfer.send(payload: payload, appFlag: appFlag)
      let stored = net.waitUntil("stored", timeout: expected ? 5 : 0.5) {
        self.net.routerB.propagationEntries[Hashes.fullHash(body)] != nil
      }
      XCTAssertEqual(stored, expected, "app flag \(appFlag)")
      try? link.teardown()
    }
  }
}
