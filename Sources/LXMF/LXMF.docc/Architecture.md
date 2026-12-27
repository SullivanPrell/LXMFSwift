# Architecture

How the package is organized, and where to make a change.

## Source map

| File in `Sources/LXMF` | Contents |
|------|----------|
| `LXMF.swift` | Field numbers, renderer and audio modes, announce app data |
| `LXMessage.swift` | ``LXMessage``: packing, signing, files, URIs, and QR codes |
| `LXStamper.swift` | ``LXStamper``: proof-of-work stamps |
| `LXMRouter.swift` | ``LXMRouter``: delivery, propagation, and saved state |
| `LXMPeer.swift` | ``LXMPeer``: syncing with one other propagation node |
| `PeerSyncContext.swift` | The router state a peer needs for one sync pass |
| `Handlers.swift` | Announce handlers for delivery and propagation destinations |
| `Utilities/LXMDConfig.swift` | ``LXMDConfig``: the `lxmd` config file format |
| `DeprecatedNames.swift` | Old names that forward to the current ones |

`LXMRouter.swift` is long. Its `MARK` comments divide it, so jump between them
from the Xcode jump bar.

## How a message travels

1. ``LXMRouter/send(_:)`` packs the message and queues it. A message that needs a
   stamp waits in a second queue until a background thread makes one.
2. ``LXMRouter/processOutbound()`` runs on every send and on a 4-second timer. It tries
   each queued message by its method: opportunistic, direct, or propagated.
3. A delivery proof, or the propagation node's proof for a propagated message,
   moves the message to its final state. A message that runs out of attempts fails.
4. On the receiving side, every message passes through `finalizeInboundDelivery`. It
   checks the stamp and the ignore list, drops duplicates, and calls
   ``LXMRouter/onMessageReceived``.

## Threads and locks

Link, resource, and announce callbacks arrive on ReticulumSwift's threads. The
router guards its tables with `lock`, and each ``LXMPeer`` guards its own state
with `peerLock`.

- Never hold both locks at once.
- Don't call a callback while you hold a lock.
- A name that starts with `unsafe` is only for code that already holds the lock.

`SharedStateEncapsulationGuardTests` checks the source for the last rule.

## Mapping to Python

Python's `snake_case` names become `camelCase`. Doc comments cite the Python line
they translate.

| Swift | Python `LXMF` |
|-------|---------------|
| ``LXMessage`` | `LXMessage.py` |
| ``LXMRouter`` | `LXMRouter.py` |
| ``LXMPeer`` | `LXMPeer.py` |
| ``LXStamper`` | `LXStamper.py` |
| ``LXMDConfig`` | `Utilities/lxmd.py` |

## Common changes

| To | Change | Test in |
|----|--------|---------|
| Add a message field | ``Field`` in `LXMF.swift` | `LXMFFieldConstantsTests` |
| Change the packed format | ``LXMessage/pack()`` | `LXMessageTests` |
| Change retries or timing | The attempt scheduling section of ``LXMRouter`` | `DeliveryAttemptSchedulingTests` |
| Change stamp checks | ``LXStamper`` and the inbound delivery gate | `LXMRouterStampTests` |
| Change node-to-node sync | ``LXMPeer`` | `PeerOutboundSyncTests` |
| Change what an announce says | `LXMF.swift` and `Handlers.swift` | `HandlersTests` |
