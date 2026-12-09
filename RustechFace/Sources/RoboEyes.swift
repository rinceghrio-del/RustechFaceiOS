import SwiftUI

/// Mga expression ng mata. rawValue = key na naka-save sa Mga Utos (CommandStore.expression).
enum Mood: String, CaseIterable {
    case idle = "NORMAL"
    case alert = "HAPPY"
    case searching = "SEARCHING"
    case angry = "ANGRY"
    case sleepy = "SLEEPY"
    case surprised = "SURPRISED"
    case love = "LOVE"
    case sad = "SAD"
    case thinking = "THINKING"
    case listening = "LISTENING"

    var label: String {
        switch self {
        case .idle: return "Normal"
        case .alert: return "Masaya"
        case .searching: return "Naghahanap"
        case .angry: return "Galit"
        case .sleepy: return "Inaantok"
        case .surprised: return "Gulat"
        case .love: return "In love"
        case .sad: return "Malungkot"
        case .thinking: return "Nag-iisip"
        case .listening: return "Nakikinig"
        }
    }

    static func fromKey(_ key: String) -> Mood? {
        let k = key.trimmingCharacters(in: .whitespaces).lowercased()
        for m in Mood.allCases where m.rawValue.lowercased() == k { return m }
        return nil
    }
}

/// Port ng RoboEyesView.kt. Hindi ObservableObject - ang TimelineView ang nagre-redraw ng 60fps.
final class EyesEngine {

    // ---- Dito i-adjust ang itsura ----
    private let eyeWidthScale: CGFloat = 1.25
    private let eyeHeightScale: CGFloat = 1.10
    private let happySmile: CGFloat = 0.40
    private let angryLid: CGFloat = 0.55
    private let sadLid: CGFloat = 0.50

    private let cyan: [CGFloat] = [0, 229, 255]
    private let red: [CGFloat] = [255, 77, 77]
    private let pink: [CGFloat] = [255, 92, 160]
    private let blue: [CGFloat] = [77, 163, 255]
    private let purple: [CGFloat] = [179, 136, 255]
    private let sadBlue: [CGFloat] = [90, 170, 230]
    private let dim: [CGFloat] = [0, 170, 200]

    private var mood: Mood = .idle
    private var overrideMood: Mood? = nil
    private var overrideUntil: Double = 0

    private var blinkAmount: CGFloat = 0
    private var happyAmount: CGFloat = 0
    private var angryAmount: CGFloat = 0
    private var sleepyAmount: CGFloat = 0
    private var sadAmount: CGFloat = 0
    private var loveAmount: CGFloat = 0
    private var wScale: CGFloat = 1
    private var hScale: CGFloat = 1
    private var roundK: CGFloat = 0.35
    private var extraAmount: CGFloat = 0
    private var lastEffective: Mood = .idle
    private var curColor: [CGFloat] = [0, 229, 255]

    private var lookX: CGFloat = 0
    private var lookY: CGFloat = 0
    private var lookTargetX: CGFloat = 0
    private var lookTargetY: CGFloat = 0

    private var nextBlinkAt: Double = 0
    private var nextLookChangeAt: Double = 0
    private var blinkPhase = 0
    private var lastTime: Double = 0
    private var acc: Double = 0

    private let lock = NSLock()

    init() {
        let now = Date().timeIntervalSinceReferenceDate
        nextBlinkAt = now + 2.0
        nextLookChangeAt = now + 2.0
    }

    // MARK: - Public (ligtas tawagin kahit saang thread)

    func setMood(_ newMood: Mood) {
        lock.lock()
        defer { lock.unlock() }
        if mood == newMood { return }
        mood = newMood
        scheduleNextLookChange(now: Date().timeIntervalSinceReferenceDate)
    }

    func currentMood() -> Mood {
        lock.lock()
        defer { lock.unlock() }
        return mood
    }

    /// Ipakita ang `flash` nang `duration` segundo, tapos kusang babalik sa dating mood.
    func flashMood(_ flash: Mood, duration: Double = 2.0) {
        lock.lock()
        defer { lock.unlock() }
        overrideMood = flash
        overrideUntil = Date().timeIntervalSinceReferenceDate + duration
    }

    func clearFlash() {
        lock.lock()
        defer { lock.unlock() }
        overrideMood = nil
        overrideUntil = 0
    }

    // MARK: - Internals

    private func effectiveMood(_ now: Double) -> Mood {
        if let o = overrideMood, now < overrideUntil { return o }
        return mood
    }

    private func randRange(_ a: Double, _ b: Double) -> Double {
        return Double.random(in: a...b)
    }

    private func scheduleNextBlink(now: Double) {
        let sleepy = effectiveMood(now) == .sleepy
        nextBlinkAt = now + (sleepy ? randRange(3.5, 6.0) : randRange(1.4, 3.8))
    }

    private func scheduleNextLookChange(now: Double) {
        nextLookChangeAt = now + randRange(1.5, 3.8)
        if mood == .searching {
            lookTargetX = CGFloat.random(in: -1...1)
        } else {
            lookTargetX = CGFloat.random(in: -0.6...0.6)
        }
        lookTargetY = CGFloat.random(in: -0.3...0.3)
    }

    private func approach(_ cur: CGFloat, _ target: CGFloat, _ k: CGFloat) -> CGFloat {
        let v = cur + (target - cur) * k
        return abs(target - v) < 0.01 ? target : v
    }

    /// Isang hakbang (kapareho ng 16ms tick sa Android).
    private func step(now: Double) {
        let m = effectiveMood(now)

        if blinkPhase == 0 && now >= nextBlinkAt { blinkPhase = 1 }
        if blinkPhase == 1 {
            blinkAmount += 0.26
            if blinkAmount >= 1 { blinkAmount = 1; blinkPhase = 2 }
        } else if blinkPhase == 2 {
            blinkAmount -= 0.26
            if blinkAmount <= 0 {
                blinkAmount = 0
                blinkPhase = 0
                scheduleNextBlink(now: now)
            }
        }

        if now >= nextLookChangeAt { scheduleNextLookChange(now: now) }
        if m == .angry {
            lookTargetX = 0
            lookTargetY = 0
        } else if m == .thinking {
            lookTargetX = 0.7
            lookTargetY = -0.9
        }
        lookX += (lookTargetX - lookX) * 0.07
        lookY += (lookTargetY - lookY) * 0.07

        happyAmount = approach(happyAmount, m == .alert ? 1 : 0, 0.2)
        angryAmount = approach(angryAmount, m == .angry ? 1 : 0, 0.25)
        sleepyAmount = approach(sleepyAmount, m == .sleepy ? 0.62 : 0, 0.12)
        sadAmount = approach(sadAmount, m == .sad ? 1 : 0, 0.14)
        loveAmount = approach(loveAmount, m == .love ? 1 : 0, 0.14)

        var colorT = cyan
        var wT: CGFloat = 1
        var hT: CGFloat = 1
        var rT: CGFloat = 0.35
        switch m {
        case .angry: colorT = red
        case .sleepy: colorT = dim; hT = 0.9
        case .surprised: colorT = cyan; wT = 0.72; hT = 1.3; rT = 0.5
        case .love: colorT = pink
        case .sad: colorT = sadBlue
        case .thinking: colorT = purple; hT = 0.8
        case .listening: colorT = blue; wT = 1.1; hT = 1.08
        default: colorT = cyan
        }
        wScale += (wT - wScale) * 0.14
        hScale += (hT - hScale) * 0.14
        roundK += (rT - roundK) * 0.14
        for i in 0..<3 { curColor[i] += (colorT[i] - curColor[i]) * 0.14 }

        if m != lastEffective {
            lastEffective = m
            extraAmount = 0
        }
        extraAmount += (1 - extraAmount) * 0.14
    }

    private func color(_ c: [CGFloat], _ a: CGFloat) -> Color {
        return Color(.sRGB, red: Double(c[0] / 255), green: Double(c[1] / 255), blue: Double(c[2] / 255), opacity: Double(max(0, min(1, a))))
    }

    // MARK: - Drawing

    func render(_ gc: inout GraphicsContext, size: CGSize, now: Double) {
        lock.lock()
        // time-based na stepping (60 steps/segundo) para pareho ang bilis sa 60Hz at 120Hz
        if lastTime == 0 { lastTime = now }
        acc += min(0.1, max(0, now - lastTime))
        lastTime = now
        var n = 0
        while acc >= 1.0 / 60.0 && n < 6 {
            step(now: now)
            acc -= 1.0 / 60.0
            n += 1
        }
        let m = effectiveMood(now)
        let flashing = overrideMood != nil && now < overrideUntil
        // kopya ng state para sa drawing
        let w = size.width
        let h = size.height
        let blink = blinkAmount
        let wS = wScale, hS = hScale, rK = roundK
        let lx = lookX, ly = lookY
        let sleepyAmt = sleepyAmount
        let angryAmt = angryAmount
        let loveAmt = loveAmount
        let happyAmt = happyAmount
        let sadAmt = sadAmount
        let extra = extraAmount
        let col = curColor
        lock.unlock()

        gc.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))

        let eyeW = w * 0.22 * eyeWidthScale * wS
        let eyeH = h * 0.28 * eyeHeightScale * hS * max(1 - blink, 0.06)
        let spacing = w * 0.10

        var sleepyEff: CGFloat = 0
        if sleepyAmt > 0.01 {
            sleepyEff = max(0, sleepyAmt + 0.07 * CGFloat(sin(now / 0.65)))
        }

        let centerY = h / 2 + ly * h * 0.08 + sleepyEff * h * 0.05
        var shake: CGFloat = 0
        if flashing && angryAmt > 0.3 {
            shake = CGFloat(sin(now / 0.032)) * w * 0.005 * angryAmt
        }
        let shiftX = lx * w * 0.06 + shake

        let leftCX = w / 2 - spacing / 2 - eyeW / 2 + shiftX
        let rightCX = w / 2 + spacing / 2 + eyeW / 2 + shiftX
        let radius = min(eyeW, eyeH) * rK
        let pulse = 1 + 0.08 * CGFloat(sin(now / 0.17))

        drawEye(&gc, cx: leftCX, cy: centerY, w: eyeW, h: eyeH, radius: radius, isLeft: true, sleepyEff: sleepyEff,
                pulse: pulse, col: col, love: loveAmt, happy: happyAmt, angry: angryAmt, sad: sadAmt)
        drawEye(&gc, cx: rightCX, cy: centerY, w: eyeW, h: eyeH, radius: radius, isLeft: false, sleepyEff: sleepyEff,
                pulse: pulse, col: col, love: loveAmt, happy: happyAmt, angry: angryAmt, sad: sadAmt)

        drawExtras(&gc, mood: m, now: now, size: size, leftCX: leftCX, cy: centerY, ew: eyeW, eh: eyeH, a: min(1, max(0, extra)))
    }

    private func drawEye(_ gc: inout GraphicsContext, cx: CGFloat, cy: CGFloat, w: CGFloat, h: CGFloat, radius: CGFloat,
                         isLeft: Bool, sleepyEff: CGFloat, pulse: CGFloat, col: [CGFloat],
                         love: CGFloat, happy: CGFloat, angry: CGFloat, sad: CGFloat) {
        let left = cx - w / 2
        let right = cx + w / 2
        let top = cy - h / 2
        let bottom = cy + h / 2

        if love < 0.98 {
            let r = CGRect(x: left, y: top, width: w, height: h)
            gc.fill(Path(roundedRect: r, cornerRadius: radius), with: .color(color(col, 1 - love)))
        }
        if love > 0.02 {
            let s = w * 0.95 * pulse
            var heart = Path()
            heart.move(to: CGPoint(x: cx, y: cy + s * 0.45))
            heart.addCurve(to: CGPoint(x: cx, y: cy - s * 0.3),
                           control1: CGPoint(x: cx - s * 0.9, y: cy - s * 0.05),
                           control2: CGPoint(x: cx - s * 0.55, y: cy - s * 0.75))
            heart.addCurve(to: CGPoint(x: cx, y: cy + s * 0.45),
                           control1: CGPoint(x: cx + s * 0.55, y: cy - s * 0.75),
                           control2: CGPoint(x: cx + s * 0.9, y: cy - s * 0.05))
            heart.closeSubpath()
            gc.fill(heart, with: .color(color(col, love)))
        }

        // HAPPY: itim na "lower eyelid" na itinataas mula sa ibaba - lumalabas na ngiti
        if happy > 0 {
            let offset = h * happySmile * happy
            let pad = w * 0.03
            let r = CGRect(x: left - pad, y: bottom - offset, width: (right + pad) - (left - pad), height: h)
            gc.fill(Path(roundedRect: r, cornerRadius: radius), with: .color(.black))
        }

        // ANGRY: itim na tatsulok sa itaas (\ /)
        if angry > 0 {
            let lidH = h * angryLid * angry
            var p = Path()
            p.move(to: CGPoint(x: left - 2, y: top - 2))
            p.addLine(to: CGPoint(x: right + 2, y: top - 2))
            if isLeft {
                p.addLine(to: CGPoint(x: right + 2, y: top + lidH + 2))
            } else {
                p.addLine(to: CGPoint(x: left - 2, y: top + lidH + 2))
            }
            p.closeSubpath()
            gc.fill(p, with: .color(.black))
        }

        // SAD: kabaligtaran ng galit (/ \)
        if sad > 0 {
            let lidH = h * sadLid * sad
            var p = Path()
            p.move(to: CGPoint(x: left - 2, y: top - 2))
            p.addLine(to: CGPoint(x: right + 2, y: top - 2))
            if isLeft {
                p.addLine(to: CGPoint(x: left - 2, y: top + lidH + 2))
            } else {
                p.addLine(to: CGPoint(x: right + 2, y: top + lidH + 2))
            }
            p.closeSubpath()
            gc.fill(p, with: .color(.black))
        }

        // SLEEPY: bumababang talukap
        if sleepyEff > 0.01 {
            let r = CGRect(x: left - 2, y: top - 2, width: (right + 2) - (left - 2), height: (top + h * sleepyEff) - (top - 2))
            gc.fill(Path(r), with: .color(.black))
        }
    }

    private func drawExtras(_ gc: inout GraphicsContext, mood m: Mood, now: Double, size: CGSize,
                            leftCX: CGFloat, cy: CGFloat, ew: CGFloat, eh: CGFloat, a: CGFloat) {
        let w = size.width
        let h = size.height

        switch m {
        case .sleepy:
            for j in 0..<3 {
                let ph = CGFloat((now * 1000.0 / 45.0 + Double(j) * 38.0).truncatingRemainder(dividingBy: 110.0)) / 110.0
                let alpha = (1 - ph) * a
                let t = Text("z").font(.system(size: h * 0.09, weight: .bold)).foregroundColor(color(dim, alpha))
                let pt = CGPoint(x: w * 0.8 + CGFloat(j) * w * 0.025 + ph * w * 0.022, y: h * 0.34 - ph * h * 0.19)
                gc.draw(t, at: pt, anchor: .bottomLeading)
            }
        case .sad:
            let ph = CGFloat((now * 1000.0 / 16.0).truncatingRemainder(dividingBy: 70.0)) / 70.0
            let alpha = (1 - ph * 0.8) * a
            let tx = leftCX - ew * 0.3
            let ty = cy + eh / 2 + ph * h * 0.22
            let r = CGRect(x: tx - h * 0.02, y: ty - h * 0.033, width: h * 0.04, height: h * 0.066)
            gc.fill(Path(ellipseIn: r), with: .color(Color(.sRGB, red: 120.0 / 255, green: 190.0 / 255, blue: 1.0, opacity: Double(max(0, min(1, alpha))))))
        case .thinking:
            for j in 0..<3 {
                let by = CGFloat(abs(sin(now / 0.23 - Double(j) * 0.7))) * h * 0.05
                let c = CGPoint(x: w * 0.76 + CGFloat(j) * w * 0.031, y: h * 0.2 - by)
                let rad = h * 0.02
                let r = CGRect(x: c.x - rad, y: c.y - rad, width: rad * 2, height: rad * 2)
                gc.fill(Path(ellipseIn: r), with: .color(color(purple, a)))
            }
        case .listening:
            let barW = w * 0.0125
            for j in 0..<5 {
                let bh = h * 0.04 + CGFloat(abs(sin(now / 0.15 + Double(j) * 1.1))) * h * 0.115
                let bx = w / 2 + CGFloat(j - 2) * w * 0.028
                let r = CGRect(x: bx - barW / 2, y: h * 0.9 - bh, width: barW, height: bh)
                gc.fill(Path(roundedRect: r, cornerRadius: barW / 2), with: .color(color(blue, a)))
            }
        case .surprised:
            let t = Text("!").font(.system(size: h * 0.14, weight: .bold)).foregroundColor(color(cyan, a))
            gc.draw(t, at: CGPoint(x: w * 0.8, y: h * 0.3 + CGFloat(sin(now / 0.12)) * 3), anchor: .bottomLeading)
        default:
            break
        }
    }
}

/// SwiftUI view na nagdodrowing ng EyesEngine.
struct RoboEyesView: View {
    let engine: EyesEngine

    var body: some View {
        TimelineView(.animation) { timeline in
            let now = timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                engine.render(&context, size: size, now: now)
            }
        }
        .background(Color.black)
    }
}
