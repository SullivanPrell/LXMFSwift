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
// Publicly re-export ReticulumSwift types so callers can write
// `import LXMF` without also importing ReticulumSwift.
@_exported import ReticulumSwift

/// LXMF application name: used for Destination naming.
/// Python: `LXMF.APP_NAME = "lxmf"`
public let appName = "lxmf"

// MARK: - Field identifiers (mirrors LXMF/LXMF.py)

/// Field identifiers carried in a message's field map.
public enum Field: UInt8, Sendable {
  case embeddedLXMs = 0x01
  case telemetry = 0x02
  case telemetryStream = 0x03
  case iconAppearance = 0x04
  case fileAttachments = 0x05
  case image = 0x06
  case audio = 0x07
  case thread = 0x08  // Bytes, full thread ID hash
  case commands = 0x09
  case results = 0x0A
  case group = 0x0B
  case ticket = 0x0C
  case event = 0x0D
  case rnrRefs = 0x0E
  case renderer = 0x0F
  case replyTo = 0x30  // Bytes, full LXMessage.hash
  case replyQuote = 0x31  // Bytes, quoted content in UTF-8 encoding
  case reaction = 0x40  // Dict, see ReactionField indices
  case comment = 0x41  // Dict, see CommentField indices
  case continuation = 0x42  // Dict, see ContinuationField indices
  case customType = 0xFB
  case customData = 0xFC
  case customMeta = 0xFD
  case nonSpecific = 0xFE
  case debug = 0xFF
}

// MARK: - Reaction dict indices (mirrors LXMF.py REACTION_TO / REACTION_CONTENT)

/// Keys of the reaction field's map.
public enum ReactionField: UInt8, Sendable {
  case reactionTo = 0x00  // Python's REACTION_TO: Bytes, full LXMessage.hash
  case reactionContent = 0x01  // Python's REACTION_CONTENT: Bytes, reaction content in UTF-8
}

// MARK: - Comment dict indices (mirrors LXMF.py COMMENT_FOR)

/// Keys of the comment field's map.
public enum CommentField: UInt8, Sendable {
  case commentFor = 0x00  // Python's COMMENT_FOR: Bytes, full LXMessage.hash
}

// MARK: - Continuation dict indices (mirrors LXMF.py CONTINUATION_OF)

/// Keys of the continuation field's map.
public enum ContinuationField: UInt8, Sendable {
  case continuationOf = 0x00  // Python's CONTINUATION_OF: Bytes, full LXMessage.hash
}

// MARK: - Audio mode identifiers

// swift-format-ignore: AlwaysUseLowerCamelCase
/// Codec and mode an audio field was encoded with.
///
/// The `codec2_*` names match the Python constants, not Swift's lowerCamelCase: renaming a case
/// breaks every exhaustive `switch` over this type.
public enum AudioMode: UInt8, Sendable {
  case codec2_450PWB = 0x01  // Python: AM_CODEC2_450PWB
  case codec2_450 = 0x02  // Python: AM_CODEC2_450
  case codec2_700C = 0x03  // Python: AM_CODEC2_700C
  case codec2_1200 = 0x04  // Python: AM_CODEC2_1200
  case codec2_1300 = 0x05  // Python: AM_CODEC2_1300
  case codec2_1400 = 0x06  // Python: AM_CODEC2_1400
  case codec2_1600 = 0x07  // Python: AM_CODEC2_1600
  case codec2_2400 = 0x08  // Python: AM_CODEC2_2400
  case codec2_3200 = 0x09  // Python: AM_CODEC2_3200
  case opusOgg = 0x10
  case opusLBW = 0x11
  case opusMBW = 0x12
  case opusPTT = 0x13
  case opusRTHDX = 0x14
  case opusRTFDX = 0x15
  case opusStandard = 0x16
  case opusHQ = 0x17
  case opusBroadcast = 0x18
  case opusLossless = 0x19
  case custom = 0xFF
}

/// Decode a display name from LXMF announcement `appData`.
///
/// Mirrors Python's `LXMF.display_name_from_app_data()`. For version 0.5.0+
/// msgpack format the first array element is decoded as UTF-8 with null bytes
/// stripped and the result trimmed of whitespace (matching the `.replace("\x00",
/// "").strip()` applied in Python 0.9.9+). For legacy raw-UTF-8 appData the
/// bytes are decoded directly.
///
/// Returns `nil` when `appData` is absent, empty, or cannot be decoded.
public func displayNameFromAppData(_ appData: Data?) -> String? {
  guard let appData, !appData.isEmpty else { return nil }
  // Version 0.5.0+ announce format: msgpack array, first element is display name
  if (appData[0] >= 0x90 && appData[0] <= 0x9F) || appData[0] == 0xDC {
    guard case .array(let items) = (try? ReticulumSwift.MsgPack.decode(appData)),
      let first = items.first
    else { return nil }
    // Accept both bin (.bytes) and str (.string). Python 3 sends bin, Python 2
    // / compatibility-mode senders use the legacy str type.
    let rawBytes: Data
    switch first {
    case .bytes(let b) where !b.isEmpty: rawBytes = b
    case .string(let s) where !s.isEmpty:
      guard let d = s.data(using: .utf8) else { return nil }
      rawBytes = d
    default: return nil
    }
    return String(bytes: rawBytes, encoding: .utf8)?
      .replacingOccurrences(of: "\0", with: "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .nilIfEmpty
  }
  // Original announce format: raw UTF-8 bytes
  return String(bytes: appData, encoding: .utf8)?.nilIfEmpty
}

extension String {
  fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// A finite msgpack number, or `nil` for anything else.
///
/// An integer outside `Int`'s range is `nil` too, which no Python reader rejects: past it, a cost
/// means nothing a stamp search can meet.
func announcedNumber(_ value: MsgPack.Value) -> Double? {
  switch value {
  case .int, .uint: return value.asInt.map(Double.init)
  case .double(let d): return d.isFinite ? d : nil
  default: return nil
  }
}

/// Decode `stamp_cost` from LXMF delivery announcement `appData`.
///
/// The delivery announce is `[display_name, ceil(stamp_cost), supported_functionality,
/// stamp_cost]`. A numeric index 3 is the fractional cost, and index 1 the cost an older sender
/// announces.
///
/// Mirrors Python's `stamp_cost_from_app_data` (LXMF 1.3.0 `LXMF.py:183-199`).
public func stampCostFromAppData(_ appData: Data?) -> Double? {
  guard let appData, !appData.isEmpty else { return nil }
  guard case .array(let items) = (try? ReticulumSwift.MsgPack.decode(appData)),
    items.count >= 2
  else { return nil }
  if items.count > 3, let cost = announcedNumber(items[3]) { return cost }
  return announcedNumber(items[1])
}

/// Whether `appData` is a propagation node announce Python accepts.
///
/// Mirrors Python's `pn_announce_data_is_valid` (LXMF 1.3.2 `LXMF.py:239-274`): seven or more
/// elements, a numeric timebase and limits, a boolean node state, three numeric costs at index 5,
/// a metadata map at index 6 holding `pnMetaImplName` and `pnMetaVersion`, and three numeric
/// costs at index 7 when present.
public func propagationNodeAnnounceDataIsValid(_ appData: Data?) -> Bool {
  guard let appData,
    case .array(let items) = (try? ReticulumSwift.MsgPack.decode(appData)),
    items.count >= 7
  else { return false }
  func costs(_ value: MsgPack.Value) -> Bool {
    guard case .array(let costs) = value, costs.count >= 3 else { return false }
    return costs.prefix(3).allSatisfy { announcedNumber($0) != nil }
  }
  guard announcedNumber(items[1]) != nil, case .bool = items[2],
    announcedNumber(items[3]) != nil, announcedNumber(items[4]) != nil,
    costs(items[5]), case .map(let metadata) = items[6]
  else { return false }
  let keys = Set(
    metadata.compactMap { key, _ -> UInt64? in
      switch key {
      case .uint(let k): return k
      case .int(let k): return UInt64(exactly: k)
      default: return nil
      }
    })
  guard keys.contains(UInt64(pnMetaImplName)), keys.contains(UInt64(pnMetaVersion)) else {
    return false
  }
  return items.count == 7 || costs(items[7])
}

/// Whether auto-compression is advertised in the announce `appData`.
///
/// Mirrors Python's `compression_support_from_app_data`. Defaults to `true`
/// when the appData is absent, empty, or uses the legacy raw-UTF-8 format.
/// For 0.5.0+ msgpack format: returns `true` when the array has fewer than 3
/// elements, when `items[2]` is not an array, or when `items[2]` contains
/// `sfCompression`.
public func compressionSupportFromAppData(_ appData: Data?) -> Bool {
  guard let appData, !appData.isEmpty else { return true }
  let firstByte = appData[appData.startIndex]
  // Version 0.5.0+ announce format: msgpack array
  if (firstByte >= 0x90 && firstByte <= 0x9F) || firstByte == 0xDC {
    guard case .array(let items) = (try? ReticulumSwift.MsgPack.decode(appData)) else {
      return true
    }
    if items.count < 3 { return true }
    guard case .array(let funcs) = items[2] else { return true }
    return funcs.contains { value in
      switch value {
      case .uint(let n): return n == UInt64(sfCompression)
      case .int(let n): return n == Int64(sfCompression)
      default: return false
      }
    }
  }
  // Original (pre-0.5.0) announce format: raw UTF-8, always supported
  return true
}

// MARK: - Supported functionality codes (mirrors LXMF.py SF_* constants)

/// Supported functionality code indicating bzip2 compression support.
/// Python: `SF_COMPRESSION = 0x00`
public let sfCompression: UInt8 = 0x00

// MARK: - Propagation Node metadata keys (mirrors LXMF.py PN_META_* constants)

/// Metadata key holding the propagation-node protocol version.
///
/// Python: `PN_META_VERSION = 0x00`
public let pnMetaVersion: UInt8 = 0x00
/// Metadata key holding the propagation node's name.
///
/// Python: `PN_META_NAME = 0x01`
public let pnMetaName: UInt8 = 0x01
/// Metadata key holding the node's sync stratum.
///
/// Python: `PN_META_SYNC_STRATUM = 0x02`
public let pnMetaSyncStratum: UInt8 = 0x02
/// Metadata key holding the node's sync throttle.
///
/// Python: `PN_META_SYNC_THROTTLE = 0x03`
public let pnMetaSyncThrottle: UInt8 = 0x03
/// Metadata key holding the node's authentication band.
///
/// Python: `PN_META_AUTH_BAND = 0x04`
public let pnMetaAuthBand: UInt8 = 0x04
/// Metadata key holding the node's utilisation pressure.
///
/// Python: `PN_META_UTIL_PRESSURE = 0x05`
public let pnMetaUtilPressure: UInt8 = 0x05
/// Metadata key reserved for node-specific data.
///
/// Python: `PN_META_CUSTOM = 0xFF`
public let pnMetaCustom: UInt8 = 0xFF
/// Metadata key holding the name of the implementation running the node.
///
/// Python: `PN_META_IMPL_NAME = 0xFE` (`LXMF.py:138`).
public let pnMetaImplName: UInt8 = 0xFE

// MARK: - Versions

/// This package's release.
///
/// A propagation node announces it under `pnMetaVersion`.
public let lxmfSwiftVersion = "2.1.0"

/// The LXMF release this package matches.
///
/// It moves only when parity with a new release is verified.
public let lxmfProtocolVersion = "1.3.2"

/// The implementation name a propagation node announces under `pnMetaImplName`.
///
/// Python announces `"lxmd"` (`LXMRouter.py:327`). The field lets a consumer tell one
/// implementation from another, so this package announces its own name and release, as
/// ReticulumSwift does in interface discovery.
public let pnImplementationName = "LXMFSwift"

// MARK: - Message renderer modes (mirrors LXMF.py RENDERER_* constants)

/// Mirrors Python `RENDERER_PLAIN/MICRON/MARKDOWN/BBCODE` constants.
public enum RendererMode: UInt8, Sendable {
  case plain = 0x00  // Python: RENDERER_PLAIN
  case micron = 0x01  // Python: RENDERER_MICRON
  case markdown = 0x02  // Python: RENDERER_MARKDOWN
  case bbCode = 0x03  // Python: RENDERER_BBCODE
}

// MARK: - Propagation node app_data helpers

/// Decode the propagation node's display name from its announce `appData`.
///
/// Mirrors Python's `pn_name_from_app_data(app_data)`. The PN announce format
/// is a msgpack array where `data[6]` is a metadata dict; `pnMetaName` (0x01)
/// holds the node name as UTF-8 bytes.
///
/// Returns `nil` when `appData` is absent, malformed, or the name is not set.
public func pnNameFromAppData(_ appData: Data?) -> String? {
  guard let appData, !appData.isEmpty else { return nil }
  guard propagationNodeAnnounceDataIsValid(appData),
    case .array(let items) = (try? MsgPack.decode(appData)),
    items.count >= 7
  else { return nil }
  return pnName(in: items[6])
}

/// The node name in an announced metadata map, or `nil` when it has none.
func pnName(in metadata: MsgPack.Value?) -> String? {
  guard case .bytes(let name)? = pnMetadataValue(pnMetaName, in: metadata), !name.isEmpty
  else { return nil }
  return String(bytes: name, encoding: .utf8)
}

/// The value under one of the `pnMeta` keys in an announced metadata map.
func pnMetadataValue(_ key: UInt8, in metadata: MsgPack.Value?) -> MsgPack.Value? {
  guard case .map(let pairs)? = metadata else { return nil }
  return pairs.first { $0.0.asInt == Int(key) }?.1
}

/// Decode the propagation node's stamp cost from its announce `appData`.
///
/// Mirrors Python's `pn_stamp_cost_from_app_data` (LXMF 1.3.0 `LXMF.py:229-237`): index 7's
/// fractional cost when present, else index 5's.
///
/// Returns `nil` when `appData` is absent or malformed.
public func pnStampCostFromAppData(_ appData: Data?) -> Double? {
  guard propagationNodeAnnounceDataIsValid(appData),
    let appData, case .array(let items) = (try? MsgPack.decode(appData)),
    case .array(let costs) = items[items.count > 7 ? 7 : 5]
  else { return nil }
  return announcedNumber(costs[0])
}

// MARK: - Propagation node announce

/// The fields of a propagation node's announce, decoded once.
///
/// Python reads these positionally at the peering call site
/// (`LXMF/LXMRouter.py:2367-2373`) as `pn_config[1..6]`. `pnNameFromAppData` and
/// `pnStampCostFromAppData` each re-decode the same array for one field; this type exists for the
/// caller that needs most of them at once, rather than adding a third partial decoder.
struct PropagationNodeAnnounce: Sendable {
  /// `pn_config[1]`: the node's peering timebase.
  let timebase: TimeInterval
  /// `pn_config[2]`: whether the node is currently acting as a propagation
  /// node.
  let isPropagationNode: Bool
  /// `pn_config[3]`: per-transfer limit, in KB.
  let transferLimit: Double?
  /// `pn_config[4]`: per-sync limit, in KB.
  ///
  /// Python falls back to the transfer limit when unset
  /// (`:2029`, `:2044`); that fallback lives at the peering site, not here.
  let syncLimit: Double?
  /// The costs at `pn_config[7]` when present, else at `pn_config[5]`.
  let stampCost: Double
  let stampCostFlexibility: Double
  let peeringCost: Double
  /// `pn_config[6]`: the node metadata map.
  let metadata: MsgPack.Value

  init?(appData: Data?) {
    guard let appData, propagationNodeAnnounceDataIsValid(appData),
      case .array(let items) = (try? MsgPack.decode(appData)), items.count >= 7
    else { return nil }

    func number(_ value: MsgPack.Value) -> Double? {
      switch value {
      case .int(let n): return Double(n)
      case .uint(let n): return Double(n)
      case .double(let d): return d
      default: return nil
      }
    }

    // Python's `int()`, which truncates and refuses inf and NaN (`LXMF.py:239-244`); a value
    // past `Int`'s range rejects the announce.
    func integer(_ value: MsgPack.Value) -> Int? {
      number(value).flatMap { Int(exactly: $0.rounded(.towardZero)) }
    }

    guard let timebase = number(items[1]) else { return nil }
    guard case .bool(let nodeState) = items[2] else { return nil }
    guard case .array(let ceilings) = items[5], ceilings.count >= 3,
      let stampCost = integer(ceilings[0]), let stampCostFlexibility = integer(ceilings[1]),
      let peeringCost = integer(ceilings[2])
    else { return nil }
    // The fractional costs, which LXMF 1.3.0 reads in place of index 5 (`Handlers.py:67-74`).
    var costs = [Double(stampCost), Double(stampCostFlexibility), Double(peeringCost)]
    if items.count > 7, case .array(let fractional) = items[7] {
      costs = fractional.prefix(3).compactMap(announcedNumber)
    }

    self.timebase = timebase
    self.isPropagationNode = nodeState
    self.transferLimit = number(items[3])
    self.syncLimit = number(items[4])
    self.stampCost = costs[0]
    self.stampCostFlexibility = costs[1]
    self.peeringCost = costs[2]
    self.metadata = items[6]
  }
}
