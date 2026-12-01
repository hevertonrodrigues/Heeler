import Foundation
import Testing

@testable import Heeler

@MainActor
@Suite("Terminal control settings")
struct ViewOnlyControlTests {
    private func withDefaults(_ body: (UserDefaults) -> Void) throws {
        let suite = "terminal-control-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        body(defaults)
    }

    @Test func manualControlIsTheDefaultAndIsReleasedWhenAnotherViewOpens() throws {
        try withDefaults { defaults in
            let control = ViewOnlyControl(defaults: defaults)
            let first = ConsoleTerminal.ID(hostID: UUID(), paneID: "first")
            let second = ConsoleTerminal.ID(hostID: first.hostID, paneID: "second")

            #expect(!control.autoTakeControl)
            #expect(control.requiresTakeControl(for: first))
            control.take(first)
            #expect(!control.requiresTakeControl(for: first))
            #expect(control.requiresTakeControl(for: second))

            control.didShowLocked(second)
            #expect(control.requiresTakeControl(for: first))
        }
    }

    @Test func automaticControlPersistsAndReturningToManualClearsTheOldTakeover() throws {
        try withDefaults { defaults in
            let control = ViewOnlyControl(defaults: defaults)
            let first = ConsoleTerminal.ID(hostID: UUID(), paneID: "first")
            let second = ConsoleTerminal.ID(hostID: first.hostID, paneID: "second")
            control.take(first)
            control.setAutoTakeControl(true)

            let reopened = ViewOnlyControl(defaults: defaults)
            #expect(reopened.autoTakeControl)
            #expect(!reopened.requiresTakeControl(for: first))
            #expect(!reopened.requiresTakeControl(for: second))

            control.take(second)
            control.setAutoTakeControl(false)
            #expect(control.requiresTakeControl(for: first))
            #expect(control.requiresTakeControl(for: second))
            #expect(!ViewOnlyControl(defaults: defaults).autoTakeControl)
        }
    }
}
