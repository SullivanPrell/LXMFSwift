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

/// Loading persisted state keeps what the router learned first.
///
/// The router hears announces from `init` (`LXMRouter.swift` registers its handlers there),
/// but loads its files only when `storagePath` is set. Python reads them inside `__init__`
/// (`LXMRouter.py:340-346`), so nothing is learned before the load.
@Suite("Loading persisted state keeps what the router learned first")
struct PersistedStateMergeTests {

  @Test("A stamp cost and a ticket learned before storagePath survive the load")
  func learnedStateSurvivesLoad() throws {
    let dir = NSTemporaryDirectory() + "lxmf-merge-" + UUID().uuidString
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let dest = Data(repeating: 0xA7, count: 16)
    let now = Date().timeIntervalSince1970
    let oldTicket = Data(repeating: 0x01, count: LXMessage.ticketLength)
    let newTicket = Data(repeating: 0x02, count: LXMessage.ticketLength)

    let earlier = LXMRouter(transport: Transport.unenforced())
    earlier.storagePath = dir
    earlier.setOutboundStampCost(destinationHash: dest, stampCost: 12)
    earlier.rememberTicket(destinationHash: dest, expiry: now + 1_000, ticket: oldTicket)
    earlier.saveAvailableTickets()

    let router = LXMRouter(transport: Transport.unenforced())
    router.setOutboundStampCost(destinationHash: dest, stampCost: 20)
    router.rememberTicket(destinationHash: dest, expiry: now + 2_000, ticket: newTicket)
    router.storagePath = dir

    #expect(router.getOutboundStampCost(destinationHash: dest) == 20)
    #expect(router.getOutboundTicket(destinationHash: dest) == newTicket)
  }
}
