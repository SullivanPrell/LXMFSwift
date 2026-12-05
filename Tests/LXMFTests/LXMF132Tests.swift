//===----------------------------------------------------------------------===//
// Copyright (c) 2026 LXMFSwift contributors.
//
// Licensed under the Reticulum License. See LICENSE in the repository root for
// the full license text, and NOTICE for attribution of the upstream project
// this file is derived from.
//
// SPDX-License-Identifier: LicenseRef-Reticulum
//===----------------------------------------------------------------------===//

import LXMF
import ReticulumSwift
import XCTest

/// LXMF 1.3.2 generates every stamp over the bare material, still accepts a stamp over the
/// pre-1.3.2 expanded workblock (`LXStamper.py:16-21`, upstream cabeb74), and raises the
/// default costs (`LXMRouter.py:45-67`).
final class LXMF132Tests: XCTestCase {

  func testGenerationRoundsAreZeroAndLegacyRoundsAreKept() {
    XCTAssertEqual(LXStamper.defaultExpandRounds, 0)
    XCTAssertEqual(LXStamper.pnExpandRounds, 0)
    XCTAssertEqual(LXStamper.peeringExpandRounds, 0)
    XCTAssertEqual(LXStamper.defaultExpandRoundsLegacy, 3000)
    XCTAssertEqual(LXStamper.pnExpandRoundsLegacy, 1000)
    XCTAssertEqual(LXStamper.peeringExpandRoundsLegacy, 25)
  }

  /// A message packed with the defaults carries a stamp over the bare message ID.
  func testAPackedMessageIsStampedOverTheBareMessageID() throws {
    let message = try makeMessage(stampCost: 8)
    message.deferStamp = false
    try message.pack()
    let id = try XCTUnwrap(message.hash)
    let stamp = try XCTUnwrap(message.stamp)
    XCTAssertTrue(LXStamper.stampValid(stamp: stamp, targetCost: 8, workblock: id))
  }

  /// A stamp from a pre-1.3.2 sender, over the 3000-round workblock, still validates on a
  /// received message, whose own generation rounds are the new default (`LXMessage.py:303`).
  func testALegacyMessageStampStillValidates() throws {
    // Retried until the stamp is invalid over the bare ID, so only the fallback can accept it.
    for _ in 0..<20 {
      let sent = try makeMessage(stampCost: 6)
      sent.stampExpandRounds = LXStamper.defaultExpandRoundsLegacy
      sent.deferStamp = false
      try sent.pack()
      let received = try LXMessage.unpack(try XCTUnwrap(sent.packed))
      let id = try XCTUnwrap(received.hash)
      let stamp = try XCTUnwrap(received.stamp)
      if LXStamper.stampValid(stamp: stamp, targetCost: 6, workblock: id) { continue }

      XCTAssertEqual(received.stampExpandRounds, 0)
      XCTAssertTrue(received.validateStamp(targetCost: 6))
      let legacy = LXStamper.stampWorkblock(
        material: id, expandRounds: LXStamper.defaultExpandRoundsLegacy)
      XCTAssertEqual(received.stampValue, LXStamper.stampValue(workblock: legacy, stamp: stamp))
      return
    }
    XCTFail("every legacy stamp was also valid over the bare message ID")
  }

  func testTheDefaultCostsMatchLXMF132() {
    XCTAssertEqual(LXMRouter.defaultPeeringCost, 23.2)
    XCTAssertEqual(LXMRouter.defaultMaxPeeringCost, 31.5)
    XCTAssertEqual(LXMRouter.defaultPropagationStampCost, 22.5)
    XCTAssertEqual(LXMRouter.linkMaxInactivity, 20 * 60)
  }

  private func makeMessage(stampCost: Double?) throws -> LXMessage {
    let src = try Destination(
      identity: Identity(), direction: .in, kind: .single, appName: "lxmf", aspects: ["delivery"])
    let dst = try Destination(
      identity: Identity(), direction: .in, kind: .single, appName: "lxmf", aspects: ["delivery"])
    return LXMessage(destination: dst, source: src, content: "1.3.2", stampCost: stampCost)
  }
}
