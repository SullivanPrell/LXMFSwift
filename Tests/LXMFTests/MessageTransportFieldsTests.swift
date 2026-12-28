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

/// What a received message says about how it arrived, and how a sent one is compressed.
///
/// `lxmf_delivery` records the method, the encryption, the ratchet and the signal readings on the
/// message (`LXMRouter.py:2177-2233`). `LXMessage.send` reads the recipient's compression support
/// from its announce before each transfer (`LXMessage.py:479-541`).
final class MessageTransportFieldsTests: XCTestCase {

  private var tempDir: String!
  private var net: PeerOutboundSyncNetwork!
  private let received = Locked<LXMessage?>(wrappedValue: nil)

  override func setUpWithError() throws {
    tempDir = NSTemporaryDirectory() + "lxmf_fields_\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    net = try PeerOutboundSyncNetwork(test: self, tempDir: tempDir, peeringCost: 2)
    let received = received
    net.routerB.onMessageReceived = { received.wrappedValue = $0 }
  }

  override func tearDown() {
    net = nil
    try? FileManager.default.removeItem(atPath: tempDir)
  }

  /// Announces B's delivery destination to A and returns a message from A to it.
  private func message(
    _ content: String, method: LXMessage.Method, announcing appData: Data? = nil
  ) throws -> LXMessage {
    let hash = Destination.hash(
      identity: net.identityB, appName: appName, aspects: ["delivery"])
    let delivery = try XCTUnwrap(net.routerB.deliveryDestinations[hash])
    _ = try net.transportB.announce(
      destination: delivery,
      appData: appData ?? net.routerB.getAnnounceAppData(destinationHash: hash))
    XCTAssertTrue(net.waitUntil("a path to B") { self.net.transportA.hasPath(to: hash) })
    return LXMessage(
      destination: try Destination(
        identity: net.identityB, direction: .out, kind: .single, appName: appName,
        aspects: ["delivery"]),
      source: try Destination(
        identity: net.identityA, direction: .in, kind: .single, appName: appName,
        aspects: ["delivery"]),
      content: content, desiredMethod: method)
  }

  private func deliver(_ message: LXMessage) throws -> LXMessage {
    try net.routerA.send(message)
    XCTAssertTrue(net.waitUntil("delivery", timeout: 10) { self.received.wrappedValue != nil })
    return try XCTUnwrap(received.wrappedValue)
  }

  // MARK: - Received messages

  func testAnOpportunisticMessageSaysSo() throws {
    let sent = try message("short", method: .opportunistic)
    let got = try deliver(sent)
    XCTAssertEqual(got.method, .opportunistic)
    XCTAssertTrue(got.transportEncrypted)
    XCTAssertEqual(got.transportEncryptionDescription, LXMessage.encryptionDescriptionEC)
    XCTAssertTrue(sent.transportEncrypted, "the sender records it too (LXMRouter.py:2115)")
    XCTAssertEqual(sent.transportEncryptionDescription, LXMessage.encryptionDescriptionEC)
  }

  func testADirectMessageSaysSoAsPacketAndAsResource() throws {
    for content in ["short", String(repeating: "long ", count: 200)] {
      received.wrappedValue = nil
      let sent = try message(content, method: .direct)
      let got = try deliver(sent)
      XCTAssertEqual(got.method, .direct)
      XCTAssertTrue(got.transportEncrypted)
      let link = try XCTUnwrap(net.routerA.directLinks[sent.destinationHash])
      XCTAssertEqual(got.ratchetID, link.linkID, "a link's own keys stand in for a ratchet")
      XCTAssertEqual(sent.ratchetID, link.linkID)
    }
  }

  /// A message for the node's own address is delivered as it is ingested (`LXMRouter.py:2865`).
  func testAPropagatedMessageSaysSo() throws {
    let sent = try message("stored", method: .propagated)
    try sent.pack()
    guard case .array(let outer) = try MsgPack.decode(try XCTUnwrap(sent.propagationPacked)),
      case .array(let messages) = outer[1], case .bytes(let data) = messages[0]
    else { return XCTFail("not a propagation container") }
    net.routerB.ingestPropagatedLXM(lxmfData: Data(data), stampValue: 0, stamp: Data())
    let got = try XCTUnwrap(received.wrappedValue)
    XCTAssertEqual(got.method, .propagated)
    XCTAssertTrue(got.transportEncrypted)
  }

  func testAPaperMessageSaysSo() throws {
    let sent = try message("scanned", method: .paper)
    let uri = try sent.asURI()
    XCTAssertTrue(sent.transportEncrypted)
    XCTAssertTrue(try net.routerB.ingestLXMURI(uri))
    let got = try XCTUnwrap(received.wrappedValue)
    XCTAssertEqual(got.method, .paper)
    XCTAssertTrue(got.transportEncrypted)
  }

  func testAnOpportunisticMessageCarriesItsSignalReadings() throws {
    net.interfaceB.readings = (rssi: -91, snr: 6.5, quality: 80)
    let got = try deliver(try message("short", method: .opportunistic))
    XCTAssertEqual(got.rssi, -91)
    XCTAssertEqual(got.snr, 6.5)
    XCTAssertEqual(got.quality, 80)
  }

  func testADirectMessageCarriesItsLinksSignalReadings() throws {
    net.interfaceB.readings = (rssi: -91, snr: 6.5, quality: 80)
    let got = try deliver(try message("short", method: .direct))
    XCTAssertEqual(got.rssi, -91)
    XCTAssertEqual(got.snr, 6.5)
    XCTAssertEqual(got.quality, 80)
  }

  // MARK: - Compression

  /// Bytes A sends to deliver 20 KB of one letter to a recipient that announced `functions`.
  private func bytesSent(toARecipientAnnouncing functions: [MsgPack.Value]) throws -> Int {
    received.wrappedValue = nil
    let sent = try message(
      String(repeating: "a", count: 20_000), method: .direct,
      announcing: MsgPack.encode(.array([.nil, .nil, .array(functions)])))
    net.interfaceA.clearSent()
    XCTAssertEqual(try deliver(sent).content.count, 20_000)
    return net.interfaceA.sent.reduce(0) { $0 + $1.data.count }
  }

  func testARecipientWithoutCompressionGetsAnUncompressedResource() throws {
    XCTAssertGreaterThan(try bytesSent(toARecipientAnnouncing: []), 20_000)
  }

  func testARecipientWithCompressionGetsACompressedResource() throws {
    XCTAssertLessThan(
      try bytesSent(toARecipientAnnouncing: [.uint(UInt64(sfCompression))]), 5_000)
  }

  // MARK: - Tickets

  /// Expired tickets go when the file is loaded and on the stamp cost job
  /// (`LXMRouter.py:370`, `:1017`).
  func testTheStampCostJobDropsExpiredTickets() throws {
    let router = LXMRouter(transport: Transport.unstamped())
    router.rememberTicket(
      destinationHash: Data(count: 16), expiry: Date().timeIntervalSince1970 - 1,
      ticket: Data(count: LXMessage.ticketLength))
    XCTAssertEqual(router.ticketCount, 1)
    var ran: [String] = []
    while !ran.contains("cleanOutboundStampCosts") { ran = router.jobs() }
    XCTAssertEqual(router.ticketCount, 0)
  }
}
