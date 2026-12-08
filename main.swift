// Thump: a system-wide EQ + bass booster for the Mac, living in the menu bar.
//
// How the audio gets in: a Core Audio process tap (macOS 14.2+) grabs everything the Mac is playing
// (except Thump itself) and mutes the original. A private aggregate device pairs that tap with the
// current output device, and one IOProc reads the tap, runs the DSP chain and writes to the speakers.
// No driver, no virtual device to pick. Power off = tap destroyed, so audio takes its normal path again.
//
// DSP chain (all doubles, nothing allocates on the audio thread):
//   preamp (auto headroom) → tighten HP → dynamic bass shelf → phantom bass (harmonics) → 10-band EQ
//   → voice → treble → loudness → width (bass stays mono) → leveler → peak limiter
import AppKit
import SwiftUI
import CoreAudio
import AudioToolbox
import Accelerate
import Carbon.HIToolbox
import os
import Synchronization

// MARK: - Model

enum Mode: String, CaseIterable, Codable, Identifiable {
    case bass, cinema, music, dialogue, night, flat
    var id: String { rawValue }
    var title: String {
        switch self {
        case .bass: "Bass Boost"; case .cinema: "Cinema"; case .music: "Music"
        case .dialogue: "Dialogue"; case .night: "Night"; case .flat: "Flat"
        }
    }
    var symbol: String {
        switch self {
        case .bass: "speaker.wave.3.fill"; case .cinema: "film.fill"; case .music: "music.note"
        case .dialogue: "text.bubble.fill"; case .night: "moon.stars.fill"; case .flat: "minus"
        }
    }
    var defaults: Tune {
        switch self {
        case .bass:     Tune(eq: [3, 2.5, 1.5, 0, -1, -0.5, 0, 0.5, 1, 1], bass: 0.85, phantom: 0.8, voice: 0, treble: 1, level: 0.25, width: 0.1)
        case .cinema:   Tune(eq: [2, 1.5, 0.5, 0, -0.5, 0, 0.5, 1, 1, 1.5], bass: 0.55, phantom: 0.55, voice: 3, treble: 1.5, level: 0.45, width: 0.45)
        case .music:    Tune(eq: [2, 1.5, 0.5, -0.5, -1, -0.5, 0.5, 1, 2, 2], bass: 0.45, phantom: 0.45, voice: 0, treble: 1, level: 0.1, width: 0.2)
        case .dialogue: Tune(eq: [-6, -4, -2, -1, 0, 1, 1, 0.5, 0, -1], bass: 0, phantom: 0.1, voice: 5, treble: 0, level: 0.5, width: 0)
        case .night:    Tune(eq: [-3, -2, 0, 0, 0, 0.5, 1, 0.5, 0, -0.5], bass: 0.2, phantom: 0.35, voice: 3.5, treble: -1, level: 0.9, width: 0)
        case .flat:     Tune(eq: Array(repeating: 0, count: 10), bass: 0, phantom: 0, voice: 0, treble: 0, level: 0, width: 0)
        }
    }
}

/// One mode's settings. Each mode remembers your own tweaks.
struct Tune: Codable, Equatable {
    var eq: [Float]       // 10 bands, dB
    var bass: Float       // 0...1 → dynamic low shelf
    var phantom: Float    // 0...1 → harmonic (psychoacoustic) bass
    var voice: Float      // dB at 2.8 kHz
    var treble: Float     // dB high shelf
    var level: Float      // 0...1 leveler (compression)
    var width: Float      // 0...1 stereo width
}

let eqBands: [Double] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
let eqLabels = ["32", "64", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]

enum SpeakerChoice: String, Codable, CaseIterable { case auto, laptop, headphones, speakers }

/// How hard the bass engine may push, per kind of speaker.
enum Profile: String {
    case laptop, headphones, speakers
    var title: String { switch self { case .laptop: "Laptop speakers"; case .headphones: "Headphones"; case .speakers: "Speakers" } }
    var shelfF: Double  { switch self { case .laptop: 120; case .headphones: 70; case .speakers: 85 } }
    var maxDB: Double   { switch self { case .laptop: 9; case .headphones: 12; case .speakers: 10 } }
    /// low-band level (dBFS mean-square) above which the shelf starts backing off
    var thrDB: Double   { switch self { case .laptop: -30; case .headphones: -20; case .speakers: -24 } }
    /// content below this the speaker can't move anyway: cut it to save headroom (0 = none)
    var tightenF: Double { switch self { case .laptop: 48; case .headphones: 0; case .speakers: 28 } }
    /// low band fed to the harmonic generator, and where its harmonics start
    var phantomLP: Double { switch self { case .laptop: 170; case .headphones: 110; case .speakers: 130 } }
    var harmHP: Double  { switch self { case .laptop: 160; case .headphones: 95; case .speakers: 115 } }
    var phantomGain: Double { switch self { case .laptop: 2.4; case .headphones: 0.8; case .speakers: 1.3 } }
}

struct DSPParams {
    var tune = Mode.bass.defaults
    var profile = Profile.laptop
    var loudness = false
    var volume: Float = 1
    var bypass = false
}

// MARK: - Biquads

struct Coef {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    static let identity = Coef()

    private static func norm(_ b0: Double, _ b1: Double, _ b2: Double, _ a0: Double, _ a1: Double, _ a2: Double) -> Coef {
        Coef(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }
    static func peak(_ f: Double, q: Double, db: Double, fs: Double) -> Coef {
        if abs(db) < 0.01 { return .identity }
        let A = pow(10, db / 40), w = 2 * .pi * min(f, fs * 0.45) / fs, c = cos(w), al = sin(w) / (2 * q)
        return norm(1 + al * A, -2 * c, 1 - al * A, 1 + al / A, -2 * c, 1 - al / A)
    }
    static func lowShelf(_ f: Double, db: Double, fs: Double) -> Coef {
        if abs(db) < 0.01 { return .identity }
        let A = pow(10, db / 40), w = 2 * .pi * f / fs, c = cos(w), al = sin(w) / 2 * sqrt(2), s = 2 * sqrt(A) * al
        return norm(A * ((A + 1) - (A - 1) * c + s), 2 * A * ((A - 1) - (A + 1) * c), A * ((A + 1) - (A - 1) * c - s),
                    (A + 1) + (A - 1) * c + s, -2 * ((A - 1) + (A + 1) * c), (A + 1) + (A - 1) * c - s)
    }
    static func highShelf(_ f: Double, db: Double, fs: Double) -> Coef {
        if abs(db) < 0.01 { return .identity }
        let A = pow(10, db / 40), w = 2 * .pi * min(f, fs * 0.45) / fs, c = cos(w), al = sin(w) / 2 * sqrt(2), s = 2 * sqrt(A) * al
        return norm(A * ((A + 1) + (A - 1) * c + s), -2 * A * ((A - 1) + (A + 1) * c), A * ((A + 1) + (A - 1) * c - s),
                    (A + 1) - (A - 1) * c + s, 2 * ((A - 1) - (A + 1) * c), (A + 1) - (A - 1) * c - s)
    }
    static func lowPass(_ f: Double, q: Double = 0.7071, fs: Double) -> Coef {
        let w = 2 * .pi * min(f, fs * 0.45) / fs, c = cos(w), al = sin(w) / (2 * q)
        return norm((1 - c) / 2, 1 - c, (1 - c) / 2, 1 + al, -2 * c, 1 - al)
    }
    static func highPass(_ f: Double, q: Double = 0.7071, fs: Double) -> Coef {
        let w = 2 * .pi * f / fs, c = cos(w), al = sin(w) / (2 * q)
        return norm((1 + c) / 2, -(1 + c), (1 + c) / 2, 1 + al, -2 * c, 1 - al)
    }
    /// Magnitude in dB at frequency f (for drawing the curve).
    func db(at f: Double, fs: Double) -> Double {
        let w = 2 * .pi * f / fs
        let nr = b0 + b1 * cos(w) + b2 * cos(2 * w), ni = -(b1 * sin(w) + b2 * sin(2 * w))
        let dr = 1 + a1 * cos(w) + a2 * cos(2 * w), di = -(a1 * sin(w) + a2 * sin(2 * w))
        return 10 * log10((nr * nr + ni * ni) / max(dr * dr + di * di, 1e-30))
    }
}

struct BQ {
    var c = Coef.identity
    var z1 = 0.0, z2 = 0.0
    @inline(__always) mutating func run(_ x: Double) -> Double {
        let y = c.b0 * x + z1
        z1 = c.b1 * x - c.a1 * y + z2
        z2 = c.b2 * x - c.a2 * y
        return y
    }
    mutating func reset() { z1 = 0; z2 = 0 }
}

/// Every static filter in the chain, built from params (shared by the audio thread and the curve view).
struct Filters {
    var eq = [Coef](repeating: .identity, count: 10)
    var voice = Coef.identity, treble = Coef.identity, loudLo = Coef.identity, loudHi = Coef.identity
    var tighten = Coef.identity, shelf = Coef.identity
    var bassDB = 0.0, hasTighten = false, hasLoud = false
    var maxBoost = 0.0

    init() {}
    init(_ p: DSPParams, fs: Double) {
        let t = p.tune, pr = p.profile
        for i in 0..<10 { eq[i] = .peak(eqBands[i], q: 1.2, db: Double(t.eq[i]), fs: fs) }
        voice = .peak(2800, q: 0.8, db: Double(t.voice), fs: fs)
        treble = .highShelf(7000, db: Double(t.treble), fs: fs)
        var lo = 0.0, hi = 0.0
        if p.loudness {
            // equal-loudness: the quieter the volume, the more lows and highs the ear loses
            let v = Double(max(0, min(1, p.volume)))
            lo = pow(1 - v, 1.2) * 10; hi = (1 - v) * 4
        }
        loudLo = .lowShelf(95, db: lo, fs: fs); loudHi = .highShelf(9000, db: hi, fs: fs)
        hasLoud = lo > 0.05 || hi > 0.05
        bassDB = Double(t.bass) * pr.maxDB
        hasTighten = pr.tightenF > 0 && (t.bass > 0.01 || t.phantom > 0.01)
        tighten = hasTighten ? .highPass(pr.tightenF, fs: fs) : .identity
        shelf = .lowShelf(pr.shelfF, db: bassDB, fs: fs)
        maxBoost = max(0, Double(t.eq.max() ?? 0), bassDB * 0.6, Double(t.voice), Double(t.treble), lo * 0.6)
    }

    /// Static response curve (bass shown at full boost; the live shelf backs off on loud bass).
    func db(at f: Double, fs: Double) -> Double {
        var d = eq.reduce(0) { $0 + $1.db(at: f, fs: fs) }
        d += voice.db(at: f, fs: fs) + treble.db(at: f, fs: fs) + shelf.db(at: f, fs: fs)
        if hasLoud { d += loudLo.db(at: f, fs: fs) + loudHi.db(at: f, fs: fs) }
        if hasTighten { d += tighten.db(at: f, fs: fs) }
        return d
    }
}

// MARK: - DSP

final class Processor: @unchecked Sendable {
    static let maxFrames = 8192
    let inbox = OSAllocatedUnfairLock<(DSPParams, Bool)>(initialState: (DSPParams(), true))
    let ringSize = 8192
    let ring: UnsafeMutablePointer<Float>
    let ringPos = Atomic<Int>(0)
    /// read by the UI (racy reads of a Float are fine for meters)
    var bassMeter: Float = 0, inRMS: Float = 0, outRMS: Float = 0

    private(set) var fs = 48000.0
    private var P = DSPParams()
    private var F = Filters()
    private let bufL = UnsafeMutablePointer<Double>.allocate(capacity: maxFrames)
    private let bufR = UnsafeMutablePointer<Double>.allocate(capacity: maxFrames)

    private var eqL = [BQ](repeating: BQ(), count: 10), eqR = [BQ](repeating: BQ(), count: 10)
    private var eqOn = [Bool](repeating: false, count: 10)
    private var voiceL = BQ(), voiceR = BQ(), trebL = BQ(), trebR = BQ()
    private var loLoL = BQ(), loLoR = BQ(), loHiL = BQ(), loHiR = BQ()
    private var tightL = BQ(), tightR = BQ(), shelfL = BQ(), shelfR = BQ()
    private var det1 = BQ(), det2 = BQ()                      // low-band level detector
    private var pHP = BQ(), pLP1 = BQ(), pLP2 = BQ()           // phantom: band to excite
    private var hHP1 = BQ(), hHP2 = BQ(), hLP = BQ()           // phantom: keep only the harmonics
    private var sideHP = BQ()

    private var lowEnv = 0.0, curBoost = 0.0, coefBoost = 0.0, peakEnv = 0.0, peakRel = 0.999
    private var phantomGain = 0.0, width = 0.0
    private var useComp = false, compThr = 0.0, compRatio = 1.0, makeup = 0.0, compEnv = -90.0, compAtk = 0.0, compRel = 0.0
    private var limGain = 1.0, limRel = 0.0
    private var pre = 1.0, preTarget = 1.0
    private var silentBuffers = 0, silentFrames = 0
    /// called once (on the main queue) after a few seconds of silence, so the engine can stop the audio hardware
    var onIdle: (() -> Void)?
    func resetSilence() { silentBuffers = 0; silentFrames = 0 }

    init() {
        ring = .allocate(capacity: ringSize); ring.initialize(repeating: 0, count: ringSize)
        bufL.initialize(repeating: 0, count: Self.maxFrames); bufR.initialize(repeating: 0, count: Self.maxFrames)
    }

    func post(_ p: DSPParams) { inbox.withLock { $0 = (p, true) } }

    /// Only while the IOProc is stopped.
    func configure(fs: Double) {
        self.fs = fs > 0 ? fs : 48000
        for i in 0..<10 { eqL[i].reset(); eqR[i].reset() }
        for f in [\Processor.voiceL, \.voiceR, \.trebL, \.trebR, \.loLoL, \.loLoR, \.loHiL, \.loHiR, \.tightL, \.tightR,
                  \.shelfL, \.shelfR, \.det1, \.det2, \.pHP, \.pLP1, \.pLP2, \.hHP1, \.hHP2, \.hLP, \.sideHP] as [ReferenceWritableKeyPath<Processor, BQ>] {
            self[keyPath: f].reset()
        }
        lowEnv = 0; peakEnv = 0; compEnv = -90; limGain = 1; curBoost = 0; coefBoost = 0
        inbox.withLock { $0.1 = true }
    }

    private func apply(_ p: DSPParams) {
        P = p
        F = Filters(p, fs: fs)
        for i in 0..<10 { eqL[i].c = F.eq[i]; eqR[i].c = F.eq[i]; eqOn[i] = abs(p.tune.eq[i]) > 0.01 }
        voiceL.c = F.voice; voiceR.c = F.voice; trebL.c = F.treble; trebR.c = F.treble
        loLoL.c = F.loudLo; loLoR.c = F.loudLo; loHiL.c = F.loudHi; loHiR.c = F.loudHi
        tightL.c = F.tighten; tightR.c = F.tighten
        let pr = p.profile
        det1.c = .lowPass(pr.shelfF * 1.4, fs: fs); det2.c = det1.c
        pHP.c = .highPass(30, fs: fs); pLP1.c = .lowPass(pr.phantomLP, fs: fs); pLP2.c = pLP1.c
        hHP1.c = .highPass(pr.harmHP, fs: fs); hHP2.c = hHP1.c; hLP.c = .lowPass(1400, fs: fs)
        sideHP.c = .highPass(300, fs: fs)
        phantomGain = Double(p.tune.phantom) * pr.phantomGain
        width = Double(p.tune.width)
        peakRel = exp(-1 / (0.06 * fs))
        let lv = Double(p.tune.level)
        useComp = lv > 0.01
        compThr = -6 - 26 * lv; compRatio = 1.5 + 6 * lv; makeup = -compThr * (1 - 1 / compRatio) * 0.55
        compAtk = 1 - exp(-1 / (0.008 * fs)); compRel = 1 - exp(-1 / (0.18 * fs))
        limRel = 1 - exp(-1 / (0.08 * fs))
        preTarget = pow(10, -F.maxBoost * 0.5 / 20)
        coefBoost = .nan   // force the shelf to be rebuilt
    }

    /// The IOProc body. Input: the tap (last stereo stream of the aggregate). Output: the real device.
    func render(_ inList: UnsafePointer<AudioBufferList>, _ outList: UnsafeMutablePointer<AudioBufferList>) {
        let outs = UnsafeMutableAudioBufferListPointer(outList)
        guard outs.count > 0 else { return }
        let och0 = Int(max(outs[0].mNumberChannels, 1))
        let n = min(Int(outs[0].mDataByteSize) / 4 / och0, Self.maxFrames)
        guard n > 0 else { return }

        // gather tap audio into bufL/bufR
        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inList))
        var got = false
        if ins.count > 0 {
            let last = ins[ins.count - 1]
            let ch = Int(last.mNumberChannels)
            if let d = last.mData?.assumingMemoryBound(to: Float.self), ch > 0 {
                let m = min(n, Int(last.mDataByteSize) / 4 / ch)
                if ch >= 2 {
                    for i in 0..<m { bufL[i] = Double(d[i * ch]); bufR[i] = Double(d[i * ch + 1]) }
                } else if ins.count >= 2, let dl = ins[ins.count - 2].mData?.assumingMemoryBound(to: Float.self),
                          ins[ins.count - 2].mNumberChannels == 1 {
                    for i in 0..<m { bufL[i] = Double(dl[i]); bufR[i] = Double(d[i]) }
                } else {
                    for i in 0..<m { bufL[i] = Double(d[i]); bufR[i] = bufL[i] }
                }
                for i in m..<n { bufL[i] = 0; bufR[i] = 0 }
                got = true
            }
        }
        if !got { for i in 0..<n { bufL[i] = 0; bufR[i] = 0 } }

        var inSum = 0.0
        for i in 0..<n { inSum += bufL[i] * bufL[i] }
        inRMS = Float(sqrt(inSum / Double(n)))

        // nothing playing: the tap hands us exact zeros, so skip the DSP and just write silence
        if inSum == 0 {
            silentBuffers += 1
            let before = silentFrames
            silentFrames += n
            let idleAfter = Int(fs * 4)
            if before < idleAfter && silentFrames >= idleAfter, let cb = onIdle { DispatchQueue.main.async(execute: cb) }
        } else {
            silentBuffers = 0; silentFrames = 0
        }
        if silentBuffers > 50 {   // ~50 ms of tail first, so filters ring out naturally
            for b in 0..<outs.count {
                if let d = outs[b].mData { memset(d, 0, Int(outs[b].mDataByteSize)) }
            }
            outRMS = 0; bassMeter = 0; lowEnv = 0
            return
        }

        process(n)

        // write: L → channel 0, R → channel 1, silence on the rest
        var chBase = 0
        var outSum = 0.0
        for b in 0..<outs.count {
            let buf = outs[b]
            guard let d = buf.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let ch = Int(max(buf.mNumberChannels, 1))
            let frames = min(n, Int(buf.mDataByteSize) / 4 / ch)
            for k in 0..<ch {
                let g = chBase + k
                for i in 0..<frames {
                    d[i * ch + k] = g == 0 ? Float(bufL[i]) : g == 1 ? Float(bufR[i]) : 0
                }
            }
            chBase += ch
        }
        var pos = ringPos.load(ordering: .relaxed)
        for i in 0..<n {
            let m = 0.5 * (bufL[i] + bufR[i])
            outSum += bufL[i] * bufL[i]
            ring[pos] = Float(m); pos = (pos + 1) & (ringSize - 1)
        }
        ringPos.store(pos, ordering: .relaxed)
        outRMS = Float(sqrt(outSum / Double(n)))
        bassMeter = Float(lowEnv)
    }

    private func process(_ n: Int) {
        if let fresh = inbox.withLockIfAvailable({ s -> DSPParams? in
            guard s.1 else { return nil }
            s.1 = false; return s.0
        }), let p = fresh { apply(p) }

        if P.bypass { return }
        let bassDB = F.bassDB, thr = P.profile.thrDB, shelfF = P.profile.shelfF
        let hasPhantom = phantomGain > 0.001, hasW = width > 0.01

        var i = 0
        while i < n {
            let end = min(n, i + 32)
            // dynamic bass: full boost on quiet bass, backs off as the low band gets loud (no farting speakers)
            if bassDB > 0.05 {
                let envDB = 10 * log10(lowEnv + 1e-12)
                let target = max(bassDB * 0.35, bassDB - max(0, envDB - thr) * 0.7)
                curBoost += (target - curBoost) * 0.06
                if !(abs(curBoost - coefBoost) < 0.05) {
                    let c = Coef.lowShelf(shelfF, db: curBoost, fs: fs)
                    shelfL.c = c; shelfR.c = c; coefBoost = curBoost
                }
            } else if coefBoost != 0 {
                shelfL.c = .identity; shelfR.c = .identity; coefBoost = 0; curBoost = 0
            }

            for j in i..<end {
                pre += (preTarget - pre) * 0.0005
                var l = bufL[j] * pre, r = bufR[j] * pre
                let mono = 0.5 * (l + r)

                let lowD = det2.run(det1.run(mono))
                let sq = lowD * lowD
                lowEnv += (sq - lowEnv) * (sq > lowEnv ? 0.002 : 0.0002)

                if F.hasTighten { l = tightL.run(l); r = tightR.run(r) }
                if bassDB > 0.05 || coefBoost != 0 { l = shelfL.run(l); r = shelfR.run(r) }

                if hasPhantom {
                    // Phantom bass: the brain hears the missing fundamental from its harmonics,
                    // so bass the speaker can't physically play still comes through.
                    let b = pLP2.run(pLP1.run(pHP.run(mono)))
                    let a = abs(b)
                    peakEnv = a > peakEnv ? a : peakEnv * peakRel
                    var h = 0.0
                    if peakEnv > 1e-6 {
                        let g = b / peakEnv, g2 = g * g      // |g| ≤ 1 → Chebyshev Tn(g) = exact nth harmonic
                        let t2 = 2 * g2 - 1, t3 = g * (4 * g2 - 3), t4 = 8 * g2 * g2 - 8 * g2 + 1
                        h = (0.6 * t2 + 0.85 * t3 + 0.3 * t4) * peakEnv
                    }
                    h = hLP.run(hHP2.run(hHP1.run(h))) * phantomGain
                    l += h; r += h
                }

                for k in 0..<10 where eqOn[k] { l = eqL[k].run(l); r = eqR[k].run(r) }
                l = voiceL.run(l); r = voiceR.run(r)
                l = trebL.run(l); r = trebR.run(r)
                if F.hasLoud { l = loHiL.run(loLoL.run(l)); r = loHiR.run(loLoR.run(r)) }

                if hasW {
                    let m = 0.5 * (l + r), s = 0.5 * (l - r)
                    let s2 = s + sideHP.run(s) * width * 1.6
                    l = m + s2; r = m - s2
                }

                if useComp {
                    let pk = max(abs(l), abs(r))
                    let d = 20 * log10(pk + 1e-9)
                    compEnv += (d - compEnv) * (d > compEnv ? compAtk : compRel)
                    let over = compEnv - compThr
                    let gr = over > 0 ? over * (1 - 1 / compRatio) : 0
                    let g = pow(10, (makeup - gr) / 20)
                    l *= g; r *= g
                }

                // brickwall: instant attack, smooth release, never above -0.5 dBFS
                let pk = max(abs(l), abs(r))
                limGain += (1 - limGain) * limRel
                if pk * limGain > 0.944 { limGain = 0.944 / pk }
                bufL[j] = l * limGain; bufR[j] = r * limGain
            }
            i = end
        }
    }

}

// MARK: - Core Audio helpers

func addr(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
          _ el: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: el)
}

func getProp<T>(_ id: AudioObjectID, _ a: AudioObjectPropertyAddress, _ initial: T) -> T? {
    var a = a, v = initial, size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
}

func getString(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
    var a = addr(sel), size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var s: Unmanaged<CFString>? = nil
    let err = withUnsafeMutablePointer(to: &s) { AudioObjectGetPropertyData(id, &a, 0, nil, &size, $0) }
    guard err == noErr, let s else { return nil }
    return s.takeRetainedValue() as String
}

func defaultOutputDevice() -> AudioObjectID {
    getProp(AudioObjectID(kAudioObjectSystemObject), addr(kAudioHardwarePropertyDefaultOutputDevice), AudioObjectID(0)) ?? 0
}

func processObject(for pid: pid_t) -> AudioObjectID {
    var a = addr(kAudioHardwarePropertyTranslatePIDToProcessObject)
    var p = pid, obj = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
    let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<pid_t>.size), &p, &size, &obj)
    return err == noErr ? obj : 0
}

func detectProfile(_ dev: AudioObjectID) -> Profile {
    let transport = getProp(dev, addr(kAudioDevicePropertyTransportType), UInt32(0)) ?? 0
    if transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE { return .headphones }
    if transport == kAudioDeviceTransportTypeBuiltIn {
        let src = getProp(dev, addr(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput), UInt32(0)) ?? 0
        return src == 0x6864_706E /* 'hdpn' */ ? .headphones : .laptop
    }
    let name = (getString(dev, kAudioObjectPropertyName) ?? "").lowercased()
    if name.contains("headphone") || name.contains("airpods") || name.contains("buds") { return .headphones }
    return .speakers
}

func deviceVolume(_ dev: AudioObjectID) -> Float? {
    getProp(dev, addr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput), Float32(0))
}

// MARK: - Engine

final class Engine {
    let proc = Processor()
    private var tap = AudioObjectID(0), agg = AudioObjectID(0)
    private var ioID: AudioDeviceIOProcID?
    private var paused = false
    private var watchedDevice = AudioObjectID(0)
    /// While paused, any app starting to play wakes the real output device: resume then.
    private lazy var runningListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.resumeIfNeeded() }

    /// Nothing has played for a few seconds: stop the audio hardware so the Mac can idle and sleep.
    /// The tap only mutes while it's being read, so the next sound wakes the device and we resume.
    func pause() {
        guard let ioID, agg != 0, !paused else { return }
        AudioDeviceStop(agg, ioID)
        paused = true
    }

    func resumeIfNeeded() {
        guard paused, let ioID, agg != 0 else { return }
        let running = getProp(output, addr(kAudioDevicePropertyDeviceIsRunningSomewhere), UInt32(0)) ?? 0
        guard running != 0 else { return }
        proc.resetSilence()
        paused = AudioDeviceStart(agg, ioID) != noErr
    }
    private(set) var output = AudioObjectID(0)
    var running: Bool { ioID != nil }

    /// Returns an error message, or nil when audio is flowing through Thump.
    func start() -> String? {
        stop()
        output = defaultOutputDevice()
        guard output != 0, let outUID = getString(output, kAudioDevicePropertyDeviceUID) else { return "No output device" }

        let me = processObject(for: getpid())
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: me == 0 ? [] : [me])
        desc.uuid = UUID()
        desc.name = "Thump"
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped
        var t = AudioObjectID(0)
        var err = AudioHardwareCreateProcessTap(desc, &t)
        guard err == noErr else { return "Couldn't tap system audio (\(err))" }
        tap = t

        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Thump",
            kAudioAggregateDeviceUIDKey: "com.sthavir.thump.agg." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        var a = AudioObjectID(0)
        err = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &a)
        guard err == noErr else { stop(); return "Couldn't create the audio route (\(err))" }
        agg = a

        var frames = UInt32(256), fa = addr(kAudioDevicePropertyBufferFrameSize)
        AudioObjectSetPropertyData(agg, &fa, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)
        let fs = getProp(agg, addr(kAudioDevicePropertyNominalSampleRate), Float64(0)) ?? 48000
        proc.configure(fs: fs)

        let p = proc
        err = AudioDeviceCreateIOProcIDWithBlock(&ioID, agg, nil) { _, inData, _, outData, _ in
            p.render(inData, outData)
        }
        guard err == noErr, ioID != nil else { stop(); return "Couldn't start audio (\(err))" }
        err = AudioDeviceStart(agg, ioID)
        guard err == noErr else { stop(); return "Couldn't start audio (\(err))" }
        paused = false
        proc.onIdle = { [weak self] in self?.pause() }
        var ra = addr(kAudioDevicePropertyDeviceIsRunningSomewhere)
        watchedDevice = output
        AudioObjectAddPropertyListenerBlock(output, &ra, .main, runningListener)
        NSLog("Thump: running at \(fs) Hz on \(getString(output, kAudioObjectPropertyName) ?? "?") (self=\(me))")
        return nil
    }

    func stop() {
        if watchedDevice != 0 {
            var ra = addr(kAudioDevicePropertyDeviceIsRunningSomewhere)
            AudioObjectRemovePropertyListenerBlock(watchedDevice, &ra, .main, runningListener)
            watchedDevice = 0
        }
        paused = false
        if let ioID, agg != 0 { AudioDeviceStop(agg, ioID); AudioDeviceDestroyIOProcID(agg, ioID) }
        ioID = nil
        if agg != 0 { AudioHardwareDestroyAggregateDevice(agg); agg = 0 }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
    }
}

// MARK: - Store

struct Saved: Codable {
    var power = true
    var mode = Mode.bass
    var tunes: [String: Tune] = [:]
    var loudness = true
    var speaker = SpeakerChoice.auto
}

final class Store: ObservableObject {
    @Published var power: Bool { didSet { if power != oldValue { powerChanged() } } }
    @Published var mode: Mode { didSet { push() } }
    @Published var tunes: [Mode: Tune] { didSet { push() } }
    @Published var loudness: Bool { didSet { push() } }
    @Published var speaker: SpeakerChoice { didSet { push() } }
    @Published var comparing = false { didSet { push() } }
    @Published var deviceName = ""
    @Published var detected = Profile.laptop
    @Published var volume: Float = 1
    @Published var error: String?

    let engine = Engine()
    var onChange: (() -> Void)?
    private var saveWork: DispatchWorkItem?
    private var restartWork: DispatchWorkItem?
    private var volumeDevice = AudioObjectID(0)
    private lazy var volumeListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        DispatchQueue.main.async { self?.readVolume() }
    }

    var tune: Tune {
        get { tunes[mode] ?? mode.defaults }
        set { tunes[mode] = newValue }
    }
    var profile: Profile {
        switch speaker { case .auto: detected; case .laptop: .laptop; case .headphones: .headphones; case .speakers: .speakers }
    }

    init() {
        let s = (UserDefaults.standard.data(forKey: "thump.state")).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
        power = s.power; mode = s.mode; loudness = s.loudness; speaker = s.speaker
        var t: [Mode: Tune] = [:]
        for m in Mode.allCases { t[m] = s.tunes[m.rawValue] ?? m.defaults }
        tunes = t

        var da = addr(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &da, .main) { [weak self] _, _ in
            self?.scheduleRestart()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleRestart(after: 1.5)
        }
        refreshDevice()
        push()
        if power { start() }
    }

    func setTune(_ edit: (inout Tune) -> Void) { var t = tune; edit(&t); tune = t }
    func resetMode() { tunes[mode] = mode.defaults }

    private func start() {
        refreshDevice()
        push()
        error = engine.start()
        if error != nil { engine.stop() }
        onChange?()
    }

    private func powerChanged() {
        if power { start() } else { engine.stop(); error = nil }
        save(); onChange?()
    }

    private func scheduleRestart(after: Double = 0.35) {
        restartWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.refreshDevice()
            if self.power { self.start() }
        }
        restartWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + after, execute: w)
    }

    private func refreshDevice() {
        let dev = defaultOutputDevice()
        deviceName = getString(dev, kAudioObjectPropertyName) ?? "No output"
        detected = detectProfile(dev)
        if dev != volumeDevice {
            var va = addr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
            if volumeDevice != 0 { AudioObjectRemovePropertyListenerBlock(volumeDevice, &va, .main, volumeListener) }
            volumeDevice = dev
            if dev != 0 { AudioObjectAddPropertyListenerBlock(dev, &va, .main, volumeListener) }
        }
        readVolume()
    }

    private func readVolume() {
        let v = deviceVolume(volumeDevice) ?? 1
        if abs(v - volume) > 0.001 { volume = v; push() }
    }

    func dspParams() -> DSPParams {
        DSPParams(tune: tune, profile: profile, loudness: loudness, volume: volume, bypass: comparing)
    }

    private func push() {
        engine.proc.post(dspParams())
        save()
        onChange?()
    }

    private func save() {
        saveWork?.cancel()
        let s = Saved(power: power, mode: mode, tunes: Dictionary(uniqueKeysWithValues: tunes.map { ($0.key.rawValue, $0.value) }),
                      loudness: loudness, speaker: speaker)
        let w = DispatchWorkItem { if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: "thump.state") } }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
    }
}

// MARK: - Spectrum

final class Viz: ObservableObject {
    static let bins = 56
    @Published var spectrum = [Float](repeating: 0, count: bins)
    @Published var bass: Float = 0
    private let proc: Processor
    private var timer: Timer?
    private let n = 2048
    private let setup: FFTSetup
    private let win: UnsafeMutablePointer<Float>, buf: UnsafeMutablePointer<Float>
    private let re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>, mags: UnsafeMutablePointer<Float>
    private var edges: [Int] = []

    init(proc: Processor) {
        self.proc = proc
        setup = vDSP_create_fftsetup(11, FFTRadix(kFFTRadix2))!
        win = .allocate(capacity: n); buf = .allocate(capacity: n)
        re = .allocate(capacity: n / 2); im = .allocate(capacity: n / 2); mags = .allocate(capacity: n / 2)
        vDSP_hann_window(win, vDSP_Length(n), Int32(vDSP_HANN_NORM))
    }

    func run(_ on: Bool) {
        timer?.invalidate(); timer = nil
        guard on else { return }
        let t = Timer(timeInterval: 1 / 30.0, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        let fs = proc.fs
        if edges.isEmpty || edges.count != Self.bins + 1 {
            edges = (0...Self.bins).map { i in
                let f = 25 * pow(18000 / 25.0, Double(i) / Double(Self.bins))
                return max(1, min(n / 2 - 1, Int(f / fs * Double(n))))
            }
        }
        let end = proc.ringPos.load(ordering: .relaxed)
        for i in 0..<n { buf[i] = proc.ring[(end - n + i + proc.ringSize) & (proc.ringSize - 1)] }
        vDSP_vmul(buf, 1, win, 1, buf, 1, vDSP_Length(n))
        var split = DSPSplitComplex(realp: re, imagp: im)
        buf.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) }
        vDSP_fft_zrip(setup, &split, 1, 11, FFTDirection(FFT_FORWARD))
        vDSP_zvmags(&split, 1, mags, 1, vDSP_Length(n / 2))
        var out = spectrum
        for b in 0..<Self.bins {
            let lo = edges[b], hi = max(edges[b + 1], lo + 1)
            var s: Float = 0
            for k in lo..<hi { s += mags[k] }
            let db = 10 * log10(s / Float(hi - lo) + 1e-12)
            let v = max(0, min(1, (db + 22) / 72))      // ~ -22...+50 dB of FFT energy
            out[b] = max(v, spectrum[b] * 0.86)
        }
        spectrum = out
        let bdb = 10 * log10(Double(proc.bassMeter) + 1e-12)
        let target = Float(max(0, min(1, (bdb + 45) / 35)))
        bass = max(target, bass * 0.82)
    }
}

// MARK: - UI

let amber = Color(red: 1.0, green: 0.62, blue: 0.22)
let pink = Color(red: 1.0, green: 0.27, blue: 0.47)

struct Knob: View {
    @Binding var value: Float
    var label: String
    var detail: String
    var size: CGFloat = 96
    @State private var startValue: Float?

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle().trim(from: 0, to: 0.75)
                    .stroke(Color.white.opacity(0.09), style: StrokeStyle(lineWidth: 8, lineCap: .round))
                    .rotationEffect(.degrees(135))
                Circle().trim(from: 0, to: 0.75 * CGFloat(value))
                    .stroke(AngularGradient(colors: [amber, pink], center: .center, startAngle: .degrees(0), endAngle: .degrees(270)),
                            style: StrokeStyle(lineWidth: 8, lineCap: .round))
                    .rotationEffect(.degrees(135))
                    .shadow(color: pink.opacity(Double(value) * 0.6), radius: 8)
                VStack(spacing: -2) {
                    Text("\(Int((value * 100).rounded()))")
                        .font(.system(size: size * 0.27, weight: .semibold, design: .rounded)).monospacedDigit()
                    Text("%").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                }
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    if startValue == nil { startValue = value }
                    let delta = Float(g.translation.width - g.translation.height) / 200
                    value = max(0, min(1, startValue! + delta))
                }
                .onEnded { _ in startValue = nil })
            .help("Drag up or right to turn it up")
            Text(label).font(.system(size: 12, weight: .semibold))
            Text(detail).font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

struct CurveView: View {
    @ObservedObject var store: Store
    @ObservedObject var viz: Viz
    @State private var dragBand: Int?
    let fs = 48000.0
    let range = 15.0

    func x(_ f: Double, _ w: CGFloat) -> CGFloat { w * CGFloat(log(f / 20) / log(1000)) }
    func y(_ db: Double, _ h: CGFloat) -> CGFloat { h / 2 - CGFloat(db / range) * (h / 2 - 8) }

    var body: some View {
        let filters = Filters(store.dspParams(), fs: fs)
        let eq = store.tune.eq
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            Canvas { ctx, size in
                // grid
                for db in [-12.0, -6, 0, 6, 12] {
                    var p = Path(); p.move(to: CGPoint(x: 0, y: y(db, h))); p.addLine(to: CGPoint(x: w, y: y(db, h)))
                    ctx.stroke(p, with: .color(.white.opacity(db == 0 ? 0.16 : 0.06)), lineWidth: 1)
                }
                // live spectrum
                let spec = viz.spectrum
                var sp = Path(); sp.move(to: CGPoint(x: 0, y: h))
                for (i, v) in spec.enumerated() {
                    let px = w * CGFloat(i) / CGFloat(spec.count - 1)
                    sp.addLine(to: CGPoint(x: px, y: h - CGFloat(v) * h * 0.92))
                }
                sp.addLine(to: CGPoint(x: w, y: h)); sp.closeSubpath()
                ctx.fill(sp, with: .linearGradient(Gradient(colors: [.white.opacity(0.13), .white.opacity(0.02)]),
                                                    startPoint: CGPoint(x: 0, y: 0), endPoint: CGPoint(x: 0, y: h)))
                // response curve
                var cp = Path(), fill = Path()
                let steps = 140
                fill.move(to: CGPoint(x: 0, y: y(0, h)))
                for i in 0...steps {
                    let f = 20 * pow(1000, Double(i) / Double(steps))
                    let pt = CGPoint(x: x(f, w), y: y(max(-range, min(range, filters.db(at: f, fs: fs))), h))
                    if i == 0 { cp.move(to: pt) } else { cp.addLine(to: pt) }
                    fill.addLine(to: pt)
                }
                fill.addLine(to: CGPoint(x: w, y: y(0, h))); fill.closeSubpath()
                ctx.fill(fill, with: .linearGradient(Gradient(colors: [amber.opacity(0.22), pink.opacity(0.10)]),
                                                     startPoint: .zero, endPoint: CGPoint(x: w, y: 0)))
                ctx.stroke(cp, with: .linearGradient(Gradient(colors: [amber, pink, .white]), startPoint: .zero, endPoint: CGPoint(x: w, y: 0)),
                           style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                // band handles
                for i in 0..<10 {
                    let c = CGPoint(x: x(eqBands[i], w), y: y(Double(eq[i]), h))
                    let r: CGFloat = dragBand == i ? 6 : 4
                    ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                             with: .color(dragBand == i ? .white : .white.opacity(0.75)))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    if dragBand == nil {
                        dragBand = (0..<10).min { abs(x(eqBands[$0], w) - g.startLocation.x) < abs(x(eqBands[$1], w) - g.startLocation.x) }
                    }
                    guard let b = dragBand else { return }
                    let db = Double((h / 2 - g.location.y) / (h / 2 - 8)) * range
                    let v = Float((max(-12, min(12, db)) * 2).rounded() / 2)
                    if store.tune.eq[b] != v { store.setTune { $0.eq[b] = v } }
                }
                .onEnded { _ in dragBand = nil })
            .overlay(alignment: .topLeading) {
                if let b = dragBand {
                    Text("\(eqLabels[b]) Hz  \(eq[b] >= 0 ? "+" : "")\(String(format: "%.1f", eq[b])) dB")
                        .font(.system(size: 10, weight: .medium)).monospacedDigit()
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.black.opacity(0.6), in: Capsule())
                        .padding(6)
                }
            }
        }
    }
}

struct SliderRow: View {
    var label: String
    @Binding var value: Float
    var range: ClosedRange<Float>
    var format: (Float) -> String

    var body: some View {
        HStack(spacing: 10) {
            Text(label).font(.system(size: 11, weight: .medium)).frame(width: 58, alignment: .leading)
            Slider(value: $value, in: range).controlSize(.small).tint(.white)
            Text(format(value)).font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
        }
    }
}

func dbText(_ v: Float) -> String { String(format: "%@%.1f dB", v >= 0 ? "+" : "", v) }
func pctText(_ v: Float) -> String { "\(Int((v * 100).rounded()))%" }

struct Panel: View {
    @ObservedObject var store: Store
    @ObservedObject var viz: Viz

    func bind(_ kp: WritableKeyPath<Tune, Float>) -> Binding<Float> {
        Binding(get: { store.tune[keyPath: kp] }, set: { v in store.setTune { $0[keyPath: kp] = v } })
    }

    var body: some View {
        VStack(spacing: 12) {
            header
            modes
            bassCard.opacity(store.power ? 1 : 0.45)
            VStack(spacing: 4) {
                CurveView(store: store, viz: viz).frame(height: 100)
                GeometryReader { g in
                    ForEach(0..<10, id: \.self) { i in
                        Text(eqLabels[i]).font(.system(size: 8.5)).foregroundStyle(.tertiary).fixedSize()
                            .position(x: g.size.width * CGFloat(log(eqBands[i] / 20) / log(1000)), y: 6)
                    }
                }.frame(height: 12)
            }
            .padding(10)
            .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .opacity(store.power ? 1 : 0.45)
            VStack(spacing: 6) {
                SliderRow(label: "Voice", value: bind(\.voice), range: -6...9, format: dbText)
                SliderRow(label: "Treble", value: bind(\.treble), range: -9...9, format: dbText)
                SliderRow(label: "Leveler", value: bind(\.level), range: 0...1, format: pctText)
                SliderRow(label: "Width", value: bind(\.width), range: 0...1, format: pctText)
            }
            .opacity(store.power ? 1 : 0.45)
            footer
        }
        .padding(16)
        .frame(width: 380)
        .preferredColorScheme(.dark)
    }

    var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Thump").font(.system(size: 19, weight: .bold, design: .rounded))
                if let e = store.error {
                    Text(e).font(.system(size: 10.5)).foregroundStyle(pink).lineLimit(2)
                } else {
                    Text("\(store.deviceName) · \(store.profile.title)")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            Toggle("", isOn: $store.power).toggleStyle(.switch).labelsHidden().tint(pink)
                .help("Power (⌃⌥0). Off = audio goes straight to the speakers")
        }
    }

    var modes: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
            ForEach(Array(Mode.allCases.enumerated()), id: \.element) { i, m in
                let on = store.mode == m
                Button { store.mode = m; if !store.power { store.power = true } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: m.symbol).font(.system(size: 11, weight: .semibold)).frame(width: 14)
                        Text(m.title).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10).frame(height: 30)
                    .foregroundStyle(on ? Color.black : Color.white.opacity(0.85))
                    .background {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(on ? AnyShapeStyle(m == .bass ? AnyShapeStyle(LinearGradient(colors: [amber, pink], startPoint: .leading, endPoint: .trailing)) : AnyShapeStyle(Color.white))
                                     : AnyShapeStyle(Color.white.opacity(0.07)))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(m.title)  ⌃⌥\(i + 1)")
            }
        }
    }

    var bassCard: some View {
        let t = store.tune, pr = store.profile
        return ZStack {
            // the card breathes with the low end of whatever is playing
            RadialGradient(colors: [pink.opacity(0.10 + 0.45 * Double(viz.bass) * Double(max(t.bass, t.phantom))), .clear],
                           center: .center, startRadius: 10, endRadius: 200)
                .animation(.easeOut(duration: 0.12), value: viz.bass)
            VStack(spacing: 10) {
                HStack {
                    Label("Bass Booster", systemImage: "waveform.path").font(.system(size: 12, weight: .bold))
                    Spacer()
                    Text("+\(String(format: "%.1f", Double(t.bass) * pr.maxDB)) dB @ \(Int(pr.shelfF)) Hz")
                        .font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary)
                }
                HStack(spacing: 34) {
                    Knob(value: bind(\.bass), label: "Boost", detail: "real low end", size: 78)
                        .help("Lifts the real low end. Backs off on loud bass so the speakers never distort.")
                    Knob(value: bind(\.phantom), label: "Phantom", detail: "harmonic bass", size: 78)
                        .help("Adds harmonics so your ear hears bass notes the speakers physically can't play.")
                }
            }
            .padding(14)
        }
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(.white.opacity(0.07)))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    var footer: some View {
        HStack(spacing: 10) {
            Toggle("Loudness", isOn: $store.loudness).toggleStyle(.checkbox).font(.system(size: 11))
                .help("More bass and treble when the volume is low, like your ears expect")
            Menu {
                Picker("Speaker", selection: $store.speaker) {
                    Text("Auto (\(store.detected.title))").tag(SpeakerChoice.auto)
                    Text("Laptop speakers").tag(SpeakerChoice.laptop)
                    Text("Headphones").tag(SpeakerChoice.headphones)
                    Text("Speakers").tag(SpeakerChoice.speakers)
                }.pickerStyle(.inline)
            } label: { Image(systemName: "hifispeaker") }
                .menuStyle(.borderlessButton).fixedSize().help("Speaker type (tunes the bass engine)")
            Spacer()
            Text(store.comparing ? "Original" : "Hold to compare")
                .font(.system(size: 10.5, weight: .medium))
                .padding(.horizontal, 9).frame(height: 22)
                .background(Capsule().fill(store.comparing ? Color.white : Color.white.opacity(0.08)))
                .foregroundStyle(store.comparing ? Color.black : Color.white.opacity(0.8))
                .onLongPressGesture(minimumDuration: 60, maximumDistance: 50, pressing: { store.comparing = $0 }, perform: {})
            Button { store.resetMode() } label: { Image(systemName: "arrow.counterclockwise") }
                .buttonStyle(.borderless).help("Reset \(store.mode.title) to its defaults")
            Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                .buttonStyle(.borderless).help("Quit Thump")
        }
        .font(.system(size: 12))
    }
}

// MARK: - Hotkeys (⌃⌥T open, ⌃⌥0 power, ⌃⌥1–6 modes)

nonisolated(unsafe) var hotkeyAction: ((UInt32) -> Void)?

func registerHotkeys() {
    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(GetApplicationEventTarget(), { _, ev, _ in
        var hk = EventHotKeyID()
        GetEventParameter(ev, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                          MemoryLayout<EventHotKeyID>.size, nil, &hk)
        hotkeyAction?(hk.id)
        return noErr
    }, 1, &spec, nil, nil)
    let keys = [kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_T]
    for (i, k) in keys.enumerated() {
        var ref: EventHotKeyRef?
        RegisterEventHotKey(UInt32(k), UInt32(controlKey | optionKey), EventHotKeyID(signature: OSType(0x5448_554D), id: UInt32(i)),
                            GetApplicationEventTarget(), 0, &ref)
    }
}

// MARK: - App

/// Borderless dark panel that drops down under the menu bar icon (and always stays on screen).
final class DropPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { orderOut(nil); onClose?() }
    var onClose: (() -> Void)?
}

/// Menu bar logo: a little screen with the bass bump of an EQ curve in it.
func thumpLogo(on: Bool) -> NSImage {
    let img = NSImage(size: NSSize(width: 20, height: 16), flipped: false) { _ in
        let frame = NSBezierPath(roundedRect: NSRect(x: 1.25, y: 1.25, width: 17.5, height: 13.5), xRadius: 4, yRadius: 4)
        frame.lineWidth = 1.5
        NSColor.black.setStroke(); frame.stroke()
        // filled hump on the left (the bass), flat line to the right
        let hump = NSBezierPath()
        hump.move(to: NSPoint(x: 3.5, y: 3.5))
        hump.curve(to: NSPoint(x: 7.5, y: 11.5), controlPoint1: NSPoint(x: 4.5, y: 7.5), controlPoint2: NSPoint(x: 5.5, y: 11.5))
        hump.curve(to: NSPoint(x: 12, y: 6), controlPoint1: NSPoint(x: 9.8, y: 11.5), controlPoint2: NSPoint(x: 10, y: 6))
        hump.line(to: NSPoint(x: 16.5, y: 6))
        hump.line(to: NSPoint(x: 16.5, y: 3.5))
        hump.close()
        NSColor.black.setFill()
        if on { hump.fill() } else { hump.lineWidth = 1.2; hump.stroke() }
        return true
    }
    img.isTemplate = true
    img.accessibilityDescription = "Thump"
    return img
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var item: NSStatusItem!
    var panel: DropPanel!
    var store: Store!
    var viz: Viz!
    var hud: NSPanel?
    var hudWork: DispatchWorkItem?
    var clickMonitor: Any?

    func applicationDidFinishLaunching(_ n: Notification) {
        store = Store()
        viz = Viz(proc: store.engine.proc)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "Thump"
        item.button?.target = self
        item.button?.action = #selector(toggle)

        panel = DropPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 500),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isReleasedWhenClosed = false
        panel.onClose = { [weak self] in self?.closed() }
        let host = NSHostingView(rootView: Panel(store: store, viz: viz)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(white: 0.085)))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.1)))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous)))
        panel.contentView = host
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in
            self?.close()
        }

        store.onChange = { [weak self] in self?.updateIcon() }
        updateIcon()

        hotkeyAction = { [weak self] id in
            DispatchQueue.main.async {
                guard let self else { return }
                if id == 7 { self.toggle(); return }
                if id == 0 { self.store.power.toggle() }
                else if Int(id) <= Mode.allCases.count {
                    self.store.mode = Mode.allCases[Int(id) - 1]
                    if !self.store.power { self.store.power = true }
                }
                self.showHUD()
            }
        }
        registerHotkeys()
        if ProcessInfo.processInfo.environment["THUMP_OPEN"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.toggle() }
        }

        if ProcessInfo.processInfo.environment["THUMP_DEBUG"] != nil {
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                guard let p = self?.store.engine.proc else { return }
                NSLog("Thump debug: in=%.4f out=%.4f bass=%.6f running=%d", p.inRMS, p.outRMS, p.bassMeter, self?.store.engine.running == true ? 1 : 0)
            }
        }
    }

    func applicationWillTerminate(_ n: Notification) { store.engine.stop() }

    func updateIcon() {
        item.button?.image = thumpLogo(on: store.power)
    }

    /// Where to drop the panel: under the icon, unless the icon is hidden behind the notch
    /// (too many menu bar items) — then under the right side of the menu bar.
    func anchor(for size: NSSize) -> NSPoint {
        let screen = item.button?.window?.screen ?? NSScreen.main ?? NSScreen.screens[0]
        let vis = screen.visibleFrame
        var x = vis.maxX - size.width - 10
        if let bw = item.button?.window, bw.isVisible {
            let f = bw.frame
            var hidden = !screen.frame.intersects(f)
            if let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea, f.midX > l.maxX, f.midX < r.minX {
                hidden = true
            }
            if !hidden { x = f.midX - size.width / 2 }
        }
        x = max(vis.minX + 8, min(x, vis.maxX - size.width - 8))
        return NSPoint(x: x, y: vis.maxY - size.height - 6)
    }

    @objc func toggle() {
        if panel.isVisible { close(); return }
        guard let host = panel.contentView else { return }
        let screen = item.button?.window?.screen ?? NSScreen.main
        var size = host.fittingSize
        size.height = min(size.height, (screen?.visibleFrame.height ?? 900) - 16)
        panel.setFrame(NSRect(origin: anchor(for: size), size: size), display: true)
        panel.alphaValue = 0
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { $0.duration = 0.14; panel.animator().alphaValue = 1 }
        item.button?.highlight(true)
        viz.run(true)
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.close()
        }
    }

    func close() {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        closed()
    }

    func closed() {
        item.button?.highlight(false)
        viz.run(false)
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
    }

    /// Small pill under the menu bar when switching with a hotkey.
    func showHUD() {
        guard !panel.isVisible else { return }
        let text = store.power ? store.mode.title : "Thump off"
        let symbol = store.power ? store.mode.symbol : "speaker.slash"
        let view = NSHostingView(rootView:
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
                Text(text).font(.system(size: 13, weight: .semibold, design: .rounded))
            }
            .padding(.horizontal, 16).frame(height: 36)
            .background(Capsule().fill(.black.opacity(0.85)))
            .overlay(Capsule().stroke(.white.opacity(0.12)))
            .foregroundStyle(.white)
            .fixedSize())
        let size = view.fittingSize
        let panel = hud ?? {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false; p.backgroundColor = .clear; p.level = .statusBar; p.hasShadow = false
            p.ignoresMouseEvents = true; p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            hud = p; return p
        }()
        panel.contentView = view
        let screen = NSScreen.main?.frame ?? .zero
        let top = NSScreen.main?.visibleFrame.maxY ?? screen.maxY
        panel.setFrame(NSRect(x: screen.midX - size.width / 2, y: top - size.height - 10, width: size.width, height: size.height), display: true)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        hudWork?.cancel()
        let w = DispatchWorkItem { [weak panel] in
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; panel?.animator().alphaValue = 0 }, completionHandler: { panel?.orderOut(nil) })
        }
        hudWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: w)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
