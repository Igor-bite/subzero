import AppKit
import SwiftUI

// Easter eggs. None of them touches protection: they only play with the golem.
//  • Click the golem: a backflip. Click fast: flips queue up and a combo counter shows.
//  • Click the SUBZERO title in Settings 7 times in a row: a blizzard over the banner.
//  • ↑ ↑ ↓ ↓ ← → ← → B A with Settings open: the golden golem (again to turn it off).
//  • 1 December – 10 January: the golem wears a festive hat.

enum EasterEggs {
    static let goldenKey = "easter.goldenFrost"
}

// MARK: - Costumes

extension Frost {
    /// The golem in its current costume: golden after the code, hatted in the winter holidays.
    static func dressed(_ pose: Pose, golden: Bool, on date: Date = .now) -> PixelSprite {
        let rows = isFestive(date) ? hatted(sprite(pose).rows) : sprite(pose).rows
        return PixelSprite(rows: rows, palette: golden ? goldPalette : festivePalette)
    }

    static func isFestive(_ date: Date) -> Bool {
        let day = Calendar.current.dateComponents([.month, .day], from: date)
        return day.month == 12 || (day.month == 1 && (day.day ?? 99) <= 10)
    }

    /// Red cap with a white trim and a pom-pom; it replaces the ice spikes (rows 0–3).
    private static let hat = [
        "...............kkkkkk...kk......",
        "..............krrrrrrkkkwwk.....",
        ".............krrrrrrrRRkwwk.....",
        "...........kwwwwwwwwwk..kk......",
    ]

    private static func hatted(_ rows: [String]) -> [String] {
        var out = rows
        for (i, row) in hat.enumerated() where i < out.count { out[i] = row }
        return out
    }

    private static let hatColors: [Character: Color] = [
        "r": Color(red: 0.86, green: 0.13, blue: 0.16),
        "R": Color(red: 0.55, green: 0.05, blue: 0.09),
    ]

    private static let festivePalette = palette.merging(hatColors) { a, _ in a }

    private static let goldPalette: [Character: Color] = [
        "k": Color(red: 0.10, green: 0.06, blue: 0.02),
        "d": Color(red: 0.50, green: 0.31, blue: 0.06),
        "b": Color(red: 0.86, green: 0.60, blue: 0.13),
        "l": Color(red: 1.0, green: 0.82, blue: 0.32),
        "w": Color(red: 1.0, green: 0.97, blue: 0.82),
        "e": Color(red: 1.0, green: 0.40, blue: 0.20),
        "c": Color(red: 1.0, green: 0.92, blue: 0.56),
        "s": Color(red: 0.22, green: 0.13, blue: 0.04),
    ].merging(hatColors) { a, _ in a }
}

// MARK: - Backflip and combo

/// Makes the golem clickable: each click is a backflip, quick clicks queue more flips
/// and show a combo counter. `cue` flips it from outside (a bump of the value is one flip).
struct FighterTricks: ViewModifier {
    /// How high the jump goes, in points.
    var height: CGFloat = 30
    var cue = 0

    @State private var flipStart: Date?
    @State private var queued = 0
    @State private var combo = 0
    @State private var lastTap = Date.distantPast

    static let flip: TimeInterval = 0.62
    /// Clicks closer than this keep the combo going.
    static let comboGap: TimeInterval = 0.8
    private static let maxQueued = 3

    func body(content: Content) -> some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: flipStart == nil && combo < 3)) { timeline in
            let now = timeline.date
            let pose = flipPose(at: now)
            content
                .scaleEffect(x: 1, y: pose.squash, anchor: .bottom)
                .rotationEffect(.degrees(pose.angle))
                .offset(y: -pose.lift)
                .overlay(alignment: .top) { comboText(at: now) }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: tap)
        .onChange(of: cue) { flip() }
        .task(id: flipStart) {
            guard flipStart != nil else { return }
            guard (try? await Task.sleep(for: .seconds(Self.flip))) != nil else { return }
            if queued > 0 {
                queued -= 1
                flipStart = .now
            } else {
                flipStart = nil
            }
        }
        .task(id: lastTap) {
            guard combo > 0 else { return }
            guard (try? await Task.sleep(for: .seconds(Self.comboGap + 0.5))) != nil else { return }
            combo = 0
        }
    }

    private func tap() {
        let now = Date.now
        combo = now.timeIntervalSince(lastTap) < Self.comboGap ? combo + 1 : 1
        lastTap = now
        flip()
    }

    private func flip() {
        if flipStart == nil {
            flipStart = .now
        } else {
            queued = min(queued + 1, Self.maxQueued)
        }
    }

    /// Crouch, jump with a full turn backwards, land with a squash.
    /// The turn goes in 45° steps, like sprite frames.
    private func flipPose(at date: Date) -> (angle: Double, lift: CGFloat, squash: CGFloat) {
        guard let start = flipStart else { return (0, 0, 1) }
        let t = date.timeIntervalSince(start)
        let crouch = 0.1, air = 0.4, land = Self.flip - crouch - air
        switch t {
        case ..<0:
            return (0, 0, 1)
        case ..<crouch:
            return (0, 0, 1 - 0.14 * t / crouch)
        case ..<(crouch + air):
            let p = (t - crouch) / air
            let steps = (p * 8).rounded(.down)
            return (-45 * steps, height * 4 * p * (1 - p), 1)
        case ..<Self.flip:
            let p = (t - crouch - air) / land
            return (0, 0, 0.88 + 0.12 * p)
        default:
            return (0, 0, 1)
        }
    }

    @ViewBuilder
    private func comboText(at date: Date) -> some View {
        let age = date.timeIntervalSince(lastTap)
        if combo >= 3, age < Self.comboGap + 0.4 {
            let colors = combo >= 10 ? [Color.white, Arcade.ice, Arcade.iceDeep] : [Color.white, Arcade.gold, Arcade.ember]
            PixelText(text: "COMBO X\(combo)", scale: 2, colors: colors)
                .fixedSize()
                .scaleEffect(age < 0.08 ? 1.25 : 1)
                .offset(y: -22 - min(6, age * 12))
                .opacity(age > Self.comboGap ? max(0, 1 - (age - Self.comboGap) / 0.4) : 1)
                .allowsHitTesting(false)
        }
    }
}

// MARK: - Blizzard

/// Wind-driven snow over the settings banner, with a title, for a few seconds.
struct Blizzard: View {
    let start: Date
    static let duration: TimeInterval = 6

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { timeline in
            let t = timeline.date.timeIntervalSince(start)
            let fade = max(0, min(1, t / 0.6, (Self.duration - t) / 1.2))
            ZStack {
                Canvas { context, size in
                    var seed: UInt32 = 11
                    func next() -> Double {
                        seed = seed &* 1_103_515_245 &+ 12345
                        return Double(seed % 10_000) / 10_000
                    }
                    let span = size.height + 20
                    for i in 0..<160 {
                        let x0 = next() * size.width, phase = next(), speed = 50 + next() * 110
                        let big = i % 4 == 0
                        let y = (phase * span + t * speed * (big ? 1.25 : 1)).truncatingRemainder(dividingBy: span) - 10
                        let drift = t * (big ? 90 : 65) + sin(t * 2.3 + phase * 6) * 6
                        let x = (x0 + drift).truncatingRemainder(dividingBy: size.width)
                        let d: CGFloat = big ? 3 : (i % 3 == 0 ? 2 : 1)
                        context.fill(Path(CGRect(x: x.rounded(), y: y.rounded(), width: d, height: d)),
                                     with: .color(.white.opacity((big ? 0.9 : 0.6) * fade)))
                    }
                }
                PixelText(text: "BLIZZARD!", scale: 4, colors: [Color.white, Arcade.ice, Arcade.iceDeep])
                    .scaleEffect(t < 0.15 ? 1.3 : 1)
                    .opacity(t < 1.8 ? 1 : max(0, 1 - (t - 1.8) / 0.5))
            }
        }
        .allowsHitTesting(false)
    }
}

/// Counts quick clicks; `true` on the click that reaches `target`.
struct ClickStreak {
    var target = 7
    var gap: TimeInterval = 1.2
    private var count = 0
    private var last = Date.distantPast

    init(target: Int = 7, gap: TimeInterval = 1.2) {
        self.target = target
        self.gap = gap
    }

    mutating func click(at now: Date = .now) -> Bool {
        count = now.timeIntervalSince(last) < gap ? count + 1 : 1
        last = now
        guard count >= target else { return false }
        count = 0
        return true
    }
}

// MARK: - Konami code

/// Watches key presses in the app's windows for ↑ ↑ ↓ ↓ ← → ← → B A.
/// Keys are matched by physical position, so the Russian layout works too. Events pass through untouched.
struct KonamiCode: ViewModifier {
    let action: () -> Void
    @State private var monitor: Any?

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard monitor == nil else { return }
                let tracker = KonamiTracker()
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    if tracker.feed(event.keyCode) { action() }
                    return event
                }
            }
            .onDisappear {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
            }
    }
}

private final class KonamiTracker {
    // ↑ ↑ ↓ ↓ ← → ← → B A (virtual key codes).
    private static let sequence: [UInt16] = [126, 126, 125, 125, 123, 124, 123, 124, 11, 0]
    private var progress = 0

    func feed(_ key: UInt16) -> Bool {
        if key == Self.sequence[progress] {
            progress += 1
            if progress == Self.sequence.count {
                progress = 0
                return true
            }
        } else if key == Self.sequence[0] {
            // A third ↑ still counts as the start: ↑ ↑ ↑ ↓ … works.
            progress = progress == 2 ? 2 : 1
        } else {
            progress = 0
        }
        return false
    }
}
