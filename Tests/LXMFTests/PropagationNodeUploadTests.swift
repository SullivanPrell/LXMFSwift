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

/// `swift_devel/bugs/021`—the propagation node's *packet* upload path.
///
/// Python's `propagation_link_established` sets **both** a packet callback and the resource
/// callbacks (`LXMRouter.py:2189-2193`); the port wired only the resource path, so
/// `link.onDataReceived` stayed nil and ReticulumSwift's `Link` dropped the plaintext without a
/// proof. Python clients take the packet path for any message whose propagation container fits
/// `LINK_PACKET_MAX_CONTENT = 319` bytes (`LXMessage.py:439-441`)—an ordinary short chat
/// message—so a Swift node worked for long messages and lost short ones, silently.
///
/// `LXMPropagationNodeTests` drives `handleInboundPropagationResource` directly, which is the
/// resource path only; these tests put a real DATA packet on a real link, because the defect is
/// which callbacks the link *has*, and no direct call can observe that.
final class PropagationNodeTests: XCTestCase {

  private var tempDir: String!
  private var net: PeerOutboundSyncNetwork!

  override func setUp() {
    super.setUp()
    tempDir = NSTemporaryDirectory() + "lxmf_pnupload_\(UUID().uuidString)"
    try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
  }

  override func tearDown() {
    net = nil
    try? FileManager.default.removeItem(atPath: tempDir)
    super.tearDown()
  }

  /// A live client link from A's transport to B's propagation destination.
  private func openClientLink() throws -> Link {
    net = try PeerOutboundSyncNetwork(test: self, tempDir: tempDir, peeringCost: 2)
    try net.announceBToA()
    let nodeIdentity = try XCTUnwrap(net.transportA.recall(identity: net.bPropagationHash))
    let nodeDest = try Destination(
      identity: nodeIdentity, direction: .out, kind: .single,
      appName: appName, aspects: ["propagation"])
    let link = try Link.initiate(destination: nodeDest, transport: net.transportA)
    XCTAssertTrue(
      net.waitUntil("client link up", timeout: 5) { link.status == .active },
      "precondition: the client link must establish before anything is uploaded")
    return link
  }

  /// One propagated message in the reference's packet wire shape:
  /// `msgpack([timestamp, [lxmf_data ‖ 32-byte stamp]])` (`LXMRouter.py:2234-2246`).
  private func packetPayload(body: Data, stamp: Data = Data(repeating: 0, count: 32)) throws -> Data
  {
    try MsgPack.encode(
      .array([
        .double(Date().timeIntervalSince1970),
        .array([.bytes(body + stamp)]),
      ]))
  }

  /// A unique message body of the minimum shape the store accepts.
  private func uniqueBody(size: Int = 200) -> Data {
    var body = Data(repeating: 0x5A, count: max(size, LXMessage.destinationLength + 1))
    body.replaceSubrange(0..<8, with: UUID().uuidString.prefix(8).utf8)
    return body
  }

  // MARK: - 6.7

  func testSinglePacketUploadIsIngestedAndProved() throws {
    let link = try openClientLink()
    let body = uniqueBody()
    let transientID = Hashes.fullHash(body)

    let receipt = try XCTUnwrap(
      link.send(try packetPayload(body: body)),
      "a link data packet must produce a receipt — the proof is "
        + "what the client waits on")

    XCTAssertTrue(
      net.waitUntil("message stored", timeout: 5) {
        self.net.routerB.propagationEntries[transientID] != nil
      },
      """
      the node dropped a single-packet upload: no packet callback is set at propagation link \
      establishment, so the plaintext went nowhere (`LXMRouter.py:2189` sets \
      `set_packet_callback(self.propagation_packet)`; the port wires only the resource path)
      """)

    XCTAssertTrue(
      net.waitUntil("packet proved", timeout: 5) {
        receipt.status == .delivered
      },
      """
      no proof came back for the upload. The proof is the client's delivery confirmation — \
      without it a Python client retries to MAX_DELIVERY_ATTEMPTS and marks the message \
      FAILED (`propagation_packet` ends in `packet.prove()`, `LXMRouter.py:2251`)
      """)
  }

  /// The reject half of `propagation_packet` (`LXMRouter.py:2253-2256`): a payload whose stamps
  /// do not all validate is answered with `ERROR_INVALID_STAMP` and the link is torn down—not
  /// proved, not silently dropped.
  func testInvalidStampUploadIsRejectedNotProved() throws {
    let link = try openClientLink()
    // B now demands real work for a client upload; a zero stamp cannot satisfy it.
    net.routerB.propagationStampCost = 20
    net.routerB.propagationStampCostFlexibility = 0

    let body = uniqueBody()
    let transientID = Hashes.fullHash(body)
    let receipt = try XCTUnwrap(link.send(try packetPayload(body: body)))

    XCTAssertTrue(
      net.waitUntil("link torn down", timeout: 5) { link.status != .active },
      "the reference tears the link down on an invalid-stamp upload")
    net.settle(0.2)
    XCTAssertNil(
      net.routerB.propagationEntries[transientID],
      "a message with an unmet stamp cost must not enter the store")
    XCTAssertNotEqual(
      receipt.status, .delivered,
      "an invalid-stamp upload must not be proved — the proof would tell "
        + "the client the node accepted what it discarded")
  }

  /// A client that presented no peering key delivers one message per transfer.
  ///
  /// Python tears the link down on a batch and stores none of it (`LXMRouter.py:2718-2726`).
  func testAnUnkeyedClientBatchIsRefused() throws {
    let link = try openClientLink()
    let bodies = [uniqueBody(), uniqueBody()]
    let payload = try MsgPack.encode(
      .array([
        .double(Date().timeIntervalSince1970),
        .array(bodies.map { .bytes($0 + Data(repeating: 0, count: 32)) }),
      ]))
    try ResourceTransfer(link: link).send(payload: payload)

    XCTAssertTrue(
      net.waitUntil("link torn down", timeout: 10) { link.status != .active },
      "the node tears down a link that sends a batch without a peering key")
    for body in bodies {
      XCTAssertNil(net.routerB.propagationEntries[Hashes.fullHash(body)])
    }
  }

  /// Reference cell for the test above: one message in a resource from the same kind of client
  /// is stored.
  func testAnUnkeyedClientSingleMessageResourceIsStored() throws {
    let link = try openClientLink()
    let body = uniqueBody()
    let payload = try packetPayload(body: body)
    try ResourceTransfer(link: link).send(payload: payload)
    XCTAssertTrue(
      net.waitUntil("message stored", timeout: 10) {
        self.net.routerB.propagationEntries[Hashes.fullHash(body)] != nil
      })
    XCTAssertTrue(net.routerB.validatingPNStampSenders().isEmpty)
  }

  /// A router's propagation upload sets the resource's app flag (`LXMessage.py:678`), which a
  /// `from_static_only` node accepts from any client (`LXMRouter.py:2542`).
  func testARouterUploadSetsTheResourceAppFlag() throws {
    net = try PeerOutboundSyncNetwork(test: self, tempDir: tempDir, peeringCost: 2)
    try net.announceBToA()
    let node = try XCTUnwrap(net.routerB.propagationDestination)
    let routerSetup = node.onLinkEstablished
    let appFlags = Locked<[Bool]>(wrappedValue: [])
    node.onLinkEstablished = { link in
      routerSetup?(link)
      let accept = link.onResourceAdvertised
      link.onResourceAdvertised = { advertisement, advertisedLink in
        appFlags.wrappedValue.append(advertisement.appFlag)
        return accept?(advertisement, advertisedLink) ?? false
      }
    }

    let source = try XCTUnwrap(net.routerA.deliveryDestinations.values.first)
    let recipient = try Destination(
      identity: Identity(), direction: .out, kind: .single, appName: appName,
      aspects: ["delivery"])
    let message = LXMessage(
      destination: recipient, source: source, content: String(repeating: "x", count: 2000),
      desiredMethod: .propagated)
    net.routerA.outboundPropagationNode = net.bPropagationHash
    try net.routerA.send(message)

    XCTAssertTrue(
      net.waitUntil("upload advertised", timeout: 10) {
        net.routerA.processDeferredStamps()
        _ = net.routerA.processOutbound()
        return !appFlags.wrappedValue.isEmpty
      }, "precondition: the upload must reach the node as a resource")
    XCTAssertEqual(appFlags.wrappedValue, [true])
  }

  /// A router sends a propagated message whose container fits `LINK_PACKET_MAX_CONTENT` as one
  /// link packet, and the node's proof marks it sent (`LXMessage.py:452-459`, `:523-525`).
  func testARouterSendsASmallPropagatedMessageAsALinkPacket() throws {
    net = try PeerOutboundSyncNetwork(test: self, tempDir: tempDir, peeringCost: 2)
    try net.announceBToA()
    let node = try XCTUnwrap(net.routerB.propagationDestination)
    let routerSetup = node.onLinkEstablished
    let resources = Locked(wrappedValue: 0)
    node.onLinkEstablished = { link in
      routerSetup?(link)
      let accept = link.onResourceAdvertised
      link.onResourceAdvertised = { advertisement, advertisedLink in
        resources.wrappedValue += 1
        return accept?(advertisement, advertisedLink) ?? false
      }
    }

    let source = try XCTUnwrap(net.routerA.deliveryDestinations.values.first)
    let recipient = try Destination(
      identity: Identity(), direction: .out, kind: .single, appName: appName,
      aspects: ["delivery"])
    let message = LXMessage(
      destination: recipient, source: source, content: "short", desiredMethod: .propagated)
    net.routerA.outboundPropagationNode = net.bPropagationHash
    try net.routerA.send(message)

    XCTAssertTrue(
      net.waitUntil("message sent", timeout: 10) {
        net.routerA.processDeferredStamps()
        _ = net.routerA.processOutbound()
        return message.state == .sent && message.progress == 1.0
      })
    XCTAssertEqual(message.representation, .packet)
    XCTAssertEqual(
      resources.wrappedValue, 0, "a short message must not be advertised as a resource")
    XCTAssertEqual(net.routerB.propagationEntries.count, 1)
  }
}
