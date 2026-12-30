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
import ReticulumSwift
import Testing

@testable import LXMF

/// The app data a router's destinations carry in a path response.
///
/// A path response is an announce the transport makes itself, so it carries the destination's
/// default app data. A receiver replaces what it knew about the destination with it
/// (`Identity.py:117-124`).
@Suite("Path response app data")
struct PathResponseAppDataTests {

  /// The app data that A learns about `destination` from B by asking for a path.
  private func learned(_ destination: Destination, from pair: BackchannelPair) async throws -> Data?
  {
    pair.transportA.restore(identity: Identity(), forDestination: destination.hash)
    _ = pair.transportA.dropPath(for: destination.hash)
    try pair.transportA.requestPath(for: destination.hash)
    try await pair.waitUntil { pair.transportA.hasPath(to: destination.hash) }
    return pair.transportA.recallAppData(forDestination: destination.hash)
  }

  @Test("A delivery destination with a name answers with its name and stamp cost")
  func namedDelivery() async throws {
    let pair = try BackchannelPair()
    pair.routerB.setDisplayName("Node B", forDestinationHash: pair.hashB)
    _ = pair.routerB.setInboundStampCost(destinationHash: pair.hashB, stampCost: 9)

    let appData = try await learned(pair.deliveryB, from: pair)

    #expect(appData == pair.routerB.getAnnounceAppData(destinationHash: pair.hashB))
    #expect(displayNameFromAppData(appData) == "Node B")
    #expect(stampCostFromAppData(appData) == 9)
  }

  @Test("A delivery destination without a name answers with none (LXMRouter.py:430-433)")
  func unnamedDelivery() async throws {
    let pair = try BackchannelPair()
    #expect(try await learned(pair.deliveryB, from: pair) == nil)
  }

  /// A client that learns its node this way needs the stamp cost to send through it.
  @Test("A propagation node answers with its terms (LXMRouter.py:636)")
  func propagationNode() async throws {
    let pair = try BackchannelPair()
    let directory = NSTemporaryDirectory() + "lxmf_pathresponse_\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: directory) }
    try pair.routerB.enablePropagation(storagePath: directory)
    let node = try #require(pair.routerB.propagationDestination)
    pair.transportB.register(destination: node)

    let appData = try #require(try await learned(node, from: pair))

    #expect(pnStampCostFromAppData(appData) == pair.routerB.propagationStampCost)
  }
}
