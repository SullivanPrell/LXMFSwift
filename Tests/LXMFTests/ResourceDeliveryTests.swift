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

/// Messages sent as resources: their progress, and cancelling them.
@Suite("Resource delivery")
struct ResourceDeliveryTests {

  /// Too random to compress, so it takes several parts.
  private static let content = SecureRandom.bytes(20_000).base64EncodedString()

  private func message(_ pair: BackchannelPair) throws -> LXMessage {
    LXMessage(
      destination: try pair.outboundB(), source: pair.deliveryA, content: Self.content,
      desiredMethod: .direct)
  }

  /// The wire delivers inside `send`, so the transfer is held after the parts the first request
  /// asks for.
  @Test("Progress moves on from 0.10 with the transfer (LXMessage.py:637-638)")
  func progressFollowsTheTransfer() async throws {
    let pair = try BackchannelPair()
    let requests = Locked(wrappedValue: 0)
    pair.ifaceB.dropOutbound = {
      guard $0.context == .resourceRequest else { return false }
      requests.wrappedValue += 1
      return requests.wrappedValue > 1
    }
    let message = try message(pair)

    try pair.routerA.send(message)
    try await pair.waitUntil { message.progress > 0.10 }

    #expect(message.progress < 0.5)
    #expect(message.state == .sending)
  }

  /// `LXMRouter.py:1957-1965`, `:3094-3097`.
  @Test("Cancelling a message stops its transfer and reports it failed, on a link that stays up")
  func cancelStopsTheTransfer() async throws {
    let pair = try BackchannelPair()
    pair.ifaceB.dropOutbound = { $0.context == .resourceRequest }
    let failures = Locked(wrappedValue: 0)
    let message = try message(pair)
    message.onFailed = { _ in failures.wrappedValue += 1 }
    try pair.routerA.send(message)
    try await pair.waitUntil { pair.ifaceA.sent.contains { $0.context == .resourceAdvertisement } }

    #expect(message.progress == 0.10)

    pair.routerA.cancelOutbound(messageID: try #require(message.messageID))
    try await pair.waitUntil { failures.wrappedValue > 0 }

    #expect(message.state == .cancelled)
    #expect(failures.wrappedValue == 1)
    #expect(pair.ifaceA.sent.contains { $0.context == .resourceInitiatorCancel })
    #expect(!pair.routerA.pendingOutbound.contains { $0 === message })
    #expect(pair.routerA.directLinks[pair.hashB]?.status == .active)
  }
}
