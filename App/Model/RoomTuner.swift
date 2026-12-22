import Accelerate
import AVFoundation
import Foundation

/// Works out equaliser and subwoofer settings for the room.
///
/// The phone plays pink noise (a hiss with equal energy in every octave) through the soundbar,
/// listens with its microphone from the listening seat, and compares how loud each octave
/// arrives. Octaves the room makes too loud are turned down, and quiet ones up.
enum RoomTuning {
    /// Centre frequencies of the octave bands that are measured.
    static let bands: [Double] = [31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000]

    struct Result: Equatable, Sendable {
        var bass: Double
        var mid: Double
        var treble: Double
        var sub: Int
        /// Measured level of each band relative to the middle of the range, in dB.
        var response: [Double]
    }

    enum TuneError: Error, LocalizedError, Equatable {
        case tooQuiet
        case noMicrophone
        case speakerChanged
        case notWireless

        var errorDescription: String? {
            switch self {
            case .tooQuiet: "The test sound was too quiet to measure. Turn the volume up a little and try again."
            case .speakerChanged: "The sound stopped going to the soundbar partway through, so nothing was changed. Reconnect it and try again."
            case .notWireless: "The sound is playing on this phone, not the soundbar. Close this, choose your soundbar as the speaker, and try again."
            case .noMicrophone: "Soundstage needs the microphone to hear the test sound. You can turn it on in Settings › Soundstage."
            }
        }
    }

    // MARK: Analysis (pure, so the build check can test it)

    /// Power in each octave band, in dB.
    static func bandLevels(_ samples: [Float], sampleRate: Double) -> [Double] {
        let n = 8192
        let log2n = vDSP_Length(13)
        guard samples.count >= n, let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return bands.map { _ in -200 }
        }
        defer { vDSP_destroy_fftsetup(setup) }

        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        var power = [Double](repeating: 0, count: n / 2)
        var windowed = [Float](repeating: 0, count: n)
        var real = [Float](repeating: 0, count: n / 2)
        var imag = [Float](repeating: 0, count: n / 2)

        var start = 0
        var frames = 0
        while start + n <= samples.count {
            samples.withUnsafeBufferPointer { source in
                vDSP_vmul(source.baseAddress! + start, 1, window, 1, &windowed, 1, vDSP_Length(n))
            }
            real.withUnsafeMutableBufferPointer { r in
                imag.withUnsafeMutableBufferPointer { i in
                    var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                    windowed.withUnsafeBufferPointer { w in
                        w.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { complex in
                            vDSP_ctoz(complex, 2, &split, 1, vDSP_Length(n / 2))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    for k in 1..<(n / 2) {
                        power[k] += Double(r[k] * r[k] + i[k] * i[k])
                    }
                }
            }
            start += n / 2
            frames += 1
        }

        let binWidth = sampleRate / Double(n)
        return bands.map { centre in
            let low = centre / 2.0.squareRoot()
            let high = centre * 2.0.squareRoot()
            var total = 0.0
            for k in 1..<(n / 2) {
                let f = Double(k) * binWidth
                if f >= low && f < high { total += power[k] }
            }
            // Averaged per frame, so recordings of different lengths compare fairly.
            return 10 * log10(max(total / Double(max(frames, 1)), 1e-20))
        }
    }

    /// How far the test sound stands above the room's background noise in the middle bands, in dB.
    static func margin(noise: [Double], ambient: [Double]) -> Double {
        let middle = [3, 4, 5, 6, 7] // 250 Hz to 4 kHz
        return middle.map { noise[$0] - ambient[$0] }.reduce(0, +) / Double(middle.count)
    }

    /// The test sound must be at least this far above the background noise to measure.
    static let minimumMargin = 10.0

    /// Combines measurements from several spots around the seat (averaging the sound energy, not
    /// the dB figures), so one spot where the room happens to boom or cancel doesn't decide it.
    static func average(_ spots: [[Double]]) -> [Double] {
        guard let first = spots.first else { return [] }
        return first.indices.map { band in
            let energy = spots.map { pow(10, $0[band] / 10) }.reduce(0, +) / Double(spots.count)
            return 10 * log10(max(energy, 1e-20))
        }
    }

    /// Turns measured band levels (test sound playing, and silence) into settings.
    static func corrections(noise: [Double], ambient: [Double]) throws -> Result {
        // The test sound must be well above the room's background noise in the middle bands.
        guard margin(noise: noise, ambient: ambient) >= minimumMargin else { throw TuneError.tooQuiet }

        let reference = [3, 4, 5, 6].map { noise[$0] }.reduce(0, +) / 4 // 250 Hz to 2 kHz
        let response = noise.map { $0 - reference }
        func average(_ indexes: [Int]) -> Double { indexes.map { response[$0] }.reduce(0, +) / Double(indexes.count) }

        // Correct most, not all, of each difference: rooms vary seat to seat, and gentle is safer.
        func setting(_ deviation: Double, scale: Double, range: ClosedRange<Double>) -> Double {
            min(range.upperBound, max(range.lowerBound, (-deviation * scale).rounded()))
        }
        // Phone microphones hear very little at 31 Hz, so the subwoofer is judged on 63 Hz, mostly,
        // and corrected more gently.
        let subDeviation = response[1] * 0.75 + response[0] * 0.25
        let sub = Int(setting(subDeviation, scale: 0.6, range: -6...6))
        let bass = setting(average([2, 3]), scale: 0.7, range: -6...6)
        let mid = setting(average([4, 5, 6]), scale: 0.7, range: -6...6)
        let treble = setting(average([7, 8]), scale: 0.5, range: -6...4)
        return Result(bass: bass, mid: mid, treble: treble, sub: sub, response: response)
    }

    /// Pink noise (Paul Kellet's filter), stereo, at a comfortable level.
    static func pinkNoise(seconds: Double, sampleRate: Double) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * sampleRate)),
              let channels = buffer.floatChannelData else { return nil }
        buffer.frameLength = buffer.frameCapacity
        var b0 = 0.0, b1 = 0.0, b2 = 0.0, b3 = 0.0, b4 = 0.0, b5 = 0.0, b6 = 0.0
        var generator = SystemRandomNumberGenerator()
        for i in 0..<Int(buffer.frameLength) {
            let white = Double.random(in: -1...1, using: &generator)
            b0 = 0.99886 * b0 + white * 0.0555179
            b1 = 0.99332 * b1 + white * 0.0750759
            b2 = 0.96900 * b2 + white * 0.1538520
            b3 = 0.86650 * b3 + white * 0.3104856
            b4 = 0.55000 * b4 + white * 0.5329522
            b5 = -0.7616 * b5 - white * 0.0168980
            let pink = b0 + b1 + b2 + b3 + b4 + b5 + b6 + white * 0.5362
            b6 = white * 0.115926
            let value = Float(pink * 0.08)
            channels[0][i] = value
            channels[1][i] = value
        }
        return buffer
    }

    // MARK: Is the sound going to the soundbar?

    static var outputIsWireless: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            [.airPlay, .bluetoothA2DP, .bluetoothLE].contains($0.portType)
        }
    }

    static var outputName: String? {
        AVAudioSession.sharedInstance().currentRoute.outputs.first {
            [.airPlay, .bluetoothA2DP, .bluetoothLE].contains($0.portType)
        }?.portName
    }
}

/// Plays the test sound and records what the microphone hears.
final class RoomListener: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let lock = NSLock()
    private var samples: [Float] = []
    private(set) var sampleRate: Double = 48_000

    static func requestMicrophone() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    /// Lets the test sound go to AirPlay or Bluetooth speakers while the microphone listens.
    static func prepareSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .measurement, options: [.allowAirPlay, .allowBluetoothA2DP])
        try session.setActive(true)
    }

    static func endSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func start() throws {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        sampleRate = inputFormat.sampleRate
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            guard let self, let data = buffer.floatChannelData else { return }
            let count = Int(buffer.frameLength)
            let chunk = Array(UnsafeBufferPointer(start: data[0], count: count))
            self.lock.lock()
            self.samples.append(contentsOf: chunk)
            self.lock.unlock()
        }
        let outputRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let playRate = outputRate > 0 ? outputRate : 48_000
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: playRate, channels: 2))
        try engine.start()
    }

    func playNoise() {
        let rate = player.outputFormat(forBus: 0).sampleRate
        guard let noise = RoomTuning.pinkNoise(seconds: 6, sampleRate: rate > 0 ? rate : 48_000) else { return }
        player.scheduleBuffer(noise, at: nil, options: .loops)
        player.play()
    }

    func stopNoise() {
        player.stop()
    }

    /// Everything recorded since the last call.
    func take() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        let result = samples
        samples.removeAll(keepingCapacity: true)
        return result
    }

    func stop() {
        player.stop()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}

/// Runs a whole room test and applies the result.
@MainActor
@Observable
final class RoomTuner {
    enum Phase: Equatable {
        case ready
        case starting
        case listeningToRoom
        case playing(progress: Double, spot: Int)
        case moving(spot: Int, secondsLeft: Int, progress: Double)
        case raisingVolume
        case done(RoomTuning.Result)
        case failed(String)
    }

    /// Spots measured around the seat.
    static let spots = 3

    private(set) var phase: Phase = .ready
    private var before: SoundbarState?
    private var task: Task<Void, Never>?
    /// Where the sound was going when the test sound started (always a wireless one).
    private var speaker: String?
    /// Set once the test has turned the soundbar up, so the volume always goes back.
    private var raisedVolume = false

    var isRunning: Bool {
        switch phase {
        case .starting, .listeningToRoom, .playing, .moving, .raisingVolume: true
        default: false
        }
    }

    func start() {
        task?.cancel()
        phase = .starting
        task = Task { await run() }
    }

    func cancel() {
        task?.cancel()
        task = nil
        restore()
        phase = .ready
    }

    // Timings, in seconds. Wireless speakers lag a second or two, so the first spot waits longest.
    private let firstSettle = 5.0
    private let settle = 1.0
    private let record = 6.0
    private let move = 5
    private var totalTime: Double {
        firstSettle + record + Double(Self.spots - 1) * (Double(move) + settle + record)
    }

    private func run() async {
        let model = SoundbarModel.shared
        guard await RoomListener.requestMicrophone() else {
            phase = .failed(RoomTuning.TuneError.noMicrophone.localizedDescription)
            return
        }
        // Closed or stopped while the microphone question was showing.
        guard !Task.isCancelled else { return }
        let listener = RoomListener()
        do {
            try RoomListener.prepareSession()
            // Only ever with the sound going to the soundbar, never the phone's own speaker (also on "Try again").
            // Checked before anything on the soundbar is touched, so there's nothing to put back.
            guard let output = RoomTuning.outputName else { throw RoomTuning.TuneError.notWireless }
            speaker = output
            before = model.state
            raisedVolume = false
            model.isTuning = true
            // Measure with nothing coloured: flat equaliser, subwoofer at 0, plain processing.
            model.set(.mode(.direct))
            model.set(.bass(0))
            model.set(.mid(0))
            model.set(.treble(0))
            if model.state.levels["sub"] != nil { model.set(.level("sub", 0)) }

            try listener.start()
            phase = .listeningToRoom
            try await Task.sleep(for: .seconds(2))
            let rate = listener.sampleRate
            let ambient = RoomTuning.bandLevels(listener.take(), sampleRate: rate)

            try checkSpeaker()
            listener.playNoise()
            var elapsed = 0.0
            var measured: [[Double]] = []
            var raised = false
            var spot = 0
            while spot < Self.spots {
                if spot > 0 {
                    // Time to move the phone: what the microphone hears meanwhile is thrown away.
                    for left in stride(from: move, to: 0, by: -1) {
                        phase = .moving(spot: spot + 1, secondsLeft: left, progress: elapsed / totalTime)
                        try await Task.sleep(for: .seconds(1))
                        try checkSpeaker()
                        elapsed += 1
                    }
                }
                _ = try await wait(spot == 0 ? firstSettle : settle, spot: spot, elapsed: &elapsed, listener: listener)
                let samples = try await wait(record, spot: spot, elapsed: &elapsed, listener: listener)
                let levels = RoomTuning.bandLevels(samples, sampleRate: rate)

                // Too quiet on the first spot: turn the soundbar up a little, once, and measure again.
                if spot == 0, RoomTuning.margin(noise: levels, ambient: ambient) < RoomTuning.minimumMargin {
                    guard !raised, model.state.volume < 50 else { throw RoomTuning.TuneError.tooQuiet }
                    raised = true
                    raisedVolume = true
                    phase = .raisingVolume
                    model.set(.volume(min(50, model.state.volume + 10)))
                    try await Task.sleep(for: .seconds(2))
                    elapsed = 0
                    continue
                }
                measured.append(levels)
                spot += 1
            }
            listener.stop()
            RoomListener.endSession()

            let result = try RoomTuning.corrections(noise: RoomTuning.average(measured), ambient: ambient)
            apply(result)
            phase = .done(result)
        } catch is CancellationError {
            listener.stop()
            RoomListener.endSession()
        } catch {
            listener.stop()
            RoomListener.endSession()
            restore()
            phase = .failed(error.localizedDescription)
        }
    }

    /// Stops the test if the sound no longer goes where it started (AirPlay or Bluetooth dropped out).
    private func checkSpeaker() throws {
        if let speaker, RoomTuning.outputName != speaker { throw RoomTuning.TuneError.speakerChanged }
    }

    /// Waits while the test sound plays, updating the progress, and returns what was heard.
    private func wait(_ seconds: Double, spot: Int, elapsed: inout Double, listener: RoomListener) async throws -> [Float] {
        _ = listener.take()
        var samples: [Float] = []
        var waited = 0.0
        while waited < seconds {
            try await Task.sleep(for: .milliseconds(250))
            try checkSpeaker()
            waited += 0.25
            elapsed += 0.25
            phase = .playing(progress: min(1, elapsed / totalTime), spot: spot + 1)
            let chunk = listener.take()
            samples.append(contentsOf: chunk)
        }
        return samples
    }

    /// Puts back the user's sound mode, input and volume, with the new equaliser and subwoofer level.
    private func apply(_ result: RoomTuning.Result) {
        let model = SoundbarModel.shared
        if let before {
            if let mode = before.soundMode { model.set(.mode(mode), keepAfterLeaving: true) }
            if let input = before.soundInput, input.isSelectable { model.set(.input(input), keepAfterLeaving: true) }
            if raisedVolume { model.set(.volume(before.volume), keepAfterLeaving: true) }
        }
        model.set(.bass(result.bass), keepAfterLeaving: true)
        model.set(.mid(result.mid), keepAfterLeaving: true)
        model.set(.treble(result.treble), keepAfterLeaving: true)
        if model.state.levels["sub"] != nil { model.set(.level("sub", result.sub), keepAfterLeaving: true) }
        model.tuningEnded()
    }

    /// Keeps the new settings.
    func keep() {
        before = nil
        raisedVolume = false
        phase = .ready
    }

    /// Goes back to exactly how it sounded before the test.
    func restore() {
        guard let before else { return }
        let model = SoundbarModel.shared
        if let mode = before.soundMode { model.set(.mode(mode), keepAfterLeaving: true) }
        if let input = before.soundInput, input.isSelectable { model.set(.input(input), keepAfterLeaving: true) }
        if raisedVolume || model.state.volume != before.volume { model.set(.volume(before.volume), keepAfterLeaving: true) }
        model.set(.bass(before.bass), keepAfterLeaving: true)
        model.set(.mid(before.mid), keepAfterLeaving: true)
        model.set(.treble(before.treble), keepAfterLeaving: true)
        if let sub = before.levels["sub"] { model.set(.level("sub", sub), keepAfterLeaving: true) }
        raisedVolume = false
        self.before = nil
        model.tuningEnded()
    }
}
