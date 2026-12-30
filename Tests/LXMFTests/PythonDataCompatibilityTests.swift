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

/// Files and announce data that a Python node reads or writes.
@Suite("Python-compatible data")
struct PythonDataCompatibilityTests {

  private func directory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lxmf_\(UUID())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  /// Python keeps `[expires]` for each inbound ticket and reads element 0
  /// (`LXMRouter.py:1258`, `:1309`).
  @Test("An inbound ticket is saved as Python saves it, and the older form still loads")
  func inboundTickets() throws {
    let directory = try directory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("available_tickets")
    let destination = Data(repeating: 0xD1, count: 16)
    let router = LXMRouter(transport: Transport.unstamped())
    router.storagePath = directory.path
    let ticket = try #require(router.generateTicket(destinationHash: destination))
    router.saveAvailableTickets()

    func saved(_ expiry: MsgPack.Value) -> Data {
      MsgPack.encode(
        .map([
          (.string("outbound"), .map([])),
          (
            .string("inbound"),
            .map([(.bytes(destination), .map([(.bytes(ticket.ticket), expiry)]))])
          ),
          (.string("last_deliveries"), .map([])),
        ]))
    }
    #expect(try Data(contentsOf: file) == saved(.array([.double(ticket.expiry)])))

    for form in [MsgPack.Value.array([.double(ticket.expiry)]), .double(ticket.expiry)] {
      try saved(form).write(to: file)
      let restored = LXMRouter(transport: Transport.unstamped())
      restored.storagePath = directory.path
      #expect(restored.getInboundTickets(destinationHash: destination) == [ticket.ticket])
    }
  }

  @Test("A display name loses the line breaks around it, as str.strip() does (LXMF.py:170)")
  func displayNameLineBreaks() {
    let appData = MsgPack.encode(.array([.bytes(Data("\r\n Node \n".utf8)), .nil]))
    #expect(displayNameFromAppData(appData) == "Node")
  }

  /// `os.replace` never leaves the name without a file.
  @Test("Saving a message again never leaves its file missing")
  func savingAgainKeepsTheFile() throws {
    let directory = try directory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let node = try SingleNode()
    let message = try node.enqueueMessage(method: .direct)
    let file = try #require(try message.writeToDirectory(directory))

    let done = Locked(wrappedValue: false)
    let writer = Thread {
      for _ in 0..<500 { _ = try? message.writeToDirectory(directory) }
      done.wrappedValue = true
    }
    writer.start()
    var missing = 0
    while !done.wrappedValue {
      if !FileManager.default.fileExists(atPath: file.path) { missing += 1 }
    }
    #expect(missing == 0)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 1)
  }
}
