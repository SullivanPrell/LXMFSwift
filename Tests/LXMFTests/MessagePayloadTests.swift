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

/// The packed payload, against the bytes LXMF 1.3.2 on RNS 1.6.2 packs.
@Suite("Message payload")
struct MessagePayloadTests {

  private func message(
    content: String = "C", title: String = "T", fields: [Int: Any] = [:],
    method: LXMessage.Method = .direct, stampCost: Double? = nil
  ) throws -> LXMessage {
    let source = try Destination(
      identity: Identity(), direction: .out, kind: .single, appName: "lxmf", aspects: ["delivery"])
    let destination = try Destination(
      identity: Identity(), direction: .out, kind: .single, appName: "lxmf", aspects: ["delivery"])
    let message = LXMessage(
      destination: destination, source: source, content: content, title: title, fields: fields,
      desiredMethod: method, stampCost: stampCost)
    message.timestamp = 1_700_000_000
    message.deferStamp = false
    try message.pack()
    return message
  }

  /// The payload after the two addresses and the signature, in hex.
  private func payload(fields: [Int: Any]) throws -> String {
    try #require(message(fields: fields).packed).dropFirst(16 + 16 + 64).hexString
  }

  private static let head = "94cb41d954fc40000000c40154c40143"

  @Test("A message without fields packs an empty map (LXMessage.py:377)")
  func emptyFields() throws {
    #expect(try payload(fields: [:]) == Self.head + "80")
  }

  @Test("A field value keeps its type")
  func fieldTypes() throws {
    #expect(try payload(fields: [0x0F: "text"]) == Self.head + "810fa474657874")
    #expect(
      try payload(fields: [0x05: [["a.txt", Data([1])] as [Any]]])
        == Self.head + "81059192a5612e747874c40101")
    #expect(try payload(fields: [1: Int64(-5)]) == Self.head + "8101fb")
    #expect(try payload(fields: [1: UInt64(1) << 63]) == Self.head + "8101cf8000000000000000")
    #expect(try payload(fields: [1: Float(1.5)]) == Self.head + "8101cb3ff8000000000000")
    #expect(try payload(fields: [1: NSNull()]) == Self.head + "8101c0")
  }

  @Test("A map field packs as a map, with its keys in one order for every pack")
  func mapField() throws {
    let map: [String: Any] = ["b": Data([2]), "a": 1]
    #expect(try payload(fields: [0x40: map]) == Self.head + "814082a16101a162c40102")
  }

  /// The receiver hashes the payload without its stamp, so both forms need the same key order.
  @Test("A stamped message with a map field keeps its hash and signature")
  func stampedMapField() throws {
    let map = Dictionary(uniqueKeysWithValues: (0..<40).map { ("key\($0)", $0) })
    let sent = try message(fields: [0x40: map], stampCost: 1)
    let received = try LXMessage.unpack(try #require(sent.packed))
    #expect(received.hash == sent.hash)
    #expect(received.fields[0x40] as? [AnyHashable: Any] as NSDictionary? == map as NSDictionary)
  }

  @Test("A received message packs to the same bytes again")
  func repack() throws {
    let fields: [Int: Any] = [0x40: ["a": 1, "b": "text"] as [String: Any]]
    let sent = try message(fields: fields)
    let received = try LXMessage.unpack(try #require(sent.packed))
    #expect(try payload(fields: received.fields) == payload(fields: fields))
  }

  /// `content_size` is taken from the payload that carries the stamp (`LXMessage.py:396-403`).
  @Test(
    "The stamp counts toward the size that picks the method",
    arguments: [
      (nil, 287, LXMessage.Method.opportunistic, LXMessage.Representation.packet),
      (nil, 288, .direct, .packet),
      (nil, 320, .direct, .resource),
      (1, 254, .opportunistic, .packet),
      (1, 255, .direct, .packet),
      (1, 285, .direct, .packet),
      (1, 286, .direct, .resource),
    ] as [(Double?, Int, LXMessage.Method, LXMessage.Representation)])
  func stampCountsTowardSize(
    cost: Double?, length: Int, method: LXMessage.Method, representation: LXMessage.Representation
  ) throws {
    let packed = try message(
      content: String(repeating: "x", count: length), title: "", method: .opportunistic,
      stampCost: cost)
    #expect(packed.method == method)
    #expect(packed.representation == representation)
  }

  @Test("Making a paper message's link or code concludes it (LXMessage.py:615-625)")
  func paperMessageConcludes() throws {
    for make in [{ _ = try $0.asURI() }, { _ = try $0.asQR() }] as [(LXMessage) throws -> Void] {
      let paper = try message(method: .paper)
      let concluded = Locked(wrappedValue: 0)
      paper.onDelivery = { _ in concluded.wrappedValue += 1 }
      try make(paper)
      #expect(paper.progress == 1)
      #expect(concluded.wrappedValue == 1)
    }
  }
}
