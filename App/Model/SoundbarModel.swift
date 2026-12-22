import Foundation
import Observation
import SwiftUI
import UIKit
import WidgetKit

/// The app's live view of the soundbar. Keeps itself up to date while the app is open and sends
/// changes straight away (sliders are smoothed so the soundbar isn't flooded).
@MainActor
@Observable
final class SoundbarModel {
    static let shared = SoundbarModel()

    enum Connection: Equatable {
        case connecting
        case connected
        case unreachable
    }

    private(set) var soundbar: SoundbarInfo?
    private(set) var presets: [Preset] = []
    private(set) var volumeStep = 4
    /// 0.5 once the soundbar has shown it keeps half steps on the equaliser, otherwise 1.
    private(set) var eqStep: Double = UserDefaults.standard.double(forKey: "eqStep") == 0.5 ? 0.5 : 1
    var state = SoundbarState()
    private(set) var connection: Connection = .connecting
    private(set) var isOnWiFi = true

    // Finding the soundbar
    private(set) var isSearching = false
    private(set) var searchMessage: String?
    private(set) var found: [SoundbarInfo] = []
    private(set) var searchFinished = false

    /// A change that couldn't be sent, shown briefly at the bottom of the screen.
    var problem: String?

    private var pollTask: Task<Void, Never>?
    private var sendTasks: [String: Task<Void, Never>] = [:]
    /// Settings changed in the last moment, which a refresh shouldn't overwrite.
    private var heldUntil: [String: Date] = [:]
    private var lastSent: [String: Date] = [:]
    private var sendChain: Task<Void, Never>?
    private var failures = 0
    /// When the soundbar was last looked for at a new address.
    private var lastRelocate = Date.distantPast
    private var isRelocating = false
    /// Looks made since it last answered: a few, then it waits for "Find it again".
    private var relocations = 0
    private var polls = 0
    /// Set when the next reading should include everything (opening, switching on, a new soundbar).
    private var needsFullRead = true
    /// A waiting save of the volume, so a slider drag saves (and updates widgets) once it settles.
    private var volumeSave: Task<Void, Never>?
    /// Each field's newest change, so a fast slider sends only its latest value, not every step.
    private var sendGeneration: [String: Int] = [:]
    /// Recent HTTP round-trip time, used to adapt slider drag throttling to the LAN/Wi-Fi speed.
    private var lastRTT: TimeInterval = 0.05
    private var isActive = false
    /// Changes queued or on their way, per setting. A reading never overwrites a setting that's
    /// still being sent, so the screen can't flick back to the old value while the soundbar catches up.
    private var pending: [String: Int] = [:]
    /// Goes up whenever the app leaves the screen. Anything still queued from before is dropped,
    /// so old taps can never be replayed onto the soundbar later.
    private var sendEpoch = 0
    /// A queued change is dropped if it has waited this long without the soundbar taking anything,
    private static let staleAfter: TimeInterval = 8
    /// or this long since the tap in any case,
    private static let maxAge: TimeInterval = 15
    /// or, for putting the soundbar back after a room test, this long.
    private static let restoreMaxAge: TimeInterval = 30
    /// Goes up when iOS ends the extra time after leaving: even put-back changes are dropped then.
    private var restoreEpoch = 0
    /// When the soundbar last took a change.
    private var lastProgress = Date.distantPast
    /// When each setting was last changed here, so a reading that set off before it can't undo it.
    private var lastTap: [String: Date] = [:]
    /// Keeps the app awake for a few seconds after leaving, so changes already on their way finish.
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var lastNetworkStatus: NetworkMonitor.Status?

    private init() {
        load()
        NetworkMonitor.shared.observe { [weak self] status in
            Task { @MainActor [weak self] in
                self?.handleNetwork(status)
            }
        }
    }

    var link: SoundbarLink? { soundbar.map { SoundbarLink(host: $0.host) } }
    private var canReachNetwork: Bool { isOnWiFi || (link?.isLoopback ?? false) }
    private var dragThrottle: TimeInterval { min(0.25, max(0.08, lastRTT * 2)) }

    func load() {
        let setup = Store.load()
        soundbar = setup.soundbar
        presets = setup.presets
        volumeStep = setup.volumeStep
        state = setup.state
    }

    // MARK: Staying up to date

    func appBecameActive() {
        isActive = true
        // Coming back (even just from Control Centre) mustn't snap the controls back to an older
        // saved reading: only take the saved one if a widget or Siri changed it since.
        let setup = Store.load()
        soundbar = setup.soundbar
        presets = setup.presets
        volumeStep = setup.volumeStep
        if let saved = setup.state.updated, saved > (state.updated ?? .distantPast) {
            merge(setup.state, readStarted: saved)
        }
        needsFullRead = true
        if !canReachNetwork && !Demo.isDemo {
            connection = .unreachable
        } else {
            startPolling()
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            await self?.checkHalfSteps()
        }
    }

    func appWentToBackground() {
        isActive = false
        pollTask?.cancel()
        pollTask = nil
        dropQueuedSends()
        if isSending { holdAwake() }
        // Mid room test the screen shows the test settings; the room test saves once it has put
        // the soundbar back.
        saveState()
    }

    /// Set by the room test while it has the soundbar in its test settings.
    var isTuning = false

    /// Called by the room test once it has queued putting the soundbar back.
    func tuningEnded() {
        isTuning = false
        if !isActive { saveState() }
    }

    private func handleNetwork(_ status: NetworkMonitor.Status) {
        guard !Demo.isDemo else { return }
        let previous = lastNetworkStatus
        lastNetworkStatus = status
        isOnWiFi = status.isOnWiFi

        if !canReachNetwork {
            pollTask?.cancel()
            pollTask = nil
            for task in sendTasks.values { task.cancel() }
            sendTasks.removeAll()
            if soundbar != nil { connection = .unreachable }
            return
        }

        // First path confirmation: keep any refresh appBecameActive() already started.
        guard let previous else {
            if isActive && soundbar != nil && pollTask == nil { startPolling() }
            return
        }

        let becameWiFi = !previous.isOnWiFi && status.isOnWiFi
        let ipChanged = status.localIP != nil && status.localIP != previous.localIP
        if becameWiFi || ipChanged {
            failures = 0
            relocations = 0
            lastRelocate = .distantPast
            needsFullRead = true
            if isActive && soundbar != nil {
                if connection == .unreachable { connection = .connecting }
                startPolling()
            }
        }
    }

    func startPolling() {
        pollTask?.cancel()
        guard soundbar != nil, !Demo.isDemo, canReachNetwork else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                // While a tap is still going out, leave the soundbar free for it.
                if self?.isSending != true { await self?.refreshNow(everything: false) }
                let delay: Double
                switch (self?.connection, self?.state.power) {
                case (.unreachable?, _): delay = 6
                case (_, false?): delay = 5      // standby: just watch for it switching on
                default: delay = 2.5
                }
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    func refreshNow(everything: Bool = true) async {
        guard let link, !Demo.isDemo else { return }
        guard canReachNetwork else {
            connection = .unreachable
            return
        }
        // The equaliser and speaker levels every fourth reading (about every 10 seconds), and
        // straight after opening the app or the soundbar switching on.
        let full = everything || needsFullRead || polls % 4 == 0
        let started = Date()
        do {
            let fresh = try await link.readState(previous: state, everything: full)
            if fresh.power {
                polls += 1
                if full { needsFullRead = false }
            } else {
                needsFullRead = true
            }
            merge(fresh, readStarted: started)
            failures = 0
            relocations = 0
            connection = .connected
        } catch {
            failures += 1
            // One missed answer is normal on Wi-Fi; only say it's unreachable after a few.
            if failures >= 2 || connection == .connecting { connection = .unreachable }
            if failures >= 3 { relocateSoon() }
        }
    }

    /// The router may have given the soundbar a new address: looks for the same one (by serial number)
    /// and carries on with it. At most every five minutes, and three times until it answers again.
    private func relocateSoon() {
        guard let old = soundbar, let serial = old.serial, !(link?.isLoopback ?? false), isActive, isOnWiFi, !isSearching,
              !isRelocating, relocations < 3, Date().timeIntervalSince(lastRelocate) > 300 else { return }
        lastRelocate = Date()
        relocations += 1
        isRelocating = true
        Task { [weak self] in
            let results = await Discovery.find()
            guard let self else { return }
            self.isRelocating = false
            // Only if nothing changed meanwhile (it answered again, another one was chosen, or the app
            // went to the background or off Wi-Fi).
            guard self.soundbar == old, self.connection == .unreachable, self.isActive, self.isOnWiFi, !self.isSearching,
                  let match = results.first(where: { $0.serial == serial }), match.host != old.host else { return }
            await self.choose(match)
        }
    }

    /// "Find it again": the same soundbar, wherever it is now. Never another one, unless this one's serial
    /// number was never known.
    func findAgain() async {
        guard let old = soundbar, !isSearching else { return }
        await search()
        // Only if nothing changed meanwhile: another soundbar was chosen, this one was forgotten, or it's back.
        guard soundbar == old, connection != .connected else { return }
        if let serial = old.serial {
            if let match = found.first(where: { $0.serial == serial }) { await choose(match); return }
            problem = found.isEmpty ? "Couldn't find your soundbar. Check it's plugged in and on this Wi-Fi."
                : "Found a different soundbar, not yours. To switch to it, tap \"Use a different soundbar\" in Settings."
        } else if let first = found.first {
            await choose(first)
        }
    }

    /// Takes a fresh reading, keeping anything changed in the last moment as the user set it.
    private func merge(_ fresh: SoundbarState, readStarted: Date = .distantPast) {
        var merged = fresh
        let now = Date()
        func held(_ field: String) -> Bool {
            (pending[field] ?? 0) > 0 || (heldUntil[field] ?? .distantPast) > now
                || ((lastTap[field] ?? .distantPast) > readStarted && now.timeIntervalSince(lastTap[field]!) < 10)
        }
        if held("power") { merged.power = state.power }
        if held("volume") { merged.volume = state.volume }
        if held("muted") { merged.muted = state.muted }
        if held("input") { merged.input = state.input }
        if held("mode") { merged.mode = state.mode }
        if held("night") { merged.night = state.night }
        if held("dialogue") { merged.dialogue = state.dialogue }
        if held("display") { merged.display = state.display }
        if held("bass") { merged.bass = state.bass }
        if held("mid") { merged.mid = state.mid }
        if held("treble") { merged.treble = state.treble }
        for key in state.levels.keys where held("level-\(key)") { merged.levels[key] = state.levels[key] }
        // The reading time alone isn't a change: don't redraw the screen just for that.
        merged.updated = state.updated
        if merged != state {
            merged.updated = fresh.updated
            let widgetsCare = merged.power != state.power || merged.volume != state.volume || merged.muted != state.muted
                || merged.mode != state.mode
            state = merged
            if widgetsCare { saveState() }
        }
    }

    private func saveState(controlsToo: Bool = true) {
        // Mid room test the soundbar is in test settings; the widgets keep the real ones.
        guard !Demo.isDemo, !isTuning else { return }
        let current = state
        Store.update { $0.state = current }
        WidgetCenter.shared.reloadAllTimelines()
        // The Control Centre buttons only show power, mute and presets.
        if controlsToo { ControlCenter.shared.reloadAllControls() }
    }

    /// Saves the volume once a slider has been still for a moment, instead of on every step.
    private func saveVolumeSoon() {
        volumeSave?.cancel()
        volumeSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            if Task.isCancelled { return }
            self?.saveState(controlsToo: false)
        }
    }

    // MARK: Changes

    /// Shows the change at once, then sends it. `smooth` throttles active slider drags to the
    /// recent RTT; `isFinal` cancels any pending delay and dispatches immediately on finger lift.
    /// `keepAfterLeaving` is for putting the soundbar back as it was (after a room test): those
    /// changes still go out even if the app leaves the screen straight away.
    func set(_ change: SoundbarChange, smooth: Bool = false, isFinal: Bool = false, keepAfterLeaving: Bool = false) {
        if !Demo.isDemo && !canReachNetwork {
            problem = SoundbarControl.ControlError.notOnWiFi.errorDescription
            return
        }
        let field = change.field
        let needsWake: Bool = if case .input = change, !state.power { true } else { false }
        let previousState = state
        if needsWake {
            state.power = true
            needsFullRead = true
            heldUntil["power"] = Date().addingTimeInterval(6)
            sendTasks["power"]?.cancel()
            sendTasks["power"] = nil
        }
        change.apply(to: &state)
        let changed = state != previousState
        let hadPending = sendTasks[field] != nil
        // Only a send that's still waiting is cancelled; one already on its way is left to finish.
        sendTasks[field]?.cancel()
        sendTasks[field] = nil
        if isFinal && smooth && !hadPending && !changed { return }
        state.updated = .now
        lastTap[field] = Date()
        if case .power(true) = change { needsFullRead = true }
        heldUntil[field] = Date().addingTimeInterval(needsWake ? 6 : (smooth ? 3 : 2.5))
        guard let link, !Demo.isDemo else { return }
        let wake = needsWake ? enqueueWake(via: link) : nil
        // While a slider moves, adapt throttle to recent RTT; on finger lift, flush at once.
        let interval = dragThrottle
        let elapsed = Date().timeIntervalSince(lastSent[field] ?? .distantPast)
        if smooth && !isFinal && elapsed < interval {
            let remaining = max(0.01, interval - elapsed)
            sendTasks[field] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(remaining))
                if Task.isCancelled { return }
                self?.sendTasks[field] = nil
                self?.lastSent[field] = Date()
                self?.send(change, via: link, afterWake: wake, keepAfterLeaving: keepAfterLeaving)
            }
        } else {
            lastSent[field] = Date()
            send(change, via: link, afterWake: wake, keepAfterLeaving: keepAfterLeaving)
        }
    }

    private func enqueueWake(via link: SoundbarLink) -> Task<Bool, Never> {
        let generation = (sendGeneration["power"] ?? 0) + 1
        sendGeneration["power"] = generation
        let previous = sendChain
        let epoch = sendEpoch
        let queued = Date()
        began("power")
        let wakeTask = Task<Bool, Never> { [weak self] in
            await previous?.value
            defer { self?.finished("power") }
            guard self?.sendGeneration["power"] == generation, self?.isCurrent(epoch, queued) == true else { return false }
            do {
                try await link.wake()
                self?.lastProgress = Date()
                guard let self, self.sendGeneration["power"] == generation else { return false }
                self.heldUntil["power"] = Date().addingTimeInterval(2)
                self.saveState()
                return true
            } catch {
                guard let self, self.sendGeneration["power"] == generation else { return false }
                self.problem = "Couldn't reach the soundbar."
                self.heldUntil["power"] = nil
                self.lastTap["power"] = nil
                return false
            }
        }
        sendChain = Task { _ = await wakeTask.value }
        return wakeTask
    }

    private func send(_ change: SoundbarChange, via link: SoundbarLink, afterWake wake: Task<Bool, Never>? = nil,
                      keepAfterLeaving: Bool = false) {
        let field = change.field
        let generation = (sendGeneration[field] ?? 0) + 1
        sendGeneration[field] = generation
        // Changes go out one after another so the soundbar always ends on the latest one.
        let previous = sendChain
        let epoch = sendEpoch
        let putBackEpoch = restoreEpoch
        let queued = Date()
        began(field)
        // Queued after leaving the screen (putting things back after a room test): stay awake for it.
        if !isActive { holdAwake() }
        sendChain = Task { [weak self] in
            await previous?.value
            defer { self?.finished(field) }
            if let wake, await !wake.value {
                guard let self, self.sendGeneration[field] == generation else { return }
                self.heldUntil[field] = nil
                return
            }
            // A newer value for the same setting is already queued behind this one: skip this step.
            guard self?.sendGeneration[field] == generation else { return }
            // The app has left the screen since, or the soundbar took so long that this tap is out
            // of date: drop it rather than change the soundbar out of the blue.
            let wanted = keepAfterLeaving
                ? self?.restoreEpoch == putBackEpoch && Date().timeIntervalSince(queued) < Self.restoreMaxAge
                : self?.isCurrent(epoch, queued) == true
            guard wanted else {
                self?.heldUntil[field] = nil
                self?.lastTap[field] = nil
                // Still on screen: say so rather than skip it silently.
                if let self, self.isActive, epoch == self.sendEpoch {
                    self.problem = "The soundbar was slow to answer, so a change was skipped."
                }
                return
            }
            do {
                let started = ContinuousClock.now
                try await link.apply(change)
                let elapsed = started.duration(to: .now)
                let rtt = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                guard let self else { return }
                self.lastRTT = rtt
                self.lastProgress = Date()
                // A newer value is waiting behind this one: leave the hold and saving to it.
                guard self.sendGeneration[field] == generation, self.sendTasks[field] == nil else { return }
                self.heldUntil[field] = Date().addingTimeInterval(1.5)
                // Widgets show power, mode, volume and mute; the Control Centre buttons power and mute.
                switch change {
                case .power, .muted: self.saveState()
                case .mode: self.saveState(controlsToo: false)
                case .volume: self.saveVolumeSoon()
                default: break
                }
            } catch {
                guard let self, self.sendGeneration[field] == generation else { return }
                self.problem = "Couldn't reach the soundbar."
                self.heldUntil[field] = nil
                self.lastTap[field] = nil
            }
        }
    }

    private var isSending: Bool { pending.values.contains { $0 > 0 } }

    private func began(_ field: String) { pending[field, default: 0] += 1 }

    private func finished(_ field: String) {
        let left = (pending[field] ?? 1) - 1
        pending[field] = left > 0 ? left : nil
        if !isSending { releaseAwake() }
    }

    /// Still wanted: queued since the app was last on screen, and the soundbar has been taking
    /// changes (a queue stuck behind an unresponsive soundbar goes out of date).
    private func isCurrent(_ epoch: Int, _ queued: Date) -> Bool {
        let now = Date()
        return epoch == sendEpoch && now.timeIntervalSince(queued) < Self.maxAge
            && now.timeIntervalSince(max(queued, lastProgress)) < Self.staleAfter
    }

    private func holdAwake() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Soundbar changes") { [weak self] in
            MainActor.assumeIsolated {
                // Out of time: nothing still queued may go out when the app next wakes.
                self?.sendEpoch += 1
                self?.restoreEpoch += 1
                self?.releaseAwake()
            }
        }
    }

    private func releaseAwake() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// Forgets every change that hasn't gone out yet (one already on its way still finishes).
    private func dropQueuedSends() {
        sendEpoch += 1
        for task in sendTasks.values { task.cancel() }
        sendTasks.removeAll()
        volumeSave?.cancel()
    }

    func togglePower() { set(.power(!state.power)) }

    func nudgeVolume(_ delta: Int) { set(.volume(state.volume + delta)) }

    func applyPick(_ pick: Equaliser.Pick) {
        set(.bass(pick.bass))
        set(.mid(pick.mid))
        set(.treble(pick.treble))
    }

    func apply(_ preset: Preset) {
        if !Demo.isDemo && !canReachNetwork {
            problem = SoundbarControl.ControlError.notOnWiFi.errorDescription
            return
        }
        let needsWake = !state.power
        let hold: TimeInterval = needsWake ? 6 : 4
        if needsWake {
            state.power = true
            needsFullRead = true
            heldUntil["power"] = Date().addingTimeInterval(hold)
            sendTasks["power"]?.cancel()
            sendTasks["power"] = nil
        }
        for change in preset.changes { change.apply(to: &state) }
        state.updated = .now
        for change in preset.changes {
            lastTap[change.field] = Date()
            heldUntil[change.field] = Date().addingTimeInterval(hold)
            // A slider step still waiting to go out mustn't land after the preset.
            sendTasks[change.field]?.cancel()
            sendTasks[change.field] = nil
        }
        guard let link, !Demo.isDemo else { return }
        let wake = needsWake ? enqueueWake(via: link) : nil
        // One at a time, in order: the sound mode goes first.
        for change in preset.changes { send(change, via: link, afterWake: wake) }
    }

    // MARK: Presets

    func savePreset(_ preset: Preset) {
        if let index = presets.firstIndex(where: { $0.id == preset.id }) {
            presets[index] = preset
        } else {
            presets.append(preset)
        }
        storePresets()
    }

    func deletePreset(_ preset: Preset) {
        presets.removeAll { $0.id == preset.id }
        storePresets()
    }

    func movePresets(from source: IndexSet, to destination: Int) {
        presets.move(fromOffsets: source, toOffset: destination)
        storePresets()
    }

    private func storePresets() {
        let current = presets
        Store.update { $0.presets = current }
        WidgetCenter.shared.reloadAllTimelines()
        ControlCenter.shared.reloadAllControls()
    }

    func setVolumeStep(_ step: Int) {
        volumeStep = step
        Store.update { $0.volumeStep = step }
    }

    /// Whether the soundbar's current settings match a preset.
    func matches(_ preset: Preset) -> Bool {
        if let mode = preset.mode, mode.rawValue != state.mode { return false }
        if let night = preset.night, night.rawValue != state.night { return false }
        if let dialogue = preset.dialogue, dialogue.rawValue != state.dialogue { return false }
        if let bass = preset.bass, bass != state.bass { return false }
        if let mid = preset.mid, mid != state.mid { return false }
        if let treble = preset.treble, treble != state.treble { return false }
        for (key, value) in preset.levels ?? [:] where state.levels[key] != nil && state.levels[key] != value { return false }
        if let volume = preset.volume, volume != state.volume { return false }
        return true
    }

    // MARK: Finding and choosing the soundbar

    func search() async {
        guard !isSearching else { return }
        isSearching = true
        searchFinished = false
        found = []
        searchMessage = "Looking for your soundbar…"
        let results = await Discovery.find { message in
            Task { @MainActor in SoundbarModel.shared.searchMessage = message }
        }
        found = results
        isSearching = false
        searchFinished = true
        searchMessage = results.isEmpty ? "No soundbar found." : nil
        // Only one soundbar and none chosen yet: use it.
        if soundbar == nil, results.count == 1, let only = results.first { await choose(only) }
    }

    /// Tries an address typed in by hand. Returns false if no soundbar answered there.
    func tryAddress(_ text: String) async -> Bool {
        let host = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, let info = await SoundbarLink(host: host).identify(timeout: 4) else { return false }
        await choose(info)
        return true
    }

    func choose(_ info: SoundbarInfo) async {
        soundbar = info
        connection = .connecting
        Store.update { $0.soundbar = info }
        await refreshNow()
        saveState()
        startPolling()
        await checkHalfSteps()
    }

    /// Finds out whether the soundbar keeps half steps on the equaliser: nudges the treble by
    /// half a step, reads it back, and puts it back. Done once.
    func checkHalfSteps() async {
        guard let link, !Demo.isDemo, UserDefaults.standard.object(forKey: "eqStep") == nil,
              connection == .connected, state.power else { return }
        let original = state.treble
        let probe = original + (original < Equaliser.range.upperBound ? 0.5 : -0.5)
        heldUntil["treble"] = Date().addingTimeInterval(5)
        do {
            try await link.set(SoundbarLink.Path.treble, ["type": "double_", "double_": probe])
            try? await Task.sleep(for: .milliseconds(600))
            let readBack = try await link.double(SoundbarLink.Path.treble)
            try await link.apply(.treble(original))
            let keepsHalves = abs(readBack - probe) < 0.01
            eqStep = keepsHalves ? 0.5 : 1
            UserDefaults.standard.set(eqStep, forKey: "eqStep")
        } catch {
            try? await link.apply(.treble(original))
        }
        heldUntil["treble"] = nil
    }

    func forgetSoundbar() {
        pollTask?.cancel()
        relocations = 0
        soundbar = nil
        found = []
        searchFinished = false
        state = SoundbarState()
        Store.update {
            $0.soundbar = nil
            $0.state = SoundbarState()
        }
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// Picks up a new name or firmware version after the soundbar changes.
    func refreshInfo() async {
        guard let link, let info = await link.identify(timeout: 4) else { return }
        soundbar = info
        Store.update { $0.soundbar = info }
    }

    // MARK: Screenshots

    func replace(with setup: SavedSetup, connection: Connection) {
        soundbar = setup.soundbar
        presets = setup.presets
        state = setup.state
        volumeStep = setup.volumeStep
        self.connection = connection
    }
}
