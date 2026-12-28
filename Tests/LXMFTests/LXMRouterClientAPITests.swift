//===----------------------------------------------------------------------===//
// Copyright (c) 2026 LXMFSwift contributors.
//
// Licensed under the Reticulum License. See LICENSE in the repository root for
// the full license text, and NOTICE for attribution of the upstream project
// this file is derived from.
//
// SPDX-License-Identifier: LicenseRef-Reticulum
//===----------------------------------------------------------------------===//

import Foundation
import LXMF
import ReticulumSwift
import XCTest

/// Covers the client-side API on `LXMRouter`.
///
///   - getAnnounceAppData(destinationHash:)
///   - announce(destinationHash:attachedInterface:)
///   - deliveryLinkAvailable(destinationHash:)
///   - getOutboundPropagationCost()
final class LXMRouterClientAPITests: XCTestCase {

  // MARK: - Helpers

  private func makeRouter() -> (LXMRouter, Transport) {
    let t = Transport.unenforced()
    let r = LXMRouter(transport: t)
    return (r, t)
  }

  private func makeIdentityAndRegister(
    router: LXMRouter, transport: Transport,
    displayName: String? = nil,
    stampCost: Double? = nil
  ) throws -> (Identity, Destination) {
    let identity = Identity()
    let dest = try router.register(
      identity: identity,
      transport: transport,
      displayName: displayName)
    if let cost = stampCost {
      _ = router.setInboundStampCost(destinationHash: dest.hash, stampCost: cost)
    }
    return (identity, dest)
  }

  // MARK: - getAnnounceAppData

  /// Returns nil for an unregistered destination.
  func testGetAnnounceAppDataNilForUnknown() throws {
    let (router, _) = makeRouter()
    let unknown = Data(repeating: 0xAB, count: 16)
    XCTAssertNil(
      router.getAnnounceAppData(destinationHash: unknown),
      "Should return nil for unknown destination")
  }

  /// Returns non-nil msgpack bytes for a registered destination.
  func testGetAnnounceAppDataNonNilForRegistered() throws {
    let (router, transport) = makeRouter()
    let (_, dest) = try makeIdentityAndRegister(router: router, transport: transport)
    XCTAssertNotNil(
      router.getAnnounceAppData(destinationHash: dest.hash),
      "Should return data for registered destination")
  }

  /// Without display name or stamp cost the packed array is [nil, nil, [sfCompression], nil].
  func testGetAnnounceAppDataNilFields() throws {
    let (router, transport) = makeRouter()
    let (_, dest) = try makeIdentityAndRegister(router: router, transport: transport)

    guard let appData = router.getAnnounceAppData(destinationHash: dest.hash) else {
      XCTFail("Expected non-nil appData")
      return
    }
    guard case .array(let items) = (try? MsgPack.decode(appData)),
      items.count == 4
    else {
      XCTFail("Expected 4-element array from msgpack")
      return
    }
    XCTAssertEqual(items[0], .nil, "display_name should be nil when not set")
    XCTAssertEqual(items[1], .nil, "stamp_cost should be nil when not set")
    XCTAssertEqual(items[3], .nil, "the fractional stamp cost should be nil when not set")
    // items[2] should be supported_functionality = [sfCompression]
    guard case .array(let funcs) = items[2], funcs.count == 1 else {
      XCTFail("supported_functionality should be a 1-element array")
      return
    }
    switch funcs[0] {
    case .uint(let n): XCTAssertEqual(n, UInt64(sfCompression))
    case .int(let n): XCTAssertEqual(n, Int64(sfCompression))
    default: XCTFail("Expected sfCompression value, got \(funcs[0])")
    }
  }

  /// With a display name the first element is UTF-8 bytes of the name.
  func testGetAnnounceAppDataDisplayName() throws {
    let (router, transport) = makeRouter()
    let (_, dest) = try makeIdentityAndRegister(
      router: router, transport: transport,
      displayName: "Alice")

    guard let appData = router.getAnnounceAppData(destinationHash: dest.hash) else {
      XCTFail("Expected non-nil appData")
      return
    }
    guard case .array(let items) = (try? MsgPack.decode(appData)),
      items.count == 4
    else {
      XCTFail("Expected 4-element array")
      return
    }
    guard case .bytes(let nameBytes) = items[0] else {
      XCTFail("display_name should be bytes, got \(items[0])")
      return
    }
    XCTAssertEqual(String(bytes: nameBytes, encoding: .utf8), "Alice")
  }

  /// With a valid stamp cost (1 up to STAMP_COST_CAP) the second element is its ceiling and the
  /// fourth the cost itself (`LXMRouter.py:1163-1182`).
  func testGetAnnounceAppDataStampCost() throws {
    let (router, transport) = makeRouter()
    let (_, dest) = try makeIdentityAndRegister(
      router: router, transport: transport,
      stampCost: 8)

    guard let appData = router.getAnnounceAppData(destinationHash: dest.hash) else {
      XCTFail("Expected non-nil appData")
      return
    }
    guard case .array(let items) = (try? MsgPack.decode(appData)),
      items.count == 4
    else {
      XCTFail("Expected 4-element array")
      return
    }
    switch items[1] {
    case .int(let n): XCTAssertEqual(n, 8)
    case .uint(let n): XCTAssertEqual(n, 8)
    default: XCTFail("stamp_cost should be integer, got \(items[1])")
    }
    XCTAssertEqual(items[3], .double(8), "LXMF 1.3.0 carries the cost itself at index 3")
  }

  /// A stamp cost below 1 is omitted (nil in packed output).
  func testGetAnnounceAppDataInvalidStampCostOmitted() throws {
    let (router, transport) = makeRouter()
    let (_, dest) = try makeIdentityAndRegister(
      router: router, transport: transport,
      stampCost: 0)

    guard let appData = router.getAnnounceAppData(destinationHash: dest.hash) else {
      XCTFail("Expected non-nil appData")
      return
    }
    guard case .array(let items) = (try? MsgPack.decode(appData)),
      items.count == 4
    else {
      XCTFail("Expected 4-element array")
      return
    }
    XCTAssertEqual(items[1], .nil, "Stamp cost 0 should be omitted (nil)")
    XCTAssertEqual(items[3], .nil, "Stamp cost 0 should be omitted (nil)")
  }

  /// The third element is [sfCompression] indicating bzip2 support (LXMF 0.9.8+).
  func testGetAnnounceAppDataAdvertisesCompressionSupport() throws {
    let (router, transport) = makeRouter()
    let (_, dest) = try makeIdentityAndRegister(
      router: router, transport: transport,
      displayName: "Bob")

    guard let appData = router.getAnnounceAppData(destinationHash: dest.hash) else {
      XCTFail("Expected non-nil appData")
      return
    }
    // A peer parsing this appData should see compression support
    XCTAssertTrue(
      compressionSupportFromAppData(appData),
      "Announced appData should advertise compression support")
  }

  // MARK: - announce

  /// announce for an unknown destination is a no-op (no crash, no throw).
  func testAnnounceUnknownDestinationIsNoop() {
    let (router, _) = makeRouter()
    let unknown = Data(repeating: 0xCD, count: 16)
    XCTAssertNoThrow(
      try router.announce(destinationHash: unknown),
      "announce for unknown destination must not throw")
  }

  /// announce for a registered destination doesn't throw (Reticulum.shared may be nil in tests).
  func testAnnounceRegisteredDestinationNoThrow() throws {
    let (router, transport) = makeRouter()
    let (_, dest) = try makeIdentityAndRegister(router: router, transport: transport)
    // Reticulum.shared is nil in unit tests, so Destination.announce returns nil,
    // but the call must not throw.
    XCTAssertNoThrow(try router.announce(destinationHash: dest.hash))
  }

  // MARK: - deliveryLinkAvailable

  /// Returns false when no link has been established.
  func testDeliveryLinkAvailableFalseWhenNoLink() throws {
    let (router, transport) = makeRouter()
    let (_, dest) = try makeIdentityAndRegister(router: router, transport: transport)
    XCTAssertFalse(
      router.deliveryLinkAvailable(destinationHash: dest.hash),
      "No link established → should return false")
  }

  /// Returns false for an unregistered destination hash.
  func testDeliveryLinkAvailableFalseForUnknown() {
    let (router, _) = makeRouter()
    let unknown = Data(repeating: 0x11, count: 16)
    XCTAssertFalse(router.deliveryLinkAvailable(destinationHash: unknown))
  }

  // MARK: - getOutboundPropagationCost

  /// Returns nil when no outbound propagation node is configured.
  func testGetOutboundPropagationCostNilWhenNoPNSet() {
    let (router, _) = makeRouter()
    XCTAssertNil(
      router.getOutboundPropagationCost(),
      "Should return nil when outbound propagation node is not set")
  }

  /// Returns nil when outbound PN is set but no app data is cached.
  func testGetOutboundPropagationCostNilWhenNoAppData() {
    let (router, _) = makeRouter()
    let fakePN = Data(repeating: 0x42, count: 16)
    router.setOutboundPropagationNode(fakePN)
    XCTAssertNil(
      router.getOutboundPropagationCost(),
      "Should return nil when PN app data is not cached")
  }
}
