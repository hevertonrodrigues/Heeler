import SwiftUI

/// A watch-only live terminal for one Dashboard cell: an observe Attach
/// (`takeover: false`, `viewer: .observe`) that never types, scrolls or sizes
/// the remote Pane.
///
/// Where the remote grid is known (tmux and herdr-core report it), the
/// terminal lays out on a fixed canvas exactly that many columns and rows at
/// the user's font size, and the cell only scales the picture. Resizing a cell
/// is then a zoom: the terminal never reflows, so the Pane looks as it does on
/// the machine. The canvas follows the remote Pane when that one resizes.
struct DashboardLiveTerminal: View {
    /// How the fixed canvas meets the space it is given.
    enum Fit {
        /// Whole Pane visible, centered: a Dashboard cell.
        case whole
        /// Full width; a taller Pane shows its bottom, a shorter one sits
        /// centered with the rest left dark: the full-screen viewer.
        case widthFromBottom
    }

    var fit: Fit = .whole
    let terminal: TerminalSettings
    let powerSettings: PowerModeSettings
    let remoteColumns: Int?
    let remoteRows: Int?
    /// Recreates the Attach; a `retry()` would come back interactive.
    let onReconnect: () -> Void

    private let makeStore: () -> AttachTerminalStore
    /// A locked detail's state from `ViewOnlyPool`, which outlives this view
    /// so going back to it is instant; nil keeps it here, for a cell.
    private let pooled: LiveTerminalState?
    @State private var ownState = LiveTerminalState()
    @State private var visibilityOwner = UUID()
    @State private var isPresented = false
    @Environment(\.scenePhase) private var scenePhase
    private var state: LiveTerminalState { pooled ?? ownState }
    @Environment(\.themeAppearance) private var themeAppearance

    private struct GridSize: Equatable {
        let columns: Int
        let rows: Int
    }

    /// Upscaling past this blurs; a cell larger than the Pane leaves margins.
    private static let maximumScale: CGFloat = 1.5

    init(
        terminal: TerminalSettings, powerSettings: PowerModeSettings, remoteColumns: Int?, remoteRows: Int?,
        fit: Fit = .whole, pooled: LiveTerminalState? = nil,
        onReconnect: @escaping () -> Void, makeStore: @escaping () -> AttachTerminalStore
    ) {
        self.pooled = pooled
        self.fit = fit
        self.terminal = terminal
        self.powerSettings = powerSettings
        self.remoteColumns = remoteColumns
        self.remoteRows = remoteRows
        self.onReconnect = onReconnect
        self.makeStore = makeStore
    }

    private var remoteGrid: GridSize? {
        guard let remoteColumns, let remoteRows, remoteColumns > 0, remoteRows > 0 else { return nil }
        return GridSize(columns: remoteColumns, rows: remoteRows)
    }

    var body: some View {
        GeometryReader { proxy in
            if let store = state.store {
                if let remoteGrid {
                    let canvas = state.canvas ?? estimatedCanvas(for: remoteGrid)
                    let scale =
                        switch fit {
                        case .whole:
                            min(proxy.size.width / canvas.width, proxy.size.height / canvas.height, Self.maximumScale)
                        case .widthFromBottom:
                            proxy.size.width / canvas.width
                        }
                    let drawn = CGSize(width: canvas.width * scale, height: canvas.height * scale)
                    screen(store)
                        .id(state.storeGeneration)
                        .frame(width: canvas.width, height: canvas.height)
                        .scaleEffect(scale, anchor: .topLeading)
                        .frame(width: drawn.width, height: drawn.height, alignment: .topLeading)
                        .frame(
                            width: proxy.size.width, height: proxy.size.height,
                            alignment: fit == .widthFromBottom && drawn.height > proxy.size.height ? .bottom : .center)
                } else {
                    screen(store)
                        .id(state.storeGeneration)
                }
            }
        }
        .clipped()
        .allowsHitTesting(false)
        .overlay { statusOverlay }
        .onAppear {
            isPresented = true
            updateVisibility()
        }
        .onChange(of: remoteGrid) { _, _ in
            updateVisibility()
        }
        .onChange(of: powerSettings.mode) { _, _ in
            updateVisibility()
        }
        .onChange(of: scenePhase) { _, _ in
            updateVisibility()
        }
        .onDisappear {
            isPresented = false
            updateVisibility()
        }
    }

    private func updateVisibility() {
        // An inactive iPad window can still be visible beside another app.
        // Each mounted consumer has its own owner: hiding one window must
        // not stop an observer another window is still using.
        // Performance preserves the original eager startup, including a
        // mounted view whose scene has not reported foreground activity yet.
        let visible = isPresented && (powerSettings.mode == .performance || scenePhase != .background)
        state.setVisible(
            visible, owner: visibilityOwner,
            retainWhenHidden: powerSettings.mode == .performance && (pooled != nil || isPresented),
            grid: remoteGrid.map { "\($0.columns)x\($0.rows)" }, makeStore: makeStore)
    }

    private func screen(_ store: AttachTerminalStore) -> TerminalScreenView {
        var screen = TerminalScreenView(feed: store.feed)
        screen.retention = state.retention
        screen.onSizeChanged = { cols, rows in
            fit(reportedColumns: cols, reportedRows: rows)
            store.viewDidResize(cols: cols, rows: rows)
        }
        screen.isLocalInputEnabled = false
        screen.isRemoteScrollEnabled = false
        screen.theme = terminal.themes.terminalTheme(for: themeAppearance)
        screen.displayColors = terminal.themes.colors(for: themeAppearance)
        screen.fontSize = remoteGrid == nil ? max(terminal.zoom.fontSize * 0.7, 4) : terminal.zoom.fontSize
        screen.fontFamily = terminal.fonts.familyName
        return screen
    }

    /// A first guess before the terminal reports: about 7 × 16 points a cell.
    /// Canvases that held a grid exactly, per font: a Pane opened again, or
    /// one the same size, lays out once instead of converging over passes.
    @MainActor private static var fittedCanvases: [String: CGSize] = [:]
    /// Points per cell, per font, from the last fit: a close first guess for
    /// any other grid.
    @MainActor private static var cellSizes: [String: CGSize] = [:]

    private var fontKey: String { "\(terminal.fonts.familyName ?? "-")|\(terminal.zoom.fontSize)" }

    private func estimatedCanvas(for grid: GridSize) -> CGSize {
        if let fitted = Self.fittedCanvases["\(fontKey)|\(grid.columns)x\(grid.rows)"] { return fitted }
        if let cell = Self.cellSizes[fontKey] {
            return CGSize(
                width: (CGFloat(grid.columns) * cell.width).rounded(.up) + 8,
                height: (CGFloat(grid.rows) * cell.height).rounded(.up) + 8)
        }
        return Self.firstGuess(for: grid)
    }

    private static func firstGuess(for grid: GridSize) -> CGSize {
        CGSize(width: CGFloat(grid.columns) * 7 + 8, height: CGFloat(grid.rows) * 16 + 8)
    }

    /// Each report says how many cells the current canvas holds, so it says
    /// how much wider or taller the canvas must be for the remote grid. A few
    /// passes absorb the terminal's padding and rounding.
    private func fit(reportedColumns: Int, reportedRows: Int) {
        guard let remoteGrid, reportedColumns > 0, reportedRows > 0, state.fitPasses < 6 else { return }
        let current = state.canvas ?? estimatedCanvas(for: remoteGrid)
        if reportedColumns == remoteGrid.columns, reportedRows == remoteGrid.rows {
            Self.fittedCanvases["\(fontKey)|\(remoteGrid.columns)x\(remoteGrid.rows)"] = current
            Self.cellSizes[fontKey] = CGSize(
                width: current.width / CGFloat(reportedColumns), height: current.height / CGFloat(reportedRows))
            return
        }
        let cellWidth = current.width / CGFloat(reportedColumns)
        let cellHeight = current.height / CGFloat(reportedRows)
        let next = CGSize(
            width: (current.width + CGFloat(remoteGrid.columns - reportedColumns) * cellWidth).rounded(.up),
            height: (current.height + CGFloat(remoteGrid.rows - reportedRows) * cellHeight).rounded(.up))
        guard next != current else { return }
        state.fitPasses += 1
        state.canvas = next
    }

    @ViewBuilder
    private var statusOverlay: some View {
        if state.isAtCapacity {
            DashboardTileMessage(text: String(localized: "Close another live viewer to preview this terminal."), showsProgress: false) {
                Button("Retry", systemImage: "arrow.clockwise", action: onReconnect)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        } else {
            switch state.store?.status ?? .waitingForSize {
            case .waitingForSize, .connecting:
                DashboardTileMessage(text: String(localized: "Connecting…"), showsProgress: true)
            case .reconnecting, .restarting:
                DashboardTileMessage(text: String(localized: "Reconnecting…"), showsProgress: true)
            case .finished:
                DashboardTileMessage(text: String(localized: "The program exited."), showsProgress: false)
            case .ended(let message):
                DashboardTileMessage(text: message, showsProgress: false) {
                    Button("Reconnect", systemImage: "arrow.clockwise", action: onReconnect)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            case .live, .stopped:
                EmptyView()
            }
        }
    }
}

/// A Pane's screen read on a timer, for a cell that cannot hold a live
/// Attach: a Herdr TUI Host (whose attach would take the Pane over and resize
/// it) or a Host already at its live-terminal budget.
struct DashboardSnapshotTerminal: View {
    let console: ConsoleStore
    let hostID: Host.ID
    let paneID: String
    let isAgent: Bool
    let note: String

    @State private var lines: [String] = []
    @State private var failure: String?
    @Environment(\.scenePhase) private var scenePhase

    private struct RefreshID: Equatable {
        let hostID: Host.ID
        let paneID: String
        let mode: AppPowerMode
        let paused: Bool
    }

    private var refreshID: RefreshID {
        RefreshID(
            hostID: hostID, paneID: paneID, mode: console.powerSettings.mode,
            paused: console.powerSettings.mode == .batteryEconomy && scenePhase == .background)
    }

    var body: some View {
        GeometryReader { proxy in
            let fontSize = max(min(proxy.size.width / 70, 11), 6)
            VStack(alignment: .leading, spacing: 0) {
                Spacer(minLength: 0)
                ForEach(Array(lines.suffix(Int(proxy.size.height / (fontSize * 1.25))).enumerated()), id: \.offset) {
                    Text(verbatim: $0.element.isEmpty ? " " : $0.element)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .font(.system(size: fontSize, design: .monospaced))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .padding(6)
        }
        .overlay(alignment: .topTrailing) {
            Text(note)
                .font(.caption2)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.thinMaterial, in: Capsule())
                .padding(6)
        }
        .overlay {
            if lines.isEmpty {
                DashboardTileMessage(
                    text: failure ?? (isAgent ? String(localized: "Reading…") : String(localized: "No preview for this Terminal")),
                    showsProgress: failure == nil && isAgent)
            }
        }
        .task(id: refreshID) {
            let refresh = refreshID
            guard isAgent, !refresh.paused else { return }
            while !Task.isCancelled {
                do {
                    let screen = try await console.readAgentScreen(paneID, on: hostID)
                    try Task.checkCancellation()
                    lines = screen.rows.map(\.text)
                    failure = nil
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    failure = error.localizedDescription
                }
                do {
                    try await Task.sleep(for: refresh.mode.dashboardPreviewInterval)
                } catch {
                    return
                }
            }
        }
    }
}

struct DashboardTileMessage<Action: View>: View {
    let text: String
    let showsProgress: Bool
    @ViewBuilder let action: () -> Action

    init(text: String, showsProgress: Bool, @ViewBuilder action: @escaping () -> Action) {
        self.text = text
        self.showsProgress = showsProgress
        self.action = action
    }

    var body: some View {
        VStack(spacing: 8) {
            if showsProgress { ProgressView() }
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            action()
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background.opacity(0.6))
    }
}

extension DashboardTileMessage where Action == EmptyView {
    init(text: String, showsProgress: Bool) {
        self.init(text: text, showsProgress: showsProgress) { EmptyView() }
    }
}

/// The preferred way to open a terminal and the pane currently under manual control.
/// Shared across the Console's windows and remembered across launches.
@MainActor
@Observable
final class ViewOnlyControl {
    private static let defaultsKey = "terminal.auto-take-control"

    @ObservationIgnored private let defaults: UserDefaults
    private(set) var autoTakeControl: Bool
    private var controlled: ConsoleTerminal.ID?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        autoTakeControl = defaults.bool(forKey: Self.defaultsKey)
    }

    func setAutoTakeControl(_ enabled: Bool) {
        guard enabled != autoTakeControl else { return }
        controlled = nil
        autoTakeControl = enabled
        defaults.set(enabled, forKey: Self.defaultsKey)
    }

    func take(_ id: ConsoleTerminal.ID) {
        if !autoTakeControl { controlled = id }
    }

    func requiresTakeControl(for id: ConsoleTerminal.ID) -> Bool {
        !autoTakeControl && controlled != id
    }

    /// A locked view of `id` is on screen: whatever was controlled before
    /// is left behind.
    func didShowLocked(_ id: ConsoleTerminal.ID) {
        // Assigning notifies even when nothing changes, which would rebuild
        // every detail that reads it.
        if controlled != nil, controlled != id { controlled = nil }
    }

    /// Hosts whose Attach can watch without taking the Pane: herdr-core and
    /// tmux. A Herdr TUI attach would take it over anyway.
    func locks(_ id: ConsoleTerminal.ID, in console: ConsoleStore) -> Bool {
        requiresTakeControl(for: id)
            && (console.coreProjection(on: id.hostID) != nil || console.tmuxProjection(on: id.hostID) != nil)
    }
}

/// An Agent's detail while it is locked. Its own body reads the Console's
/// lists, so their changes rebuild this and not the whole Agent detail.
struct ViewOnlyAgentDetail: View {
    let agent: ConsoleAgent
    let terminal: TerminalSettings
    let console: ConsoleStore
    let onTakeControl: () -> Void

    var body: some View {
        if let pane = console.terminals.first(where: { $0.agentID == agent.id }) {
            ViewOnlyDetail(
                item: pane, agent: console.agents.first { $0.id == agent.id } ?? agent,
                terminal: terminal, console: console, onTakeControl: onTakeControl)
        } else {
            ZStack {
                Color.black
                ProgressView()
            }
            .environment(\.colorScheme, .dark)
        }
    }
}

/// An Agent's or Terminal's detail while it is locked: the Dashboard's
/// watch-only viewer in place, with Take Control.
struct ViewOnlyDetail: View {
    let item: ConsoleTerminal
    let agent: ConsoleAgent?
    let terminal: TerminalSettings
    let console: ConsoleStore
    let onTakeControl: () -> Void
    var onBack: (() -> Void)? = nil
    @Environment(\.detailCrossfade) private var detailCrossfade

    var body: some View {
        // The caller's copy can be from before a resize; the Console's is current.
        let item = console.terminals.first { $0.id == self.item.id } ?? self.item
        DashboardFullScreenView(
            item: item, agent: agent, terminal: terminal, console: console, isLive: true,
            onClose: nil, onTakeControl: {
                onTakeControl()
                console.viewOnlyControl.take(item.id)
            }, onBack: onBack)
            .onAppear {
                console.viewOnlyControl.didShowLocked(item.id)
                // The switch's dissolve waits for the arriving screen to say
                // it is in; without this it sits out its whole fallback.
                detailCrossfade?.contentDidAppear()
            }
    }
}

/// What a live watch-only terminal keeps: its Attach, the surface drawing it,
/// and the canvas fitted to the remote grid.
@MainActor
@Observable
final class LiveTerminalState {
    var store: AttachTerminalStore?
    private(set) var isAtCapacity = false
    @ObservationIgnored let retention = TerminalSurfaceRetention()
    /// The fixed size the terminal lays out at, converging on the remote grid.
    var canvas: CGSize?
    @ObservationIgnored var fitPasses = 0
    /// A fresh Attach after a remote resize gets a fresh surface, which
    /// reports its size and so starts it.
    var storeGeneration = 0
    @ObservationIgnored private var grid: String?
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    private struct VisibleOwner {
        let grid: String?
        let makeStore: () -> AttachTerminalStore
        let revision: UInt64
    }

    @ObservationIgnored private var visibleOwners: [UUID: VisibleOwner] = [:]
    @ObservationIgnored private var visibilityRevision: UInt64 = 0
    @ObservationIgnored private var stoppingStores: [AttachTerminalStore] = []
    @ObservationIgnored private var stopTask: Task<Void, Never>?
    @ObservationIgnored var visibilityDidChange: (() -> Void)?
    @ObservationIgnored var admitObserver: (() -> Bool)?

    var hasVisibleOwners: Bool { !visibleOwners.isEmpty }

    /// A lease belongs to one mounted view. Releasing one consumer must not
    /// end the shared observer while another consumer still owns its stream.
    func setVisible(
        _ visible: Bool, owner: UUID, retainWhenHidden: Bool,
        grid: String?, makeStore: @escaping () -> AttachTerminalStore
    ) {
        if visible {
            visibilityRevision &+= 1
            visibleOwners[owner] = VisibleOwner(grid: grid, makeStore: makeStore, revision: visibilityRevision)
            resumeIfVisible()
            if store != nil { watch(grid, makeStore: makeStore) }
        } else {
            visibleOwners[owner] = nil
            if !hasVisibleOwners, !retainWhenHidden { stop() }
        }
        visibilityDidChange?()
    }

    func stopIfHidden() {
        if !hasVisibleOwners { stop() }
    }

    /// Console transitions can finish after the view's foreground callback.
    /// Recover from a queued suspension without waiting for another scene
    /// change. Only owners still on screen retain a restart factory.
    func resumeIfVisible() {
        guard store == nil, let owner = visibleOwners.values.max(by: { $0.revision < $1.revision }) else { return }
        guard admitObserver?() ?? true else {
            isAtCapacity = true
            return
        }
        isAtCapacity = false
        store = owner.makeStore()
        watch(owner.grid, makeStore: owner.makeStore)
    }

    /// The remote grid now: a change reattaches once it has held still.
    func watch(_ grid: String?, makeStore: @escaping () -> AttachTerminalStore) {
        guard grid != self.grid else { return }
        let isFirst = self.grid == nil
        self.grid = grid
        guard !isFirst else { return }
        fitPasses = 0
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled, let previous = self.store else { return }
            self.store = makeStore()
            self.storeGeneration += 1
            self.settleTask = nil
            self.enqueueStop(previous)
        }
    }

    func stop() {
        isAtCapacity = false
        settleTask?.cancel()
        settleTask = nil
        grid = nil
        canvas = nil
        fitPasses = 0
        retention.clear()
        guard let store else { return }
        self.store = nil
        storeGeneration += 1
        // Presence is advisory; ending this observe Attach is what also
        // stops output on transports without hidden-viewer support. It never
        // sends input, resizes a Pane, or ends the remote program.
        store.setViewed(false)
        enqueueStop(store)
    }

    private func enqueueStop(_ store: AttachTerminalStore) {
        stoppingStores.append(store)
        guard stopTask == nil else { return }
        // One cleanup worker per state, including rapid show/hide or resize
        // sequences. Teardown must finish even when the view has disappeared.
        stopTask = Task { @MainActor in
            while !self.stoppingStores.isEmpty {
                let store = self.stoppingStores.removeFirst()
                await store.stop()
            }
            self.stopTask = nil
        }
    }
}

/// The last few locked details per Host. Performance keeps their observe
/// Attaches watching offscreen; Battery Economy ends an observer as soon as
/// its last visible consumer leaves. Neither mode sizes the remote Pane.
@MainActor
final class ViewOnlyPool {
    struct Key: Hashable {
        let id: ConsoleTerminal.ID
        let generation: UInt64?
        let attempt: Int
    }

    /// Below a Host's five Attaches, with room for the controlled screen.
    static let perHost = 3

    /// Most recent last.
    private var entries: [(key: Key, state: LiveTerminalState)] = []
    private var powerMode: AppPowerMode = .performance

    func applyPowerMode(_ mode: AppPowerMode) {
        powerMode = mode
        guard mode == .batteryEconomy else { return }
        for entry in entries { entry.state.stopIfHidden() }
    }

    /// Called after the Console suspends its transports. Visible leases stay
    /// registered so their view can reopen a fresh surface on foregrounding.
    func suspend() {
        guard powerMode == .batteryEconomy else { return }
        for entry in entries { entry.state.stop() }
    }

    /// Restore visible observers even if the user changed modes while a
    /// suspension was queued. Hidden entries never retain a restart lease.
    func resume() {
        for entry in entries { entry.state.resumeIfVisible() }
    }

    func removeHost(_ id: Host.ID) {
        for entry in entries where entry.key.id.hostID == id { entry.state.stop() }
        entries.removeAll { $0.key.id.hostID == id }
    }

    func state(for key: Key) -> LiveTerminalState {
        if let index = entries.firstIndex(where: { $0.key == key }) {
            let entry = entries.remove(at: index)
            entries.append(entry)
            return entry.state
        }
        // The same Pane on an older link or attempt is done.
        for stale in entries where stale.key.id == key.id { stale.state.stop() }
        entries.removeAll { $0.key.id == key.id }
        let state = LiveTerminalState()
        state.admitObserver = { [weak self, weak state] in
            guard let self, let state else { return false }
            return self.admit(state, for: key)
        }
        state.visibilityDidChange = { [weak self] in
            self?.prune(on: key.id.hostID)
        }
        entries.append((key, state))
        prune(on: key.id.hostID, protecting: key)
        return state
    }

    /// Reserve at the moment a view starts its observer, not during body
    /// evaluation: several views can request states before any appears.
    private func admit(_ state: LiveTerminalState, for key: Key) -> Bool {
        guard entries.contains(where: { $0.key == key && $0.state === state }) else { return false }
        let others = entries.filter { $0.key.id.hostID == key.id.hostID && $0.state !== state && $0.state.store != nil }
        var occupied = others.count
        for old in others where occupied >= Self.perHost && !old.state.hasVisibleOwners {
            old.state.stop()
            occupied -= 1
        }
        return occupied < Self.perHost
    }

    private func prune(on hostID: Host.ID, protecting key: Key? = nil) {
        let onHost = entries.filter { $0.key.id.hostID == hostID }
        var excess = onHost.count - Self.perHost
        // Visible windows own their observers. Evict the oldest hidden entry
        // first; a view mounting a newly requested state is protected too.
        // Recheck on release so several windows cannot leave an oversized
        // hidden cache after they close.
        for old in onHost where excess > 0 && old.key != key && !old.state.hasVisibleOwners {
            old.state.stop()
            entries.removeAll { $0.key == old.key }
            excess -= 1
        }
    }
}
