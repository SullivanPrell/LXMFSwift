# ``LXMF``

Encrypted messages over Reticulum, delivered now or held until the recipient is back.

## Overview

LXMF is a Swift translation of Python
[LXMF](https://github.com/markqvist/LXMF). ``LXMessage`` is one message, and
``LXMRouter`` sends, receives and stores them on a started ReticulumSwift stack.

To use the package, start with <doc:Usage>. To change it, start with
<doc:Architecture>.

## Topics

### Guides

- <doc:Usage>
- <doc:Architecture>

### Messages

- ``LXMessage``
- ``Field``
- ``RendererMode``
- ``AudioMode``

### Delivery

- ``LXMRouter``
- ``LXMRouterError``
- ``PropagationTransferState``
- ``LXStamper``

### Propagation nodes

- ``LXMPeer``
- ``PropagationEntry``
- ``LXMSyncStrategy``
- ``LXMDConfig``
