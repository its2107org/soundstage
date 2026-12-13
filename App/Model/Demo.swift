import Foundation

/// A pretend soundbar for screenshots, and an automatic check against a pretend soundbar
/// (used by the build checks).
enum Demo {
    private static var arguments: [String] { ProcessInfo.processInfo.arguments }
    static var isDemo: Bool { arguments.contains { $0.hasPrefix("-SoundstageDemo") } }

    /// Runs before anything loads, so the app starts with the pretend soundbar.
    @MainActor
    static func prepareIfRequested() {
        guard isDemo else { return }
        SoundbarLink.offline = true
        var setup = arguments.contains("-SoundstageDemoWelcome") ? SavedSetup() : sample()
        if arguments.contains("-SoundstageDemoOff") { setup.state.power = false }
        Store.demo = setup
        let connection: SoundbarModel.Connection = arguments.contains("-SoundstageDemoUnreachable") ? .unreachable : .connected
        SoundbarModel.shared.replace(with: setup, connection: connection)
    }

    @MainActor
    static func runIfRequested() async {
        if arguments.contains("-SoundstageSelfTest") {
            await SelfTest.run()
            return
        }
        guard isDemo else { return }
        try? await Task.sleep(for: .milliseconds(300))
        let router = Router.shared
        if arguments.contains("-SoundstageDemoSettings") { router.sheet = .settings }
        if arguments.contains("-SoundstageDemoPreset") { router.sheet = .newPreset }
        if arguments.contains("-SoundstageDemoTune") { router.sheet = .roomTune }
        if arguments.contains("-SoundstageDemoEQ") { router.scrollTarget = "eq" }
        if arguments.contains("-SoundstageDemoSpeakers") { router.scrollTarget = "speakers" }
    }

    static func sample() -> SavedSetup {
        var setup = SavedSetup()
        setup.soundbar = SoundbarInfo(host: "192.168.1.42", name: "Living Room", model: "Klipsch Cinema 1200",
                                      serial: "KC1200-0042", firmware: "2.6.1")
        setup.state = SoundbarState(power: true, volume: 32, muted: false, input: "hdmiarc", mode: "movie",
                                    night: "nightMode_0", dialogue: "dialog_1", display: "dim",
                                    bass: 2, mid: 0, treble: 1,
                                    levels: ["sub": 2, "surr_L": 0, "surr_R": 0], updated: .now)
        return setup
    }
}

/// Runs every control against the pretend soundbar (scripts/fake_soundbar.py) and writes the
/// results to Documents/selftest.json for the build check to read.
@MainActor
enum SelfTest {
    static func run() async {
        var log: [String] = []
        var passed = true
        func check(_ name: String, _ ok: Bool) {
            log.append("\(ok ? "PASS" : "FAIL") \(name)")
            if !ok { passed = false }
        }

        // 0. Room tuning maths: a pink-noise test sound measured perfectly should need no change,
        //    a boomy room should get less bass, and a too-quiet test should be refused.
        if let pink = RoomTuning.pinkNoise(seconds: 4, sampleRate: 48_000), let data = pink.floatChannelData {
            let samples = Array(UnsafeBufferPointer(start: data[0], count: Int(pink.frameLength)))
            let levels = RoomTuning.bandLevels(samples, sampleRate: 48_000)
            let flat = try? RoomTuning.corrections(noise: levels, ambient: levels.map { $0 - 40 })
            let spread = (levels[1...].max() ?? 0) - (levels[1...].min() ?? 0)
            check("pink noise measures flat (spread \(String(format: "%.1f", spread)) dB)", spread < 3)
            if let flat {
                check("flat room needs no change (\(flat.bass), \(flat.mid), \(flat.treble), sub \(flat.sub))",
                      abs(flat.bass) <= 1 && abs(flat.mid) <= 1 && abs(flat.treble) <= 1 && abs(flat.sub) <= 1)
            } else {
                check("flat room analysed", false)
            }
        } else {
            check("made pink noise", false)
        }
        // A short and a long recording of the same sound must measure the same.
        if let long = RoomTuning.pinkNoise(seconds: 6, sampleRate: 48_000), let data = long.floatChannelData {
            let all = Array(UnsafeBufferPointer(start: data[0], count: Int(long.frameLength)))
            let short = RoomTuning.bandLevels(Array(all.prefix(96_000)), sampleRate: 48_000)
            let full = RoomTuning.bandLevels(all, sampleRate: 48_000)
            let gap = zip(short, full).map { abs($0 - $1) }.max() ?? 99
            check("2 s and 6 s recordings measure alike (gap \(String(format: "%.1f", gap)) dB)", gap < 1.5)
        }
        let sine = (0..<96_000).map { Float(sin(2 * Double.pi * 1000 * Double($0) / 48_000)) }
        let sineLevels = RoomTuning.bandLevels(sine, sampleRate: 48_000)
        check("a 1 kHz tone lands in the 1 kHz band", sineLevels.firstIndex(of: sineLevels.max()!) == 5)
        let boomy = [70.0, 70, 76, 73, 70, 70, 70, 70, 66]
        if let fix = try? RoomTuning.corrections(noise: boomy, ambient: boomy.map { _ in 40 }) {
            check("boomy room gets less bass, more treble (bass \(fix.bass), treble \(fix.treble))", fix.bass < 0 && fix.treble > 0)
        } else {
            check("boomy room analysed", false)
        }
        // Averaging three spots: one spot with a 12 dB boom at 125 Hz is softened, not copied.
        let spotA = [70.0, 70, 82, 70, 70, 70, 70, 70, 70]
        let spotB = [70.0, 70, 70, 70, 70, 70, 70, 70, 70]
        let averaged = RoomTuning.average([spotA, spotB, spotB])
        check("averaging spots softens one spot's boom (125 Hz \(String(format: "%.1f", averaged[2])) dB)",
              averaged[2] > 72 && averaged[2] < 79 && abs(averaged[4] - 70) < 0.01)
        do {
            _ = try RoomTuning.corrections(noise: boomy, ambient: boomy.map { $0 - 4 })
            check("too-quiet test refused", false)
        } catch {
            check("too-quiet test refused", true)
        }

        let model = SoundbarModel.shared
        model.forgetSoundbar()

        // 1. Finding it, without being told where it is.
        let found = await Discovery.find()
        check("found the soundbar on the network (\(found.map(\.host).joined(separator: ", ")))", !found.isEmpty)
        let soundbar = found.first { $0.model.contains("Cinema") } ?? found.first
        if let soundbar {
            check("it reports its name and model (\(soundbar.name), \(soundbar.model))", soundbar.name == "Living Room" && soundbar.model.contains("Cinema 1200"))
            await model.choose(soundbar)
        } else if await model.tryAddress("127.0.0.1") {
            log.append("NOTE fell back to the address typed in by hand")
        }
        check("connected", model.connection == .connected)

        // 2. Every control, through the same path Siri, widgets and Control Centre use.
        let steps: [(String, [SoundbarChange])] = [
            ("power on", [.power(true)]),
            ("volume", [.volume(37)]),
            ("mute", [.muted(true)]),
            ("unmute", [.muted(false)]),
            ("input", [.input(.hdmi1)]),
            ("sound mode", [.mode(.music)]),
            ("night mode", [.night(.high)]),
            ("dialogue", [.dialogue(.medium)]),
            ("equaliser", [.bass(3), .mid(-2), .treble(1)]),
            ("speaker levels", [.level("sub", 4), .level("surr_L", -1), .level("surr_R", 2)]),
            ("display", [.display(.dim)])
        ]
        for (name, changes) in steps {
            do {
                try await SoundbarControl.perform(changes, wakeIfNeeded: false)
                check("sent \(name)", true)
            } catch {
                check("sent \(name): \(error.localizedDescription)", false)
            }
        }

        // 3. Read everything back from the soundbar itself.
        do {
            let state = try await SoundbarControl.refresh()
            check("power is on", state.power)
            check("volume is 37 (\(state.volume))", state.volume == 37)
            check("not muted", !state.muted)
            check("input is HDMI 1 (\(state.input))", state.input == "hdmi1")
            check("mode is Music (\(state.mode))", state.mode == "music")
            check("night mode is high (\(state.night))", state.nightLevel == .high)
            check("dialogue is medium (\(state.dialogue))", state.dialogueLevel == .medium)
            check("equaliser is +3 / -2 / +1 (\(state.bass) / \(state.mid) / \(state.treble))", state.bass == 3 && state.mid == -2 && state.treble == 1)
            check("speaker levels (\(state.levels))", state.levels["sub"] == 4 && state.levels["surr_L"] == -1 && state.levels["surr_R"] == 2)
            check("display is dim (\(state.display))", state.displayLevel == .dim)
        } catch {
            check("read back: \(error.localizedDescription)", false)
        }

        // 3b. Does it keep half steps on the equaliser? (The pretend one does.)
        await model.refreshNow()
        await model.checkHalfSteps()
        let treble = try? await SoundbarControl.refresh().treble
        check("equaliser half steps detected (step \(model.eqStep)), treble put back (\(treble ?? -99))", model.eqStep == 0.5 && treble == 1)

        // 4. Volume buttons, a preset, and the power switch.
        do {
            let up = try await SoundbarControl.nudgeVolume(up: true, by: 4)
            check("volume up (\(up.volume))", up.volume == 41)
            let late = Preset.defaults[1]
            try await SoundbarControl.apply(late)
            let state = try await SoundbarControl.refresh()
            check("Late night preset (\(state.mode), \(state.night), sub \(state.levels["sub"] ?? 99))",
                  state.mode == "movie" && state.nightLevel == .high && state.levels["sub"] == -3)
            try await SoundbarControl.togglePower()
            let off = try await SoundbarControl.refresh()
            check("power off", !off.power)
            // Changing the mode while off wakes it first.
            try await SoundbarControl.perform(.mode(.game))
            let woken = try await SoundbarControl.refresh()
            check("waking for a mode change", woken.power && woken.mode == "game")
        } catch {
            check("buttons and presets: \(error.localizedDescription)", false)
        }

        // 5. The app's own controls (sliders) reach the soundbar.
        model.set(.volume(20), smooth: true)
        model.set(.volume(22), smooth: true)
        model.set(.volume(25), smooth: true)
        try? await Task.sleep(for: .seconds(1.5))
        let final = try? await SoundbarControl.refresh()
        check("slider ends on the last value (\(final?.volume ?? -1))", final?.volume == 25)

        let result: [String: Any] = ["result": passed ? "all passed" : "failed", "log": log]
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]),
           let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("selftest.json") {
            try? data.write(to: url)
        }
    }
}
