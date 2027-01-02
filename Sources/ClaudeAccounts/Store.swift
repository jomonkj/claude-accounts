import SwiftUI
import AppKit

import ClaudeAccountsCore

/// UI state of the menu bar app. All file work happens in the engine.
@MainActor
final class Store: ObservableObject {
    @Published var status: Status?
    @Published var busy: String?
    @Published var banner: Banner?
    @Published var launchAtLogin = LoginItem.isEnabled
    @Published var showHidden = false
    @Published var backups: [BackupInfo] = []
    @Published var update: UpdateInfo?
    /// The last good live usage of each account (docs/usage-live.md); empty while the setting is
    /// off. Saved in the app's preferences, so it shows at once after a launch. No cookie in it.
    @Published var liveCache: [String: CachedUsage] = Store.loadLiveCache()
    private var lastLiveAttempt: Double?
    private static let liveCacheKey = "liveUsageCache"
    /// One reading for each good live read of each account, for 35 days (UsageHistory). The
    /// forecast of the auto-switch ranking uses it. Saved in the app's preferences; never sent anywhere.
    private(set) var usageHistory: [UsageReading] = Store.loadUsageHistory()
    private static let usageHistoryKey = "usageHistory"
    /// Why live usage could not be read (for example, no Keychain access), shown in Settings.
    @Published var liveUsageProblem: String?
    /// The Claude Safe Storage password, kept in memory only for this launch. Never written anywhere.
    private var safeStorage: String?
    private var liveUsageRunning = false
    /// Accounts whose email was asked from claude.ai in this launch, so each is asked one time.
    private var emailAsked: Set<String> = []
    private var lastUpdateCheck = Date.distantPast
    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0" }
    private var windows: [String: NSWindow] = [:]
    private var windowObservers: [String: NSObjectProtocol] = [:]

    let engine: EngineClient
    let notifier = Notifier()
    private var timer: Timer?
    private var hotKeys: HotKeys?
    private var nextRunning = false

    init(engine: EngineClient = .bundled(), startTimer: Bool = true) {
        self.engine = engine
        // A debug render draws one PNG and exits: no notifications, timer, shortcuts or welcome window.
        // (The App's own Store is made in a render too, so this check is needed besides startTimer.)
        guard startTimer, !RenderMode.isOn() else { return }
        notifier.onSwitch = { [weak self] id in
            guard let self, let a = self.account(id) else { return }
            self.switchTo(a)
        }
        notifier.start()
        hotKeys = HotKeys { [weak self] key in
            switch key {
            case .openPanel: self?.openPanel()
            case .nextAccount: self?.switchToNext()
            }
        }
        hotKeys?.apply()
        if !UserDefaults.standard.bool(forKey: "welcomeDone") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.showWelcome() }
        }
        updateAutoSwitchWatch()
        Task { await tick() }
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { await self?.tick() }
        }
    }

    // MARK: engine calls

    func run(_ args: [String]) async -> EngineResult { await engine.run(args) }

    private var recovering = false

    func refresh() async {
        do {
            let s = try await engine.status()
            if s != status { status = s }
            if s.pendingRecovery && !recovering { await recover() }
            notifier.update(s, cache: liveCache, history: usageHistory)
        } catch let e as EngineError {
            banner = .error(e.message)
        } catch {
            banner = .error("Cannot read the engine output: \(error.localizedDescription)")
        }
    }

    /// Read live usage from claude.ai, only while the setting is on and when the schedule says so
    /// (LiveSchedule): every 10 minutes, and when the panel opens if the last read is 2 minutes old.
    /// `force` reads now (the setting was just turned on). The password goes to the engine on stdin.
    /// A debug render never reads the Keychain.
    func refreshLiveUsage(panelOpened: Bool = false, force: Bool = false) async {
        let now = Date().timeIntervalSince1970
        if RenderMode.isOn() {  // demo renders: the demo engine's cache entries, never the Keychain
            struct Demo: Decodable { let accounts: [String: CachedUsage] }
            let r = await engine.run(["usage-demo"])
            liveCache = (try? JSONDecoder().decode(Demo.self, from: Data(r.output.utf8)))?.accounts ?? [:]
            return
        }
        guard status?.settings.liveUsageOn == true else {
            if !liveCache.isEmpty { liveCache = [:]; saveLiveCache() }
            liveUsageProblem = nil; safeStorage = nil; lastLiveAttempt = nil; emailAsked = []
            return
        }
        guard !liveUsageRunning, force || LiveSchedule.due(lastAttempt: lastLiveAttempt, now: now, panelOpened: panelOpened)
        else { return }
        liveUsageRunning = true
        defer { liveUsageRunning = false }
        lastLiveAttempt = now
        if safeStorage == nil {
            switch await Task.detached(operation: { Keychain.claudeSafeStorage() }).value {
            case .success(let pw): safeStorage = pw
            case .failure(let f): liveUsageProblem = f.message; return
            }
        }
        // The engine decrypts the cookies; the app sends the requests (Cloudflare challenges the
        // engine's Python). The cookies stay in memory for this call only.
        let r = await engine.run(["usage-cookies"], input: (safeStorage ?? "") + "\n")
        guard r.ok, let cookies = try? JSONDecoder().decode(LiveCookiesResult.self, from: Data(r.output.utf8)) else {
            liveUsageProblem = r.ok ? "Cannot read the engine output for live usage." : r.output
            return
        }
        let result = await LiveUsageClient.fetch(cookies.accounts)
        liveUsageProblem = nil
        let merged = LiveUsageCache.merge(liveCache, result, now: Date().timeIntervalSince1970)
        if merged != liveCache { liveCache = merged; saveLiveCache() }
        usageHistory = UsageHistory.record(usageHistory, reads: result, now: Date().timeIntervalSince1970)
        UserDefaults.standard.set(UsageHistory.encode(usageHistory), forKey: Self.usageHistoryKey)
        warnIfNearLimit()
        await readMissingEmails(cookies.accounts, usage: result)
    }

    /// Read the emails the engine does not know from claude.ai. The engine keeps them, so each
    /// account needs this one time.
    private func readMissingEmails(_ cookies: [String: LiveCookies], usage: [String: LiveAccountUsage]) async {
        let ids = (status?.accountsWithoutEmail(usage: usage) ?? []).subtracting(emailAsked)
        guard !ids.isEmpty else { return }
        emailAsked.formUnion(ids)
        let emails = await LiveUsageClient.fetchEmails(cookies, ids: ids)
        for (id, email) in emails { _ = await engine.run(["email", id, email]) }
        if !emails.isEmpty { await refresh() }
    }

    /// The 90% warning is on by default (Settings → General); an app setting, like the shortcuts.
    static let usageWarningKey = "usageWarning"
    var usageWarningOn: Bool { UserDefaults.standard.object(forKey: Self.usageWarningKey) as? Bool ?? true }

    func setUsageWarning(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.usageWarningKey)
        objectWillChange.send()
    }

    // MARK: auto-switch (spec #58). In this release it only logs: it never switches.

    /// "Auto-switch at limit", off by default, and "Dry run", on by default: app settings, like the warning.
    static let autoSwitchKey = "autoSwitch"
    static let autoSwitchDryRunKey = "autoSwitchDryRun"
    private static let autoSwitchHistoryKey = "autoSwitchHistory"
    var autoSwitchOn: Bool { UserDefaults.standard.object(forKey: Self.autoSwitchKey) as? Bool ?? false }
    var autoSwitchDryRun: Bool { UserDefaults.standard.object(forKey: Self.autoSwitchDryRunKey) as? Bool ?? true }
    /// Past decisions (AutoSwitchLog): the switches in it are the past auto-switches for the loop limit.
    private var autoSwitchHistory: [AutoSwitchRecord] =
        UserDefaults.standard.data(forKey: Store.autoSwitchHistoryKey).map(AutoSwitchLog.decode) ?? []
    private var transcriptWatcher: TranscriptWatcher?
    private var autoSwitchRunning = false
    private var autoSwitchWake: DispatchWorkItem?

    func setAutoSwitch(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.autoSwitchKey)
        objectWillChange.send()
        updateAutoSwitchWatch()
        if on { Task { await runAutoSwitch() } }
    }

    func setAutoSwitchDryRun(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.autoSwitchDryRunKey)
        objectWillChange.send()
    }

    /// The file watch runs only while auto-switch is on.
    private func updateAutoSwitchWatch() {
        if autoSwitchOn {
            if transcriptWatcher == nil {
                transcriptWatcher = TranscriptWatcher { [weak self] in Task { await self?.runAutoSwitch() } }
                transcriptWatcher?.start()
            }
        } else {
            transcriptWatcher?.stop(); transcriptWatcher = nil
            autoSwitchWake?.cancel(); autoSwitchWake = nil
        }
    }

    /// Read the paused and running sessions (engine `sessions`), decide (AutoSwitch.decide) and write a
    /// new decision to the switch log as "autoswitch (dry run): …". Called by the file watch, by the
    /// timer and at the end of a `wait`. Needs live usage: without it no account is known to be free.
    func runAutoSwitch() async {
        guard autoSwitchOn, !autoSwitchRunning, !RenderMode.isOn(), let s = status, s.settings.liveUsageOn else { return }
        autoSwitchRunning = true
        defer { autoSwitchRunning = false }
        let r = await engine.run(["sessions"])
        guard r.ok, let sessions = try? JSONDecoder().decode(EngineSessions.self, from: Data(r.output.utf8)) else { return }
        let now = Date().timeIntervalSince1970
        var input = AutoSwitchInput(accounts: s.accounts, usage: liveCache, now: now)
        input.paused = sessions.paused; input.running = sessions.running; input.history = autoSwitchHistory
        input.usageHistory = usageHistory
        let action = AutoSwitch.decide(input).action
        let (history, line) = AutoSwitchLog.record(autoSwitchHistory, action, now: now)
        if history != autoSwitchHistory {
            autoSwitchHistory = history
            UserDefaults.standard.set(AutoSwitchLog.encode(history), forKey: Self.autoSwitchHistoryKey)
        }
        // This release never switches, dry run on or off: every decision is only logged.
        if let line { _ = await engine.run(["note", line]) }
        // A wait ends at a set time: decide again then, not at the next timer run.
        autoSwitchWake?.cancel(); autoSwitchWake = nil
        if case .wait(let until) = action {
            let work = DispatchWorkItem { [weak self] in Task { await self?.runAutoSwitch() } }
            autoSwitchWake = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(1, until - now + 1), execute: work)
        }
    }

    /// Send the 90% warning once for each 5-hour window of the active account.
    private func warnIfNearLimit() {
        let warnedKey = "usageWarningsSent"
        let warned = Set(UserDefaults.standard.stringArray(forKey: warnedKey) ?? [])
        guard let s = status, let w = s.usageWarning(cache: liveCache, history: usageHistory, enabled: usageWarningOn, alreadyWarned: warned)
        else { return }
        UserDefaults.standard.set(Array((warned.union([w.key])).sorted().suffix(200)), forKey: warnedKey)
        notifier.usageWarning(w, targetTitle: w.target.flatMap { s.account($0)?.shortTitle })
    }

    private static func loadUsageHistory() -> [UsageReading] {
        UserDefaults.standard.data(forKey: usageHistoryKey).map(UsageHistory.decode) ?? []
    }

    private static func loadLiveCache() -> [String: CachedUsage] {
        guard let data = UserDefaults.standard.data(forKey: liveCacheKey) else { return [:] }
        return (try? JSONDecoder().decode([String: CachedUsage].self, from: data)) ?? [:]
    }

    private func saveLiveCache() {
        if liveCache.isEmpty { UserDefaults.standard.removeObject(forKey: Self.liveCacheKey); return }
        UserDefaults.standard.set(try? JSONEncoder().encode(liveCache), forKey: Self.liveCacheKey)
    }

    /// Finish or roll back a switch that stopped in the middle (for example, the Mac lost power).
    func recover() async {
        recovering = true
        busy = "Repairing an unfinished switch…"
        let r = await run(["recover"])
        busy = nil
        if r.ok, let msg = Status.recoverMessage(r.json) { banner = .warning(msg) }
        else if !r.ok { banner = .error(r.output) }
        status = try? await engine.status()
        recovering = false
    }

    func tick() async {
        _ = await run(["tick"])
        await refresh()
        await refreshLiveUsage()
        await runAutoSwitch()
        if Date().timeIntervalSince(lastUpdateCheck) > 24 * 3600 { await checkForUpdate() }
    }

    @discardableResult
    func perform(_ label: String, _ args: [String]) async -> [String: Any]? {
        busy = label; banner = nil
        let r = await run(args)
        busy = nil
        await refresh()
        guard r.ok else { banner = .error(r.output); return nil }
        return r.json
    }

    // MARK: derived state (see ClaudeAccountsCore/Logic.swift)

    /// All accounts in panel order (Settings → Accounts).
    var accounts: [Account] { status?.panelOrder(showHidden: true) ?? [] }
    var visibleAccounts: [Account] { status?.panelOrder(showHidden: showHidden) ?? [] }
    func isPinned(_ a: Account) -> Bool { status?.isPinned(a.id) ?? false }
    var hiddenCount: Int { status?.hiddenCount ?? 0 }
    var current: Account? { status?.currentAccount }
    func account(_ id: String) -> Account? { status?.account(id) }
    var menuBarTitle: String { status?.menuBarTitle ?? "" }
    /// Badge count for the menu bar: paused sessions, shown only when notifications are not allowed.
    var menuBarBadge: Int { notifier.allowed ? 0 : (status?.paused.count ?? 0) }
    var wrongAccountHint: String? { status?.wrongAccountHint }

    // MARK: actions

    func switchTo(_ a: Account) {
        guard Dialog.confirm("Switch to \(a.title)?",
            "Claude quits, loads the saved login of this account, and opens again. Your current login is saved first, so you can switch back at any time.\n\nRunning tasks in Claude stop. Finish them first.",
            ok: "Switch") else { return }
        Task {
            guard let r = await perform("Switching to \(a.title)… If Claude asks to confirm the quit, click Quit.", ["switch", a.id]) else { return }
            let shared = r["shared"] as? Int ?? 0
            let warning = r["warning"] as? String
            busy = "Checking the login…"
            let v = await run(["verify", a.id])
            busy = nil
            await refresh()
            let obj = v.json
            if obj["ok"] as? Bool == true {
                recordSuccessfulSwitch()
                let text = "Signed in as \(a.title)." + (shared > 0 ? " \(shared) sessions shared." : "")
                banner = warning.map { .warning(text + " " + $0) } ?? .success(text)
                notifier.say("Switched account", text)
            } else {
                banner = .error(obj["message"] as? String ?? v.output)
                notifier.say("Login expired", "\(a.title): sign in again in Claude. The app saves the new login.")
            }
        }
    }

    /// ⌃⌥⌘N: switch to the next account that is mine and has a saved login, in panel order.
    /// Does nothing while a switch or another engine task runs.
    func switchToNext() {
        guard busy == nil, !nextRunning else { return }
        nextRunning = true
        Task {
            defer { nextRunning = false }
            await refresh()
            guard busy == nil else { return }
            guard let next = status?.nextAccount(showHidden: showHidden) else {
                notifier.say("No other account", "Save the login of another account first. Then the shortcut can switch to it.")
                return
            }
            switchTo(next)
        }
    }

    // MARK: GitHub invitations (see ClaudeAccountsCore/Promotion.swift). Counts stay in the
    // app's preferences and are never sent anywhere. The app never stars the repo itself.

    private static let switchesKey = "successfulSwitches"
    private static let starAnsweredKey = "starRequestAnswered"
    private static let lastSeenVersionKey = "lastSeenVersion"

    var successfulSwitches: Int { UserDefaults.standard.integer(forKey: Self.switchesKey) }

    /// The one-time star request in the panel. Never in a debug render.
    var showStarRequest: Bool {
        !RenderMode.isOn() && Promotion.shouldAskForStar(
            successfulSwitches: successfulSwitches, answered: UserDefaults.standard.bool(forKey: Self.starAnsweredKey))
    }

    /// The version to announce with "What's new" after an update, until the user closes it.
    @Published var whatsNewVersion: String? = Store.checkWhatsNew()

    private static func checkWhatsNew() -> String? {
        guard !RenderMode.isOn() else { return nil }
        let d = UserDefaults.standard
        let new = Promotion.whatsNew(current: version, lastSeen: d.string(forKey: lastSeenVersionKey))
        if new == nil, Promotion.isRelease(version) { d.set(version, forKey: lastSeenVersionKey) }
        return new
    }

    private func recordSuccessfulSwitch() {
        UserDefaults.standard.set(successfulSwitches + 1, forKey: Self.switchesKey)
        objectWillChange.send()
    }

    /// Either button answers the star request for good.
    func answerStarRequest(star: Bool) {
        UserDefaults.standard.set(true, forKey: Self.starAnsweredKey)
        objectWillChange.send()
        if star { openGitHub() }
    }

    func closeWhatsNew(open: Bool) {
        if let v = whatsNewVersion {
            UserDefaults.standard.set(v, forKey: Self.lastSeenVersionKey)
            if open { closePanel(); NSWorkspace.shared.open(Promotion.releaseURL(version: v)) }
        }
        whatsNewVersion = nil
    }

    func openGitHub() {
        closePanel()
        NSWorkspace.shared.open(Promotion.repoURL)
    }

    /// The panel's own window, recorded by the panel view (see WindowReader).
    weak var panelWindow: NSWindow?

    /// The menu bar icon. A click on it opens or closes the panel.
    private func statusButton() -> NSStatusBarButton? {
        func button(in v: NSView?) -> NSStatusBarButton? {
            guard let v else { return nil }
            if let b = v as? NSStatusBarButton { return b }
            return v.subviews.lazy.compactMap { button(in: $0) }.first
        }
        return NSApp.windows.lazy.filter { $0.className.contains("StatusBar") }.compactMap { button(in: $0.contentView) }.first
    }

    /// ⌃⌥⌘C: open the panel, as a click on the menu bar icon does.
    func openPanel() {
        NSApp.activate(ignoringOtherApps: true)
        statusButton()?.performClick(nil)
    }

    /// Close the panel, so a window opened from it is not hidden behind it.
    func closePanel() {
        guard panelWindow?.isVisible == true else { return }
        statusButton()?.performClick(nil)
    }

    /// Turns a shortcut on or off (Settings → General).
    func setShortcut(_ key: HotKeys.Key, _ on: Bool) {
        UserDefaults.standard.set(on, forKey: key.setting)
        hotKeys?.apply()
        objectWillChange.send()
    }

    func addAccount() {
        guard Dialog.confirm("Add another account?",
            "Claude quits, saves your current login, and opens signed out. Sign in with the other account. The app saves that login too, so you can switch with one click.",
            ok: "Continue") else { return }
        Task {
            if await perform("Saving your login…", ["add"]) != nil {
                banner = .info("Sign in to the new account in Claude. The app saves the login within 5 minutes, or when you switch.")
            }
        }
    }

    /// "Sign in to save": the `add` flow, then wait until Claude is signed in to the picked account.
    func signInToSave(_ a: Account) {
        guard Dialog.confirm("Sign in to \(a.title)?",
            "Claude quits and opens signed out. Your login is saved first.\n\nThen sign in to \(a.title) in Claude. The app saves that login and tells you.\n\nRunning tasks in Claude stop.",
            ok: "Continue") else { return }
        Task {
            guard await perform("Saving your login…", ["add"]) != nil else { return }
            banner = .info("Now sign in to \(a.title) in Claude. The app waits for the sign-in.")
            await waitForSignIn(a)
        }
    }

    private func waitForSignIn(_ a: Account) async {
        let end = Date().addingTimeInterval(15 * 60)
        while Date() < end {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            let r = await run(["save-login", a.id])
            guard r.ok else { banner = .error(r.output); return }
            if let b = Status.signInResult(r.json, title: a.title) {
                banner = b
                await refresh()
                if case .success(let t) = b { notifier.say("Login saved", t) }
                else if case .warning(let t) = b { notifier.say("Other account", t) }
                return
            }
        }
        banner = .info("No sign-in to \(a.title) in 15 minutes. Click Sign in to save to try again.")
    }

    func syncNow() {
        Task {
            guard let s = status else { return }
            guard !s.ownedAccounts.isEmpty else {
                banner = .info("Mark your own accounts first: right-click an account, then Mark as mine.")
                return
            }
            let dry = await run(["sync", "--dry-run"])
            guard dry.ok, let r = try? JSONDecoder().decode(SyncResult.self, from: Data(dry.output.utf8)) else {
                banner = .error(dry.output); return
            }
            guard r.changes > 0 else { banner = .info("All your accounts already have every session."); return }
            let p = Self.syncPrompt(s, r)
            guard Dialog.confirm(p.title, p.text, ok: "Sync") else { return }
            if let out = await perform("Syncing sessions…", ["sync"]) {
                banner = .success("\(out["changes"] as? Int ?? 0) sessions synced.")
            }
        }
    }

    /// Title and text of the sync preview dialog.
    static func syncPrompt(_ s: Status, _ r: SyncResult) -> (title: String, text: String) {
        let lines = s.syncPreview(r).map { "• " + $0 }.joined(separator: "\n")
        let first = s.settings.syncConfirmed ? "" : "This is your first sync. Check the numbers.\n\n"
        return ("Sync \(r.changes) sessions between your accounts?",
                first + lines + "\n\nA backup is made first. Claude quits during the sync and opens again. Accounts that are not marked as mine are not touched.")
    }

    func setOwned(_ a: Account, _ mine: Bool) {
        Task { await perform("Saving…", [mine ? "mine" : "not-mine", a.id]) }
    }

    func restoreBackup() {
        Task {
            let r = await run(["backups"])
            guard r.ok, let data = try? JSONSerialization.data(withJSONObject: r.json["backups"] ?? []),
                  let list = try? JSONDecoder().decode([BackupInfo].self, from: data), !list.isEmpty else {
                banner = .info("No backups yet."); return
            }
            let titles = list.map { b in b.title + "  (\(b.sessions) sessions)" }
            guard let i = Dialog.choose("Restore a backup",
                "The session lists of all accounts go back to the backup. The current state is backed up first, so you can undo this. Claude quits and opens again.\n\nA \"Removed account\" backup brings back only the sessions of that account.",
                titles, ok: "Restore") else { return }
            await restoreDone(list[i], await perform("Restoring…", ["restore", list[i].name]))
        }
    }

    func backup() {
        Task {
            if let r = await perform("Backing up…", ["backup"]), let p = r["path"] as? String {
                banner = .success("Backup saved to \(p.replacingOccurrences(of: NSHomeDirectory(), with: "~")).")
            }
        }
    }

    func rename(_ a: Account) {
        guard let v = Dialog.ask("Name this account", "For example, its email address. Leave empty to remove the name.", value: a.name) else { return }
        Task { await perform("Saving…", ["label", a.id, v]) }
    }

    func forget(_ a: Account) {
        guard Dialog.confirm("Forget the saved login of \(a.title)?",
            "Its sessions stay. To switch to this account again, you must sign in once more.", ok: "Forget") else { return }
        Task { await perform("Saving…", ["forget", a.id]) }
    }

    func remove(_ a: Account) {
        if let why = Status.removeRefusal(status, a) { banner = .info(why); return }
        guard let s = status else { return }
        let c = s.removeConfirmation(a)
        guard Dialog.confirm(c.title, c.text, ok: "Remove") else { return }
        Task {
            if let r = await perform("Removing \(a.title)…", ["remove", a.id]) {
                banner = .success("Removed \(a.title). Its sessions are in the backup \(r["backup"] as? String ?? "").")
                await loadBackups()
            }
        }
    }

    func setHidden(_ a: Account, _ hide: Bool) {
        Task { await perform("Saving…", [hide ? "hide" : "unhide", a.id]) }
    }

    func setPinned(_ a: Account, _ pin: Bool) {
        Task { await perform("Saving…", [pin ? "pin" : "unpin", a.id]) }
    }

    /// Saves the order after a drag in Settings → Accounts.
    func reorder(_ ids: [String], to index: Int) {
        guard let order = status?.orderAfterMove(ids, to: index), order != accounts.map(\.id) else { return }
        Task { await perform("Saving…", ["order"] + order) }
    }

    func set(_ key: String, _ value: Bool) {
        Task {
            await perform("Saving…", ["set", key, value ? "true" : "false"])
            if key == "liveUsage" { await refreshLiveUsage(force: true) }
        }
    }

    func setNumber(_ key: String, _ value: Int) {
        Task { await perform("Saving…", ["set", key, String(value)]) }
    }

    func open(_ p: PausedSession) {
        Task { await perform("Opening…", ["open-session", p.id]) }
    }

    // MARK: updates

    func checkForUpdate() async {
        lastUpdateCheck = Date()
        let r = await run(["update-check", Self.version])
        update = try? JSONDecoder().decode(UpdateInfo.self, from: Data(r.output.utf8))
    }

    func installUpdate() {
        guard let tag = update?.latest else { return }
        guard Dialog.confirm("Install Claude Accounts \(tag)?",
            "The app downloads the release, checks its checksum, replaces itself, and opens again. Claude is not touched.",
            ok: "Install") else { return }
        Task {
            if await perform("Downloading \(tag)…", ["update-install", tag]) != nil {
                busy = "Installing \(tag)…"  // the installer stops this app and opens the new one
            }
        }
    }

    // MARK: uninstall

    func uninstall() {
        guard Dialog.confirm("Uninstall Claude Accounts?",
            """
            This removes the app, the login item and the claude-switch and claude-accounts commands. \
            Claude and its sessions do not change.

            These stay, so you can install again without losing anything:
            • Saved logins and settings: ~/Library/Application Support/Claude Account Switcher
            • Backups: ~/Backups/claude-sessions
            """, ok: "Uninstall") else { return }
        Task {
            busy = "Uninstalling…"; banner = nil
            // The engine stops this app when it is done, so there is nothing to refresh after it.
            let r = await run(["uninstall"])
            busy = nil
            if r.ok { NSApp.terminate(nil) } else { banner = .error(r.output) }
        }
    }

    // MARK: windows

    /// Opens (or brings to front) a normal window. The app is a menu bar app, so it must
    /// activate itself for the window to come to the front.
    func open<V: View>(_ id: String, title: String, _ view: V) {
        closePanel()
        NSApp.activate(ignoringOtherApps: true)
        if let w = windows[id] { w.makeKeyAndOrderFront(nil); return }
        let w = NSWindow(contentViewController: NSHostingController(rootView: view.environmentObject(self)))
        w.title = title
        w.styleMask = [.titled, .closable, .miniaturizable]
        w.isReleasedWhenClosed = false
        w.center()
        w.makeKeyAndOrderFront(nil)
        windows[id] = w
        windowObservers[id] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.windowClosed(id) }
        }
    }

    /// A closed window is freed, not kept for the next open: its SwiftUI views and their
    /// caches are most of the memory the app uses (issue #22). The next open builds it again.
    private func windowClosed(_ id: String) {
        if let o = windowObservers.removeValue(forKey: id) { NotificationCenter.default.removeObserver(o) }
        guard let w = windows.removeValue(forKey: id) else { return }
        // Tear down the view tree after AppKit has finished closing the window.
        DispatchQueue.main.async { w.contentViewController = nil }
    }

    func showSettings(tab: String = "general") {
        windows["settings"]?.close()
        open("settings", title: "Claude Accounts Settings", SettingsView(tab: tab))
    }

    func showWelcome() {
        open("welcome", title: "Welcome to Claude Accounts",
             WelcomeView(close: { [weak self] in self?.windows["welcome"]?.close() }))
    }

    func finishWelcome() { UserDefaults.standard.set(true, forKey: "welcomeDone") }

    func loadBackups() async {
        let r = await run(["backups"])
        guard r.ok, let data = try? JSONSerialization.data(withJSONObject: r.json["backups"] ?? []),
              let list = try? JSONDecoder().decode([BackupInfo].self, from: data) else { return }
        backups = list
    }

    func restore(_ b: BackupInfo) {
        guard Dialog.confirm("Restore the backup \(b.title)?", b.isRemoved
            ? "The sessions of the removed account come back. Newer session files stay. Other accounts do not change. The account comes back as not mine and without a saved login."
            : "The session lists of all accounts go back to this backup. The current state is backed up first, so you can undo this. Claude quits and opens again.",
            ok: "Restore") else { return }
        Task {
            await restoreDone(b, await perform("Restoring…", ["restore", b.name]))
            await loadBackups()
        }
    }

    private func restoreDone(_ b: BackupInfo, _ out: [String: Any]?) async {
        guard let out else { return }
        let undo = "To undo, restore \"Before restore\" (\(out["undo"] as? String ?? ""))."
        banner = .success(b.isRemoved ? "The sessions of the removed account are back. \(undo)" : "Restored \(b.title). \(undo)")
    }

    /// Copies the engine's debug report (no emails, no account IDs) to the clipboard.
    /// Returns a short message for the user.
    func copyDebugReport() async -> String {
        let r = await run(Status.reportArguments(
            appSettings: HotKeys.Key.allCases.map { ($0.setting, $0.isOn) } + [(Self.usageWarningKey, usageWarningOn)],
            liveUsage: liveCache))
        guard r.ok, !r.output.isEmpty else { return "Cannot make the report: \(r.output)" }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(r.output, forType: .string)
        return "Report copied. It has no emails and no account IDs."
    }

    func openLog() {
        let log = NSHomeDirectory() + "/Library/Application Support/Claude Account Switcher/switch.log"
        NSWorkspace.shared.open(URL(fileURLWithPath: log))
    }
}

// MARK: - Launch at login (LaunchAgent)

enum LoginItem {
    static let label = "local.claude-accounts"
    static var plist: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var isEnabled: Bool { FileManager.default.fileExists(atPath: plist.path) }

    static func set(_ on: Bool) {
        if on {
            let dict: [String: Any] = ["Label": label, "ProgramArguments": [Bundle.main.executablePath ?? ""],
                                       "RunAtLoad": true, "ProcessType": "Interactive",
                                       "LimitLoadToSessionType": "Aqua"]
            try? FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            (dict as NSDictionary).write(to: plist, atomically: true)
        } else {
            try? FileManager.default.removeItem(at: plist)
        }
    }
}

// MARK: - Dialogs

enum Dialog {
    static func confirm(_ title: String, _ text: String, ok: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        return alert(title, text, ok: ok).runModal() == .alertFirstButtonReturn
    }

    /// The alert that `confirm` shows (also used by the debug render of the sync preview).
    static func alert(_ title: String, _ text: String, ok: String) -> NSAlert {
        let a = NSAlert()
        a.messageText = title; a.informativeText = text
        a.addButton(withTitle: ok); a.addButton(withTitle: "Cancel")
        return a
    }

    /// A list choice. Returns the chosen index, or nil.
    static func choose(_ title: String, _ text: String, _ items: [String], ok: String) -> Int? {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title; a.informativeText = text
        let pop = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 26), pullsDown: false)
        pop.addItems(withTitles: items)
        a.accessoryView = pop
        a.addButton(withTitle: ok); a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn ? pop.indexOfSelectedItem : nil
    }

    static func ask(_ title: String, _ text: String, value: String) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title; a.informativeText = text
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        f.stringValue = value; f.placeholderString = "name@example.com"
        a.accessoryView = f
        a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = f
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        return f.stringValue.trimmingCharacters(in: .whitespaces)
    }
}
