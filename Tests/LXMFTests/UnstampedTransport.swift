//===----------------------------------------------------------------------===//
// Copyright (c) 2026 LXMFSwift contributors.
//
// Licensed under the Reticulum License. See LICENSE in the repository root for
// the full license text, and NOTICE for attribution of the upstream project
// this file is derived from.
//
// SPDX-License-Identifier: LicenseRef-Reticulum
//===----------------------------------------------------------------------===//

import ReticulumSwift

extension Transport {
  /// A transport that sends its own announces and path requests unstamped and synchronously.
  ///
  /// RNS 1.6.1 stamps both by default (`Transport.py:194-195`), which grinds a stamp on a
  /// background queue before the packet leaves. Tests about routing and delivery rather than
  /// stamps use this transport so their announces and path requests go out before the next line
  /// runs.
  static func unstamped() -> Transport {
    let transport = Transport.unenforced()
    transport.stamps.stampDestinations = false
    transport.stamps.stampPRs = false
    return transport
  }

  /// A transport on RNS 1.6.1's stamp defaults.
  ///
  /// RNS 1.6.2 enforces announce, path-request and
  /// link-request stamps and stamps every link request (`Transport.py:192-197`); LXMF tests
  /// feed hand-built and unstamped announces, and are about delivery rather than enforcement.
  static func unenforced() -> Transport {
    let transport = Transport()
    transport.stamps.enforced = false
    transport.stamps.lrEnforced = false
    transport.stamps.alwaysStampLRs = false
    return transport
  }
}
