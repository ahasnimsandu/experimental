// clarityd.swift — CLARITY host enhancement daemon.
// Chains:
//   uplink   : buds mic (16k mono)  -> NR -> EQ -> exciter -> AGC -> limiter -> BlackHole (48k st)
//   downlink : BlackHole (48k st)   -> profile EQ -> loudness -> precomp -> limiter -> buds (A2DP)
//   file     : offline processing of WAVs through either chain (for A/B measurement)
//   selftest : synthetic-signal DSP validation (no audio devices touched)
import AVFoundation
import Accelerate
import CoreAudio
import Darwin

// MARK: - Small utils

func die(_ msg: String) -> Never {
    FileHandle.standardError.write(("error: " + msg + "\n").data(using: .utf8)!)
    exit(1)
}

func now() -> Double { Date().timeIntervalSince1970 }

// MARK: - Biquad (RBJ cookbook)

struct Biquad {
    var b0: Float, b1: Float, b2: Float, a1: Float, a2: Float
    var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0

    @inline(__always)
    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x; y2 = y1; y1 = y
        return y
    }

    mutating func reset() { x1 = 0; x2 = 0; y1 = 0; y2 = 0 }

    static func highpass(fs: Float, f0: Float, q: Float) -> Biquad {
        let w0 = 2 * Float.pi * f0 / fs
        let cw = cos(w0), sw = sin(w0)
        let alpha = sw / (2 * q)
        let a0 = 1 + alpha
        return Biquad(b0: (1 + cw) / 2 / a0, b1: -(1 + cw) / a0, b2: (1 + cw) / 2 / a0,
                      a1: -2 * cw / a0, a2: (1 - alpha) / a0)
    }

    static func lowpass(fs: Float, f0: Float, q: Float) -> Biquad {
        let w0 = 2 * Float.pi * f0 / fs
        let cw = cos(w0), sw = sin(w0)
        let alpha = sw / (2 * q)
        let a0 = 1 + alpha
        return Biquad(b0: (1 - cw) / 2 / a0, b1: (1 - cw) / a0, b2: (1 - cw) / 2 / a0,
                      a1: -2 * cw / a0, a2: (1 - alpha) / a0)
    }

    static func peaking(fs: Float, f0: Float, gainDB: Float, q: Float) -> Biquad {
        let A = pow(10, gainDB / 40)
        let w0 = 2 * Float.pi * f0 / fs
        let cw = cos(w0), sw = sin(w0)
        let alpha = sw / (2 * q)
        let a0 = 1 + alpha / A
        return Biquad(b0: (1 + alpha * A) / a0, b1: -2 * cw / a0, b2: (1 - alpha * A) / a0,
                      a1: -2 * cw / a0, a2: (1 - alpha / A) / a0)
    }

    static func highShelf(fs: Float, f0: Float, gainDB: Float) -> Biquad {
        let A = pow(10, gainDB / 40)
        let w0 = 2 * Float.pi * f0 / fs
        let cw = cos(w0)
        let alpha = sw_alpha(fs: fs, f0: f0)
        let twoSqAalpha = 2 * sqrt(A) * alpha
        let a0 = (A + 1) + (A - 1) * cw + twoSqAalpha
        return Biquad(
            b0: (A * ((A + 1) + (A - 1) * cw + twoSqAalpha)) / a0,
            b1: (-2 * A * ((A - 1) + (A + 1) * cw)) / a0,
            b2: (A * ((A + 1) + (A - 1) * cw - twoSqAalpha)) / a0,
            a1: (2 * ((A - 1) - (A + 1) * cw)) / a0,
            a2: ((A + 1) + (A - 1) * cw - twoSqAalpha) / a0)
    }

    // RBJ high-shelf alpha with Q = 1/sqrt(2)
    private static func sw_alpha(fs: Float, f0: Float) -> Float {
        let w0 = 2 * Float.pi * f0 / fs
        return sin(w0) / 2 * sqrt((pow(10, 0 / 40) + 1 / pow(10, 0 / 40)) * (1 / 0.9 - 1) + 2)
    }
}

// MARK: - AGC (upward compression + downward compression)

struct AGC {
    let threshold: Float
    let ratioDown: Float
    let upExponent: Float
    let maxGain: Float
    let attack: Float
    let release: Float
    var env: Float = 0
    var gain: Float = 1

    init(thresholdDB: Float = -22, ratioDown: Float = 3, upExponent: Float = 0.35,
         maxGainDB: Float = 12, atkMS: Float = 5, relMS: Float = 120, fs: Float) {
        threshold = pow(10, thresholdDB / 20)
        self.ratioDown = ratioDown
        self.upExponent = upExponent
        maxGain = pow(10, maxGainDB / 20)
        attack = exp(-1 / (atkMS / 1000 * fs))
        release = exp(-1 / (relMS / 1000 * fs))
    }

    @inline(__always)
    mutating func process(_ x: Float) -> Float {
        let ax = fabsf(x)
        env = ax > env ? ax + (env - ax) * attack : ax + (env - ax) * release
        var target: Float = 1
        if env > threshold {
            target = pow(threshold / env, 1 - 1 / ratioDown)
        } else if env > 1e-7 {
            target = min(pow(threshold / env, upExponent), maxGain)
        }
        gain = target < gain ? target + (gain - target) * attack
                             : target + (gain - target) * release
        return x * gain
    }
}

// MARK: - Peak limiter

struct Limiter {
    let ceiling: Float
    let attack: Float
    let release: Float
    var env: Float = 0
    var gain: Float = 1

    init(ceilingDB: Float = -1, atkMS: Float = 0.5, relMS: Float = 50, fs: Float) {
        ceiling = pow(10, ceilingDB / 20)
        attack = exp(-1 / (atkMS / 1000 * fs))
        release = exp(-1 / (relMS / 1000 * fs))
    }

    @inline(__always)
    mutating func process(_ x: Float) -> Float {
        let ax = fabsf(x)
        env = ax > env ? ax + (env - ax) * attack : ax + (env - ax) * release
        let target = env > ceiling ? ceiling / env : 1
        gain = target < gain ? target + (gain - target) * attack
                             : target + (gain - target) * release
        let y = x * gain
        if y > ceiling { return ceiling }
        if y < -ceiling { return -ceiling }
        return y
    }
}

// MARK: - Loudness normalizer (BS.1770-lite)

struct LoudnessNorm {
    let targetRMS: Float
    let minGain: Float
    let maxGain: Float
    let smooth: Float
    var ms: Float = 0
    var gain: Float = 1

    init(targetDBFS: Float = -20, clampDB: Float = 6, smoothMS: Float = 500, fs: Float) {
        targetRMS = pow(10, targetDBFS / 20)
        minGain = pow(10, -clampDB / 20)
        maxGain = pow(10, clampDB / 20)
        smooth = exp(-1 / (smoothMS / 1000 * fs))
    }

    @inline(__always)
    mutating func process(_ x: Float) -> Float {
        ms = x * x + (ms - x * x) * smooth
        let rms = sqrtf(max(ms, 1e-12))
        var target = targetRMS / rms
        if target > maxGain { target = maxGain }
        if target < minGain { target = minGain }
        gain = target + (gain - target) * smooth
        return x * gain
    }

    mutating func linkedProcess(_ l: Float, _ r: Float) -> (Float, Float) {
        let mid = (l + r) * 0.5
        ms = mid * mid + (ms - mid * mid) * smooth
        let rms = sqrtf(max(ms, 1e-12))
        var target = targetRMS / rms
        if target > maxGain { target = maxGain }
        if target < minGain { target = minGain }
        gain = target + (gain - target) * smooth
        return (l * gain, r * gain)
    }
}

// MARK: - Spectral subtracting denoiser (vDSP real FFT, OLA)

final class SpectralDenoiser {
    let n: Int
    let hop: Int
    let log2n: vDSP_Length
    let fs: Float
    private var setup: FFTSetup
    private let window: [Float]
    private let winNorm: Float
    private var inputFIFO: [Float] = []
    private var ola: [Float]
    private var outFIFO: [Float] = []
    private var noiseFloor: [Float]
    private var gainSmooth: [Float]
    private var realp: [Float]
    private var imagp: [Float]
    private let overSub: Float = 1.5
    private let floorGain: Float = 0.1        // -20 dB
    private var bbLevel: Float = 0.05         // broadband noise level (fast-up / slow-down EMA)
    private let gSmooth: Float = 0.55
    private var ifftScale: Float = 1

    init(fs: Float, fftSize: Int = 512, hopSize: Int? = nil) {
        precondition(fftSize.nonzeroBitCount == 1, "fftSize must be power of 2")
        n = fftSize
        hop = hopSize ?? fftSize / 2
        log2n = vDSP_Length(log2(Double(n)))
        self.fs = fs
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!

        var w = [Float](repeating: 0, count: n)
        for i in 0..<n { w[i] = 0.5 * (1 - cos(2 * Float.pi * Float(i) / Float(n))) }
        window = w

        // OLA normalization: analysis+synthesis windows accumulate w^2;
        // steady-state overlap sum = sum(w^2) / hop
        var sumSq: Float = 0
        for v in w { sumSq += v * v }
        winNorm = max(sumSq / Float(hop), 1e-6)

        ola = [Float](repeating: 0, count: n)
        noiseFloor = [Float](repeating: 0.05, count: n / 2)
        gainSmooth = [Float](repeating: 1, count: n / 2)
        realp = [Float](repeating: 0, count: n / 2)
        imagp = [Float](repeating: 0, count: n / 2)

        // calibrate inverse-FFT scale with an impulse round-trip (safe nested pointers)
        var imp = [Float](repeating: 0, count: n)
        imp[0] = 1
        var measured: Float = 0
        imp.withUnsafeMutableBufferPointer { ib in
            realp.withUnsafeMutableBufferPointer { rb in
                imagp.withUnsafeMutableBufferPointer { mb in
                    ib.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { cpx in
                        var sc = DSPSplitComplex(realp: rb.baseAddress!, imagp: mb.baseAddress!)
                        vDSP_ctoz(cpx, 2, &sc, 1, vDSP_Length(n / 2))
                        vDSP_fft_zrip(setup, &sc, 1, log2n, FFTDirection(FFT_FORWARD))
                        vDSP_fft_zrip(setup, &sc, 1, log2n, FFTDirection(FFT_INVERSE))
                        vDSP_ztoc(&sc, 1, cpx, 2, vDSP_Length(n / 2))
                    }
                    measured = ib[0]
                }
            }
        }
        ifftScale = measured != 0 ? 1.0 / measured : 1.0
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    /// Streaming entry: returns completed output samples.
    func processManaged(_ x: [Float]) -> [Float] {
        inputFIFO.append(contentsOf: x)
        while inputFIFO.count >= n {
            let frame = Array(inputFIFO[0..<n])
            inputFIFO.removeFirst(hop)
            denoiseFrame(frame)
        }
        let out = outFIFO
        outFIFO.removeAll(keepingCapacity: true)
        return out
    }

    private func denoiseFrame(_ frame: [Float]) {
        // window
        var winFrame = [Float](repeating: 0, count: n)
        vDSP_vmul(frame, 1, window, 1, &winFrame, 1, vDSP_Length(n))

        // pack & forward FFT
        winFrame.withUnsafeBufferPointer { src in
            src.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { cpx in
                realp.withUnsafeMutableBufferPointer { rb in
                    imagp.withUnsafeMutableBufferPointer { mb in
                        var sc = DSPSplitComplex(realp: rb.baseAddress!, imagp: mb.baseAddress!)
                        vDSP_ctoz(cpx, 2, &sc, 1, vDSP_Length(n / 2))
                    }
                }
            }
        }
        realp.withUnsafeMutableBufferPointer { rb in
            imagp.withUnsafeMutableBufferPointer { mb in
                var sc = DSPSplitComplex(realp: rb.baseAddress!, imagp: mb.baseAddress!)
                vDSP_fft_zrip(setup, &sc, 1, log2n, FFTDirection(FFT_FORWARD))

                let bins = n / 2
                // pass 1: broadband noise level = mean magnitude across bins.
                // Fast when noise appears (0.25/frame ≈ 4 frames), slow when it clears
                // (0.995/frame ≈ 3 s) so residual reverb doesn't pump the gate.
                var sum: Float = 0
                for k in 0..<bins {
                    if k == 0 { sum += fabsf(rb[0]) }
                    else { sum += (rb[k] * rb[k] + mb[k] * mb[k]).squareRoot() }
                }
                let meanMag = sum / Float(bins) + 1e-12
                if meanMag > bbLevel { bbLevel += (meanMag - bbLevel) * 0.25 }
                else { bbLevel = bbLevel * 0.995 + meanMag * 0.005 }
                // pass 2: attenuate bins sitting below the broadband noise level.
                // Speech/music harmonics tower over the mean and pass untouched;
                // dense stationary noise sits at the mean and gets gated to -20 dB.
                let nf = bbLevel
                for k in 0..<bins {
                    var mag: Float
                    if k == 0 { mag = fabsf(rb[0]) + 1e-12 }
                    else { mag = (rb[k] * rb[k] + mb[k] * mb[k]).squareRoot() + 1e-12 }
                    noiseFloor[k] = nf
                    var g = (mag - overSub * nf) / mag
                    if g < floorGain { g = floorGain }
                    g = gSmooth * gainSmooth[k] + (1 - gSmooth) * g
                    gainSmooth[k] = g
                    rb[k] *= g
                    mb[k] *= g
                }

                vDSP_fft_zrip(setup, &sc, 1, log2n, FFTDirection(FFT_INVERSE))
            }
        }

        // unpack, scale, synthesis window, OLA
        var synth = [Float](repeating: 0, count: n)
        synth.withUnsafeMutableBufferPointer { db in
            db.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { cpx in
                realp.withUnsafeMutableBufferPointer { rb in
                    imagp.withUnsafeMutableBufferPointer { mb in
                        var sc = DSPSplitComplex(realp: rb.baseAddress!, imagp: mb.baseAddress!)
                        vDSP_ztoc(&sc, 1, cpx, 2, vDSP_Length(n / 2))
                    }
                }
            }
        }
        if ifftScale != 1 {
            vDSP_vsmul(synth, 1, [ifftScale], &synth, 1, vDSP_Length(n))
        }
        for i in 0..<n { ola[i] += synth[i] * window[i] }

        // emit first hop samples, normalized
        let inv = 1.0 / winNorm
        for i in 0..<hop { outFIFO.append(ola[i] * inv) }
        ola.removeFirst(hop)
        ola.append(contentsOf: [Float](repeating: 0, count: hop))
    }
}

// MARK: - Harmonic exciter (air band synthesis)

struct Exciter {
    var hp1: Biquad, lp1: Biquad
    var hp2: Biquad
    let mix: Float
    let drive: Float

    init(fs: Float, mixDB: Float = -20, drive: Float = 2.5) {
        hp1 = .highpass(fs: fs, f0: 1500, q: 0.707)
        lp1 = .lowpass(fs: fs, f0: 5000, q: 0.707)
        hp2 = .highpass(fs: fs, f0: 7000, q: 0.707)
        mix = pow(10, mixDB / 20)
        self.drive = drive
    }

    @inline(__always)
    mutating func process(_ x: Float) -> Float {
        let band = lp1.process(hp1.process(x))
        let driven = tanhf(band * drive)
        let air = hp2.process(driven)
        return x + air * mix
    }
}

// MARK: - Uplink chain (mic -> virtual mic)

final class UplinkChain {
    let inFormat: AVAudioFormat
    let outFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var nr: SpectralDenoiser
    private var eqHP: Biquad, eqMud: Biquad, eqPresence: Biquad, eqAir: Biquad
    private var exciter: Exciter
    private var agc: AGC
    private var limiter: Limiter
    private let fsProc: Float = 48000

    init(inFormat: AVAudioFormat, outFormat: AVAudioFormat) {
        self.inFormat = inFormat
        self.outFormat = outFormat
        nr = SpectralDenoiser(fs: Float(inFormat.sampleRate),
                              fftSize: inFormat.sampleRate >= 32000 ? 1024 : 512)
        let fs = fsProc
        eqHP = .highpass(fs: fs, f0: 90, q: 0.707)
        eqMud = .peaking(fs: fs, f0: 250, gainDB: -1.5, q: 1.2)
        eqPresence = .peaking(fs: fs, f0: 3000, gainDB: 2.5, q: 1.0)
        eqAir = .highShelf(fs: fs, f0: 11000, gainDB: 2.0)
        exciter = Exciter(fs: fs)
        agc = AGC(fs: fs)
        limiter = Limiter(fs: fs)
        if Float(inFormat.sampleRate) != fsProc || inFormat.channelCount != 1 {
            let mono48 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(fsProc),
                                       channels: 1, interleaved: false)!
            converter = AVAudioConverter(from: inFormat, to: mono48)
        }
    }

    /// mono Float samples at input rate -> mono Float samples at 48k (EQ/exciter/AGC/limiter after upsample)
    func processMono(_ x: [Float]) -> [Float] {
        guard !x.isEmpty else { return [] }
        let cleaned = nr.processManaged(x)
        if cleaned.isEmpty { return [] }

        var up: [Float]
        if let cv = converter {
            let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat,
                                         frameCapacity: AVAudioFrameCount(cleaned.count))!
            if let dst = inBuf.floatChannelData {
                let ch = Int(inFormat.channelCount)
                for c in 0..<ch { for i in 0..<cleaned.count { dst[c][i] = cleaned[i] } }
            }
            inBuf.frameLength = AVAudioFrameCount(cleaned.count)
            let ratio = fsProc / Float(inFormat.sampleRate)
            let outCap = AVAudioFrameCount(Double(cleaned.count) * Double(ratio) + 4096)
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: cv.outputFormat, frameCapacity: outCap) else {
                return []
            }
            var provided = false
            var error: NSError?
            let status = cv.convert(to: outBuf, error: &error) { _, outStatus in
                if provided { outStatus.pointee = .noDataNow; return nil }
                provided = true
                outStatus.pointee = .haveData
                return inBuf
            }
            if let e = error { die("upsample: \(e.localizedDescription)") }
            _ = status
            let n = Int(outBuf.frameLength)
            up = []
            if let oc = outBuf.floatChannelData {
                for i in 0..<n { up.append(oc[0][i]) }
            }
        } else {
            up = cleaned
        }
        if up.isEmpty { return [] }

        var out = [Float](repeating: 0, count: up.count)
        for i in 0..<up.count {
            var s = up[i]
            s = eqHP.process(s)
            s = eqMud.process(s)
            s = eqPresence.process(s)
            s = eqAir.process(s)
            s = exciter.process(s)
            s = agc.process(s)
            s = limiter.process(s)
            out[i] = s
        }
        return out
    }

    func flush() -> [Float] {
        processMono([Float](repeating: 0, count: 1024))
    }
}

// MARK: - Downlink chain (system audio -> buds)

final class DownlinkChain {
    let fs: Float
    private var eqA: [Biquad] = []
    private var eqB: [Biquad] = []
    private var eqC: [Biquad] = []
    private var pre: [Biquad] = []
    private var loud: LoudnessNorm
    private var limL: Limiter, limR: Limiter
    private let channels: Int

    enum Profile { case voice, music, flat }

    init(format: AVAudioFormat, profile: Profile, precomp: Bool) {
        fs = Float(format.sampleRate)
        channels = Int(format.channelCount)
        for _ in 0..<channels {
            switch profile {
            case .voice:
                eqA.append(.highpass(fs: fs, f0: 80, q: 0.707))
                eqB.append(.peaking(fs: fs, f0: 250, gainDB: -1.5, q: 1.0))
                eqC.append(.peaking(fs: fs, f0: 3000, gainDB: 2.5, q: 1.0))
            case .music:
                eqA.append(.highpass(fs: fs, f0: 35, q: 0.707))
                eqB.append(.peaking(fs: fs, f0: 400, gainDB: -1.0, q: 1.0))
                eqC.append(.peaking(fs: fs, f0: 3000, gainDB: 1.5, q: 0.8))
            case .flat:
                eqA.append(.highpass(fs: fs, f0: 30, q: 0.707))
                eqB.append(.peaking(fs: fs, f0: 1000, gainDB: 0, q: 1.0))
                eqC.append(.peaking(fs: fs, f0: 1000, gainDB: 0, q: 1.0))
            }
            pre.append(precomp ? .highShelf(fs: fs, f0: 12000, gainDB: 1.5)
                               : Biquad(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0))
        }
        loud = LoudnessNorm(fs: fs)
        limL = Limiter(fs: fs)
        limR = Limiter(fs: fs)
    }

    func processInterleaved(_ x: [Float]) -> [Float] {
        let ch = channels
        var out = [Float](repeating: 0, count: x.count)
        let frames = x.count / ch
        for f in 0..<frames {
            let base = f * ch
            for c in 0..<ch {
                var s = x[base + c]
                s = eqA[c].process(s)
                s = eqB[c].process(s)
                s = eqC[c].process(s)
                s = pre[c].process(s)
                out[base + c] = s
            }
            if ch >= 2 {
                let (nl, nr) = loud.linkedProcess(out[base], out[base + 1])
                out[base] = limL.process(nl)
                out[base + 1] = limR.process(nr)
                for c in 2..<ch { out[base + c] = limL.process(out[base + c]) }
            } else {
                out[base] = limL.process(loud.process(out[base]))
            }
        }
        return out
    }
}

// MARK: - CoreAudio helpers

func findDevice(containing name: String) -> AudioObjectID? {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return nil }
    let count = Int(size) / MemoryLayout<AudioObjectID>.size
    var ids = [AudioObjectID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return nil }
    for id in ids {
        var nameAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceNameCFString,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
        var nameSize = UInt32(MemoryLayout<CFString>.size)
        var cfName: CFString?
        guard AudioObjectGetPropertyData(id, &nameAddr, 0, nil, &nameSize, &cfName) == noErr else { continue }
        guard let s = cfName as String? else { continue }
        if s.localizedCaseInsensitiveContains(name) { return id }
    }
    return nil
}

func hasStreams(_ id: AudioObjectID, input: Bool) -> Bool {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                          mScope: input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput,
                                          mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return false }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return false }
    let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    for buf in list where buf.mNumberChannels > 0 { return true }
    return false
}

func setDevice(_ id: AudioObjectID, on unit: AudioUnit) {
    var varID = id
    let rc = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioObjectPropertyScopeGlobal, 0,
                                  &varID, UInt32(MemoryLayout<AudioObjectID>.size))
    if rc != noErr { die("setDevice failed rc=\(rc)") }
}

// MARK: - File processing mode

func processFile(input: String, output: String, chainName: String, profile: String, precomp: Bool) {
    let inURL = URL(fileURLWithPath: input)
    guard let inFile = try? AVAudioFile(forReading: inURL) else { die("cannot open \(input)") }
    let inFmt = inFile.processingFormat
    print("[file] in: \(input) \(Int(inFmt.sampleRate))Hz \(inFmt.channelCount)ch")

    var outChain: UplinkChain?
    var dlChain: DownlinkChain?
    var outFmt: AVAudioFormat

    if chainName == "uplink" {
        let monoFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inFmt.sampleRate,
                                    channels: 1, interleaved: false)!
        outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                               channels: 2, interleaved: false)!
        outChain = UplinkChain(inFormat: inFmt.channelCount == 1 ? inFmt : monoFmt, outFormat: outFmt)
    } else {
        outFmt = inFmt
        dlChain = DownlinkChain(format: inFmt, profile: DownlinkChain.Profile(string: profile),
                                precomp: precomp)
    }

    let outURL = URL(fileURLWithPath: output)
    guard let outFile = try? AVAudioFile(forWriting: outURL, settings: [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: outFmt.sampleRate,
        AVNumberOfChannelsKey: outFmt.channelCount,
        AVLinearPCMBitDepthKey: 24,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false
    ]) else { die("cannot create \(output)") }

    let chunk = 4096
    var totalIn: Int64 = 0, totalOut: Int64 = 0
    var sumInSq: Double = 0, sumOutSq: Double = 0
    var peakIn: Float = 0, peakOut: Float = 0
    var hfIn: Double = 0, hfOut: Double = 0
    var prevIn: Float = 0, prevOut: Float = 0

    while true {
        guard let buf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(chunk)) else { break }
        do { try inFile.read(into: buf) } catch { break }
        let n = Int(buf.frameLength)
        if n == 0 { break }
        guard let src = buf.floatChannelData else { break }
        let ch = Int(inFmt.channelCount)

        for f in 0..<n {
            let s = src[0][f]
            sumInSq += Double(s * s)
            if fabsf(s) > peakIn { peakIn = fabsf(s) }
            let d = s - prevIn; prevIn = s
            hfIn += Double(d * d)
        }
        totalIn += Int64(n)

        if let uc = outChain {
            var mono = [Float](repeating: 0, count: n)
            if ch == 1 {
                for f in 0..<n { mono[f] = src[0][f] }
            } else {
                for f in 0..<n {
                    var acc: Float = 0
                    for c in 0..<ch { acc += src[c][f] }
                    mono[f] = acc / Float(ch)
                }
            }
            let processed = uc.processMono(mono)
            if !processed.isEmpty {
                let m = processed.count
                guard let ob = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: AVAudioFrameCount(m)) else { continue }
                guard let od = ob.floatChannelData else { continue }
                for f in 0..<m {
                    od[0][f] = processed[f]
                    od[1][f] = processed[f]
                    let s = processed[f]
                    sumOutSq += Double(s * s)
                    if fabsf(s) > peakOut { peakOut = fabsf(s) }
                    let d = s - prevOut; prevOut = s
                    hfOut += Double(d * d)
                }
                ob.frameLength = AVAudioFrameCount(m)
                try? outFile.write(from: ob)
                totalOut += Int64(m)
            }
        } else if let dc = dlChain {
            var inter = [Float](repeating: 0, count: n * ch)
            for f in 0..<n { for c in 0..<ch { inter[f * ch + c] = src[c][f] } }
            let processed = dc.processInterleaved(inter)
            guard let ob = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: AVAudioFrameCount(n)) else { continue }
            guard let od = ob.floatChannelData else { continue }
            for f in 0..<n { for c in 0..<ch { od[c][f] = processed[f * ch + c] } }
            for f in 0..<n {
                let s = processed[f * ch]
                sumOutSq += Double(s * s)
                if fabsf(s) > peakOut { peakOut = fabsf(s) }
                let d = s - prevOut; prevOut = s
                hfOut += Double(d * d)
            }
            try? outFile.write(from: ob)
            totalOut += Int64(n)
        }
    }

    if let uc = outChain {
        let tail = uc.flush()
        if !tail.isEmpty {
            let m = tail.count
            if let ob = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: AVAudioFrameCount(m)),
               let od = ob.floatChannelData {
                for f in 0..<m { od[0][f] = tail[f]; od[1][f] = tail[f] }
                ob.frameLength = AVAudioFrameCount(m)
                try? outFile.write(from: ob)
                totalOut += Int64(m)
            }
        }
    }

    let inRMS = sqrt(sumInSq / Double(max(totalIn, 1)))
    let outRMS = sqrt(sumOutSq / Double(max(totalOut, 1)))
    print(String(format: "[file] frames in=%lld out=%lld", totalIn, totalOut))
    print(String(format: "[file] RMS  in=%6.1f dBFS  out=%6.1f dBFS  (delta %+.1f dB)",
                 20 * log10(inRMS + 1e-12), 20 * log10(outRMS + 1e-12),
                 20 * log10((outRMS + 1e-12) / (inRMS + 1e-12))))
    print(String(format: "[file] peak in=%6.1f dBFS  out=%6.1f dBFS",
                 20 * log10(Double(peakIn) + 1e-12), 20 * log10(Double(peakOut) + 1e-12)))
    let hfRatioIn = hfIn / (sumInSq + 1e-12), hfRatioOut = hfOut / (sumOutSq + 1e-12)
    print(String(format: "[file] brightness (HF diff-energy ratio) in=%.4f out=%.4f (x%.2f)",
                 hfRatioIn, hfRatioOut, hfRatioOut / (hfRatioIn + 1e-12)))
    print("[file] wrote \(output)")
}

extension DownlinkChain.Profile {
    init(string s: String) {
        switch s {
        case "voice": self = .voice
        case "flat": self = .flat
        default: self = .music
        }
    }
}

// MARK: - Self test (no devices)

func selftest() {
    print("[selftest] running DSP validation…")
    var fail = 0

    // 1) Biquad sanity: HP at 1kHz should attenuate 100Hz heavily, pass 1kHz
    var hp = Biquad.highpass(fs: 48000, f0: 1000, q: 0.707)
    func toneRMS(_ f: Float, _ b: inout Biquad, ms: Int = 100) -> Float {
        var sq: Float = 0, cnt = 0
        let step = 2 * Float.pi * f / 48000
        var ph: Float = 0
        for _ in 0..<(48 * ms) {
            let y = b.process(sin(ph)); ph += step
            sq += y * y; cnt += 1
        }
        return sqrt(sq / Float(cnt))
    }
    let at100 = toneRMS(100, &hp)
    hp.reset()
    let at1k = toneRMS(1000, &hp)
    let atten = 20 * log10((at1k + 1e-12) / (at100 + 1e-12))   // positive = 100 Hz rejected
    print(String(format: "[selftest] HP@1k: 100Hz atten = %.1f dB (expect > 30dB) %@", atten, atten > 30 ? "PASS" : "FAIL"))
    if atten <= 30 { fail += 1 }

    // 2) Limiter ceiling
    var lim = Limiter(ceilingDB: -1, fs: 48000)
    var peak: Float = 0
    for i in 0..<48000 {
        let x: Float = (i < 24000) ? 2.0 : sin(Float(i) * 0.1)
        let y = lim.process(x)
        if fabsf(y) > peak { peak = fabsf(y) }
    }
    let ceilV: Float = powf(10, -1.0 / 20)
    print(String(format: "[selftest] limiter peak = %.4f (ceiling %.4f) %@", peak, ceilV, peak <= ceilV * 1.001 ? "PASS" : "FAIL"))
    if peak > ceilV * 1.001 { fail += 1 }

    // 3) Denoiser: stationary noise should drop
    let nr = SpectralDenoiser(fs: 16000, fftSize: 512)
    var seed: UInt64 = 0xDEADBEEF
    func rnd() -> Float {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Float(Int64(bitPattern: seed >> 33) % 20000) / 10000 - 1
    }
    var noiseIn: [Float] = []
    for _ in 0..<16000 * 3 { noiseIn.append(rnd() * 0.1) }
    let noiseOut = nr.processManaged(noiseIn)
    func rms(_ a: [Float]) -> Float {
        guard !a.isEmpty else { return 0 }
        var s: Float = 0
        for v in a { s += v * v }
        return sqrt(s / Float(a.count))
    }
    let rin = rms(noiseIn), rout = rms(Array(noiseOut.suffix(max(noiseOut.count * 2 / 3, 1))))
    let nrGain = 20 * log10((rout + 1e-9) / (rin + 1e-9))
    print(String(format: "[selftest] denoiser stationary noise: in=%.1f dBFS out=%.1f dBFS (delta %.1f dB, expect < -3dB) %@",
                 20 * log10(rin + 1e-9), 20 * log10(rout + 1e-9), nrGain, nrGain < -3 ? "PASS" : "FAIL"))
    if nrGain >= -3 { fail += 1 }

    // 4) Denoiser must pass harmonic (speech-like) signals
    let nr2 = SpectralDenoiser(fs: 16000, fftSize: 512)
    var sig: [Float] = []
    for i in 0..<16000 * 3 {
        let t = Float(i) / 16000
        let env: Float = (t > 0.5 && t < 2.5) ? 1 : 0.001
        var s: Float = 0
        for h in 1...8 { s += sin(2 * Float.pi * 200 * Float(h) * t) / Float(h) }
        sig.append(s * 0.2 * env)
    }
    let sigOut = nr2.processManaged(sig)
    let mid = Array(sigOut[(sigOut.count / 4)..<(sigOut.count * 3 / 4)])
    let sigGain = 20 * log10((rms(mid) + 1e-9) / (rms(Array(sig[(sig.count / 4)..<(sig.count * 3 / 4)])) + 1e-9))
    print(String(format: "[selftest] denoiser harmonic pass-through: delta %.1f dB (expect > -6dB) %@",
                 sigGain, sigGain > -6 ? "PASS" : "FAIL"))
    if sigGain <= -6 { fail += 1 }

    // 5) Full uplink chain end-to-end
    let inFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)!
    let chain = UplinkChain(inFormat: inFmt, outFormat: outFmt)
    var voice: [Float] = []
    for i in 0..<16000 * 2 {
        let t = Float(i) / 16000
        var s: Float = 0
        for h in 1...10 { s += sin(2 * Float.pi * 180 * Float(h) * t) / Float(h) }
        s += rnd() * 0.05
        voice.append(s * 0.15)
    }
    let processed = chain.processMono(voice) + chain.flush()
    let pRMS = rms(processed)
    let okRange = pRMS > 0.001 && pRMS < 0.95
    print(String(format: "[selftest] uplink chain end-to-end: out RMS %.1f dBFS %@", 20 * log10(pRMS + 1e-9), okRange ? "PASS" : "FAIL"))
    if !okRange { fail += 1 }
    let nanCount = processed.filter { $0.isNaN || $0.isInfinite }.count
    print("[selftest] NaN/Inf samples: \(nanCount) \(nanCount == 0 ? "PASS" : "FAIL")")
    if nanCount != 0 { fail += 1 }

    // 6) Downlink chain
    let dlFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 2, interleaved: false)!
    let dl = DownlinkChain(format: dlFmt, profile: .music, precomp: true)
    var music: [Float] = []
    for i in 0..<44100 {
        let t = Float(i) / 44100
        var s: Float = 0
        for f: Float in [110, 220, 440, 880, 1760] { s += sin(2 * Float.pi * f * t) }
        music.append(s * 0.02)
    }
    let dlOut = dl.processInterleaved(music)
    var sumIn: Float = 0, sumOut: Float = 0
    let dlFrames = music.count / 2
    for f in 0..<dlFrames {
        sumIn += music[f * 2] * music[f * 2]
        sumOut += dlOut[f * 2] * dlOut[f * 2]
    }
    let dlGain = 10 * log10((sumOut + 1e-12) / (sumIn + 1e-12))
    let clamped = dlGain <= 6.5
    print(String(format: "[selftest] downlink loudness gain on quiet input: %+.1f dB (expect +4..+6.5, clamped) %@",
                 dlGain, clamped ? "PASS" : "FAIL"))
    if !clamped { fail += 1 }

    if fail == 0 {
        print("[selftest] ALL PASS")
        exit(0)
    } else {
        print("[selftest] \(fail) FAILURE(S)")
        exit(2)
    }
}

// MARK: - Live modes

final class LiveEngine {
    let engine = AVAudioEngine()

    func run(mode: String, inName: String, outName: String, profile: String, precomp: Bool) {
        guard let inDev = findDevice(containing: inName) else { die("input device containing '\(inName)' not found") }
        guard let outDev = findDevice(containing: outName) else { die("output device containing '\(outName)' not found") }
        guard hasStreams(inDev, input: true) else { die("'\(inName)' has no input streams") }
        guard hasStreams(outDev, input: false) else { die("'\(outName)' has no output streams") }

        setDevice(inDev, on: engine.inputNode.audioUnit!)
        setDevice(outDev, on: engine.outputNode.audioUnit!)
        Thread.sleep(forTimeInterval: 0.4)

        let inFmt = engine.inputNode.outputFormat(forBus: 0)
        let outHW = engine.outputNode.inputFormat(forBus: 0)
        guard inFmt.sampleRate > 0, outHW.sampleRate > 0 else { die("device formats not ready — is the device connected?") }
        print("[live] mode=\(mode)")
        print("[live] in : \(inName) -> \(Int(inFmt.sampleRate))Hz \(inFmt.channelCount)ch")
        print("[live] out: \(outName) -> \(Int(outHW.sampleRate))Hz \(outHW.channelCount)ch")

        if mode == "uplink" {
            let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                       channels: 2, interleaved: false)!
            let chain = UplinkChain(inFormat: inFmt, outFormat: target)
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: outHW)
            let toHW = AVAudioConverter(from: target, to: outHW)

            engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: inFmt) { buf, _ in
                guard let src = buf.floatChannelData else { return }
                let n = Int(buf.frameLength)
                let ch = Int(inFmt.channelCount)
                var mono = [Float](repeating: 0, count: n)
                if ch == 1 {
                    for f in 0..<n { mono[f] = src[0][f] }
                } else {
                    for f in 0..<n {
                        var acc: Float = 0
                        for c in 0..<ch { acc += src[c][f] }
                        mono[f] = acc / Float(ch)
                    }
                }
                let proc = chain.processMono(mono)
                guard !proc.isEmpty, let cv = toHW else { return }
                guard let ob = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(proc.count)) else { return }
                guard let od = ob.floatChannelData else { return }
                for i in 0..<proc.count { od[0][i] = proc[i]; od[1][i] = proc[i] }
                ob.frameLength = AVAudioFrameCount(proc.count)
                let cap = AVAudioFrameCount(Double(proc.count) * outHW.sampleRate / 48000 + 1024)
                guard let conv = AVAudioPCMBuffer(pcmFormat: outHW, frameCapacity: cap) else { return }
                var err: NSError?
                var provided = false
                cv.convert(to: conv, error: &err) { _, st in
                    if provided { st.pointee = .noDataNow; return nil }
                    provided = true
                    st.pointee = .haveData
                    return ob
                }
                if conv.frameLength > 0 { player.scheduleBuffer(conv) }
            }
            try! engine.start()
            player.play()
            print("[live] uplink running — set your app's MICROPHONE input to '\(outName)'")
            print("[live] note: opening the buds mic engages HFP; system audio to the buds drops to 16kHz mono (stock BT behavior)")
            signalLoop()
        } else {
            let profileEnum = DownlinkChain.Profile(string: profile)
            let dlFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inFmt.sampleRate,
                                      channels: inFmt.channelCount, interleaved: false)!
            let chain = DownlinkChain(format: dlFmt, profile: profileEnum, precomp: precomp)
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: outHW)
            let toHW = AVAudioConverter(from: dlFmt, to: outHW)

            engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: inFmt) { buf, _ in
                guard let src = buf.floatChannelData else { return }
                let n = Int(buf.frameLength)
                let ch = Int(inFmt.channelCount)
                var inter = [Float](repeating: 0, count: n * ch)
                for f in 0..<n { for c in 0..<ch { inter[f * ch + c] = src[c][f] } }
                let proc = chain.processInterleaved(inter)
                guard let cv = toHW else { return }
                guard let ob = AVAudioPCMBuffer(pcmFormat: dlFmt, frameCapacity: AVAudioFrameCount(n)) else { return }
                guard let od = ob.floatChannelData else { return }
                for f in 0..<n { for c in 0..<ch { od[c][f] = proc[f * ch + c] } }
                ob.frameLength = AVAudioFrameCount(n)
                let cap = AVAudioFrameCount(Double(n) * outHW.sampleRate / dlFmt.sampleRate + 1024)
                guard let conv = AVAudioPCMBuffer(pcmFormat: outHW, frameCapacity: cap) else { return }
                var err: NSError?
                var provided = false
                cv.convert(to: conv, error: &err) { _, st in
                    if provided { st.pointee = .noDataNow; return nil }
                    provided = true
                    st.pointee = .haveData
                    return ob
                }
                if conv.frameLength > 0 { player.scheduleBuffer(conv) }
            }
            try! engine.start()
            player.play()
            print("[live] downlink running — set your system/app OUTPUT to '\(inName)'")
            print("[live] profile=\(profile) precomp=\(precomp)")
            signalLoop()
        }
    }

    private func signalLoop() {
        signal(SIGINT) { _ in exit(0) }
        signal(SIGTERM) { _ in exit(0) }
        while true { Thread.sleep(forTimeInterval: 1) }
    }
}

// MARK: - main

let args = CommandLine.arguments
func opt(_ name: String, _ def: String) -> String {
    if let i = args.firstIndex(of: name), i + 1 < args.count { return args[i + 1] }
    return def
}
func flag(_ name: String) -> Bool { args.contains(name) }

if flag("--selftest") {
    selftest()
}

let mode = opt("--mode", "")
switch mode {
case "file":
    let input = opt("--input", "")
    let output = opt("--output", "")
    let chain = opt("--chain", "uplink")
    let profile = opt("--profile", "music")
    let precomp = flag("--precomp")
    if input.isEmpty || output.isEmpty { die("file mode requires --input and --output") }
    processFile(input: input, output: output, chainName: chain, profile: profile, precomp: precomp)
case "uplink", "downlink":
    let inName = opt("--in", mode == "uplink" ? "realme" : "BlackHole")
    let outName = opt("--out", mode == "uplink" ? "BlackHole" : "realme")
    let profile = opt("--profile", "voice")
    let precomp = flag("--precomp")
    let live = LiveEngine()
    live.run(mode: mode, inName: inName, outName: outName, profile: profile, precomp: precomp)
default:
    let usage = """
    clarityd — CLARITY host enhancement daemon

    usage:
      clarityd --selftest
      clarityd --mode file --input in.wav --output out.wav --chain uplink|downlink [--profile voice|music|flat] [--precomp]
      clarityd --mode uplink   [--in realme] [--out BlackHole]        # buds mic -> virtual mic (calls)
      clarityd --mode downlink [--in BlackHole] [--out realme] [--profile voice|music|flat] [--precomp]

    """
    print(usage)
    exit(mode.isEmpty ? 0 : 1)
}
