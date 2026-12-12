//===----------------------------------------------------------------------===//
// Copyright (c) 2026 LXMFSwift contributors.
//
// Licensed under the Reticulum License. See LICENSE in the repository root for
// the full license text, and NOTICE for attribution of the upstream project
// this file is derived from.
//
// SPDX-License-Identifier: LicenseRef-Reticulum
//===----------------------------------------------------------------------===//

import CoreImage
import Foundation
import ReticulumSwift

/// An LXMF message—the core envelope of the Lightweight Extensible
/// Messaging Format.
///
/// Wire format (mirrors Python's `LXMessage.pack()`):
///   [16 bytes] destination hash
///   [16 bytes] source hash
///   [64 bytes] Ed25519 signature
///   [N bytes]  msgpack([timestamp_f64, title_bytes, content_bytes, fields_dict, stamp?])
///
/// Signature covers: dest_hash + src_hash + msgpack(payload) + SHA256(above).
///
/// `@unchecked Sendable`: an app builds it and the router's link and resource callbacks update
/// it. Its delivery state is read and written under `stateLock`, and its other stored
/// properties are `@Locked`.
public final class LXMessage: @unchecked Sendable {

  // MARK: - State

  /// Delivery state of a message.
  public enum State: UInt8, Sendable {
    case generating = 0x00
    case outbound = 0x01
    case sending = 0x02
    case sent = 0x04
    case delivered = 0x08
    case rejected = 0xFD
    case cancelled = 0xFE
    case failed = 0xFF
  }

  // MARK: - Representation

  /// Wire representation a message was carried in.
  public enum Representation: UInt8, Sendable {
    case unknown = 0x00
    case packet = 0x01
    case resource = 0x02
    /// Python reuses the `PAPER` method constant as a representation
    /// (`LXMessage.py:456`: `self.representation = LXMessage.PAPER`), even though
    /// `representations` lists only the first three. Representation is an internal
    /// routing hint, never a wire field, so mirroring the value is safe.
    case paper = 0x05
  }

  // MARK: - Delivery method

  /// Route a message is delivered over.
  public enum Method: UInt8, Sendable {
    case unknown = 0x00
    case opportunistic = 0x01
    case direct = 0x02
    case propagated = 0x03
    case paper = 0x05
  }

  // MARK: - Unverified reasons

  /// Why a message's signature could not be verified.
  public enum UnverifiedReason: UInt8, Sendable {
    case sourceUnknown = 0x01
    case signatureInvalid = 0x02
  }

  // MARK: - Wire-format sizes (matching Python constants)

  /// 16 bytes—truncated-hash length.
  public static let destinationLength = 16
  /// 64 bytes—Ed25519 signature length.
  public static let signatureLength = 64
  /// 16 bytes—ticket length (same as destination hash).
  public static let ticketLength = 16
  /// 8 bytes—f64 timestamp in msgpack payload.
  public static let timestampSize = 8
  /// 8 bytes—msgpack array/map framing overhead per message.
  public static let structOverhead = 8
  /// Total per-message overhead: 2×dest + sig + timestamp + struct.
  public static let lxmfOverhead =
    2 * destinationLength + signatureLength + timestampSize + structOverhead

  /// The most data one encrypted packet carries: RNS's encrypted MDU, 383 bytes at the default
  /// MTU.
  ///
  /// It carries no allowance for the timestamp, which sits inside the payload it bounds.
  ///
  /// Python: `ENCRYPTED_PACKET_MDU = RNS.Packet.ENCRYPTED_MDU` (`LXMessage.py:68`).
  public static let encryptedPacketMDU = Packet.encryptedMdu
  /// The most content a message sent as one opportunistic packet carries, 287 bytes by default.
  ///
  /// The packet omits the destination hash, which its header carries, so that length comes
  /// back. Python: `ENCRYPTED_PACKET_MAX_CONTENT` (`LXMessage.py:79`).
  public static let encryptedPacketMaxContent =
    encryptedPacketMDU - lxmfOverhead + destinationLength
  /// The most data one link packet carries.
  ///
  /// Python: `LINK_PACKET_MDU = RNS.Link.MDU` (`LXMessage.py:84`).
  public static let linkPacketMDU = Constants.linkMdu
  /// The most content a message sent as one link packet carries, 319 bytes by default.
  ///
  /// Python: `LINK_PACKET_MAX_CONTENT` (`LXMessage.py:90`).
  public static let linkPacketMaxContent = linkPacketMDU - lxmfOverhead

  // MARK: - Properties

  /// Destination hash the message is addressed to.
  @Locked public var destinationHash: Data
  /// Destination hash the message was sent from.
  @Locked public var sourceHash: Data

  /// The Destination the message was sent from (outbound) or implied by
  /// `sourceHash` (inbound).
  ///
  /// May be nil for received messages whose
  /// source identity is not locally known.
  @Locked public private(set) var destination: Destination?
  /// Source destination, when the sender is known locally.
  @Locked public private(set) var source: Destination?

  /// Message title bytes.
  @Locked public var title: Data
  /// Message content bytes.
  @Locked public var content: Data
  /// Field map carried alongside the title and content.
  @Locked public var fields: [Int: Any]

  /// Unix timestamp, in seconds, the message was stamped with.
  @Locked public var timestamp: TimeInterval?
  /// Message hash, set once the message is packed.
  @Locked public private(set) var hash: Data?
  /// Message identifier, set once the message is packed.
  @Locked public private(set) var messageID: Data?
  /// Sender signature, set once the message is packed.
  @Locked public private(set) var signature: Data?
  /// Packed wire bytes, set once the message is packed.
  @Locked public private(set) var packed: Data?

  /// Propagation-node wire format: msgpack([timestamp_f64, [lxmf_bytes]]).
  ///
  /// Matches Python's `LXMessage.propagation_packed`.
  /// Set by `pack()` alongside `packed`.
  @Locked public private(set) var propagationPacked: Data?

  /// Paper-delivery wire format: `packed[:16] + destination.encrypt(packed[16:])`.
  ///
  /// Matches Python's `LXMessage.paper_packed` (`LXMessage.py:449-451`).
  ///
  /// Set by `pack()` when `desiredMethod == .paper`, and it is this—never `packed`—that
  /// `asURI()` and `asQR()` encode. The destination hash stays in the clear
  /// because it is how the message is addressed; everything after it is encrypted to
  /// the destination identity, so a printed or photographed paper message is readable
  /// only by the addressee (`bugs/026`).
  @Locked public private(set) var paperPacked: Data?

  /// Proof-of-work stamp (32 bytes).
  ///
  /// Set by `pack()` when `stampCost != nil`.
  /// Appended as index 4 of the msgpack payload array (after fields).
  /// Matches Python `LXMessage.stamp`.
  @Locked public private(set) var stamp: Data?

  /// Target stamp difficulty: minimum leading zero bits in SHA256(workblock+stamp).
  /// nil means no stamp is required/generated.
  @Locked public var stampCost: Double?

  /// HKDF expand rounds for the workblock this message's stamp is generated over.
  ///
  /// Defaults to `LXStamper.defaultExpandRounds`. Validation doesn't read it: it tries the bare
  /// message ID, then `LXStamper.defaultExpandRoundsLegacy`, as Python does.
  @Locked public var stampExpandRounds: Int = LXStamper.defaultExpandRounds

  /// True if the stamp has been validated against `stampCost`.
  @Locked public private(set) var stampValid: Bool = false
  /// Leading zero bit count of the stamp (its "value").
  ///
  /// Set by `validateStamp`.
  @Locked public private(set) var stampValue: Double?

  /// Delivery state, and the one place a change to it is announced.
  ///
  /// A computed property over a locked store rather than a plain stored one. Two reasons, and
  /// the second was found the hard way:
  ///
  /// 1. Every transition must reach ``onStateChange`` no matter which of the dozen-plus
  ///    assignment sites made it, so a transition added later cannot silently go unreported.
  ///    Hanging that off the property is the seam; wiring each site is what produced
  ///    `bugs/013`.
  /// 2. `state` is genuinely written from more than one thread—the packet receipt's timeout
  ///    callback fires on a background queue while `LXMRouter`'s four-second job loop can be
  ///    in `processOutbound` on another. A `didSet` observer holds an exclusive-access window
  ///    on the property for the whole duration of the observer body, so that pre-existing race
  ///    became a hard trap (`SIGTRAP`, caught by the full LXMF suite while the same test passed
  ///    in isolation). The lock removes both the trap and the race that was always there.
  ///
  /// The callback fires **outside** the lock: it re-enters application code, which is free to
  /// read this message's state.
  public var state: State {
    get {
      stateLock.lock()
      defer { stateLock.unlock() }
      return unsafeState
    }
    set { _ = transition(to: newValue) }
  }

  /// Set `state` and report whether it changed, as one atomic step.
  ///
  /// Two callers racing to the same state see exactly one `true`. A message whose state is in
  /// `kept` is left unchanged.
  @discardableResult
  func transition(to newValue: State, unlessIn kept: Set<State> = []) -> Bool {
    stateLock.lock()
    guard !kept.contains(unsafeState) else {
      stateLock.unlock()
      return false
    }
    let changed = unsafeState != newValue
    unsafeState = newValue
    let notify = changed ? onStateChange : nil
    stateLock.unlock()
    notify?(self)
    return changed
  }
  private var unsafeState: State = .generating
  private let stateLock = NSLock()

  private func locked<T>(_ body: () -> T) -> T {
    stateLock.lock()
    defer { stateLock.unlock() }
    return body()
  }

  /// Route the message was delivered over.
  @Locked public var method: Method = .unknown
  /// Wire representation the message was carried in.
  @Locked public var representation: Representation = .unknown
  /// Route the sender asked for, when one was set.
  @Locked public var desiredMethod: Method?

  /// Whether the message was received rather than composed.
  @Locked public var incoming: Bool = false
  /// Whether the sender signature verified.
  @Locked public var signatureValidated: Bool = false
  /// Why the signature could not be verified, when it was not.
  @Locked public var unverifiedReason: UnverifiedReason?
  /// Whether the transport leg was encrypted.
  @Locked public var transportEncrypted: Bool = false

  /// Human-readable description of the transport encryption in use.
  ///
  /// Mirrors Python's `LXMessage.transport_encryption` string attribute.
  /// Possible values: `"Curve25519"`, `"AES-256"`, `"Unencrypted"`, or `nil`.
  @Locked public var transportEncryptionDescription: String?

  // MARK: - Encryption description constants (mirrors Python class attrs)

  /// Description used for Curve25519-encrypted messages.
  ///
  /// Python: `LXMessage.ENCRYPTION_DESCRIPTION_EC = "Curve25519"`
  public static let encryptionDescriptionEC = "Curve25519"
  /// Description used for messages to a group destination, which RNS encrypts with AES-256.
  ///
  /// Python: `LXMessage.ENCRYPTION_DESCRIPTION_AES = "AES-256"` (`LXMessage.py:98`).
  public static let encryptionDescriptionAES = "AES-256"
  /// Description used for unencrypted messages.
  ///
  /// Python: `LXMessage.ENCRYPTION_DESCRIPTION_UNENCRYPTED = "Unencrypted"`
  public static let encryptionDescriptionUnencrypted = "Unencrypted"

  // MARK: - Ticket constants (mirrors Python class attrs)
  // Note: ticketLength = 16 is already defined above with the wire-format constants.

  /// Default ticket validity period: 21 days in seconds.
  /// Python: `LXMessage.TICKET_EXPIRY = 21*24*60*60`
  public static let ticketExpiry: TimeInterval = 21 * 24 * 60 * 60

  /// Grace period beyond expiry: 5 days in seconds.
  /// Python: `LXMessage.TICKET_GRACE = 5*24*60*60`
  public static let ticketGrace: TimeInterval = 5 * 24 * 60 * 60

  /// Minimum validity remaining before ticket auto-renews: 14 days in seconds.
  /// Python: `LXMessage.TICKET_RENEW = 14*24*60*60`
  public static let ticketRenew: TimeInterval = 14 * 24 * 60 * 60

  /// Minimum interval between ticket deliveries to the same peer: 1 day in seconds.
  /// Python: `LXMessage.TICKET_INTERVAL = 1*24*60*60`
  public static let ticketInterval: TimeInterval = 1 * 24 * 60 * 60

  /// Stamp value assigned when a ticket is used instead of proof-of-work: 256 (0x100).
  /// Python: `LXMessage.COST_TICKET = 0x100`
  public static let costTicket: Double = 0x100

  /// Delivery attempts made so far.
  @Locked public var deliveryAttempts: Int = 0
  /// Unix timestamp of the next delivery attempt.
  ///
  /// The announce handlers write it from the announce thread (`Handlers.py:26`, `:48`).
  public var nextDeliveryAttempt: TimeInterval {
    get { locked { unsafeNextDeliveryAttempt } }
    set { locked { unsafeNextDeliveryAttempt = newValue } }
  }
  /// Whether the last opportunistic attempt went out on a known path.
  ///
  /// The router rediscovers a path only after an attempt was sent on it.
  ///
  /// Python: `LXMessage.sent_on_path` (`LXMessage.py:181`).
  @Locked public var sentOnPath = false
  /// Whether the next attempt waits on a requested path, and goes as soon as the path arrives.
  ///
  /// The announce handlers read it from the announce thread (`Handlers.py:25`, `:47`).
  ///
  /// Python: `LXMessage.awaiting_path` (`LXMessage.py:182`).
  public var awaitingPath: Bool {
    get { locked { unsafeAwaitingPath } }
    set { locked { unsafeAwaitingPath = newValue } }
  }
  private var unsafeNextDeliveryAttempt: TimeInterval = 0
  private var unsafeAwaitingPath = false
  /// This message's own attempt limit, which the router sets from the round trip; `nil` means
  /// `LXMRouter.maxDeliveryAttempts`.
  ///
  /// Python: `LXMessage.max_delivery_attempts` (`LXMessage.py:183`).
  @Locked public var maxDeliveryAttempts: Int?
  /// The least timeout an opportunistic attempt's receipt gets, set when the round trip is long
  /// enough to need one; `nil` leaves the transport's timeout.
  ///
  /// Python: `LXMessage.receipt_timeout` (LXMF 1.2.1 `LXMessage.py:195`).
  @Locked public var receiptTimeout: TimeInterval?
  /// Whether the router's last attempt went out on a slow path.
  ///
  /// The outbound pass writes it and a receipt callback reads it, on different threads.
  ///
  /// Python: `LXMessage.sent_on_slow_path` (LXMF 1.2.1 `LXMRouter.py:2887`, `:2926`, `:3005`).
  public var sentOnSlowPath: Bool {
    get { locked { unsafeSentOnSlowPath } }
    set { locked { unsafeSentOnSlowPath = newValue } }
  }
  private var unsafeSentOnSlowPath = false
  /// Whether the router has re-requested the path after a link that never activated.
  ///
  /// Python sets the attribute `path_request_retried` on the message (`LXMRouter.py:2890-2893`).
  @Locked var pathRequestRetried = false
  /// Delivery progress, from zero to one.
  @Locked public var progress: Double = 0

  /// An outbound ticket (`ticketLength` bytes) received from the destination router.
  ///
  /// When set and valid, `pack()` uses it to generate a cheap ticket-based stamp
  /// (`truncatedHash(ticket + messageID)`) instead of a full proof-of-work stamp.
  ///
  /// Mirrors Python's `LXMessage.outbound_ticket`.
  @Locked public var outboundTicket: Data?

  /// The propagation stamp cost this message was last stamped for.
  ///
  /// Python's `propagation_target_cost` (`LXMessage.py:162`, `:354`).
  @Locked public internal(set) var propagationTargetCost: Double?

  /// Whether `pack()` leaves the stamp out, for the router to add off the caller's thread.
  ///
  /// `LXMRouter.send(_:)` clears it when an outbound ticket applies or no stamp is required.
  ///
  /// Mirrors Python's `LXMessage.defer_stamp` (`LXMessage.py:163`).
  @Locked public var deferStamp = true

  /// Whether the router generates a propagated message's propagation stamp off the caller's
  /// thread.
  ///
  /// Mirrors Python's `LXMessage.defer_propagation_stamp` (`LXMessage.py:164`).
  @Locked public var deferPropagationStamp = true

  /// Whether the router failed or cancelled this message while generating a deferred stamp.
  ///
  /// Mirrors the attribute Python's `process_deferred_stamps` sets (`LXMRouter.py:2667`).
  @Locked public internal(set) var stampGenerationFailed = false

  /// When `true`, the sending `LXMRouter` generates an inbound ticket and
  /// include it in `fields[Field.ticket]` before packing, allowing the recipient
  /// to reply without spending proof-of-work compute.
  ///
  /// Mirrors Python's `LXMessage.include_ticket` init parameter.
  @Locked public var includeTicket: Bool = false

  /// Instance-level cache for the propagation-node PoW stamp.
  ///
  /// Must live in the class body (not an extension) since Swift extensions cannot
  /// hold stored properties. Using a static cache keyed by ObjectIdentifier was
  /// unsafe because Swift reuses memory addresses for newly allocated objects,
  /// causing stale cache hits after an earlier message at the same address was
  /// deallocated.
  @Locked private(set) var propagationStamp: Data?

  /// Whether to auto-compress the resource when sending via RNS.Resource.
  ///
  /// Mirrors Python's `LXMessage.auto_compress`.
  @Locked public var autoCompress: Bool = true

  /// Whether this message originated from a source identity that is currently
  /// on the local blackhole list.
  ///
  /// Set during `unpack(_:)` after the source
  /// identity is recalled. The router drops blackholed messages before
  /// delivering them to the application.
  /// Mirrors Python's `LXMessage.source_blackholed`.
  @Locked public var sourceBlackholed: Bool = false

  /// The delivery receipt for a DIRECT packet-representation send, once one exists.
  ///
  /// Python keeps this in a local and attaches its callbacks (`LXMessage.py:479-483`); it is
  /// held here so an application can read the true transport state—round-trip time, timeout
  /// instant, whether a proof arrived—instead of inferring delivery from the fact that
  /// `send()` returned. That inference was `bugs/014`.
  @Locked public var deliveryReceipt: PacketReceipt?

  /// Fires when the message is delivered.
  @Locked public var onDelivery: (@Sendable (LXMessage) -> Void)?
  /// Fires when delivery fails for good.
  @Locked public var onFailed: (@Sendable (LXMessage) -> Void)?

  /// Fires on every change of ``state``, from wherever the change was made.
  ///
  /// `onDelivery` reports one terminal outcome; an application that shows progress needs the
  /// transitions in between. Delivery is proof-gated (`bugs/014`), so a message dwells in
  /// `.sending` for as long as the network takes and can drop back to `.outbound` on a
  /// timeout—real states a user should see, which only this callback reports between send and
  /// delivery.
  ///
  /// Deliberately hung off the ``state`` property itself rather than called from each site that
  /// assigns one. There are more than a dozen such sites across four delivery methods, and
  /// wiring them individually is the shape that produced `bugs/013`: a transition added later
  /// would silently not be reported. Here a new one cannot escape.
  ///
  /// Set it before handing the message to the router. Fired outside `state`'s lock, on whichever
  /// thread made the change—an application that touches its UI must hop to the main queue.
  @Locked public var onStateChange: (@Sendable (LXMessage) -> Void)?

  // MARK: - Init (outbound)

  /// Creates a message from `source` to `destination`.
  public init(
    destination: Destination,
    source: Destination,
    content: Data = Data(),
    title: Data = Data(),
    fields: [Int: Any] = [:],
    desiredMethod: Method? = nil,
    stampCost: Double? = nil,
    stampExpandRounds: Int = LXStamper.defaultExpandRounds
  ) {
    self.destination = destination
    self.destinationHash = destination.hash
    self.source = source
    self.sourceHash = source.hash
    self.content = content
    self.title = title
    self.fields = fields
    self.desiredMethod = desiredMethod
    self.stampCost = stampCost
    self.stampExpandRounds = stampExpandRounds
  }

  /// Creates a message with string content and title.
  public convenience init(
    destination: Destination,
    source: Destination,
    content: String,
    title: String = "",
    fields: [Int: Any] = [:],
    desiredMethod: Method? = nil,
    stampCost: Double? = nil,
    stampExpandRounds: Int = LXStamper.defaultExpandRounds
  ) {
    self.init(
      destination: destination,
      source: source,
      content: Data(content.utf8),
      title: Data(title.utf8),
      fields: fields,
      desiredMethod: desiredMethod,
      stampCost: stampCost,
      stampExpandRounds: stampExpandRounds
    )
  }

  // MARK: - String convenience

  /// Content decoded as UTF-8, or `nil` when it is not valid UTF-8.
  public var contentAsString: String? { String(bytes: content, encoding: .utf8) }
  /// Title decoded as UTF-8, or `nil` when it is not valid UTF-8.
  public var titleAsString: String? { String(bytes: title, encoding: .utf8) }

  // MARK: - Packing (outbound)

  /// Pack the message into wire bytes.
  ///
  /// Sets `self.packed`, `self.hash`,
  /// `self.signature`, and selects `self.method`/`self.representation`.
  /// Mirrors Python's `LXMessage.pack()`.
  public func pack() throws {
    guard let source = source, let destination = destination else {
      throw LXMessageError.missingIdentity
    }
    guard let srcIdentity = source.identity, srcIdentity.hasPrivateKey else {
      throw LXMessageError.missingPrivateKey
    }

    let ts = timestamp ?? Date().timeIntervalSince1970
    if timestamp == nil { self.timestamp = ts }

    // Hash is computed from the 4-element payload (BEFORE stamp is appended).
    // Matches Python: hash covers [timestamp, title, content, fields] only.
    let corePayload = buildPayload(timestamp: ts, stamp: nil)

    var hashedPart = Data()
    hashedPart.append(destination.hash)
    hashedPart.append(source.hash)
    hashedPart.append(corePayload)

    let msgHash = Hashes.fullHash(hashedPart)
    // A repack yields the same hash, and other threads read it while the router repacks.
    if hash != msgHash {
      self.hash = msgHash
      self.messageID = msgHash
    }

    // Generate stamp after hash is known, unless the router defers it (`LXMessage.py:376`).
    // Priority: outbound ticket (cheap truncated-hash) > PoW stamp.
    // Mirrors Python's LXMessage.get_stamp():
    //   if outbound_ticket valid → truncated_hash(ticket + message_id)
    //   elif stamp_cost set      → LXStamper.generate_stamp(message_id, stamp_cost)
    if !deferStamp, let ticket = outboundTicket, ticket.count == LXMessage.ticketLength {
      // Ticket-based stamp: truncatedHash(ticket ++ messageID)—16 bytes.
      self.stamp = Hashes.truncatedHash(ticket + msgHash)
      self.stampValue = LXMessage.costTicket
    } else if !deferStamp, let cost = stampCost {
      // A cancelled message stops the search, as `LXStamper.cancel_work` does.
      self.stamp =
        LXStamper.generateStamp(
          material: msgHash, targetCost: cost, expandRounds: stampExpandRounds,
          isCancelled: { self.state == .cancelled })?.stamp
    }

    var signedPart = hashedPart
    signedPart.append(msgHash)
    let signature = try srcIdentity.sign(signedPart)
    self.signature = signature
    self.signatureValidated = true

    // Wire payload includes stamp as fifth element if present.
    let wirePayload = buildPayload(timestamp: ts, stamp: self.stamp)

    var wire = Data()
    wire.append(destination.hash)
    wire.append(source.hash)
    wire.append(signature)
    wire.append(wirePayload)
    self.packed = wire

    // Propagation-node wire format: msgpack([timestamp, [dest_hash + encrypt(payload) + stamp]])
    // Python: lxmf_data = packed[:DEST_LEN] + destination.encrypt(packed[DEST_LEN:])
    //         if propagation_stamp: lxmf_data += propagation_stamp
    //         propagation_packed = msgpack([time.time(), [lxmf_data]])
    let destLen = LXMessage.destinationLength
    let payloadToEncrypt = Data(wire.dropFirst(destLen))
    // The form is built for every method, so a failed encryption leaves none rather than a
    // plaintext one, and raises only when propagation is the desired method, as Python's does.
    do {
      var lxmfData = destination.hash + (try destination.encrypt(payloadToEncrypt))
      if let stamp = propagationStamp { lxmfData += stamp }
      self.propagationPacked = MsgPack.encode(
        .array([
          .double(ts),
          .array([.bytes(lxmfData)]),
        ]))
    } catch {
      self.propagationPacked = nil
      if desiredMethod == .propagated { throw error }
    }

    // Paper-delivery wire format. Python: `LXMessage.py:446-458`
    //   encrypted_data = destination.encrypt(packed[DESTINATION_LENGTH:])
    //   paper_packed   = packed[:DESTINATION_LENGTH] + encrypted_data
    //   raise TypeError if len(paper_packed) > PAPER_MDU
    //
    // Encryption here is not an optimisation—it is the whole point of the paper
    // representation, which crosses a channel the sender does not control, so a failure
    // to encrypt raises (`bugs/026`).
    if desiredMethod == .paper {
      let paperCiphertext = try destination.encrypt(payloadToEncrypt)
      let paper = destination.hash + paperCiphertext
      guard paper.count <= LXMessage.paperMDU else {
        throw LXMessageError.paperMDUExceeded(size: paper.count, limit: LXMessage.paperMDU)
      }
      self.paperPacked = paper
    }

    selectMethod(
      contentSize: corePayload.count - LXMessage.timestampSize - LXMessage.structOverhead)
  }

  private func buildPayload(timestamp: TimeInterval, stamp: Data? = nil) -> Data {
    var arr: [MsgPack.Value] = [
      .double(timestamp),
      .bytes(title),
      .bytes(content),
    ]
    if fields.isEmpty {
      arr.append(.nil)
    } else {
      var pairs: [(MsgPack.Value, MsgPack.Value)] = []
      for (k, v) in fields { pairs.append((.int(Int64(k)), msgpackValue(v))) }
      arr.append(.map(pairs))
    }
    if let s = stamp {
      arr.append(.bytes(s))
    }
    return MsgPack.encode(.array(arr))
  }

  private func msgpackValue(_ v: Any) -> MsgPack.Value {
    switch v {
    case let d as Data: return .bytes(d)
    case let s as String: return .bytes(Data(s.utf8))
    case let i as Int: return .int(Int64(i))
    case let b as Bool: return .bool(b)
    case let d as Double: return .double(d)
    case let arr as [Any]: return .array(arr.map { msgpackValue($0) })
    case let value as MsgPack.Value: return value
    default: return .nil
    }
  }

  // MARK: - Field decoding (inbound)

  /// Convert a decoded msgpack map (payload element index 3) into the
  /// `[Int: Any]` representation used by `fields`.
  ///
  /// Inverse of the pack-side
  /// encoding in `buildPayload` (`(.int(Int64(k)), msgpackValue(v))`). Keys
  /// that aren't integers are skipped; values are decoded recursively.
  private static func decodeFields(_ pairs: [(MsgPack.Value, MsgPack.Value)]) -> [Int: Any] {
    var result: [Int: Any] = [:]
    for (key, value) in pairs {
      guard let k = decodeFieldKey(key) else { continue }
      result[k] = decodeFieldValue(value)
    }
    return result
  }

  /// Field keys are LXMF field IDs (`Field` raw values), packed as msgpack
  /// ints.
  ///
  /// Small positive ints decode as `.uint`, so both cases are handled.
  private static func decodeFieldKey(_ v: MsgPack.Value) -> Int? {
    switch v {
    case .int(let n): return Int(exactly: n)
    case .uint(let n): return Int(exactly: n)
    default: return nil
    }
  }

  /// Recursively convert a decoded msgpack value into the loosely typed `Any`
  /// representation that field values use: `Data` for byte blobs, `Int`,
  /// `Bool`, `Double`, `String`, nested `[Any]` arrays (file attachments,
  /// tickets, etc.), `[AnyHashable: Any]` maps (reactions, comments), and the
  /// `MsgPack.Value` itself for an ext value.
  private static func decodeFieldValue(_ v: MsgPack.Value) -> Any {
    switch v {
    case .nil: return NSNull()
    case .bool(let b): return b
    case .int(let n): return Int(n)
    case .uint(let n):
      if let i = Int(exactly: n) { return i }
      return n
    case .double(let d): return d
    case .string(let s): return s
    case .bytes(let b): return b
    case .array(let xs): return xs.map { decodeFieldValue($0) }
    case .map(let ps):
      var dict: [AnyHashable: Any] = [:]
      for (k, val) in ps {
        if let hk = decodeFieldMapKey(k) {
          dict[hk] = decodeFieldValue(val)
        }
      }
      return dict
    case .ext: return v
    }
  }

  /// Convert a decoded msgpack value into a hashable key for nested field
  /// maps.
  ///
  /// Skips array/map/nil keys, which LXMF never uses as map keys.
  private static func decodeFieldMapKey(_ v: MsgPack.Value) -> AnyHashable? {
    switch v {
    case .int(let n): return Int(n)
    case .uint(let n):
      if let i = Int(exactly: n) { return i }
      return n
    case .string(let s): return s
    case .bytes(let b): return b
    case .bool(let b): return b
    case .double(let d): return d
    default: return nil
    }
  }

  private func selectMethod(contentSize: Int) {
    let encryptedPacketMaxContent = LXMessage.encryptedPacketMaxContent
    let linkPacketMaxContent = LXMessage.linkPacketMaxContent

    let method = desiredMethod ?? .direct
    switch method {
    case .opportunistic:
      if contentSize <= encryptedPacketMaxContent {
        self.method = .opportunistic
        self.representation = .packet
      } else {
        self.method = .direct
        self.representation = contentSize <= linkPacketMaxContent ? .packet : .resource
      }
    case .direct:
      self.method = .direct
      self.representation = contentSize <= linkPacketMaxContent ? .packet : .resource
    case .propagated:
      self.method = .propagated
      selectPropagatedRepresentation()
    case .paper:
      // Python: `LXMessage.py:455-456`. The size check happened in pack(), which
      // throws rather than falling through to another method.
      self.method = .paper
      self.representation = .paper
    default:
      self.method = .direct
      self.representation = contentSize <= linkPacketMaxContent ? .packet : .resource
    }
  }

  /// A propagation container that fits one link packet goes as one (`LXMessage.py:452-459`).
  private func selectPropagatedRepresentation() {
    let size = propagationPacked?.count ?? .max
    representation = size <= LXMessage.linkPacketMaxContent ? .packet : .resource
  }

  // MARK: - Unpacking (inbound)

  /// Failures raised by message packing and unpacking.
  public enum LXMessageError: Error, Sendable {
    case malformed
    case missingIdentity
    case missingPrivateKey
    case signatureInvalid
    case unknownSource
    /// Thrown by `asURI()` when `desiredMethod != .paper`.
    case notPaperMethod
    /// Thrown when packing fails unexpectedly.
    case packingFailed
    /// Thrown by `fromURI(_:destination:)` or `ingestLXMURI(_:)` for malformed/wrong-scheme URIs.
    case invalidURI
    /// Thrown by `pack()` when the encrypted paper form exceeds `paperMDU`, so no URI
    /// is produced that would silently fail to fit in a QR code.
    /// Python: `TypeError` at `LXMessage.py:457-458`.
    case paperMDUExceeded(size: Int, limit: Int)
    /// Thrown when a paper payload cannot be decrypted with the supplied delivery
    /// destination—a URI addressed elsewhere, or a corrupted scan.
    case paperDecryptionFailed
    /// Thrown by `LXMRouter.ingestLXMURI(_:)` when the paper message is addressed to a
    /// destination this router does not host, so it cannot be read here.
    case noMatchingDeliveryDestination
  }

  /// Unpack a received wire blob into an LXMessage.
  ///
  /// Does NOT verify the
  /// signature—call `validateSignature(knownIdentity:)` afterwards.
  public static func unpack(_ data: Data) throws -> LXMessage {
    let hlen = destinationLength
    let slen = signatureLength
    let minLen = hlen + hlen + slen + 1
    guard data.count >= minLen else { throw LXMessageError.malformed }

    var cursor = data.startIndex
    let destHash = data[cursor..<cursor + hlen]
    cursor += hlen
    let srcHash = data[cursor..<cursor + hlen]
    cursor += hlen
    let sig = data[cursor..<cursor + slen]
    cursor += slen
    let payload = data[cursor...]

    guard case .array(let parts) = try MsgPack.decode(Data(payload)),
      parts.count >= 3
    else {
      throw LXMessageError.malformed
    }

    let ts: TimeInterval = {
      switch parts[0] {
      case .double(let d): return d
      case .uint(let n): return TimeInterval(n)
      case .int(let n): return TimeInterval(n)
      default: return 0
      }
    }()
    let title: Data = {
      if case .bytes(let b) = parts[1] { return b }
      return Data()
    }()
    let content: Data = {
      if case .bytes(let b) = parts[2] { return b }
      return Data()
    }()

    // Extract stamp from the fifth element if present. The message hash is computed
    // from only the first 4 elements (matches Python's unpack_from_bytes).
    let extractedStamp: Data? = {
      if parts.count >= 5, case .bytes(let b) = parts[4] { return b }
      return nil
    }()

    // Re-encode only the 4-element core payload for hash computation.
    let corePayload: Data
    if parts.count >= 5 {
      corePayload = MsgPack.encode(.array(Array(parts.prefix(4))))
    } else {
      corePayload = Data(payload)
    }

    let msg = LXMessage(
      destinationHash: Data(destHash),
      sourceHash: Data(srcHash),
      content: content,
      title: title
    )
    msg.timestamp = ts
    msg.signature = Data(sig)
    msg.stamp = extractedStamp
    msg.packed = Data(data)
    msg.incoming = true

    // Decode the fields dictionary (msgpack payload element index 3).
    // Python's `unpack_from_bytes` assigns `fields = unpacked_payload[3]`.
    // The inbound init defaults `fields` to empty, so without this every
    // received message would silently lose all of its fields—attachments,
    // telemetry, tickets, reactions, replies, commands, and the renderer
    // hint. Inverse of the pack-side encoding in `buildPayload`
    // (`(.int(Int64(k)), msgpackValue(v))`).
    if parts.count >= 4, case .map(let fieldPairs) = parts[3] {
      msg.fields = LXMessage.decodeFields(fieldPairs)
    }

    var hashedPart = Data()
    hashedPart.append(Data(destHash))
    hashedPart.append(Data(srcHash))
    hashedPart.append(corePayload)
    msg.hash = Hashes.fullHash(hashedPart)
    msg.messageID = msg.hash

    // Determine whether the source identity is currently blackholed.
    // Mirrors Python's `unpack_from_bytes` blackhole check (commit 2ac2b10).
    // `srcHash` is the sender's lxmf.delivery destination hash. The
    // underlying Identity is recalled from it and its hash checked against the
    // blackhole list.
    // When `Reticulum.shared` is not initialised (test harness), or when
    // the source identity cannot be recalled, default to `false`.
    if let transport = Reticulum.shared?.transport,
      let srcIdentity = transport.recall(identity: Data(srcHash)),
      transport.isBlackholed(srcIdentity.hash)
    {
      msg.sourceBlackholed = true
    }

    return msg
  }

  /// Verify the signature against a known source identity.
  ///
  /// Returns true if
  /// valid, false if the signature doesn't match.
  @discardableResult
  public func validateSignature(knownIdentity: Identity) -> Bool {
    guard let sig = signature, let msgHash = hash, let packed = packed else { return false }
    let hlen = LXMessage.destinationLength
    let slen = LXMessage.signatureLength
    guard packed.count > hlen + hlen + slen else { return false }
    let rawPayload = packed.advanced(by: hlen + hlen + slen)

    // Strip stamp (fifth element) if present—hash/signature covers only the 4-element payload.
    let corePayload: Data
    if let decoded = try? MsgPack.decode(rawPayload),
      case .array(let parts) = decoded, parts.count >= 5
    {
      corePayload = MsgPack.encode(.array(Array(parts.prefix(4))))
    } else {
      corePayload = rawPayload
    }

    var hashedPart = Data()
    hashedPart.append(destinationHash)
    hashedPart.append(sourceHash)
    hashedPart.append(corePayload)
    var signedPart = hashedPart
    signedPart.append(msgHash)

    let valid = knownIdentity.validate(signature: sig, for: signedPart)
    signatureValidated = valid
    if !valid { unverifiedReason = .signatureInvalid }
    return valid
  }

  /// Validate the stamp against `targetCost`.
  ///
  /// Sets `stampValid` and `stampValue`.
  /// Uses `hash` (message_id) to reconstruct the workblock.
  /// Matches Python `LXMessage.validate_stamp`.
  @discardableResult
  /// Validate the message's stamp against the given cost.
  ///
  /// When `tickets` is provided, each ticket is tried first:
  /// `stamp == truncatedHash(ticket + messageID)`. On a match, `stampValue` is
  /// set to `costTicket` (0x100) and `true` is returned. If no ticket matches,
  /// falls through to the regular PoW workblock check.
  ///
  /// Mirrors Python's `LXMessage.validate_stamp(target_cost, tickets=None)`.
  public func validateStamp(targetCost: Double, tickets: [Data]? = nil) -> Bool {
    guard let s = stamp, let msgHash = hash else {
      stampValid = false
      return false
    }

    // Try ticket-based stamp validation first (mirrors Python's ticket loop).
    if let tickets {
      for ticket in tickets where s == Hashes.truncatedHash(ticket + msgHash) {
        stampValid = true
        stampValue = LXMessage.costTicket
        return true
      }
    }

    // A stamp over the bare message ID is accepted first (`LXMessage.py:295-301`).
    if LXStamper.stampValid(stamp: s, targetCost: targetCost, workblock: msgHash) {
      stampValid = true
      stampValue = LXStamper.stampValue(workblock: msgHash, stamp: s)
      return true
    }

    // Then over the pre-1.3.2 expanded workblock (`LXMessage.py:303`).
    let workblock = LXStamper.stampWorkblock(
      material: msgHash, expandRounds: LXStamper.defaultExpandRoundsLegacy)
    let valid = LXStamper.stampValid(stamp: s, targetCost: targetCost, workblock: workblock)
    stampValid = valid
    if valid {
      stampValue = LXStamper.stampValue(workblock: workblock, stamp: s)
    }
    return valid
  }

  // MARK: - Private inbound init

  private init(
    destinationHash: Data,
    sourceHash: Data,
    content: Data,
    title: Data
  ) {
    self.destinationHash = destinationHash
    self.sourceHash = sourceHash
    self.content = content
    self.title = title
    self.fields = [:]
  }
}

extension LXMessage: CustomStringConvertible {
  /// Textual description of the message.
  public var description: String {
    if let h = hash {
      return "<LXMessage \(h.map { String(format: "%02x", $0) }.joined())>"
    }
    return "<LXMessage>"
  }
}

// MARK: - Python-parity convenience API

extension LXMessage {

  // MARK: Constants

  /// URI scheme for paper-delivery LXMs.
  ///
  /// Python: `LXMessage.URI_SCHEMA = "lxm"`.
  public static let uriSchema = "lxm"

  // MARK: QR code constants (Python: QR_MAX_STORAGE, QR_ERROR_CORRECTION, PAPER_MDU)

  /// Maximum byte capacity of a QR code with error correction level L.
  ///
  /// Python: `LXMessage.QR_MAX_STORAGE = 2953`
  public static let qrMaxStorage = 2953

  /// CIQRCodeGenerator correction level string for Error Correction Level L (~7%).
  /// Python: `LXMessage.QR_ERROR_CORRECTION = "ERROR_CORRECT_L"`
  public static let qrCorrectionLevel = "L"

  /// Maximum paper-delivery payload size (bytes) that fits in one QR code.
  /// Python: `PAPER_MDU = ((QR_MAX_STORAGE - (len(URI_SCHEMA) + len("://"))) * 6) // 8`
  public static let paperMDU: Int = {
    let uriPrefixLen = uriSchema.count + 3  // "lxm://" = 6
    return ((qrMaxStorage - uriPrefixLen) * 6) / 8
  }()

  // MARK: Title/Content setters

  /// Mirrors Python's `LXMessage.set_title_from_string(title_string)`.
  public func setTitleFromString(_ string: String) { title = Data(string.utf8) }

  /// Mirrors Python's `LXMessage.set_title_from_bytes(title_bytes)`.
  public func setTitleFromBytes(_ bytes: Data) { title = bytes }

  /// Mirrors Python's `LXMessage.set_content_from_string(content_string)`.
  public func setContentFromString(_ string: String) { content = Data(string.utf8) }

  /// Mirrors Python's `LXMessage.set_content_from_bytes(content_bytes)`.
  public func setContentFromBytes(_ bytes: Data) { content = bytes }

  // MARK: Fields

  /// Mirrors Python's `LXMessage.set_fields(fields)`.
  public func setFields(_ newFields: [Int: Any]?) { fields = newFields ?? [:] }

  /// Mirrors Python's `LXMessage.get_fields()`.
  public func getFields() -> [Int: Any]? { fields }

  // MARK: Paper URI encoding

  /// Encode a paper-delivery message as a `lxm://` URI.
  ///
  /// Mirrors Python's `LXMessage.as_uri()`.
  /// Throws `LXMessageError.notPaperMethod` if the desired method is not `.paper`.
  public func asURI() throws -> String {
    guard desiredMethod == .paper else {
      throw LXMessageError.notPaperMethod
    }
    if packed == nil { try pack() }
    // Python encodes `paper_packed`—the destination hash followed by the payload
    // encrypted to the destination identity—never `packed` (`LXMessage.py:702-704`).
    // Encoding `packed` here is what put the message in cleartext on every printed
    // QR code (`bugs/026`).
    guard let raw = paperPacked else { throw LXMessageError.notPaperMethod }
    let b64 = raw.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
    return "\(LXMessage.uriSchema)://\(b64)"
  }

  /// Encode a paper-delivery message as a QR code image (`CIImage`).
  ///
  /// Mirrors Python's `LXMessage.as_qr()`.
  /// Throws `LXMessageError.notPaperMethod` if the desired method is not `.paper`.
  ///
  /// The QR code encodes the `lxm://` URI of the message using error correction
  /// level L (low, ~7% correction), matching Python's `QR_ERROR_CORRECTION`.
  ///
  /// - Returns: A `CIImage` containing the raw (unscaled) QR code.
  ///   Scale up using `CGAffineTransform(scaleX:y:)` applied to the image before rendering.
  public func asQR() throws -> CIImage {
    guard desiredMethod == .paper else {
      throw LXMessageError.notPaperMethod
    }
    if packed == nil { try pack() }
    let uri = try asURI()
    guard let msgData = uri.data(using: .utf8) else {
      throw LXMessageError.packingFailed
    }
    guard let filter = CIFilter(name: "CIQRCodeGenerator") else {
      throw LXMessageError.packingFailed
    }
    filter.setValue(msgData, forKey: "inputMessage")
    filter.setValue(LXMessage.qrCorrectionLevel, forKey: "inputCorrectionLevel")
    guard let image = filter.outputImage else {
      throw LXMessageError.packingFailed
    }
    return image
  }

  /// Base64url-decode the payload of a `lxm://` URI into paper-packed bytes:
  /// a plaintext destination hash followed by the payload encrypted to that destination.
  ///
  /// Mirrors the decoding half of Python's `LXMRouter.ingest_lxm_uri()`
  /// (`LXMRouter.py:2543-2549`). The result is *not* a wire-format LXM—it cannot be
  /// unpacked without the addressed identity's private key. Use
  /// `fromURI(_:destination:)`, or `LXMRouter.ingestLXMURI(_:)` for the full
  /// inbound-delivery path.
  public static func paperData(fromURI uri: String) throws -> Data {
    guard uri.lowercased().hasPrefix(LXMessage.uriSchema + "://") else {
      throw LXMessageError.invalidURI
    }
    let encoded = String(uri.dropFirst(LXMessage.uriSchema.count + 3))
    // Restore base64 padding
    let padded =
      encoded
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let padLen = (4 - padded.count % 4) % 4
    let paddedStr = padded + String(repeating: "=", count: padLen)
    guard let data = Data(base64Encoded: paddedStr),
      data.count > LXMessage.destinationLength
    else {
      throw LXMessageError.invalidURI
    }
    return data
  }

  /// Decode an LXM from a `lxm://` URI, decrypting the payload with `destination`.
  ///
  /// Mirrors Python's `LXMRouter.ingest_lxm_uri()` decoding step together with the
  /// symmetric decrypt at `LXMRouter.py:2503-2504`:
  /// `delivery_destination.decrypt(lxmf_data[DESTINATION_LENGTH:])`.
  ///
  /// The destination must be the addressed delivery destination and must hold a private
  /// key; there is no key-less form, because the payload after the destination hash is
  /// ciphertext.
  ///
  /// - Throws: `invalidURI` for a malformed or wrong-scheme URI,
  ///   `paperDecryptionFailed` when the payload is not decryptable by `destination`.
  public static func fromURI(_ uri: String, destination: Destination) throws -> LXMessage {
    let paperData = try paperData(fromURI: uri)
    let destHash = Data(paperData.prefix(LXMessage.destinationLength))
    let ciphertext = Data(paperData.dropFirst(LXMessage.destinationLength))
    guard let plaintext = try? destination.decrypt(ciphertext) else {
      throw LXMessageError.paperDecryptionFailed
    }
    return try LXMessage.unpack(destHash + plaintext)
  }

  // MARK: - Transport encryption description

  /// Set `transportEncryptionDescription` based on `method` and `destination` type.
  ///
  /// Mirrors Python's `LXMessage.determine_transport_encryption()`.
  ///
  /// Possible outcomes:
  /// - `LXMessage.encryptionDescriptionEC`          ("Curve25519") for SINGLE destinations
  /// - `LXMessage.encryptionDescriptionAES`         ("AES-256")    for GROUP destinations
  /// - `LXMessage.encryptionDescriptionUnencrypted` ("Unencrypted") for PLAIN or unknown
  public func determineTransportEncryption() {
    func descriptionForDestination(_ dest: Destination?) -> String {
      switch dest?.kind {
      case .single: return LXMessage.encryptionDescriptionEC
      case .group: return LXMessage.encryptionDescriptionAES
      default: return LXMessage.encryptionDescriptionUnencrypted
      }
    }

    switch method {
    case .opportunistic:
      transportEncrypted = (destination?.kind == .single || destination?.kind == .group)
      transportEncryptionDescription = descriptionForDestination(destination)
    case .direct:
      transportEncrypted = true
      transportEncryptionDescription = LXMessage.encryptionDescriptionEC
    case .propagated, .paper:
      transportEncrypted = (destination?.kind == .single || destination?.kind == .group)
      transportEncryptionDescription = descriptionForDestination(destination)
    default:
      transportEncrypted = false
      transportEncryptionDescription = LXMessage.encryptionDescriptionUnencrypted
    }
  }

  // MARK: - Propagation stamp (PoW for propagation-node delivery)

  /// Generate (or return cached) a proof-of-work stamp for propagation-node delivery.
  ///
  /// The stamp is computed over `messageID` (the message hash, set by `pack()`)
  /// using `LXStamper.pnExpandRounds` rounds—a reduced workblock versus the regular stamp.
  ///
  /// Returns `nil` if the message has not been packed yet (`messageID` is nil).
  ///
  /// Mirrors Python's `LXMessage.get_propagation_stamp(target_cost, timeout=None)`.
  public func getPropagationStamp(targetCost: Double) -> Data? {
    // Return instance-cached stamp if already computed
    if let cached = propagationStamp { return cached }

    // Need messageID—only set after pack()
    guard let tid = messageID else { return nil }

    guard
      let stamp = LXStamper.generateStamp(
        messageID: tid,
        stampCost: targetCost,
        expandRounds: LXStamper.pnExpandRounds
      )
    else { return nil }

    propagationStamp = stamp
    return stamp
  }

  /// Generate a Python-compatible propagation stamp and rebuild `propagationPacked`.
  ///
  /// Must be called AFTER `pack()` (which sets `messageID` and builds `propagationPacked`).
  ///
  /// Uses `LXStamper.generatePNStamp` (Python-compatible SHA-256 based workblock) so the
  /// stamp passes validation by a Python propagation node.  The `transient_id` is computed
  /// as `fullHash(lxmfDataWithoutStamp)`—identical to Python's `LXMessage.transient_id`.
  ///
  /// - Parameter cost: Minimum leading-zero-bit cost required by the propagation node.
  public func attachPropagationStamp(cost: Double) {
    guard propagationStamp == nil else { return }  // already stamped
    propagationTargetCost = cost  // LXMessage.py:354
    guard messageID != nil else { return }  // needs pack() first

    // Extract lxmfData (without stamp) from current propagationPacked.
    guard let pp = propagationPacked,
      case .array(let arr) = (try? MsgPack.decode(pp)),
      arr.count == 2,
      case .double(let ts) = arr[0],
      case .array(let msgs) = arr[1],
      !msgs.isEmpty,
      case .bytes(let lxmfDataNoStamp) = msgs[0]
    else { return }

    // transient_id = fullHash(lxmfDataWithoutStamp)—matches Python's LXMessage.transient_id.
    let transientID = Hashes.fullHash(lxmfDataNoStamp)

    // Python: `LXStamper.generate_stamp(transient_id, cost, expand_rounds=WORKBLOCK_EXPAND_ROUNDS_PN)`.
    guard
      let stamp = LXStamper.generateStamp(
        material: transientID, targetCost: cost, expandRounds: LXStamper.pnExpandRounds,
        isCancelled: { self.state == .cancelled })?.stamp
    else { return }

    propagationStamp = stamp
    let newLxmfData = lxmfDataNoStamp + stamp
    propagationPacked = MsgPack.encode(
      .array([
        .double(ts),
        .array([.bytes(newLxmfData)]),
      ]))
    selectPropagatedRepresentation()  // the stamp adds 32 bytes
  }

  // MARK: File I/O

  /// Determine whether to auto-compress when sending via `RNS.Resource`.
  ///
  /// Checks `Identity.recallAppData(forDestination:)` and parses the
  /// compression-support flag from the announce `appData` using
  /// `compressionSupportFromAppData(_:)` (which mirrors Python's
  /// `compression_support_from_app_data`). Defaults to `true` when no
  /// app data is stored for the destination.
  ///
  /// Mirrors Python's `LXMessage.determine_compression_support()`.
  public func determineCompressionSupport() {
    if let appData = Identity.recallAppData(forDestination: destinationHash) {
      autoCompress = compressionSupportFromAppData(appData)
    } else {
      autoCompress = true
    }
  }

  // MARK: - Packed container (Python-compatible message store format)

  /// Build the msgpack container dict that Python stores on disk.
  ///
  /// Format (mirrors Python `LXMessage.packed_container()`):
  /// ```
  /// msgpack({
  ///   "lxmf_bytes":         <raw packed bytes>,
  ///   "state":              <state raw int>,
  ///   "transport_encrypted":<bool>,
  ///   "transport_encryption": <string or nil>,
  ///   "method":             <method raw int>,
  /// })
  /// ```
  ///
  /// This is the format that `write_to_directory` / `unpack_from_file`
  /// use in Python. Swift must match exactly for cross-implementation
  /// message-store interoperability.
  public func packedContainer() throws -> Data {
    if packed == nil { try pack() }
    guard let lxmfBytes = packed else { throw LXMessageError.packingFailed }

    var pairs: [(MsgPack.Value, MsgPack.Value)] = [
      (.string("state"), .uint(UInt64(state.rawValue))),
      (.string("lxmf_bytes"), .bytes(lxmfBytes)),
      (.string("transport_encrypted"), .bool(transportEncrypted)),
      (.string("method"), .uint(UInt64(method.rawValue))),
    ]
    // Python includes transport_encryption as a string or None.
    // It is included when non-nil.
    if let enc = transportEncryptionDescription {
      pairs.append((.string("transport_encryption"), .string(enc)))
    } else {
      pairs.append((.string("transport_encryption"), .nil))
    }
    return MsgPack.encode(.map(pairs))
  }

  /// Read a packed LXMF message from a `FileHandle` and return the decoded
  /// `LXMessage`.
  ///
  /// The handle is read from its current position to EOF.
  ///
  /// Supports two on-disk formats:
  /// 1. **Container format** (Python-compatible): msgpack dict with `lxmf_bytes`,
  ///    `state`, `method`, `transport_encrypted`, `transport_encryption` keys.
  ///    Written by `writeToDirectory(_:)` and Python's `write_to_directory`.
  /// 2. **Raw format** (legacy): raw LXMF wire bytes (fallback for files written
  ///    by earlier Swift versions that didn't use the container format).
  ///
  /// Mirrors Python's `LXMessage.unpack_from_file(lxmf_file_handle)`.
  public static func unpackFromFile(_ handle: FileHandle) throws -> LXMessage {
    let raw = handle.readDataToEndOfFile()
    guard !raw.isEmpty else { throw LXMessageError.malformed }

    // Try container format first (Python-compatible)
    if let msg = tryUnpackContainer(raw) { return msg }
    // Fall back to raw packed bytes (legacy Swift format)
    return try LXMessage.unpack(raw)
  }

  /// Attempt to decode a Python-style packed container.
  ///
  /// Returns nil if `data` is not a msgpack map with `lxmf_bytes`.
  private static func tryUnpackContainer(_ data: Data) -> LXMessage? {
    guard case .map(let pairs) = (try? MsgPack.decode(data)) else { return nil }

    // Find "lxmf_bytes"
    guard
      let lxmfBytesVal = pairs.first(where: {
        if case .string(let s) = $0.0 { return s == "lxmf_bytes" }
        return false
      })?.1, case .bytes(let lxmfBytes) = lxmfBytesVal
    else { return nil }

    guard let msg = try? LXMessage.unpack(lxmfBytes) else { return nil }

    // Restore optional fields from container
    if let stateVal = pairs.first(where: {
      if case .string(let s) = $0.0 { return s == "state" }
      return false
    })?.1 {
      if case .uint(let v) = stateVal,
        let s = LXMessage.State(rawValue: UInt8(v))
      {
        msg.state = s
      } else if case .int(let v) = stateVal, v >= 0,
        let s = LXMessage.State(rawValue: UInt8(v))
      {
        msg.state = s
      }
    }

    if let methodVal = pairs.first(where: {
      if case .string(let s) = $0.0 { return s == "method" }
      return false
    })?.1 {
      if case .uint(let v) = methodVal,
        let m = LXMessage.Method(rawValue: UInt8(v))
      {
        msg.method = m
      } else if case .int(let v) = methodVal, v >= 0,
        let m = LXMessage.Method(rawValue: UInt8(v))
      {
        msg.method = m
      }
    }

    if let teVal = pairs.first(where: {
      if case .string(let s) = $0.0 { return s == "transport_encrypted" }
      return false
    })?.1, case .bool(let te) = teVal {
      msg.transportEncrypted = te
    }

    if let encVal = pairs.first(where: {
      if case .string(let s) = $0.0 { return s == "transport_encryption" }
      return false
    })?.1, case .string(let enc) = encVal {
      msg.transportEncryptionDescription = enc
    }

    return msg
  }

  /// Write this message to a directory as a binary file named by its hash.
  ///
  /// Writes the Python-compatible **container format** (msgpack dict) so that
  /// files can be read by Python's `LXMessage.unpack_from_file()` and vice versa.
  ///
  /// Returns the file URL on success, `nil` on failure.
  ///
  /// Mirrors Python's `LXMessage.write_to_directory(directory_path)`.
  @discardableResult
  public func writeToDirectory(_ directory: URL) throws -> URL? {
    let containerData = try packedContainer()
    guard let h = hash else { return nil }
    let name = h.map { String(format: "%02x", $0) }.joined()
    let fileURL = directory.appendingPathComponent(name)
    // Tmp filename: include PID and 8 random bytes so two concurrent writes
    // to the same hash (for example, from different threads or processes) cannot
    // collide. Mirrors Python's `write_to_directory` tmp name in LXMF
    // commit 5be161c: `name + ".tmp." + pid + "." + hex(urandom(8))`.
    let rndHex = SecureRandom.bytes(8).map { String(format: "%02x", $0) }.joined()
    let tmpURL = directory.appendingPathComponent(
      "\(name).tmp.\(ProcessInfo.processInfo.processIdentifier).\(rndHex)"
    )
    do {
      try containerData.write(to: tmpURL, options: .atomic)
      // Atomic replace—matches Python's os.replace(tmp_path, file_path)
      if FileManager.default.fileExists(atPath: fileURL.path) {
        try FileManager.default.removeItem(at: fileURL)
      }
      try FileManager.default.moveItem(at: tmpURL, to: fileURL)
      return fileURL
    } catch {
      try? FileManager.default.removeItem(at: tmpURL)
      return nil
    }
  }
}
