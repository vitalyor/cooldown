import AppKit
import Combine
import SwiftUI

enum ScanState: Equatable {
    case idle
    case scanning(Double)
}

/// Everything known about one agent: its current limits and its usage history.
@MainActor
final class ProviderStore: ObservableObject {
    let id: ProviderID

    @Published private(set) var snapshot: LimitSnapshot?
    @Published private(set) var limitError: String?
    @Published private(set) var isRefreshing = false
    @Published private(set) var buckets: [TokenBucket] = []
    @Published private(set) var samples: [LimitSample] = []
    @Published private(set) var scanState: ScanState = .idle

    var allowSave = true
    private let store: HistoryStore
    private var history = HistoryFile()
    private var scanning = false
    /// The history file has been read: until then nothing may be saved over it.
    private var loaded = false
    private var loading: Task<Void, Never>?
    /// Unsaved changes; written at most every `saveDelay` seconds, and when the app quits.
    private var dirty = false
    private var saveTask: Task<Void, Never>?
    private static let saveDelay: TimeInterval = 180
    private var lastCoarsened = Date.distantPast
    private let fetcher: (_ force: Bool) async throws -> LimitSnapshot
    private let makeScanner: () -> HistoryScanning

    init(id: ProviderID, fetch: @escaping (_ force: Bool) async throws -> LimitSnapshot, scanner: @escaping () -> HistoryScanning) {
        self.id = id
        self.fetcher = fetch
        self.makeScanner = scanner
        self.store = HistoryStore(provider: id)
    }

    var tint: Color { Theme.tint(for: id) }

    /// Reads the history file at once (pictures and diagnostics, which need it before drawing).
    func load(restoreLimits: Bool = true) {
        install(HistoryFile.prepared(store.load(), now: Date()), restoreLimits: restoreLimits)
    }

    /// The app's own start: megabytes of history are decoded and tidied off the main thread.
    /// Everything that changes the history waits for this (`ready()`).
    func loadInBackground() {
        guard !loaded, loading == nil else { return }
        let store = self.store
        loading = Task {
            let file = await Task.detached(priority: .userInitiated) { HistoryFile.prepared(store.load(), now: Date()) }.value
            install(file, restoreLimits: true)
        }
    }

    func ready() async { await loading?.value }

    private func install(_ file: HistoryFile, restoreLimits: Bool) {
        history = file
        loaded = true
        lastCoarsened = Date()
        // A reading that came in while the file was being read is newer than the saved one.
        if let snapshot, !inDemo, !snapshot.isFutureDated(Date()), snapshot.fetchedAt > (history.last?.fetchedAt ?? .distantPast) { history.last = snapshot }
        // The limits as last read, while the first fresh reading (Claude's /usage takes seconds)
        // is on its way; a window that has reset since is not brought back.
        if restoreLimits, snapshot == nil, let last = history.last,
           [last.session, last.weekly].contains(where: { $0.map { !$0.isExpired(at: Date()) } ?? false }) {
            snapshot = last
        }
        publish()
    }

    /// The plan changed (Pro → Max, say): the same work now takes a different share of the
    /// limit, so "your usual pace" is learned again from that moment on. For Claude the first
    /// plan seen counts as a change too: its plan was not known before, so the history may belong
    /// to another plan. Codex always told its plan, so its first one keeps the history.
    private func notePlan(_ plan: String?) {
        guard let plan, !plan.isEmpty, !inDemo else { return }
        let known = Settings.plan(id)
        guard known?.name != plan else { return }
        Settings.setPlan(id, name: plan, since: known == nil && id == .codex ? Date(timeIntervalSince1970: 0) : Date())
        AgentActivity.trace("\(id.rawValue): plan \(known?.name ?? "unknown") → \(plan)")
        objectWillChange.send()
    }

    /// Readings that tell the usual pace: those since the current plan began.
    var paceSamples: [LimitSample] {
        guard let since = Settings.plan(id)?.since else { return samples }
        return samples.filter { $0.t >= since }
    }

    /// Reads the limits; returns the fresh snapshot, or nil if reading failed.
    /// How long a reading is good for before the source is asked again (nil: always ask).
    var freshFor: (() -> TimeInterval)?
    private var lastAsked = Date.distantPast
    /// Whether a read was ever finished since launch (before that, no data is not "not connected").
    var everAsked: Bool { lastAsked != .distantPast && !isRefreshing }

    /// Whether `fresh` should take the place of the reading on screen: it is newer, or the one on
    /// screen is from the future (the clock was set back) and so no measure of newness.
    nonisolated static func supersedes(_ fresh: LimitSnapshot, _ current: LimitSnapshot?, now: Date) -> Bool {
        guard let current else { return true }
        return fresh.fetchedAt > current.fetchedAt || current.isFutureDated(now)
    }

    /// Whether a reading this old still counts as fresh. A negative age means the clock went back:
    /// then it is stale, or nothing would be asked until the clock caught up.
    nonisolated static func isFresh(age: TimeInterval, limit: TimeInterval) -> Bool {
        age >= -LimitSnapshot.clockSlack && age < limit
    }

    @discardableResult
    func refreshLimits(force: Bool = false) async -> LimitSnapshot? {
        await ready()
        guard !isRefreshing, !inDemo else { return nil }
        if !force, let freshFor, let snapshot, Self.isFresh(age: Date().timeIntervalSince(max(lastAsked, snapshot.fetchedAt)), limit: freshFor()) {
            return nil
        }
        lastAsked = Date()
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            // A forced read really asks the source (Claude's /usage otherwise waits minutes between runs).
            let fresh = try await fetcher(force)
            guard !inDemo else { return nil }   // the demo took over while this was reading
            let now = Date()
            // An older reading than the one on screen (a source failed and only a stale one was
            // left) does not replace it: the numbers would jump back and forth.
            if let current = snapshot, !current.isFutureDated(now), fresh.fetchedAt < current.fetchedAt { return nil }
            let isNew = Self.supersedes(fresh, snapshot, now: now)
            if fresh != snapshot { withAnimation(.smooth(duration: 0.6)) { snapshot = fresh } }
            notePlan(fresh.plan)
            if limitError != nil { limitError = nil }
            // The same reading again (a cached one) adds nothing to the history: no rewrite of it.
            // Nor does one from the future: it would sit past every later reading.
            if isNew, !fresh.isFutureDated(now) {
                history.last = fresh
                let live = ([fresh.session, fresh.weekly].compactMap { $0 }).map {
                    LimitSample(t: fresh.fetchedAt, kind: $0.kind, used: $0.usedPercent, resetsAt: $0.resetsAt)
                }
                let wasEmpty = history.samples.isEmpty
                var added = history.add(samples: live)
                // Claude Desktop's own record fits only windows already known: on a first run they
                // become known with this reading, so it is taken in now (not only at the next launch).
                if id == .claude, wasEmpty || Date().timeIntervalSince(desktopImported) > 3600 {
                    desktopImported = Date()
                    added = history.add(samples: ClaudeDesktopUsage.samples(fitting: history.samples)) || added
                }
                if added { samples = history.samples }
                save()
            }
            return fresh
        } catch {
            limitError = error.localizedDescription
            return nil
        }
    }

    func scan(fullRebuild: Bool = false) async {
        await ready()
        // A rebuild asked for by hand waits for a scan already running instead of being skipped.
        if fullRebuild { while scanning { try? await Task.sleep(for: .milliseconds(200)) } }
        guard !scanning else { return }
        scanning = true
        defer { scanning = false }
        let previous = (buckets: history.buckets, cursors: history.cursors)
        if fullRebuild {
            history.buckets = []
            history.cursors = [:]
        }
        let cursors = history.cursors
        let firstRun = cursors.isEmpty
        if firstRun { scanState = .scanning(0) }
        let scanner = makeScanner()
        let provider = id
        let output = await Task.detached(priority: .utility) { () -> ScanOutput in
            scanner.scan(cursors: cursors) { fraction in
                guard firstRun else { return }
                Task { @MainActor in AppModel.shared.store(provider).progress(fraction) }
            }
        }.value
        var changed = fullRebuild || !output.tokens.isEmpty || !output.samples.isEmpty
            || output.cursors.contains(where: { cursors[$0.key] != $0.value })
        if fullRebuild, output.tokens.isEmpty, output.cursors.isEmpty {
            // Nothing readable (permissions, a transient I/O error): keep the old statistics
            // instead of replacing them with an empty file.
            history.buckets = previous.buckets
            history.cursors = previous.cursors
        } else {
            // Summing and pruning weeks of buckets, checking old cursors' files and thinning old
            // samples: off the main thread. Only this scan changes buckets and cursors, so they
            // are swapped in whole; samples, which readings also change meanwhile, are not.
            let now = Date()
            let coarsen = now.timeIntervalSince(lastCoarsened) > 3600
            if coarsen { lastCoarsened = now }
            let base = history
            let tidied = await Task.detached(priority: .utility) { () -> (buckets: [TokenBucket], cursors: [String: FileCursor], pruned: Bool, old: [LimitSample]?, oldCount: Int) in
                var file = base
                file.mergeTokens(output)
                let before = (file.buckets.count, file.cursors.count)
                file.pruneTokens(now: now, listed: Set(output.cursors.keys))
                let pruned = before != (file.buckets.count, file.cursors.count)
                guard coarsen else { return (file.buckets, file.cursors, pruned, nil, 0) }
                let cut = file.firstIndex(atOrAfter: now.addingTimeInterval(-HistoryFile.fineHorizon))
                let old = Array(file.samples[..<cut])
                return (file.buckets, file.cursors, pruned, HistoryFile.coarsened(old, before: .distantFuture), old.count)
            }.value
            if tidied.pruned { changed = true }
            history.buckets = tidied.buckets
            history.cursors = tidied.cursors
            // The old part is swapped only if no reading changed it meanwhile.
            if let old = tidied.old, old.count != tidied.oldCount {
                let cut = history.firstIndex(atOrAfter: now.addingTimeInterval(-HistoryFile.fineHorizon))
                if cut == tidied.oldCount, cut == 0 || history.samples[cut - 1] == base.samples[cut - 1] {
                    history.samples.replaceSubrange(..<cut, with: old)
                    changed = true
                }
            }
            if history.add(samples: output.samples) { changed = true }
            if history.pruneSamples(now: now) { changed = true }
        }
        publish()
        scanState = .idle
        // Nothing new read: the file stays as it is.
        if changed { save() }
    }

    /// A reading that arrived by itself (Codex writes its limits into the session files with
    /// every reply), taken as is: no need to start Codex to ask.
    func apply(_ fresh: LimitSnapshot) {
        let now = Date()
        guard !inDemo, Self.supersedes(fresh, snapshot, now: now) else { return }
        var fresh = fresh
        if fresh.resetCredits == nil { fresh.resetCredits = snapshot?.resetCredits }
        if fresh.plan == nil { fresh.plan = snapshot?.plan }
        // Every reply brings one: the window is redrawn only when the numbers changed, or now and
        // then for the time it was read.
        if Self.differs(fresh, snapshot) { snapshot = fresh }
        notePlan(fresh.plan)
        if limitError != nil { limitError = nil }
        // Before the history file is read, the scan picks these readings up from the session files.
        if loaded, !fresh.isFutureDated(now) {
            history.last = fresh
            if history.add(samples: [fresh.session, fresh.weekly].compactMap({ $0 }).map {
                LimitSample(t: fresh.fetchedAt, kind: $0.kind, used: $0.usedPercent, resetsAt: $0.resetsAt)
            }) {
                samples = history.samples
            }
            save()
        }
        // Thresholds, cards and the menu bar follow these readings too: while Codex works they are
        // the only ones (the app server is not asked while they are fresh).
        AppModel.shared.limitsArrived(fresh)
    }

    /// Worth redrawing: anything but the reading time changed, or that moved on by half a minute.
    nonisolated static func differs(_ fresh: LimitSnapshot, _ current: LimitSnapshot?) -> Bool {
        guard var current else { return true }
        if abs(fresh.fetchedAt.timeIntervalSince(current.fetchedAt)) >= 30 { return true }
        current.fetchedAt = fresh.fetchedAt
        return current != fresh
    }

    /// Readings from elsewhere (Claude Desktop's own record) added to the history once.
    private var desktopImported = Date.distantPast

    func importSamples(_ extra: [LimitSample]) {
        guard !extra.isEmpty, loaded, history.add(samples: extra) else { return }
        samples = history.samples
        save()
    }

    fileprivate func progress(_ fraction: Double) {
        if scanning { scanState = .scanning(fraction) }
    }

    /// Published only when changed: every assignment redraws whatever shows them.
    private func publish() {
        if buckets != history.buckets { buckets = history.buckets }
        if samples != history.samples { samples = history.samples }
    }

    /// Marks the history changed; it is written a few minutes later with whatever else changed
    /// by then (readings come several times a minute, and the file is megabytes).
    private func save() {
        guard allowSave else { return }
        dirty = true
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.saveDelay))
            guard !Task.isCancelled else { return }
            self?.saveTask = nil
            self?.flush(now: false)
        }
    }

    /// Writes unsaved changes now: `now` waits for the write (quitting).
    func flush(now: Bool) {
        saveTask?.cancel()
        saveTask = nil
        guard dirty, allowSave, loaded else { return }
        dirty = false
        if now { store.saveNow(history) } else { store.save(history) }
    }

    // MARK: Demo

    private var realSnapshot: LimitSnapshot?
    private var realSamples: [LimitSample] = []
    private(set) var inDemo = false

    func enterDemo() {
        guard !inDemo else { return }
        inDemo = true
        realSnapshot = snapshot
        realSamples = samples
    }

    func setDemo(_ fake: LimitSnapshot, samples fakeSamples: [LimitSample]) {
        snapshot = fake
        samples = fakeSamples
        limitError = nil
    }

    func leaveDemo() {
        guard inDemo else { return }
        inDemo = false
        snapshot = realSnapshot
        samples = realSamples
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let codex = ProviderStore(id: .codex,
                              fetch: { _ in try await RouteGuard.gate(.codex); return try await CodexLimits.fetch(binaryOverride: Settings.codexPath) },
                              scanner: { CodexHistoryScanner(root: CodexPaths.sessions) })
    let claude = ProviderStore(id: .claude,
                               fetch: { force in try await RouteGuard.gate(.claude); return try await ClaudeLimits.fetch(force: force) },
                               scanner: { ClaudeHistoryScanner(root: ClaudePaths.projects) })
    /// Limits only: Antigravity keeps no history Cooldown reads.
    let antigravity = ProviderStore(id: .antigravity, fetch: { _ in try await RouteGuard.gate(.antigravity); return try await AntigravityLimits.fetch() }, scanner: { NoHistory() })
    let claudeTasks = ClaudeTaskManager()

    @Published var selected: ProviderID {
        didSet { UserDefaults.standard.set(selected.rawValue, forKey: SettingsKey.selectedProvider) }
    }
    /// Counts openings of the window, so views can replay their entrance.
    @Published private(set) var openCount = 0

    // Codex auto-continue (built in, see AutoResume).
    @Published private(set) var watches: [ResumeWatch] = []
    @Published private(set) var relayError: String?
    @Published private(set) var threads: [CodexConversation] = []
    @Published private(set) var threadsError: String?
    @Published private(set) var loadingThreads = false

    /// The menu bar picture. Not @Published: it changes many times a second while an agent works,
    /// and publishing would redraw the whole window each time.
    private(set) var menuImage = GaugeIcon.image(lines: [MenuLine(remaining: nil, color: GaugeIcon.codex, mark: GaugeIcon.codexMark), MenuLine(remaining: nil, color: GaugeIcon.claude, mark: GaugeIcon.claudeMark)], attention: false, showText: true) {
        didSet { menuImageChanges.send(menuImage) }
    }
    let menuImageChanges = PassthroughSubject<NSImage, Never>()

    var isRenderMode = false

    private var timers: [Timer] = []
    private var lastThreadsLoad: Date?
    private var previousStatuses: [String: String] = [:]
    private(set) var displayedLines: [MenuLine] = []
    private var menuAnimation: Timer?
    private var subscriptions = Set<AnyCancellable>()

    init() {
        selected = ProviderID(rawValue: UserDefaults.standard.string(forKey: SettingsKey.selectedProvider) ?? "") ?? .codex
    }

    /// An agent was hidden or shown again: keep the window on a visible tab and redraw the menu bar.
    func shownChanged() {
        if !ProviderID.shown.contains(selected) { selected = ProviderID.shown[0] }
        objectWillChange.send()
        updateMenuImage(animated: true)
    }

    func store(_ id: ProviderID) -> ProviderStore {
        switch id {
        case .codex: return codex
        case .claude: return claude
        case .antigravity: return antigravity
        }
    }

    /// Auto-continue needs the Codex desktop app (its local socket) — nothing else to install.
    var relayAvailable: Bool { CodexApp.url != nil }

    // MARK: Lifecycle

    /// Pictures only: the saved data loaded, nothing started (see `AppDelegate`).
    func startForPictures() {
        codex.load(restoreLimits: false)
        claude.load(restoreLimits: false)
        antigravity.load(restoreLimits: false)
        claudeTasks.load()
    }

    func start() {
        codex.loadInBackground()
        claude.loadInBackground()
        antigravity.loadInBackground()
        if !ProviderID.shown.contains(selected) { selected = ProviderID.shown[0] }
        RouteGuard.shared.start()
        GuardOnboarding.launch()
        TrafficFilter.shared.start()
        // A local command without a model turn, but still a process of its own: once a minute while
        // the window is open, every five minutes otherwise.
        antigravity.freshFor = { AppModel.shared.panelVisible ? Settings.refreshInterval : 5 * 60 }
        claudeTasks.load()
        // Codex: while it works, its session files bring the limits with every reply; asking
        // `codex app-server` (a process of its own) is needed only when the window is open or
        // things have been quiet for a while.
        codex.freshFor = {
            let model = AppModel.shared
            if model.panelVisible { return Settings.refreshInterval }
            return AgentActivity.shared.working(.codex).isEmpty ? 10 * 60 : 5 * 60
        }
        claudeTasks.onChange = { [weak self] task, _ in self?.notifyClaudeTask(task) }
        claudeTasks.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
            DispatchQueue.main.async { self?.updateMenuImage(animated: false) }
        }.store(in: &subscriptions)
        updateMenuImage(animated: false)
        watchHistory()
        schedule()
        CodexFinishWatcher.shared.start()
        HookEventReader.shared.start()
        MCPEventReader.shared.start()
        MCPAskReader.shared.start()
        FocusWatch.start()
        UpdateWatch.start()
        GitHubUpdater.shared.start()
        GitHubUpdater.shared.greetIfUpdated()
        // Run from the downloaded disk image or straight from Downloads (macOS then runs a copy
        // from a hidden place that changes every launch): the status line, hooks and updates
        // would point at a path that disappears.
        let here = Bundle.main.bundlePath
        if !isRenderMode, here.contains("/AppTranslocation/") || here.hasPrefix("/Volumes/") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                ToastController.shared.show(ToastContent(key: "move-to-applications", kind: .info, provider: nil,
                    title: L("Перенесите Cooldown в «Программы»"),
                    body: L("Сейчас он запущен с образа диска или из «Загрузок». Перетащите его в папку «Программы» и откройте оттуда — иначе часть функций и автообновление работать не будут."),
                    actions: [], life: .sticky))
            }
        }
        AutoResume.shared.onChange = { rows in AppModel.shared.resumeChanged(rows) }
        AutoResume.shared.start()
        CodexRequestWatcher.shared.start()
        ResetReminder.schedule()
        ClaudeDesktopWatcher.shared.start()
        ChatGPTWindowWatcher.shared.start()
        // Keep the hook script current if hooks are installed (it is tiny and versioned with the app).
        if AgentHooks.Agent.allCases.contains(where: { AgentHooks.status($0) != .off }) { try? AgentHooks.writeScript() }
        // Hooks from an earlier version get the newer events (Claude Code's permission cards).
        if AgentHooks.needsUpdate(.claude) { try? AgentHooks.install(.claude) }
        try? AgentHooks.addCodexAsk()
        // The hook behind "Продлить" on the cache card: with Claude Code's hooks and the setting.
        Task { await ClaudeCacheWatch.syncHook() }
        ClaudeAsks.shared.start()
        ClaudeAutoContinue.shared.recover()
        Task {
            await claude.ready()
            claude.importSamples(ClaudeDesktopUsage.samples(fitting: claude.samples))
        }
        DailyLog.shared.start()
        Task { await refreshAll() }
    }

    func prepareForRender(scan: Bool) async {
        codex.load()
        claude.load()
        claudeTasks.load()
        antigravity.load()
        codex.allowSave = scan
        claude.allowSave = scan
        antigravity.allowSave = scan
        DailyLog.shared.load()
        if scan {
            await codex.scan()
            await claude.scan()
            // Diagnostics exit soon after: what the scan found is written now, not minutes later.
            codex.flush(now: true)
            claude.flush(now: true)
        }
        await refreshLimits()
        await refreshRelay()
        await loadThreads(force: true)
        await claudeTasks.loadSessions()
    }

    func schedule() {
        timers.forEach { $0.invalidate() }
        timers = [
            Timer.every(Settings.refreshInterval) { _ in
                Task { @MainActor in await AppModel.shared.refreshLimits() }
            },
            Timer.every(60) { _ in
                Task { @MainActor in
                    let model = AppModel.shared
                    // An agent installed since launch: its folders are watched from now on.
                    model.watchHistory()
                    // History is re-read only when the agents' folders changed (or every half hour).
                    if model.historyDirty || Date().timeIntervalSince(model.lastScan) > 30 * 60 {
                        model.historyDirty = false
                        model.lastScan = Date()
                        await model.codex.scan()
                        await model.claude.scan()
                        DailyLog.shared.refresh()
                        Insights.checkProjects(model.codex)
                    }
                    if !model.demoActive { model.claudeTasks.tick(limits: model.claude.snapshot) }
                }
            },
            Timer.every(30) { _ in
                Task { @MainActor in
                    MorningSummary.check()
                    Insights.checkWeek()
                    Insights.checkDay()
                    ClaudeChatList.shared.offerAgain()
                    AppModel.shared.checkResets()
                    GuardOnboarding.check()
                    HookTrust.shared.check()
                }
            },
        ]
    }

    func refreshAll() async {
        async let limits: Void = refreshLimits()
        async let codexHistory: Void = codex.scan()
        async let claudeHistory: Void = claude.scan()
        async let relay: Void = refreshRelay()
        _ = await (limits, codexHistory, claudeHistory, relay)
        DailyLog.shared.refresh()
        claudeTasks.tick(limits: claude.snapshot)
    }

    /// Whether Cooldown's window is on screen (not published: views that poll check it).
    var panelVisible = false

    func panelOpened() {
        panelVisible = true
        openCount += 1
        Task { await refreshLimits() }
    }

    // MARK: Limits

    /// Set by the refresh button: the next reading asks every source.
    var forceNext = false

    func refreshLimits() async {
        let force = forceNext
        forceNext = false
        let hidden = AgentSetup.shared.skipped
        // Each agent as soon as its own reading is in: Codex need not wait for Claude's /usage.
        let stores = [hidden.contains(.codex) ? nil : codex, hidden.contains(.claude) ? nil : claude,
                      AntigravityLimits.installed ? antigravity : nil].compactMap { $0 }
        await withTaskGroup(of: LimitSnapshot?.self) { group in
            for store in stores { group.addTask { await store.refreshLimits(force: force) } }
            for await fresh in group {
                guard let fresh else { continue }
                checkThresholds(fresh)
                updateMenuImage(animated: true)
            }
        }
        if !isRenderMode {
            Insights.checkPace(codex)
            Insights.checkPace(claude)
        }
        ScheduledRunner.shared.tick(limits: codex.snapshot)
        updateMenuImage(animated: true)
        activityChanged()   // the tooltip carries the fresh forecast
    }

    /// A reading that came by itself (Codex's session files): what a refresh would do with it.
    func limitsArrived(_ fresh: LimitSnapshot) {
        checkThresholds(fresh)
        updateMenuImage(animated: true)
    }

    private func checkThresholds(_ fresh: LimitSnapshot) {
        guard !isRenderMode, let session = fresh.session, !session.isExpired(at: Date()) else { return }
        let name = fresh.provider.displayName
        // The week spent: the weekly reset is the one waited for, the five-hour one must not replace it.
        let weekSpent = AgentActivity.spent(fresh.provider).map { $0 > session.resetsAt.addingTimeInterval(1800) } ?? false
        if session.usedPercent >= 90, !weekSpent {
            var reset = session.resetsAt
            if let known = Settings.pendingReset(fresh.provider), abs(known.timeIntervalSince(reset)) < 1800 { reset = max(known, reset) }
            Settings.setPendingReset(fresh.provider, reset)
        }
        // Claude ran out: remember the chat in use, so "Продолжить" goes back to that one.
        if fresh.provider == .claude, session.usedPercent >= 99, ClaudeSender.pendingChat == nil {
            ClaudeSender.rememberChatForReset()
        }
        guard Settings.notifyThresholds else { return }
        // Spent: say when work can go on, at the Mac too — that is the useful part.
        if AgentActivity.isSpent(fresh.provider, remaining: session.remainingPercent, limitReached: fresh.limitReached, stopped: false)
            || AgentActivity.spent(fresh.provider) != nil {
            // Still finishing its turn on the last bit: not "spent" yet. The turn's end says what
            // happened (stopped by the limit, or finished), and this card follows only if needed.
            guard AgentActivity.spentAndStopped(fresh.provider) != nil else { return }
            // The window that is out decides when work goes on: the week's reset when the week is spent.
            let reset = AgentActivity.spent(fresh.provider) ?? session.resetsAt
            let key = "out-\(fresh.provider.rawValue)-\(Int(reset.timeIntervalSince1970))"
            if !Self.notified("out-\(fresh.provider.rawValue)-", reset: reset, tail: "") {
                Settings.notifiedKeys += [key]
                Notifier.shared.post(id: key, title: L("Лимит %@ исчерпан", "\(name)"), body: Calendar.current.isDateInToday(reset) ? L("Снова можно работать в %@.", "\(Format.clock(reset))") : L("Снова можно работать: %@.", "\(Format.time(reset))"),
                                     toast: ToastCatalog.limitOut(fresh.provider, reset: reset))
            }
            return
        }
        // At the Mac the percentages in the menu bar already say this; only notify when away.
        // Do not use ToastController.canShow here: the screen may be unlocked while the person is
        // away, and then the phone would never learn about a nearly spent limit.
        if !Presence.shared.away(after: 120).away { return }
        let remaining = session.remainingPercent
        let crossed = [20.0, 5.0].filter { remaining <= $0 }
        guard let lowest = crossed.min() else { return }
        let window = "\(fresh.provider.rawValue)-\(Int(session.resetsAt.timeIntervalSince1970))"
        let key = "\(window)-\(Int(lowest))"
        var notified = Settings.notifiedKeys
        guard !Self.notified("\(fresh.provider.rawValue)-", reset: session.resetsAt, tail: "-\(Int(lowest))") else { return }
        notified += crossed.map { "\(window)-\(Int($0))" }
        Settings.notifiedKeys = notified
        Notifier.shared.post(id: "low-" + key, title: L("%@: осталось %@", "\(name)", "\(Format.percent(remaining))"),
                             body: L("Лимит на 5 часов заканчивается. Сброс в %@.", "\(Format.time(session.resetsAt))"),
                             toast: ToastCatalog.limitLow(fresh.provider, remaining: remaining, reset: session.resetsAt))
    }

    private var confirmAsked: [ProviderID: Date] = [:]

    private func openedEarly(_ provider: ProviderID) -> Bool {
        guard let s = store(provider).snapshot, !s.isFutureDated(Date()) else { return false }
        let now = Date()
        return AgentActivity.openedEarly(session: s.session.flatMap { $0.isExpired(at: now) ? nil : $0.usedPercent },
                                         weekly: s.weekly.flatMap { $0.isExpired(at: now) ? nil : $0.usedPercent },
                                         limitReached: s.limitReached, fetchedAt: s.fetchedAt,
                                         since: Settings.pendingResetSince(provider))
    }

    /// A reading taken after the reset shows the new window: little used, or a reset hours away.
    private func resetConfirmed(_ provider: ProviderID, after pending: Date) -> Bool {
        // A reading from the future (the clock was set back) confirms nothing.
        guard let s = store(provider).snapshot, s.fetchedAt > pending, !s.isFutureDated(Date()), let w = s.session else { return false }
        return w.usedPercent < 99 && !s.limitReached || w.resetsAt > pending.addingTimeInterval(3600)
    }

    /// Was a card for this window already shown? Keys carry the reset time, which wobbles between
    /// readings, so a key within half an hour of it counts as the same window.
    static func notified(_ prefix: String, reset: Date, tail: String) -> Bool {
        let target = Int(reset.timeIntervalSince1970)
        return Settings.notifiedKeys.contains { key in
            guard key.hasPrefix(prefix), key.hasSuffix(tail) else { return false }
            let middle = key.dropFirst(prefix.count).dropLast(tail.count)
            guard let t = Int(middle) else { return false }
            return abs(t - target) < 1800
        }
    }

    func checkResets() {
        guard !demoActive else { return }
        for provider in ProviderID.allCases {
            // A minute past the time, and only once a fresh reading shows the window really started
            // over: the reset time is rounded and the server's own clock may be a little behind.
            // Or earlier, when a reading after the stop shows the limit open again (reset by hand).
            guard let pending = Settings.pendingReset(provider) else { continue }
            let early = Date() < pending.addingTimeInterval(60) && openedEarly(provider)
            guard early || Date() >= pending.addingTimeInterval(60) else { continue }
            if early { AgentActivity.trace("\(provider.rawValue): limit open again before \(pending.ISO8601Format())") }
            if !early && !resetConfirmed(provider, after: pending) && Date() < pending.addingTimeInterval(15 * 60) {
                if Date().timeIntervalSince(confirmAsked[provider] ?? .distantPast) > 55 {
                    confirmAsked[provider] = Date()
                    Task { await self.store(provider).refreshLimits(force: true) }
                }
                continue
            }
            // The five-hour window turned over, but the week is still spent: nothing to continue
            // yet. The "is back" moment is the weekly reset; the "spent" card stays as it is.
            if let weekly = AgentActivity.spent(provider), weekly > pending.addingTimeInterval(30 * 60) {
                Settings.setPendingReset(provider, weekly)
                continue
            }
            Settings.setPendingReset(provider, nil)
            // "Limit spent" and "almost out" are over: off the Mac and the phone.
            ToastController.shared.dismiss(key: "out-\(provider.rawValue)")
            ToastController.shared.dismiss(key: "low-\(provider.rawValue)")
            // Watched Codex tasks re-read the limits right away (they also wake at the reset by themselves).
            if provider == .codex { AutoResume.shared.pokeAll(after: 15) }
            // Chats chosen for Claude are continued automatically when possible; the old
            // "Продолжить" cards are the fallback, not the first path.
            if provider == .claude, !isRenderMode, !ClaudeChatList.shared.entries.isEmpty {
                EventLog.shared.add(CooldownEvent(kind: .reset, provider: .claude, title: L("Лимит Claude восстановлен"),
                                                  body: L("Ждут продолжения: ") + ClaudeChatList.shared.entries.map { "«\($0.chat.title)»" }.joined(separator: ", ")))
                ClaudeAutoContinue.shared.limitReset(at: pending)
            }
            if Settings.notifyReset && !isRenderMode {
                Notifier.shared.post(id: "reset-\(provider.rawValue)-\(Int(pending.timeIntervalSince1970))",
                                     title: L("Лимит %@ восстановлен", "\(provider.displayName)"),
                                     body: provider == .claude ? L("Лимит сбросился. Нажмите, чтобы открыть Claude.")
                                                               : L("Лимит сбросился, можно продолжать работу."),
                                     opensClaude: provider == .claude,
                                     toast: ToastCatalog.limitReset(provider))
            }
        }
        updateMenuImage(animated: true)
    }


    // MARK: Demo

    private var realWatches: [ResumeWatch] = []
    private var realThreads: [CodexConversation] = []
    var demoActive: Bool { DemoController.shared.active }

    func enterDemo() {
        codex.enterDemo()
        claude.enterDemo()
        realWatches = watches
        realThreads = threads
    }

    func setDemoTasks(_ rows: [ResumeWatch], threads fake: [CodexConversation]) {
        watches = rows
        threads = fake
        relayError = nil
        updateMenuImage(animated: false)
    }

    func leaveDemo() {
        codex.leaveDemo()
        claude.leaveDemo()
        watches = realWatches
        threads = realThreads
        updateMenuImage(animated: true)
        Task { await refreshAll() }
    }

    var historyDirty = true
    var lastScan = Date.distantPast
    private var historyWatch: FolderWatch?

    /// The agents' session folders, watched through FSEvents. FSEvents watches only folders that
    /// exist, so this is called again every minute: a folder that appeared (an agent installed
    /// or first run after launch) gets the watch made anew, and is read at once.
    func watchHistory() {
        let paths = [CodexPaths.sessions.path, CodexPaths.home.appendingPathComponent("archived_sessions").path, ClaudePaths.projects.path]
        let existing = paths.filter { FileManager.default.fileExists(atPath: $0) }
        guard existing != historyWatch?.watched ?? [] else { return }
        historyDirty = true
        // Cooldown's own /usage runs leave (and remove) transcripts too: those are not new work.
        let own = ClaudeUsageCLI.transcriptFolder.path
        historyWatch = FolderWatch(existing, latency: 10, changed: { paths in
            guard paths.contains(where: { !$0.hasPrefix(own) }) else { return }
            MainActor.assumeIsolated { AppModel.shared.historyDirty = true }
        }) {}
    }

    /// Writes what the history has not saved yet (the app is quitting).
    func flushHistory() {
        for store in [codex, claude, antigravity] { store.flush(now: true) }
    }

    func refreshRelay() async {
        guard !demoActive else { return }
        resumeChanged(await AutoResume.shared.watches())
    }

    /// Watches changed (pushed by AutoResume the moment they do — no polling).
    func resumeChanged(_ rows: [ResumeWatch]) {
        guard !demoActive else { return }
        relayError = CodexApp.url == nil ? L("Не найдено приложение Codex — автопродолжение работает через него.") : nil
        notifyRelayChanges(rows)
        if rows != watches { withAnimation(.smooth) { watches = rows } }
        if rows.contains(where: { knownTitle($0.threadId) == nil }) { Task { await loadThreads(force: false) } }
        updateMenuImage(animated: false)
    }

    /// A screen to show the next time the window draws (from the menu, a card or the hot key).
    @Published var route: Screen?
    /// A place on the main screen to show (from a card).
    @Published var place: PanelPlace?
    /// Counts the times the window went back to the main screen after a minute unused.
    @Published private(set) var positionResets = 0
    func resetPosition() { positionResets += 1 }

    /// A dialog picked on the Tasks tab, opened straight away by the add-task screen.
    @Published var pendingThread: CodexConversation?

    func loadThreads(force: Bool, maxAge: TimeInterval = 600) async {
        if demoActive { return }
        if !force, let last = lastThreadsLoad, Date().timeIntervalSince(last) < maxAge { return }
        guard !loadingThreads else { return }
        loadingThreads = true
        defer { loadingThreads = false }
        lastThreadsLoad = Date()
        do {
            threads = try await AutoResume.shared.conversations()
            threadsError = nil
        } catch {
            threadsError = ResumeError.friendly(error)
        }
    }

    func knownTitle(_ id: String) -> String? { threads.first { $0.id == id }?.title }
    func title(for id: String) -> String { knownTitle(id) ?? L("Диалог %@", "\(id.prefix(8))") }

    func check(_ id: String) async throws -> ResumeCheck { try await AutoResume.shared.check(id) }

    func startTask(_ id: String, maxResumes: Int) async throws {
        try await AutoResume.shared.start(id, maxResumes: maxResumes)
        await loadThreads(force: true)
    }

    func stopTask(_ id: String) async throws {
        try await AutoResume.shared.stop(id)
    }

    private func notifyRelayChanges(_ rows: [ResumeWatch]) {
        for watch in rows {
            let old = previousStatuses[watch.threadId]
            previousStatuses[watch.threadId] = watch.status
            guard let old, old != watch.status else { continue }
            notifyTask(provider: .codex, id: watch.threadId, title: title(for: watch.threadId), status: watch.status, reason: watch.reason)
        }
    }

    private func notifyClaudeTask(_ task: ClaudeTask) {
        notifyTask(provider: .claude, id: task.id, title: task.title, status: task.status, reason: task.reason)
    }

    private func notifyTask(provider: ProviderID, id: String, title: String, status: String, reason: String) {
        guard Settings.notifyTasks, !isRenderMode else { return }
        let name = "«\(title)»"
        switch status {
        case "resumed":
            Notifier.shared.post(id: "task-\(id)-\(Int(Date().timeIntervalSince1970))", title: L("%@: задача продолжена", "\(provider.displayName)"),
                                 body: L("%@: лимит восстановился, продолжение отправлено.", "\(name)"),
                                 toast: ToastCatalog.taskResumed(provider, title: title))
        case "waiting_quota":
            Notifier.shared.post(id: "task-\(id)-wait-\(Int(Date().timeIntervalSince1970) / 3600)", title: L("%@: задача ждёт сброса", "\(provider.displayName)"),
                                 body: L("%@ продолжится автоматически после сброса лимита.", "\(name)"),
                                 toast: ToastCatalog.taskWaiting(provider, title: title, until: AgentActivity.spent(provider) ?? store(provider).snapshot?.session?.resetsAt))
        case "stopped":
            // Finished turns are announced by the session watcher, with the agent's own last words.
            break
        case let state where TaskStatus.needsAttention(state):
            Notifier.shared.post(id: "task-\(id)-\(state)", title: L("%@: задача ждёт проверки", "\(provider.displayName)"), body: "\(name): \(reason)",
                                 toast: ToastCatalog.taskAttention(provider, title: title, reason: reason))
        case "budget":
            Notifier.shared.post(id: "task-\(id)-budget", title: L("Cooldown больше не продолжит «%@»", "\(name)"),
                                 body: L("Задача снова упёрлась в лимит, а все попытки продолжения уже использованы. Посмотрите диалог и продолжите вручную."),
                                 toast: ToastCatalog.taskBudget(provider, title: title))
        default:
            break
        }
    }

    // MARK: Menu bar

    var needsAttention: Bool {
        watches.contains { $0.enabled && TaskStatus.needsAttention($0.status) }
            || claudeTasks.tasks.contains { TaskStatus.needsAttention($0.status) && $0.updated > Date().addingTimeInterval(-86400) }
    }

    /// The chosen window in the menu bar: five hours by default, the week if selected.
    /// A window the agent does not report has not started yet, so it is full: showing the other
    /// window's number instead made the line jump from 100% to the week's 54%.
    nonisolated static func menuRemaining(_ snapshot: LimitSnapshot?, weekly: Bool, _ now: Date) -> Double? {
        // Hours without a reading (signed out, a broken install): a dash, not old numbers.
        guard let snapshot, now.timeIntervalSince(snapshot.fetchedAt) < 3 * 3600 else { return nil }
        // No five-hour window yet: it has not started, so it is full.
        return (weekly ? snapshot.weekly : snapshot.session)?.remaining(at: now) ?? 100
    }

    private func menuRemaining(_ snapshot: LimitSnapshot?, _ now: Date) -> Double? {
        Self.menuRemaining(snapshot, weekly: Settings.menuWindow == "weekly", now)
    }

    /// One line per agent chosen for the menu bar (one or two of them). Agents that are hidden
    /// ("I don't use it") or not installed leave it; with none left, the first two shown stand in.
    private func menuLines() -> [MenuLine] {
        let now = Date()
        func line(_ provider: ProviderID) -> MenuLine {
            switch provider {
            case .codex:
                var line = MenuLine(remaining: menuRemaining(codex.snapshot, now), color: GaugeIcon.codex, mark: GaugeIcon.codexMark,
                                    glyph: GaugeIcon.codexGlyph, activity: menuActivity(.codex))
                line.countdown = menuCountdown(.codex)
                return line
            case .claude:
                var line = MenuLine(remaining: menuRemaining(claude.snapshot, now), color: GaugeIcon.claude, mark: GaugeIcon.claudeMark,
                                    glyph: GaugeIcon.claudeGlyph, activity: menuActivity(.claude))
                line.countdown = menuCountdown(.claude)
                return line
            case .antigravity:
                return MenuLine(remaining: menuRemaining(antigravity.snapshot, now), color: GaugeIcon.antigravity, mark: .arch)
            }
        }
        let shown = ProviderID.shown
        let chosen = Settings.menuProviders.filter(shown.contains)
        let used = Settings.limitsShowUsed
        return (chosen.isEmpty ? Array(shown.prefix(2)) : chosen).map { provider in
            var drawn = line(provider)
            drawn.used = used
            // Stopped by the VPN guard: the line turns red until the route is right again.
            if !RouteGuard.allows(provider) { drawn.color = .systemRed }
            return drawn
        }
    }

    /// The agent's limit is spent and it stopped: the moment work can go on.
    private func menuCountdown(_ provider: ProviderID) -> Date? {
        guard !demoActive, let reset = AgentActivity.spentAndStopped(provider), reset > Date() else { return nil }
        return reset
    }

    private func menuActivity(_ provider: ProviderID) -> MenuLine.Activity {
        guard Settings.showActivity, !demoActive else { return .idle }
        let activity = AgentActivity.shared
        if !activity.waiting(provider).isEmpty { return .waiting }
        return activity.working(provider).isEmpty ? .idle : .working
    }

    /// What the agents are doing, for the menu bar item's tooltip.
    private(set) var menuTooltip = "Cooldown" {
        didSet { if menuTooltip != oldValue { menuTooltipChanges.send(menuTooltip) } }
    }
    let menuTooltipChanges = PassthroughSubject<String, Never>()


    /// Called by AgentActivity whenever a session starts, waits or ends.
    func activityChanged() {
        updateMenuImage(animated: false)
        updateMenuTooltip()
    }

    /// The tooltip alone: also after the way limits are shown changes in Settings.
    func updateMenuTooltip() {
        var lines: [String] = []
        for provider in ProviderID.allCases {
            let activity = AgentActivity.shared
            for session in activity.waiting(provider) { lines.append(L("%@ ждёт вас: %@", "\(provider.displayName)", "\(session.title)")) }
            for session in activity.working(provider) {
                lines.append(L("%@ работает: %@", "\(provider.displayName)", "\(session.title.isEmpty ? L("без названия") : session.title)"))
            }
        }
        // Then each agent's 5-hour limit and how long it lasts at the current pace.
        let now = Date()
        for store in [codex, claude, antigravity] {
            let snapshot = store.snapshot
            let window = Settings.menuWindow == "weekly" ? snapshot?.weekly : snapshot?.session
            guard let window, !window.isExpired(at: now) else { continue }
            let value = Format.percent(LimitShown.value(remaining: window.remainingPercent))
            var line = Settings.limitsShowUsed ? L("%@: использовано %@", "\(store.id.displayName)", "\(value)")
                                               : L("%@: осталось %@", "\(store.id.displayName)", "\(value)")
            switch Forecaster.make(window: window, samples: store.samples, now: now).outcome {
            case .runsOut(let at): line += L(", при таком темпе хватит до %@", "\(Format.clock(at))")
            case .lasts: line += L(", хватит до сброса в %@", "\(Format.clock(window.resetsAt))")
            default: line += L(", сброс в %@", "\(Format.clock(window.resetsAt))")
            }
            lines.append(line)
        }
        menuTooltip = lines.isEmpty ? "Cooldown" : lines.joined(separator: "\n")
    }

    func updateMenuImage(animated: Bool) {
        let target = menuLines()
        let attention = needsAttention
        let showText = Settings.showPercent
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        menuAnimation?.invalidate()
        let from = displayedLines
        let moves = from.count == target.count && zip(from, target).contains { pair in
            guard let a = pair.0.remaining, let b = pair.1.remaining else { return false }
            return abs(a - b) >= 1
        }
        guard animated, !isRenderMode, moves else {
            displayedLines = target
            menuImage = GaugeIcon.image(lines: target, attention: attention, showText: showText, still: still)
            return
        }
        let started = Date()
        menuAnimation = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { timer in
            // Runs on the main run loop: done at once, so a frame queued before a newer picture
            // can never land after it.
            MainActor.assumeIsolated {
                guard timer.isValid else { return }
                let progress = min(1, Date().timeIntervalSince(started) / 0.9)
                let eased = 1 - pow(1 - progress, 3)
                let lines = zip(from, target).map { pair -> MenuLine in
                    var line = pair.1
                    if let a = pair.0.remaining, let b = pair.1.remaining { line.remaining = a + (b - a) * eased }
                    return line
                }
                let model = AppModel.shared
                model.displayedLines = lines
                model.menuImage = GaugeIcon.image(lines: lines, attention: attention, showText: showText, still: still)
                if progress >= 1 { timer.invalidate() }
            }
        }
    }
}

/// Task states shared by Codex auto-continue and Cooldown's own Claude tasks.
enum TaskStatus {
    static func title(_ status: String) -> String {
        switch status {
        case "starting": return L("Запускается")
        case "watching": return L("Задача выполняется")
        case "waiting_quota": return L("Ждёт сброса лимита")
        case "waiting_connection": return L("Ждёт подключения")
        case "needs_attention": return L("Нужно ваше решение")
        case "resumed": return L("Продолжение отправлено")
        case "stopped": return L("Завершено")
        case "paused": return L("Выключено вами")
        case "uncertain": return L("Не уверен, что сообщение дошло — проверьте")
        case "blocked": return L("Проверьте диалог")
        case "budget": return L("Больше не продолжит — продолжите вручную")
        case "changed": return L("Диалог изменился — подключите заново")
        case "retrying": return L("Повторная проверка")
        default: return L("Статус неизвестен")
        }
    }

    static func needsAttention(_ status: String) -> Bool {
        ["needs_attention", "blocked", "uncertain", "changed"].contains(status)
    }
}
