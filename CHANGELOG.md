# Changelog

All notable changes to LXMFSwift are documented here. This project follows
[Semantic Versioning](https://semver.org).

## [2.1.0] - propagation nodes answer paths and close idle links

Requires ReticulumSwift 2.1.0. With 2.0.3, a propagation node closes a client's link within seconds
of it opening.

### Added

- `cancelOutbound(messageID:state:)` takes the state the message ends in (`LXMRouter.py:1943`).

### Changed

- A propagation node first announces itself 20 seconds after `enablePropagation`, so its interfaces
  have time to come up (`LXMRouter.py:403-411`).

### Fixed

- A path response from a delivery destination with a display name, or from a propagation node,
  carries its app data (`LXMRouter.py:430-433`, `:636`). Without it, a sender that found a Swift
  propagation node by asking for a path didn't learn its stamp cost, and couldn't send through it.
- A propagation node closes a client's link after three idle minutes (`LXMRouter.py:1077-1083`). It
  never looked at them.
- A propagation node closes the link on an upload with an invalid stamp even when the sender hasn't
  identified itself (`LXMRouter.py:2788-2795`).
- A message that a propagation node refuses is rejected, and isn't uploaded again
  (`LXMRouter.py:3039-3049`).
- Cancelling a message stops its transfer and calls `onFailed` (`LXMRouter.py:1957-1965`). The
  transfer used to run on.
- A field holding a string, a dictionary, a `Float` or a fixed-width integer keeps its type on the
  wire. Strings went out as bytes, and the others as nil.
- The stamp counts toward the size that decides how a message is sent (`LXMessage.py:396-403`).
- A message without fields packs an empty map instead of nil (`LXMessage.py:377`).
- A client with nothing to fetch and nothing to report sends its propagation node two empty lists
  (`LXMRouter.py:1812-1814`). It sent two nils, which ask for the message list again.
- `setOutboundPropagationNode` closes an open link to a different node (`LXMRouter.py:483-491`).
- A failed request to a propagation node closes the link (`LXMRouter.py:1873-1876`).
- A peer whose identity isn't known has its path requested, so that it can sync
  (`LXMPeer.py:248-256`).
- A message that a peer sends is recorded as handled for that peer when the node already has it
  (`LXMRouter.py:2785-2786`).
- `progress` follows a message that's sent as a resource (`LXMessage.py:637-638`).
- The recipient's announce data is kept after a message goes out through a propagation node, as it
  is after a direct delivery (`LXMRouter.py:3090`).
- `asURI()` and `asQR()` set `progress` to 1 and call `onDelivery` (`LXMessage.py:615-625`).
- `getPropagationStamp(targetCost:)` returns a stamp that a node accepts. It was made for the message
  ID instead of the transient ID (`LXMessage.py:360`).
- Inbound tickets are saved in Python's format (`LXMRouter.py:1258`). The older format still loads.
- `writeToDirectory(_:)` never leaves a saved message's file missing while it replaces it.
- A display name loses the line breaks around it (`LXMF.py:170`).

## [2.0.0] - unused API wired up or removed

Requires ReticulumSwift 2.0.0.

### Added

- A code wiki, built from DocC: `make docs`. The usage guide is now an article in
  `Sources/LXMF/LXMF.docc`.
- A propagation node answers `lxmd --status`, `--sync` and `--break` from another machine, on
  the `lxmf.propagation.control` destination (`LXMRouter.py:769-773`, `:866-965`).
  `allowControl(identityHash:)` and `disallowControl(identityHash:)` choose who may ask, and
  `compileStats()` returns the same statistics locally.
- `LXMRouter.fromStaticOnly`: a propagation node that takes syncs from its static peers only
  (`LXMRouter.py:389`, `:2546-2557`, `:2629-2632`).
- `LXMessage.ratchetID`, `rssi`, `snr` and `quality` (`LXMRouter.py:2177-2233`).

### Fixed

- A received message says how it arrived. `method` was always `.unknown`, and
  `transportEncrypted` always `false`.
- A large message goes uncompressed to a recipient whose announce says it can't decompress
  (`LXMessage.py:534-541`). The announce was read but never used.
- Expired tickets are dropped, on load and by the stamp cost job (`LXMRouter.py:370`, `:1017`).
- A peer keeps its name across a restart: the metadata it announced is saved with it
  (`LXMPeer.py:142`).
- Receiving a message no longer counts as a use of its sender's destination, which kept every
  sender's keys past their expiry (`LXMessage.py:800-806`).

### Changed

- **Source-breaking:** `LXMPeer.metadata` is the announced map as `MsgPack.Value`, keyed by the
  `pnMeta` constants. `name` still decodes the name.

### Removed

- **Source-breaking:** the nine deprecated constants. Use `appName`, `sfCompression` and the
  `pnMeta` constants.
- **Source-breaking:** `LXMDConfig`, a template for a daemon this package doesn't include.
- **Source-breaking:** API nothing used, or that apps have no reason to call:
  `LXMFDeliveryAnnounceHandler` and `LXMFPropagationAnnounceHandler`, which every router
  registers itself; `LXMRouter.removeStaticPeer(_:)` (use `setStaticPeers(_:)`),
  `cleanAvailableTickets()`, `deliverInboundResource(_:noStampEnforcement:)` and both
  `handleInboundPropagationResource` methods;
  `LXMPeer.removeHandledMessage(_:)` and `hasQueuedItems`; `LXMessage.autoCompress`,
  `determineCompressionSupport()` and `determineTransportEncryption()`, which the router now
  does.
- **Source-breaking:** errors nothing threw: `LXMessageError.signatureInvalid` and
  `.unknownSource` (read `LXMessage.unverifiedReason`), and `LXMPeerError.timeout`, which only
  the `lxmd` command returns, to itself.
- **Source-breaking:** the test helper `LXMRouter.injectDirectLink(_:for:)` is no longer public.

## [1.20.3] - shared hash formatting

### Changed

- Hashes in file names and log lines use ReticulumSwift's `Data.hexString`.

## [1.20.2] - no plaintext propagation fallback

Requires ReticulumSwift 1.38.0.

### Fixed

- **Security: a message whose encryption failed could reach a propagation node in plaintext.**
  `pack` builds the propagation form for every method and fell back to the unencrypted payload
  when `encrypt` threw. It now leaves no propagation form, and throws when propagation is the
  desired method, as Python's `pack` raises (`LXMessage.py:445`).
- **Setting `storagePath` discarded stamp costs and tickets learned since `init`.** The router
  hears announces from `init`, and the load replaced its state with the file's. The load now
  keeps whichever entry is newer.

## [1.20.1] - builds with ReticulumSwift 1.37.0

LXMFSwift requires ReticulumSwift 1.37.0. LXMFSwift 1.20.0 doesn't compile against it, because
1.37.0 adds `MsgPack.Value.ext`.

### Fixed

- A field holding a MessagePack ext value, such as the timestamp Python packs for a `datetime`,
  decodes to that `MsgPack.Value` and packs back unchanged. A field set to a `MsgPack.Value`
  packs as that value.

## [1.20.0] - a test hook is no longer public

### Removed

- **Source-breaking:** the test hook `LXMRouter.testInjectPendingOutbound(_:)` is no longer
  public.

## [1.19.0] - Swift 6 language mode, ReticulumSwift 1.35.0

LXMFSwift requires ReticulumSwift 1.35.0, which needs Swift 6.2 to build.

### Changed

- **Building needs Swift 6.2 (Xcode 26).** `swift-tools-version` is 6.2.
- Every target builds in the Swift 6 language mode.
- `LXMRouter.onMessageReceived` and `LXMessage.onDelivery`, `onFailed` and `onStateChange` are
  `@Sendable`: the router calls them from link and resource threads. A Swift 6 caller that
  updates UI state from them hops to the main actor.
- `LXMRouter`, `LXMPeer` and `LXMessage` are `Sendable`. The router settings an app changes
  while it runs, and `LXMessage`'s stored properties, are read and written under a lock.
  `LXMPeer`'s sync link is too. Before, a setting changed while the router ran, or a message
  field the router set from a link thread, was a data race.
- `enablePropagation()` loads the saved node statistics under the router's lock.
- The value types are `Sendable`.

## [1.18.0] - iOS 18 and macOS 15 floor, ReticulumSwift 1.34.1

LXMFSwift requires ReticulumSwift 1.34.1, which moves to the same floor and makes its callback
types `@Sendable`. In the Swift 5 language mode LXMFSwift builds against it with warnings.

### Changed

- **Behavior change: the platform floor is iOS 18 and macOS 15**, up from iOS 16 and macOS 13,
  and the package needs Swift 6.0 tools (Xcode 16). Every target still builds in the Swift 5
  language mode. ReticulumSwift moves to the same floor.

## [1.17.0] - LXMF 1.3.2: stamps over the bare material and required PN metadata

LXMFSwift requires ReticulumSwift 1.33.0, which enforces stamps and stamps every link request,
as RNS 1.6.2 does.

### LXMF 1.3.2 parity

LXMFSwift now tracks LXMF 1.3.2. `lxmfProtocolVersion` reads `1.3.2`; it had read `1.3.0` since
1.13.0, though 1.14.0 moved parity to 1.3.1.

- **Behavior change:** stamps, propagation stamps and peering keys are generated over the bare
  material. `LXStamper.defaultExpandRounds`, `pnExpandRounds` and `peeringExpandRounds` are 0
  (`LXStamper.py:16-18`, upstream cabeb74). Validation still tries the bare material first, then
  the pre-1.3.2 workblock, now `defaultExpandRoundsLegacy` (3000), `pnExpandRoundsLegacy` (1000)
  and `peeringExpandRoundsLegacy` (25). `LXMessage.validateStamp` no longer reads the message's
  own `stampExpandRounds` for that fallback, as Python's `validate_stamp` doesn't
  (`LXMessage.py:303`).
- **Source-breaking:** `LXStamper.pnStampExpandRounds` is removed. It duplicated
  `pnExpandRounds`; use `pnExpandRoundsLegacy` for the validation rounds.
- A propagation node announce without `pnMetaImplName` and `pnMetaVersion` in its metadata is
  invalid (`LXMF.py:260-261`, upstream 3dd621c). This package's own announces carry both.
- Default costs follow LXMF 1.3.2 (`LXMRouter.py:63-67`): `defaultPeeringCost` 23.2, up from 18;
  `defaultMaxPeeringCost` 31.5, up from 26; `defaultPropagationStampCost` 22.5, up from 16. The
  `lxmd` template documents the new values.
- A direct link idles 20 minutes before it's torn down, up from 10, and a link still being
  established is never torn down as inactive (`LXMRouter.py:45`, `:1066`, upstream ff483c7).

### Not ported from LXMF 1.3.2

- `LXMPeer.remote_impl` and `remote_vers`, and their `lxmd` status lines (upstream 15ca16f).
  This port has no `lxmd` status command to show them.

## [1.16.0] - stamp-cost getters, and a propagated message is sent, not delivered

LXMFSwift requires ReticulumSwift 1.30.0, which binds a link to the interface it was built on.

### Added

- `LXMRouter.getOutboundLxmStampCost(_:)` and `getOutboundLxmPropagationStampCost(_:)`, Python's
  `get_outbound_lxm_stamp_cost` and `get_outbound_lxm_propagation_stamp_cost`
  (`LXMRouter.py:2138-2161`). Each looks a message up by hash in the outbound queue, then the
  deferred-stamp queue. The first returns nil for a message holding an outbound ticket. The
  second reads the new `LXMessage.propagationTargetCost`, set when the message is stamped
  (`LXMessage.py:354`).

### Changed

- **Behavior change:** a propagated message that the propagation node accepts is now `.sent`
  at progress 1.0, not `.delivered`, as Python's `__mark_propagated` marks it
  (`LXMessage.py:600-613`). The node's receipt means only the node holds the message. This
  covers a resource transfer (`:640`) and a single link packet (`:523-525`). `onDelivery` still
  fires once. An app that showed delivered for these messages now shows sent. This closes
  1.9.0's first "Not ported" item.

### Fixed

- `LXMessage.unpack(_:)` reads a `Data` slice from its `startIndex`. It started its cursor at 0, so
  a slice that didn't start at 0 trapped or read the wrong bytes, and `packed` kept the slice's
  offset indices. No caller passes such a slice today.

### Not ported, updated

- Three bullets under 1.11.0's "Not ported" no longer apply. The getters are above, 1.15.0
  waits for an unknown propagation stamp cost and fails the message, and 1.12.0 sends a message
  queued during a pass when the pass ends. The cancel-callback bullet stays: the port reports
  the cancelled message, where Python reports the last one in the queue.

## [1.15.0] - propagation node access checks and inbound sync throttling

### Changed

- **Source-breaking:** `LXMRouter.outboundPropagationNode` is now `public internal(set)`. To
  set it from outside the package, call the new `setOutboundPropagationNode(_:)`. Its name
  mirrors Python's `set_outbound_propagation_node` (`LXMRouter.py:481-490`). It does not yet
  tear down an open link to a different node the way Python's does.
- **Source-breaking:** `LXMRouter.notifyAnnounced(destinationHash:identity:)` is removed, with
  the `pendingSignatureValidation` queue it drained. Nothing ever filled that queue: a message
  from an unknown source is delivered unverified, as in Python.
- The transfer limits now default to Python's: `deliveryPerTransferLimit` 1000 KB,
  `propagationPerTransferLimit` 256 KB and `propagationPerSyncLimit` 10240 KB. A message list
  request sends the delivery limit, and a propagation node refuses a sync resource over its
  per-sync limit.
- `handleMessageGetRequest` takes `remoteIdentityHash`, and `setOutboundStampCost` takes an
  optional cost. Both are additions with defaults or widenings, so existing calls compile.
- A short propagated message goes as one link packet when its container fits
  `LXMessage.linkPacketMaxContent`, as Python sends it, instead of always as a resource
  (`LXMessage.py:452-459`).
- Learned outbound stamp costs are stored as Python stores them, `{hash: [time, cost]}`.
  Files from earlier releases still load. An entry is dropped after 45 days without an
  announce, and the new `cleanOutboundStampCosts` job runs every 120 ticks
  (`LXMRouter.py:1012-1017`, `:1469-1478`).

### Added

- Inbound sync throttling, as Python's `offer_request` does it (`LXMRouter.py:2610-2618`). A
  node postpones an offer while it validates another batch's stamps, or while
  `propagationMaxInboundSyncs` (3) resources are arriving. A static peer skips both unless
  `propagationStaticPeerSequential` is set. `propagationSequentialValidation` turns the first
  check off.

### Fixed

- A message addressed to a destination the router doesn't host was delivered to the app, and
  skipped stamp enforcement. Python drops it when its destination lookup fails
  (`LXMRouter.py:2192`).
- Two copies of one message arriving at once could both be delivered. The duplicate check and
  the record of delivery are now one step under the lock.
- A propagation node with authentication on served `/get` to any identity. It now refuses an
  identity off the allow list (`LXMRouter.py:1702-1704`).
- A propagation node ignored a client's download limit sent as an integer, which is how Python
  and Swift clients send it (`LXMRouter.py:1747-1751`).
- A propagation node accepted a batch of several messages from a link that hadn't presented a
  valid peering key. It now tears the link down, as Python does (`LXMRouter.py:2718-2726`).
- A propagation node stored a message addressed to its own delivery destination instead of
  delivering it (`LXMRouter.py:2858-2868`).
- A message whose stamp couldn't be generated was sent without one. A deferred stamp that
  comes back empty, an unknown propagation node cost, or a propagation stamp that can't be
  made now fails the message (`LXMRouter.py:2981-3029`). The cost lookup requests a path and
  waits for the announce first, and a node with cost 0 still gets a stamp.
- A delivered message that carried a ticket didn't hold back the next ticket. `generateTicket`
  now waits `ticketInterval` after one is delivered (`LXMRouter.py:3063-3069`).
- An announce without a stamp cost left the old cost in place. It now clears it
  (`Handlers.py:17-18`).
- Every delivery announce rewrote the stamp cost file. An unchanged cost is now saved by the
  stamp cost job.
- A data race on the router's propagation sync state. `outboundPropagationNode`, the
  `propagationTransfer*` fields and the `wantsDownloadOnPathAvailable*` fields were written
  under the router's lock on network threads but read bare from the app. Each field now
  takes the lock, and ThreadSanitizer reports no race in the sync suites.
- `SharedStateEncapsulationGuardTests` could not fail. Its patterns looked for `_name` storage
  and 4-space members, but the sources use `unsafeName` and 2-space members. The guards now
  match the real spellings, and they flag a stored `public var` that has a `didSet` or
  `willSet` observer.

## [1.14.0] - LXMF 1.3.1: stamps checked against the bare workblock first

### LXMF 1.3.1 parity

LXMFSwift now tracks LXMF 1.3.1, up from 1.3.0. It requires ReticulumSwift 1.29.0, which matches
RNS 1.6.1. That release stamps announces and path requests by default, so they leave after a
stamp is generated instead of at once.

- A message stamp, a peering key and a propagation stamp are each checked against the bare
  message, peering or transient ID first, then against the expanded workblock. The value comes
  from whichever workblock validated (`LXMessage.py:295-301`, `LXStamper.py:27-30`, `:44-49`).
- `LXMRouter.register` takes `stampValue`, which sets the delivery destination's announce
  stamp value when it isn't 0 (`LXMRouter.py:413-422`).

### Fixed

- A persistent peer could stall its next sync batch. `LXMPeer.sync()` replays the close of a
  link whose transfer finished inside `Link.initiate`. When the re-sync had already dialled the
  next link, the replay cleared it, and the offer response found no link to send on. A close
  now resets the peer only when it's for the peer's current link.

## [1.13.0] - LXMF 1.3.0: fractional stamp costs, and a queue that holds on slow paths

LXMFSwift now tracks Python LXMF 1.3.0. Against LXMF 1.3.0 on RNS 1.6.0, with ReticulumSwift
`main` at `8d32557`, reticulum-interop's five LXMF files report 25 passed and skip the 6 Go
cells. Against LXMF 1.2.1 on RNS 1.5.7, the LXMF 1.2.1 changes reported 28 passed and
3 xfailed, the same three as on 1.12.0.

### Stamp costs and values are fractional (LXMF 1.3.0)

This is a source-breaking change: every stamp cost and stamp value is a `Double`. That covers
the router's propagation stamp cost, flexibility, peering cost and maximum peering cost, the
inbound and outbound stamp costs, `LXMessage.stampCost` and `stampValue`, `LXMPeer`'s announced
terms and peering key value, `PropagationEntry.stampValue` and the `LXStamper` functions. A
literal still compiles. A caller that passes an `Int` variable must convert it. LXMFSwift
requires ReticulumSwift 1.28.0, which matches RNS 1.6.0.

- `LXStamper` delegates to ReticulumSwift's `Stamps`, as LXMF 1.3.0 delegates to `RNS.Stamps`
  (`LXStamper.py:9-24`). A stamp's value is fractional, on a 1/256 grid, and a stamp is valid
  when its value reaches a fractional cost. One thread searches for a stamp, as in Python, where
  the port searched in parallel. The search still stops when the sender cancels the message.
- A delivery announce carries four fields, `[name, ceil(cost), [SF], cost]`, with the cost
  quantized and below `Transport.stampCostCap` (100) (`LXMRouter.py:1163-1182`).
  `stampCostFromAppData` reads index 3 when it's a number, else index 1 (`LXMF.py:183-199`).
- A propagation node announce carries eight fields: index 5 holds the costs' ceilings and index 7
  the costs (`LXMRouter.py:387-401`). `propagationNodeAnnounceDataIsValid` validates index 7 when
  present and accepts a float at index 5. `pnStampCostFromAppData`, `PropagationNodeAnnounce` and
  `getOutboundPropagationCost()` prefer index 7 (`LXMF.py:229-272`, `Handlers.py:67-74`,
  `LXMRouter.py:494-519`, `:2707-2711`). `getOutboundPropagationCost()` caps the cost at 100.
- `setInboundStampCost` takes a `Double?` and refuses a cost of 100 or more, where it refused 255
  (`LXMRouter.py:444-463`). It returns `false` for a destination that isn't registered, as Python
  does. It returned `true`.
- The cost defaults are 16 for propagation, 3 for flexibility, 13 for the propagation minimum, 18
  for peering and 26 for the peering maximum, all `Double` (`LXMRouter.py:63-67`). The lxmd
  template shows them as floats.
- The router reads and writes a stored peer's costs and peering key value as floats
  (`LXMPeer.py:81-94`, `:260-262`). A file with integer costs still loads.

### A propagation node stores stamp values and drops unstamped messages

- A stored message's filename carries its quantized stamp value, and the index reads the value
  back quantized (`LXMRouter.py:656`, `:2874-2877`). A node drops a propagated message whose stamp
  value is 0 (`:2869`).
- `LXMRouter.pnStampThrottle` sets how long a node refuses a peer that sent an invalid stamp, 300 s
  by default (`LXMRouter.py:76`, `:118`, `:146`, `:2790`). A peer told to wait still waits the
  class constant, as Python's does (`LXMPeer.py:427`). The lxmd template documents
  `propagation_stamp_throttle`.

### Destinations

- The delivery and propagation destinations set a link cost of 3.25 (`LXMRouter.py:53-54`,
  `:422`, `:634`).
- `propagationDestination` is `nil` until `enablePropagation(storagePath:)` creates it
  (`LXMRouter.py:220`, `:631-635`). `register(identity:transport:)` created it.
- The router asks its transport for the `lxmf.delivery` and `lxmf.propagation` destination types
  (`LXMRouter.py:106`, `:216-217`).
- A propagation upload sets the resource's app flag (`LXMessage.py:678`).

### Added

- On a slow path the router keeps one message in flight and holds the rest, as LXMF 1.2.1 does
  (LXMF 1.2.1 `LXMRouter.py:1825-1853`, `:2854`, `:2902`, `:2996`). A path is slow when its
  round trip is above `deliveryRetryWait`. A queued message waits while a message ahead of it goes
  to the same target, or while any message sent on a slow path is in flight. A held message
  neither attempts delivery nor fails. When the router delivers a slow-path message, it runs a
  pass once the pass in progress ends, so the next message doesn't wait for the jobs tick
  (`:1855-1860`, `LXMessage.py:583`). The round trip comes from the router's own transport, as
  for every path read here. In a shared-instance client, Python asks the daemon. No interop cell
  reaches a slow path, which needs an interface below 2000 bit/s.
- A retry on a slow medium adds random jitter of up to half the MTU airtime above one hop's
  timeout, and an opportunistic receipt's timeout covers the rest of the retry schedule (LXMF
  1.2.1 `LXMRouter.py:1817-1823`, `LXMessage.py:482`). `LXMessage.receiptTimeout` holds that
  timeout, and `LXMessage.sentOnSlowPath` records whether the last attempt went out on a slow
  path.
- `LXMRouter.processingInterval` and `LXMRouter.airtimeAwareMTUTime` (LXMF 1.2.1
  `LXMRouter.py:33`, `:38`).

### Changed

- A direct or propagated transfer starts only from `.outbound` (LXMF 1.2.1 `LXMRouter.py:2924`,
  `:3003`). It started from any state but `.sending`.
- A link coming up runs an outbound pass, so every message waiting on it goes out (LXMF 1.2.1
  `LXMRouter.py:2971`, `:3038`). The port sent only the message that opened the link, and the
  rest waited up to 4 s. Python's pass returns at once while another runs. This one runs after
  it, as `send(_:)` does.
- A completed propagation transfer sets progress to 1.0, and a second completion does nothing
  (LXMF 1.2.1 `LXMessage.py:592-605`). It still marks the message `.delivered`, where Python marks
  it SENT.
- LXMF 1.2.1 returns a direct message to OUTBOUND when its send gets no receipt
  (`LXMessage.py:498-501`), as this port already did. The 1.9.0 "Not ported" item about a `nil`
  receipt no longer applies.

### Not ported

- LXMF 1.3.0's SQLite store, `lxmf/state.db`, for delivered and processed IDs, stamp costs and
  tickets (`Storage.py`, `LXMRouter.py:147-159`, `:262-298`). The port keeps the files 1.3.0
  imports on its first start (`:275-296`).
- Stamp-cost saves batched into the jobs loop (`LXMRouter.py:1010-1015`, `:1159-1161`). That's
  write cadence only.
- A static peer waiting for a path before the node resolves its identity at start
  (`LXMRouter.py:701-716`, `LXMPeer.py:220-227`). `LXMPeer.from(bytes:router:)` keeps a peer
  without an identity.
- A `from_static_only` node accepting an app-flagged resource from any peer (`LXMRouter.py:2542`).
  The port doesn't implement `from_static_only`.
- Multiprocessing stamp workers and log changes.
- The sync rate's divisor floor of 1 µs (`LXMPeer.py:515`). The port keeps the previous rate
  when no time has passed.

## [1.12.0] - a message sent during an outbound pass goes out when the pass ends

A message that reaches the outbound queue, from a send or an announce, while a pass runs now goes
out when that pass ends, as Python's triggers wait out the running pass. It waited up to 4 s. This
is a minor release because `processOutbound()` now returns whether it ran. LXMFSwift requires
ReticulumSwift 1.27.0, whose TCP and Backbone client `start()` waits up to 5 s for the first
dial, as Python's does.

### Fixed

- A message sent, or brought forward by a delivery or propagation node announce, while an outbound
  pass runs is attempted once that pass ends. Python waits out the running pass
  (`Handlers.py:29`, `:51`, `LXMRouter.py:1859`). The port skipped the trigger, so the message
  waited up to 4 s for the next jobs tick. `processOutbound()` now returns whether it ran.

## [1.11.1] - announce integers can't stop the process, and the message store expires

LXMFSwift requires ReticulumSwift 1.26.0, which refuses a resource advertisement with a count
past `Int.max` and stops decompression at 64 MiB. A propagation node receives resources from peers
it doesn't control.

### Fixed

- An announce carrying an integer past `Int.max` no longer stops the process. Python's `int` has
  no upper bound (`LXMF.py:183`, `:231-244`). `stampCostFromAppData` and `pnStampCostFromAppData`
  return `nil` for such a value, and a propagation node announce with a cost outside `Int`'s
  range, or an inf or NaN cost, is ignored. Before this, one delivery announce with a stamp cost
  of 2^64 - 1 crashed every LXMFSwift client that heard it. The peer, node-stats and stamp-cost
  files read integers the same way.
- A propagation node announce with a cost that isn't a number is ignored, as
  `pn_announce_data_is_valid` rejects it (`LXMF.py:239-244`). The port read the cost as 0.
- `cleanMessageStore` purges messages older than 30 days (`MESSAGE_EXPIRY`, `LXMRouter.py:42`,
  `:1154-1171`) whether or not a storage limit is set. Over the limit, it removes the heaviest
  messages by `getWeight` first (`:1191-1204`). Before this, no message expired, and over the
  limit the oldest went first whatever its size or priority.

### Changed

- The module's internal `SecureRandom` and `Data(hexString:)` are gone. Callers use the
  ReticulumSwift `SecureRandom` and `Data(hex:)`.

## [1.11.0] - sending never waits for a stamp

LXMFSwift requires ReticulumSwift 1.25.0, which sends link keepalives in the clear as Python
does. Before it, a direct-delivery link to a Python or Go node closed about 15 s after its last
data, because the peer never answered the encrypted keepalive.

### Sending no longer waits for a stamp

`send(_:)` returns once it has packed the message. A message that needs a stamp waits in the router's
deferred-stamp queue. A background job generates one message's stamps at a time under
`stampGenLock`, then queues the message for delivery (`LXMRouter.py:1858-1864`, `:2648-2737`).
Before this, `send` generated the stamp on the caller's thread. That's about 75 ms at
MeshChatX's cost of 8 on an M-series Mac, and longer on a phone.

- `LXMessage.deferStamp` and `deferPropagationStamp` default to `true` (`LXMessage.py:163-164`).
  `pack()` leaves the stamp out while `deferStamp` is set (`LXMessage.py:376`). A caller that
  packs a message itself and wants it stamped sets `deferStamp` to `false` first.
- `send` clears `deferStamp` when an outbound ticket applies (`LXMRouter.py:1833-1835`) or the
  message has no stamp cost (`:1854-1856`). Those messages queue for delivery at once.
- A propagated message waits in the same queue, which generates its delivery stamp and then its
  propagation stamp. Before this, `send` generated the delivery stamp on the caller's thread and
  the propagation stamp on a separate one.
- `cancelOutbound` marks a waiting message cancelled, which stops its stamp search. The job then
  drops the message, sets `stampGenerationFailed`, and calls `onFailed` (`LXMRouter.py:1729-1733`,
  `:2694-2698`). The job fails a message it can't pack again (`:2699-2703`).
- `getOutboundProgress` finds a message waiting for its stamp (`LXMRouter.py:1871-1873`).
- The jobs loop runs the stamp job on its own thread every tick (`LXMRouter.py:895-896`). `send`
  also starts it, and the job starts a delivery pass once it stamps a message. Python waits for
  the next tick for each of those, so a stamped message waits 4 to 8 s there.
- `processOutbound()` returns at once while another pass runs (`LXMRouter.py:2754-2756`). The
  jobs loop, `send` and the stamp job each start a pass, and before this two passes could attempt
  the same message at once.

### Fixed

- **An announce raced the outbound pass over a message's schedule.** Both announce handlers read
  `awaitingPath` and write `nextDeliveryAttempt` on the announce thread (`Handlers.py:25-26`,
  `:47-48`), while the outbound pass writes them from `scheduleAttempt` and
  `deliverOpportunistically`. The message's lock now guards the two fields, as it guards
  `state`.

### Not ported

- `get_outbound_lxm_stamp_cost` and `get_outbound_lxm_propagation_stamp_cost`
  (`LXMRouter.py:1877-1900`).
- An unknown propagation stamp cost still leaves a propagated message without a propagation
  stamp. Python requests a path to the node, waits for its announce, and fails the message when
  the cost stays unknown (`LXMRouter.py:429-450`, `:2706-2711`).
- `send` doesn't wait for a running delivery pass before it queues a message
  (`LXMRouter.py:1859`), because the wait would block the caller. A message queued during a pass
  goes out on the next one.
- Python's cancel branches pass the failed callback the last message in the queue rather than the
  cancelled one (`LXMRouter.py:2669`, `:2698`). The port reports the cancelled message.

## [1.10.1] - messages that peers enforcing stamps accept

### Fixed

- **Messages left without a stamp, and peers that enforce stamps dropped them.** The router never
  learned a peer's stamp cost from its announce. Its delivery handler implemented the
  three-argument `receivedAnnounce`, and `AnnounceHandler`'s default bridge dispatches
  statically, so the method never ran. The handler also ignored path responses, which is how an
  unknown peer's keys arrive. MeshChatX enforces a stamp cost of 8 by default, so it discarded
  every message from this port without telling the sender. The router now registers
  `LXMFDeliveryAnnounceHandler`, which takes the full signature and path responses, as
  `Handlers.py:12` does, and its private copy is gone.

## [1.10.0] - backchannel links, and peering depth in Python's hops

LXMFSwift requires ReticulumSwift 1.24.0, whose `Transport.hopsTo` answers Python's hop count:
one more than the wire count, except on a local client's interface or the interface to a shared
instance. Automatic peering compares that count with `autopeer_maxdepth`, as `LXMRouter.py:2482`
does. With the default depth of 4, a
propagation node 5 hops away by Python's count no longer peers. Under 1.9.0 it did, because
`hopsTo` answered the wire count, 4.

### A reply goes back over the link the sender opened

After delivering a DIRECT message, the sender identifies on its link as the message's source. It
does so once per link, and only on a link it initiated, as one of its registered delivery
identities (`LXMRouter.py:2770-2783`). The receiver files that link in `backchannelLinks` under
the sender's delivery hash (`:2064-2067`), and a DIRECT message to that hash goes over it instead
of a new link. A direct link takes precedence when both exist, and a send that finds a
backchannel closed drops it (`:2856-2902`). `deliveryLinkAvailable(destinationHash:)` counts
backchannels (`:769-771`).

The sender configures its link as it configures an inbound delivery link, so the link accepts
packets and resources, and every delivery link tracks physical-layer statistics (`:2025-2032`).
A DIRECT message delivered as a resource ends as one delivered as a packet does: progress
reaches 1.0, and a repeated completion doesn't call `onDelivery` again (`LXMessage.py:604-606`).

## [1.9.0] - LXMF 1.2.0 parity

LXMFSwift now tracks Python LXMF 1.2.0, and requires ReticulumSwift 1.23.0, which ports the
RNS 1.5.5 path timeouts that LXMF 1.2.0 reads.

### One opportunistic packet carries at most 287 bytes of content

`ENCRYPTED_PACKET_MDU` is `RNS.Packet.ENCRYPTED_MDU`, with no `TIMESTAMP_SIZE` added
(`LXMessage.py:68-79`). The single-packet content limit falls from 295 bytes to 287, so a
message of 288 to 295 bytes goes over a link. `encryptedPacketMDU`,
`encryptedPacketMaxContent`, `linkPacketMDU`, and `linkPacketMaxContent` expose the limits.
`encryptionDescriptionAES` reads "AES-256" (`LXMessage.py:98`).

### Path requests are debounced, and wait longer on a slow medium

Every router path request goes through `requestPath(_:)`, which suppresses a repeat inside the
path request wait, or inside `pathRequestDebounce` (60 s) while an interface slower than
`slowInterfaceBitrate` (2000 bit/s) is online (`LXMRouter.py:1754-1792`). Propagation peers
share the router's record, so a peer and the router no longer ask for the same path twice.

The wait is the larger of `PATH_REQUEST_WAIT` and the transport's medium path timeout. Python
calls this `path_request_wait()`. It's `effectivePathRequestWait()` here, because the constant
already holds the name `pathRequestWait`.

### A propagation download resumes when its path arrives

A download from a node with no known path records the identity and waits for the path,
then requests the messages (`LXMRouter.py:543-548`, `:1469-1477`). Before this, the download
stopped at `.pathRequested` and nothing resumed it. A path that doesn't arrive in time fails the
transfer, and cancelling the download clears the wait.

### Delivery attempts are scheduled by round trip

`scheduleAttempt` spaces attempts by the destination's round trip, or by the medium path
timeout when there's no path, and `attemptLimit` caps them at `max(3, round(50 / rt))` with
`MAX_DELIVERY_ATTEMPTS` as the fast-path limit (`LXMRouter.py:1794-1813`). The opportunistic,
direct, and propagated branches of `processOutbound` follow LXMF 1.2.0
(`LXMRouter.py:2805-2997`):

- A message past its limit fails only when its next attempt falls due.
- A direct link that closes stays recorded until its branch runs, which requests the path again
  and reschedules. Link callbacks no longer count attempts, so one failure costs one attempt.
- A failed resource transfer returns the message to the queue unless the recipient rejected it.
- A stale link is waited out, not counted.
- An exception while encrypting or sending fails the message (`LXMRouter.py:2640-2646`).

`send(_:)` requests an unknown path before it queues an opportunistic message, and the first
attempt waits for that path (`LXMRouter.py:1845-1861`). An announce, or a propagation node
announce, brings forward only the messages marked `awaitingPath` (`Handlers.py:23-31`,
`:46-53`).

### A propagation node announces its implementation, version, and name

The metadata map in a propagation node's announce carries the implementation name under
`pnMetaImplName` (`0xFE`), the version under `pnMetaVersion`, and the node name under
`pnMetaName` when `name` is set (`LXMRouter.py:324-329`). The map was empty before, so a
Python node displayed no name for a Swift propagation node.

The implementation name is "LXMFSwift" and the version is `lxmfSwiftVersion`, where Python
announces "lxmd" and its own version. ReticulumSwift's interface discovery names itself
the same way.

### Not ported

- A propagated transfer that completes marks the message `.delivered`. Python marks it SENT
  through `__mark_propagated`.
- A direct send whose receipt is `nil` returns the message to the queue. Python leaves it
  SENDING.
- The router reads path state from its own transport. Python asks the shared instance over RPC
  when it's a client.

## [1.8.0] - opportunistic delivery is proved

### An opportunistic delivery is now proved back to its sender

The reference's `LXMRouter.delivery_packet` calls `packet.prove()` before it parses anything
(`LXMRouter.py:1927`). The delivery destination keeps the default prove-none strategy, so that
call is the only proof an opportunistic sender gets. Without it, a Python or Go sender's
message reached this router but the sender's receipt never validated, so the sender retried the
message and then marked it failed.

### An opportunistic message is delivered only when the recipient proves it

The reference hangs `__mark_delivered` on the packet receipt, and SENT means only that the
packet left (`LXMessage.py:467-472`). `process_outbound` dequeues a message at DELIVERED
(`LXMRouter.py:2686`), so an unproved opportunistic message is sent again every
`DELIVERY_RETRY_WAIT` and failed after `MAX_DELIVERY_ATTEMPTS` (`:2736-2761`).

`processOutbound` now does the same. It no longer treats `.sent` as `.delivered`, which reported
delivery for a message nobody received. The receipt is kept in `deliveryReceipt` and its proof
marks the message delivered. Every attempt's receipt keeps that callback, so a proof for an
earlier attempt still counts. `bugs/014` applied the same rule to DIRECT delivery.

A receiver that never proves an opportunistic packet, such as reticulum-go-mf, leaves the
message `.failed` after its retries.

### Public names follow the Google Swift style, and the 1.7.1 names still compile

Nine top-level constants take lowerCamelCase names. Each 1.7.1 name remains as an alias marked
`@available(*, deprecated, renamed:)`, so existing code compiles unchanged. 2.0.0 removes the
aliases.

| 1.7.1 (deprecated) | Current |
|---|---|
| `APP_NAME` | `appName` |
| `SF_COMPRESSION` | `sfCompression` |
| `PN_META_VERSION` | `pnMetaVersion` |
| `PN_META_NAME` | `pnMetaName` |
| `PN_META_SYNC_STRATUM` | `pnMetaSyncStratum` |
| `PN_META_SYNC_THROTTLE` | `pnMetaSyncThrottle` |
| `PN_META_AUTH_BAND` | `pnMetaAuthBand` |
| `PN_META_UTIL_PRESSURE` | `pnMetaUtilPressure` |
| `PN_META_CUSTOM` | `pnMetaCustom` |

`AudioMode`'s `codec2_*` cases keep their 1.7.1 names until 2.0.0. An alias can't stand in for
an enum case in an exhaustive `switch`, so renaming them is a source break.

`swift package diagnose-api-breaking-changes 1.7.1` reports no breaking changes.

### An unanswered path request now costs a propagation peer a backoff step

LXMF 1.1.1 charges a peer `SYNC_BACKOFF_STEP` and marks it not alive when its path request
goes unanswered (`LXMPeer.py:299-303`). Before that, a peer with no path was asked for one on
every 24 s sync tick, forever, and kept reporting as alive.

Python waits `PATH_REQUEST_GRACE` inline and re-checks. Sleeping there would block the LXMF
job loop, so the peer records when its request went out and the re-check is the following sync
attempt: a request still inside its grace is unchanged, one past it is charged. An unanswered
request is therefore charged one attempt later than the reference charges it, never sooner.

The release's other change lowers the log level of a display-name decode failure
(`LXMF.py:168`); this port logs nothing on that path.

### License and provenance

`LICENSE` carries the upstream copyright line, and the README states that this package
translates the Python reference.

## [1.7.1] - a stale link is recoverable

### A stale link is no longer treated as a dead one

ReticulumSwift 1.10.2 changed what `Link.status == .stale` means. It used to be a marker set
immediately before teardown. It is now a live, recoverable state: the link is held for a
grace tick and any inbound packet promotes it back to `.active` (`RNS/Link.py:753-755`, `:939`).

This router shipped the same day still classifying `.stale` with `.closed` and `.failed`. It
dropped its reference to the link, used up a delivery attempt, and requested a path, while RNS
was still holding that session open and might have recovered it a moment later.

Python branches only on `ACTIVE` and `CLOSED`
(`LXMRouter.py:2784`, `:2797`), so a stale link falls through both branches and is waited
out. The direct-link and propagation-link paths now do the same, and
`reapClosedOutboundPropagationLink` no longer reaps a stale link. `bugs/020`'s guarantee still
holds: `cleanLinks(syncStallTimeout:)` terminates a transfer that stops progressing.

The post-release adversarial audit found this. Neither package's own test suite could see the
interaction.

## [1.7.0] - propagation-sync terminality, the packet upload path, and the retry ladder

### The outbound retry ladder runs on the reference's numbers and gate (`bugs/013 §9`)

Python LXMF 1.1.0 paces delivery with `DELIVERY_RETRY_WAIT = 10`, `PATH_REQUEST_WAIT = 7` and
`MAX_PATHLESS_TRIES = 1` (`LXMRouter.py:30-34`). The port shipped 12, 15 and 2 (the 12 was
LXMF's pre-0.2.8 retry wait), so a Swift sender made two pathless sends before its first path
request, spaced retries 12 s apart and sat 15 s after every path request. Delivery to a pathless
destination converged roughly twice as slowly as the reference's. The constants now match, each
pinned by test against the Python values.

Two neighbours fixed in the same pass:

- **The attempts limit is `<=`, checked in one place.** The reference guards every method branch
  with `delivery_attempts <= MAX_DELIVERY_ATTEMPTS` (`LXMRouter.py:2736,:2766,:2853`), giving a
  message six attempts before `fail_message` (`:2564-2571`); the port failed fast on `>=`,
  giving five. The opportunistic path-request branch also ran before that check, so a
  pathless opportunistic message never failed: it re-requested a path forever. All three
  branches now guard with `<=` and give up through one `failMessage(_:)`, the port of
  `fail_message`: progress reset, dequeue, `.failed` unless already `.rejected`, failed callback.

- **Stale-path rediscovery** (`LXMRouter.py:2743-2752`) had no Swift counterpart. When an
  opportunistic message has a path that still hasn't delivered by
  `MAX_PATHLESS_TRIES + 1` attempts, the reference treats the path as stale: drop it, then
  re-request it half a second later (`rediscover_job`). Without the branch, a Swift sender
  holding a path entry that outlived the route retried into the dead path until the message
  failed, where Python recovers and delivers. Of these defects, only this one could strand a
  message outright.

Python maps a closed outbound propagation link onto the sync state machine in `clean_links`
(`LXMRouter.py:991-1000`); the port's `onClosed` handlers cleared the link reference and left
`propagationTransferState` wherever it was, so "Sync Now" against an unreachable node spun for
the lifetime of the process. `reapClosedOutboundPropagationLink()` now carries
the reference's mapping (complete acknowledges to idle; in flight fails; an existing failure
stands). Both `onClosed` handlers call it immediately, and `cleanLinks` calls it on the
reference's own schedule. A deliberate cancel stays a cancel, as in the reference:
`cancelPropagationNodeRequests` clears the reference before tearing down, so the closure finds
nothing to map.

`propagationTransferState = .requestSent` also sat after `link.request(...)`, and the
response callback can run inside that call. A sync that completed inline had its `.done`
overwritten with `.requestSent`. The reference has the same
line order (`:520`) as a latent race its network never resolves inline. The write moved before
the callout.

`cleanLinks(syncStallTimeout:)` is new and exists only in this port. It bounds a sync on a
live link that has stopped moving (default 240 s, above the RNS inactivity teardown so the
watchdog acts first). The reference has nothing for this case; a caller waiting on a
terminal state would wait forever.

### A propagation node ingests and proves single-packet uploads (`bugs/021`)

Python's `propagation_link_established` sets both a packet callback and the resource
callbacks (`LXMRouter.py:2189-2193`). The port wired only the resource path, so the plaintext
of every single-packet upload was dropped without a proof. Python clients take the packet
path for any message whose container fits 319 bytes, an ordinary short chat message. The node
kept long messages and lost short ones, which looked random.

`handleInboundPropagationPacket` mirrors `propagation_packet` (`:2234-2260`): validate every
stamp, ingest through the same `ingestPropagatedLXM` the resource path uses, prove only when
the whole set validated, answer `ERROR_INVALID_STAMP` and tear down otherwise. It does no
autopeering, peer credit, or throttling, unlike the resource path, because the
reference's packet path serves clients, not peers.

### The suite's ThreadSanitizer count is zero, so a check can require it (`bugs/056`)

Two data races in test code made the suite report 2 to 3 TSan warnings on good code, so a real
regression could hide in the noise:

- `ProofGatedDeliveryTests` captured a plain `var Bool` in the delivery callback, written on a
  link thread and read on the test thread. All three occurrences use a lock-guarded `Flag` now,
  including the two ThreadSanitizer didn't flag.
- `PropagationAnnouncePeeringTests` polled `pendingOutbound` from a background thread while the
  router mutated it under `lock`. The property was the last case of `bugs/055` left outside
  the inventory: every router mutation already held `lock`, but the raw
  `private(set)` getter didn't. It is now private storage behind the same lock-taking snapshot
  accessor as the other thirty, inventoried and guard-checked. (`pendingOutbound` was
  never `public`, so only internal API changes.)

Three complete `swift test --sanitize=thread` runs reported 0, 0, 0 warnings, against the
previous release's 2, 3, 2.

## [1.6.0] - shared state stops being public

`bugs/055`. Thirty properties across `LXMRouter` and `LXMPeer` were `public var` over state their
owner only ever touches under its own lock. Each is now private storage behind a read-only
accessor that takes the lock and returns a snapshot.

**BREAKING, source-level.** Every existing read still compiles. Every external write is now a
compile error. `RetiOS/`, `NomadNetSwift/` and `LXSTSwift/` use none of these setters.

### The one write Python's consumers make

Python's attributes are writable, so this is a parity break only if a Python consumer writes
them. Across the reference tree (`nomadnet`, `lxmd`, and `LXMF`'s own handlers), one line does:
NomadNet's peer-list "sync now" action, which sets `peer.next_sync_attempt = time.time()-1` and
then calls `peer.sync()` on a thread (`nomadnet/ui/textui/Network.py:1818`). Everything else those
consumers do with a router or a peer is a read, a constructor argument, or a method call.

`LXMPeer.requestImmediateSync()` replaces that assignment. It doesn't start the sync (`sync()`
is public, as in Python). It doesn't clear `syncBackoff` either, because Python's line doesn't,
and resetting the backoff would retry a failing peer at the base interval forever. Python checks
a grace period before the action, and that check reads `lastSyncAttempt`, which stays publicly
readable.

### The crashes this prevents

A Swift `Dictionary` write isn't atomic. A consumer reading `router.propagationEntries` while the
router writes gets a SIGSEGV on a partially rehashed table, reproducibly and without
ThreadSanitizer. In Python, `propagation_entries` is
a plain public attribute (`LXMRouter.py:222`) and the GIL makes a `dict` get/set atomic. The Swift
port uses a lock in its place, and a `public var` bypassed it.

On `LXMPeer`, `LXMRouter` itself was the unsafe consumer.
It wrote thirteen peer fields from announce and inbound-propagation callback threads with
`peerLock` not held, while that peer's own `sync()` read seven of them under it. Those are now
three mutators (`adoptAnnouncedTerms`, `clearSyncBackoff`, `creditInbound`), each taking the lock
once for the whole set, because nine separate locked setters would leave a peer observable
half-updated.

`staticPeers` keeps a write path, since it is operator configuration Python takes as a constructor
argument (`LXMRouter.py:211-219`). That path is now synchronized:
`setStaticPeers` / `addStaticPeer` / `removeStaticPeer`.

### Also fixed

- **`LXMPeer.toBytes()` serialized nine fields outside `peerLock`**, four of them under a comment
  asserting they had no runtime writer. The router has always been that writer.
- **`LXMPeer.sync()` read the three announced-term fields outside the lock**, under the same false
  comment.
- **The re-peering path cleared `syncBackoff` and `nextSyncAttempt` cross-object.** `sync()` owns
  those fields and computes `nextSyncAttempt = now + syncBackoff` under `peerLock`, so
  clearing them from the announce thread could tear that deadline.
- Two doc comments on `LXMRouter` were swapped: `propagationEntries` was documented as the peer
  table and `peers` as the message store.

### A test enforces the locking rule

The router already documented this rule in a comment, and the property that comment names broke it
anyway. `SharedStateEncapsulationGuardTests` now checks both files
for one rule: no inventoried property is publicly settable; every `public var` is inventoried or
exempt with a stated reason; every computed accessor that reads guarded storage takes the lock; and
every backing-store access is under the lock or on a named construction path.

592 tests, 0 failures. ThreadSanitizer reports nothing on the propagation-concurrency and
snapshot suites.

The wire and on-disk formats don't change: `toBytes()` emits the same keys in the same order with
the same values, and now reads them atomically.

## [1.5.0] - a propagation node that pushes

`1.4.0` filled the peer table, and this release drains it: messages now move between two Swift
nodes.

**BREAKING.** The outbound sync machine is no longer public API. `LXMPeer.OfferResponse`,
`processOfferResponse`, `linkEstablished`, `linkClosed`, `buildOffer` and
`resourceConcluded(success:dataSizeBytes:)` are gone, and `link`, `lastOffer` and
`currentlyTransferringMessages` are `private`. They were public, complete, and called only by
tests, so the defect below survived a year of green suites. `sync()` is the
only entry point; `generatePeeringKey()` and `reapStalledSyncLink(maxInactivity:)` are the only
other non-private symbols on the path, and a test asserts that.

`peeringKey` is `private(set)`; `linkEstablishmentRate` is `public private(set)`;
`syncTransferRate` keeps an internal setter. `LXMRouter.getWeight` returns `Double`, not
`TimeInterval`.

### Fixed

- **A propagation node could never initiate a sync** (`bugs/054`). `LXMPeer.sync()` opened no
  link, and `peeringKey` had no writer anywhere in `Sources/`,
  so `peering_key_ready` was false forever and `sync()` returned at its first guard. A node
  accepted syncs, served clients and answered offers, but never pushed its store, so between two
  Swift nodes nothing moved. Ported from `LXMPeer.py:227-546`: the peering-key generator,
  the re-entrant `sync()` pump, a real `Link`, the offer request, every offer-response branch with
  its side effects, and the resource transfer.

- **Every peer error code was misread on the client path too** (extends `bugs/053`). `isPeerError`
  carried its own copy of the wire decoding. Both paths now go through one `LXMPeerError(msgPack:)`.

- **`getWeight` returned the receive timestamp**, not `priorityWeight * ageWeight * size`
  (`LXMRouter.py:1056-1067`). Offers went out oldest-first regardless of size, and `prioritise()`
  had no effect on peer sync.

- **A stalled sync link was never collected.** A peer's own link is in neither `directLinks` nor
  `activePropagationLinks`, and `syncPeers` selects only `state == .idle`, so a peer stalled
  mid-sync was out of the rotation for the life of the process. `cleanLinks` now reaps it.

- **The peering key was not persisted**, so every restart redid a full proof of work for every
  peer, minutes each at the default cost of 18. The node could sync to nobody until it
  finished. `propagation_sync_limit` now also falls back to `propagation_transfer_limit` on
  restore, as the announce path already did.

- **A peer answering `ERROR_NO_IDENTITY` to everything could overflow the stack.** The recovery
  branch re-identified and re-synced unconditionally. Python has the same shape, but CPython can't
  deliver a response from inside `link.request`; over a synchronous
  transport it is a crash. The port re-identifies once per link, then gives up.

- **Two data races**, found by TSan while every assertion passed. `peeringKey` and
  `peeringKeyGenerationsStarted` were written under `peerLock` from the proof-of-work queue and
  read unguarded through their public getters.

### Deliberate deviations from the reference

- **No blocking path grace.** Python sleeps 7.5 s inside `sync()` and re-checks
  (`LXMPeer.py:298`). That would stall the whole LXMF job loop, whose tick is 4 s, and the 24 s
  `syncPeers` cadence already exceeds the grace it buys. The port notices a new path later than
  Python does, and is otherwise the same.
- **`ERROR_INVALID_KEY` gets a branch.** Python has none: the integer falls into
  `for transient_id in response`, raises, and lands in the except at `:482-490`, which resets
  without touching the messages, so the refused key is re-offered unchanged forever. Here the key
  is discarded and rebuilt, and the offered messages stay unhandled.
- **Single-flight key generation.** Python starts a daemon thread per postponed pass, all
  serialising through a multi-second proof of work.
- **Parallel stamp search.** Python picks single-threaded on Darwin because its multi-process path
  needs `fork`, not because the algorithm does. A random preimage is wire-invisible.

### What still does not work

- **`bugs/055`** (new, open): `LXMRouter.propagationEntries` is a `public var` over state the
  router only ever touches under its lock, so an external reader on another thread races its
  writes. TSan-proven. Reading through `peerEntry` / `peerEntryExists` is safe; the fix needs 41
  source uses and 33 test sites moved and is its own change.
- The propagation-throttle interop cell is still deferred: exercising `ERROR_THROTTLED` end to end
  needs the tri-test node contract to expose per-node stamp costs, which neither the Python nor
  the Swift side does today.

### Testing

571 tests, 0 failures (from 531). `swift test --sanitize=thread --filter PeerOutboundSync`: 0
races. A named mutation verified each step red first: deleting the `Link.initiate` call
fails 14 tests; writing `state` after the callouts fails 4; stripping the propagation stamp before
sending fails 6.

`PythonPeeringVectors` holds this package's first captured Python vectors. This package's
generator and validator build the peering workblock identically, so a divergence from
the reference is invisible to every Swift-only test and shows up only as `ERROR_INVALID_KEY` from
a Python peer, with nothing the sender can log.

tri-test gains `test_a_message_uploaded_to_the_swift_node_reaches_the_python_one`: a real Python
propagation node validates a peering key a Swift node generated, then receives the resource it
ships. It XFAILs strictly against 1.4.0.

## [1.4.0] - a propagation node that peers

**Requires ReticulumSwift 1.9.0.** A propagation node peers off the announces it hears, and before
1.9.0 a node also heard its own, so it peered with itself (`ReticulumSwift bugs/047`).

**BREAKING.** Three deliberate changes:

- `LXMRouter.addPeer` and `removePeer` are now internal. `peer(destinationHash:timestamp:…)`
  and `unpeer(destinationHash:timestamp:)` are the public construction and removal points, because
  they enforce the reference's peering conditions: the peering-cost ceiling, the `maxPeers`
  bound and the peering timebase. A caller that reached `addPeer` directly bypassed all three.
- `LXMRouter.peerDistributionQueue` is now `[(transientID: Data, fromPeer: LXMPeer?)]`.
- **An existing node with more peers than `maxPeers` rotates down to the bound on first run.**
  There was no bound before, so a long-running node may hold more than 20 peers; rotation drops the
  worst-performing ones over successive passes. No data is lost, because the
  messages stay in the store.

### What still does not work

**A node built on this port still can't initiate a sync.** `LXMPeer.sync()` opens no
link, no peering key is ever generated, and `buildOffer` / `linkEstablished` /
`processOfferResponse` / `resourceConcluded` have no production callers. A node accepts syncs,
serves clients, answers offers and advertises itself correctly, but it doesn't push its store to
its peers. That is `bugs/054` and the next release's work.

### Fixed

- **A node never peered with anyone** (`bugs/042`). `addPeer` had zero call sites outside its own
  tests. `autopeer` and `autopeer_maxdepth` existed only as lines inside an
  example-configuration string. Autopeering now happens on the incoming-sync path
  (`LXMRouter.py:2366-2375`).

- **A node ignored every announce it heard** (`bugs/046`). The reference peers on two paths, and
  the port had only the reactive one. Reactive peering can't start on its own, because peering
  causes a sync and a sync causes reactive peering. Two nodes built on this port sat
  with empty tables waiting for each other, and everything `bugs/042` fixed was unreachable
  between them. Both registered handlers now reach one router method, a full port of
  `Handlers.py:41-99`: the outbound-PN trigger, autopeering with its path-response and depth gates, static-peer
  refresh, and unpeering a node that moves out of range or says it has stopped propagating.

- **The advertised costs defaulted to zero, which no Python peer can satisfy** (`bugs/048`). A zero
  peering cost doesn't mean "no proof of work required": `peering_key_ready` opens with
  `if not self.peering_cost: return False` (`LXMPeer.py:228`), so every Python peer postpones
  syncing to a node advertising 0, forever, with no error on either side. Now `PEERING_COST = 18`,
  `PROPAGATION_COST = 16` with the `PROPAGATION_COST_MIN = 13` floor on the initialiser argument,
  and `PROPAGATION_COST_FLEX = 3`.

- **A peer was offered back the messages it had just sent** (`bugs/049`). The distribution queue
  carried no origin. `addToMessageStore` also
  constructed every entry with `unhandledPeers: Array(peers.keys)`, so the store wrote the
  unhandled set first and the exclusion had nothing left to exclude. The reference builds
  the entry empty (`LXMRouter.py:2518`) and lets the distribution flush be the only writer; it is
  the only writer here now. Peering also moved before ingest, as in the reference, because
  `from_peer` can only exclude a peer that exists by the time its messages are stored.

- **A brand-new peer was seeded with the entire message store** (`bugs/050`). Python's `peer()`
  seeds nothing; `unhandled_messages` is derived from the store's per-entry lists, so a new peer
  starts empty and receives only what arrives after peering. A node holding 5,000 messages that
  autopeered with a remote used to offer it all 5,001 on the next pass, including the message that
  remote had just uploaded.

- **A configured static peering never happened** (`bugs/051`). `staticPeers` was a set that
  rotation and sync selection filtered against and nothing ever wrote to: no peer entry, no path
  request, no error. Activation now runs at the end of `enablePropagation` as in the reference, and
  requests a path for any peer never heard from. A peer that was offline at startup never announces,
  so the node learns its terms only from the solicited path response.

- **The peer table was read at startup and never written** (`bugs/052`). `savePeers` was reachable
  only from `disablePropagation`, which has no caller, so nothing produced the file the port
  read. Every restart lost each peer's handled and
  unhandled transient-ID sets, its peering timebase, and its measured transfer rate.

- **Every refusal a peer sent read as "the peer wants nothing"** (`bugs/053`). LXMF error codes are
  all above 127, so msgpack writes them as `uint8` and the decoder returns `.uint`; the response
  handler matched `case .int`, which matches neither. `ERROR_THROTTLED` produced no back-off,
  `ERROR_NO_IDENTITY` no re-identify, `ERROR_NO_ACCESS` no unpeer.

- **A node could not throttle a misbehaving remote** (`bugs/044`). The port decoded
  `ERROR_THROTTLED` as a client and had no path that emitted it, so a transfer of invalid-stamp
  messages cost full validation over the whole set and could be retried at any rate.

- **The peer table had no bound and never rotated** (`bugs/043`). `maxPeers`,
  `prioritiseRotatingUnreachablePeers` and `rotatePeers` are ported whole.

- **`syncPeers` synced every peer at once** (`bugs/045`), where the reference selects one per pass
  from the two fastest plus the equal-unknown-speed set, and culls peers past `MAX_UNREACHABLE`.

- **The job loop ran three of the reference's ten routines** (`bugs/019`). The schedule is now data
  compared against `LXMRouter.py:880-911` by test. Eight dispatch; `processDeferredStamps` is
  scheduled with a recorded reason (the port generates stamps synchronously and has no queue to
  drain), and `cleanLinks` and `flushQueues` were written for it.

### Added: one recorded divergence

`savePeers` runs on the job schedule. The reference persists on exit instead, via
`atexit` and the SIGINT/SIGTERM handlers. That suits a daemon stopped politely; this port's primary
consumer is an iOS app, terminated without notice and unable to run an exit handler at all.
`LXMRouter.Job` gains `additionReason`, and a test requires every scheduled routine the reference
lacks to declare why it is there.

## [1.3.0] - paper messages encrypted, delivery gated on proof

**Requires ReticulumSwift 1.8.0.** Proof-gated delivery needs link-packet receipts, which do
not exist before it.

**BREAKING.** Two API changes and one wire-format change, all deliberate:

- `LXMessage.fromURI(_:)` is now `fromURI(_:destination:)`. There is no key-less form, because
  the payload after the destination hash is ciphertext and can't be decoded without a key.
- `LXMRouter.ingestLXMURI(_:)` returns `Bool` (`@discardableResult`) so a caller can tell a
  delivery from a drop, and throws `noMatchingDeliveryDestination` for a URI addressed
  elsewhere.
- **Existing Swift-produced paper URIs become unreadable.** Python could never read them.

### Fixed

- **Paper messages carried the message in cleartext** (`bugs/026`). Python encrypts the payload
  to the destination identity before base64-encoding it
  (`packed[:16] + destination.encrypt(packed[16:])`, `LXMessage.py:449-451`); this port had no
  paper branch, so `asURI()` and `asQR()` base64-encoded the raw plaintext wire bytes. A
  printed or photographed QR exposed the title, body, fields and sender hash to anyone who read
  it, although paper messages exist to cross channels the sender doesn't control. No Python
  client could ingest one. `pack()` now builds the paper form and throws
  `paperMDUExceeded` past `PAPER_MDU`, where it used to return a URI too large for a QR code.

- **The paper route bypassed every inbound check** (`bugs/026`). `ingestLXMURI` called the
  application callback directly, so ticket ingest, the ignore list, and duplicate suppression
  were all skipped: an ignored sender's paper message was delivered, and the same QR scanned
  twice was delivered twice. It now decrypts with the addressed delivery destination and routes
  through the same seam as every other inbound path, with stamp enforcement waived for paper as
  the reference does (`LXMRouter.py:2489`).

- **A message was reported delivered when `send()` returned** (`bugs/014`), even if the next
  hop then dropped the packet. `.delivered` is now reached only from a validated
  receiver proof (`LXMessage.py:482-483`, `:563-568`), and the timeout path tears the link down
  and returns the message to `.outbound` for another attempt (`:616-621`).

### Changed

- **`.delivered` now dwells in `.sending` until the recipient proves receipt, and a retry after
  a timeout is visible.** This can look like a regression, because the
  checkmark used to appear before anything left the device. `onStateChange` reports every
  transition so an application can show the dwell and the retry.

## [1.2.0] - LXMF 1.1.0 parity: inbound resource tracking and live sync progress

**Requires ReticulumSwift 1.5.0.** The inbound registry keys on the resource
hash reported when a transfer starts, and the sync progress reads a response
size published mid-transfer. Neither exists before 1.5.0. Against an older
ReticulumSwift this package still compiles, but the registry collapses every
concurrent transfer onto one empty key and the transfer size stays nil.

### Added

- **Inbound message-resource tracking.** `inboundCount()`, `inboundResources()`,
  `cancelInbound(resourceHash:)` and `cancelAllInbound()`, plus the periodic reap
  (Python's `JOB_RESOURCE_INTERVAL = 2`). A large message over a slow multi-hop
  path can take minutes; this lets a UI show what is arriving and lets the user
  abort it.
- **`acknowledgeSyncCompletion(resetState:failureState:)`.** Without it a
  finished sync left its byte count and progress in place, and the next sync
  rendered the previous transfer's size until its first progress callback landed.
  A failure state stays visible unless `resetState` is passed, matching Python.

### Fixed

- **Transient-ID caches grew without bound.** `locallyDeliveredTransientIDs` was
  a timestamp-less `Set`, so nothing could expire and the whole set was persisted
  forever. Python has always written a `{id: timestamp}` dict.

  **Storage format change:** the persisted `local_deliveries` file moves from a
  msgpack array to a msgpack map. Upgrading is safe: a legacy array is stamped
  as of migration time, because discarding it would re-deliver
  every message the node has already seen. **Downgrading to 1.1.4 or earlier
  silently wipes the delivered cache and re-delivers everything.**
- **A pruned propagation-node message was re-ingested** the next time any peer
  offered it. Added the missing `locallyProcessedTransientIDs` tombstone.
- **Propagation sync progress was only readable after the sync finished.**
  `propagationTransferSize` was read in the message-get response callback,
  once the transfer had completed. Python attaches `progress_callback=self.message_get_progress`
  to the message-get request and publishes state, progress, and size from there.

## [1.1.0] to [1.1.4]

Released without changelog entries; see the GitHub releases for those tags.

## [1.0.0] - initial public release

First public release of LXMFSwift, a Swift port of
[LXMF](https://github.com/markqvist/LXMF) (the Lightweight Extensible Message
Format), wire-compatible with the Python reference (LXMF 0.9.9).

### Highlights

- LXMessage: wire-compatible `pack()` / `unpack()`, packed-container format,
  URI encode/decode, compression, transport-encryption determination, QR delivery.
- Stamps and tickets: proof-of-work stamps (`LXStamper`), ticket-based stamps,
  stamp cost enforcement, and the full ticket lifecycle API.
- LXMRouter: delivery routing across opportunistic, direct, and propagated
  methods; announce handling; authentication, priority, and ignore lists;
  outbound queue and message lifecycle (progress / cancel).
- Propagation node: full propagation-node server (peering, sync, offer/get
  protocol) and client-side propagation-node sync.

Covered by 398 unit tests (~77% line coverage). Built on ReticulumSwift 1.0.0.
