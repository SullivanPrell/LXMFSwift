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
import XCTest

@testable import LXMF

/// The one write a consumer of `LXMPeer` can make.
///
/// Python's consumers assign to router or peer state once from outside the owning class. NomadNet's
/// "sync selected peer now" makes a peer eligible to sync at once:
///
/// ```python
/// # nomadnet/nomadnet/ui/textui/Network.py:1810-1822
/// if time.time() > peer.last_sync_attempt + sync_grace:
///     peer.next_sync_attempt = time.time() - 1
///     threading.Thread(target=lambda: peer.sync(), daemon=True).start()
/// ```
///
/// `LXMPeer` offers that as `requestImmediateSync()` instead of a settable property. These tests
/// pin its behavior to Python's line, including what it must not do.
final class ConsumerWriteParityTests: XCTestCase {

  private func makePeer() -> LXMPeer {
    LXMPeer(
      router: LXMRouter(transport: Transport.unenforced()),
      destinationHash: Data(repeating: 0xAA, count: LXMessage.destinationLength))
  }

  /// A peer that has just backed off isn't eligible to sync.
  ///
  /// NomadNet makes it eligible by moving
  /// the deadline one second into the past (`Network.py:1818`).
  func testAPeerCanBeMadeEligibleToSyncImmediately() {
    let peer = makePeer()
    let now = Date().timeIntervalSince1970

    // A peer mid-backoff: the sync gate is `now > nextSyncAttempt` (`LXMPeer.sync()`).
    peer.seedSyncState(nextSyncAttempt: now + 600, syncBackoff: 60)
    XCTAssertGreaterThan(
      peer.nextSyncAttempt, now,
      "precondition: this peer is not yet eligible to sync")

    peer.requestImmediateSync()

    XCTAssertLessThan(
      peer.nextSyncAttempt, Date().timeIntervalSince1970,
      """
      the peer is still not eligible to sync. NomadNet's "sync now" action \
      cannot be ported without this: it is the one consumer-side write in \
      Python's entire LXMF surface (`Network.py:1818`).
      """)
  }

  /// The limit of what it does, pinned so nobody makes it "more helpful" later.
  ///
  /// Python's line sets `next_sync_attempt` and nothing else. The accumulated backoff stays,
  /// because a manual sync is a one-off nudge and not a declaration that the peer is healthy,
  /// if this attempt fails too, `sync()` resumes stepping the backoff from where it was. Only a
  /// peer announce clears it (`LXMRouter.py:2017-2018`, Swift `clearSyncBackoff()`).
  func testRequestingAnImmediateSyncDoesNotClearTheAccumulatedBackoff() {
    let peer = makePeer()
    peer.seedSyncState(nextSyncAttempt: Date().timeIntervalSince1970 + 600, syncBackoff: 60)

    peer.requestImmediateSync()

    XCTAssertEqual(
      peer.syncBackoff, 60, accuracy: 0.001,
      """
      the backoff was reset. Python's "sync now" does not touch it \
      (`Network.py:1818` assigns one field), so a peer that keeps failing would \
      here be retried at the base interval forever instead of backing off.
      """)
  }

  /// The read half of Python's idiom must work too.
  ///
  /// NomadNet gates the action on `time.time() > peer.last_sync_attempt + sync_grace`, so a port of
  /// `Network.py` needs to read this property.
  func testTheGraceCheckPythonGatesTheActionOnIsStillReadable() {
    let peer = makePeer()
    let syncGrace: TimeInterval = 10
    let now = Date().timeIntervalSince1970

    peer.seedSyncState(lastSyncAttempt: now)
    XCTAssertFalse(
      now > peer.lastSyncAttempt + syncGrace,
      "a peer that just attempted a sync is inside the grace window")

    peer.seedSyncState(lastSyncAttempt: now - (syncGrace + 1))
    XCTAssertTrue(
      Date().timeIntervalSince1970 > peer.lastSyncAttempt + syncGrace,
      "the grace window has passed and the action should be offered")
  }
}
