# Usage

Send and receive messages, use propagation nodes, and control spam.

The [README](https://github.com/SullivanPrell/LXMFSwift#get-started) has a complete
first example. This guide covers the rest.

## The router

`LXMRouter` is the entry point. Construct it with your `Transport`, then
`register` one or more identities to get delivery destinations:

```swift
let router = LXMRouter(transport: stack.transport)
let address = try router.register(identity: identity, transport: stack.transport,
                                  displayName: "Alice")
router.onMessageReceived = { message in print(message.contentAsString ?? "") }
```

To advertise that you're reachable, announce your delivery destination so peers
can find a path and your display name / stamp cost:

```swift
try router.announce(destinationHash: address.hash)
```

## Delivery methods

`LXMessage.desiredMethod` selects how a message travels:

| Method | Behavior |
|--------|----------|
| `.opportunistic` | Single encrypted packet, no link. Best for short messages when a path is known. |
| `.direct` | Establish a Reticulum `Link` to the recipient and deliver reliably (supports larger payloads and attachments). |
| `.propagated` | Hand the message to a propagation node for store-and-forward; the recipient picks it up later. Requires an outbound propagation node. |

A message with no `desiredMethod` goes direct. An opportunistic message that's too
large for one packet also goes direct.

## Propagation nodes

To deliver while the recipient is offline, point the router at a propagation node
and send with `.propagated`. To fetch messages parked for you:

```swift
router.setOutboundPropagationNode(nodeHash)
router.requestMessagesFromPropagationNode(identity: identity)
```

LXMFSwift can also act as a propagation node. Call
``LXMRouter/enablePropagation(storagePath:)`` so the router peers with other nodes
and serves stored messages.

## Stamps and tickets

LXMF uses proof-of-work stamps to deter spam. A destination can advertise an
inbound stamp cost; senders must spend that cost (CPU work) unless they hold a
ticket, a token the recipient issued that lets a sender skip the PoW.

```swift
// Ask senders to this address to spend a cost of 8.
router.setInboundStampCost(destinationHash: address.hash, stampCost: 8)

// Issue a ticket to a peer.
let issued = router.generateTicket(destinationHash: peerHash)

// Store a ticket a peer issued to you.
router.rememberTicket(destinationHash: peerHash, expiry: expiry, ticket: ticket)
```

`send` returns before the stamp exists. The router generates it on a background thread, then
queues the message for delivery. A message you pack yourself carries no stamp unless you set
`deferStamp` to `false` first.

Enforcement is configurable (`enforceStamps()` / `ignoreStamps()`), as are
priority and ignore lists (`prioritise`, `ignoreDestination`, …).

## Run a propagation node

```swift
try router.enablePropagation(storagePath: storageURL.path)

// Take syncs from these nodes only. Clients can still upload messages.
router.setStaticPeers([trustedNodeHash])
router.fromStaticOnly = true

// Let an operator run `lxmd --status`, `--sync` and `--break` against this node.
router.allowControl(identityHash: operatorIdentity.hash)
```

`compileStats()` returns the statistics `lxmd --status` prints.

## Messages on disk

A message store or inbox survives across launches by serializing each `LXMessage` to a
packed container and restoring it:

```swift
if let url = try message.writeToDirectory(messageStoreURL) {
    let restored = try LXMessage.unpackFromFile(FileHandle(forReadingFrom: url))
}
```

## Fields and rich content

Beyond `content` and `title`, messages carry typed fields (the `Field` enum):
attachments, audio (Codec2 / Opus modes), images, renderer hints
(plain / Micron / Markdown / BBCode), reactions, and more. Set them via the
`fields: [Int: Any]` parameter on `LXMessage.init`.

## Interop

LXMFSwift's messages are byte-compatible with Python LXMF, so they
interoperate with Sideband, NomadNet, and any LXMF node. For testing against a
Python node, see ReticulumSwift's
[interoperability guide](https://github.com/SullivanPrell/ReticulumSwift/blob/main/Sources/ReticulumSwift/ReticulumSwift.docc/Interoperability.md).
