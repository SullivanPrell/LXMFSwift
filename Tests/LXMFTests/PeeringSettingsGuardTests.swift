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

/// Every peering key the configuration template documents is accounted for.
///
/// LXMFSwift parses no configuration file: `LXMDConfig` is constants and a template string. So each
/// peering key in the template must either name a router setting that exists, or record why the
/// port doesn't implement it. A key that does neither fails.
final class PeeringSettingsGuardTests: XCTestCase {

  func testEveryPeeringKeyTheTemplateDocumentsIsAccountedFor() {
    let documented = Self.peeringKeysIn(LXMDConfig.exampleConfig)
    XCTAssertFalse(
      documented.isEmpty,
      "no peering keys were found in the template — the scanner is broken, which "
        + "would make this guard pass by finding nothing to check")

    let unaccounted = documented.filter { LXMDConfig.peeringSettings[$0] == nil }
    XCTAssertTrue(
      unaccounted.isEmpty,
      """
      \(unaccounted.sorted()) appear in the configuration this package hands an \
      operator, and are neither backed by a router setting nor recorded as \
      unimplemented. A documented key that nothing reads is worse than one that is \
      not offered: it reads as configured.
      """)
  }

  func testEverySettingTheLedgerNamesExistsOnTheRouter() {
    let router = LXMRouter(transport: Transport.unenforced())
    let properties = Set(Mirror(reflecting: router).children.compactMap(\.label))
    XCTAssertFalse(properties.isEmpty, "reflection found no properties — the check is vacuous")

    for (key, backing) in LXMDConfig.peeringSettings {
      guard case .setting(let name) = backing else { continue }
      // `Mirror` reports stored properties. An encapsulated setting is stored as `unsafeName`
      // behind a lock-taking accessor named `name`, and a `@Locked` one as `_name`, so all three
      // spellings are the same setting. A renamed or deleted setting matches none of them and
      // fails.
      let stored = "unsafe" + name.prefix(1).uppercased() + name.dropFirst()
      XCTAssertTrue(
        properties.contains(name) || properties.contains(stored) || properties.contains("_" + name),
        """
        the ledger says `\(key)` is backed by `LXMRouter.\(name)`, and the \
        router has neither that property nor its `\(stored)` backing store — \
        the setting was renamed or removed and the key silently stopped being \
        read.
        """)
    }
  }

  func testTheLedgerDoesNotClaimKeysTheTemplateDoesNotDocument() {
    let documented = Self.peeringKeysIn(LXMDConfig.exampleConfig)
    let stale = LXMDConfig.peeringSettings.keys.filter { !documented.contains($0) }
    XCTAssertTrue(
      stale.isEmpty,
      """
      \(stale.sorted()) are accounted for but no longer appear in the template. \
      A ledger that outlives its keys stops being a record of what an operator can \
      set.
      """)
  }

  // MARK: - Scanner

  /// Peering-related keys in the template's `[propagation]` section, commented or not.
  ///
  /// The template comments out its optional keys. A commented key is still shown to the operator,
  /// so it counts.
  private static func peeringKeysIn(_ template: String) -> Set<String> {
    // Keys whose subject is peering. Deliberately a list rather than "every key in the
    // section": the section also carries storage limits and stamp costs, which are not this
    // capability's and are backed elsewhere.
    let peering: Set<String> = [
      "autopeer", "autopeer_maxdepth", "max_peers", "static_peers",
      "from_static_only", "peering_cost", "remote_peering_cost_max",
    ]

    var found: Set<String> = []
    var inPropagationSection = false
    for rawLine in template.split(separator: "\n", omittingEmptySubsequences: false) {
      var line = rawLine.trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("[") {
        inPropagationSection = line == "[propagation]"
        continue
      }
      guard inPropagationSection else { continue }
      if line.hasPrefix("#") {
        line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
      }
      guard let separator = line.firstIndex(of: "=") else { continue }
      let key = String(line[line.startIndex..<separator]).trimmingCharacters(in: .whitespaces)
      if peering.contains(key) { found.insert(key) }
    }
    return found
  }
}
