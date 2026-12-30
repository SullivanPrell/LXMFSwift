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

/// The client sync state machine's answer to its link closing.
///
/// Python maps a closed outbound propagation link onto the sync state machine in `clean_links`
/// (`LXMRouter.py:991-1000`), through `acknowledge_sync_completion` (`:1656`): `PR_COMPLETE` goes
/// to idle, anything before `PR_LINK_ESTABLISHED` fails as `PR_LINK_FAILED`, and anything between
/// established and complete fails as `PR_TRANSFER_FAILED`. An app polls that state until it reads
/// `.done` or `.failed`, so a closure that isn't mapped would leave it waiting forever.
///
/// `LXMPropagationSyncTests` covers the response-level failures.
///
/// The wire is the synchronous `PeerSyncLoopInterface`, so every stage of a sync completes inside
/// the call that starts it. The tests park the machine at a chosen state by dropping packets, not
/// by assigning the state.
final class PropagationSyncTests: XCTestCase {

  private var tempDir: String!
  private var net: PeerOutboundSyncNetwork!

  override func setUp() {
    super.setUp()
    tempDir = NSTemporaryDirectory() + "lxmf_propsync_\(UUID().uuidString)"
    try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
  }

  override func tearDown() {
    net = nil
    try? FileManager.default.removeItem(atPath: tempDir)
    super.tearDown()
  }

  /// A learns B over the wire and selects B as its outbound propagation node.
  private func makeClient() throws {
    net = try PeerOutboundSyncNetwork(test: self, tempDir: tempDir, peeringCost: 2)
    try net.announceBToA()
    net.routerA.outboundPropagationNode = net.bPropagationHash
  }

  // MARK: - Changing the node

  /// `LXMRouter.py:483-491`.
  func testChoosingAnotherNodeClosesTheLinkToTheOldOne() throws {
    try makeClient()
    net.routerA.requestMessagesFromPropagationNode(identity: net.identityA)
    let link = try XCTUnwrap(net.routerA.outboundPropagationLink)

    net.routerA.setOutboundPropagationNode(net.bPropagationHash)
    XCTAssertEqual(link.status, .active, "the same node keeps its link")

    net.routerA.setOutboundPropagationNode(Data(repeating: 0x7E, count: 16))
    XCTAssertEqual(link.status, .closed)
    XCTAssertNil(net.routerA.outboundPropagationLink)
  }

  // MARK: - Requests

  /// `[None, None]` asks for the message list, so a client that wants nothing and has nothing to
  /// report sends two empty lists (`LXMRouter.py:1796-1816`).
  func testAClientWithNothingToFetchSendsEmptyLists() throws {
    try makeClient()
    let requests = Locked<[MsgPack.Value]>(wrappedValue: [])
    let transientID = Data(repeating: 0x5A, count: 32)
    try XCTUnwrap(net.routerB.propagationDestination).registerNativeRequestHandler(
      path: LXMPeer.messageGetPath, allow: .all
    ) { _, data, _, _, _ in
      requests.wrappedValue.append(data)
      return .array(requests.wrappedValue.count == 1 ? [.bytes(transientID)] : [])
    }
    net.routerA.retainSyncedOnNode = true
    net.routerA.locallyDeliveredTransientIDs[transientID] = Date().timeIntervalSince1970

    net.routerA.requestMessagesFromPropagationNode(identity: net.identityA)

    XCTAssertEqual(net.routerA.propagationTransferState, .done)
    XCTAssertEqual(requests.wrappedValue.count, 2)
    guard case .array(let fetch) = try XCTUnwrap(requests.wrappedValue.last) else {
      return XCTFail("the fetch isn't a list")
    }
    XCTAssertEqual(Array(fetch.prefix(2)), [.array([]), .array([])])
  }

  /// `message_get_failed` (`LXMRouter.py:1873-1876`).
  func testAFailedRequestClosesTheLink() throws {
    try makeClient()
    net.interfaceB.dropOutbound = { $0.packetType != .proof }
    net.routerA.requestMessagesFromPropagationNode(identity: net.identityA)
    let link = try XCTUnwrap(net.routerA.outboundPropagationLink)

    net.routerA.handleMessageGetFailed(
      RequestReceipt(requestID: Data(repeating: 1, count: 16), path: "/get", requestSize: 0))

    XCTAssertEqual(link.status, .closed)
    XCTAssertEqual(net.routerA.propagationTransferState, .failed)
  }

  // MARK: - A download that waits for its path

  /// A path that arrives after the request resumes the download.
  ///
  /// `request_messages_path_job` polls for the path and, once it exists, calls
  /// `request_messages_from_propagation_node` again (`LXMRouter.py:1469-1475`).
  func testAPathThatArrivesResumesTheDownload() throws {
    try makeClient()
    _ = net.transportA.dropPath(for: net.bPropagationHash)
    XCTAssertFalse(net.transportA.hasPath(to: net.bPropagationHash), "precondition")

    net.routerA.requestMessagesFromPropagationNode(identity: net.identityA)

    let deadline = Date().addingTimeInterval(3)
    while net.routerA.propagationTransferState == .pathRequested && Date() < deadline {
      net.settle(0.05)
    }
    XCTAssertNotEqual(
      net.routerA.propagationTransferState, .pathRequested,
      "the path arrived, and the download must resume (LXMRouter.py:1474-1475)")
    XCTAssertNotEqual(net.routerA.propagationTransferState, .failed)
  }

  // MARK: - link closure reaches a terminal state, from both pre-close phases

  /// Closure point one: before the link is established (`state < PR_LINK_ESTABLISHED` →
  /// `PR_LINK_FAILED`).
  ///
  /// The wire is held so the LINKREQUEST never arrives; the teardown is
  /// what the RNS link watchdog does to an unanswered link, minus the wait.
  func testLinkClosureBeforeEstablishmentFailsTheSync() throws {
    try makeClient()
    net.interfaceA.isBlackholed = true

    net.routerA.requestMessagesFromPropagationNode(identity: net.identityA)
    XCTAssertEqual(
      net.routerA.propagationTransferState, .linkEstablishing,
      "precondition: the machine must actually be mid-establishment")
    let link = try XCTUnwrap(net.routerA.outboundPropagationLink)

    try link.teardown()
    net.settle(0.2)

    XCTAssertEqual(
      net.routerA.propagationTransferState, .failed,
      """
      the link died before establishment and the sync state never became \
      terminal — a UI polling for `.done` or `.failed` polls forever \
      (`LXMRouter.py:996-997` maps this to PR_LINK_FAILED)
      """)
    XCTAssertNil(
      net.routerA.outboundPropagationLink,
      "the reference also clears the link reference (`LXMRouter.py:992`)")
  }

  /// Closure point two: after establishment, mid-transfer (`PR_LINK_ESTABLISHED ≤ state <
  /// PR_COMPLETE` → `PR_TRANSFER_FAILED`).
  ///
  /// The link proof passes; every later reply from the
  /// node is dropped, parking the client at `.requestSent` with a live link.
  func testLinkClosureMidTransferFailsTheSync() throws {
    try makeClient()
    net.interfaceB.dropOutbound = { $0.packetType != .proof }

    net.routerA.requestMessagesFromPropagationNode(identity: net.identityA)
    XCTAssertEqual(
      net.routerA.propagationTransferState, .requestSent,
      "precondition: established, request out, no response — mid-transfer")
    let link = try XCTUnwrap(net.routerA.outboundPropagationLink)

    try link.teardown()
    net.settle(0.2)

    XCTAssertEqual(
      net.routerA.propagationTransferState, .failed,
      """
      the link died mid-transfer and the sync state never became terminal \
      (`LXMRouter.py:998-999` maps this to PR_TRANSFER_FAILED)
      """)
    XCTAssertNil(net.routerA.outboundPropagationLink)
  }

  /// The reference's `PR_COMPLETE` branch: a *completed* sync whose link then closes
  /// acknowledges back to `.idle` (`LXMRouter.py:993-994`), because closure after
  /// success is housekeeping, not a failure.
  ///
  /// Against B's empty store the whole sync completes inside
  /// the request call on this wire.
  func testCompletedSyncAcknowledgesToIdleWhenTheLinkCloses() throws {
    try makeClient()

    net.routerA.requestMessagesFromPropagationNode(identity: net.identityA)
    XCTAssertEqual(
      net.routerA.propagationTransferState, .done,
      "precondition: an empty-store sync completes inline on this wire")
    let link = try XCTUnwrap(
      net.routerA.outboundPropagationLink,
      "completion must not tear the link down by itself")

    try link.teardown()
    net.settle(0.2)

    XCTAssertEqual(
      net.routerA.propagationTransferState, .idle,
      "a completed sync's link closing is Python's PR_COMPLETE → ack → PR_IDLE, "
        + "not a failure")
    XCTAssertNil(net.routerA.outboundPropagationLink)
  }

  /// A deliberate cancel must stay `.idle` when its own teardown's `onClosed` fires afterwards.
  ///
  /// `cancel_propagation_node_requests` clears the link reference before tearing down, so
  /// `clean_links` finds nothing to map. The closure handler must keep that guard. This is the
  /// negative control for the two failure tests, and means nothing without them.
  func testCancelDoesNotReadAsFailure() throws {
    try makeClient()
    net.interfaceA.isBlackholed = true

    net.routerA.requestMessagesFromPropagationNode(identity: net.identityA)
    XCTAssertEqual(net.routerA.propagationTransferState, .linkEstablishing)

    net.routerA.cancelPropagationNodeRequests()
    XCTAssertEqual(net.routerA.propagationTransferState, .idle)

    net.settle(0.3)
    XCTAssertEqual(
      net.routerA.propagationTransferState, .idle,
      "the cancel's own teardown callback re-marked a deliberate cancel as "
        + "a failure")
  }

  /// `clean_links` maps a closed outbound link even when the closure callback never ran.
  ///
  /// Here something replaced `onClosed`.
  func testCleanLinksMapsAClosedOutboundLinkTheCallbackMissed() throws {
    try makeClient()
    net.interfaceB.dropOutbound = { $0.packetType != .proof }

    net.routerA.requestMessagesFromPropagationNode(identity: net.identityA)
    XCTAssertEqual(net.routerA.propagationTransferState, .requestSent)
    let link = try XCTUnwrap(net.routerA.outboundPropagationLink)

    link.onClosed = nil
    try link.teardown()
    net.settle(0.2)
    XCTAssertEqual(
      net.routerA.propagationTransferState, .requestSent,
      "precondition: with the callback gone, only the periodic pass can see this")

    net.routerA.cleanLinks()
    net.settle(0.2)

    XCTAssertEqual(
      net.routerA.propagationTransferState, .failed,
      "`clean_links` is the reference's own mechanism (`LXMRouter.py:991-1000`); "
        + "the event-driven handler is an addition, not a replacement")
    XCTAssertNil(net.routerA.outboundPropagationLink)
  }

  // MARK: - a sync that neither completes nor sees closure terminates

  /// A live link whose transfer has stopped moving: no closure ever fires and no
  /// response ever comes.
  ///
  /// The reference has nothing for this case (its watchdog only
  /// catches links that *die*), so the bound is a port-side safety net, checked on the same
  /// periodic pass as the closure mapping. The parameter exists so the test does not wait out
  /// the production bound, the same shape as `cleanLinks(peerSyncMaxInactivity:)`.
  func testStalledSyncTerminates() throws {
    try makeClient()
    net.interfaceB.dropOutbound = { $0.packetType != .proof }

    net.routerA.requestMessagesFromPropagationNode(identity: net.identityA)
    XCTAssertEqual(net.routerA.propagationTransferState, .requestSent)
    XCTAssertEqual(
      net.routerA.outboundPropagationLink?.status, .active,
      "precondition: the link is alive — this is a stall, not a closure")

    net.settle(0.25)
    net.routerA.cleanLinks(syncStallTimeout: 0.1)
    net.settle(0.2)

    XCTAssertEqual(
      net.routerA.propagationTransferState, .failed,
      "a sync with no activity past the bound must terminate, or a misbehaving "
        + "node hangs every caller that waits on a terminal state")
    XCTAssertNil(
      net.routerA.outboundPropagationLink,
      "the stalled link is torn down, as the reference tears links down on "
        + "request failure (`message_get_failed`, `LXMRouter.py:1651-1654`)")
  }

  /// The stall bound must not fire on a sync that is merely *slow*: activity refreshes it.
  func testActivityRefreshesTheStallBound() throws {
    try makeClient()
    net.interfaceB.dropOutbound = { $0.packetType != .proof }

    net.routerA.requestMessagesFromPropagationNode(identity: net.identityA)
    XCTAssertEqual(net.routerA.propagationTransferState, .requestSent)

    // Something happened just now: the machine touched its transfer progress.
    net.routerA.propagationTransferProgress = 0.5
    net.routerA.cleanLinks(syncStallTimeout: 5.0)
    net.settle(0.1)

    XCTAssertEqual(
      net.routerA.propagationTransferState, .requestSent,
      "recent activity must keep a slow sync alive — the bound is for stalls, "
        + "not for patience")
    XCTAssertNotNil(net.routerA.outboundPropagationLink)
  }
}
