import Foundation
import Testing

/// Preferences suites for tests, which leave no file behind.
///
/// A suite with a plain name is a file in the user's preferences, and the system writes it: up to
/// ten seconds after a change, even once the process has ended. A test can't clean that up at its
/// end. `removePersistentDomain(forName:)` leaves an empty file, and a file that's deleted comes
/// back. A suite named by an absolute path is written to that path instead, at once.
///
/// CI fails when a test leaves a suite behind (`scripts/check-test-leftovers.sh`).
nonisolated enum ScratchSuite {
  /// The name of a new, empty suite, for `SharedValue(appGroup:key:)` or
  /// `UserDefaults(suiteName:)`.
  ///
  /// The suites of a test process share a temporary folder, which is deleted when the process
  /// exits. A process that crashes or is killed leaves the folder to the system, which clears
  /// temporary files.
  static func name() -> String {
    folder.appendingPathComponent(UUID().uuidString).path
  }

  private static let folder: URL = {
    atexit { try? FileManager.default.removeItem(at: ScratchSuite.folder) }
    return FileManager.default.temporaryDirectory
      .appendingPathComponent("SalahWidgetsTests-\(UUID().uuidString)", isDirectory: true)
  }()
}

/// For tests of code that names its preferences suite itself, as the documentation's examples do:
/// removes that suite, with its file, before the first of them and after the last.
///
/// The tests share the suite, so they also need `.serialized`. They empty what they stored, and
/// leave the file to this trait: a test that deleted it would only have the next one bring it back.
/// A process that crashes or is killed between them leaves the file until they run again.
nonisolated struct FixedSuite: SuiteTrait, TestScoping {
  let name: String

  func provideScope(
    for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
  ) async throws {
    remove()
    defer { remove() }
    try await function()
  }

  private func remove() {
    UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
    #if os(macOS)
      // `defaults` has the system write the emptied suite now, so that it doesn't later. It also
      // reports that there's no such suite, which is fine.
      let defaults = Process()
      defaults.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
      defaults.arguments = ["delete", name]
      defaults.standardError = FileHandle.nullDevice
      guard (try? defaults.run()) != nil else { return }
      defaults.waitUntilExit()
      try? FileManager.default.removeItem(
        at: URL.libraryDirectory.appendingPathComponent("Preferences/\(name).plist"))
    #endif
  }
}

nonisolated extension Trait where Self == FixedSuite {
  /// Removes the preferences suite `name` before and after the tests.
  static func fixedSuite(_ name: String) -> Self {
    FixedSuite(name: name)
  }
}
