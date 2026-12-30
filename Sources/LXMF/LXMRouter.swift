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

// MARK: - LXMRouterError

/// Failures raised by router operations.
public enum LXMRouterError: Error, Equatable, Sendable {
  /// Thrown when attempting to send a propagated message without a configured propagation node.
  /// Mirrors Python `IOError("Attempt to send propagated message with no outbound propagation node configured")`.
  case noPropagationNode
}

// MARK: - PropagationTransferState

/// State machine for inbound propagation node sync.
///
/// Mirrors Python `LXMRouter.PR_*` constants.
public enum PropagationTransferState: Equatable, Sendable {
  /// No sync in progress.
  case idle
  /// Path request sent; waiting for a path to the propagation node.
  case pathRequested
  /// Link is being established to the propagation node.
  case linkEstablishing
  /// Link is established; ready to send a request.
  case linkEstablished
  /// Message-list request sent; waiting for response.
  case requestSent
  /// Downloading messages.
  case receiving
  /// All messages downloaded successfully.
  case done
  /// Sync failed.
  case failed
}

// MARK: - LXMRouter

/// LXMF message router.
///
/// Manages outbound delivery and inbound reception
/// for one or more registered delivery identities.
///
/// Mirrors the core delivery loop of Python's `LXMRouter`:
///   * Opportunistic: send as a plain RNS Packet without establishing a link.
///   * Direct: establish an RNS Link and deliver as a packet (small messages)
///                     or Resource (large messages).
///
/// `@unchecked Sendable`: link, resource and announce callbacks reach it from ReticulumSwift's
/// threads. Its tables are read and written under `lock`, and its settings are `@Locked`.
public final class LXMRouter: @unchecked Sendable {

  // MARK: - Constants

  /// Python: `LXMRouter.MAX_DELIVERY_ATTEMPTS = 5` (`LXMRouter.py:30`).
  ///
  /// The delivery gates
  /// compare with `<=` (`LXMRouter.py:2736,:2766,:2853`), so a message is really attempted
  /// `maxDeliveryAttempts + 1` times before `failMessage`.
  public static let maxDeliveryAttempts = 5
  /// Python: `LXMRouter.MAX_PATHLESS_TRIES = 1` (`LXMRouter.py:34`).
  public static let maxPathlessTries = 1
  /// Python: `LXMRouter.DELIVERY_RETRY_WAIT = 10` (`LXMRouter.py:32`).
  public static let deliveryRetryWait: TimeInterval = 10
  /// Python: `LXMRouter.PATH_REQUEST_WAIT = 7` (`LXMRouter.py:35`).
  public static let pathRequestWait: TimeInterval = 7
  /// Seconds between job loop ticks.
  ///
  /// Python: `LXMRouter.PROCESSING_INTERVAL = 4` (LXMF 1.2.1 `LXMRouter.py:33`).
  public static let processingInterval: TimeInterval = 4
  /// The airtime of one MTU, in seconds, above which a retry gets random jitter and an
  /// opportunistic receipt waits out the retry schedule.
  ///
  /// Python: `LXMRouter.AIRTIME_AWARE_MTU_TIME = 0.5` (LXMF 1.2.1 `LXMRouter.py:38`).
  public static let airtimeAwareMTUTime: TimeInterval = 0.5
  /// How long a repeat path request is suppressed while an interface slower than
  /// `slowInterfaceBitrate` is online.
  ///
  /// Python: `LXMRouter.PATH_REQUEST_DEBOUNCE = 60` (`LXMRouter.py:36`).
  public static let pathRequestDebounce: TimeInterval = 60
  /// The bitrate, in bits per second, below which an online interface counts as slow.
  ///
  /// Python: `LXMRouter.SLOW_INTERFACE_BITRATE = 2000` (`LXMRouter.py:37`).
  public static let slowInterfaceBitrate = 2000

  /// RNS request path for fetching/delivering messages to/from a propagation node.
  ///
  /// Mirrors Python `LXMPeer.MESSAGE_GET_PATH = "/get"`.
  public static let messageGetPath = LXMPeer.messageGetPath
  /// Timeout when waiting for a path to a propagation node.
  ///
  /// Mirrors Python `LXMRouter.PR_PATH_TIMEOUT`.
  public static let prPathTimeout: TimeInterval = 10.0

  /// Whether a node peers automatically by default.
  ///
  /// Python: `LXMRouter.AUTOPEER = True` (`:44`).
  public static let defaultAutopeer = true
  /// Default automatic peering depth, in hops.
  ///
  /// Python: `LXMRouter.AUTOPEER_MAXDEPTH = 4` (`:45`).
  public static let defaultAutopeerMaxdepth = 4
  /// Default ceiling on the peer table.
  ///
  /// Python: `LXMRouter.MAX_PEERS = 20` (`:43`).
  public static let defaultMaxPeers = 20
  /// Default ceiling on a remote's peering cost.
  ///
  /// Python: `LXMRouter.MAX_PEERING_COST = 31.5` (LXMF 1.3.2 `:64`).
  public static let defaultMaxPeeringCost: Double = 31.5

  /// Default proof-of-work cost this node charges to peer with it.
  ///
  /// Python: `LXMRouter.PEERING_COST = 23.2` (LXMF 1.3.2 `:63`).
  public static let defaultPeeringCost: Double = 23.2
  /// Default stamp cost this node demands of messages offered to it.
  ///
  /// Python: `LXMRouter.PROPAGATION_COST = 22.5` (LXMF 1.3.2 `:67`).
  public static let defaultPropagationStampCost: Double = 22.5
  /// Default tolerance on that demand.
  ///
  /// Python: `LXMRouter.PROPAGATION_COST_FLEX = 3.0` (LXMF 1.3.0 `:66`).
  public static let defaultPropagationStampCostFlexibility: Double = 3
  /// Floor under the demanded stamp cost, applied on assignment.
  ///
  /// Python: `LXMRouter.PROPAGATION_COST_MIN = 13.0` (LXMF 1.3.0 `:65`), enforced at `:165`.
  public static let propagationStampCostMin: Double = 13
  /// Fraction of `maxPeers` rotation tries to keep free.
  ///
  /// Python: `LXMRouter.ROTATION_HEADROOM_PCT = 10` (`:47`).
  public static let rotationHeadroomPct = 10
  /// Acceptance rate at or above which a peer is never rotated out.
  ///
  /// Python: `LXMRouter.ROTATION_AR_MAX = 0.5` (`:48`).
  public static let rotationAcceptanceRateMax = 0.5
  /// How many of the fastest waiting peers form the sync-selection pool.
  ///
  /// Python: `LXMRouter.FASTEST_N_RANDOM_POOL = 2` (`:46`).
  public static let fastestNRandomPool = 2
  /// How long a remote is refused after sending messages with invalid stamps.
  ///
  /// Python: `LXMRouter.PN_STAMP_THROTTLE = 300` (LXMF 1.3.0 `:76`). A peer waits this long
  /// after a remote throttles it (`LXMPeer.py:427`).
  public static let pnStampThrottle: TimeInterval = 300

  /// Python: `LXMRouter.DELIVERY_LINK_COST = 3.25` (LXMF 1.3.0 `:53`).
  public static let deliveryLinkCost = 3.25
  /// Python: `LXMRouter.PROPAGATION_LINK_COST = 3.25` (LXMF 1.3.0 `:54`).
  public static let propagationLinkCost = 3.25
  /// Python: `LXMRouter.REQUIRED_DESTINATION_TYPES` (LXMF 1.3.0 `:106`).
  static let requiredDestinationTypes = ["\(appName).delivery", "\(appName).propagation"]

  // MARK: - State

  private let transport: Transport
  private let lock = NSLock()

  /// The local LXMF identity (set by the first `register(identity:transport:)` call).
  @Locked public private(set) var identity: Identity? = nil

  /// Registered inbound delivery destinations, keyed by their hash.
  private(set) var deliveryDestinations: [Data: Destination] = [:]

  /// Active outbound direct links, keyed by the remote destination hash.
  private(set) var directLinks: [Data: Link] = [:]

  /// Inbound delivery links whose remote identified, keyed by the remote's delivery hash.
  ///
  /// Python: `LXMRouter.backchannel_links` (`LXMRouter.py:114`).
  private(set) var backchannelLinks: [Data: Link] = [:]

  /// IDs of the outbound direct links this router has identified on.
  ///
  /// Python marks the link itself, `backchannel_identified` (`LXMRouter.py:2774`, `:2781`).
  private var backchannelIdentifiedLinkIDs: Set<Data> = []

  /// When this router last requested a path to each destination, for the debounce.
  ///
  /// Python: `LXMRouter.path_request_times`, guarded by `path_request_lock`
  /// (`LXMRouter.py:115-116`).
  private var unsafePathRequestTimes: [Data: TimeInterval] = [:]
  private let pathRequestLock = NSLock()

  /// Each target's last `slowPath(_:)` answer and when the router computed it.
  ///
  /// Python: `LXMRouter.slow_path_cache` (LXMF 1.2.1 `LXMRouter.py:117`).
  private var unsafeSlowPathCache: [Data: (slow: Bool, at: TimeInterval)] = [:]
  private let slowPathLock = NSLock()

  /// The time `slowPath(_:)` stamps its cache with, which tests replace.
  @Locked var clock: @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }
  /// Draws a retry's jitter, which tests replace.
  @Locked var uniform: @Sendable (ClosedRange<Double>) -> Double = { Double.random(in: $0) }

  /// Messages awaiting delivery.
  ///
  /// Python: `LXMRouter.pending_outbound`.
  ///
  /// Read-only, for the reasons on `propagationEntries`: the router mutates the array under `lock`
  /// on the send, process and cancel paths. The snapshot is of the array. Its elements are
  /// `LXMessage` class references.
  var pendingOutbound: [LXMessage] {
    lock.lock()
    defer { lock.unlock() }
    return unsafePendingOutbound
  }
  private var unsafePendingOutbound: [LXMessage] = []

  /// Messages waiting for a deferred stamp, oldest first.
  ///
  /// Python: `LXMRouter.pending_deferred_stamps` (`LXMRouter.py:159`), a dict keyed by message
  /// ID whose insertion order the stamp job follows. Guarded by `lock`, read as a snapshot.
  var pendingDeferredStamps: [LXMessage] {
    lock.lock()
    defer { lock.unlock() }
    return unsafePendingDeferredStamps
  }
  private var unsafePendingDeferredStamps: [LXMessage] = []

  /// Held while one deferred stamp is generated.
  ///
  /// Python: `LXMRouter.stamp_gen_lock` (`LXMRouter.py:187`).
  private let stampGenLock = NSLock()

  /// Held for one `processOutbound()` pass.
  ///
  /// Python: `LXMRouter.outbound_processing_lock` (`LXMRouter.py:182`).
  private let outboundProcessingLock = NSLock()

  /// Delivered or failed messages available for the caller.
  @Locked public var onMessageReceived: (@Sendable (LXMessage) -> Void)?

  /// Hash of the propagation node to use for outbound propagated delivery.
  ///
  /// Mirrors Python's `LXMRouter.outbound_propagation_node`.
  ///
  /// The app sets it while the delivery and sync paths read it on transport threads, so it lives
  /// behind `lock`; set it with ``setOutboundPropagationNode(_:)``.
  public internal(set) var outboundPropagationNode: Data? {
    get {
      lock.lock()
      defer { lock.unlock() }
      return unsafeOutboundPropagationNode
    }
    set {
      lock.lock()
      unsafeOutboundPropagationNode = newValue
      lock.unlock()
    }
  }
  private var unsafeOutboundPropagationNode: Data? = nil

  /// Sets the propagation node to use for outbound propagated delivery, or clears it with `nil`.
  ///
  /// An open link to a different node is torn down, which fails a download running over it.
  ///
  /// Python: `LXMRouter.set_outbound_propagation_node` (`LXMRouter.py:481-491`).
  public func setOutboundPropagationNode(_ destinationHash: Data?) {
    outboundPropagationNode = destinationHash
    guard let link = lock.withLock({ outboundPropagationLink }),
      link.destination.hash != destinationHash
    else { return }
    try? link.teardown()
    reapClosedOutboundPropagationLink()
  }

  /// Active link to the propagation node.
  ///
  /// Reused across messages.
  var outboundPropagationLink: Link?

  // MARK: - Propagation sync state

  /// Current state of an in-progress propagation sync transfer.
  ///
  /// Mirrors Python's `LXMRouter.propagation_transfer_state`.
  ///
  /// Written by link callbacks, the path-wait job and cancel, and read by the app's UI, so this
  /// and the rest of the sync state live behind `lock`.
  public internal(set) var propagationTransferState: PropagationTransferState {
    get {
      lock.lock()
      defer { lock.unlock() }
      return unsafePropagationTransferState
    }
    set {
      lock.lock()
      unsafePropagationTransferState = newValue
      unsafePropagationTransferLastActivity = Date().timeIntervalSince1970
      lock.unlock()
    }
  }
  private var unsafePropagationTransferState: PropagationTransferState = .idle

  /// Progress of the current propagation sync (0.0 to 1.0).
  ///
  /// Mirrors Python's `LXMRouter.propagation_transfer_progress`.
  public internal(set) var propagationTransferProgress: Double {
    get {
      lock.lock()
      defer { lock.unlock() }
      return unsafePropagationTransferProgress
    }
    set {
      lock.lock()
      unsafePropagationTransferProgress = newValue
      unsafePropagationTransferLastActivity = Date().timeIntervalSince1970
      lock.unlock()
    }
  }
  private var unsafePropagationTransferProgress: Double = 0.0

  /// When the sync machine last moved: any state transition or progress update refreshes it.
  ///
  /// Port-only: it feeds the stall bound in `cleanLinks(syncStallTimeout:)`. The reference has no
  /// bound for a live but stuck transfer, because its watchdog only catches links that die.
  var propagationTransferLastActivity: TimeInterval {
    lock.lock()
    defer { lock.unlock() }
    return unsafePropagationTransferLastActivity
  }
  private var unsafePropagationTransferLastActivity: TimeInterval = 0

  /// Size in bytes of the in-flight propagation-node message-get response, or
  /// `nil` when no sync is running.
  ///
  /// Lets a UI render "x of y bytes" instead of
  /// only a fraction. Reset on every new sync request and on completion or
  /// failure. Mirrors Python's `LXMRouter.propagation_transfer_size`.
  public internal(set) var propagationTransferSize: Int? {
    get {
      lock.lock()
      defer { lock.unlock() }
      return unsafePropagationTransferSize
    }
    set {
      lock.lock()
      unsafePropagationTransferSize = newValue
      lock.unlock()
    }
  }
  private var unsafePropagationTransferSize: Int? = nil

  /// Maximum messages to fetch (nil = all).
  ///
  /// Mirrors Python's `LXMRouter.propagation_transfer_max_messages` (PR_ALL_MESSAGES = -1 → nil).
  public internal(set) var propagationTransferMaxMessages: Int? {
    get {
      lock.lock()
      defer { lock.unlock() }
      return unsafePropagationTransferMaxMessages
    }
    set {
      lock.lock()
      unsafePropagationTransferMaxMessages = newValue
      lock.unlock()
    }
  }
  private var unsafePropagationTransferMaxMessages: Int? = nil

  /// Largest inbound delivery resource accepted, and the download limit sent to a propagation
  /// node, in KB (`nil` for no limit).
  ///
  /// Mirrors Python's `LXMRouter.delivery_per_transfer_limit`, default `DELIVERY_LIMIT`
  /// (`LXMRouter.py:73`).
  @Locked public var deliveryPerTransferLimit: Int? = 1000

  /// Whether to keep messages on the propagation node after confirming receipt.
  ///
  /// Mirrors Python's `LXMRouter.retain_synced_on_node`.
  @Locked public var retainSyncedOnNode: Bool = false

  /// Propagation node awaiting a path, before sync is re-attempted.
  ///
  /// Mirrors Python's `LXMRouter.wants_download_on_path_available_from`.
  public internal(set) var wantsDownloadOnPathAvailableFrom: Data? {
    get {
      lock.lock()
      defer { lock.unlock() }
      return unsafeWantsDownloadOnPathAvailableFrom
    }
    set {
      lock.lock()
      unsafeWantsDownloadOnPathAvailableFrom = newValue
      lock.unlock()
    }
  }
  private var unsafeWantsDownloadOnPathAvailableFrom: Data? = nil

  /// The identity the download resumes as once the path arrives.
  ///
  /// Mirrors Python's `LXMRouter.wants_download_on_path_available_to`.
  public internal(set) var wantsDownloadOnPathAvailableTo: Identity? {
    get {
      lock.lock()
      defer { lock.unlock() }
      return unsafeWantsDownloadOnPathAvailableTo
    }
    set {
      lock.lock()
      unsafeWantsDownloadOnPathAvailableTo = newValue
      lock.unlock()
    }
  }
  private var unsafeWantsDownloadOnPathAvailableTo: Identity? = nil

  /// When the wait for a path to the propagation node runs out.
  ///
  /// Mirrors Python's `LXMRouter.wants_download_on_path_available_timeout`.
  public internal(set) var wantsDownloadOnPathAvailableTimeout: TimeInterval? {
    get {
      lock.lock()
      defer { lock.unlock() }
      return unsafeWantsDownloadOnPathAvailableTimeout
    }
    set {
      lock.lock()
      unsafeWantsDownloadOnPathAvailableTimeout = newValue
      lock.unlock()
    }
  }
  private var unsafeWantsDownloadOnPathAvailableTimeout: TimeInterval? = nil

  // MARK: - Auth and allow/disallow lists

  /// Whether authentication is required for inbound messages.
  ///
  /// Python: `LXMRouter.auth_required`.
  private var authRequired: Bool = false

  /// Whitelist of identity hashes allowed to send messages when auth is required.
  ///
  /// Python: `LXMRouter.allowed_list`.
  private var allowedList: Set<Data> = []

  /// Identities allowed to use the control destination, the node's own included.
  ///
  /// Python: `LXMRouter.control_allowed_list`.
  private var controlAllowedList: Set<Data> = []

  /// Answers statistics, sync and unpeer requests from allowed identities.
  private var controlDestination: Destination?

  /// Locally delivered transient IDs, mapped to when they were delivered
  /// (for `has_message`).
  ///
  /// The timestamp is what lets `cleanTransientIDCaches`
  /// expire them; without it the cache grows for the lifetime of the install
  /// and is persisted to disk in full on every save.
  /// Mirrors Python's `locally_delivered_transient_ids` dict.
  var locallyDeliveredTransientIDs: [Data: TimeInterval] = [:]

  /// Transient IDs a propagation node has already handled and since dropped
  /// from `propagationEntries`.
  ///
  /// Acts as a tombstone set so a message that was
  /// delivered and pruned is not silently re-ingested the next time a peer
  /// offers it. Mapped to when it was processed, and expired on the same
  /// schedule as the delivered cache.
  /// Mirrors Python's `locally_processed_transient_ids` dict.
  var locallyProcessedTransientIDs: [Data: TimeInterval] = [:]

  /// How long a propagated message stays in the message store.
  ///
  /// Mirrors Python's `MESSAGE_EXPIRY` (`LXMRouter.py:42`).
  static let messageExpiry: TimeInterval = 30 * 24 * 60 * 60

  /// How long a transient ID stays in the delivered/processed caches.
  ///
  /// Mirrors Python's `MESSAGE_EXPIRY * 6.0` (30 days x 6 = 180 days).
  static let transientIDCacheExpiry: TimeInterval = messageExpiry * 6.0

  /// Job ticks between transient-ID cache reaps.
  ///
  /// Mirrors Python's `LXMRouter.JOB_TRANSIENT_INTERVAL = 60`.
  static let jobTransientInterval = 60

  // The rest of the reference's job intervals (`LXMRouter.py:871-879`), in ticks of
  // `PROCESSING_INTERVAL` (4 s).
  static let jobOutboundInterval = 1  // JOB_OUTBOUND_INTERVAL
  static let jobStampsInterval = 1  // JOB_STAMPS_INTERVAL
  static let jobLinksInterval = 1  // JOB_LINKS_INTERVAL
  static let jobStoreInterval = 120  // JOB_STORE_INTERVAL
  static let jobStampCostInterval = 120  // JOB_STAMPCOST_INTERVAL (LXMF 1.3.1 `LXMRouter.py:974`)
  static let jobPeerSyncInterval = 6  // JOB_PEERSYNC_INTERVAL
  static let jobPeerIngestInterval = 6  // JOB_PEERINGEST_INTERVAL = JOB_PEERSYNC_INTERVAL
  static let jobRotateInterval = 56 * jobPeerIngestInterval  // JOB_ROTATE_INTERVAL
  /// Not a reference interval; see the `savePeers` entry's `addedBecause`. 30 ticks is two
  /// minutes at the 4 s processing interval: frequent enough that an unannounced termination
  /// loses little, rare enough that it is not rewriting the peer file behind every sync.
  static let jobSaveInterval = 30

  /// Seconds a direct delivery link may sit idle before it is torn down.
  ///
  /// Python: `LXMRouter.LINK_MAX_INACTIVITY = 20*60` (LXMF 1.3.2 `LXMRouter.py:45`).
  public static let linkMaxInactivity: TimeInterval = 20 * 60
  /// Seconds a propagation link may sit idle before it is torn down.
  ///
  /// Python: `LXMRouter.P_LINK_MAX_INACTIVITY = 180` (`:37`).
  public static let propagationLinkMaxInactivity: TimeInterval = 180

  /// Seconds between enabling propagation and the node's first announce.
  ///
  /// Python: `NODE_ANNOUNCE_DELAY` (`LXMRouter.py:51`).
  static let nodeAnnounceDelay: TimeInterval = 20
  /// Seconds a client sync may sit with no state transition and no progress before
  /// `cleanLinks` fails it and tears its link down.
  ///
  /// Port-only: the reference has no bound for a live but stuck transfer. It's longer than
  /// `propagationLinkMaxInactivity`, so the RNS inactivity teardown acts first, and this bound only
  /// catches a link that keepalives hold open while its transfer goes nowhere.
  public static let propagationSyncStallTimeout: TimeInterval = 240

  // MARK: - Priority and ignore lists

  /// Destinations that should receive priority delivery.
  ///
  /// Mirrors Python's `LXMRouter.prioritised_list`.
  @Locked private var prioritisedList: [Data] = []

  /// Whether stamp enforcement is enabled for inbound messages.
  ///
  /// Mirrors Python's `LXMRouter.enforce_stamps` flag.
  @Locked private var stampsEnforced: Bool = false

  /// Destinations whose inbound messages should be silently ignored.
  ///
  /// Mirrors Python's `LXMRouter.ignored_list`.
  @Locked private var ignoredList: [Data] = []

  // MARK: - Delivery destination display names

  /// Display name per registered delivery destination hash.
  ///
  /// Set at `register(identity:transport:displayName:)` time.
  /// Mirrors Python's `delivery_destination.display_name`.
  private var deliveryDestinationNames: [Data: String] = [:]

  // MARK: - Ticket store

  /// Outbound tickets received from remote routers: [destHash: (expiry, ticket)].
  ///
  /// Mirrors Python's `available_tickets["outbound"]`.
  private var outboundTickets: [Data: (expiry: TimeInterval, ticket: Data)] = [:]

  /// Inbound tickets generated for remote peers: [destHash: [ticket: expiry]].
  ///
  /// Mirrors Python's `available_tickets["inbound"]`.
  private var inboundTickets: [Data: [Data: TimeInterval]] = [:]

  /// Timestamps of the last ticket delivered to each destination.
  ///
  /// Mirrors Python's `available_tickets["last_deliveries"]`.
  private var lastDeliveries: [Data: TimeInterval] = [:]

  // MARK: - Stamp cost tables

  /// Per-destination inbound stamp cost overrides.
  private var inboundStampCosts: [Data: Double] = [:]

  /// Per-destination outbound stamp costs learned from announces, with when each was heard.
  ///
  /// Python: `outbound_stamp_costs`, `{destination_hash: [time, cost]}`.
  private(set) var outboundStampCosts: [Data: (time: TimeInterval, cost: Double?)] = [:]
  private var stampCostsDirty = false

  /// How long a learned stamp cost is kept without a fresh announce.
  ///
  /// Python: `LXMRouter.STAMP_COST_EXPIRY = 45*24*60*60`.
  static let stampCostExpiry: TimeInterval = 45 * 24 * 60 * 60

  // MARK: - Propagation node server state

  /// This propagation node's name, announced under `pnMetaName` when set and not empty.
  ///
  /// Python: `LXMRouter.name`, from lxmd's `node_name` (`LXMRouter.py:129`).
  @Locked public var name: String?

  /// Whether this router is currently acting as a propagation node.
  ///
  /// Python: `LXMRouter.propagation_node`.
  @Locked public private(set) var isPropagationNode: Bool = false

  /// Time when propagation was enabled.
  @Locked public private(set) var propagationNodeStartTime: TimeInterval? = nil

  /// The local LXMF propagation destination (lxmf.propagation, direction IN).
  ///
  /// Created once on the first `register(identity:transport:)` call, mirroring
  /// Python's `__init__`: `self.propagation_destination = RNS.Destination(self.identity, IN, SINGLE, APP_NAME, "propagation")`.
  @Locked public private(set) var propagationDestination: Destination? = nil

  /// All stored messages, keyed by transient ID.
  ///
  /// Python: `LXMRouter.propagation_entries` (`LXMRouter.py:222`).
  ///
  /// Read-only in public. The router writes it under `lock`, and a `Dictionary` write isn't atomic,
  /// so an unlocked read could see a partly rehashed table and crash. Python needs no lock here,
  /// because the GIL makes a `dict` get or set atomic.
  ///
  /// The value returned is a snapshot taken under the lock. Copy-on-write makes that a retain, not
  /// a copy, until the router's next write.
  public var propagationEntries: [Data: PropagationEntry] {
    lock.lock()
    defer { lock.unlock() }
    return unsafePropagationEntries
  }
  private var unsafePropagationEntries: [Data: PropagationEntry] = [:]

  /// All known propagation peers, keyed by destination hash.
  ///
  /// Python: `LXMRouter.peers`.
  ///
  /// Read-only in public, for the reasons on `propagationEntries`.
  ///
  /// The snapshot is of the dictionary, not of the peers. Its elements are class references, and
  /// `LXMPeer.peerLock` guards their state.
  public var peers: [Data: LXMPeer] {
    lock.lock()
    defer { lock.unlock() }
    return unsafePeers
  }
  private var unsafePeers: [Data: LXMPeer] = [:]

  /// Whether to enforce ratchet usage on registered delivery destinations.
  ///
  /// When true, register() calls enforceRatchets() on the delivery destination
  /// after enabling ratchets. Mirrors Python `LXMRouter.__init__(enforce_ratchets=False)`.
  @Locked public var enforceRatchets: Bool = false

  /// Root storage path for LXMF data (storagepath/lxmf).
  ///
  /// Setting this loads any persisted client state (locally delivered transient
  /// ids, outbound stamp costs, available tickets) from disk, mirroring Python
  /// `LXMRouter.__init__`, which reads these files at startup. Subsequent
  /// mutations write them back atomically.
  public var storagePath: String? = nil {
    didSet { if storagePath != nil { loadPersistedClientState() } }
  }

  /// Path to the message store directory (storagePath/messagestore).
  @Locked public var messagePath: String? = nil

  /// Maximum total bytes for the message store. nil = unlimited.
  ///
  /// Python: `LXMRouter.message_storage_limit`.
  @Locked public var messageStorageLimit: Int? = nil

  /// Largest message this node announces it accepts, in KB.
  ///
  /// Python: `PROPAGATION_LIMIT` (`LXMRouter.py:68`).
  @Locked public var propagationPerTransferLimit: Int? = 256

  /// Largest inbound propagation resource accepted, in KB (`nil` for no limit).
  ///
  /// Python: `SYNC_LIMIT` (`LXMRouter.py:72`).
  @Locked public var propagationPerSyncLimit: Int? = 10240

  /// Minimum proof-of-work stamp cost required for messages accepted by this node.
  ///
  /// The floor is applied to the **initialiser argument**, not to this property: the reference
  /// clamps `propagation_cost` in `__init__` (`LXMRouter.py:136`) and leaves later attribute
  /// assignment alone. A node cheaper to flood than the network assumes any node is undermines
  /// every other node's spam control, not just its own, so the configured value is clamped; a
  /// caller that reaches past the initialiser has, as in Python, taken responsibility.
  @Locked public var propagationStampCost: Double = LXMRouter.defaultPropagationStampCost

  /// Flexibility (±) on the stamp cost requirement.
  ///
  /// Python: `LXMRouter.PROPAGATION_COST_FLEX = 3` (`:53`).
  @Locked public var propagationStampCostFlexibility: Double =
    LXMRouter.defaultPropagationStampCostFlexibility

  /// PoW cost for peering with this node.
  ///
  /// **Not zero.** Python's `peering_key_ready` opens with `if not self.peering_cost: return
  /// False` (`LXMPeer.py:228`), so a node advertising 0 is one no Python peer can ever finish
  /// peering with. It postpones every sync pass, silently, with no error on either side.
  @Locked public var peeringCost: Double = LXMRouter.defaultPeeringCost

  /// How long this node refuses a remote that sent messages with invalid stamps.
  ///
  /// Python: `LXMRouter.pn_stamp_throttle` (LXMF 1.3.0 `:146`), applied at `:2790`.
  @Locked public var pnStampThrottle: TimeInterval = LXMRouter.pnStampThrottle

  /// Whether to peer automatically with propagation nodes discovered through incoming syncs.
  ///
  /// Python: `LXMRouter.AUTOPEER = True` (`LXMRouter.py:44`), consulted at `:2365`.
  @Locked public var autopeer: Bool = LXMRouter.defaultAutopeer

  /// Whether this propagation node takes syncs from its static peers only.
  ///
  /// Clients can still upload messages to it. It announces itself as inactive, so other nodes
  /// don't peer with it. Python: `LXMRouter.from_static_only`.
  @Locked public var fromStaticOnly = false

  /// The greatest number of peers this node holds.
  ///
  /// Python: `LXMRouter.MAX_PEERS = 20` (`LXMRouter.py:43`), per-node at `:206`.
  public var maxPeers: Int {
    lock.lock()
    defer { lock.unlock() }
    return unsafeMaxPeers
  }
  private var unsafeMaxPeers: Int = LXMRouter.defaultMaxPeers

  /// The highest peering cost this node is willing to pay to peer with a remote.
  ///
  /// Python: `LXMRouter.max_peering_cost` (`:150`), applied at `:2005`.
  @Locked public var maxPeeringCost: Double = LXMRouter.defaultMaxPeeringCost

  /// Propagation destinations this node is always peered with, by destination hash.
  ///
  /// Python: `LXMRouter.static_peers` (`:211-219`). A static peer is the operator's declared
  /// upstream rather than a discovered one, so it is exempt from rotation (`:2092`) and from the
  /// unreachability cull (`:2140`), because discovery cannot replace it.
  public var staticPeers: Set<Data> {
    lock.lock()
    defer { lock.unlock() }
    return unsafeStaticPeers
  }
  private var unsafeStaticPeers: Set<Data> = []

  /// Whether rotation drops only unreachable peers when any exist, rather than considering
  /// merely waiting ones alongside them.
  ///
  /// Python: `LXMRouter.prioritise_rotating_unreachable_peers` (`:167`), consumed at `:2104`.
  @Locked public var prioritiseRotatingUnreachablePeers: Bool = false

  /// The furthest, in hops, a node may be and still be peered with automatically.
  ///
  /// Python: `LXMRouter.AUTOPEER_MAXDEPTH = 4` (`:45`). `lxmd`'s example configuration suggests
  /// 6 (`Utilities/lxmd.py:995`). That is the daemon's suggestion to an operator, not the
  /// router's default, and the port keeps both as the reference has them.
  @Locked public var autopeerMaxdepth: Int = LXMRouter.defaultAutopeerMaxdepth

  /// Remotes whose offers are refused until the recorded time, keyed by propagation destination
  /// hash.
  ///
  /// Python: `LXMRouter.throttled_peers` (`LXMRouter.py:154`).
  public var throttledPeers: [Data: TimeInterval] {
    lock.lock()
    defer { lock.unlock() }
    return unsafeThrottledPeers
  }
  private var unsafeThrottledPeers: [Data: TimeInterval] = [:]

  /// Active inbound propagation links from peers/clients.
  public var activePropagationLinks: [ObjectIdentifier: Link] {
    lock.lock()
    defer { lock.unlock() }
    return unsafeActivePropagationLinks
  }
  private var unsafeActivePropagationLinks: [ObjectIdentifier: Link] = [:]

  /// Link IDs that have been validated as coming from authenticated peers.
  public var validatedPeerLinks: [ObjectIdentifier: Bool] {
    lock.lock()
    defer { lock.unlock() }
    return unsafeValidatedPeerLinks
  }
  private var unsafeValidatedPeerLinks: [ObjectIdentifier: Bool] = [:]

  /// How far an accepted sync offer has got.
  ///
  /// Python: `OFFER_ACCEPTED`, `OFFER_TRANSFERRING`, `OFFER_VALIDATING` (`LXMRouter.py:96-98`).
  enum OfferState: Int, Comparable, Sendable {
    case accepted = 1
    case transferring, validating
    static func < (a: OfferState, b: OfferState) -> Bool { a.rawValue < b.rawValue }
  }
  /// Python: `accepted_offer_links`.
  private var unsafeAcceptedOfferLinks: [ObjectIdentifier: OfferState] = [:]
  /// Senders whose stamp batch is being validated now.
  ///
  /// Python: `validating_pn_stamps_from`.
  private var unsafeValidatingPNStampsFrom: [Data: TimeInterval] = [:]

  /// Postpone a sync offer while another batch of stamps is being validated.
  ///
  /// Python: `propagation_sequential_validation`, default `SEQUENTIAL_VALIDATION`
  /// (`LXMRouter.py:69`, `:2611`).
  @Locked public var propagationSequentialValidation = true
  /// Hold static peers to sequential validation too.
  ///
  /// Python: `STATIC_SEQUENTIAL` (`:70`).
  @Locked public var propagationStaticPeerSequential = false
  /// Postpone a sync offer while this many sync resources are arriving.
  ///
  /// `nil` or 0 sets no limit. Python: `MAX_INBOUND_SYNCS` (`:71`, `:2616`).
  @Locked public var propagationMaxInboundSyncs: Int? = 3

  /// Queue of transient IDs waiting to be distributed to peers.
  ///
  /// Transient IDs awaiting fan-out to peers, each with the peer it arrived from.
  ///
  /// The origin is not decoration: Python queues `[transient_id, from_peer]` and skips that peer
  /// when it fans out (`LXMRouter.py:2469-2486`). A queue of bare IDs offers every message back
  /// to whoever supplied it.
  public var peerDistributionQueue: [(transientID: Data, fromPeer: LXMPeer?)] {
    lock.lock()
    defer { lock.unlock() }
    return unsafePeerDistributionQueue
  }
  private var unsafePeerDistributionQueue: [(transientID: Data, fromPeer: LXMPeer?)] = []

  /// Number of messages received from unpeered clients.
  public var clientPropagationMessagesReceived: Int {
    lock.lock()
    defer { lock.unlock() }
    return unsafeClientPropagationMessagesReceived
  }
  private var unsafeClientPropagationMessagesReceived: Int = 0

  /// Number of messages served to clients.
  public var clientPropagationMessagesServed: Int {
    lock.lock()
    defer { lock.unlock() }
    return unsafeClientPropagationMessagesServed
  }
  private var unsafeClientPropagationMessagesServed: Int = 0

  /// Number of propagation messages from unpeered nodes.
  public var unpeeredPropagationIncoming: Int {
    lock.lock()
    defer { lock.unlock() }
    return unsafeUnpeeredPropagationIncoming
  }
  private var unsafeUnpeeredPropagationIncoming: Int = 0

  /// Bytes received from unpeered propagation sources.
  public var unpeeredPropagationRxBytes: Int {
    lock.lock()
    defer { lock.unlock() }
    return unsafeUnpeeredPropagationRxBytes
  }
  private var unsafeUnpeeredPropagationRxBytes: Int = 0

  // Announce handlers kept alive so ARC doesn't release them.
  private var deliveryAnnounceHandler: LXMFDeliveryAnnounceHandler?
  private var propagationNodeAnnounceHandler: LXMFPropagationAnnounceHandler?

  /// Periodic job timer.
  ///
  /// Mirrors Python's `LXMRouter.jobloop()` / `PROCESSING_INTERVAL = 4`.
  @Locked private var jobTimer: DispatchSourceTimer?

  /// How many job ticks between reaps of `incomingDeliveryResources`.
  ///
  /// Mirrors Python's `LXMRouter.JOB_RESOURCE_INTERVAL = 2` (so every 8 s at
  /// the 4 s processing interval).
  static let jobResourceInterval = 2

  /// Job-loop tick counter, used to phase the resource reap.
  ///
  /// Mirrors Python's `LXMRouter.processing_count`.
  private var processingCount = 0

  /// In-flight inbound message resource transfers, keyed by resource hash.
  ///
  /// Lets a UI show what is currently arriving and cancel it mid-transfer.
  /// Mirrors Python's `LXMRouter.incoming_delivery_resources`.
  private var incomingDeliveryResources: [Data: ResourceTransfer] = [:]

  /// Guards `incomingDeliveryResources`.
  ///
  /// Kept separate from the router's main
  /// `lock` so a resource callback firing on a link's receive thread never
  /// contends with outbound processing.
  /// Mirrors Python's `incoming_delivery_resource_lock`.
  private let incomingDeliveryResourceLock = NSLock()

  // MARK: - Init

  /// Creates a router that sends and receives on `transport`.
  ///
  /// - Parameters:
  ///   - transport: the transport the router runs on.
  ///   - propagationStampCost: what this node demands of messages offered to it. Clamped up to
  ///     `propagationStampCostMin`, mirroring `LXMRouter.py:136`.
  ///   - propagationStampCostFlexibility: how far below the demanded cost an offered stamp may
  ///     fall and still be accepted.
  ///   - peeringCost: what this node charges to peer with it. **Never pass 0**: Python's
  ///     `peering_key_ready` treats a falsy peering cost as permanently unsatisfiable
  ///     (`LXMPeer.py:228`), so a node advertising 0 is one no Python peer can finish
  ///     peering with. It postpones every sync pass forever, with no error on either side.
  public init(
    transport: Transport,
    propagationStampCost: Double = LXMRouter.defaultPropagationStampCost,
    propagationStampCostFlexibility: Double = LXMRouter.defaultPropagationStampCostFlexibility,
    peeringCost: Double = LXMRouter.defaultPeeringCost
  ) {
    self.propagationStampCost = max(propagationStampCost, LXMRouter.propagationStampCostMin)
    self.propagationStampCostFlexibility = propagationStampCostFlexibility
    self.peeringCost = peeringCost
    self.transport = transport
    let delivery = LXMFDeliveryAnnounceHandler(router: self)
    let propagation = LXMFPropagationAnnounceHandler(router: self)
    deliveryAnnounceHandler = delivery
    propagationNodeAnnounceHandler = propagation
    transport.register(announceHandler: delivery)
    transport.register(announceHandler: propagation)
    // LXMF 1.3.0 `LXMRouter.py:216-217`, through the shared instance when this router runs on it.
    for name in LXMRouter.requiredDestinationTypes {
      if let reticulum = Reticulum.getInstance(), reticulum.transport === transport {
        reticulum.wantsDestinationType(name)
      } else {
        transport.wantsDestinationType(name, requester: transport.applicationIdentity.hash)
      }
    }
    startJobLoop()
  }

  deinit {
    jobTimer?.cancel()
    if let delivery = deliveryAnnounceHandler {
      transport.deregister(announceHandler: delivery)
    }
    if let propagation = propagationNodeAnnounceHandler {
      transport.deregister(announceHandler: propagation)
    }
  }

  // MARK: - Job loop (mirrors Python LXMRouter.jobloop / PROCESSING_INTERVAL = 4 s)

  private func startJobLoop() {
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
    // First fire after one interval (no need to run immediately on start).
    timer.schedule(
      deadline: .now() + LXMRouter.processingInterval, repeating: LXMRouter.processingInterval)
    // One line, because the schedule is `jobSchedule` and not this closure: a routine added to
    // the reference is added there, where a test compares it against `LXMRouter.py:880-911`.
    timer.setEventHandler { [weak self] in self?.jobs() }
    timer.resume()
    jobTimer = timer
  }

  // MARK: - Destination registration

  /// Register a local LXMF delivery destination.
  ///
  /// Inbound messages
  /// addressed to this destination is decoded and delivered via
  /// `onMessageReceived`. Mirrors Python's `LXMRouter.register_delivery_identity`.
  ///
  /// - Parameters:
  ///   - identity: The local identity to register.
  ///   - transport: The active `Transport` instance.
  ///   - displayName: Optional human-readable name for this node, included in
  ///     announce app data. Mirrors Python's `display_name` parameter.
  ///   - stampValue: The value the destination's announces are stamped to. `nil` or 0 keeps
  ///     the transport's default. Mirrors Python's `stamp_value` parameter.
  /// - Returns: The registered delivery destination.
  /// - Throws: An error raised while constructing the destination.
  @discardableResult
  public func register(
    identity: Identity, transport: Transport,
    displayName: String? = nil, stampValue: Double? = nil
  ) throws -> Destination {
    let delivery = try Destination(
      identity: identity,
      direction: .in,
      kind: .single,
      appName: appName,
      aspects: ["delivery"]
    )
    // `if stamp_value: delivery_destination.set_value(stamp_value)` (`LXMRouter.py:421`).
    if let stampValue, stampValue != 0 { delivery.setValue(stampValue) }
    delivery.setLinkCost(LXMRouter.deliveryLinkCost)  // LXMF 1.3.0 `LXMRouter.py:422`
    // A path response is announced by the transport, with these (`LXMRouter.py:430-433`).
    delivery.setDefaultAppData { [weak self, hash = delivery.hash] in
      guard let self, self.lock.withLock({ self.deliveryDestinationNames[hash] }) != nil
      else { return nil }
      return self.getAnnounceAppData(destinationHash: hash)
    }
    lock.lock()
    if self.identity == nil { self.identity = identity }
    deliveryDestinations[delivery.hash] = delivery
    if let name = displayName { deliveryDestinationNames[delivery.hash] = name }
    lock.unlock()

    // Enable ratchets when a storage path is configured (mirrors Python register() which
    // always calls enable_ratchets with a per-destination file under storagepath/ratchets/).
    if let storagePath {
      let hexHash = delivery.hash.hexString
      let ratchetFile = URL(fileURLWithPath: storagePath)
        .appendingPathComponent("ratchets")
        .appendingPathComponent("\(hexHash).ratchets")
      _ = try? delivery.enableRatchets(path: ratchetFile)
    }
    if enforceRatchets {
      delivery.enforceRatchets()
    }

    transport.register(destination: delivery)
    transport.onPacketDelivered = { [weak self] packet, dest, _ in
      self?.handleInboundPacket(packet, destination: dest)
    }

    delivery.onLinkEstablished = { [weak self] link in
      self?.deliveryLinkEstablished(link)
    }
    return delivery
  }

  /// Configures a link to carry deliveries to this router: small messages as link packets,
  /// large ones as resources.
  ///
  /// Python: `LXMRouter.delivery_link_established` (`LXMRouter.py:2025-2032`). Runs for each
  /// inbound delivery link, and for an outbound direct link once this router identifies on it.
  private func deliveryLinkEstablished(_ link: Link) {
    link.trackPhyStats = true

    // Small message: plain data packet on the link.
    //
    // Python wire format differences by delivery method:
    //   DIRECT: sender puts self.packed (FULL bytes, dest hash included) on the
    //   link.
    //                 Receiver's delivery_packet: `lxmf_data = data`: no prefix
    //                 added.
    //   OPPORTUNISTIC: sender strips dest hash (`packed[DESTINATION_LENGTH:]`).
    //                   Receiver's delivery_packet: prepends
    //                   `packet.destination.hash + data`.
    //
    // For link-based (DIRECT) delivery, `data` already contains the full packed message.
    // Do NOT prepend destHash. It's already the first 16 bytes of `data`.
    link.onDataReceived = { [weak self] data, inboundLink in
      // Prove receipt immediately. Mirrors Python LXMRouter.delivery_packet
      // which calls `packet.prove()` before any other processing (line 1825).
      // Without this, the sender's PacketReceipt times out and the message is
      // retransmitted in a loop.
      inboundLink.proveInboundData()

      self?.deliverInbound(data, over: inboundLink)
    }

    // Large message: resource transfer (full packed bytes including dest hash).
    link.resourceStrategy = .acceptApp
    // Check per-transfer size limit. Mirrors Python's delivery_resource_advertised.
    link.onResourceAdvertised = { [weak self] resource, _ -> Bool in
      guard let self else { return true }
      if let limitKB = self.deliveryPerTransferLimit {
        return Int(resource.dataSize) <= limitKB * 1000
      }
      return true
    }
    // Register the transfer as it begins so it can be listed and
    // cancelled while it is still arriving.
    // Mirrors Python's `delivery_resource_transfer_began` callback.
    link.onResourceStarted = { [weak self] transfer in
      self?.trackIncomingDeliveryResource(transfer)
    }
    link.onResourceConcluded = { [weak self] data, _, link in
      self?.deliverInbound(data, over: link)
    }
    link.onRemoteIdentified = { [weak self] link, identity in
      self?.deliveryRemoteIdentified(link, identity: identity)
    }
  }

  /// Files an inbound delivery link under the delivery hash of the identity that identified on
  /// it, so this router can send to that identity over the link.
  ///
  /// Python: `LXMRouter.delivery_remote_identified` (`LXMRouter.py:2064-2067`).
  private func deliveryRemoteIdentified(_ link: Link, identity: Identity) {
    let destinationHash = Destination.hash(
      identity: identity, appName: appName, aspects: ["delivery"])
    lock.lock()
    backchannelLinks[destinationHash] = link
    lock.unlock()
  }

  // MARK: - Delivery destination announce API

  /// Update the display name for an already-registered delivery destination.
  ///
  /// The new name is embedded in the next `announce()` call; it does not
  /// trigger an announce itself.  Pass `nil` to remove the name.
  ///
  /// Mirrors the Python attribute assignment `lxmf_destination.display_name = name`.
  public func setDisplayName(_ name: String?, forDestinationHash hash: Data) {
    lock.lock()
    defer { lock.unlock() }
    guard deliveryDestinations[hash] != nil else { return }
    if let name, !name.isEmpty {
      deliveryDestinationNames[hash] = name
    } else {
      deliveryDestinationNames.removeValue(forKey: hash)
    }
  }

  /// Build the msgpack announce app data for a registered delivery destination.
  ///
  /// Format: `[display_name, ceil(stamp_cost), [SF_COMPRESSION], stamp_cost]`, the cost quantized
  /// and `nil` when unset. Index 1 is for readers older than LXMF 1.3.0.
  ///
  /// Returns `nil` for destinations that have not been registered with this router.
  ///
  /// Mirrors Python's `LXMRouter.get_announce_app_data(destination_hash)` (LXMF 1.3.0
  /// `LXMRouter.py:1163-1182`).
  public func getAnnounceAppData(destinationHash: Data) -> Data? {
    lock.lock()
    defer { lock.unlock() }
    guard deliveryDestinations[destinationHash] != nil else { return nil }

    // Display name: UTF-8 bytes or nil
    let displayNameValue: MsgPack.Value
    if let name = deliveryDestinationNames[destinationHash],
      let bytes = name.data(using: .utf8)
    {
      displayNameValue = .bytes(bytes)
    } else {
      displayNameValue = .nil
    }

    var ceiling = MsgPack.Value.nil
    var stampCost = MsgPack.Value.nil
    if let cost = inboundStampCosts[destinationHash], cost > 0,
      cost < Double(Transport.stampCostCap)
    {
      let quantized = Stamps.quantizeCost(cost)
      ceiling = .int(Int64(quantized.rounded(.up)))
      stampCost = .double(quantized)
    }

    // Supported functionality flags (Python: peer_data[2] = [SF_COMPRESSION])
    let supportedFunctionality: MsgPack.Value = .array([.uint(UInt64(sfCompression))])

    return MsgPack.encode(
      .array([displayNameValue, ceiling, supportedFunctionality, stampCost]))
  }

  /// The metadata map a propagation node announces, in the reference's key order.
  ///
  /// The implementation name and version go in as strings, and the name, when set and not
  /// empty, as UTF-8 bytes.
  ///
  /// Python: `get_propagation_node_announce_metadata()` (`LXMRouter.py:325-330`).
  public func getPropagationNodeAnnounceMetadata() -> [(MsgPack.Value, MsgPack.Value)] {
    var metadata: [(MsgPack.Value, MsgPack.Value)] = [
      (.uint(UInt64(pnMetaImplName)), .string(pnImplementationName)),
      (.uint(UInt64(pnMetaVersion)), .string(lxmfSwiftVersion)),
    ]
    if let name, !name.isEmpty {
      metadata.append((.uint(UInt64(pnMetaName)), .bytes(Data(name.utf8))))
    }
    return metadata
  }

  /// Build the msgpack announce app data for the propagation destination.
  ///
  /// Format: `[False, timestamp, nodeState, perTransferLimit, perSyncLimit, ceil([stampCost,
  /// flexibility, peeringCost]), metadata, [stampCost, flexibility, peeringCost]]`. Index 5 is for
  /// readers older than LXMF 1.3.0.
  ///
  /// Mirrors Python's `LXMRouter.get_propagation_node_app_data()` (LXMF 1.3.0
  /// `LXMRouter.py:387-401`).
  public func getPropagationNodeAppData() -> Data {
    let ts = Int64(Date().timeIntervalSince1970)
    let nodeState = isPropagationNode && !fromStaticOnly
    // Python validation requires int(data[3]) and int(data[4]) to succeed, so nil is
    // rejected. Use Python's default PROPAGATION_LIMIT=256 and SYNC_LIMIT=10240 when
    // unset.
    let perTransferLimit: MsgPack.Value = .int(Int64(propagationPerTransferLimit ?? 256))
    let perSyncLimit: MsgPack.Value = .int(Int64(propagationPerSyncLimit ?? 10240))
    let costs = [propagationStampCost, propagationStampCostFlexibility, peeringCost]
    let ceilings = MsgPack.Value.array(costs.map { .int(Int64($0.rounded(.up))) })
    let metaMap: MsgPack.Value = .map(getPropagationNodeAnnounceMetadata())
    return MsgPack.encode(
      .array([
        .bool(false),  // 0: legacy PN support flag
        .int(ts),  // 1: current timebase
        .bool(nodeState),  // 2: node active flag
        perTransferLimit,  // 3: per-transfer limit (KB or nil)
        perSyncLimit,  // 4: per-sync limit (KB or nil)
        ceilings,  // 5: the costs' ceilings
        metaMap,  // 6: node metadata dict
        .array(costs.map { .double($0) }),  // 7: [stampCost, flexibility, peeringCost]
      ]))
  }

  /// Announce the propagation destination with current app data.
  ///
  /// Mirrors Python's `LXMRouter.announce_propagation_node()`.
  @discardableResult
  public func announcePropagationNode(attachedInterface: (any Interface)? = nil) throws
    -> PacketReceipt?
  {
    guard let propDest = propagationDestination else { return nil }
    let appData = getPropagationNodeAppData()
    // Announced only when someone other than the node may use it (LXMF 1.3.2
    // `LXMRouter.py:407`).
    if lock.withLock({ controlAllowedList.count > 1 }) {
      _ = try controlDestination?.announce(attachedInterface: attachedInterface)
    }
    return try propDest.announce(appData: appData, attachedInterface: attachedInterface)
  }

  /// Announce a registered delivery destination with the current app data.
  ///
  /// A no-op if `destinationHash` is not registered.
  ///
  /// Mirrors Python's `LXMRouter.announce(destination_hash, attached_interface=None)`.
  public func announce(
    destinationHash: Data,
    attachedInterface: (any Interface)? = nil
  ) throws {
    lock.lock()
    let dest = deliveryDestinations[destinationHash]
    lock.unlock()
    guard let dest else { return }
    let appData = getAnnounceAppData(destinationHash: destinationHash)
    _ = try dest.announce(appData: appData, attachedInterface: attachedInterface)
  }

  /// Returns `true` if this router holds a direct link or a backchannel to `destinationHash`.
  ///
  /// Mirrors Python's `LXMRouter.delivery_link_available(destination_hash)`
  /// (`LXMRouter.py:769-771`).
  public func deliveryLinkAvailable(destinationHash: Data) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return directLinks[destinationHash] != nil || backchannelLinks[destinationHash] != nil
  }

  /// Returns the stamp cost required by the configured outbound propagation node,
  /// or `nil` if the cost cannot be determined from cached announce data.
  ///
  /// This is the synchronous variant: it reads from `Identity.recallAppData` only.
  /// If no app data has been cached yet, the caller should request a path to the
  /// propagation node and retry later.
  ///
  /// Mirrors the cached-read path of Python's `LXMRouter.get_outbound_propagation_cost()`
  /// (LXMF 1.3.0 `LXMRouter.py:494-519`), which clamps the cost to `0...STAMP_COST_CAP`.
  public func getOutboundPropagationCost() -> Double? {
    guard let pnHash = outboundPropagationNode else { return nil }
    let appData = transport.recallAppData(forDestination: pnHash)
    return pnStampCostFromAppData(appData).map { max(0, min($0, Double(Transport.stampCostCap))) }
  }

  /// The stamp cost of an outbound message, or nil when it holds an outbound ticket.
  ///
  /// Looks in the outbound queue, then the deferred-stamp queue. Returns nil for a hash
  /// neither holds. Python: `get_outbound_lxm_stamp_cost()` (`LXMRouter.py:2138-2150`).
  public func getOutboundLxmStampCost(_ lxmHash: Data) -> Double? {
    guard let message = pendingMessage(lxmHash) else { return nil }
    return message.outboundTicket == nil ? message.stampCost : nil
  }

  /// The propagation stamp cost an outbound message was stamped for, if any.
  ///
  /// Python: `get_outbound_lxm_propagation_stamp_cost()` (`LXMRouter.py:2152-2161`).
  public func getOutboundLxmPropagationStampCost(_ lxmHash: Data) -> Double? {
    pendingMessage(lxmHash)?.propagationTargetCost
  }

  private func pendingMessage(_ lxmHash: Data) -> LXMessage? {
    lock.lock()
    defer { lock.unlock() }
    return unsafePendingOutbound.first { $0.messageID == lxmHash }
      ?? unsafePendingDeferredStamps.first { $0.messageID == lxmHash }
  }

  /// The outbound node's stamp cost, waiting for its announce when none is cached.
  ///
  /// Requests a path first, and blocks for up to `effectivePathRequestWait()`.
  ///
  /// Python: `get_outbound_propagation_cost()` (`LXMRouter.py:495-520`).
  func outboundPropagationCostAwaitingPath() -> Double? {
    if let cost = getOutboundPropagationCost() { return cost }
    guard let pnHash = outboundPropagationNode else { return nil }
    _ = requestPath(pnHash)
    let deadline = Date().addingTimeInterval(effectivePathRequestWait())
    while transport.recallAppData(forDestination: pnHash) == nil && Date() < deadline {
      Thread.sleep(forTimeInterval: 0.5)
    }
    return getOutboundPropagationCost()
  }

  // MARK: - Ticket API

  /// Store an outbound ticket received from a remote router.
  ///
  /// Mirrors Python's `LXMRouter.remember_ticket(destination_hash, ticket_entry)`.
  ///
  /// - Parameters:
  ///   - destinationHash: The destination whose router issued this ticket.
  ///   - expiry: Absolute Unix timestamp when the ticket expires.
  ///   - ticket: The raw ticket bytes (`LXMessage.ticketLength` = 16 bytes).
  public func rememberTicket(
    destinationHash: Data,
    expiry: TimeInterval,
    ticket: Data
  ) {
    lock.lock()
    outboundTickets[destinationHash] = (expiry: expiry, ticket: ticket)
    lock.unlock()
    saveAvailableTickets()  // persist across restarts
  }

  /// Return a valid outbound ticket for `destinationHash`, or `nil` if none exists
  /// or the stored ticket has expired.
  ///
  /// Mirrors Python's `LXMRouter.get_outbound_ticket(destination_hash)`.
  public func getOutboundTicket(destinationHash: Data) -> Data? {
    lock.lock()
    defer { lock.unlock() }
    guard let entry = outboundTickets[destinationHash],
      entry.expiry > Date().timeIntervalSince1970
    else { return nil }
    return entry.ticket
  }

  /// Return the expiry timestamp of the stored outbound ticket for `destinationHash`,
  /// or `nil` if no valid ticket exists.
  ///
  /// Mirrors Python's `LXMRouter.get_outbound_ticket_expiry(destination_hash)`.
  public func getOutboundTicketExpiry(destinationHash: Data) -> TimeInterval? {
    lock.lock()
    defer { lock.unlock() }
    guard let entry = outboundTickets[destinationHash],
      entry.expiry > Date().timeIntervalSince1970
    else { return nil }
    return entry.expiry
  }

  /// Generate (or reuse) an inbound ticket for `destinationHash` with `expiry` seconds
  /// of validity.
  ///
  /// Returns `(expiry, ticket)` or `nil` if a ticket was recently delivered.
  ///
  /// Reuses an existing ticket when it has more than `LXMessage.ticketRenew` seconds left.
  ///
  /// Mirrors Python's `LXMRouter.generate_ticket(destination_hash, expiry)`.
  @discardableResult
  public func generateTicket(
    destinationHash: Data,
    expiry: TimeInterval = LXMessage.ticketExpiry
  )
    -> (expiry: TimeInterval, ticket: Data)?
  {
    // Manual unlock (not `defer`) so a new ticket can be persisted outside the
    // lock, because `NSLock` is not reentrant and `saveAvailableTickets`
    // reacquires it.
    lock.lock()
    let now = Date().timeIntervalSince1970

    // Respect the minimum interval between ticket deliveries.
    if let lastDelivery = lastDeliveries[destinationHash],
      (now - lastDelivery) < LXMessage.ticketInterval
    {
      lock.unlock()
      return nil
    }

    // Reuse an existing inbound ticket if it has enough validity remaining.
    if let existing = inboundTickets[destinationHash] {
      for (ticket, ticketExpiry) in existing {
        let validityLeft = ticketExpiry - now
        if validityLeft > LXMessage.ticketRenew {
          lock.unlock()
          return (expiry: ticketExpiry, ticket: ticket)
        }
      }
    }

    // Generate a new random ticket.
    let newTicket = SecureRandom.bytes(LXMessage.ticketLength)
    let newExpiry = now + expiry

    inboundTickets[destinationHash, default: [:]][newTicket] = newExpiry
    lock.unlock()
    saveAvailableTickets()  // persist the newly issued ticket across restarts
    return (expiry: newExpiry, ticket: newTicket)
  }

  /// Return the list of valid inbound tickets for `destinationHash`, or `nil` if none.
  ///
  /// Mirrors Python's `LXMRouter.get_inbound_tickets(destination_hash)`.
  public func getInboundTickets(destinationHash: Data) -> [Data]? {
    lock.lock()
    defer { lock.unlock() }
    let now = Date().timeIntervalSince1970
    guard let tickets = inboundTickets[destinationHash] else { return nil }
    let valid = tickets.compactMap { (ticket, expiry) -> Data? in
      expiry > now ? ticket : nil
    }
    return valid.isEmpty ? nil : valid
  }

  /// Sweep expired tickets from both outbound and inbound stores.
  ///
  /// Outbound: remove if `expiry < now`.
  /// Inbound: remove if `expiry + ticketGrace < now`.
  ///
  /// Mirrors Python's `LXMRouter.clean_available_tickets()`.
  func cleanAvailableTickets() {
    lock.lock()
    defer { lock.unlock() }
    let now = Date().timeIntervalSince1970

    // Clean outbound tickets
    outboundTickets = outboundTickets.filter { $0.value.expiry > now }

    // Clean inbound tickets (respects grace period)
    inboundTickets = inboundTickets.mapValues { tickets in
      tickets.filter { $0.value + LXMessage.ticketGrace > now }
    }.filter { !$0.value.isEmpty }
  }

  /// Destinations with a ticket this router can use or has issued.
  var ticketCount: Int { lock.withLock { outboundTickets.count + inboundTickets.count } }

  // MARK: - Authentication API

  /// Returns whether authentication is required for inbound messages.
  ///
  /// Mirrors Python's `LXMRouter.requires_authentication()`.
  public func requiresAuthentication() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return authRequired
  }

  /// Set whether authentication is required.
  ///
  /// Mirrors Python's `LXMRouter.set_authentication(required)`.
  public func setAuthentication(required: Bool) {
    lock.lock()
    authRequired = required
    lock.unlock()
  }

  /// Add an identity hash to the allow-list.
  ///
  /// Mirrors Python's `LXMRouter.allow(identity_hash)`.
  public func allow(identityHash: Data) {
    lock.lock()
    defer { lock.unlock() }
    allowedList.insert(identityHash)
  }

  /// Remove an identity hash from the allow-list.
  ///
  /// Mirrors Python's `LXMRouter.disallow(identity_hash)`.
  public func disallow(identityHash: Data) {
    lock.lock()
    defer { lock.unlock() }
    allowedList.remove(identityHash)
  }

  /// Let an identity read this propagation node's statistics and control its peers.
  ///
  /// `lxmd --status`, `--sync` and `--break` use it from another machine.
  /// Mirrors Python's `LXMRouter.allow_control(identity_hash)`.
  public func allowControl(identityHash: Data) {
    lock.lock()
    defer { lock.unlock() }
    controlAllowedList.insert(identityHash)
  }

  /// Withdraw what ``allowControl(identityHash:)`` granted.
  ///
  /// Mirrors Python's `LXMRouter.disallow_control(identity_hash)`.
  public func disallowControl(identityHash: Data) {
    lock.lock()
    defer { lock.unlock() }
    controlAllowedList.remove(identityHash)
  }

  /// Returns `true` if the given hash is on the allow-list.
  public func isAllowed(identityHash: Data) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return allowedList.contains(identityHash)
  }

  // MARK: - Stamp cost management

  /// Store per-destination inbound stamp cost.
  ///
  /// A cost below 1 clears it. A cost at or above `Transport.stampCostCap` is refused, and the
  /// previous cost stays.
  ///
  /// Mirrors Python's `LXMRouter.set_inbound_stamp_cost(destination_hash, stamp_cost)` (LXMF
  /// 1.3.0 `LXMRouter.py:444-463`).
  ///
  /// - Returns: `false` for an unregistered destination or a refused cost.
  @discardableResult
  public func setInboundStampCost(destinationHash: Data, stampCost: Double?) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard deliveryDestinations[destinationHash] != nil else { return false }
    guard let stampCost, stampCost >= 1 else {
      inboundStampCosts[destinationHash] = nil
      return true
    }
    guard stampCost < Double(Transport.stampCostCap) else { return false }
    inboundStampCosts[destinationHash] = stampCost
    return true
  }

  /// Return the outbound stamp cost for a destination, or `nil` if unknown.
  ///
  /// Mirrors Python's `LXMRouter.get_outbound_stamp_cost(destination_hash)`.
  public func getOutboundStampCost(destinationHash: Data) -> Double? {
    lock.lock()
    defer { lock.unlock() }
    return outboundStampCosts[destinationHash]?.cost
  }

  /// Store the stamp cost a delivery announce carried, or `nil` when it carried none.
  ///
  /// A changed cost is saved at once; an unchanged one only refreshes its time, which the
  /// stamp-cost job saves (`LXMRouter.py:1012-1017`).
  ///
  /// Python: `update_stamp_cost(destination_hash, stamp_cost)` (`LXMRouter.py:1156-1163`).
  public func setOutboundStampCost(destinationHash: Data, stampCost: Double?) {
    lock.lock()
    let changed = outboundStampCosts[destinationHash].map { $0.cost != stampCost } ?? true
    outboundStampCosts[destinationHash] = (Date().timeIntervalSince1970, stampCost)
    stampCostsDirty = !changed
    lock.unlock()
    if changed { saveOutboundStampCosts() }
  }

  /// Drop stamp costs not heard for `stampCostExpiry`, and save them if anything changed.
  ///
  /// Python: `clean_outbound_stamp_costs()` (`LXMRouter.py:1455-1478`) and the save in the
  /// stamp-cost job (`:1012-1017`).
  func cleanOutboundStampCosts() {
    let cutoff = Date().timeIntervalSince1970 - Self.stampCostExpiry
    lock.lock()
    let before = outboundStampCosts.count
    outboundStampCosts = outboundStampCosts.filter { $0.value.time > cutoff }
    let save = stampCostsDirty || outboundStampCosts.count != before
    lock.unlock()
    if save { saveOutboundStampCosts() }
  }

  /// Test helper: a stamp cost heard at `time`.
  func seedOutboundStampCost(_ destinationHash: Data, cost: Double?, at time: TimeInterval) {
    lock.lock()
    outboundStampCosts[destinationHash] = (time, cost)
    lock.unlock()
  }

  // MARK: - Priority list API

  /// Add a destination hash to the priority delivery list.
  ///
  /// Mirrors Python's `LXMRouter.prioritise(destination_hash)`.
  public func prioritise(destinationHash: Data) {
    if !prioritisedList.contains(destinationHash) { prioritisedList.append(destinationHash) }
  }

  /// Remove a destination hash from the priority delivery list.
  ///
  /// Mirrors Python's `LXMRouter.unprioritise(destination_hash)`.
  public func unprioritise(destinationHash: Data) {
    prioritisedList.removeAll { $0 == destinationHash }
  }

  /// Returns `true` if the given destination hash is on the priority list.
  public func isPrioritised(destinationHash: Data) -> Bool {
    prioritisedList.contains(destinationHash)
  }

  // MARK: - Stamp enforcement API

  /// Enable stamp enforcement for inbound messages.
  ///
  /// Mirrors Python's `LXMRouter.enforce_stamps()`.
  public func enforceStamps() { stampsEnforced = true }

  /// Disable stamp enforcement for inbound messages.
  ///
  /// Mirrors Python's `LXMRouter.ignore_stamps()`.
  public func ignoreStamps() { stampsEnforced = false }

  /// Returns whether stamp enforcement is currently active.
  public func isEnforcingStamps() -> Bool { stampsEnforced }

  // MARK: - Ignore list API

  /// Add a destination hash to the ignore list (inbound messages are silently dropped).
  ///
  /// Mirrors Python's `LXMRouter.ignore(destination_hash)`.
  public func ignoreDestination(destinationHash: Data) {
    if !ignoredList.contains(destinationHash) { ignoredList.append(destinationHash) }
  }

  /// Remove a destination hash from the ignore list.
  ///
  /// Mirrors Python's `LXMRouter.unignore(destination_hash)`.
  public func unignoreDestination(destinationHash: Data) {
    ignoredList.removeAll { $0 == destinationHash }
  }

  /// Returns `true` if the given destination hash is on the ignore list.
  public func isIgnoringDestination(destinationHash: Data) -> Bool {
    ignoredList.contains(destinationHash)
  }

  // MARK: - Message lifecycle

  /// Returns `true` if a message with the given transient ID has been delivered locally.
  ///
  /// Mirrors Python's `LXMRouter.has_message(transient_id)`.
  public func hasMessage(transientID: Data) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return locallyDeliveredTransientIDs[transientID] != nil
  }

  // MARK: - Inbound message resource transfers
  //
  // A large inbound message arrives as a Resource, which can take a long time over a slow or
  // multi-hop path. Tracking the transfers in flight lets a UI show what is arriving and lets the
  // user cancel one.

  /// Whether a transfer is still running (Python's `status < RNS.Resource.COMPLETE`).
  private static func isActive(_ transfer: ResourceTransfer) -> Bool {
    switch transfer.status {
    case .complete, .rejected, .failed: return false
    default: return true
    }
  }

  /// Record an inbound delivery resource as it starts transferring.
  ///
  /// Mirrors Python's `delivery_resource_transfer_began`.
  private func trackIncomingDeliveryResource(_ transfer: ResourceTransfer) {
    incomingDeliveryResourceLock.lock()
    incomingDeliveryResources[transfer.resourceHash] = transfer
    incomingDeliveryResourceLock.unlock()
  }

  /// The keys currently in the in-flight registry, snapshot under the lock.
  ///
  /// Test hook: `inboundResources()` filters to active transfers and so cannot
  /// tell "two transfers filed under one key" apart from "one transfer".
  func inboundRegistryKeys() -> [Data] {
    incomingDeliveryResourceLock.lock()
    defer { incomingDeliveryResourceLock.unlock() }
    return Array(incomingDeliveryResources.keys)
  }

  /// Drop concluded entries from the in-flight registry.
  ///
  /// Without this the
  /// registry grows for the lifetime of the router.
  /// Mirrors Python's `LXMRouter.clean_resource_tracking()`.
  func cleanResourceTracking() {
    incomingDeliveryResourceLock.lock()
    for (hash, transfer) in incomingDeliveryResources where !LXMRouter.isActive(transfer) {
      incomingDeliveryResources.removeValue(forKey: hash)
    }
    incomingDeliveryResourceLock.unlock()
  }

  /// Number of inbound message transfers currently in progress.
  ///
  /// Mirrors Python's `LXMRouter.inbound_count()`.
  public func inboundCount() -> Int {
    incomingDeliveryResourceLock.lock()
    defer { incomingDeliveryResourceLock.unlock() }
    return incomingDeliveryResources.values.filter(LXMRouter.isActive).count
  }

  /// The inbound message transfers currently in progress.
  ///
  /// Mirrors Python's `LXMRouter.inbound_resources()`.
  public func inboundResources() -> [ResourceTransfer] {
    incomingDeliveryResourceLock.lock()
    defer { incomingDeliveryResourceLock.unlock() }
    return incomingDeliveryResources.values.filter(LXMRouter.isActive)
  }

  /// Cancel one in-flight inbound message transfer.
  /// - Returns: `true` if a running transfer was cancelled; `false` if it is
  ///   unknown or already concluded.
  /// Mirrors Python's `LXMRouter.cancel_inbound(resource_hash)`.
  @discardableResult
  public func cancelInbound(resourceHash: Data) -> Bool {
    incomingDeliveryResourceLock.lock()
    let transfer = incomingDeliveryResources[resourceHash]
    incomingDeliveryResourceLock.unlock()
    guard let transfer else { return false }
    guard LXMRouter.isActive(transfer) else { return false }
    // cancel() is called outside the lock: it reaches into the link to emit
    // a cancel packet and may re-enter this router's own resource callbacks.
    transfer.cancel()
    return true
  }

  /// Cancel every in-flight inbound message transfer.
  /// - Returns: how many were cancelled.
  /// Mirrors Python's `LXMRouter.cancel_all_inbound()`.
  @discardableResult
  public func cancelAllInbound() -> Int {
    let active = inboundResources()
    for transfer in active { transfer.cancel() }
    return active.count
  }

  /// Cancel a pending outbound message by its `messageID`.
  ///
  /// Sets state to `.cancelled` and removes it from the pending queue.
  /// Mirrors Python's `LXMRouter.cancel_outbound(message_id)`.
  public func cancelOutbound(messageID: Data, state: LXMessage.State = .cancelled) {
    // `LXMRouter.py:1945-1950`: the stamp job drops a cancelled message and reports it.
    lock.lock()
    let deferred = unsafePendingDeferredStamps.first { $0.messageID == messageID }
    let pending = unsafePendingOutbound.first { $0.messageID == messageID }
    lock.unlock()
    deferred?.state = state

    guard let pending else { return }
    pending.state = state
    pending.resourceTransfer?.cancel()
    triggerOutbound()
  }

  /// Returns the delivery progress (0.0 to 1.0) for a pending message identified by
  /// hash, or `nil` if no such message is pending.
  ///
  /// A message waiting for a deferred stamp counts as pending.
  ///
  /// Mirrors Python's `LXMRouter.get_outbound_progress(lxm_hash)` (`LXMRouter.py:1866-1875`).
  public func getOutboundProgress(lxmHash: Data) -> Double? {
    lock.lock()
    defer { lock.unlock() }
    return (unsafePendingOutbound + unsafePendingDeferredStamps).first { $0.hash == lxmHash }?
      .progress
  }

  // MARK: - URI ingestion

  /// Decode a `lxm://` URI and deliver the contained message locally.
  ///
  /// Mirrors Python's `LXMRouter.ingest_lxm_uri(uri)` (`LXMRouter.py:2542-2562`), which
  /// hands the decoded bytes to `lxmf_propagation(..., is_paper_message=True)` and so
  /// down the same `lxmf_delivery` path as every other inbound route: the payload is
  /// decrypted with the addressed delivery destination (`:2503-2504`), and ticket
  /// ingest, the ignore list and duplicate suppression all apply. Stamp enforcement is
  /// waived for paper messages (`:2489`, `is_paper_message → no_stamp_enforcement`).
  ///
  /// Always go through that path. Calling the application callback directly would deliver an
  /// ignored sender's message, and would deliver a QR code twice when it's scanned twice.
  ///
  /// - Returns: `true` when the message was delivered to the application, `false` when
  ///   the inbound path dropped it (ignored sender, duplicate, failed stamp).
  /// - Throws: `invalidURI` for a malformed or wrong-scheme URI,
  ///   `noMatchingDeliveryDestination` when the message is addressed to a destination
  ///   this router does not host, `paperDecryptionFailed` when it cannot be decrypted.
  @discardableResult
  public func ingestLXMURI(_ uri: String) throws -> Bool {
    let paperData = try LXMessage.paperData(fromURI: uri)
    let destHash = Data(paperData.prefix(LXMessage.destinationLength))
    let ciphertext = Data(paperData.dropFirst(LXMessage.destinationLength))

    lock.lock()
    let destination = deliveryDestinations[destHash]
    lock.unlock()
    guard let destination else {
      // Python returns True here having done nothing (it would queue the message for propagation,
      // which a paper message never is). This port throws, because a scanned QR code addressed
      // elsewhere wasn't ingested.
      throw LXMessage.LXMessageError.noMatchingDeliveryDestination
    }
    guard let plaintext = try? destination.decrypt(ciphertext) else {
      throw LXMessage.LXMessageError.paperDecryptionFailed
    }

    return deliverInbound(
      destHash + plaintext, method: .paper, ratchetID: destination.latestRatchetID,
      noStampEnforcement: true)
  }

  // MARK: - Path requests and attempt timing

  /// A full round trip for one MTU on the slowest online interface, plus one hop's grace, or
  /// zero when no bitrate is known.
  ///
  /// Python: `medium_path_timeout()` (`LXMRouter.py:1754-1756`). Python asks
  /// `RNS.Reticulum.get_instance()`, which a shared-instance client forwards to the daemon. This
  /// router asks the transport it was built with.
  public func mediumPathTimeout() -> TimeInterval {
    transport.mediumPathTimeout()
  }

  /// A delivery round trip to `destinationHash`: twice the first hop's MTU time plus one hop's
  /// grace, or `mediumPathTimeout()` when there's no path.
  ///
  /// Python: `destination_round_trip(destination_hash)` (`LXMRouter.py:1758-1763`).
  public func destinationRoundTrip(_ destinationHash: Data) -> TimeInterval {
    guard transport.hasPath(to: destinationHash) else { return mediumPathTimeout() }
    let perHop = Constants.defaultPerHopTimeout
    let mtuTime = transport.firstHopTimeout(for: destinationHash) - perHop
    return 2 * max(mtuTime, 0) + perHop
  }

  /// How long to wait for a path request's answer: `pathRequestWait`, or longer when the slowest
  /// medium needs it.
  ///
  /// Python: `path_request_wait()` (`LXMRouter.py:1765-1766`).
  public func effectivePathRequestWait() -> TimeInterval {
    max(LXMRouter.pathRequestWait, mediumPathTimeout())
  }

  /// Whether an online interface runs below `slowInterfaceBitrate`.
  ///
  /// Python: `slow_interface_online()` (`LXMRouter.py:1768-1771`).
  public func slowInterfaceOnline() -> Bool {
    guard let bitrate = transport.lowestInterfaceBitrate else { return false }
    return bitrate < LXMRouter.slowInterfaceBitrate
  }

  /// Requests a path to `destinationHash` unless this router requested one inside the debounce
  /// window, and returns whether it sent the request.
  ///
  /// The window is `pathRequestDebounce` while a slow interface is online, and
  /// `effectivePathRequestWait()` otherwise. Every path request the router and its peers make
  /// goes through here.
  ///
  /// Python: `request_path(destination_hash)` (`LXMRouter.py:1773-1786`).
  @discardableResult
  public func requestPath(_ destinationHash: Data) -> Bool {
    let window =
      slowInterfaceOnline() ? LXMRouter.pathRequestDebounce : effectivePathRequestWait()
    pathRequestLock.lock()
    let now = Date().timeIntervalSince1970
    if let last = unsafePathRequestTimes[destinationHash], now - last < window {
      pathRequestLock.unlock()
      return false
    }
    unsafePathRequestTimes = unsafePathRequestTimes.filter { now - $0.value < window }
    unsafePathRequestTimes[destinationHash] = now
    pathRequestLock.unlock()

    try? transport.requestPath(for: destinationHash)
    return true
  }

  /// Whether this router requested a path to `destinationHash` within
  /// `effectivePathRequestWait()`.
  ///
  /// Python: `path_request_pending(destination_hash)` (`LXMRouter.py:1788-1792`).
  public func pathRequestPending(_ destinationHash: Data) -> Bool {
    let window = effectivePathRequestWait()
    pathRequestLock.lock()
    defer { pathRequestLock.unlock() }
    guard let last = unsafePathRequestTimes[destinationHash] else { return false }
    return Date().timeIntervalSince1970 - last < window
  }

  /// Records a path request this router makes without the debounce.
  ///
  /// The stale-path rediscovery records its request here before dropping the path
  /// (`LXMRouter.py:2827`).
  private func recordPathRequest(_ destinationHash: Data) {
    pathRequestLock.lock()
    unsafePathRequestTimes[destinationHash] = Date().timeIntervalSince1970
    pathRequestLock.unlock()
  }

  // MARK: - Outbound

  /// Enqueue a message for delivery.
  ///
  /// Call `processOutbound()` to attempt
  /// sending, or set up a periodic timer to drive delivery retries.
  ///
  /// Throws an `IOError` if the message's desired method is `.propagated` but no
  /// `outboundPropagationNode` is configured, as Python `LXMRouter.handle_outbound()` does.
  public func send(_ message: LXMessage) throws {
    if message.desiredMethod == .propagated && outboundPropagationNode == nil {
      message.state = .failed
      throw LXMRouterError.noPropagationNode
    }

    // Wire in stored outbound ticket before packing so the cheap ticket stamp
    // is used instead of proof-of-work.
    // Mirrors Python: lxmessage.outbound_ticket = self.get_outbound_ticket(destination_hash)
    if message.packed == nil {
      let destHash = message.destinationHash

      // Auto-configure stamp cost from stored announce data if not already set.
      // Mirrors Python handle_outbound() lines 1651-1655.
      if message.stampCost == nil, let cost = getOutboundStampCost(destinationHash: destHash) {
        message.stampCost = cost
      }

      if let ticket = getOutboundTicket(destinationHash: destHash) {
        message.outboundTicket = ticket
        // A ticket stamp costs nothing to make (`LXMRouter.py:1833-1835`).
        message.deferStamp = false
      }

      // If requested, generate an inbound ticket and attach it to the message fields
      // so the recipient can reply without generating a stamp.
      // Mirrors Python: if lxmessage.include_ticket → self.generate_ticket(dest) → fields[FIELD_TICKET]
      if message.includeTicket {
        if let entry = generateTicket(destinationHash: destHash) {
          let ticketFieldKey = Int(Field.ticket.rawValue)
          message.fields[ticketFieldKey] = [entry.expiry, entry.ticket] as [Any]
        }
      }

      try message.pack()
    }

    // LXMRouter.py:1845-1850: an opportunistic message to a destination with no path
    // requests one up front, and waits for it rather than trying a pathless attempt first.
    var unknownPathRequested = false
    if message.method == .opportunistic && !transport.hasPath(to: message.destinationHash) {
      requestPath(message.destinationHash)
      scheduleAttempt(message, destinationHash: message.destinationHash, pathRequest: true)
      unknownPathRequested = true
    }

    // LXMRouter.py:1854-1856.
    if message.stampCost == nil { message.deferStamp = false }

    // LXMRouter.py:1858-1864: a message that still needs a stamp waits for the stamp job.
    let deferred =
      message.deferStamp || (message.desiredMethod == .propagated && message.deferPropagationStamp)
    message.state = .outbound
    lock.lock()
    if deferred {
      unsafePendingDeferredStamps.append(message)
    } else {
      unsafePendingOutbound.append(message)
    }
    lock.unlock()

    if deferred {
      // Port-only: Python leaves the message for the next jobs tick, up to 4 s away
      // (`LXMRouter.py:895-896`).
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        self?.processDeferredStamps()
      }
    } else if !unknownPathRequested {
      // LXMRouter.py:1857-1861.
      triggerOutbound()
    }
  }

  /// Drive the outbound delivery queue.
  ///
  /// Safe to call from any thread. A call made while another pass runs returns `false` at once.
  /// Mirrors Python's `LXMRouter.process_outbound()` (`LXMRouter.py:2754-2756`).
  @discardableResult
  public func processOutbound() -> Bool {
    guard outboundProcessingLock.try() else { return false }
    defer { outboundProcessingLock.unlock() }
    lock.lock()
    let snapshot = unsafePendingOutbound
    lock.unlock()

    for msg in snapshot {
      switch msg.state {
      // `.sent` is not here: for an opportunistic message it means only that the packet
      // left, and the reference keeps it queued for another attempt until the receipt's proof
      // marks it DELIVERED (`LXMRouter.py:2758`, `LXMessage.py:472-479`).
      case .delivered:
        removePending(msg)
        msg.onDelivery?(msg)
        identifyBackchannel(after: msg)
      case .rejected, .cancelled:
        removePending(msg)
        msg.onFailed?(msg)
      case .failed:
        removePending(msg)
        msg.onFailed?(msg)
      case .outbound, .sending, .sent:
        attemptDelivery(msg)
      default:
        break
      }
    }
    return true
  }

  /// Runs a pass now, or once the pass in progress ends.
  ///
  /// The pass in progress may have passed over a message the caller just brought forward.
  /// Python's triggers wait it out rather than leave the message for the next jobs tick
  /// (`Handlers.py:29`, `:51`, `LXMRouter.py:1859`).
  func triggerOutbound() {
    guard !processOutbound() else { return }
    DispatchQueue.global(qos: .utility).async { [weak self] in
      guard let self else { return }
      self.outboundProcessingLock.lock()
      self.outboundProcessingLock.unlock()
      self.processOutbound()
    }
  }

  /// Hands a pending message to its method's delivery branch.
  ///
  /// Each branch decides for itself whether an attempt is due, because a message waiting on a
  /// link or a path goes before its scheduled time (`LXMRouter.py:2799-2997`).
  private func attemptDelivery(_ msg: LXMessage) {
    // `LXMRouter.py:2802`.
    if msg.progress < 0.01 { msg.progress = 0.01 }

    switch msg.method {
    case .opportunistic:
      deliverOpportunistically(msg)
    case .direct, .unknown:
      deliverDirect(msg)
    case .propagated:
      deliverPropagated(msg)
    default:
      break
    }
  }

  // MARK: - Attempt scheduling

  /// The attempt limit for a delivery whose round trip is `roundTrip` seconds.
  ///
  /// A round trip longer than `deliveryRetryWait` spaces attempts further apart, so the limit
  /// falls in proportion, to no fewer than three. Python's `round` rounds half to even.
  ///
  /// Python: the last two lines of `schedule_attempt` (`LXMRouter.py:1812-1813`).
  public static func deliveryAttemptLimit(roundTrip: TimeInterval) -> Int {
    guard roundTrip > deliveryRetryWait else { return maxDeliveryAttempts }
    let scaled = Double(maxDeliveryAttempts) * deliveryRetryWait / roundTrip
    return max(3, Int(scaled.rounded(.toNearestOrEven)))
  }

  /// The number of attempts `message` gets: its own limit, or `maxDeliveryAttempts`.
  ///
  /// Python: `attempt_limit(lxmessage)` (`LXMRouter.py:1794-1796`).
  public func attemptLimit(_ message: LXMessage) -> Int {
    message.maxDeliveryAttempts ?? LXMRouter.maxDeliveryAttempts
  }

  /// Whether the message's next attempt is due.
  ///
  /// It's due when its scheduled time has passed, or when it waits on a path to
  /// `destinationHash` that now exists.
  ///
  /// Python: `attempt_due(lxmessage, destination_hash)` (`LXMRouter.py:1798-1801`).
  public func attemptDue(_ message: LXMessage, destinationHash: Data) -> Bool {
    if Date().timeIntervalSince1970 > message.nextDeliveryAttempt { return true }
    return message.awaitingPath && transport.hasPath(to: destinationHash)
  }

  /// Schedules the message's next attempt and sets its attempt limit.
  ///
  /// After a path request, the attempt waits `pathRequestWait` or the medium's path timeout,
  /// and the message is marked as waiting on the path. Otherwise it waits
  /// `deliveryRetryWait` or the round trip to `destinationHash`.
  ///
  /// Python: `schedule_attempt(lxmessage, destination_hash, path_request)`
  /// (`LXMRouter.py:1803-1813`).
  public func scheduleAttempt(
    _ message: LXMessage, destinationHash: Data, pathRequest: Bool = false
  ) {
    let roundTrip = pathRequest ? mediumPathTimeout() : destinationRoundTrip(destinationHash)
    let schedule = LXMRouter.attemptSchedule(
      roundTrip: roundTrip, pathRequest: pathRequest,
      deliveryAttempts: message.deliveryAttempts, uniform: uniform)
    message.nextDeliveryAttempt = Date().timeIntervalSince1970 + schedule.delay
    if pathRequest { message.awaitingPath = true }
    message.maxDeliveryAttempts = schedule.limit
    message.receiptTimeout = schedule.receiptTimeout
  }

  /// The delay to the next attempt, the attempt limit, and the receipt timeout that
  /// `scheduleAttempt` sets for a round trip of `roundTrip` seconds.
  ///
  /// `uniform` draws the jitter.
  ///
  /// Python: `schedule_attempt` (LXMF 1.2.1 `LXMRouter.py:1805-1823`).
  static func attemptSchedule(
    roundTrip: TimeInterval, pathRequest: Bool, deliveryAttempts: Int,
    uniform: (ClosedRange<Double>) -> Double
  ) -> (delay: TimeInterval, limit: Int, receiptTimeout: TimeInterval?) {
    let wait = pathRequest ? pathRequestWait : deliveryRetryWait
    let delay = max(wait, roundTrip)
    let limit = deliveryAttemptLimit(roundTrip: roundTrip)
    let mtuTime = max(roundTrip - Constants.defaultPerHopTimeout, 0) / 2
    guard mtuTime > airtimeAwareMTUTime else { return (delay, limit, nil) }
    let retryWait = max(deliveryRetryWait, roundTrip) + mtuTime
    let remainingAttempts = max(1, limit - deliveryAttempts + 1)
    return (
      delay + uniform(0...mtuTime), limit,
      retryWait * Double(remainingAttempts) + processingInterval
    )
  }

  // MARK: - Slow path hold

  /// Whether the round trip to `destinationHash` is longer than `deliveryRetryWait`.
  ///
  /// The router keeps an answer for less than `processingInterval`, and empties the cache once it
  /// holds more than 256 targets. The round trip comes from this router's transport, as for
  /// `destinationRoundTrip(_:)`.
  ///
  /// Python: `slow_path(destination_hash)` (LXMF 1.2.1 `LXMRouter.py:1825-1832`).
  func slowPath(_ destinationHash: Data) -> Bool {
    let now = clock()
    slowPathLock.lock()
    if let cached = unsafeSlowPathCache[destinationHash],
      now - cached.at < LXMRouter.processingInterval
    {
      slowPathLock.unlock()
      return cached.slow
    }
    slowPathLock.unlock()
    let slow = destinationRoundTrip(destinationHash) > LXMRouter.deliveryRetryWait
    slowPathLock.lock()
    if unsafeSlowPathCache.count > 256 { unsafeSlowPathCache = [:] }
    unsafeSlowPathCache[destinationHash] = (slow, now)
    slowPathLock.unlock()
    return slow
  }

  /// The hash a message's delivery goes to: the propagation node for a propagated message, its
  /// destination otherwise.
  ///
  /// Python: `outbound_target(lxmessage)` (LXMF 1.2.1 `LXMRouter.py:1834-1836`).
  private func outboundTarget(_ message: LXMessage) -> Data? {
    message.method == .propagated ? outboundPropagationNode : message.destinationHash
  }

  /// Whether `message` went out on a slow path and is still in flight: SENT for an
  /// opportunistic message, SENDING for any other.
  ///
  /// Python: `slow_path_in_flight(lxmessage)` (LXMF 1.2.1 `LXMRouter.py:1838-1841`).
  private func slowPathInFlight(_ message: LXMessage) -> Bool {
    guard message.sentOnSlowPath else { return false }
    return message.state == (message.method == .opportunistic ? .sent : .sending)
  }

  /// Whether `message`, queued for the slow path to `target`, waits.
  ///
  /// It waits while a message ahead of it in the queue goes to the same target, or while any
  /// message that went out on a slow path is in flight. Read from the live queue, so a message
  /// an earlier step of the same pass started holds the next one.
  ///
  /// Python: `slow_path_held(lxmessage, target_hash)` (LXMF 1.2.1 `LXMRouter.py:1843-1853`).
  func slowPathHeld(_ message: LXMessage, target: Data) -> Bool {
    guard message.state == .outbound, slowPath(target) else { return false }
    lock.lock()
    let queue = unsafePendingOutbound
    lock.unlock()
    var ahead = true
    for other in queue {
      if other === message {
        ahead = false
        continue
      }
      let state = other.state
      if [.delivered, .failed, .cancelled, .rejected].contains(state) { continue }
      if other.method == .propagated && state == .sent { continue }
      if ahead && outboundTarget(other) == target { return true }
      if slowPathInFlight(other) { return true }
    }
    return false
  }

  /// Runs an outbound pass when a message that went out on a slow path concludes, and returns
  /// whether it scheduled one.
  ///
  /// The pass runs once the pass in progress ends, so the next held message doesn't wait for the
  /// jobs tick.
  ///
  /// Python: `outbound_concluded(lxmessage)` (LXMF 1.2.1 `LXMRouter.py:1855-1860`).
  @discardableResult
  func outboundConcluded(_ message: LXMessage) -> Bool {
    guard message.sentOnSlowPath else { return false }
    DispatchQueue.global(qos: .utility).async { [weak self] in self?.triggerOutbound() }
    return true
  }

  // MARK: - Opportunistic delivery

  private func deliverOpportunistically(_ msg: LXMessage) {
    let destHash = msg.destinationHash
    // LXMF 1.2.1 `LXMRouter.py:2854-2855`: a held message neither attempts nor fails.
    guard !slowPathHeld(msg, target: destHash) else { return }

    // LXMRouter.py:2806: the gate is `<=`, so the message gets attemptLimit + 1 attempts.
    // Past it, the message fails once its last attempt is due (`:2844-2846`).
    guard msg.deliveryAttempts <= attemptLimit(msg) else {
      if attemptDue(msg, destinationHash: destHash) { failMessage(msg) }
      return
    }
    guard attemptDue(msg, destinationHash: destHash) else { return }
    let pathKnown = transport.hasPath(to: destHash)
    msg.awaitingPath = false

    // LXMRouter.py:2811-2817.
    if msg.deliveryAttempts >= LXMRouter.maxPathlessTries && !pathKnown {
      msg.deliveryAttempts += 1
      msg.sentOnPath = false
      requestPath(destHash)
      scheduleAttempt(msg, destinationHash: destHash, pathRequest: true)
      msg.progress = 0.01
      return
    }

    // LXMRouter.py:2818-2834: a path that carried an attempt and hasn't delivered by
    // MAX_PATHLESS_TRIES + 1 attempts is stale: drop it and rediscover, unless a path request
    // is already pending, rather than retrying into the dead path until the message fails.
    if msg.deliveryAttempts == LXMRouter.maxPathlessTries + 1 && pathKnown && msg.sentOnPath {
      msg.deliveryAttempts += 1
      msg.sentOnPath = false
      msg.awaitingPath = true
      if !pathRequestPending(destHash) {
        recordPathRequest(destHash)
        transport.dropPath(for: destHash)
        // `rediscover_job` (`:2829-2832`): the re-request runs 0.5 s after the drop.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [transport] in
          try? transport.requestPath(for: destHash)
        }
      }
      msg.nextDeliveryAttempt = Date().timeIntervalSince1970 + effectivePathRequestWait()
      msg.progress = 0.01
      return
    }

    // LXMRouter.py:2835-2843: the attempt is counted and spaced before the send, whether
    // or not the send itself can proceed.
    msg.deliveryAttempts += 1
    msg.sentOnPath = pathKnown
    msg.sentOnSlowPath = slowPath(destHash)  // LXMF 1.2.1 `LXMRouter.py:2887`
    scheduleAttempt(msg, destinationHash: destHash)

    guard let identity = transport.recall(identity: destHash),
      let packed = msg.packed
    else { return }

    // A proof for an earlier attempt can arrive at any point in this one; it must not be
    // overwritten, and a delivered message is not sent again.
    msg.transition(to: .sending, unlessIn: [.delivered])
    guard msg.state != .delivered else { return }

    // For opportunistic delivery the packet body omits the leading
    // destination hash (the packet's destination_hash field already
    // carries it). Mirrors Python: `packed[DESTINATION_LENGTH:]`.
    let body = packed.dropFirst(LXMessage.destinationLength)

    // Encrypt to the destination identity (using ratchet if known). A send that raises fails
    // the message (`:2840-2843`).
    let ciphertext: Data
    do {
      let ratchet = transport.knownRatchets[destHash]
      ciphertext = try identity.encrypt(Data(body), ratchetPublicKey: ratchet)
      msg.ratchetID = ratchet.map { Identity.ratchetID(forPublicKey: $0) }
    } catch {
      failMessage(msg)
      return
    }

    let packet = Packet(
      destinationType: .single,
      packetType: .data,
      destinationHash: destHash,
      data: ciphertext
    )
    do {
      // Only the receipt's proof marks the message delivered. The reference hangs
      // `__mark_delivered` on the receipt (`LXMessage.py:475`). An unproved message stays SENT and
      // is sent again.
      let receipt = try transport.send(packet)
      // Before the callback is set: a proof that already arrived replays on assignment, and
      // would otherwise be overwritten back to `.sent`.
      if msg.transition(to: .sent, unlessIn: [.delivered]) { msg.progress = 0.50 }
      if let receipt {
        msg.deliveryReceipt = receipt
        // LXMF 1.2.1 `LXMessage.py:482`: on a slow path the receipt outlives the retry schedule.
        if let receiptTimeout = msg.receiptTimeout {
          receipt.setTimeout(max(receipt.timeout, receiptTimeout))
        }
        // Every attempt's receipt keeps its callback, so a proof for an earlier attempt still
        // delivers the message, as in the reference.
        receipt.onDelivery = { [weak self, weak msg] _ in
          guard let self, let msg else { return }
          self.markDelivered(msg)
        }
      }
    } catch {
      // An interface error. Python's `Transport.transmit` logs one and the attempt stands.
      msg.transition(to: .outbound, unlessIn: [.delivered])
    }
  }

  /// Mark an outbound message delivered, dequeue it, and fire its delivery callback.
  ///
  /// Mirrors `LXMessage.__mark_delivered` (`LXMessage.py:561-568`). A second proof, for an
  /// earlier attempt of the same message, does nothing.
  func markDelivered(_ msg: LXMessage) {
    // Removed from the queue before the state flips, so a concurrent `processOutbound` cannot
    // see a delivered message still pending and fire the application callback a second time.
    removePending(msg)
    guard msg.transition(to: .delivered) else { return }
    msg.progress = 1.0
    // Retain destination announce data (LXMF commit 8bdb434).
    _ = transport.retainDestinationData(msg.destinationHash)
    // A delivered ticket holds back the next one for `ticketInterval` (`LXMRouter.py:3063-3069`).
    if msg.includeTicket && msg.fields[Int(Field.ticket.rawValue)] != nil {
      lock.lock()
      lastDeliveries[msg.destinationHash] = Date().timeIntervalSince1970
      lock.unlock()
      saveAvailableTickets()
    }
    outboundConcluded(msg)  // LXMF 1.2.1 `LXMessage.py:583`
    msg.onDelivery?(msg)
    identifyBackchannel(after: msg)
  }

  /// Marks a message a propagation node accepted as sent, once, and reports it.
  ///
  /// Only the node holds the message, so it's SENT rather than DELIVERED. Python:
  /// `__mark_propagated` (`LXMessage.py:600-613`).
  func markPropagated(_ msg: LXMessage) {
    removePending(msg)
    guard msg.transition(to: .sent, unlessIn: [.sent, .delivered]) else { return }
    msg.progress = 1.0
    _ = transport.retainDestinationData(msg.destinationHash)  // `LXMRouter.py:3090`
    outboundConcluded(msg)
    msg.onDelivery?(msg)
  }

  /// Identifies as a delivered DIRECT message's source on the direct link that carried it, so
  /// the recipient can send back over that link.
  ///
  /// Python: the DELIVERED branch of `process_outbound` (`LXMRouter.py:2770-2783`). Once per
  /// link, only on a link this router initiated, and only as one of its own delivery identities.
  private func identifyBackchannel(after msg: LXMessage) {
    guard msg.method == .direct else { return }
    lock.lock()
    guard let link = directLinks[msg.destinationHash], link.role == .initiator,
      let linkID = link.linkID, !backchannelIdentifiedLinkIDs.contains(linkID),
      let identity = deliveryDestinations[msg.sourceHash]?.identity
    else {
      lock.unlock()
      return
    }
    backchannelIdentifiedLinkIDs.insert(linkID)
    lock.unlock()
    // `identify` sends only on an active link, as `RNS.Link.identify` does (`Link.py:463` in
    // RNS 1.5.5); the router counts the link identified either way.
    try? link.identify(as: identity)
    deliveryLinkEstablished(link)
  }

  // MARK: - Direct delivery

  private func deliverDirect(_ msg: LXMessage) {
    let destHash = msg.destinationHash
    // LXMF 1.2.1 `LXMRouter.py:2902-2903`.
    guard !slowPathHeld(msg, target: destHash) else { return }

    // LXMRouter.py:2852: `<=`, as in the opportunistic gate. Past it, the message fails once
    // its last attempt is due (`:2931-2933`).
    guard msg.deliveryAttempts <= attemptLimit(msg) else {
      if attemptDue(msg, destinationHash: destHash) { failMessage(msg) }
      return
    }

    // LXMRouter.py:2856-2867: a direct link first, then a backchannel.
    lock.lock()
    let existingLink = directLinks[destHash] ?? backchannelLinks[destHash]
    lock.unlock()

    if let link = existingLink {
      switch link.status {
      case .active:
        // LXMRouter.py:2870-2879.
        if msg.progress < 0.05 { msg.progress = 0.05 }
        sendOverLink(msg, link: link)
      case .closed, .failed:
        // LXMRouter.py:2885-2902. The link stays in `directLinks` or `backchannelLinks` until
        // this pass finds it closed, so a link that closed after activating always gets its
        // path re-requested.
        if link.activatedAt != nil {
          requestPath(destHash)
        } else if !msg.pathRequestRetried {
          requestPath(destHash)
          msg.pathRequestRetried = true
        }
        lock.lock()
        directLinks.removeValue(forKey: destHash)
        backchannelLinks.removeValue(forKey: destHash)
        if let linkID = link.linkID { backchannelIdentifiedLinkIDs.remove(linkID) }
        lock.unlock()
        if msg.deliveryAttempts + 1 < attemptLimit(msg) {
          scheduleAttempt(msg, destinationHash: destHash)
        }
      case .pending, .handshake, .stale:
        // `.stale` is NOT terminal. Python branches only on ACTIVE and CLOSED
        // (`LXMRouter.py:2870`, `:2885`); a stale link falls through both and is waited out,
        // because RNS holds it for a grace tick and any inbound packet promotes it back to
        // active (`Link.py:753-755`, `:939`). Abandoning the link here would burn a delivery
        // attempt and orphan a session the stack is still keeping alive.
        break
      }
      return
    }

    // LXMRouter.py:2906-2929: no link, so establish one once an attempt is due.
    guard attemptDue(msg, destinationHash: destHash) else { return }
    msg.deliveryAttempts += 1
    msg.awaitingPath = false
    scheduleAttempt(msg, destinationHash: destHash)

    guard msg.deliveryAttempts < attemptLimit(msg) else {
      failMessage(msg)
      return
    }
    guard transport.hasPath(to: destHash) else {
      requestPath(destHash)
      scheduleAttempt(msg, destinationHash: destHash, pathRequest: true)
      msg.progress = 0.01
      return
    }

    guard let identity = transport.recall(identity: destHash) else { return }
    guard
      let destination = try? Destination(
        identity: identity,
        direction: .out,
        kind: .single,
        appName: appName,
        aspects: ["delivery"]
      )
    else { return }

    // A link that can't be built leaves the counted, scheduled attempt standing. Python's
    // `RNS.Link` raising escapes to the job loop's handler.
    guard let link = try? Link.initiate(destination: destination, transport: transport) else {
      return
    }
    lock.lock()
    directLinks[destHash] = link
    lock.unlock()
    msg.progress = 0.03
    // `set_link_established_callback(self.process_outbound)` (LXMF 1.2.1 `LXMRouter.py:2971`):
    // every message waiting on the link goes out, through the hold.
    link.onEstablished = { [weak self] _ in self?.triggerOutbound() }
  }

  // MARK: - Propagated delivery

  private func deliverPropagated(_ msg: LXMessage) {
    // LXMRouter.py:2940-2942.
    guard let nodeHash = outboundPropagationNode else {
      failMessage(msg)
      return
    }
    // LXMF 1.2.1 `LXMRouter.py:2996-2997`.
    guard !slowPathHeld(msg, target: nodeHash) else { return }

    // LXMRouter.py:2944: `<=`, as in the opportunistic gate. Past it, the message fails once
    // its last attempt is due (`:2995-2997`).
    guard msg.deliveryAttempts <= attemptLimit(msg) else {
      if attemptDue(msg, destinationHash: nodeHash) { failMessage(msg) }
      return
    }

    lock.lock()
    let existingLink = outboundPropagationLink
    lock.unlock()

    if let link = existingLink {
      switch link.status {
      case .active:
        // LXMRouter.py:2949-2956.
        sendPropagatedOverLink(msg, link: link, node: nodeHash)
      case .closed, .failed:
        // LXMRouter.py:2962-2965.
        lock.lock()
        outboundPropagationLink = nil
        lock.unlock()
        if msg.deliveryAttempts + 1 < attemptLimit(msg) {
          scheduleAttempt(msg, destinationHash: nodeHash)
        }
      case .pending, .handshake, .stale:
        // `.stale` is waited out, as on the direct branch (`LXMRouter.py:2966-2969`).
        break
      }
      return
    }

    // LXMRouter.py:2970-2993: no link, so establish one once an attempt is due.
    guard attemptDue(msg, destinationHash: nodeHash) else { return }
    msg.deliveryAttempts += 1
    msg.awaitingPath = false
    scheduleAttempt(msg, destinationHash: nodeHash)

    guard msg.deliveryAttempts < attemptLimit(msg) else {
      failMessage(msg)
      return
    }
    guard transport.hasPath(to: nodeHash) else {
      requestPath(nodeHash)
      scheduleAttempt(msg, destinationHash: nodeHash, pathRequest: true)
      return
    }

    guard let nodeIdentity = transport.recall(identity: nodeHash),
      let nodeDest = try? Destination(
        identity: nodeIdentity, direction: .out, kind: .single,
        appName: appName, aspects: ["propagation"]
      ),
      let link = try? Link.initiate(destination: nodeDest, transport: transport)
    else { return }

    lock.lock()
    outboundPropagationLink = link
    lock.unlock()
    // LXMF 1.2.1 `LXMRouter.py:3038`.
    link.onEstablished = { [weak self] _ in self?.triggerOutbound() }
    link.onClosed = { [weak self] _ in
      self?.reapClosedOutboundPropagationLink()
    }
  }

  private func sendPropagatedOverLink(_ msg: LXMessage, link: Link, node: Data) {
    // LXMF 1.2.1 `LXMRouter.py:3003-3005`: a transfer starts only from OUTBOUND.
    guard msg.state == .outbound else { return }
    guard let pp = msg.propagationPacked else { return }
    msg.sentOnSlowPath = slowPath(node)
    msg.state = .sending
    // The node answers a stamp it refuses on the link (`LXMRouter.py:3039-3049`).
    link.onDataReceived = { [weak self, weak msg] data, _ in
      guard case .array(let signals) = try? MsgPack.decode(data), let code = signals.first,
        case .invalidStamp = LXMPeerError(msgPack: code), let messageID = msg?.messageID
      else { return }
      self?.cancelOutbound(messageID: messageID, state: .rejected)
    }
    if msg.representation == .packet {
      sendPacketOverLink(msg, payload: pp, link: link)
      return
    }
    let transfer = resourceTransfer(for: msg, over: link)
    // `__propagation_resource_concluded` calls `__mark_propagated` (`LXMessage.py:640`).
    transfer.onComplete = { [weak self, weak msg] _ in
      guard let msg else { return }
      self?.markPropagated(msg)
    }
    // `__propagation_resource_concluded` (`LXMessage.py:615-621`): a failed transfer tears the
    // link down and returns the message to the queue for another attempt.
    transfer.onFailed = { [weak msg] _, _ in
      guard let msg, msg.state != .cancelled else { return }
      try? link.teardown()
      msg.state = .outbound
    }
    do {
      try transfer.send(payload: pp, appFlag: true)  // LXMF 1.3.0 `LXMessage.py:678`
    } catch {
      // LXMRouter.py:2953-2956.
      failMessage(msg)
    }
  }

  /// A transfer that carries `msg` over `link`, and moves its progress on from 0.10
  /// (`LXMessage.py:637-638`).
  private func resourceTransfer(for msg: LXMessage, over link: Link) -> ResourceTransfer {
    let transfer = ResourceTransfer(link: link)
    msg.resourceTransfer = transfer
    msg.progress = 0.10
    transfer.onProgress = { [weak msg] progress, _ in msg?.progress = 0.10 + progress * 0.90 }
    return transfer
  }

  private func sendOverLink(_ msg: LXMessage, link: Link) {
    // LXMF 1.2.1 `LXMRouter.py:2924-2926`: a transfer starts only from OUTBOUND.
    guard msg.state == .outbound else { return }
    guard let packed = msg.packed else { return }
    msg.sentOnSlowPath = slowPath(msg.destinationHash)

    if msg.representation == .resource {
      // Large message: send as Resource. The resource carries the FULL packed bytes
      // (including the leading destination hash). Matches Python
      // LXMessage.__as_resource().
      msg.state = .sending
      let transfer = resourceTransfer(for: msg, over: link)
      // `__resource_concluded` marks a completed transfer delivered (`LXMessage.py:604-606`).
      transfer.onComplete = { [weak self, weak msg] _ in
        guard let msg else { return }
        self?.markDelivered(msg)
      }
      // `__resource_concluded` (`LXMessage.py:604-613`): a rejected transfer is a rejection,
      // and any other failure tears the link down and returns the message to the queue.
      transfer.onFailed = { [weak msg] _, status in
        guard let msg else { return }
        if status == .rejected {
          msg.state = .rejected
        } else if msg.state != .cancelled {
          try? link.teardown()
          msg.state = .outbound
        }
      }
      do {
        // LXMF 1.3.2 `LXMessage.py:534-541`.
        let compresses = compressionSupportFromAppData(
          transport.recallAppData(forDestination: msg.destinationHash))
        try transfer.send(payload: packed, autoCompress: compresses ? .enabled : .disabled)
        msg.ratchetID = link.linkID
      } catch {
        // LXMRouter.py:2876-2879.
        failMessage(msg)
      }
    } else {
      // Small message: send as a single link packet.
      // Python DIRECT delivery sends the FULL packed bytes (destHash included).
      // Mirrors Python LXMessage.__as_packet(): `RNS.Packet(delivery_dest, self.packed)`.
      //
      // Returning from a send call means the bytes were handed to an interface, not that anyone
      // received them. The reference reaches DELIVERED only from the receipt's delivery callback
      // (`LXMessage.py:486-491`, `__mark_delivered` at `:563-568`).
      msg.state = .sending
      msg.ratchetID = link.linkID
      sendPacketOverLink(msg, payload: packed, link: link)
    }
  }

  /// Sends `payload` as one link packet; the receipt's proof delivers `msg`.
  ///
  /// Python: the PACKET branches of `LXMessage.send` for DIRECT and PROPAGATED
  /// (`LXMessage.py:494-504`, `:561-572`).
  private func sendPacketOverLink(_ msg: LXMessage, payload: Data, link: Link) {
    do {
      let receipt = try link.send(payload)

      guard let receipt else {
        // Without a receipt there's no way to learn whether the message arrived, so the router
        // tears the link down and returns the message to the queue (LXMF 1.2.1
        // `LXMessage.py:498-501`).
        try? link.teardown()
        msg.state = .outbound
        return
      }

      msg.deliveryReceipt = receipt
      msg.progress = 0.50

      receipt.onDelivery = { [weak self, weak msg] _ in
        guard let self, let msg else { return }
        // A propagation node's proof means only that it holds the message (`LXMessage.py:523-525`).
        if msg.method == .propagated { self.markPropagated(msg) } else { self.markDelivered(msg) }
      }

      receipt.onTimeout = { [weak msg] _ in
        guard let msg, ![.cancelled, .rejected].contains(msg.state) else { return }
        // Python tears the link down and returns the message to OUTBOUND for
        // another attempt (`__link_packet_timed_out`, `LXMessage.py:623-628`). The
        // link is torn down because a proof that never came back is evidence about
        // the link, not just about this packet.
        try? link.teardown()
        msg.state = .outbound
      }
    } catch {
      // LXMRouter.py:2876-2879.
      failMessage(msg)
    }
  }

  // MARK: - Propagation sync (inbound)

  /// Request messages from the configured propagation node.
  ///
  /// Establishes a link if not already active; requests a path if needed.
  /// Mirrors Python `LXMRouter.request_messages_from_propagation_node()`.
  public func requestMessagesFromPropagationNode(identity: Identity, maxMessages: Int? = nil) {
    propagationTransferProgress = 0.0
    propagationTransferSize = nil
    propagationTransferMaxMessages = maxMessages

    guard let nodeHash = outboundPropagationNode else { return }

    lock.lock()
    let existingLink = outboundPropagationLink
    lock.unlock()

    if let link = existingLink, link.status == .active {
      propagationTransferState = .linkEstablished
      try? link.identify(as: identity)
      // `.requestSent` is set BEFORE the callout, not after as the reference does
      // (`LXMRouter.py:520`): the response callback can run *inside* `request(...)` (it
      // does, deterministically, on a synchronous wire), and a state write placed after
      // the callout stomps the `.done` or `.failed` the callback just set. The reference
      // carries the same latent race; its network merely never resolves a request inline.
      propagationTransferState = .requestSent
      // [nil, nil] = "send everything" (want=nil, have=nil). Use nativeValue:
      // so Python propagation nodes receive a native msgpack array, not bytes.
      _ = try? link.request(
        path: LXMPeer.messageGetPath,
        nativeValue: .array([.nil, .nil]),
        responseCallback: { [weak self] data, receipt in
          self?.handleMessageListResponse(data, receipt: receipt)
        },
        failedCallback: { [weak self] _, receipt in
          self?.handleMessageGetFailed(receipt)
        }
      )

    } else if existingLink == nil {
      if transport.hasPath(to: nodeHash) {
        guard let nodeIdentity = transport.recall(identity: nodeHash) else { return }
        guard
          let nodeDest = try? Destination(
            identity: nodeIdentity,
            direction: .out,
            kind: .single,
            appName: appName,
            aspects: ["propagation"]
          )
        else { return }
        propagationTransferState = .linkEstablishing
        guard let link = try? Link.initiate(destination: nodeDest, transport: transport) else {
          propagationTransferState = .idle
          return
        }
        lock.lock()
        outboundPropagationLink = link
        lock.unlock()
        link.onEstablished = { [weak self] _ in
          self?.requestMessagesFromPropagationNode(identity: identity, maxMessages: maxMessages)
        }
        link.onClosed = { [weak self] _ in
          self?.reapClosedOutboundPropagationLink()
        }
      } else {
        // `LXMRouter.py:543-548`.
        requestPath(nodeHash)
        wantsDownloadOnPathAvailableFrom = nodeHash
        wantsDownloadOnPathAvailableTo = identity
        wantsDownloadOnPathAvailableTimeout =
          Date().timeIntervalSince1970
          + max(LXMRouter.prPathTimeout, effectivePathRequestWait())
        propagationTransferState = .pathRequested
        requestMessagesPathJob()
      }
    }
    // else: link is establishing, so wait for onEstablished callback
  }

  /// Waits on a background queue for the path a download needs, polling every 0.1 seconds.
  ///
  /// Python: `request_messages_path_job()` (`LXMRouter.py:1464-1477`).
  private func requestMessagesPathJob() {
    DispatchQueue.global(qos: .utility).async { [weak self] in
      while let self, !self.checkDownloadPath(now: Date().timeIntervalSince1970) {
        Thread.sleep(forTimeInterval: 0.1)
      }
    }
  }

  /// One pass of a download's wait for its path, returning whether the wait is over.
  ///
  /// Once the path exists, the download resumes as `wantsDownloadOnPathAvailableTo`. Once
  /// `wantsDownloadOnPathAvailableTimeout` passes, the sync fails (`LXMRouter.py:1469-1477`).
  /// A cancelled download ends the wait: Python keeps polling a cleared hash until the timeout
  /// and then marks the cancelled sync `PR_NO_PATH`.
  func checkDownloadPath(now: TimeInterval) -> Bool {
    guard let nodeHash = wantsDownloadOnPathAvailableFrom else { return true }
    if transport.hasPath(to: nodeHash) {
      if let identity = wantsDownloadOnPathAvailableTo {
        requestMessagesFromPropagationNode(
          identity: identity, maxMessages: propagationTransferMaxMessages)
      }
      return true
    }
    guard let timeout = wantsDownloadOnPathAvailableTimeout, now >= timeout else { return false }
    acknowledgeSyncCompletion(failureState: .failed)
    return true
  }

  /// Cancel any in-progress propagation sync, tear down the link, and reset state.
  ///
  /// Mirrors Python `LXMRouter.cancel_propagation_node_requests()`.
  public func cancelPropagationNodeRequests() {
    lock.lock()
    let link = outboundPropagationLink
    outboundPropagationLink = nil
    lock.unlock()
    try? link?.teardown()
    propagationTransferState = .idle
    propagationTransferProgress = 0.0
    propagationTransferSize = nil
    wantsDownloadOnPathAvailableFrom = nil
    wantsDownloadOnPathAvailableTo = nil
  }

  func handleMessageListResponse(_ data: Data, receipt: RequestReceipt) {
    guard let decoded = try? MsgPack.decode(data) else {
      lock.lock()
      let link = outboundPropagationLink
      lock.unlock()
      try? link?.teardown()
      propagationTransferState = .failed
      return
    }

    // Specific error codes from the propagation node (encoded as uint by Python)
    if isPeerError(decoded) {
      lock.lock()
      let link = outboundPropagationLink
      lock.unlock()
      try? link?.teardown()
      propagationTransferState = .failed
      return
    }

    guard case .array(let idValues) = decoded else {
      lock.lock()
      let link = outboundPropagationLink
      lock.unlock()
      try? link?.teardown()
      propagationTransferState = .failed
      return
    }

    let availableIDs = idValues.compactMap { v -> Data? in
      if case .bytes(let b) = v { return Data(b) }
      return nil
    }

    if availableIDs.isEmpty {
      propagationTransferState = .done
      propagationTransferProgress = 1.0
      return
    }

    var wants: [Data] = []
    var haves: [Data] = []
    let maxMessages = propagationTransferMaxMessages

    for tid in availableIDs {
      if hasMessage(transientID: tid) {
        if !retainSyncedOnNode { haves.append(tid) }
      } else {
        if wants.count < (maxMessages ?? Int.max) { wants.append(tid) }
      }
    }

    // Empty lists stay lists: two nils ask for the message list again (`LXMRouter.py:1812-1814`).
    let wantsValue = MsgPack.Value.array(wants.map { .bytes($0) })
    let havesValue = MsgPack.Value.array(haves.map { .bytes($0) })
    let limitValue = messageGetLimitValue()

    lock.lock()
    let link = outboundPropagationLink
    lock.unlock()
    guard let link else {
      propagationTransferState = .failed
      return
    }

    propagationTransferState = .receiving
    _ = try? link.request(
      path: LXMPeer.messageGetPath,
      nativeValue: .array([wantsValue, havesValue, limitValue]),
      responseCallback: { [weak self] responseData, receipt in
        self?.handleMessageGetResponse(responseData, receipt: receipt)
      },
      failedCallback: { [weak self] _, receipt in
        self?.handleMessageGetFailed(receipt)
      },
      progressCallback: { [weak self] progress, receipt in
        self?.messageGetProgress(progress, receipt: receipt)
      }
    )
  }

  /// The download limit a message request carries: `delivery_per_transfer_limit`
  /// (`LXMRouter.py:1813`).
  func messageGetLimitValue() -> MsgPack.Value {
    deliveryPerTransferLimit.map { .int(Int64($0)) } ?? .nil
  }

  /// Track a running message-get transfer so a UI can render live progress and
  /// the total transfer size while the response resource is still arriving.
  ///
  /// Only this request carries a progress callback. Python attaches
  /// `progress_callback=self.message_get_progress` to the message fetch (LXMRouter.py:1590-1595),
  /// and not to the initial list request or the receipt-confirmation request. Mirrors Python's
  /// `LXMRouter.message_get_progress(request_receipt)`.
  func messageGetProgress(_ progress: Double, receipt: RequestReceipt) {
    propagationTransferState = .receiving
    propagationTransferProgress = progress
    // Python guards with a truthy test (`if request_receipt.response_size:`),
    // so a zero never replaces a previously known size.
    if let size = receipt.responseSize, size > 0 { propagationTransferSize = size }
  }

  /// Clear a finished sync's transient result state, so a UI that has shown the
  /// outcome can dismiss it and the next sync starts clean.
  ///
  /// - Parameters:
  ///   - resetState: also reset a *failed* sync's state. By default a failure is
  ///     left in place so it stays visible until explicitly acknowledged.
  ///   - failureState: state to move to instead of `.idle`.
  ///
  /// Clearing `propagationTransferSize` keeps the next sync from showing this transfer's size
  /// before its first progress callback. Python also clears `propagation_transfer_last_result`,
  /// which this port doesn't carry (`LXMRouter.py:1664-1673`).
  /// Mirrors Python's `LXMRouter.acknowledge_sync_completion(reset_state, failure_state)`.
  public func acknowledgeSyncCompletion(
    resetState: Bool = false,
    failureState: PropagationTransferState? = nil
  ) {
    // Python's `propagation_transfer_state <= PR_COMPLETE (0x07)`: every
    // failure code is 0xf0 or above, so this reads as "not a failure".
    if resetState || propagationTransferState != .failed {
      propagationTransferState = failureState ?? .idle
    }
    propagationTransferProgress = 0.0
    propagationTransferSize = nil
    wantsDownloadOnPathAvailableFrom = nil
    wantsDownloadOnPathAvailableTo = nil
  }

  /// Maps a closed outbound propagation link onto the sync state machine.
  ///
  /// This is the outbound half of the reference's `clean_links` (`LXMRouter.py:991-1000`), mapped
  /// through `acknowledgeSyncCompletion` as `acknowledge_sync_completion` (`:1656`) does it. A
  /// completed sync goes to `.idle`. Anything still in flight fails: the reference has
  /// `PR_LINK_FAILED` and `PR_TRANSFER_FAILED`, and this port's enum has one `.failed`. An existing
  /// failure state is left in place.
  ///
  /// Every closure path calls this method: the `onClosed` handlers at once, and `cleanLinks` as the
  /// periodic safety net.
  ///
  /// Does nothing unless the current link has reached a terminal status. That keeps a deliberate
  /// cancel a cancel: `cancelPropagationNodeRequests` clears the reference before tearing down, so
  /// the teardown's `onClosed` finds nothing to map. It also ignores a callback from a link that a
  /// newer sync has replaced.
  @discardableResult
  func reapClosedOutboundPropagationLink() -> Bool {
    lock.lock()
    guard let link = outboundPropagationLink,
      // `.stale` is left out on purpose: ReticulumSwift holds a stale link for a grace tick and
      // recovers it on any inbound packet, so reaping it here would tear down a session the stack
      // is still trying to save. `cleanLinks(syncStallTimeout:)` catches a transfer that has really
      // stopped.
      link.status == .closed || link.status == .failed
    else {
      lock.unlock()
      return false
    }
    outboundPropagationLink = nil
    lock.unlock()

    switch propagationTransferState {
    case .done:
      acknowledgeSyncCompletion()  // PR_COMPLETE → PR_IDLE (`:993-994`)
    case .idle, .pathRequested, .linkEstablishing:
      acknowledgeSyncCompletion(failureState: .failed)  // Python: PR_LINK_FAILED (`:996-997`)
    case .linkEstablished, .requestSent, .receiving:
      acknowledgeSyncCompletion(failureState: .failed)  // Python: PR_TRANSFER_FAILED (`:998-999`)
    case .failed:
      acknowledgeSyncCompletion()  // already terminal; clears transient fields
    }
    return true
  }

  func handleMessageGetResponse(_ data: Data, receipt: RequestReceipt) {
    // Python: `if request_receipt.response_size: self.propagation_transfer_size = ...`
    if let size = receipt.responseSize { propagationTransferSize = size }
    guard let decoded = try? MsgPack.decode(data) else {
      propagationTransferState = .done
      propagationTransferProgress = 1.0
      return
    }

    // Specific error codes from the propagation node
    if isPeerError(decoded) {
      lock.lock()
      let link = outboundPropagationLink
      lock.unlock()
      try? link?.teardown()
      propagationTransferState = .failed
      return
    }

    guard case .array(let msgValues) = decoded else {
      propagationTransferState = .done
      propagationTransferProgress = 1.0
      return
    }

    var haves: [Data] = []
    let destLen = LXMessage.destinationLength

    for value in msgValues {
      guard case .bytes(let lxmfBytes) = value, lxmfBytes.count > destLen else { continue }
      let lxmfData = Data(lxmfBytes)
      let transientID = Hashes.fullHash(lxmfData)
      haves.append(transientID)

      if hasMessage(transientID: transientID) { continue }

      let destHash = Data(lxmfData.prefix(destLen))
      let encryptedPayload = Data(lxmfData.dropFirst(destLen))

      lock.lock()
      let dest = deliveryDestinations[destHash]
      lock.unlock()
      guard let dest,
        let plaintext = try? dest.decrypt(encryptedPayload)
      else { continue }

      lock.lock()
      locallyDeliveredTransientIDs[transientID] = Date().timeIntervalSince1970
      lock.unlock()
      deliverInbound(
        destHash + plaintext, method: .propagated, ratchetID: dest.latestRatchetID)
    }
    // Persist the updated delivered-id set once per sync batch (not per id).
    saveLocallyDeliveredTransientIDs()

    // Confirm receipt: propagation node deletes confirmed messages
    if !haves.isEmpty {
      lock.lock()
      let link = outboundPropagationLink
      lock.unlock()
      _ = try? link?.request(
        path: LXMPeer.messageGetPath,
        nativeValue: .array([.nil, .array(haves.map { .bytes($0) })]),
        failedCallback: nil
      )
    }

    propagationTransferState = .done
    propagationTransferProgress = 1.0
  }

  func handleMessageGetFailed(_ receipt: RequestReceipt) {
    try? lock.withLock { outboundPropagationLink }?.teardown()  // `LXMRouter.py:1873-1876`
    propagationTransferState = .failed
    propagationTransferSize = nil
  }

  /// Whether a propagation node answered this client request with a refusal it can act on.
  ///
  /// A client can receive two codes from `/get`: it wasn't identified, or it isn't allowed. Decode
  /// through `LXMPeerError(msgPack:)`, as the peer sync path does.
  func isPeerError(_ value: MsgPack.Value) -> Bool {
    switch LXMPeerError(msgPack: value) {
    case .noIdentity, .noAccess: return true
    default: return false
    }
  }

  // MARK: - Inbound resource messages

  /// Delivers a message that arrived on `link`, as one packet or as a resource.
  @discardableResult
  private func deliverInbound(_ data: Data, over link: Link) -> Bool {
    deliverInbound(
      data, method: .direct, ratchetID: link.linkID,
      signal: (link.rssi, link.snr, link.quality))
  }

  /// Unpacks a received message, records how it arrived, and passes it to the delivery gate.
  ///
  /// Python: `lxmf_delivery` (`LXMRouter.py:2169-2263`). A message whose source has not announced
  /// is delivered at once as unverified, as Python does. The announce can lag the message, so
  /// waiting for it would lose messages from senders that have not announced yet.
  ///
  /// - Parameters:
  ///   - data: The full packed message, destination hash included.
  ///   - method: How the message arrived.
  ///   - ratchetID: The ratchet that decrypted it. A link's ID stands in for one.
  ///   - signal: The receiving interface's readings, where it has any.
  ///   - noStampEnforcement: Allows an invalid stamp, for a message validated upstream.
  /// - Returns: `true` when the message reached the application.
  @discardableResult
  func deliverInbound(
    _ data: Data, method: LXMessage.Method, ratchetID: Data?,
    signal: (rssi: Float?, snr: Float?, quality: Float?) = (nil, nil, nil),
    noStampEnforcement: Bool = false
  ) -> Bool {
    guard let msg = try? LXMessage.unpack(data), !msg.sourceBlackholed else { return false }
    msg.incoming = true
    msg.state = .delivered
    msg.method = method
    msg.ratchetID = ratchetID
    // Delivery destinations are `.single`, and a link encrypts the same way (`:2222-2230`).
    msg.transportEncrypted = true
    msg.transportEncryptionDescription = LXMessage.encryptionDescriptionEC
    (msg.rssi, msg.snr, msg.quality) = signal

    if let source = transport.recall(identity: msg.sourceHash, markingUsed: false) {
      msg.validateSignature(knownIdentity: source)
    } else if msg.unverifiedReason == nil {
      msg.unverifiedReason = .sourceUnknown
    }
    return finalizeInboundDelivery(msg, noStampEnforcement: noStampEnforcement)
  }

  /// Test helper: puts an established link in the direct-link table.
  func injectDirectLink(_ link: Link, for destinationHash: Data) {
    lock.lock()
    directLinks[destinationHash] = link
    lock.unlock()
  }

  // MARK: - Inbound

  private func handleInboundPacket(_ packet: Packet, destination: Destination) {
    // Only handle packets addressed to registered delivery destinations.
    lock.lock()
    let isDelivery = deliveryDestinations[packet.destinationHash] != nil
    lock.unlock()
    guard isDelivery else { return }

    guard let plaintext = try? destination.decrypt(packet.data) else { return }

    // Prove receipt before parsing, as `LXMRouter.delivery_packet` does with `packet.prove()`
    // (LXMRouter.py:1927). The delivery destination keeps the default prove-none strategy, so
    // this is the only proof an opportunistic sender gets; without it the sender's receipt
    // times out and the message is never marked delivered.
    if let receivingInterface = packet.receivingInterface {
      transport.provePacket(packet, from: receivingInterface, destination: destination)
    }

    // Prepend the destination hash that was stripped for wire-efficiency.
    deliverInbound(
      destination.hash + plaintext, method: .opportunistic,
      ratchetID: destination.latestRatchetID,
      signal: (packet.rssi, packet.snr, packet.quality))
  }

  // MARK: - Inbound delivery gate

  /// Central inbound-delivery gate, mirroring Python `LXMRouter.lxmf_delivery`.
  ///
  /// Runs, in order: the hosted-destination check, ticket ingest (so future outbound messages to
  /// this source can skip proof-of-work), stamp validation + enforcement, ignore-list
  /// filtering, and duplicate suppression, then fires `onMessageReceived`.
  /// Every inbound `onMessageReceived?(msg)` call funnels
  /// through here so the policy is applied uniformly regardless of whether the
  /// message arrived opportunistically, over a direct link, or after deferred
  /// signature validation.
  ///
  /// - Parameters:
  ///   - msg: the message to deliver.
  ///   - noStampEnforcement: when `true`, an invalid stamp is allowed through
  ///     even if enforcement is enabled (mirrors Python's
  ///     `no_stamp_enforcement`, used for messages already validated upstream,
  ///     for example, fetched from a propagation node).
  /// - Returns: `true` if delivered, `false` if dropped.
  @discardableResult
  func finalizeInboundDelivery(_ msg: LXMessage, noStampEnforcement: Bool = false) -> Bool {
    // 0. Only a destination this router hosts. Python subscripts `delivery_destinations` and
    //    a missing key drops the message (`LXMRouter.py:2192`). A link carries the destination
    //    hash in the sender's bytes, and an unhosted one found no stamp cost below.
    lock.lock()
    let hosted = deliveryDestinations[msg.destinationHash] != nil
    lock.unlock()
    guard hosted else { return false }

    // 1. Ticket ingest. Only trust tickets on signature-validated messages.
    //    Mirrors Python: `if message.signature_validated and FIELD_TICKET in fields`.
    if msg.signatureValidated,
      let entry = msg.fields[Int(Field.ticket.rawValue)] as? [Any],
      entry.count > 1,
      let ticket = entry[1] as? Data,
      ticket.count == LXMessage.ticketLength
    {
      let expires: TimeInterval?
      switch entry[0] {
      case let d as Double: expires = d
      case let i as Int: expires = TimeInterval(i)
      case let i as Int64: expires = TimeInterval(i)
      case let u as UInt64: expires = TimeInterval(u)
      default: expires = nil
      }
      if let expires, Date().timeIntervalSince1970 < expires {
        rememberTicket(destinationHash: msg.sourceHash, expiry: expires, ticket: ticket)
      }
    }

    // 2. Stamp validation + enforcement.
    //    Mirrors Python: `required_stamp_cost = delivery_destinations[dest].stamp_cost`.
    lock.lock()
    let requiredCost = inboundStampCosts[msg.destinationHash]
    let enforcing = stampsEnforced
    lock.unlock()
    if let requiredCost {
      let tickets = getInboundTickets(destinationHash: msg.sourceHash)
      let valid = msg.validateStamp(targetCost: requiredCost, tickets: tickets)
      if !valid && !noStampEnforcement && enforcing {
        // Drop: invalid stamp under active enforcement.
        return false
      }
    }

    // 3. Ignore list.
    lock.lock()
    let ignored = ignoredList.contains(msg.sourceHash)
    lock.unlock()
    if ignored { return false }

    // 4. Duplicate suppression, claimed in one step as `conditionally_claim_delivered` does
    //    (`LXMRouter.py:2239`), so two copies arriving at once are delivered once.
    if let tid = msg.hash {
      lock.lock()
      let duplicate = locallyDeliveredTransientIDs[tid] != nil
      if !duplicate { locallyDeliveredTransientIDs[tid] = Date().timeIntervalSince1970 }
      lock.unlock()
      if duplicate { return false }
      saveLocallyDeliveredTransientIDs()  // persist across restarts
    }

    // 5. Deliver to the application.
    onMessageReceived?(msg)
    return true
  }

  // MARK: - Helpers

  private func removePending(_ msg: LXMessage) {
    lock.lock()
    unsafePendingOutbound.removeAll { $0 === msg }
    lock.unlock()
  }

  /// LXMRouter.py:2564-2571 (`fail_message`): the one place a delivery gives
  /// up: dequeue, mark failed (a rejection stands), tell the application.
  private func failMessage(_ msg: LXMessage) {
    msg.progress = 0
    removePending(msg)
    if msg.state != .rejected { msg.state = .failed }
    msg.onFailed?(msg)
  }

  /// Generate the stamps of the oldest message waiting for them, then queue it for delivery.
  ///
  /// Handles one message per call, and returns at once while another call holds
  /// `stampGenLock`. A message that was cancelled, or failed to pack, leaves the queue with
  /// `stampGenerationFailed` set.
  ///
  /// Mirrors Python's `LXMRouter.process_deferred_stamps()` (`LXMRouter.py:2648-2737`).
  func processDeferredStamps() {
    guard stampGenLock.try() else { return }  // LXMRouter.py:2651
    defer { stampGenLock.unlock() }
    lock.lock()
    let next = unsafePendingDeferredStamps.first
    lock.unlock()
    guard let message = next else { return }

    // A stamp that can't be made fails the message (`LXMRouter.py:2981-3029`).
    var stamped = true
    if message.deferStamp {
      message.deferStamp = false
      stamped = (try? message.pack()) != nil && message.stamp != nil
    }
    if stamped && message.desiredMethod == .propagated && message.deferPropagationStamp {
      message.deferPropagationStamp = false
      if let cost = outboundPropagationCostAwaitingPath() {
        message.attachPropagationStamp(cost: cost)
        stamped = message.propagationStamp != nil
      } else {
        stamped = false
      }
    }
    let cancelled = message.state == .cancelled
    let queued = stamped && !cancelled
    if !queued { message.stampGenerationFailed = true }  // before the pop, as at LXMRouter.py:2667

    lock.lock()
    unsafePendingDeferredStamps.removeAll { $0 === message }
    if queued { unsafePendingOutbound.append(message) }  // LXMRouter.py:2735-2737
    lock.unlock()

    guard queued else {
      // A cancelled message is reported, any other is failed (`LXMRouter.py:2694-2703`).
      if cancelled { message.onFailed?(message) } else { failMessage(message) }
      return
    }
    // Port-only: Python sends it on the next jobs tick.
    processOutbound()
  }

  /// Test helper: directly inject a message into the pending outbound queue.
  func testInjectPendingOutbound(_ message: LXMessage) {
    lock.lock()
    defer { lock.unlock() }
    if !unsafePendingOutbound.contains(where: { $0 === message }) {
      unsafePendingOutbound.append(message)
    }
  }

  /// Collect pending messages addressed to `destinationHash` and reset
  /// their delivery timer.
  ///
  /// Called by the announce handler when a peer
  /// announces its presence, triggering an immediate delivery attempt.
  internal func handleAnnounceForDestination(_ destinationHash: Data) {
    lock.lock()
    let matches = unsafePendingOutbound.filter { $0.destinationHash == destinationHash }
    lock.unlock()

    // `Handlers.py:23-31`: only a message waiting on a path is brought forward.
    let awaiting = matches.filter {
      ($0.method == .direct || $0.method == .opportunistic) && $0.awaitingPath
    }
    let now = Date().timeIntervalSince1970
    for msg in awaiting { msg.nextDeliveryAttempt = now }
    if !awaiting.isEmpty { triggerOutbound() }
  }

  // MARK: - Propagation node server

  /// Enable this router as a LXMF propagation node.
  ///
  /// Creates the message store directories, indexes existing messages,
  /// loads known peers, and registers the offer/get request handlers.
  ///
  /// Mirrors Python's `LXMRouter.enable_propagation()`.
  ///
  /// - Parameter path: Root storage directory. Subdirectories `lxmf/` and
  ///   `lxmf/messagestore/` are created as needed.
  /// - Throws: If directory creation fails.
  public func enablePropagation(storagePath path: String) throws {
    // LXMF 1.3.0 `LXMRouter.py:631-635`: the propagation destination exists only once
    // propagation is enabled.
    lock.lock()
    let needsDestination = propagationDestination == nil
    let routerIdentity = identity
    lock.unlock()
    if needsDestination, let routerIdentity {
      let destination = try Destination(
        identity: routerIdentity, direction: .in, kind: .single,
        appName: appName, aspects: ["propagation"])
      destination.setLinkCost(LXMRouter.propagationLinkCost)
      // `LXMRouter.py:636`.
      destination.setDefaultAppData { [weak self] in self?.getPropagationNodeAppData() }
      lock.lock()
      propagationDestination = destination
      lock.unlock()
      transport.register(destination: destination)

      // LXMF 1.3.2 `LXMRouter.py:769-770`.
      let control = try Destination(
        identity: routerIdentity, direction: .in, kind: .single,
        appName: appName, aspects: ["propagation", "control"])
      lock.lock()
      controlDestination = control
      controlAllowedList.insert(routerIdentity.hash)
      lock.unlock()
      transport.register(destination: control)
    }

    let rootPath = path + "/lxmf"
    let msgPath = rootPath + "/messagestore"

    try FileManager.default.createDirectory(atPath: rootPath, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: msgPath, withIntermediateDirectories: true)

    self.storagePath = rootPath
    self.messagePath = msgPath

    // Index existing messages in the store. (Setup-time; guarded for consistency:
    // LXMPeer.from below self-locks via the accessors, so it must NOT run under
    // the lock, hence the per-write locking rather than one wide critical section.)
    lock.lock()
    unsafePropagationEntries.removeAll()
    lock.unlock()
    let fm = FileManager.default
    if let filenames = try? fm.contentsOfDirectory(atPath: msgPath) {
      for filename in filenames {
        // Filename format: <hex_transient_id>_<timestamp>_<stamp_value>
        let parts = filename.split(separator: "_")
        guard parts.count >= 3 else { continue }
        let hexID = String(parts[0])
        let tsStr = String(parts[1])
        let stampStr = String(parts[2])
        // transient_id = fullHash(lxmfData) = SHA-256 = 32 bytes = 64 hex chars
        guard hexID.count == 64,
          let ts = TimeInterval(tsStr), ts > 0,
          let sv = Double(stampStr).map(Stamps.quantizeCost)  // LXMF 1.3.0 `LXMRouter.py:656`
        else { continue }
        guard let transientID = Data(hex: hexID) else { continue }

        let filePath = msgPath + "/" + filename
        let attrs = try? fm.attributesOfItem(atPath: filePath)
        let msgSize = (attrs?[.size] as? Int) ?? 0

        // Read first 16 bytes = destination hash
        guard let fh = FileHandle(forReadingAtPath: filePath) else { continue }
        let destHash = fh.readData(ofLength: LXMessage.destinationLength)
        fh.closeFile()
        guard destHash.count == LXMessage.destinationLength else { continue }

        let entry = PropagationEntry(
          destinationHash: destHash,
          filePath: filePath,
          received: ts,
          msgSize: msgSize,
          handledPeers: [],
          unhandledPeers: [],
          stampValue: sv
        )
        lock.lock()
        unsafePropagationEntries[transientID] = entry
        lock.unlock()
      }
    }

    // Load serialised peer states.
    let peersPath = rootPath + "/peers"
    if fm.fileExists(atPath: peersPath),
      let peersData = fm.contents(atPath: peersPath),
      !peersData.isEmpty,
      case .array(let peerList) = (try? MsgPack.decode(peersData)) ?? .nil
    {
      for item in peerList {
        if case .bytes(let peerBytes) = item,
          let peer = LXMPeer.from(bytes: Data(peerBytes), router: self)
        {
          lock.lock()
          unsafePeers[peer.destinationHash] = peer
          lock.unlock()
        }
      }
    }

    // Activate configured static peers.
    //
    // Python does this immediately after rebuilding the saved peers (`LXMRouter.py:633-641`):
    // any static peer not already restored gets an entry, and one that has never been heard
    // from gets a path request, because a peer that was offline at startup does not announce
    // on its own and the solicited path response is the only way its terms are ever learned.
    for staticPeer in lock.withLock({ unsafeStaticPeers }) {
      // `addPeer` returns the existing entry when there is one, which supplies
      // Python's `if not static_peer in self.peers` (`:635`), so a peer restored from
      // disk keeps its terms and sync history rather than being replaced with a blank
      // one.
      let peer = addPeer(destinationHash: staticPeer)
      if peer.lastHeard == 0 { requestPath(staticPeer) }
    }

    // Load saved node statistics.
    let statsPath = rootPath + "/node_stats"
    if fm.fileExists(atPath: statsPath),
      let statsData = fm.contents(atPath: statsPath),
      case .map(let statsPairs) = (try? MsgPack.decode(statsData)) ?? .nil
    {
      var dict: [String: MsgPack.Value] = [:]
      for (k, v) in statsPairs { if case .string(let s) = k { dict[s] = v } }
      func statsInt(_ key: String) -> Int? { dict[key]?.asInt }
      lock.lock()
      if let v = statsInt("client_propagation_messages_received") {
        unsafeClientPropagationMessagesReceived = v
      }
      if let v = statsInt("client_propagation_messages_served") {
        unsafeClientPropagationMessagesServed = v
      }
      if let v = statsInt("unpeered_propagation_incoming") {
        unsafeUnpeeredPropagationIncoming = v
      }
      if let v = statsInt("unpeered_propagation_rx_bytes") {
        unsafeUnpeeredPropagationRxBytes = v
      }
      lock.unlock()
    }

    isPropagationNode = true
    propagationNodeStartTime = Date().timeIntervalSince1970

    // Register the offer and message_get request handlers on the propagation destination.
    // Mirrors Python's enable_propagation() lines 650-651.
    propagationDestination?.registerNativeRequestHandler(
      path: LXMPeer.offerRequestPath,
      allow: .all
    ) { [weak self] _, requestData, _, link, _ -> MsgPack.Value? in
      guard let self else { return nil }
      return self.handleOfferRequest(data: requestData, on: link)
    }

    propagationDestination?.registerNativeRequestHandler(
      path: LXMPeer.messageGetPath,
      allow: .all
    ) { [weak self] _, requestData, _, link, _ -> MsgPack.Value? in
      guard let self else { return nil }
      // Derive the client's delivery destination hash from their identity.
      let remoteDeliveryHash: Data? = link.remoteIdentity.flatMap { id in
        try? Destination(
          identity: id, direction: .in, kind: .single,
          appName: appName, aspects: ["delivery"]
        ).hash
      }
      return self.handleMessageGetRequest(
        data: requestData,
        remoteDeliveryHash: remoteDeliveryHash,
        remoteIdentityHash: link.remoteIdentity?.hash)
    }

    // LXMF 1.3.2 `LXMRouter.py:771-773`. Python registers these with `ALLOW_LIST`, whose link
    // layer sends nothing back to an identity off the list, so neither does this.
    for path in LXMRouter.controlRequestPaths {
      controlDestination?.registerNativeRequestHandler(path: path, allow: .all) {
        [weak self] _, requestData, _, link, _ -> MsgPack.Value? in
        guard let self, let remote = link.remoteIdentity?.hash,
          self.lock.withLock({ self.controlAllowedList.contains(remote) })
        else { return nil }
        return self.handleControlRequest(path: path, data: requestData)
      }
    }

    // Set up the link callbacks to accept uploads from clients/peers.
    // Mirrors Python's propagation_link_established(), which sets both the packet callback and the
    // resource callbacks (`LXMRouter.py:2189-2193`). Ordinary short messages take the packet path:
    // `LXMessage.py:439-441` chooses the PACKET representation whenever the container fits 319
    // bytes.
    propagationDestination?.onLinkEstablished = { [weak self] link in
      guard let self else { return }
      // `LXMRouter.py:2534`. `cleanLinks` closes it once it goes idle.
      self.lock.withLock { self.unsafeActivePropagationLinks[ObjectIdentifier(link)] = link }
      link.onDataReceived = { [weak self] data, inboundLink in
        self?.handleInboundPropagationPacket(data, on: inboundLink)
      }
      link.resourceStrategy = .acceptApp
      // Read when the resource is advertised: the sender may close the link once its transfer
      // completes, before the conclusion is handled here, and closing evicts the key's record.
      let keyPresented = LockedFlag(false)
      link.onResourceAdvertised = { [weak self] resource, advertisedLink -> Bool in
        guard let self else { return false }
        // A client's upload carries the app flag; a peer's sync doesn't (LXMF 1.3.2
        // `LXMRouter.py:2546-2557`).
        if self.fromStaticOnly, !resource.appFlag, !self.isStaticPeer(advertisedLink) {
          return false
        }
        if let limit = self.propagationPerSyncLimit, Int(resource.dataSize) > limit * 1000 {
          return false
        }
        // An accepted offer's resource has started arriving (`LXMRouter.py:2564-2568`).
        let key = ObjectIdentifier(advertisedLink)
        self.lock.lock()
        if self.unsafeAcceptedOfferLinks[key] != nil {
          self.unsafeAcceptedOfferLinks[key] = .transferring
        }
        keyPresented.value = self.unsafeValidatedPeerLinks[key] == true
        self.lock.unlock()
        return true
      }
      link.onResourceConcluded = { [weak self] data, _, concludingLink in
        self?.handleInboundPropagationResource(
          data, on: concludingLink, keyPresented: keyPresented.value)
      }
      // Evict this link's PN-link bookkeeping when it closes (growth fix:
      // validatedPeerLinks was inserted on every offer request but never
      // removed). Chain any pre-existing onClosed so nothing is clobbered.
      let priorOnClosed = link.onClosed
      link.onClosed = { [weak self] l in
        priorOnClosed?(l)
        guard let self else { return }
        self.lock.lock()
        self.unsafeValidatedPeerLinks.removeValue(forKey: ObjectIdentifier(l))
        self.unsafeAcceptedOfferLinks.removeValue(forKey: ObjectIdentifier(l))
        self.unsafeActivePropagationLinks.removeValue(forKey: ObjectIdentifier(l))
        self.lock.unlock()
      }
    }

    // `LXMRouter.py:403-411`: interfaces get time to come up first.
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.nodeAnnounceDelay) {
      [weak self] in
      guard let self, self.isPropagationNode else { return }
      _ = try? self.announcePropagationNode()
    }
  }

  /// Disable propagation node mode and save state.
  ///
  /// Mirrors Python's `LXMRouter.disable_propagation()`.
  public func disablePropagation() {
    guard isPropagationNode else { return }
    savePeers()
    saveNodeStats()
    propagationDestination?.deregisterRequestHandler(path: LXMPeer.offerRequestPath)
    propagationDestination?.deregisterRequestHandler(path: LXMPeer.messageGetPath)
    for path in LXMRouter.controlRequestPaths {
      controlDestination?.deregisterRequestHandler(path: path)
    }
    propagationDestination?.onLinkEstablished = nil
    isPropagationNode = false
    propagationNodeStartTime = nil
    // mirrors Python disable_propagation() line 675 (re-announces with node_state=false)
    _ = try? announcePropagationNode()
  }

  /// A single-packet propagated upload on an inbound propagation link.
  ///
  /// Mirrors Python's `propagation_packet` (`LXMRouter.py:2234-2260`): unpack
  /// `msgpack([timestamp, [lxmf_data ‖ stamp]])`, validate every propagation stamp, ingest the
  /// valid ones, and **prove the packet only when the whole set validated**: the proof is the
  /// client's delivery confirmation, and proving a partially discarded upload would tell the
  /// client the node accepted what it dropped. On any invalid stamp the reference answers
  /// `ERROR_INVALID_STAMP` on the link and tears it down (`:2253-2256`).
  ///
  /// Narrower than the resource path (`handleInboundPropagationResource`) on purpose. The
  /// reference's packet path does no autopeering, peer crediting or throttling, and the only
  /// counter it touches is the client one (`:2248`), because peers move messages through the
  /// offer/get protocol and never through bare packets. Both paths ingest through
  /// `ingestPropagatedLXM`, so stamp validation, duplicate suppression and the store limits are the
  /// same.
  func handleInboundPropagationPacket(_ data: Data, on link: Link) {
    guard case .array(let outer) = (try? MsgPack.decode(data)) ?? .nil,
      outer.count >= 2,
      case .array(let messages) = outer[1]
    else { return }

    let transientList: [Data] = messages.compactMap {
      if case .bytes(let b) = $0 { return Data(b) }
      return nil
    }

    let minCost = max(0, propagationStampCost - propagationStampCostFlexibility)
    let validated = LXStamper.validatePNStamps(transientList: transientList, targetCost: minCost)

    for entry in validated {
      lock.lock()
      unsafeClientPropagationMessagesReceived += 1
      lock.unlock()
      _ = ingestPropagatedLXM(
        lxmfData: entry.lxmfData,
        stampValue: entry.stampValue,
        stamp: entry.stamp,
        fromPeer: nil)
    }

    // Against `messages.count`, not `transientList.count`: a non-bytes element is an invalid
    // entry, and folding it out of the denominator would prove an upload the reference rejects.
    if validated.count == messages.count {
      // Synchronous with the data callback, as `proveInboundData` requires, because the
      // proof is for the packet that just fired it.
      link.proveInboundData()
    } else {
      // Python encodes the error code with `msgpack.packb([ERROR_INVALID_STAMP])`. The code is
      // above 127, so it travels as a msgpack uint.
      let reject = MsgPack.encode(.array([.uint(UInt64(LXMPeerError.invalidStamp.rawValue))]))
      _ = try? link.send(reject)
      try? link.teardown()
    }
  }

  /// Processes a resource uploaded to the propagation destination by a client or a peer.
  ///
  /// Wire format: `msgpack([timestamp, [lxmf_data_with_stamp, ...]])`, where each element is
  /// `destHash + encrypt(payload) + 32-byte-stamp`.
  ///
  /// Mirrors Python's `propagation_resource_concluded()`.
  ///
  /// `link` is the link the resource concluded on, and it identifies the sender. Python derives the
  /// remote's propagation destination from `resource.link.get_remote_identity()`
  /// (`LXMRouter.py:2348-2352`), and autopeering (`:2366-2375`) and stamp throttling (`:2449-2454`)
  /// both read it from there. Pass the link whenever one exists.
  ///
  /// `keyPresented` is whether `link` presented a valid peering key, read while the link was open;
  /// nil reads it now.
  func handleInboundPropagationResource(
    _ data: Data, on link: Link?, keyPresented presented: Bool? = nil
  ) {
    guard case .array(let outer) = (try? MsgPack.decode(data)) ?? .nil,
      outer.count >= 2,
      case .array(let messages) = outer[1]
    else { return }

    let transientList: [Data] = messages.compactMap {
      if case .bytes(let b) = $0 { return Data(b) }
      return nil
    }

    // Derived once: autopeering, stamp throttling and the single-packet upload path all need the
    // sender of this link.
    let sender = link.flatMap { remotePropagationHash(of: $0) }

    // Peer BEFORE ingesting, as the reference does (`LXMRouter.py:2366-2375` runs above the
    // validation loop at `:2400+`). The order matters: `from_peer` can only exclude a peer
    // that exists by the time its messages are stored, so peering afterwards would offer the
    // remote its own upload straight back.
    if let sender { considerAutopeering(with: sender) }

    let linkKey = link.map { ObjectIdentifier($0) }
    lock.lock()
    let senderPeer = sender.flatMap { unsafePeers[$0] }
    let keyPresented = presented ?? linkKey.map { unsafeValidatedPeerLinks[$0] == true } ?? false
    lock.unlock()

    // Only a link that presented a valid peering key may carry more than one message
    // (`LXMRouter.py:2718-2726`). Clients deliver one message per transfer.
    if let link, !(link.remoteIdentity != nil && keyPresented), messages.count > 1 {
      try? link.teardown()
      return
    }

    // Mark the batch as under validation, so offers wait for it (`LXMRouter.py:2731-2739`).
    lock.lock()
    if let linkKey, sender != nil { unsafeAcceptedOfferLinks[linkKey] = .validating }
    if let sender { unsafeValidatingPNStampsFrom[sender] = Date().timeIntervalSince1970 }
    lock.unlock()

    let minCost = max(0, propagationStampCost - propagationStampCostFlexibility)
    let validated = LXStamper.validatePNStamps(transientList: transientList, targetCost: minCost)

    // `finally` at `LXMRouter.py:2755-2765`.
    lock.lock()
    if let sender { unsafeValidatingPNStampsFrom.removeValue(forKey: sender) }
    if let linkKey { unsafeAcceptedOfferLinks.removeValue(forKey: linkKey) }
    lock.unlock()

    for entry in validated {
      // `LXMRouter.py:2434-2436`: a sync from a peer counts against that peer, not
      // against the client tally.
      //
      // Credit the peer outside `lock`: `creditInbound` takes `peerLock`, and no path may hold
      // both. They are non-reentrant `NSLock`s.
      if let senderPeer {
        senderPeer.creditInbound(bytes: entry.lxmfData.count)
      } else {
        lock.lock()
        if sender != nil {
          unsafeUnpeeredPropagationIncoming += 1
          unsafeUnpeeredPropagationRxBytes += entry.lxmfData.count
        } else {
          unsafeClientPropagationMessagesReceived += 1
        }
        lock.unlock()
      }
      _ = ingestPropagatedLXM(
        lxmfData: entry.lxmfData,
        stampValue: entry.stampValue,
        stamp: entry.stamp,
        fromPeer: senderPeer)
    }

    // A transfer carrying messages whose stamps do not validate costs this node full
    // validation over the whole set, and nothing stops the remote from retrying it at whatever
    // rate it likes. Python tears the link down, and throttles a sender it can identify
    // (`LXMRouter.py:2788-2795`).
    let invalidCount = transientList.count - validated.count
    if invalidCount > 0 {
      if let sender {
        lock.lock()
        unsafeThrottledPeers[sender] = Date().timeIntervalSince1970 + pnStampThrottle
        lock.unlock()
      }
      try? link?.teardown()
    }
  }

  /// The remote's propagation destination hash for a link it identified on, or nil if it has
  /// not identified.
  ///
  /// Python: `RNS.Destination(remote_identity, OUT, SINGLE, APP_NAME,
  /// "propagation").hash` (`LXMRouter.py:2350-2351`).
  func remotePropagationHash(of link: Link) -> Data? {
    guard let remoteIdentity = link.remoteIdentity else { return nil }
    return try? Destination(
      identity: remoteIdentity, direction: .out, kind: .single,
      appName: appName, aspects: ["propagation"]
    ).hash
  }

  private func isStaticPeer(_ link: Link) -> Bool {
    guard let hash = remotePropagationHash(of: link) else { return false }
    return staticPeers.contains(hash)
  }

  // MARK: - Propagation node control

  static let statsRequestPath = "/pn/get/stats"
  static let syncRequestPath = "/pn/peer/sync"
  static let unpeerRequestPath = "/pn/peer/unpeer"
  private static let controlRequestPaths = [statsRequestPath, syncRequestPath, unpeerRequestPath]

  /// Answers a control request from an identity already checked against the allow-list.
  ///
  /// Python: `stats_get_request`, `peer_sync_request` and `peer_unpeer_request` (LXMF 1.3.2
  /// `LXMRouter.py:937-965`).
  ///
  /// - Parameters:
  ///   - path: The requested path.
  ///   - data: The peer's propagation hash, for a sync or unpeer request.
  /// - Returns: The answer, or `nil` to send none.
  func handleControlRequest(path: String, data: MsgPack.Value) -> MsgPack.Value? {
    if path == LXMRouter.statsRequestPath { return compileStats() }
    guard case .bytes(let bytes) = data, bytes.count == LXMessage.destinationLength else {
      return .int(Int64(LXMPeerError.invalidData.rawValue))
    }
    guard let peer = peers[Data(bytes)] else {
      return .int(Int64(LXMPeerError.notFound.rawValue))
    }
    if path == LXMRouter.syncRequestPath {
      peer.sync()
    } else {
      unpeer(destinationHash: peer.destinationHash)
    }
    return .bool(true)
  }

  /// This propagation node's statistics, as `lxmd --status` reads them.
  ///
  /// Mirrors Python's `LXMRouter.compile_stats()` (LXMF 1.3.2 `LXMRouter.py:866-935`), key for
  /// key.
  ///
  /// - Returns: The statistics, or `nil` when this router isn't a propagation node.
  public func compileStats() -> MsgPack.Value? {
    guard isPropagationNode, let identity, let propagationDestination else { return nil }
    func map(_ pairs: KeyValuePairs<String, MsgPack.Value>) -> MsgPack.Value {
      .map(pairs.map { (.string($0.key), $0.value) })
    }
    func int(_ value: Int?) -> MsgPack.Value { value.map { .int(Int64($0)) } ?? .nil }
    func double(_ value: Double?) -> MsgPack.Value { value.map { .double($0) } ?? .nil }

    let peers = peers
    let staticPeers = staticPeers
    let peerStats = peers.values.map { peer -> (MsgPack.Value, MsgPack.Value) in
      let hash = peer.destinationHash
      let stats = map([
        "type": .string(staticPeers.contains(hash) ? "static" : "discovered"),
        "state": int(Int(peer.state.rawValue)),
        "alive": .bool(peer.alive),
        "name": peer.name.map { .string($0) } ?? .nil,
        "remote_impl": pnMetadataValue(pnMetaImplName, in: peer.metadata) ?? .nil,
        "remote_vers": pnMetadataValue(pnMetaVersion, in: peer.metadata) ?? .nil,
        "last_heard": int(Int(peer.lastHeard)),
        "next_sync_attempt": double(peer.nextSyncAttempt),
        "last_sync_attempt": double(peer.lastSyncAttempt),
        "sync_backoff": double(peer.syncBackoff),
        "peering_timebase": double(peer.peeringTimebase),
        "ler": int(Int(peer.linkEstablishmentRate)),
        "str": int(Int(peer.syncTransferRate)),
        "transfer_limit": double(peer.propagationTransferLimit),
        "sync_limit": double(peer.propagationSyncLimit),
        "target_stamp_cost": double(peer.propagationStampCost),
        "stamp_cost_flexibility": double(peer.propagationStampCostFlexibility),
        "peering_cost": double(peer.peeringCost),
        "peering_key": double(peer.peeringKeyValue),
        "network_distance": int(transport.hopsToOrUnknown(hash)),
        "rx_bytes": int(peer.rxBytes),
        "tx_bytes": int(peer.txBytes),
        "acceptance_rate": double(peer.acceptanceRate),
        "messages": map([
          "offered": int(peer.offered),
          "outgoing": int(peer.outgoing),
          "incoming": int(peer.incoming),
          "unhandled": int(peer.unhandledMessageCount),
        ]),
      ])
      return (.bytes(hash), stats)
    }

    let started = propagationNodeStartTime ?? Date().timeIntervalSince1970
    return map([
      "identity_hash": .bytes(identity.hash),
      "destination_hash": .bytes(propagationDestination.hash),
      "uptime": .double(Date().timeIntervalSince1970 - started),
      "delivery_limit": int(deliveryPerTransferLimit),
      "propagation_limit": int(propagationPerTransferLimit),
      "sync_limit": int(propagationPerSyncLimit),
      "target_stamp_cost": .double(propagationStampCost),
      "stamp_cost_flexibility": .double(propagationStampCostFlexibility),
      "peering_cost": .double(peeringCost),
      "max_peering_cost": .double(maxPeeringCost),
      "autopeer_maxdepth": int(autopeerMaxdepth),
      "from_static_only": .bool(fromStaticOnly),
      "messagestore": map([
        "count": int(propagationEntries.count),
        "bytes": int(messageStorageSize()),
        "limit": int(messageStorageLimit),
      ]),
      "clients": map([
        "client_propagation_messages_received": int(clientPropagationMessagesReceived),
        "client_propagation_messages_served": int(clientPropagationMessagesServed),
      ]),
      "unpeered_propagation_incoming": int(unpeeredPropagationIncoming),
      "unpeered_propagation_rx_bytes": int(unpeeredPropagationRxBytes),
      "static_peers": int(staticPeers.count),
      "discovered_peers": int(peers.count - staticPeers.count),
      "total_peers": int(peers.count),
      "max_peers": int(maxPeers),
      "peers": .map(peerStats),
    ])
  }

  // MARK: - Message store

  /// Total bytes currently used by the message store.
  ///
  /// Returns nil when not acting as a propagation node.
  /// Python: `LXMRouter.message_storage_size()`.
  public func messageStorageSize() -> Int? {
    guard isPropagationNode else { return nil }
    lock.lock()
    defer { lock.unlock() }
    return unsafePropagationEntries.values.reduce(0) { $0 + $1.msgSize }
  }

  /// Set the maximum total bytes for the message store.
  ///
  /// Mirrors Python `LXMRouter.set_message_storage_limit()`.
  public func setMessageStorageLimit(
    kilobytes: Int? = nil,
    megabytes: Int? = nil,
    gigabytes: Int? = nil
  ) {
    var bytes = 0
    if let kb = kilobytes { bytes += kb * 1000 }
    if let mb = megabytes { bytes += mb * 1_000_000 }
    if let gb = gigabytes { bytes += gb * 1_000_000_000 }
    messageStorageLimit = bytes == 0 ? nil : bytes
  }

  /// Store an incoming LXMF message in the message store.
  ///
  /// The file is named `<hex_transient_id>_<timestamp>_<stamp_value>`.
  ///
  /// - Parameters:
  ///   - lxmfData: Raw LXMF bytes (without the trailing stamp).
  ///   - transientID: SHA-256 hash of `lxmfData` (the message's unique ID).
  ///   - stampValue: Proof-of-work value of the stamp.
  ///   - stamp: The 32-byte stamp appended to lxmfData on disk.
  /// - Returns: The created PropagationEntry, or nil if storage failed.
  @discardableResult
  public func addToMessageStore(
    lxmfData: Data, transientID: Data,
    stampValue: Double, stamp: Data
  ) -> PropagationEntry? {
    guard let mp = messagePath else { return nil }
    guard lxmfData.count >= LXMessage.destinationLength else { return nil }

    // Existing entry? Skip. (dedup check under the lock)
    //
    // The tombstone cache is checked alongside it: once a message has been
    // delivered and pruned from propagationEntries, only
    // locallyProcessedTransientIDs remembers it, and without that check the
    // very next peer to offer it would have it re-ingested from scratch.
    // Mirrors Python's `not transient_id in self.propagation_entries and
    // not transient_id in self.locally_processed_transient_ids`.
    lock.lock()
    if let existing = unsafePropagationEntries[transientID] {
      lock.unlock()
      return existing
    }
    if locallyProcessedTransientIDs[transientID] != nil {
      lock.unlock()
      return nil
    }
    lock.unlock()

    let received = Date().timeIntervalSince1970
    let hexID = transientID.hexString
    // LXMF 1.3.0 `LXMRouter.py:2874-2877`.
    let stampValue = Stamps.quantizeCost(stampValue)
    let filename = "\(hexID)_\(received)_\(stampValue)"
    let filePath = mp + "/" + filename

    // Write lxmfData + stamp to disk, OUTSIDE the lock (blocking I/O).
    var fileBytes = lxmfData
    fileBytes.append(stamp)
    guard (try? fileBytes.write(to: URL(fileURLWithPath: filePath))) != nil else { return nil }

    let destHash = Data(lxmfData.prefix(LXMessage.destinationLength))
    // Re-check dedup + construct the entry under the lock. A concurrent add of the same
    // transientID that won while the file was written is honored, and its entry is returned.
    lock.lock()
    if let existing = unsafePropagationEntries[transientID] {
      lock.unlock()
      // A concurrent add won the race; drop the file just written so it isn't orphaned.
      try? FileManager.default.removeItem(atPath: filePath)
      return existing
    }
    let entry = PropagationEntry(
      destinationHash: destHash,
      filePath: filePath,
      received: received,
      msgSize: fileBytes.count,
      handledPeers: [],
      // Empty, as the reference constructs it (`LXMRouter.py:2518`, and `:586-587` on load
      // from disk). Populating it with every peer here would make the store the *first*
      // writer of the unhandled set and leave the distribution queue's origin exclusion
      // (`:2484`, `if peer != from_peer`) with nothing to exclude: the peer that uploaded a
      // message would already be recorded as needing it before the queue is consulted.
      // `flushPeerDistributionQueue` is now the single writer.
      unhandledPeers: [],
      stampValue: stampValue
    )
    unsafePropagationEntries[transientID] = entry
    lock.unlock()
    return entry
  }

  /// Remove a message from the store (delete file + entry).
  ///
  /// Python: `os.unlink(filepath)` + `propagation_entries.pop(transient_id)`.
  public func removeFromMessageStore(transientID: Data) {
    // Remove the entry under the lock; snapshot its path and unlink OUTSIDE.
    lock.lock()
    guard let entry = unsafePropagationEntries.removeValue(forKey: transientID) else {
      lock.unlock()
      return
    }
    // Remember that it was handled, so it is not re-ingested after the entry
    // is gone. Expired on the same schedule as the delivered cache.
    locallyProcessedTransientIDs[transientID] = Date().timeIntervalSince1970
    lock.unlock()
    try? FileManager.default.removeItem(atPath: entry.filePath)
  }

  /// Clean the message store: purge entries older than `messageExpiry`, then, over the storage
  /// limit, remove the heaviest entries by ``getWeight(transientID:)`` first.
  ///
  /// Mirrors Python's `LXMRouter.clean_message_store()` (`LXMRouter.py:1152-1222`).
  public func cleanMessageStore() {
    guard isPropagationNode else { return }

    // Snapshot under the lock; delete OUTSIDE (removeFromMessageStore and getWeight self-lock).
    lock.lock()
    let snapshot = unsafePropagationEntries
    lock.unlock()

    let now = Date().timeIntervalSince1970
    let expired = snapshot.filter { now > $0.value.received + Self.messageExpiry }
    for tid in expired.keys { removeFromMessageStore(transientID: tid) }

    guard let limit = messageStorageLimit else { return }
    let remaining = snapshot.filter { expired[$0.key] == nil }
    var currentSize = remaining.values.reduce(0) { $0 + $1.msgSize }
    guard currentSize > limit else { return }
    let sorted = remaining.map { ($0.key, $0.value, getWeight(transientID: $0.key)) }
      .sorted { $0.2 > $1.2 }

    for (tid, entry, _) in sorted {
      guard currentSize > limit else { break }
      currentSize -= entry.msgSize
      removeFromMessageStore(transientID: tid)
    }
  }

  // MARK: - Synchronized propagationEntries accessors (used by LXMPeer)
  //
  // LXMPeer must NOT touch `propagationEntries` directly, because the in-place value
  // mutations (handledPeers/unhandledPeers) and reads run on link-callback / sync
  // threads concurrently with the router's own PN handlers. These accessors serialize
  // every such access under the router `lock`. Each is a leaf operation (no callout),
  // so it is safe to hold the lock for its duration.

  func peerEntryExists(_ transientID: Data) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return unsafePropagationEntries[transientID] != nil
  }
  func peerEntry(_ transientID: Data) -> PropagationEntry? {
    lock.lock()
    defer { lock.unlock() }
    return unsafePropagationEntries[transientID]
  }
  func peerHandledTransientIDs(for destinationHash: Data) -> [Data] {
    lock.lock()
    defer { lock.unlock() }
    return unsafePropagationEntries.compactMap {
      $0.value.handledPeers.contains(destinationHash) ? $0.key : nil
    }
  }
  func peerUnhandledTransientIDs(for destinationHash: Data) -> [Data] {
    lock.lock()
    defer { lock.unlock() }
    return unsafePropagationEntries.compactMap {
      $0.value.unhandledPeers.contains(destinationHash) ? $0.key : nil
    }
  }
  /// Add `destinationHash` to the entry's handledPeers.
  ///
  /// Returns true iff the entry
  /// existed and the peer was newly added (so the caller can invalidate its count cache).
  @discardableResult
  func peerAddHandled(_ transientID: Data, destinationHash: Data) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard let entry = unsafePropagationEntries[transientID] else { return false }
    guard !entry.handledPeers.contains(destinationHash) else { return false }
    unsafePropagationEntries[transientID]?.handledPeers.append(destinationHash)
    return true
  }
  @discardableResult
  func peerAddUnhandled(_ transientID: Data, destinationHash: Data) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard let entry = unsafePropagationEntries[transientID] else { return false }
    guard !entry.unhandledPeers.contains(destinationHash) else { return false }
    unsafePropagationEntries[transientID]?.unhandledPeers.append(destinationHash)
    return true
  }
  @discardableResult
  func peerRemoveUnhandled(_ transientID: Data, destinationHash: Data) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard unsafePropagationEntries[transientID] != nil else { return false }
    unsafePropagationEntries[transientID]?.unhandledPeers.removeAll { $0 == destinationHash }
    return true
  }

  // MARK: - Seeding, for tests
  //
  // A test builds a message store through these, never by assigning into `propagationEntries`,
  // which would race the job loop. Each takes `lock` like the production path it stands in for.
  // They are `internal`, so an application can't reach them.

  /// Insert or remove a message-store entry.
  ///
  /// Passing `nil` removes it.
  func seedPropagationEntry(_ transientID: Data, _ entry: PropagationEntry?) {
    lock.lock()
    defer { lock.unlock() }
    unsafePropagationEntries[transientID] = entry
  }

  /// Mark a sender as having a stamp batch under validation.
  func seedValidatingPNStamps(from propagationHash: Data) {
    lock.lock()
    defer { lock.unlock() }
    unsafeValidatingPNStampsFrom[propagationHash] = Date().timeIntervalSince1970
  }

  /// Record an accepted sync offer's state for a link.
  func seedAcceptedOffer(_ linkID: ObjectIdentifier, _ state: OfferState?) {
    lock.lock()
    defer { lock.unlock() }
    unsafeAcceptedOfferLinks[linkID] = state
  }

  /// The accepted sync offer's state for a link, or `nil` when none is recorded.
  func acceptedOfferState(_ linkID: ObjectIdentifier) -> OfferState? {
    lock.lock()
    defer { lock.unlock() }
    return unsafeAcceptedOfferLinks[linkID]
  }

  /// Senders with a stamp batch under validation now.
  func validatingPNStampSenders() -> Set<Data> {
    lock.lock()
    defer { lock.unlock() }
    return Set(unsafeValidatingPNStampsFrom.keys)
  }

  /// Throttle a remote until `until`, or clear it with `nil`.
  func seedThrottledPeer(_ destinationHash: Data, until: TimeInterval?) {
    lock.lock()
    defer { lock.unlock() }
    unsafeThrottledPeers[destinationHash] = until
  }

  /// Set any of the four propagation counters; `nil` leaves one unchanged.
  func seedPropagationCounters(
    clientReceived: Int? = nil,
    clientServed: Int? = nil,
    unpeeredIncoming: Int? = nil,
    unpeeredRxBytes: Int? = nil
  ) {
    lock.lock()
    defer { lock.unlock() }
    if let v = clientReceived { unsafeClientPropagationMessagesReceived = v }
    if let v = clientServed { unsafeClientPropagationMessagesServed = v }
    if let v = unpeeredIncoming { unsafeUnpeeredPropagationIncoming = v }
    if let v = unpeeredRxBytes { unsafeUnpeeredPropagationRxBytes = v }
  }

  /// Records `slow` as the `slowPath(_:)` answer for `destinationHash`, stamped with `clock()`.
  func seedSlowPath(_ destinationHash: Data, _ slow: Bool) {
    slowPathLock.lock()
    defer { slowPathLock.unlock() }
    unsafeSlowPathCache[destinationHash] = (slow, clock())
  }

  /// Set or clear the time this router last requested a path to `destinationHash`.
  func seedPathRequestTime(_ destinationHash: Data, _ time: TimeInterval?) {
    pathRequestLock.lock()
    defer { pathRequestLock.unlock() }
    unsafePathRequestTimes[destinationHash] = time
  }

  /// The recorded path request times.
  func pathRequestTimesSnapshot() -> [Data: TimeInterval] {
    pathRequestLock.lock()
    defer { pathRequestLock.unlock() }
    return unsafePathRequestTimes
  }

  // MARK: - Static peers

  /// Declare the propagation destinations this node is always peered with.
  ///
  /// This is the operator's configuration, not discovered state: Python takes it as a constructor
  /// argument (`LXMRouter.py:211-219`). The router reads it under `lock` on every use (`:2689`,
  /// `:2962`, `:3094`), so set it through this method.
  public func setStaticPeers(_ hashes: Set<Data>) {
    lock.lock()
    defer { lock.unlock() }
    unsafeStaticPeers = hashes
  }

  /// Add one static peer, leaving the rest in place.
  public func addStaticPeer(_ destinationHash: Data) {
    lock.lock()
    defer { lock.unlock() }
    unsafeStaticPeers.insert(destinationHash)
  }

  /// Set the maximum number of peers this node holds.
  ///
  /// The router reads it under `lock` in the peering admission check and in the rotation bound, so
  /// set it through this method.
  public func setMaxPeers(_ count: Int) {
    lock.lock()
    defer { lock.unlock() }
    unsafeMaxPeers = count
  }

  // MARK: - Outbound sync seam

  /// Builds the context an outbound sync to `peer` needs.
  ///
  /// It's the only place the outbound path touches the outside world.
  ///
  /// It's a router method because it reads the private `transport` and `identity` on the peer's
  /// behalf. `LXMPeer` gets a value with no router in it, so the outbound path can use only what
  /// `PeerSyncContext` declares.
  ///
  /// Returns `nil`, and the caller postpones, when the router has no identity, when the transport
  /// can't recall the peer's identity, or when the peer's propagation destination can't be built.
  /// Python logs the same three conditions and returns (`LXMPeer.py:392-393`, `:248-256`).
  func makePeerSyncContext(for peer: LXMPeer) -> PeerSyncContext? {
    lock.lock()
    let routerIdentity = identity
    lock.unlock()
    guard let routerIdentity else { return nil }

    // Always from the peer's own destination hash. `Identity.recall(destinationHash:)` is the
    // wrong call here. It routes through `Reticulum.shared`, and LXMF is constructed with an
    // explicit transport.
    guard let peerIdentity = transport.recall(identity: peer.destinationHash) else {
      requestPath(peer.destinationHash)  // the answer carries the identity (`LXMPeer.py:248-256`)
      return nil
    }
    guard
      let destination = try? Destination(
        identity: peerIdentity, direction: .out,
        kind: .single, appName: appName,
        aspects: ["propagation"])
    else {
      return nil
    }

    return PeerSyncContext(
      routerIdentity: routerIdentity,
      peerIdentity: peerIdentity,
      destination: destination,
      transport: transport,
      requestPath: { [weak self] in self?.requestPath($0) },
      now: { Date().timeIntervalSince1970 },
      messageBytes: { [weak self] transientID in
        guard let path = self?.peerEntry(transientID)?.filePath else { return nil }
        return try? Data(contentsOf: URL(fileURLWithPath: path))
      },
      entryExists: { [weak self] in self?.peerEntryExists($0) ?? false },
      weight: { [weak self] in self?.getWeight(transientID: $0) ?? 0 },
      size: { [weak self] in self?.getSize(transientID: $0) ?? 0 },
      stampValue: { [weak self] in self?.getStampValue(transientID: $0) ?? 0 },
      unpeer: { [weak self] in self?.unpeer(destinationHash: $0) },
      throttleWait: LXMRouter.pnStampThrottle
    )
  }

  // MARK: - Peer management

  /// Peer with a propagation node, or update an existing peering.
  ///
  /// Mirrors Python's `LXMRouter.peer()` (`LXMRouter.py:2004-2047`). This is the **only** way a
  /// peer is created: the reference applies its limits here rather than at the call sites that
  /// peer, so no caller can peer some other way and skip them.
  ///
  /// An existing peer is updated only when `timestamp` is newer than its current peering
  /// timebase (`:2013`), so a replayed or reordered announce cannot reset a peer's negotiated
  /// state.
  public func peer(
    destinationHash: Data,
    timestamp: TimeInterval,
    transferLimit: Double?,
    syncLimit: Double?,
    stampCost: Double,
    stampCostFlexibility: Double,
    peeringCost: Double,
    metadata: MsgPack.Value?
  ) {
    lock.lock()
    let existing = unsafePeers[destinationHash]
    let tableIsFull = unsafePeers.count >= unsafeMaxPeers
    lock.unlock()

    // The ceiling is about what the remote *demands*, so it is checked before anything else
    // and applies to an existing peering too: a peer that raises its cost past what this node
    // pays has the peering broken, not only a new one declined (`LXMRouter.py:2005-2010`).
    guard peeringCost <= maxPeeringCost else {
      if existing != nil { unpeer(destinationHash: destinationHash, timestamp: timestamp) }
      return
    }

    if let existing {
      guard timestamp > existing.peeringTimebase else { return }
      apply(
        announcedTimestamp: timestamp, transferLimit: transferLimit,
        syncLimit: syncLimit, stampCost: stampCost,
        stampCostFlexibility: stampCostFlexibility, peeringCost: peeringCost,
        metadata: metadata, to: existing)
      // Python also clears the backoff on re-peering (`:2017-2018`), so a peer that comes
      // back after a run of failures is retried at once rather than after its accumulated
      // wait.
      existing.clearSyncBackoff()
      return
    }

    // The bound applies to admitting a *new* peer only. An existing peer's negotiated
    // limits are still updated above, or a full node stops tracking what its peers accept.
    guard !tableIsFull else { return }

    let peer = addPeer(destinationHash: destinationHash)
    apply(
      announcedTimestamp: timestamp, transferLimit: transferLimit,
      syncLimit: syncLimit, stampCost: stampCost,
      stampCostFlexibility: stampCostFlexibility, peeringCost: peeringCost,
      metadata: metadata, to: peer)
  }

  /// The field assignments Python makes identically in both branches of `peer()`
  /// (`:2014-2029` and `:2035-2046`), shared so the two cannot drift apart.
  private func apply(
    announcedTimestamp: TimeInterval,
    transferLimit: Double?,
    syncLimit: Double?,
    stampCost: Double,
    stampCostFlexibility: Double,
    peeringCost: Double,
    metadata: MsgPack.Value?,
    to peer: LXMPeer
  ) {
    // The peer takes `peerLock` once for the whole set. Don't hold `lock` here: no path may hold
    // both.
    peer.adoptAnnouncedTerms(
      announcedTimestamp: announcedTimestamp,
      transferLimit: transferLimit,
      syncLimit: syncLimit,
      stampCost: stampCost,
      stampCostFlexibility: stampCostFlexibility,
      peeringCost: peeringCost,
      metadata: metadata)
  }

  /// Peer with the sender of a sync, if the reference's conditions are met.
  ///
  /// Python does this on concluding an incoming propagation transfer (`LXMRouter.py:2357-2375`):
  /// a remote that is not already a peer, whose recalled announce data says it is an active
  /// propagation node, is peered with when autopeering is on and it is within
  /// `autopeer_maxdepth` hops.
  func considerAutopeering(with propagationHash: Data) {
    guard autopeer else { return }

    lock.lock()
    let alreadyPeered = unsafePeers[propagationHash] != nil
    lock.unlock()
    guard !alreadyPeered else { return }

    guard
      let announce = PropagationNodeAnnounce(
        appData: transport.recallAppData(forDestination: propagationHash)),
      announce.isPropagationNode
    else { return }

    // Python's `Transport.hops_to` answers `PATHFINDER_M` (128) for a destination it has no
    // path to, so an unknown hop count fails the depth test rather than passing it.
    guard let hops = transport.hopsTo(propagationHash),
      Int(hops) <= autopeerMaxdepth
    else { return }

    peer(
      destinationHash: propagationHash,
      timestamp: announce.timebase,
      transferLimit: announce.transferLimit,
      syncLimit: announce.syncLimit,
      stampCost: announce.stampCost,
      stampCostFlexibility: announce.stampCostFlexibility,
      peeringCost: announce.peeringCost,
      metadata: announce.metadata)
  }

  /// Handles a propagation node's announce.
  ///
  /// Mirrors `LXMF/Handlers.py:41-99`: the outbound-PN trigger, then peering.
  ///
  /// This is the proactive half of autopeering, and it starts the relationship.
  /// `considerAutopeering(with:)` is the reactive half, on the incoming-sync path. It runs only for
  /// a remote that has already synced to this router, which no remote does until someone peers.
  func handlePropagationNodeAnnounce(
    destinationHash: Data,
    appData: Data?,
    isPathResponse: Bool
  ) {
    // `Handlers.py:44-54`: the configured outbound PN is back; retry propagated messages
    // now rather than at the next delivery attempt.
    if outboundPropagationNode == destinationHash,
      propagationNodeAnnounceDataIsValid(appData)
    {
      triggerPropagatedOutbound()
    }

    // `Handlers.py:56`: the rest is a propagation node's business only. A client has no
    // peer table to put anything in.
    guard isPropagationNode else { return }
    guard let announce = PropagationNodeAnnounce(appData: appData) else { return }

    lock.lock()
    let isStatic = unsafeStaticPeers.contains(destinationHash)
    let existingPeer = unsafePeers[destinationHash]
    lock.unlock()
    // `lastHeard` takes `peerLock`, so read it after `lock` is released.
    let lastHeard = existingPeer?.lastHeard

    func adoptTerms() {
      peer(
        destinationHash: destinationHash,
        timestamp: announce.timebase,
        transferLimit: announce.transferLimit,
        syncLimit: announce.syncLimit,
        stampCost: announce.stampCost,
        stampCostFlexibility: announce.stampCostFlexibility,
        peeringCost: announce.peeringCost,
        metadata: announce.metadata)
    }

    if isStatic {
      // `Handlers.py:68-78`. A static peering is the operator's decision, so it does not
      // consult `autopeer` or the depth limit. It accepts a path response only when the peer
      // has never been heard from, which is how a peer that was offline at startup is
      // learned at all, since a solicited path response is the only announce it produces.
      guard !isPathResponse || (lastHeard ?? 0) == 0 else { return }
      adoptTerms()
      return
    }

    // `Handlers.py:81`. `not is_path_response` gates autopeering only: a path response is a
    // replayed announce this node solicited, so peering off one means peering off an
    // advertisement of unknown age.
    guard autopeer, !isPathResponse else { return }

    guard announce.isPropagationNode else {
      // `:98-99`: it says it has stopped propagating. Take it at its word rather
      // than waiting for MAX_UNREACHABLE failed syncs to cull it.
      unpeer(destinationHash: destinationHash, timestamp: announce.timebase)
      return
    }

    // `:83`. An unknown hop count is out of range, not zero hops. Python gets that from
    // `hops_to` answering `PATHFINDER_M`; `hopsTo` answers nil, so it is a decision here.
    guard let hops = transport.hopsTo(destinationHash), Int(hops) <= autopeerMaxdepth else {
      // `:93-96`: an existing peer that has moved out of range is dropped, so the
      // depth limit bounds which peers are *held*, not only which are acquired.
      unpeer(destinationHash: destinationHash, timestamp: announce.timebase)
      return
    }

    adoptTerms()
  }

  /// Insert a peer into the table unconditionally.
  ///
  /// The internal half of `peer(destinationHash:...)`, which is where the reference's peering
  /// conditions live. Not public: a caller that reached this directly would bypass them.
  @discardableResult
  func addPeer(
    destinationHash: Data,
    syncStrategy: LXMSyncStrategy = LXMPeer.defaultSyncStrategy
  ) -> LXMPeer {
    lock.lock()
    if let existing = unsafePeers[destinationHash] {
      lock.unlock()
      return existing
    }
    let peer = LXMPeer(
      router: self, destinationHash: destinationHash,
      syncStrategy: syncStrategy)
    unsafePeers[destinationHash] = peer
    lock.unlock()
    // NOT seeded with the existing store. Python's `peer()` constructs the peer, sets its
    // advertised terms, and stops (`LXMRouter.py:2032-2045`); `unhandled_messages` is derived
    // from the store's per-entry peer lists (`LXMPeer.py:583-588`), so a peer created now
    // appears in none of them and starts empty. Back-filling made a node's first act after
    // autopeering be to offer the new peer its entire store, including, because autopeering
    // happens after ingest, the messages that peer had just uploaded.
    //
    // Restore is the opposite case and does seed: `LXMPeer.from(bytes:router:)` re-adds the
    // sets that were recorded before the restart (`LXMPeer.py:118-129`).
    return peer
  }

  // MARK: - Periodic jobs

  /// One entry of the periodic job schedule.
  ///
  /// The schedule is data so that a test can compare which routines run, and how often, against the
  /// reference (`LXMRouter.py:880-911`).
  public struct Job: Sendable {
    /// The routine's name, matching the Swift method it dispatches.
    public let name: String
    /// How many ticks apart it runs.
    ///
    /// Python's `JOB_*_INTERVAL`.
    public let interval: Int
    /// Whether the reference runs it only on a propagation node.
    public let propagationNodeOnly: Bool
    /// Non-nil when the port schedules the routine but has not implemented it yet, saying why.
    ///
    /// Recorded rather than left out of the schedule: an omitted routine is indistinguishable
    /// from one nobody noticed.
    public let pendingReason: String?
    /// The reason this port runs a routine that the reference's `jobs()` doesn't, or nil for one
    /// the reference runs.
    ///
    /// A test compares the schedule against `LXMRouter.py:880-911`, so every addition must give a
    /// reason.
    public let additionReason: String?
    let run: @Sendable (LXMRouter) -> Void

    init(
      _ name: String, every interval: Int, propagationNodeOnly: Bool = false,
      pending pendingReason: String? = nil, addedBecause additionReason: String? = nil,
      run: @escaping @Sendable (LXMRouter) -> Void = { _ in }
    ) {
      self.name = name
      self.interval = interval
      self.propagationNodeOnly = propagationNodeOnly
      self.pendingReason = pendingReason
      self.additionReason = additionReason
      self.run = run
    }
  }

  /// Why `savePeers` is in this port's schedule and not in the reference's.
  static let savePeersAdditionReason = """
    The reference persists the peer table on exit only — atexit plus SIGINT/SIGTERM handlers \
    (LXMRouter.py:307-309, :1400-1423) — which suits a daemon that is stopped politely. This \
    port's primary consumer is an iOS app, terminated without notice and unable to run an \
    exit handler at all, so exit-only persistence would lose every peer's handled/unhandled \
    sets, peering timebase and measured transfer rates on each kill. Periodic saving also \
    covers the daemon case; disablePropagation still saves immediately.
    """

  /// The reference's `jobs()` as a schedule.
  ///
  /// Mirrors `LXMRouter.py:880-911`.
  public static let jobSchedule: [Job] = [
    .init("processOutbound", every: jobOutboundInterval) { $0.processOutbound() },

    // On its own thread, as `LXMRouter.py:896` starts one.
    .init("processDeferredStamps", every: jobStampsInterval) { router in
      DispatchQueue.global(qos: .utility).async { router.processDeferredStamps() }
    },

    .init("cleanLinks", every: jobLinksInterval) { $0.cleanLinks() },
    .init("cleanResourceTracking", every: jobResourceInterval) { $0.cleanResourceTracking() },

    .init("cleanTransientIDCaches", every: jobTransientInterval) {
      $0.cleanTransientIDCaches()
      $0.saveLocallyDeliveredTransientIDs()
      $0.saveLocallyProcessedTransientIDs()
    },

    .init("cleanMessageStore", every: jobStoreInterval, propagationNodeOnly: true) {
      $0.cleanMessageStore()
    },
    .init("flushQueues", every: jobPeerIngestInterval, propagationNodeOnly: true) {
      $0.flushQueues()
    },
    .init("rotatePeers", every: jobRotateInterval, propagationNodeOnly: true) {
      $0.rotatePeers()
    },
    .init("syncPeers", every: jobPeerSyncInterval, propagationNodeOnly: true) {
      $0.syncPeers()
    },

    // Shares the peer-sync interval but sits *outside* its propagation-node guard
    // (`LXMRouter.py:908-910`): a client throttled by a node it talked to needs its own record
    // expired too.
    .init("cleanThrottledPeers", every: jobPeerSyncInterval) { $0.cleanThrottledPeers() },

    .init("cleanOutboundStampCosts", every: jobStampCostInterval) {
      $0.cleanOutboundStampCosts()
      $0.cleanAvailableTickets()
    },

    .init(
      "savePeers", every: jobSaveInterval, propagationNodeOnly: true,
      addedBecause: savePeersAdditionReason
    ) {
      $0.savePeers()
      $0.saveNodeStats()
    },
  ]

  /// Run the routines due on this tick, and return their names.
  ///
  /// The return value is what makes dispatch observable without instrumenting production: a test
  /// can drive the schedule and see exactly which routines ran on which tick. `LXMRouter` is
  /// `public final`, so there is no subclass to spy with.
  @discardableResult
  public func jobs() -> [String] {
    // The tick counter is shared. `startJobLoop` dispatches this onto a queue, so a tick that
    // outruns its interval leaves two workers inside `jobs()`. Increment and read in one step, or
    // two ticks get the same number and a scheduled routine is skipped, since dispatch is `tick %
    // interval`.
    //
    // Release the lock before any `job.run(self)`, because every job takes it.
    lock.lock()
    processingCount &+= 1
    let tick = processingCount
    lock.unlock()

    var ran: [String] = []
    for job in LXMRouter.jobSchedule where tick % job.interval == 0 {
      guard !job.propagationNodeOnly || isPropagationNode else { continue }
      guard job.pendingReason == nil else { continue }
      job.run(self)
      ran.append(job.name)
    }
    return ran
  }

  /// Tear down links that have sat idle past their limit.
  ///
  /// Mirrors the link-reaping half of Python's `clean_links()` (`LXMRouter.py:951-975`). A link
  /// held open indefinitely pins a slot in the link table of **every relay along its path**, not
  /// just locally, and keepalive traffic keeps flowing over it.
  ///
  /// The reference's `clean_links` also maps outbound-propagation link closure onto the sync state
  /// machine (`:991-1000`). `reapClosedOutboundPropagationLink()` does that mapping. It's called
  /// here on the reference's schedule, and from the link's own `onClosed`.
  /// - Parameters:
  ///   - peerSyncMaxInactivity: how long a propagation link, inbound or to a peer, may go quiet
  ///     before it is torn down. An argument only so a test can reap without waiting out the real
  ///     budget; production always takes the default.
  ///   - syncStallTimeout: how long a client sync may sit with no state transition and no
  ///     progress before it is failed and its link torn down. Port-only: the reference's
  ///     watchdog only catches links that die, so a caller waiting on a terminal state for a
  ///     stuck transfer would wait forever.
  public func cleanLinks(
    peerSyncMaxInactivity: TimeInterval =
      LXMRouter.propagationLinkMaxInactivity,
    syncStallTimeout: TimeInterval =
      LXMRouter.propagationSyncStallTimeout
  ) {
    lock.lock()
    let direct = directLinks
    let propagation = unsafeActivePropagationLinks
    let peerList = Array(unsafePeers.values)
    lock.unlock()

    // A link still being established is never culled as inactive (`LXMRouter.py:1066`).
    for (destinationHash, link) in direct
    where ![.pending, .handshake].contains(link.status)
      && link.noDataFor() > LXMRouter.linkMaxInactivity
    {
      try? link.teardown()
      lock.lock()
      directLinks.removeValue(forKey: destinationHash)
      unsafeValidatedPeerLinks.removeValue(forKey: ObjectIdentifier(link))
      if let linkID = link.linkID { backchannelIdentifiedLinkIDs.remove(linkID) }
      lock.unlock()
    }

    for (key, link) in propagation
    where link.noDataFor() > peerSyncMaxInactivity {
      lock.lock()
      unsafeActivePropagationLinks.removeValue(forKey: key)
      unsafeAcceptedOfferLinks.removeValue(forKey: key)
      lock.unlock()
      try? link.teardown()
    }

    // A peer's own outbound sync link is in neither collection above. `directLinks` is for
    // delivery, and `activePropagationLinks` is for links that other nodes opened to this router.
    // Python leaves these to the RNS watchdog (`LXMRouter.py:991-1000`).
    //
    // `syncPeers` selects only peers in `.idle`, so a peer stalled in mid-sync would leave the
    // rotation for good. Three stalls reach here: a `.linkReady` peer whose offer had nothing left
    // in it, a `.responseReceived` peer that was denied or throttled, and a `.requestSent` peer
    // whose send failed.
    for peer in peerList { peer.reapStalledSyncLink(maxInactivity: peerSyncMaxInactivity) }

    // The outbound half of the reference's `clean_links` (`LXMRouter.py:991-1000`): a closed
    // client-sync link is mapped onto the sync state machine. The `onClosed` handlers already
    // do this the moment closure fires; this is the periodic safety net for a link whose
    // callback was lost or replaced.
    reapClosedOutboundPropagationLink()

    // Port-only stall bound: a sync on a *live* link that has stopped moving,
    // so no closure fires and no response comes. Activity is any state
    // transition or progress update; see `propagationTransferLastActivity`.
    switch propagationTransferState {
    case .pathRequested, .linkEstablishing, .linkEstablished, .requestSent, .receiving:
      if Date().timeIntervalSince1970 - propagationTransferLastActivity > syncStallTimeout {
        lock.lock()
        let stalled = outboundPropagationLink
        outboundPropagationLink = nil
        lock.unlock()
        try? stalled?.teardown()
        acknowledgeSyncCompletion(failureState: .failed)
      }
    case .idle, .done, .failed:
      break
    }
  }

  /// Map newly stored messages onto the peers that have not seen them.
  ///
  /// Mirrors Python's `flush_queues()` (`LXMRouter.py:923-933`): drain the distribution queue,
  /// then let each peer fold its own queued items into its handled/unhandled sets.
  public func flushQueues() {
    lock.lock()
    let hasPeers = !unsafePeers.isEmpty
    lock.unlock()
    guard hasPeers else { return }

    flushPeerDistributionQueue()

    lock.lock()
    let peerList = Array(unsafePeers.values)
    lock.unlock()
    for peer in peerList { peer.processQueues() }
  }

  /// Drop throttle records that have expired.
  ///
  /// Mirrors Python's `LXMRouter.clean_throttled_peers()` (`LXMRouter.py:1136-1142`).
  public func cleanThrottledPeers(now: TimeInterval = Date().timeIntervalSince1970) {
    lock.lock()
    defer { lock.unlock() }
    for (destinationHash, deadline) in unsafeThrottledPeers where now > deadline {
      unsafeThrottledPeers.removeValue(forKey: destinationHash)
    }
  }

  /// Drop low-acceptance-rate peers to recover headroom under `maxPeers`.
  ///
  /// Mirrors Python's `LXMRouter.rotate_peers()` (`LXMRouter.py:2060-2130`), kept as one routine
  /// in the reference's order because its steps depend on each other: the postponement depends on
  /// the untested count, the pool basis on the fully synced set, and the drop pool on
  /// `prioritiseRotatingUnreachablePeers`.
  public func rotatePeers() {
    lock.lock()
    let all = Array(unsafePeers.values)
    let staticHashes = unsafeStaticPeers
    let bound = unsafeMaxPeers
    lock.unlock()

    // Headroom, and whether the table is far enough over it to be worth rotating. The second
    // condition keeps a tiny table from rotating itself down to nothing (`:2064`).
    let headroom = max(
      1,
      Int(
        (Double(bound) * Double(LXMRouter.rotationHeadroomPct) / 100.0)
          .rounded(.down)))
    let requiredDrops = all.count - (bound - headroom)
    guard requiredDrops > 0, all.count - requiredDrops > 1 else { return }

    // A peer that has never been synced with has no record to be judged on. While enough of
    // them are outstanding, the whole pass is postponed rather than judging them (`:2067-2075`);
    // otherwise rotation drops whichever peer was added most recently.
    let untested = all.filter { $0.lastSyncAttempt == 0 }
    guard untested.count < headroom else { return }

    // Prefer peers that have taken everything offered as the basis, when any have: a peer with
    // messages still outstanding has an acceptance rate that has not finished being measured
    // (`:2075-2084`).
    let fullySynced = all.filter { $0.unhandledMessageCount == 0 }
    let basis = fullySynced.isEmpty ? all : fullySynced

    var waiting: [LXMPeer] = []
    var unresponsive: [LXMPeer] = []
    for peer in basis where !staticHashes.contains(peer.destinationHash) && peer.state == .idle {
      if peer.alive {
        // Offered nothing, so there is no acceptance rate to judge, not a
        // candidate, rather than a candidate scoring zero (`:2095-2098`).
        if peer.offered != 0 { waiting.append(peer) }
      } else {
        unresponsive.append(peer)
      }
    }

    var dropPool: [LXMPeer] = []
    if !unresponsive.isEmpty {
      dropPool = unresponsive
      if !prioritiseRotatingUnreachablePeers { dropPool.append(contentsOf: waiting) }
    } else {
      dropPool = waiting
    }
    guard !dropPool.isEmpty else { return }

    let dropCount = min(requiredDrops, dropPool.count)
    let lowestAcceptance =
      dropPool
      .sorted { $0.acceptanceRate < $1.acceptanceRate }
      .prefix(dropCount)

    for peer in lowestAcceptance where peer.acceptanceRate < LXMRouter.rotationAcceptanceRateMax {
      unpeer(destinationHash: peer.destinationHash)
    }
  }

  /// Break peering with a node.
  ///
  /// Mirrors Python's `LXMRouter.unpeer()` (`LXMRouter.py:2049-2057`): the removal path used
  /// by rotation (`:2122`), by the peering-cost ceiling (`:2008`) and by the remote control
  /// verb `peer_unpeer_request` (`:864`).
  ///
  /// `timestamp` defaults to now, which is what makes a locally decided unpeer (rotation, the
  /// ceiling) always take effect. An unpeer carrying a timebase *older* than the peer's is
  /// ignored: announces reorder in a mesh, and without the guard a delayed unpeer removes a peer
  /// that has since re-peered.
  public func unpeer(destinationHash: Data, timestamp: TimeInterval? = nil) {
    let stamp = timestamp ?? Date().timeIntervalSince1970

    lock.lock()
    let existingPeer = unsafePeers[destinationHash]
    lock.unlock()
    // Read outside `lock`: `peeringTimebase` is a `peerLock`-taking accessor.
    let peeringTimebase = existingPeer?.peeringTimebase

    guard let peeringTimebase else { return }
    guard stamp >= peeringTimebase else { return }
    removePeer(destinationHash: destinationHash)
  }

  /// Remove a peer from the peering table.
  public func removePeer(destinationHash: Data) {
    lock.lock()
    defer { lock.unlock() }
    guard let peer = unsafePeers.removeValue(forKey: destinationHash) else { return }
    // Clean up that peer's references from all propagation entries (in-place value
    // mutation, no callout: safe to hold the lock). Snapshot the keys first to
    // avoid mutating-during-iteration of the dictionary.
    for tid in Array(unsafePropagationEntries.keys) {
      unsafePropagationEntries[tid]?.handledPeers.removeAll { $0 == peer.destinationHash }
      unsafePropagationEntries[tid]?.unhandledPeers.removeAll { $0 == peer.destinationHash }
    }
  }

  // MARK: - Distribution queue

  /// Notify all peers that a new message has arrived and queue it for distribution.
  ///
  /// Python: `LXMRouter.peer_distribution_queue.append(transient_id)` + per-peer queue.
  public func enqueueForPeerDistribution(transientID: Data, fromPeer: LXMPeer? = nil) {
    lock.lock()
    defer { lock.unlock() }
    guard !unsafePeerDistributionQueue.contains(where: { $0.transientID == transientID }) else {
      return
    }
    unsafePeerDistributionQueue.append((transientID, fromPeer))
  }

  /// Flush the peer distribution queue: mark new messages as unhandled for all
  /// peers.
  ///
  /// Python: `LXMRouter.flush_peer_distribution_queue()`.
  public func flushPeerDistributionQueue() {
    guard isPropagationNode else { return }
    // Drain the whole queue + snapshot the peer set under the lock; do the per-peer
    // queueing/processing (which self-locks via the propagationEntries accessors)
    // OUTSIDE the lock. Order preserved (batch is in queue order).
    lock.lock()
    guard !unsafePeerDistributionQueue.isEmpty else {
      lock.unlock()
      return
    }
    let batch = unsafePeerDistributionQueue
    unsafePeerDistributionQueue.removeAll()
    let peerList = Array(unsafePeers.values)
    lock.unlock()

    for (tid, origin) in batch {
      for peer in peerList where peer !== origin { peer.queueUnhandledMessage(tid) }
    }
    for peer in peerList { peer.processQueues() }
  }

  /// Attempt to sync with all peers.
  ///
  /// Python: `LXMRouter.sync_peers()`.
  public func syncPeers() {
    var generator = SystemRandomNumberGenerator()
    syncPeers(using: &generator)
  }

  /// `syncPeers()` with the selection source supplied, so a test can assert which peers the pool
  /// can reach without pinning production to a fixed choice.
  public func syncPeers<G: RandomNumberGenerator>(using generator: inout G) {
    guard isPropagationNode else { return }
    lock.lock()
    let all = Array(unsafePeers.values)
    let staticHashes = unsafeStaticPeers
    lock.unlock()

    let now = Date().timeIntervalSince1970
    var culled: [Data] = []
    var waiting: [LXMPeer] = []
    var unresponsive: [LXMPeer] = []

    for peer in all {
      // A peer not heard from for MAX_UNREACHABLE has gone away; without this it is
      // attempted on every pass for the life of the process. A static peer is the operator's
      // declared upstream and is exempt. A node behind a constrained link may legitimately
      // be silent this long (`LXMRouter.py:2138-2140`).
      if now > peer.lastHeard + LXMPeer.maxUnreachable {
        if !staticHashes.contains(peer.destinationHash) {
          culled.append(peer.destinationHash)
        }
        continue
      }

      guard peer.state == .idle, peer.unhandledMessageCount > 0 else { continue }
      if peer.alive {
        waiting.append(peer)
      } else if now > peer.nextSyncAttempt {
        // Otherwise it is in sync backoff, and dialling it every pass is what backoff
        // exists to prevent (`:2145`).
        unresponsive.append(peer)
      }
    }

    // The pool: the fastest peers by measured throughput, widened with up to as many again
    // whose speed is not yet known (`:2148-2166`). The mix is deliberate. It lets a node
    // converge on its good peers without starving peers it has never tried.
    var pool: [LXMPeer] = []
    if !waiting.isEmpty {
      let fastest =
        waiting
        .sorted { $0.syncTransferRate > $1.syncTransferRate }
        .prefix(min(LXMRouter.fastestNRandomPool, waiting.count))
      pool.append(contentsOf: fastest)

      // A peer whose rate is still 0 can land in `fastest` as well (when every waiting peer
      // is unmeasured, they all do) and so appears in the pool twice, weighting the draw
      // toward it. The reference does exactly this (`:2151-2166` extends the same list), and
      // it is left alone: de-duplicating would change the selection distribution away from
      // the reference's for no stated reason.
      let unknownSpeed = waiting.filter { $0.syncTransferRate == 0 }
      pool.append(contentsOf: unknownSpeed.prefix(min(unknownSpeed.count, fastest.count)))
    } else {
      // Unresponsive peers are the pool only when nobody reachable is waiting (`:2168-2170`).
      pool = unresponsive
    }

    // One peer per pass, not all of them (`:2172-2176`).
    if let selected = pool.randomElement(using: &generator) { selected.sync() }

    for destinationHash in culled { removePeer(destinationHash: destinationHash) }
  }

  // MARK: - Offer / get request handlers

  /// Handle an incoming sync offer request from a remote propagation peer.
  ///
  /// Validates the peering key and returns a list of wanted transient IDs.
  ///
  /// Mirrors Python's `LXMRouter.offer_request()`.
  ///
  /// - Parameters:
  ///   - data: Decoded msgpack: [peeringKey: Data, transientIDs: [Data]]
  ///   - link: the link the request arrived on. Two different hashes are derived from it and
  ///     they are not interchangeable: the peering key is computed over the remote's *identity*
  ///     hash (`LXMRouter.py:2298`), while the throttle is keyed by its *propagation destination*
  ///     hash (`:2269-2270`). A pre-narrowed identity hash would leave the second one
  ///     underivable, so the method takes the link.
  /// - Returns: Response value:
  ///   - `LXMPeerError.noIdentity` if not identified
  ///   - `LXMPeerError.throttled` if the remote is inside a throttle window
  ///   - `false` (MsgPack.Value.bool) if all offered messages are already held
  ///   - `true`  if all offered messages are wanted
  ///   - `[Data]` list of wanted transient IDs
  public func handleOfferRequest(data: MsgPack.Value, on link: Link) -> MsgPack.Value {
    handleOfferRequest(
      data: data,
      remoteIdentityHash: link.remoteIdentity?.hash,
      propagationHash: remotePropagationHash(of: link),
      linkID: ObjectIdentifier(link))
  }

  /// The offer handler with its two hashes supplied separately.
  ///
  /// Internal, and the only production caller is the entry point above, because a
  /// `propagationHash` of `nil` **cannot be throttled**, so nothing reachable from a link may
  /// use this directly. It exists for tests of the wanted-IDs logic, which have no link and no
  /// interest in one; giving the concurrency test a real link would put link machinery inside a
  /// race test.
  func handleOfferRequest(
    data: MsgPack.Value,
    remoteIdentityHash: Data?,
    propagationHash: Data?,
    linkID: ObjectIdentifier
  ) -> MsgPack.Value {
    guard isPropagationNode else { return .int(Int64(LXMPeerError.noAccess.rawValue)) }
    guard let remoteHash = remoteIdentityHash else {
      return .int(Int64(LXMPeerError.noIdentity.rawValue))
    }

    // Postpone while another batch is validated or enough syncs are arriving
    // (`LXMRouter.py:2610-2618`). A static peer skips both unless held to them.
    if let propagationHash {
      lock.lock()
      let bypass = !propagationStaticPeerSequential && unsafeStaticPeers.contains(propagationHash)
      let validating = !unsafeValidatingPNStampsFrom.isEmpty
      let transferring = unsafeAcceptedOfferLinks.values.filter { $0 > .accepted }.count
      lock.unlock()
      if !bypass && propagationSequentialValidation && validating {
        return .int(Int64(LXMPeerError.throttled.rawValue))
      }
      if !bypass, let limit = propagationMaxInboundSyncs, limit > 0, transferring >= limit {
        return .int(Int64(LXMPeerError.throttled.rawValue))
      }
    }

    // Refuse while the remote is throttled, and drop the record once it has elapsed. The
    // scheduled sweep (`cleanThrottledPeers`) is not a substitute: this branch only fires for a
    // remote that comes back (`LXMRouter.py:2285-2290`).
    if let propagationHash {
      let now = Date().timeIntervalSince1970
      lock.lock()
      let deadline = unsafeThrottledPeers[propagationHash]
      if let deadline, deadline <= now { unsafeThrottledPeers.removeValue(forKey: propagationHash) }
      lock.unlock()
      if let deadline, deadline > now {
        return .int(Int64(LXMPeerError.throttled.rawValue))
      }
    }

    if fromStaticOnly {  // LXMF 1.3.2 `LXMRouter.py:2629-2632`
      guard let propagationHash, staticPeers.contains(propagationHash) else {
        return .int(Int64(LXMPeerError.noAccess.rawValue))
      }
    }

    guard case .array(let dataArr) = data, dataArr.count >= 2 else {
      return .int(Int64(LXMPeerError.invalidData.rawValue))
    }
    guard case .bytes(let keyBytes) = dataArr[0],
      case .array(let idsArr) = dataArr[1]
    else {
      return .int(Int64(LXMPeerError.invalidData.rawValue))
    }

    let peeringKeyData = Data(keyBytes)
    let offeredIDs: [Data] = idsArr.compactMap {
      guard case .bytes(let b) = $0 else { return nil }
      return Data(b)
    }

    // Validate peering key if a peering cost is set.
    if peeringCost > 0 {
      // Without an identity there is no receiver half. Substituting empty data would validate the
      // sender's key against 16 bytes of material instead of 32, and accept a different proof of
      // work than the one the peer was asked for.
      guard let myHash = identity?.hash else {
        return .int(Int64(LXMPeerError.noAccess.rawValue))
      }
      let peeringID = LXStamper.peeringID(
        receiverIdentityHash: myHash,
        senderIdentityHash: remoteHash)
      guard
        LXStamper.validatePeeringKey(
          peeringID: peeringID, peeringKey: peeringKeyData, targetCost: peeringCost
        )
      else {
        return .int(Int64(LXMPeerError.invalidKey.rawValue))
      }
    }

    // Record the validated link + build the wanted-IDs list under the lock
    // (messages the peer offered that are not held yet).
    lock.lock()
    unsafeValidatedPeerLinks[linkID] = true
    let wantedIDs = offeredIDs.filter { unsafePropagationEntries[$0] == nil }
    lock.unlock()

    if wantedIDs.isEmpty { return .bool(false) }
    if wantedIDs.count == offeredIDs.count { return .bool(true) }
    // Only a partly wanted offer is recorded, as in the reference (`LXMRouter.py:2663`).
    lock.lock()
    unsafeAcceptedOfferLinks[linkID] = .accepted
    lock.unlock()
    return .array(wantedIDs.map { .bytes($0) })
  }

  /// Handle an incoming message download request from a client.
  ///
  /// Returns the list of available transient IDs for the requesting destination,
  /// or the requested message bytes.
  ///
  /// Mirrors Python's `LXMRouter.message_get_request()`.
  ///
  /// - Parameters:
  ///   - data: msgpack: [want: [Data]?, have: [Data]?, limit_kb: Double?]
  ///   - remoteDeliveryHash: 16-byte delivery destination hash of the client.
  ///   - remoteIdentityHash: the client's identity hash, checked against the allow list when
  ///     authentication is required (`LXMRouter.py:1696-1704`).
  /// - Returns: Response msgpack value.
  public func handleMessageGetRequest(
    data: MsgPack.Value,
    remoteDeliveryHash: Data?,
    remoteIdentityHash: Data? = nil
  ) -> MsgPack.Value {
    guard let destHash = remoteDeliveryHash else {
      return .int(Int64(LXMPeerError.noIdentity.rawValue))
    }
    lock.lock()
    let denied = authRequired && !(remoteIdentityHash.map { allowedList.contains($0) } ?? false)
    lock.unlock()
    if denied { return .int(Int64(LXMPeerError.noAccess.rawValue)) }
    guard isPropagationNode else { return .int(Int64(LXMPeerError.noAccess.rawValue)) }

    guard case .array(let dataArr) = data, dataArr.count >= 2 else {
      return .int(Int64(LXMPeerError.invalidData.rawValue))
    }

    let wantList: [Data]? = {
      if case .array(let arr) = dataArr[0] {
        return arr.compactMap {
          guard case .bytes(let b) = $0 else { return nil }
          return Data(b)
        }
      }
      return nil
    }()
    let haveList: [Data]? = {
      if case .array(let arr) = dataArr[1] {
        return arr.compactMap {
          guard case .bytes(let b) = $0 else { return nil }
          return Data(b)
        }
      }
      return nil
    }()
    // `float(data[2])` (`LXMRouter.py:1749`): Python and Swift clients send an integer.
    let clientLimitKB: Double? = dataArr.count >= 3 ? dataArr[2].asDouble : nil

    // No want/have = client requesting the list of available messages.
    if wantList == nil && haveList == nil {
      lock.lock()
      let available = unsafePropagationEntries.compactMap { (tid, entry) -> (Data, Int)? in
        entry.destinationHash == destHash ? (tid, entry.msgSize) : nil
      }
      lock.unlock()
      let sorted = available.sorted { $0.1 < $1.1 }
      return .array(sorted.map { .bytes($0.0) })
    }

    // Process "have" list: client already has these, delete from store. Snapshot
    // the tids to purge under the lock; removeFromMessageStore self-locks
    // + unlinks the file OUTSIDE the lock.
    if let have = haveList {
      lock.lock()
      let toPurge = have.filter { unsafePropagationEntries[$0]?.destinationHash == destHash }
      lock.unlock()
      for tid in toPurge { removeFromMessageStore(transientID: tid) }
    }

    // Process "want" list: snapshot the file paths under the lock, read files
    // OUTSIDE.
    var responseMessages: [MsgPack.Value] = []
    let perMsgOverhead = 16
    var cumulative = 24

    if let want = wantList {
      lock.lock()
      let wantedPaths: [String] = want.compactMap { tid in
        guard let entry = unsafePropagationEntries[tid], entry.destinationHash == destHash else {
          return nil
        }
        return entry.filePath
      }
      lock.unlock()
      for filePath in wantedPaths {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: filePath)) else { continue }

        let msgSize = data.count
        let nextSize = cumulative + msgSize + perMsgOverhead
        if let limit = clientLimitKB, Double(nextSize) > limit * 1000 { continue }

        // Return lxmfData without trailing stamp.
        let lxmfBytes =
          data.count > LXStamper.stampSize
          ? data.prefix(data.count - LXStamper.stampSize)
          : data
        responseMessages.append(.bytes(Data(lxmfBytes)))
        cumulative += msgSize + perMsgOverhead
      }
    }

    // Fix the counter asymmetry (Received is taken under lock; Served must be too).
    lock.lock()
    unsafeClientPropagationMessagesServed += responseMessages.count
    lock.unlock()
    return .array(responseMessages)
  }

  // MARK: - Inbound message ingestion

  /// Ingest a new LXMF message arriving at the propagation destination (from a client or peer).
  ///
  /// Validates the stamp, stores the message, and queues it for peer distribution.
  ///
  /// Mirrors Python's `LXMRouter.lxmf_propagation()`.
  ///
  /// - Parameters:
  ///   - lxmfData: Raw LXMF bytes (without appended stamp).
  ///   - stampValue: Pre-validated stamp value.
  ///   - stamp: The 32-byte proof-of-work stamp.
  ///   - fromPeer: the peer this arrived from on a sync, or nil for a client upload. It is excluded
  ///     from the fan-out and the message is recorded as handled for it. Python does both
  ///     (`LXMRouter.py:2444-2445`, `:2484`), because a peer that just sent this router a message
  ///     demonstrably has it.
  /// - Returns: The stored entry, or `nil` when the message was a duplicate or was for one of
  ///   this router's own delivery destinations, which is delivered here instead.
  @discardableResult
  public func ingestPropagatedLXM(
    lxmfData: Data, stampValue: Double, stamp: Data,
    fromPeer: LXMPeer? = nil
  ) -> PropagationEntry? {
    let transientID = Hashes.fullHash(lxmfData)

    // A message for this router's own address is decrypted and delivered, not stored
    // (`LXMRouter.py:2858-2868`). The stamp value check below is the store's alone (`:2869`).
    let destHash = Data(lxmfData.prefix(LXMessage.destinationLength))
    lock.lock()
    let localDestination = deliveryDestinations[destHash]
    let seen =
      unsafePropagationEntries[transientID] != nil
      || locallyProcessedTransientIDs[transientID] != nil
    if localDestination != nil && !seen {
      locallyProcessedTransientIDs[transientID] = Date().timeIntervalSince1970
    }
    lock.unlock()
    if let localDestination {
      guard !seen,
        let plaintext = try? localDestination.decrypt(
          Data(lxmfData.dropFirst(LXMessage.destinationLength)))
      else { return nil }
      deliverInbound(
        destHash + plaintext, method: .propagated, ratchetID: localDestination.latestRatchetID)
      lock.lock()
      locallyDeliveredTransientIDs[transientID] = Date().timeIntervalSince1970
      lock.unlock()
      return nil
    }

    // LXMF 1.3.0 `LXMRouter.py:2869`: a node stores no message without a stamp value.
    guard Stamps.quantizeCost(stampValue) > 0 else { return nil }
    lock.lock()
    let isDup = unsafePropagationEntries[transientID] != nil
    lock.unlock()
    guard !isDup else {  // duplicate (addToMessageStore re-checks under lock)
      fromPeer?.queueHandledMessage(transientID)  // `LXMRouter.py:2785-2786`
      return nil
    }

    let entry = addToMessageStore(
      lxmfData: lxmfData, transientID: transientID,
      stampValue: stampValue, stamp: stamp)
    if entry != nil {
      fromPeer?.queueHandledMessage(transientID)
      enqueueForPeerDistribution(transientID: transientID, fromPeer: fromPeer)
    }
    return entry
  }

  // MARK: - Persistence

  /// Persist the current set of peers to disk.
  public func savePeers() {
    guard let sp = storagePath else { return }
    // Snapshot the peer set under the lock; serialize (peer.toBytes self-locks via
    // the propagationEntries accessors) + write OUTSIDE the lock.
    lock.lock()
    let peerObjects = Array(self.unsafePeers.values)
    lock.unlock()
    let peerList = MsgPack.Value.array(peerObjects.map { .bytes($0.toBytes()) })
    let data = MsgPack.encode(peerList)
    // Atomic write (temp file + rename) so a crash mid-write can't leave a
    // truncated/corrupt peers file. Python (LXMF 1.0.2): write temp + os.replace.
    try? data.write(to: URL(fileURLWithPath: sp + "/peers"), options: .atomic)
  }

  /// Persist node statistics to disk.
  public func saveNodeStats() {
    guard let sp = storagePath else { return }
    lock.lock()
    let rcv = unsafeClientPropagationMessagesReceived
    let srv = unsafeClientPropagationMessagesServed
    let unpIn = unsafeUnpeeredPropagationIncoming
    let unpRx = unsafeUnpeeredPropagationRxBytes
    lock.unlock()
    let pairs: [(MsgPack.Value, MsgPack.Value)] = [
      (.string("client_propagation_messages_received"), .int(Int64(rcv))),
      (.string("client_propagation_messages_served"), .int(Int64(srv))),
      (.string("unpeered_propagation_incoming"), .int(Int64(unpIn))),
      (.string("unpeered_propagation_rx_bytes"), .int(Int64(unpRx))),
    ]
    let data = MsgPack.encode(.map(pairs))
    // Atomic write so a crash can't corrupt node_stats. Python (LXMF 1.0.2).
    try? data.write(to: URL(fileURLWithPath: sp + "/node_stats"), options: .atomic)
  }

  // MARK: - Client state persistence
  //
  // Mirrors Python LXMRouter, which persists these across restarts under
  // storagepath. The Swift structures differ (for example, a Set rather than a
  // timestamped dict), so the on-disk encoding is Swift-native msgpack rather
  // than byte-compatible with Python's files. The goal is restart durability,
  // and these files are always local to a single node. All writes are atomic.

  /// Load all persisted client state.
  ///
  /// Called automatically when `storagePath`
  /// is set. Safe to call repeatedly; missing/corrupt files are ignored.
  public func loadPersistedClientState() {
    loadLocallyDeliveredTransientIDs()
    loadLocallyProcessedTransientIDs()
    loadOutboundStampCosts()
    loadAvailableTickets()
  }

  /// Persist the set of transient ids already delivered locally, so a
  /// restart doesn't re-deliver duplicates.
  ///
  /// Python: `local_deliveries`.
  public func saveLocallyDeliveredTransientIDs() {
    guard let sp = storagePath else { return }
    lock.lock()
    let snapshot = locallyDeliveredTransientIDs
    lock.unlock()
    // Python persists this as a msgpack dict {transient_id: timestamp}, which
    // carries the timestamp the expiry job needs.
    let value = MsgPack.Value.map(
      snapshot.map { (MsgPack.Value.bytes($0.key), MsgPack.Value.double($0.value)) })
    try? MsgPack.encode(value).write(
      to: URL(fileURLWithPath: sp + "/local_deliveries"), options: .atomic)
  }

  private func loadLocallyDeliveredTransientIDs() {
    guard let sp = storagePath,
      let data = try? Data(contentsOf: URL(fileURLWithPath: sp + "/local_deliveries")),
      let decoded = try? MsgPack.decode(data)
    else { return }
    var loaded: [Data: TimeInterval] = [:]
    switch decoded {
    case .map(let pairs):
      for (k, v) in pairs {
        guard case .bytes(let id) = k else { continue }
        loaded[id] = v.asDouble ?? Date().timeIntervalSince1970
      }
    case .array(let items):
      // A bare array has no timestamps. Stamp its entries as of now: discarding the file would
      // deliver every message the node has seen a second time.
      let now = Date().timeIntervalSince1970
      for item in items { if case .bytes(let b) = item { loaded[b] = now } }
    default:
      return
    }
    lock.lock()
    locallyDeliveredTransientIDs = loaded
    lock.unlock()
    // Python reaps immediately after loading, so a long-idle node does not
    // carry an expired cache until the first interval elapses.
    cleanTransientIDCaches()
  }

  /// Persist the propagation-node tombstone cache.
  ///
  /// Python: `save_locally_processed_transient_ids`.
  public func saveLocallyProcessedTransientIDs() {
    guard let sp = storagePath else { return }
    lock.lock()
    let snapshot = locallyProcessedTransientIDs
    lock.unlock()
    let value = MsgPack.Value.map(
      snapshot.map { (MsgPack.Value.bytes($0.key), MsgPack.Value.double($0.value)) })
    try? MsgPack.encode(value).write(
      to: URL(fileURLWithPath: sp + "/locally_processed"), options: .atomic)
  }

  private func loadLocallyProcessedTransientIDs() {
    guard let sp = storagePath,
      let data = try? Data(contentsOf: URL(fileURLWithPath: sp + "/locally_processed")),
      case .map(let pairs) = (try? MsgPack.decode(data)) ?? .nil
    else { return }
    var loaded: [Data: TimeInterval] = [:]
    for (k, v) in pairs {
      guard case .bytes(let id) = k else { continue }
      loaded[id] = v.asDouble ?? Date().timeIntervalSince1970
    }
    lock.lock()
    locallyProcessedTransientIDs = loaded
    lock.unlock()
  }

  /// Expire transient IDs older than `transientIDCacheExpiry` from both
  /// caches.
  ///
  /// Mirrors Python's `LXMRouter.clean_transient_id_caches()`.
  func cleanTransientIDCaches() {
    let now = Date().timeIntervalSince1970
    let cutoff = now - LXMRouter.transientIDCacheExpiry
    lock.lock()
    locallyDeliveredTransientIDs = locallyDeliveredTransientIDs.filter { $0.value > cutoff }
    locallyProcessedTransientIDs = locallyProcessedTransientIDs.filter { $0.value > cutoff }
    lock.unlock()
  }

  /// Persist learned outbound stamp costs, so they survive a restart.
  ///
  /// Python: `outbound_stamp_costs`.
  public func saveOutboundStampCosts() {
    guard let sp = storagePath else { return }
    lock.lock()
    let snapshot = outboundStampCosts
    stampCostsDirty = false
    lock.unlock()
    let pairs = snapshot.map {
      (
        MsgPack.Value.bytes($0.key),
        MsgPack.Value.array([
          .double($0.value.time), $0.value.cost.map(MsgPack.Value.double) ?? .nil,
        ])
      )
    }
    try? MsgPack.encode(.map(pairs)).write(
      to: URL(fileURLWithPath: sp + "/outbound_stamp_costs"), options: .atomic)
  }

  private func loadOutboundStampCosts() {
    guard let sp = storagePath,
      let data = try? Data(contentsOf: URL(fileURLWithPath: sp + "/outbound_stamp_costs")),
      case .map(let pairs) = (try? MsgPack.decode(data)) ?? .nil
    else { return }
    let now = Date().timeIntervalSince1970
    var loaded: [Data: (time: TimeInterval, cost: Double?)] = [:]
    for (k, v) in pairs {
      guard case .bytes(let key) = k else { continue }
      if case .array(let entry) = v, entry.count == 2, let time = entry[0].asDouble {
        loaded[key] = (time, entry[1].asDouble)
      } else if let cost = v.asDouble {
        loaded[key] = (now, cost)  // a bare cost has no timestamp
      }
    }
    lock.lock()
    // Announces heard before `storagePath` was set are newer than the file.
    outboundStampCosts.merge(loaded) { $0.time >= $1.time ? $0 : $1 }
    lock.unlock()
    cleanOutboundStampCosts()  // LXMRouter.py:345-346
  }

  /// Persist available inbound/outbound tickets and last-delivery timestamps.
  ///
  /// Python: `available_tickets` (`{outbound, inbound, last_deliveries}`).
  public func saveAvailableTickets() {
    guard let sp = storagePath else { return }
    lock.lock()
    let ob = outboundTickets
    let ib = inboundTickets
    let ld = lastDeliveries
    lock.unlock()
    // outbound: { dest: [expiry, ticket] }
    let obValue = MsgPack.Value.map(
      ob.map { (dest, entry) in
        (
          MsgPack.Value.bytes(dest),
          MsgPack.Value.array([.double(entry.expiry), .bytes(entry.ticket)])
        )
      })
    // inbound: { dest: { ticket: [expiry] } } (`LXMRouter.py:1258`)
    let ibValue = MsgPack.Value.map(
      ib.map { (dest, tickets) in
        (
          MsgPack.Value.bytes(dest),
          MsgPack.Value.map(
            tickets.map { (t, e) in (MsgPack.Value.bytes(t), .array([.double(e)])) })
        )
      })
    // last_deliveries: { dest: timestamp }
    let ldValue = MsgPack.Value.map(
      ld.map { (dest, ts) in
        (MsgPack.Value.bytes(dest), MsgPack.Value.double(ts))
      })
    let root = MsgPack.Value.map([
      (.string("outbound"), obValue),
      (.string("inbound"), ibValue),
      (.string("last_deliveries"), ldValue),
    ])
    try? MsgPack.encode(root).write(
      to: URL(fileURLWithPath: sp + "/available_tickets"), options: .atomic)
  }

  private func loadAvailableTickets() {
    guard let sp = storagePath,
      let data = try? Data(contentsOf: URL(fileURLWithPath: sp + "/available_tickets")),
      case .map(let sections) = (try? MsgPack.decode(data)) ?? .nil
    else { return }
    var ob: [Data: (expiry: TimeInterval, ticket: Data)] = [:]
    var ib: [Data: [Data: TimeInterval]] = [:]
    var ld: [Data: TimeInterval] = [:]
    func asDouble(_ v: MsgPack.Value) -> Double? {
      switch v {
      case .double(let d): return d
      case .int(let n): return Double(n)
      case .uint(let n): return Double(n)
      default: return nil
      }
    }
    for (section, value) in sections {
      guard case .string(let name) = section, case .map(let entries) = value else { continue }
      switch name {
      case "outbound":
        for (k, v) in entries {
          guard case .bytes(let dest) = k, case .array(let arr) = v, arr.count == 2,
            let expiry = asDouble(arr[0]), case .bytes(let ticket) = arr[1]
          else { continue }
          ob[dest] = (expiry: expiry, ticket: ticket)
        }
      case "inbound":
        for (k, v) in entries {
          guard case .bytes(let dest) = k, case .map(let tickets) = v else { continue }
          var m: [Data: TimeInterval] = [:]
          for (tk, te) in tickets {
            // Releases up to 2.0.0 saved the bare expiry.
            let expiry: MsgPack.Value =
              if case .array(let entry) = te { entry.first ?? .nil } else { te }
            if case .bytes(let ticket) = tk, let e = asDouble(expiry) { m[ticket] = e }
          }
          ib[dest] = m
        }
      case "last_deliveries":
        for (k, v) in entries {
          if case .bytes(let dest) = k, let ts = asDouble(v) { ld[dest] = ts }
        }
      default: break
      }
    }
    lock.lock()
    // State learned before `storagePath` was set is kept where it is newer than the file.
    outboundTickets.merge(ob) { $0.expiry >= $1.expiry ? $0 : $1 }
    inboundTickets.merge(ib) { current, file in current.merging(file) { max($0, $1) } }
    lastDeliveries.merge(ld) { max($0, $1) }
    lock.unlock()
    cleanAvailableTickets()  // LXMF 1.3.2 `LXMRouter.py:370`
  }

  // MARK: - Stamp value query helpers for peers

  /// Stamp value of a stored message.
  public func getStampValue(transientID: Data) -> Double {
    lock.lock()
    defer { lock.unlock() }
    return unsafePropagationEntries[transientID]?.stampValue ?? 0
  }

  /// Ordering weight of a stored message: offers go out ascending.
  ///
  /// Port of `LXMRouter.get_weight` (`LXMRouter.py:1056-1067`):
  /// `priorityWeight * ageWeight * size`, where `ageWeight` is the message's age in four-day
  /// units floored at 1, and a prioritised destination scores 0.1 so its messages sort first.
  ///
  /// The per-sync limit spends a fixed budget in this order, so size and priority matter: ordered
  /// by age alone, a large old message crowds out several small ones and a prioritized destination
  /// gets no priority.
  public func getWeight(transientID: Data) -> Double {
    lock.lock()
    defer { lock.unlock() }
    guard let entry = unsafePropagationEntries[transientID] else { return 0 }

    let ageWeight = max(1.0, (Date().timeIntervalSince1970 - entry.received) / 60 / 60 / 24 / 4)
    let priorityWeight = prioritisedList.contains(entry.destinationHash) ? 0.1 : 1.0
    return priorityWeight * ageWeight * Double(entry.msgSize)
  }

  /// File size of a stored message.
  public func getSize(transientID: Data) -> Int {
    lock.lock()
    defer { lock.unlock() }
    return unsafePropagationEntries[transientID]?.msgSize ?? 0
  }

  /// Reset delivery timers for all pending propagated messages and trigger
  /// outbound processing.
  ///
  /// Called when the configured propagation node announces.
  /// Mirrors Python `Handlers.PropagationNodeAnnounceHandler` (LXMF 0.9.9).
  internal func triggerPropagatedOutbound() {
    lock.lock()
    // `Handlers.py:46-53`: only a propagated message waiting on a path is brought forward.
    let propagated = unsafePendingOutbound.filter { $0.method == .propagated && $0.awaitingPath }
    lock.unlock()
    let now = Date().timeIntervalSince1970
    for msg in propagated { msg.nextDeliveryAttempt = now }
    if !propagated.isEmpty {
      DispatchQueue.global(qos: .utility).async { [weak self] in self?.triggerOutbound() }
    }
  }
}
