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

/// Propagation packing never falls back to plaintext.
///
/// Python lets a failed `destination.encrypt` raise out of `pack` (`LXMessage.py:445`). The
/// port fell back to the plaintext payload and handed it to the propagation node.
@Suite("Propagation packing never carries plaintext")
struct PropagationEncryptionTests {

  /// A group destination without a key, whose `encrypt` throws.
  private func keylessGroup() throws -> Destination {
    try Destination(
      identity: nil, direction: .out, kind: .group, appName: "lxmpn", aspects: ["delivery"])
  }

  private func source() throws -> Destination {
    try Destination(
      identity: Identity(), direction: .in, kind: .single, appName: "lxmpn",
      aspects: ["delivery"])
  }

  @Test("A propagated message whose encryption fails does not pack")
  func propagatedPackThrows() throws {
    let message = LXMessage(
      destination: try keylessGroup(), source: try source(),
      content: Data("SECRET-PN-BODY".utf8), desiredMethod: .propagated)
    #expect(throws: (any Error).self) { try message.pack() }
    #expect(message.propagationPacked == nil)
  }

  @Test("Another method still packs, with no propagation form")
  func directPackHasNoPlaintextPropagationForm() throws {
    let message = LXMessage(
      destination: try keylessGroup(), source: try source(),
      content: Data("SECRET-PN-BODY".utf8), desiredMethod: .direct)
    try message.pack()
    #expect(message.packed != nil)
    #expect(message.propagationPacked == nil)
  }
}
