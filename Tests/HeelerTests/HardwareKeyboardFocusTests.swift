import Foundation
import Testing

@testable import Heeler

/// With a hardware keyboard attached an Agent opens ready to type, where on
/// touch it opens with the keyboard down (#646). `GCKeyboard.coalesced` is
/// never nil on the Simulator, so each test says whether one is attached.
@MainActor
@Suite("Hardware keyboard focus", .serialized)
struct HardwareKeyboardFocusTests {
    // MARK: The rule

    @Test func anAttachedKeyboardOpensAgentsFocusedUntilTheKeyboardIsPutAway() {
        #expect(!TerminalKeyboardHandoff().opensFocused)

        let keyboard = AttachedKeyboard(isAttached: false)
        let handoff = TerminalKeyboardHandoff(hardwareKeyboard: HardwareKeyboard { keyboard.isAttached })
        #expect(!handoff.opensFocused)
        keyboard.isAttached = true
        #expect(handoff.opensFocused)

        handoff.keyboardWasPutAway()
        #expect(!handoff.opensFocused)
        // Raised again, or a keyboard just connected.
        handoff.keyboardCameUp()
        #expect(handoff.opensFocused)
    }

    @Test func takingControlArmsOnlyAnAttachedKeyboard() {
        let keyboard = AttachedKeyboard(isAttached: false)
        let handoff = TerminalKeyboardHandoff(hardwareKeyboard: HardwareKeyboard { keyboard.isAttached })
        let agent = ConsoleAgent.ID(hostID: UUID(), paneID: "pane")
        handoff.keyboardWasPutAway()

        handoff.armForHardwareKeyboard(for: agent)
        handoff.armShellTerminalForHardwareKeyboard()
        #expect(!handoff.consume(agent))
        #expect(!handoff.claimShellTerminalOpeningFocus())

        keyboard.isAttached = true
        #expect(!handoff.opensFocused)
        handoff.armForHardwareKeyboard(for: agent)
        #expect(handoff.mode(for: agent) == .text)
        #expect(handoff.consume(agent))
        #expect(!handoff.consume(agent))
        handoff.armShellTerminalForHardwareKeyboard()
        #expect(handoff.claimShellTerminalOpeningFocus())
        #expect(!handoff.claimShellTerminalOpeningFocus())
    }

    @Test func aShellCanClaimAnAttachedKeyboardOnEntry() {
        let keyboard = AttachedKeyboard(isAttached: true)
        let handoff = TerminalKeyboardHandoff(hardwareKeyboard: HardwareKeyboard { keyboard.isAttached })
        #expect(handoff.claimShellTerminalOpeningFocus())
        handoff.isCovered = { true }
        #expect(!handoff.claimShellTerminalOpeningFocus())
        handoff.isCovered = { false }
        handoff.keyboardWasPutAway()
        #expect(!handoff.claimShellTerminalOpeningFocus())

        keyboard.isAttached = false
        handoff.armShellTerminal()
        #expect(handoff.claimShellTerminalOpeningFocus())
        #expect(!handoff.claimShellTerminalOpeningFocus())
    }

    /// An Agent's screen rebuilt under a sheet leaves the keys with the
    /// sheet, where the user is typing.
    @Test func aSheetOverTheAgentKeepsTheKeyboard() {
        let handoff = TerminalKeyboardHandoff(hardwareKeyboard: HardwareKeyboard { true })
        handoff.isCovered = { true }
        #expect(!handoff.opensFocused)
        handoff.isCovered = { false }
        #expect(handoff.opensFocused)
    }
}

@MainActor
private final class AttachedKeyboard {
    var isAttached: Bool

    init(isAttached: Bool) {
        self.isAttached = isAttached
    }
}
