// Braincell: little peekers in the menu bar who share one braincell. They show up while you and a
// friend (or up to five of them, one maybe as the big one) are mid-turn in Claude Code, and act out
// what each Claude is doing. Yours can also stay out on its own.
//
// Build: swiftc -O -swift-version 5 Braincell.swift -o Braincell   (install.sh does this)
// Try:   Braincell --demo

import AppKit
import CryptoKit

let staleAfter: TimeInterval = 900    // a session silent for this long has stopped (Esc fires no hook)
let idleGrace: TimeInterval = 120     // stay "busy" this long after a turn ends, to bridge the pause between prompts
let reannounce: TimeInterval = 1200   // repeat "busy" this often...
let friendLease: TimeInterval = 2700  // ...and forget a friend's "busy" once it's this old
let napFor: TimeInterval = 300        // whoever stops sleeps this long before leaving
let squabbleOdds = 70_000             // the twins' squabble: one chance in this many each quiet moment together, so every couple of months
let longDay: TimeInterval = 4 * 3600  // after this much work in a day, a twin is worn out
let detailEvery: TimeInterval = 180   // say what I'm doing at most this often
let firstWords: TimeInterval = 20     // a turn's first "busy" waits this long for something more to say than "thinking"
// A relay takes only so many messages a day (ntfy.sh: 250 from one network). Every message of
// mine comes out of an allowance that refills slowly and is remembered across restarts: one more
// every 8 minutes, or, while the relay says there's plenty left today, often enough to spread my
// share of it until the count starts over. The last few are kept for "busy" and "idle".
let allowance = (full: 30.0, every: 480.0, fastest: 120.0, spare: 10.0)   // how many when full, seconds until one more (slowest, fastest), how many are kept back
let netCheck = (every: 15, minGap: 600.0, maxGap: 7200.0)  // ask the relay about this network's allowance after this many messages, within these bounds
let tightBelow: TimeInterval = 900    // with under one message per this long left for me, "busy" and "idle" stretch out too
let repo = "Aeronyx/braincell"        // where a newer version would come from
let accent = NSColor(srgbRed: 0.91, green: 0.55, blue: 0.37, alpha: 1)

let home = ProcessInfo.processInfo.environment["BRAINCELL_HOME"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".braincell")
let busyDir = home.appendingPathComponent("busy")
let debug = ProcessInfo.processInfo.environment["BRAINCELL_DEBUG"] != nil
let web: URLSession = {               // everything that touches the network goes through here: the relay and, once a day, GitHub
    let c = URLSessionConfiguration.ephemeral
    c.waitsForConnectivity = true     // offline: wait quietly instead of retrying
    return URLSession(configuration: c)
}()

func log(_ s: @autoclosure () -> String) {
    if debug { FileHandle.standardError.write((s() + "\n").data(using: .utf8)!) }
}

@MainActor @discardableResult
func after(_ seconds: TimeInterval, repeats: Bool = false, _ body: @escaping @MainActor () -> Void) -> Timer {
    let t = Timer(timeInterval: seconds, repeats: repeats) { _ in MainActor.assumeIsolated(body) }
    t.tolerance = repeats ? 0 : min(1, seconds * 0.1)
    RunLoop.main.add(t, forMode: .common)
    return t
}

// MARK: - What a Claude is up to

enum Doing: String {
    case think, read, write, run, web, plan, team, wait, tidy

    init(tool: String) {
        let t = tool.lowercased()
        func any(_ names: String...) -> Bool { names.contains { t == $0 || t.hasSuffix("__" + $0) } }
        if any("read", "grep", "glob", "ls", "notebookread", "toolsearch") { self = .read }
        else if any("edit", "write", "multiedit", "notebookedit") { self = .write }
        else if any("bash", "bashoutput", "killshell", "monitor") || t.contains("terminal") { self = .run }
        else if any("websearch", "webfetch") || t.contains("browser") || t.contains("chrome") { self = .web }
        else if any("todowrite", "taskcreate", "taskupdate", "tasklist", "taskget", "update_plan", "enterplanmode", "exitplanmode") { self = .plan }
        else if any("agent", "task", "workflow", "sendmessage", "start_session") { self = .team }
        else if any("askuserquestion") { self = .wait }
        else { self = .think }
    }

    var phrase: String {
        switch self {
        case .think: return "thinking"
        case .read: return "reading"
        case .write: return "writing"
        case .run: return "running commands"
        case .web: return "browsing the web"
        case .plan: return "planning"
        case .team: return "orchestrating agents"
        case .wait: return "waiting for an answer"
        case .tidy: return "tidying its memory"
        }
    }

    var beat: Double {      // how long its gesture lasts
        switch self {
        case .think: return 1.8
        case .read: return 2.4
        case .write: return 1.8
        case .run: return 1.8
        case .web: return 2.4
        case .plan: return 2.6
        case .team: return 2.4
        case .wait: return 2.2
        case .tidy: return 1.6
        }
    }
}

/// weary: after a long day's work. fresh: on a Claude model it hasn't used before. spent: out of usage.
enum Mood: String { case fine, weary, fresh, spent }

struct Mind: Equatable {
    var busy = false
    var doing = Doing.think
    var label: String?      // a few words from Claude's own to-do list or command description
    var ticked = 0          // to-do items finished this turn
    var pushed = 0          // and pushes that went through
    var mood = Mood.fine

    var words: String {
        guard busy else { return mood == .spent ? "out of usage" : "taking a break" }
        return (doing == .wait ? doing.phrase : label ?? doing.phrase) + "…"
    }
}

/// "Adding custom widgets to the settings page." becomes "adding custom widgets".
func brief(_ text: String) -> String? {
    let filler: Set<String> = ["a", "an", "the", "to", "of", "in", "on", "for", "and", "with", "from", "into", "at", "by"]
    var words: [String] = [], weight = 0
    for word in text.split(whereSeparator: { $0.isWhitespace }).map(String.init) {
        if weight == 3 || words.joined(separator: " ").count + word.count > 30 { break }
        words.append(word)
        if !filler.contains(word.lowercased()) { weight += 1 }
    }
    while let last = words.last, filler.contains(last.lowercased()) { words.removeLast() }
    var s = words.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ".,:;…!- "))
    if let first = s.first, s.dropFirst().first?.isLowercase == true { s = first.lowercased() + s.dropFirst() }
    return s.isEmpty ? nil : s
}

/// For events too long to arrive as whole JSON.
func capture(_ pattern: String, in text: String) -> String? {
    guard let re = try? NSRegularExpression(pattern: pattern),
          let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), m.numberOfRanges > 1,
          let r = Range(m.range(at: 1), in: text) else { return nil }
    return String(text[r])
}

/// One Claude Code session, pieced together from the lines its hook logs.
struct Session {
    var born: Date?                 // each turn starts a new log file
    var offset: UInt64 = 0          // how much of it has been read
    var doing = Doing.think
    var task: String?               // the to-do item Claude says it's on
    var purpose: String?            // what Claude says the current command or subagent is for
    var ticked = 0, pushed = 0
    var plan: [String] = [], at = 0 // desktop app task list: its steps, and the current one
    var tasks: [String] = []        // CLI task list: created in order, then addressed by number

    mutating func apply(_ line: String) {
        switch line {
        case "prompt": doing = .think; task = nil; purpose = nil; ticked = 0; pushed = 0
        case "push": pushed += 1
        case "wait": doing = .wait
        case "done": if doing == .wait { doing = .think }
        case "tidy": doing = .tidy
        default:
            guard line.hasPrefix("tool ") else { return }
            let json = String(line.dropFirst(5))
            let event = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
            let name = event?["tool_name"] as? String ?? capture(#""tool_name"\s*:\s*"([^"]+)""#, in: json) ?? ""
            let input = event?["tool_input"] as? [String: Any] ?? [:]
            let key = name.lowercased(), before = task
            doing = Doing(tool: name)

            if key == "todowrite" {
                let current = (input["todos"] as? [[String: Any]])?.first { $0["status"] as? String == "in_progress" }
                task = (current?["activeForm"] ?? current?["content"]) as? String
            } else if key.hasSuffix("update_plan") {
                if let items = input["items"] as? [[String: Any]] {
                    plan = items.map { $0["content"] as? String ?? "" }
                    at = items.firstIndex { $0["status"] as? String == "in_progress" } ?? plan.count
                } else if let start = input["start"] as? Int {
                    at = start - 1
                } else if input["advance"] as? Bool == true {
                    at += 1
                }
                task = plan.indices.contains(at) ? plan[at] : nil
            } else if key == "taskcreate" {
                tasks.append((input["activeForm"] ?? input["subject"]) as? String ?? "")
            } else if key == "taskupdate" {
                let number = (Int("\(input["taskId"] ?? "")") ?? 0) - 1
                if tasks.indices.contains(number) {
                    let status = input["status"] as? String
                    if status == "in_progress" { task = tasks[number] } else if status == "completed", task == tasks[number] { task = nil }
                }
            } else if doing == .run || doing == .team {
                purpose = input["description"] as? String ?? capture(#""description"\s*:\s*"((?:[^"\\]|\\.)*)""#, in: json)
            } else {
                purpose = nil
            }
            if let before, task != before { ticked += 1 }
        }
    }

    var mind: Mind { Mind(busy: true, doing: doing, label: (task ?? purpose).flatMap(brief), ticked: ticked, pushed: pushed) }
}

// MARK: - The twins

/// A value that glides from one keyframe to the next: (time, value) pairs, in order.
func key(_ t: Double, _ frames: [(Double, CGFloat)]) -> CGFloat {
    var last = frames[0]
    for next in frames {
        if t < next.0 {
            let u = CGFloat(max(0, (t - last.0) / max(next.0 - last.0, 0.001)))
            return last.1 + (next.1 - last.1) * u * u * (3 - 2 * u)
        }
        last = next
    }
    return last.1
}

/// How a little one looks, the same on every Mac, so everyone can tell who's who, and how it carries itself:
/// a cheeky devil (red-tipped horns, red-hot when it's up to something), a cowboy chewing a straw, a sleepy green
/// sprout, a unicorn with a rainbow horn and a temper, a grump with one long furrowed brow, or nothing at all. Each
/// has a build of its own, too. The big one is always a grump.
enum Look: String, CaseIterable {
    case plain, devil, cowboy = "tooth", sprout, unicorn, grump      // (a cowboy is "tooth" to the installer, and between Macs: it once had a buck tooth)

    /// How wide it is, how high it peeks, where its eyes are (apart, and down from its top), and how far out its paws hold the ledge.
    var build: (width: CGFloat, top: CGFloat, eyeGap: CGFloat, eyeDrop: CGFloat, paw: CGFloat) {
        switch self {
        case .plain: return (10.0, 8.7, 2.15, 4.2, 6.95)
        case .devil: return (9.5, 9.1, 2.05, 4.4, 6.7)
        case .cowboy: return (10.3, 8.9, 2.15, 3.75, 7.05)
        case .sprout: return (9.8, 8.8, 2.1, 4.3, 6.85)
        case .unicorn: return (9.4, 9.2, 2.0, 4.3, 6.65)
        case .grump: return (10.2, 8.8, 2.2, 4.5, 7.0)
        }
    }
}

/// Draws the peekers and their braincell: little ones on the ledge (up to six, in front and then on
/// tiptoe behind) and, when one of us joined as the big one, a big one in the back middle. Coordinates
/// are points, with y = 0 on the ledge they peek over; anything below it is out of sight. They keep
/// still most of the time: movement comes in short, smooth bursts (the smallest of them a blink, or a
/// look), and between them nothing is redrawn.
final class Twins: NSView {
    static let seats = 7                            // 2 is the big one's, the rest little ones': 0 is mine, unless I joined as the big one
    static let frame: CGFloat = 48                  // the widest a group gets: everything is measured from its right edge
    static let pair: CGFloat = 34                   // the slot two little ones need (with the big one behind them, too)...
    static let soloWidth: CGFloat = 17.2            // ...one on its own...
    static let bigSoloWidth: CGFloat = 30           // ...and the big one on its own
    static let ledgeBelowCenter: CGFloat = 8        // centered: how far under the menu bar's midline the ledge sits
    static let backInk: CGFloat = 0.88              // how strongly the ones on tiptoe at the back are drawn (a thin gap sets them apart)
    private static let doze: CGFloat = 3.4          // how far a sleeping head sinks
    private static let heavy = 1.8                  // how much longer the big one takes over everything it does
    var showOff = false                             // the demo: rare moments come up often, and long waits are short
    var mine = 0                                    // my seat: 0, or 2 if I joined as the big one
    var onWidth: ((CGFloat) -> Void)?               // makes room in the menu bar before company shows, and gives it back after
    var onSquabble: (() -> Void)?                   // they've fallen out, by chance: my friends' Macs should see it too
    var onFree: (() -> Void)?                       // a squabble is over: they can be told what they missed

    // Seat 2 is the big one's, at the back in the middle. The little ones stand in front, and once the front
    // is full, on tiptoe behind (drawn fainter, their paws out of sight). Mine is solid, my friends' outlined.
    private struct Twin { let x, width, top, eyeGap, eyeY, paw, scale: CGFloat }
    private var looks = Array(repeating: Look.plain, count: Twins.seats)
    func setLook(_ who: Int, _ look: Look) { if looks[who] != look { looks[who] = look; redraw() } }

    // Tweened poses, for each seat. paws, up, cellUp: 0 = below the ledge, 1 = in place. sink: 1 = dozing low.
    // lid: 1 = eyes shut. ko: 1 = eyes crossed out. x: where it stands. rise: how far up on its toes it is, at the back.
    // reach: how far out its paws hold the ledge (tucked in when the one beside it stands close).
    // perch: 1 = the braincell rests on two little ones' paws. center: 1 = level with the other icons.
    private var pose: [String: CGFloat] = {
        var pose: [String: CGFloat] = ["cellUp": 0, "perch": 0, "center": 0]
        for i in 0..<Twins.seats { for part in ["paws", "up", "sink", "lid", "ko", "x", "rise", "reach"] { pose[part + "\(i)"] = 0 } }
        return pose
    }()
    private enum Ease { case smooth, spring, windUp, settle }    // spring overshoots at the end; windUp pulls back first; settle is a heavy spring
    private struct Tween { let start: CFTimeInterval, length: Double, from, to: CGFloat, ease: Ease, then: (() -> Void)? }
    private var tweens: [String: Tween] = [:]

    private var here = Array(repeating: false, count: Twins.seats)      // who is out on the ledge. Nobody's is out without mine
    private var awake = Array(repeating: false, count: Twins.seats)     // only a twin that is out can be
    private var doing = Array(repeating: Doing.think, count: Twins.seats)
    private var mood = Array(repeating: Mood.fine, count: Twins.seats)
    private var since = Array(repeating: CFTimeInterval(0), count: Twins.seats)     // when each started what it's doing now
    private var woke = Array(repeating: CFTimeInterval(0), count: Twins.seats)      // when each last woke up
    private var slept = Array(repeating: Date.distantPast, count: Twins.seats)      // when each last dropped off
    private var acted = Array(repeating: CFTimeInterval(0), count: Twins.seats)     // when each last acted out its work: it keeps still for a while after
    private var lastMet: Date?                      // when two little ones were last awake together

    // Who stands where. The little ones keep their place in the order they came out, and their row while
    // they can; a newcomer slips in wherever that moves the others least.
    private var order: [Int] = []                   // the little ones out, in the order they came
    private var behind = Set<Int>()                 // those of them on tiptoe at the back
    private var slot = Twins.soloWidth              // how wide the menu bar's slot is, as far as I know
    var room = Twins.frame {                        // the widest the menu bar has room for: with less, they stand closer
        didSet { if room != oldValue, scene == nil, here.contains(true) { relayout(delay: 0) } }
    }
    private var arranged = Twins.soloWidth          // how wide it's about to be
    private var narrowing: Timer?                   // gives the room back once they've closed up

    // The braincell: over someone's head, or between two little ones side by side (shared, or set down on their
    // paws). On its way over it arcs (lobbed, or blown with a wobble), skips, rolls off a tipped head, or goes
    // from paw to paw; landing is what whoever gets it does then: catches it, fumbles it, or nods its thanks.
    private struct Spot: Equatable {
        var a: Int, b: Int? = nil
        init(_ a: Int, _ b: Int? = nil) { self.a = a; self.b = b }
        func has(_ who: Int) -> Bool { b == nil && a == who }
    }
    private enum Path { case arc, skip, roll, handed, loop }
    private struct Hop { var from, to: Spot, start: CFTimeInterval, length: Double, height: CGFloat, wobble: CGFloat = 0, header = false, path = Path.arc, landing: Move?, origin: NSPoint? = nil }
    private var cell = Spot(0)
    private var hop: Hop?
    private var holder = 0      // who has it when nothing else decides: whoever switched tasks last
    private var lastHop: CFTimeInterval = 0
    private var nextPass: CFTimeInterval = 0
    private var nextTrick: CFTimeInterval = 0, trick = 0    // on its own, my twin finds things to do: when, and which is next
    private var twinkle: CFTimeInterval = -60, nextTwinkle: CFTimeInterval = 0
    private var sweep = Array(repeating: CGFloat(1), count: Twins.seats)     // which way something drifting by overhead goes, for each
    private var surf: [Int] = []                            // crowd-surfing: the heads it has still to go over
    private enum Season { case none, pumpkin, snow }
    private var season = Season.none, cheered = 0           // Halloween, or Christmas; and the last New Year they saw in
    private var middle: CGFloat = 0                         // a huddle: where they all lean in to

    // A gesture is one short burst of movement by one twin.
    private enum Move: Equatable {
        case act(Doing), catchIt, bump, greet, glad, toss, grab, five, yawn, stretch
        case hug, peek, bye, lookUp, nod            // meeting and parting
        case juggle, header, admire, seek           // what my twin gets up to on its own
        case hum, scratch, hop, sneeze              // little things any of them does now and then
        case hiccup, slowBlink, peer, doze, giggle, eureka, sigh
        case whistle, polish, balance, bashful, wink    // ...and that only the little ones do
        case stroke, prod, catchZ, aww, ears, prop  // what the little one that's up does for the one asleep beside it...
        case dream, jostled, snore, slump           // ...and what that one does in its sleep
        case whisper, hear, poke, poked, copycat    // little things between two little ones side by side
        case pat, patted, stare, blinks, duck, startle, watch, clap, show, ooh, volley, returnIt, glance
        case tickle, squirm, jinx, brainwave, sing, join, paper, rock, huff, cheer
        case bob, huddle, cheese                    // everyone together: the wave, a huddle, and a photo
        case bloom, bunny                           // a sprout flowers when a to-do is done; the plain one makes ears of its paws
        case scheme, snicker, fork, simmer, loaf    // a devil's: a cheeky plan, a snicker, the braincell pinched with a pitchfork, a warm glow, a lean on its pitchfork
        case howdy, chuckle, pratfall, chew, siesta     // a cowboy's: a nod, a quiet chuckle, a slip off the ledge, a chew on its straw, forty winks
        case shrug, daydream, flutter, bask         // a sprout's: whatever, its head in the clouds, a butterfly, a spell in the sun
        case prance, magic, temper, levitate, dispel, preen, stargaze  // a unicorn's: a prance, a little magic, a tantrum, the braincell sent over by magic, a raincloud lifted, a toss of her mane, a wish
        case harrumph, roll, glare, cursed, tsk, mutter     // a grump's: a huff, an eye-roll, a glare, a raincloud all its own, a shake of the head, a mutter
        case chat, reply                            // a word between two of them
        case ship, blown, marvel                    // a push; the big one's sneeze; fireworks
        case tip, blow, offer, take, nudge, beckon, fumble, thanks     // ways the little ones pass the braincell, and get it
        case squabble
    }
    private struct Gesture { let move: Move, start: CFTimeInterval, length: Double; var cut: CFTimeInterval?; var aim = -1 }    // aim: the seat it's turned to
    private var gesture = Array(repeating: Gesture?.none, count: Twins.seats)
    private var queued = Array(repeating: (move: Move, length: Double, aim: Int)?.none, count: Twins.seats)
    private var settled = Array(repeating: CFTimeInterval(0), count: Twins.seats)   // a twin that just arrived or woke takes a moment before its next gesture
    private var owed: (move: Move, pair: [Int])?                                    // something they do together, once each of them has a moment
    private var finished = Array(repeating: CFTimeInterval(0), count: Twins.seats)  // when each last finished a gesture

    // Between its bigger moments an awake twin is never quite still: it blinks every few seconds, and now
    // and then its eyes wander off somewhere and come back, or it tilts its head, nods to itself, smiles
    // at a thought, ponders, shifts on the ledge, or drums a paw. A musing sits on top of anything else
    // and gives way the moment a gesture starts, so it never holds one up. The more of them there are, the
    // less often each one does, so a crowd is no busier than two.
    private enum Muse { case look(CGFloat, CGFloat), meet(CGFloat), tilt(CGFloat), nod, smile, hmm(CGFloat), shift(CGFloat), tap(CGFloat), shimmer }
    // And while a unicorn thinks, her rainbow flows slowly up her horn, easing off when she stops (or waits on you): how far it's
    // come, in bands, and how fast it's going (1: full speed). The clock ticks a few times a second for it, and no faster.
    private var swirl = Array(repeating: (at: CGFloat(0), speed: CGFloat(0)), count: Twins.seats), swirled: CFTimeInterval = 0
    private func thinking(_ who: Int) -> Bool { who != 2 && looks[who] == .unicorn && here[who] && awake[who] && doing[who] != .wait }
    private struct Musing { let muse: Muse, start: CFTimeInterval, length: Double; var cut: CFTimeInterval? }
    private var musing = Array(repeating: Musing?.none, count: Twins.seats)
    private var nextMuse = Array(repeating: CFTimeInterval(0), count: Twins.seats), nextBlink = Array(repeating: CFTimeInterval(0), count: Twins.seats)
    private var idling: Timer?

    // Little things that drift away from a twin: a sleeper's z, a bead of sweat, a whistled note, a heart. drift: how far
    // it goes sideways. gone: how far through its life it's snuffed out (caught, by whoever's paw `by` is).
    private struct Wisp {
        enum Kind { case z, sweat, note, heart, spark, flash, snow, cloud, drift, puff, butterfly, orbit }
        let who: Int, kind: Kind, x, y, side, size: CGFloat, start: CFTimeInterval
        var drift: CGFloat = 1.4, gone: CGFloat = 1, by = -1
        var vx: CGFloat = 0, vy: CGFloat = 0, fall: CGFloat = 0, drag: CGFloat = 0, life = 2.4, lit = false    // a spark: how it flies, and falls (with drag, as fast as it falls at most); how long any lasts; braincell-coloured
    }
    private static let caught: CGFloat = 0.63       // where a z is caught, through its life
    private var wisps: [Wisp] = []
    private var nextWisp = Array(repeating: CFTimeInterval(0), count: Twins.seats)

    private var frames: Timer?, rate = 0.0, drawn: [CGFloat] = []      // the frame clock, how fast it ticks, and the last frame drawn, as numbers (see sight)
    private var life: Timer?
    weak var button: NSView?    // the status item's button knows whether the menu bar is light or dark
    var edge: CGFloat? { didSet { if edge != oldValue { redraw() } } }      // where the menu bar slot ends, on the right
    var inButton = false {      // living in the status item's button: its bottom edge is the ledge
        didSet { if inButton != oldValue { needsDisplay = true; canvas.setNeedsDisplay(); lookAgain() } }
    }

    // How a frame gets to the menu bar. Were the view itself to draw it, macOS would take a fresh snapshot of the
    // whole status item (twice: light and dark) for copies of it elsewhere, every frame, and on macOS 27 that costs
    // ten times what drawing the twins does. So they're drawn onto a layer of their own, which the menu bar shows as
    // it is, and the view itself doesn't draw. Only with more than one display (when they live in the button) do the
    // other menu bars show those copies: then the view draws for them alone, a few times a second (see redraw).
    private final class Canvas: NSObject, CALayerDelegate {
        weak var twins: Twins?
        func draw(_ layer: CALayer, in ctx: CGContext) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            MainActor.assumeIsolated { twins?.render() }
            NSGraphicsContext.restoreGraphicsState()
        }
        func action(for layer: CALayer, forKey event: String) -> CAAction? { NSNull() }     // a frame simply replaces the last
    }
    private let canvas = CALayer(), painter = Canvas()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        painter.twins = self
        canvas.delegate = painter
        canvas.frame = bounds
        layer?.addSublayer(canvas)
    }
    required init?(coder: NSCoder) { nil }

    /// Shows the next frame, as soon as it can be, and (in the button, with copy) passes it on to the copies on other
    /// menu bars. Each copy costs macOS as much as a dozen frames on the canvas, so they get five frames a second
    /// at most, and only of real movement and of where it ends: the blinks and glances in between are for the main
    /// display. A frame due while a copy is resting goes once it can, so the last one always gets there.
    func redraw(copy: Bool = true) {
        canvas.setNeedsDisplay()
        guard inButton, copy else { return }
        let due = copied + 0.2
        if now >= due { copied = now; needsDisplay = true }
        else if copying == nil { copying = after(due - now) { [weak self] in guard let self else { return }; self.copying = nil; self.copied = self.now; self.needsDisplay = true } }
    }
    private var copied: CFTimeInterval = 0, copying: Timer?

    /// Out of sight (the screen locked, the displays asleep, a full-screen app over the menu bar, or the menu bar hidden
    /// away), they carry on just the same, but nothing is drawn. With more than one display, though, a copy on another
    /// menu bar may still be in sight, so they're drawn regardless.
    private var unseen = false, watching: NSObjectProtocol?
    private func lookAgain(restart: Bool = true) {
        let was = unseen
        unseen = !inButton && window.map { !$0.occlusionState.contains(.visible) } ?? false
        guard unseen != was else { return }
        log("twins: \(unseen ? "out of sight" : "in sight")")
        guard !unseen else { return }
        drawn = []                                  // back in sight: the latest frame, at once
        if restart { redraw(); frames?.invalidate(); frames = nil; run() }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // clicks belong to the status item
    // Light or dark: only the canvas is drawn again. macOS takes its copies in both, and switches the view between
    // them to do it, so asking it for another copy here would have it take one after another, forever.
    override func viewDidChangeEffectiveAppearance() { redraw(copy: false) }
    override func viewDidChangeBackingProperties() { canvas.contentsScale = window?.backingScaleFactor ?? 2; redraw(copy: false) }    // moved to a display with sharper or coarser pixels
    override func viewDidMoveToWindow() {
        canvas.contentsScale = window?.backingScaleFactor ?? 2
        if let watching { NotificationCenter.default.removeObserver(watching) }
        watching = window.map { NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: $0, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lookAgain() }
        } }
        lookAgain(); redraw()
    }
    override func setFrameSize(_ size: NSSize) {
        let changed = size != frame.size
        super.setFrameSize(size)
        if changed { canvas.frame = bounds; redraw() }
    }

    private var now: CFTimeInterval { CACurrentMediaTime() }
    private func rest(_ who: Int) -> Double { (showOff ? 3 : 30) * (who == 2 ? 1.5 : 1) }    // how long a twin keeps still after acting out its work
    private func slow(_ who: Int) -> Double { who == 2 ? Twins.heavy : 1 }
    private func long(_ seconds: Double) -> Double { showOff ? seconds / 40 : seconds }
    private func rarely(_ oneIn: Int) -> Bool { Int.random(in: 0..<(showOff ? 2 : oneIn)) == 0 }
    private var awakeOut: Int { (0..<Twins.seats).filter { here[$0] && awake[$0] }.count }
    private var crowd: Double { max(1, Double(awakeOut - 1) / 2) }      // up to three are as lively as ever; more, and each one slows down
    /// Little things a twin does now and then, and how long each takes. Only the little ones whistle, get
    /// bashful or wink, and only one with the braincell to itself, in front, can polish it, or balance it.
    private func fidgets(_ who: Int) -> [(Move, Double)] {
        var all: [(Move, Double)] = [(.hum, 3.4), (.scratch, 2.4), (.hop, 1.5), (.sneeze, 2.0), (.hiccup, 2.6), (.slowBlink, 3.0), (.peer, 3.0),
                                     (.giggle, 2.4), (.eureka, 2.6), (.sigh, 2.8)]
        if who != 2 { all += [(.whistle, 3.4), (.bashful, 3.4), (.wink, 2.0)] }
        // and the habits of its own look's, twice as likely as any of those: a devil schemes, snickers, simmers and leans on
        // its pitchfork; a cowboy nods, chuckles, chews its straw and takes forty winks; a sprout shrugs, daydreams (and
        // nods off) and basks in the sun; a unicorn prances, makes a little magic, tosses her mane and makes a wish; and a
        // grump (the big one always is) harrumphs, rolls its eyes, shakes its head and mutters
        let paws = who == 2 || !behind.contains(who)
        switch who == 2 ? .grump : looks[who] {
        case .devil: all += [(.snicker, 2.6), (.snicker, 2.6), (.simmer, 4.2), (.simmer, 4.2)] + (paws ? [(.scheme, 3.2), (.scheme, 3.2), (.loaf, 4.6), (.loaf, 4.6)] : [])
        case .cowboy: all += [(.howdy, 2.6), (.howdy, 2.6), (.chuckle, 2.2), (.chuckle, 2.2), (.chew, 3.2), (.chew, 3.2), (.siesta, 5.6), (.siesta, 5.6)]
        case .sprout: all += [(.shrug, 2.6), (.shrug, 2.6), (.daydream, 4.6), (.daydream, 4.6), (.doze, 3.2), (.bask, 4.6), (.bask, 4.6)]
        case .unicorn: all += [(.prance, 2.6), (.prance, 2.6), (.magic, 3.4), (.magic, 3.4), (.preen, 2.6), (.preen, 2.6), (.stargaze, 4.4), (.stargaze, 4.4)]
        case .grump:
            all.removeAll { [.giggle, .hum, .bashful, .whistle].contains($0.0) }       // (not one for giggling, or humming)
            all += [(.harrumph, 2.6), (.harrumph, 2.6), (.roll, 2.4), (.roll, 2.4), (.tsk, 2.8), (.tsk, 2.8), (.mutter, 3.2), (.mutter, 3.2)]
        case .plain: if paws { all += [(.bunny, 3.2), (.bunny, 3.2)] }
        }
        if who != 2, behind.contains(who) { all.removeAll { $0.0 == .scratch } }       // (a paw it can't be seen to raise)
        if who != 2, !behind.contains(who), hop == nil, pose["perch"]! == 0, cell.has(who), !playing { all += [(.polish, 3.0), (.balance, 3.4)] }
        return all
    }
    private func free(_ who: Int) -> Bool { awake[who] && gesture[who] == nil && now >= settled[who] }      // (a musing doesn't count)
    private var playing: Bool {     // something the little ones are doing with the braincell, or under it: it stays put till they're done
        !surf.isEmpty || gesture.contains { g in g.map { $0.cut == nil && [.show, .volley, .duck, .fumble, .pat, .polish, .balance, .ship, .bunny].contains($0.move) } ?? false }
    }
    private func remember() { if (0..<Twins.seats).filter({ $0 != 2 && awake[$0] }).count > 1 { lastMet = Date() } }
    private var missed: Bool { lastMet.map { Date().timeIntervalSince($0) > (showOff ? 6 : 3600) } ?? true }   // it's been a while
    private var company: Bool { (0..<Twins.seats).contains { $0 != mine && here[$0] } }
    private var soloWidth: CGFloat { mine == 2 ? Twins.bigSoloWidth : Twins.soloWidth }
    private var tricks: [(Move, Double)] {      // the big one doesn't juggle, or fuss over its braincell
        mine == 2 ? [(.seek, 3.6), (.admire, 2.8), (.header, 2.8)]
                  : [(.juggle, 3.2), (.header, 2.8), (.polish, 3.0), (.admire, 2.8), (.balance, 3.4), (.seek, 3.6)]
    }

    /// Where a twin stands, and its build: a little one's from its look, taller on tiptoe at the back, with its
    /// paws tucked in when the one beside it is close.
    private func place(_ who: Int) -> CGFloat { pose["x\(who)"]! }
    private func body(_ who: Int) -> Twin {
        if who == 2 { return Twin(x: place(2), width: 16.6, top: 15.8, eyeGap: 3.4, eyeY: 8.5, paw: 11.6, scale: 1.7) }
        let b = looks[who].build, rise = pose["rise\(who)"]!, reach = pose["reach\(who)"]!
        return Twin(x: place(who), width: b.width, top: b.top + rise, eyeGap: b.eyeGap, eyeY: b.top + rise - b.eyeDrop, paw: reach > 0 ? min(b.paw, reach) : b.paw, scale: 1)
    }
    private func back(_ who: Int) -> CGFloat { who == 2 ? 0 : min(1, pose["rise\(who)"]! / 4) }     // 1 = all the way up at the back

    /// The little one nearest it (in the same row, if it asks), and which way that is.
    private func nearest(_ who: Int, sameRow: Bool = false) -> Int? {
        (0..<Twins.seats).filter { $0 != who && $0 != 2 && here[$0] && (!sameRow || behind.contains($0) == behind.contains(who)) }
            .min { abs(place($0) - place(who)) < abs(place($1) - place(who)) }
    }
    private func facing(_ who: Int, _ other: Int? = nil) -> CGFloat {
        if let o = other ?? nearest(who), o != who, abs(place(o) - place(who)) > 0.5 { return place(o) > place(who) ? 1 : -1 }
        return who == 0 || place(who) < Twins.frame - arranged / 2 ? 1 : -1      // on its own: toward where the others come
    }
    /// Little ones side by side (next to each other in a row, or one in front with the one on tiptoe just behind it),
    /// each pair once: whether both are in front, with their paws on the ledge, decides what they can do together.
    private func neighbours(among: [Int]) -> [(a: Int, b: Int, front: Bool)] {
        var pairs: [(a: Int, b: Int, front: Bool)] = []
        for a in among where a != 2 {
            guard let b = nearest(a), among.contains(b), !pairs.contains(where: { Set([$0.a, $0.b]) == Set([a, b]) }) else { continue }
            pairs.append((a, b, !behind.contains(a) && !behind.contains(b)))
        }
        return pairs
    }

    // MARK: Coming and going

    func setCentered(_ on: Bool, animated: Bool) {
        if animated { move("center", to: on ? 1 : 0, over: 0.5) } else { pose["center"] = on ? 1 : 0; redraw() }
    }

    /// Where everyone goes: the slot's width, and each one's spot (from the left of the widest slot) and rise. Mine
    /// is in front, on the left; the big one is in the back middle, with a gap in front for its face; the rest fill
    /// the front, and then stand on tiptoe behind. Whoever's out keeps its row if it can, and nobody passes anybody.
    /// Given the room (room: the widest the menu bar allows), those on tiptoe stand clear of the heads and horns in
    /// front of them, off to the sides (not in the middle, where the braincell floats), and the big one's face is clear
    /// of them too; without it, they stand closer.
    private static func plan(little: Int, big: Bool, room: CGFloat = Twins.frame) -> (width: CGFloat, front: [CGFloat], back: [(x: CGFloat, rise: CGFloat)], big: CGFloat) {
        let rows: [(Int, Int)] = big ? [(0, 0), (1, 0), (2, 0), (2, 1), (2, 2), (3, 2)] : [(0, 0), (1, 0), (2, 0), (2, 1), (2, 2), (3, 2), (3, 3)]
        let row = rows[min(little, rows.count - 1)]
        let roomy: (width: CGFloat, front: [CGFloat], back: [(x: CGFloat, rise: CGFloat)], big: CGFloat)?
        switch (row, big) {
        case ((1, _), true): roomy = (Twins.pair, [8.95], [], 18.3)
        case ((2, 0), true): roomy = (37.5, [8.95, 28.8], [], 18.1)
        case ((2, 1), false): roomy = (40, [14.6, 31], [(5.2, 5.4)], 0)
        case ((2, 1), true): roomy = (44, [14.6, 35.2], [(5.2, 5.4)], 24.3)
        case ((2, 2), false): roomy = (46, [14.6, 31], [(5.2, 5.4), (40.4, 5.4)], 0)
        case ((2, 2), true): roomy = (48, [14.6, 33.4], [(5.2, 5.4), (42.8, 5.4)], 24)
        default: roomy = nil
        }
        if let roomy, roomy.width <= room { return roomy }
        switch (row, big) {
        case ((0, _), true): return (Twins.bigSoloWidth, [], [], 15)
        case ((1, _), false): return (Twins.soloWidth, [8.6], [], 0)
        case ((1, _), true): return (Twins.pair, [8.95], [], 17)
        case ((2, 0), _): return (Twins.pair, [8.95, 25.35], [], 17)
        case ((2, 1), false): return (Twins.pair, [8.95, 25.35], [(17, 6.1)], 0)
        case ((2, 1), true): return (38, [12.3, 28.7], [(5.5, 5.4)], 20.5)
        case ((2, _), false): return (Twins.pair, [8.95, 25.35], [(12.6, 5.7), (21.6, 5.4)], 0)
        case ((2, _), true): return (43, [13.3, 29.7], [(6.5, 5.4), (36.5, 5.4)], 21.5)
        case ((_, 2), false): return (46, [8, 23, 38], [(15.5, 5.6), (30.5, 5.4)], 0)
        case ((_, 2), true): return (48, [7, 19.8, 36.2], [(13, 5.4), (43, 5.4)], 28)
        default: return (46, [8, 23, 38], [(15.3, 5.6), (23, 7.0), (30.7, 5.4)], 0)
        }
    }
    /// How wide a slot so many little ones need, with the big one or without.
    static func width(little: Int, big: Bool, room: CGFloat = Twins.frame) -> CGFloat { plan(little: little, big: big, room: room).width }

    private func arrange() -> (width: CGFloat, spots: [Int: (x: CGFloat, rise: CGFloat)]) {
        let little = order.filter { here[$0] }, big = here[2]
        let plan = Twins.plan(little: little.count, big: big, room: room), front = plan.front.count
        let left = Twins.frame - plan.width, out = Set(order.filter { here[$0] && pose["up\($0)"]! + pose["paws\($0)"]! > 0 })
        // Who's in front: mine, then those there already, then newcomers, then any that step forward from the back.
        let others = little.filter { $0 != mine }
        let keen = (mine != 2 && here[mine] ? [mine] : []) + others.filter { out.contains($0) && !behind.contains($0) }
            + others.filter { !out.contains($0) } + others.filter { out.contains($0) && behind.contains($0) }
        var spots: [Int: (x: CGFloat, rise: CGFloat)] = [:]
        // In each row, whatever order (keeping mine on the left, and those out already in the order they stand) moves them least.
        func fill(_ group: [Int], _ marks: [(x: CGFloat, rise: CGFloat)]) {
            func orders(_ rest: [Int]) -> [[Int]] { rest.count < 2 ? [rest] : rest.indices.flatMap { i in orders(Array(rest[..<i] + rest[(i + 1)...])).map { [rest[i]] + $0 } } }
            var best = group, least = CGFloat.infinity
            for o in orders(group) {
                if group.contains(mine), o.first != mine { continue }
                let standing = o.filter { out.contains($0) }
                if standing != standing.sorted(by: { place($0) < place($1) }) { continue }
                let cost = zip(o, marks).reduce(CGFloat(0)) { sum, pair in sum + (out.contains(pair.0) ? abs(left + pair.1.x - place(pair.0)) : 0) }
                if cost < least { least = cost; best = o }
            }
            for (who, mark) in zip(best, marks) { spots[who] = (left + mark.x, mark.rise) }
        }
        fill(Array(keen.prefix(front)), plan.front.map { ($0, 0) })
        fill(Array(keen.dropFirst(front)), plan.back)
        if big { spots[2] = (left + plan.big, 0) }
        return (plan.width, spots)
    }

    /// Everyone to their spots. A newcomer is put on its spot straight away (nobody can see it yet), and the
    /// others shuffle over. The menu bar makes room first, and has it back once they've closed up.
    private func relayout(delay: Double) {
        let (width, spots) = arrange()
        var done = 0.0
        for (who, spot) in spots {
            // Paws tucked in as far as the one beside it in front makes them (it'll be there once they've all shuffled over).
            let gap = spots.filter { $0.key != who && $0.key != 2 && $0.value.rise == 0 }.map { abs($0.value.x - spot.x) }.min() ?? 99
            let reach = who == 2 ? 0 : min(looks[who].build.paw, gap / 2 - 1.0)
            let carrying = [cell.a, cell.b, hop?.from.a, hop?.from.b, hop?.to.a, hop?.to.b].contains(who) && pose["cellUp"]! > 0
            if pose["up\(who)"]! + pose["paws\(who)"]! == 0, !carrying {     // (one the braincell's over glides there, out of sight, and it with it)
                pose["x\(who)"] = spot.x; pose["rise\(who)"] = spot.rise; pose["reach\(who)"] = reach
                tweens["x\(who)"] = nil; tweens["rise\(who)"] = nil; tweens["reach\(who)"] = nil
                continue
            }
            let from = tweens["x\(who)"]?.to ?? place(who), rising = tweens["rise\(who)"]?.to ?? pose["rise\(who)"]!, reaching = tweens["reach\(who)"]?.to ?? pose["reach\(who)"]!
            guard abs(spot.x - from) > 0.01 || abs(spot.rise - rising) > 0.01 || abs(reach - reaching) > 0.01 else { continue }
            let length = (awake[who] ? 0.8 : 1.1) * (who == 2 ? 1.3 : 1) * max(1, sqrt(abs(spot.x - from) / 13))
            if abs(spot.x - from) > 0.01 { move("x\(who)", to: spot.x, over: length, delay: delay) }
            if abs(spot.rise - rising) > 0.01 { move("rise\(who)", to: spot.rise, over: length, delay: delay) }
            if abs(reach - reaching) > 0.01 { move("reach\(who)", to: reach, over: length, delay: delay) }
            done = max(done, delay + length)
        }
        for (key, t) in tweens where ["x", "rise", "reach", "up", "paws"].contains(where: { key.hasPrefix($0) }) { done = max(done, t.start + t.length - now) }
        behind = Set(spots.filter { $0.key != 2 && $0.value.rise > 0 }.map(\.key))
        arranged = width
        narrowing?.invalidate(); narrowing = nil
        if width >= slot {
            if width > slot { slot = width; onWidth?(width) }
        } else {
            narrowing = after(done + 0.05) { [weak self] in
                guard let self, self.arranged == width else { return }
                self.slot = width; self.onWidth?(width); self.placeCell()
            }
        }
        if done > 0 { after(done + 0.05) { [weak self] in self?.placeCell() } }
    }
    private var shuffling: Bool { tweens.keys.contains { $0.hasPrefix("x") || $0.hasPrefix("rise") || $0.hasPrefix("reach") } }

    /// Brings my twin out, and whichever of my friends' belong with it: want says, seat by seat, who
    /// is on the ledge. Called again whenever that changes: the others shuffle over to make room when
    /// someone joins, and close up once someone's gone.
    func show(_ want: [Bool]) {
        guard here != want, want[mine] else { return }
        remember()
        let fresh = !here[mine]
        let joins = (0..<Twins.seats).filter { want[$0] && !here[$0] && $0 != mine }
        let parts = (0..<Twins.seats).filter { !want[$0] && here[$0] }
        here = want
        order.removeAll { !want[$0] }
        if fresh {      // up from nowhere: paws, then head, then the braincell
            let center = tweens["center"]
            tweens.removeAll(); tweens["center"] = center
            hop = nil; owed = nil; wisps = []; scene = nil; surf = []
            gesture = Array(repeating: nil, count: Twins.seats); queued = Array(repeating: nil, count: Twins.seats); musing = Array(repeating: nil, count: Twins.seats)
            order = mine == 2 ? [] : [mine]; behind = []
            awake[mine] = true; woke[mine] = now; since[mine] = now; acted[mine] = 0
            slot = 0        // (so the menu bar is told how much room, straight away)
        }
        order += joins.filter { $0 != 2 && !order.contains($0) }

        // When several come at once, the little ones pop up in either order, and the big one heaves itself up last.
        let rising = (fresh ? [mine] : []) + joins
        if !fresh, !joins.isEmpty { calm(mine) }
        for who in 0..<Twins.seats where !want[who] && (pose["up\(who)"]! > 0 || pose["paws\(who)"]! > 0 || tweens["up\(who)"] != nil || tweens["paws\(who)"] != nil) {     // it ducks out (or doesn't come up after all); the others watch it go
            if parts.contains(who) {
                awake[who] = false; calm(who)
                let few = want.filter { $0 }.count < 3
                for other in 0..<Twins.seats where want[other] && awake[other] && (few || other == 2 || nearest(who) == other || rarely(2)) {
                    interrupt(other, with: .bye, for: 1.1, aim: who)
                }
            }
            lower(who, after: 0)
        }
        relayout(delay: fresh ? 0 : joins.isEmpty ? 0.9 : 0.1)
        var delay = fresh ? 0.12 : 0.6
        for who in rising.filter({ $0 != 2 }).shuffled() + rising.filter({ $0 == 2 }) {
            if who != mine { awake[who] = true; woke[who] = now; since[who] = now; acted[who] = 0 }
            rouse(who)
            raise(who, after: delay) { [weak self] in if !fresh || who == 2 { self?.welcome(who) } }
            if who != 2, looks[who] == .unicorn { shimmer(who, after: delay + 1.3) }
            if who != 2 { delay += 0.15 }
        }
        for who in 0..<Twins.seats where want[who] && !awake[who] && !parts.isEmpty { calm(who) }        // (a sleeper slumped on whoever's gone sits back up)
        if !parts.isEmpty, !company { owed = nil; trick = tricks.firstIndex { $0.0 == .seek }! }  // (on its own, the first thing it does is look for them)
        if !parts.isEmpty { placeCell(); after(0.6) { [weak self] in self?.placeCell() } }    // a braincell left over someone who's gone settles elsewhere
        let little = (0..<Twins.seats).filter { want[$0] && $0 != 2 }
        if little.count > 1 { let ready = little.map { settled[$0] }.max()!; for who in little { settled[who] = ready } }    // so they can greet each other as one
        if fresh {
            var rise = 0.82
            if pose["cellUp"]! == 0 {      // only pick a new spot for the braincell while nobody can see it
                holder = (0..<Twins.seats).filter { want[$0] }.randomElement() ?? mine
                let spot = cellSpot()
                cell = spot.at; pose["perch"] = spot.perched ? 1 : 0
                if cell.has(2) { rise = delay + 1.5 }       // it waits for the big one to be up
            }
            move("cellUp", to: 1, over: 0.4, .spring, delay: rise) { [weak self] in self?.welcome(nil) }
            nextPass = now + .random(in: 30...60); nextTrick = now + long(.random(in: 40...120)); trick = 0
        }
        scheduleLife()
    }

    /// Back to nowhere: the braincell drops away, the heads duck, and the paws let go last. Mine goes
    /// first, and the big one is slowest.
    func leave(then done: @escaping () -> Void) {
        remember()
        life?.invalidate(); life = nil; idling?.invalidate(); idling = nil; narrowing?.invalidate(); narrowing = nil; scene = nil; surf = []
        let out = (0..<Twins.seats).filter { here[$0] }.sorted { ($0 == mine ? 0 : 1, $0) < ($1 == mine ? 0 : 1, $1) }
        for who in 0..<Twins.seats { calm(who) }
        here = Array(repeating: false, count: Twins.seats); awake = here
        move("cellUp", to: 0, over: 0.35)
        let plan = out.enumerated().map { (who: $0.element, after: 0.25 + 0.12 * Double($0.offset)) }
        let last = plan.max { $0.after + lowering($0.who) < $1.after + lowering($1.who) }?.who
        for p in plan { lower(p.who, after: p.after, then: p.who == last ? done : nil) }
        if plan.isEmpty { done() }
    }

    private func lowering(_ who: Int) -> Double { who == 2 ? 1.45 : 0.4 + 0.45 * max(1, (body(who).top + 2.5) / 12) }    // how long ducking out takes

    private func raise(_ who: Int, after delay: Double, then: (() -> Void)? = nil) {
        if pose["up\(who)"]! == 0 { pose["sink\(who)"] = 0; pose["ko\(who)"] = 0; pose["lid\(who)"] = droop(who) }
        else { wakeUp(who) }   // caught on its way out
        if who == 2 {           // the big one: its paws, and then, slowly, the rest of it
            settled[who] = now + delay + 1.9
            move("paws2", to: 1, over: 0.5, .settle, delay: delay)
            move("up2", to: 1, over: 1.1, .settle, delay: delay + 0.3, then: then)
            return
        }
        let far = max(1, (body(who).top + 2.5) / 12)          // (from on tiptoe at the back, it's further up)
        settled[who] = now + delay + 0.6 + 0.45 * far
        move("paws\(who)", to: 1, over: 0.25, .spring, delay: delay)      // a beat for the menu bar to make room
        move("up\(who)", to: 1, over: 0.45 * far, .spring, delay: delay + 0.15, then: then)
    }

    private func lower(_ who: Int, after delay: Double, then done: (() -> Void)? = nil) {
        if who == 2 {
            move("up2", to: 0, over: 0.9, delay: delay)
            move("paws2", to: 0, over: 0.45, delay: delay + 1.0, then: done)
            return
        }
        let far = max(1, (body(who).top + 2.5) / 12)
        move("up\(who)", to: 0, over: 0.45 * far, .windUp, delay: delay)
        move("paws\(who)", to: 0, over: 0.25, delay: delay + 0.15 + 0.45 * far, then: done)
    }

    /// Once someone's up: the little one beside it bumps paws with it, or hugs it if it's been a while, and a
    /// sleeper just gets looked at; the rest glance over. When the big one comes up, whoever's awake looks up
    /// at it, and it nods.
    private func welcome(_ newcomer: Int?) {
        let little = (0..<Twins.seats).filter { here[$0] && $0 != 2 }
        if newcomer != 2, let a = newcomer ?? (mine != 2 ? mine : little.first), little.count > 1, let b = nearest(a) {
            if missed, (0..<Twins.seats).filter({ here[$0] && awake[$0] }).count >= 3 {      // a long while apart, and three or more of them: a huddle
                huddle()
                return
            }
            if awake[a], awake[b] {
                let hello: Move = missed ? .hug : behind.contains(a) || behind.contains(b) ? .greet : .bump
                for (who, other) in [(a, b), (b, a)] { start(hello, on: who, for: hello == .hug ? 2.4 : hello == .greet ? 1.1 : 0.6, aim: other) }
                if hello == .hug { heart(a, with: b, at: 0.4) }
                if newcomer != nil {        // the rest glance over (a feeler picks it up)
                    for who in little where who != a && who != b && awake[who] && rarely(2) { start(.glance, on: who, for: 1.1, aim: a) }
                }
            } else if let who = [a, b].first(where: { awake[$0] }), newcomer == nil || newcomer == who {
                start(.peek, on: who, for: 1.4, aim: who == a ? b : a)
            }
        }
        guard here[2] else { return }
        if newcomer == 2 {
            let up = little.filter { awake[$0] }
            for who in up { start(.lookUp, on: who, for: 1.2, aim: 2) }
            if awake[2], !up.isEmpty { start(.nod, on: 2, for: 1.3) }
        } else if awake[2], let who = newcomer, awake[who] {
            start(.nod, on: 2, for: 1.3, aim: who)
        }
    }

    func setAwake(_ who: Int, _ on: Bool) {
        guard here[who], awake[who] != on else { return }
        remember()
        awake[who] = on
        let others = (0..<Twins.seats).filter { $0 != who && here[$0] && awake[$0] }
        let beside = who == 2 ? nil : nearest(who).flatMap { others.contains($0) ? $0 : nil }
        if on {
            settled[who] = now + 0.9 * slow(who); woke[who] = now
            calm(who)                                                                                   // whatever it was doing in its sleep
            wakeUp(who); rouse(who)
            for other in others where other == 2 || other == beside || who == 2 && (others.count < 3 || rarely(2)) {     // the one beside it notices, and the big one
                interrupt(other, with: other == 2 ? .nod : who == 2 ? .lookUp : .greet, for: 1.1, aim: who)
            }
            if Date().timeIntervalSince(slept[who]) > long(120) { yawn(who) }                          // a long nap ends with a yawn
            if let beside, missed { owed = (.hug, [who, beside]) }                                     // and a long time apart, with a hug
            scheduleLife()
            placeCell()
        } else {
            let lag = gesture[who] == nil ? 0 : 0.27    // a gesture under way eases out first
            slept[who] = Date()
            calm(who)
            var wait = max(0, settled[who] - now + 0.6), toss: Double?     // what it does before dropping off, and how long that takes
            if now >= settled[who], mood[who] != .spent {
                if now - woke[who] > long(600) {                                            // a long stint ends with a stretch
                    start(.stretch, on: who, for: 1.7); wait = lag + 1.7 * slow(who)
                } else if cell.has(who), hop == nil, !others.isEmpty {                      // or it flicks the braincell over first
                    start(.toss, on: who, for: 0.55); wait = lag + 0.5 * slow(who); toss = lag + 0.2 * slow(who)
                }
            }
            dropOff(who, after: wait)
            placeCell(tossedAfter: toss)
            if let beside, mood[who] != .spent, rarely(2) {         // the one beside it, if it's up, sometimes watches it nod off, and smiles
                after(wait + 1.2) { [weak self] in if let self, !self.awake[who], self.free(beside) { self.start(.aww, on: beside, for: 3.4, aim: who) } }
            }
        }
    }

    private func wakeUp(_ who: Int) {
        let s = slow(who)
        if pose["ko\(who)"]! > 0 { move("ko\(who)", to: 0, over: 0.25 * s) }
        move("lid\(who)", to: droop(who), over: 0.25 * s)
        move("sink\(who)", to: 0, over: 0.5 * s, who == 2 ? .settle : .spring)
    }

    /// Its Claude has stopped: it nods off. Out of usage, it slumps with its eyes crossed out instead.
    private func dropOff(_ who: Int, after wait: Double) {
        let lid = "lid\(who)", sink = "sink\(who)", spent = mood[who] == .spent, s = slow(who)
        move("ko\(who)", to: spent ? 1 : 0, over: 0.3 * s, delay: wait)
        if spent || pose[sink]! > 0.6 {
            move(lid, to: 1, over: 0.3 * s, delay: wait)
            move(sink, to: spent ? 0.75 : 1, over: 0.7 * s, delay: wait) { [weak self] in self?.puff(who) }
            return
        }
        move(lid, to: 0.8, over: 0.45 * s, delay: wait)                     // nods off...
        move(sink, to: 0.5, over: 0.5 * s, delay: wait) { [weak self] in
            self?.move(lid, to: 0.35, over: 0.15 * s)                       // ...catches itself...
            self?.move(sink, to: 0.1, over: 0.25 * s, who == 2 ? .settle : .spring) { [weak self] in
                self?.move(lid, to: 1, over: 0.45 * s)                      // ...and is gone
                self?.move(sink, to: 1, over: 0.8 * s) { [weak self] in self?.puff(who) }
            }
        }
    }

    func setDoing(_ who: Int, _ what: Doing) {
        guard doing[who] != what else { return }
        doing[who] = what; since[who] = now
        holder = who
        guard awake[who] else { return }
        if looks[who] == .unicorn { run() }     // (her rainbow starts, or stops)
        relax(who)
        if what == .wait || what == .tidy { interrupt(who, with: .act(what), for: what.beat) }      // worth showing right away
        else if gesture[who] == nil, now - acted[who] > rest(who) { start(.act(what), on: who, for: what.beat) }
        placeCell()
    }

    func setMood(_ who: Int, _ feels: Mood) {
        guard mood[who] != feels else { return }
        let wasSpent = mood[who] == .spent
        mood[who] = feels
        guard here[who] else { return }
        if awake[who] { relax(who) } else if wasSpent != (feels == .spent) { dropOff(who, after: 0) }
        if feels == .fresh { holder = who; nextTwinkle = 0; placeCell(); sparkle() }    // it gets to show off the braincell
        if feels == .spent { console(who) }
    }

    /// Out of usage: once it has slumped, the little one beside it strokes its head (or the big one, right behind
    /// it, gives it a pat). There, there. It feels a little better.
    private func console(_ who: Int, tries: Int = 3) {
        after(2.6) { [weak self] in
            guard let self, who != 2, self.here[who], self.mood[who] == .spent, !self.awake[who], !self.behind.contains(who), self.gesture[who] == nil else { return }
            let big = self.here[2] && self.free(2) && abs(self.place(who) - self.place(2)) < 14, o = self.nearest(who, sameRow: true).flatMap { self.free($0) ? $0 : nil }
            if big, o == nil || self.rarely(2) {
                self.start(.pat, on: 2, for: 2.8 / Twins.heavy, aim: who)
            } else if let o {
                self.start(.stroke, on: o, for: 3.4, aim: who); self.start(.dream, on: who, for: 3.4, aim: o); self.heart(who, at: 0.55)
            } else if tries > 1 {
                self.console(who, tries: tries - 1)         // nobody has a moment: in a moment
            }
        }
    }

    /// A to-do item is done. The little one beside it, if it has a moment, sometimes cheers; or the big one,
    /// if it's right behind it, reaches over and gives it a pat on the head: well done.
    func tick(_ who: Int) {
        guard awake[who] else { return }
        let bloom = who != 2 && looks[who] == .sprout, length = bloom ? 2.4 : 1.4
        interrupt(who, with: bloom ? .bloom : .glad, for: length)
        if who != 2, here[2], free(2), !behind.contains(who), abs(place(who) - place(2)) < 14, rarely(5) {
            after(length + 0.05) { [weak self] in
                guard let self, self.free(2), self.here[who], self.awake[who], self.gesture[who] == nil else { return }
                self.start(.pat, on: 2, for: 2.8 / Twins.heavy, aim: who); self.start(.patted, on: who, for: 2.8, aim: 2)
            }
        } else if who != 2, let o = nearest(who), free(o), rarely(3) {
            after(0.3) { [weak self] in if let self, self.free(o) { self.start(.cheer, on: o, for: 2.2, aim: who) } }
        }
    }

    /// Its Claude has just pushed: it springs up with its paws in the air, and confetti flies. The little one
    /// beside it cheers, the others look over, and the big one nods.
    func ship(_ who: Int) {
        guard here[who], awake[who] else { return }
        interrupt(who, with: .ship, for: 2.6)
        for o in 0..<Twins.seats where o != who && here[o] && awake[o] && free(o) {
            if o == 2 { start(.nod, on: 2, for: 1.3, aim: who) }
            else if o == nearest(who) { after(0.4) { [weak self] in if let self, self.free(o) { self.start(.cheer, on: o, for: 2.2, aim: who) } } }
            else if rarely(2) { start(.glance, on: o, for: 1.4, aim: who) }
        }
    }
    private func confetti(_ who: Int) {
        guard let g = gesture[who] else { return }
        let t = body(who), from = g.start + 0.24 * g.length
        for n in 0..<10 {
            let angle = CGFloat.pi / 2 + .random(in: -0.8...0.8), speed = CGFloat.random(in: 14...19) * t.scale.squareRoot()
            wisps.append(Wisp(who: who, kind: .spark, x: t.x + .random(in: -1.2...1.2), y: t.top + 2.2, side: Bool.random() ? 1 : -1, size: .random(in: 0.8...1.1),
                              start: from + .random(in: 0...0.08), vx: cos(angle) * speed, vy: sin(angle) * speed, fall: 2.2, drag: 2.4, life: 2.1, lit: n % 2 == 0))
        }
    }

    // MARK: Who they are

    /// Once in a long while, something only its own look does: a devil pinches the braincell off the one beside it with
    /// a pitchfork; a cowboy slips right off the ledge; a butterfly settles on a sprout; a unicorn sends the braincell
    /// over to the one beside her by magic, loop the loop; and a grump gets a raincloud all its own.
    private func signature(_ who: Int) -> Bool {
        let o = nearest(who, sameRow: true).flatMap { free($0) && abs(place($0) - place(who)) < 12 ? $0 : nil }
        switch who == 2 ? .grump : looks[who] {
        case .devil:
            guard let o, !behind.contains(who), cell.has(o), hop == nil, scene == nil else { return false }
            pinch(who, o)
        case .cowboy:
            guard !behind.contains(who) else { return false }       // (from tiptoe at the back, it wouldn't be out of sight)
            pratfall(who)
        case .sprout: flutter(who)
        case .unicorn:
            guard let o, hop == nil, scene == nil, cellUp > 0.99, !cell.has(o) else { return false }
            start(.levitate, on: who, for: 4.2, aim: o)
        case .grump: rain(on: who)
        case .plain: return false
        }
        return true
    }
    private var cellUp: CGFloat { pose["cellUp"]! }

    /// Up comes a pitchfork, from below the ledge, and flicks the braincell off the head beside it and over onto its own,
    /// with a grin (and its horns red-hot). The other looks over, none the wiser; a grump rolls its eyes.
    private func pinch(_ who: Int, _ o: Int) {
        start(.fork, on: who, for: 3.2, aim: o)
        after(0.42 * 3.2) { [weak self] in        // the flick: off it flips
            guard let self, self.gesture[who]?.move == .fork, self.hop == nil, self.cell.has(o) else { return }
            self.hop = Hop(from: self.cell, to: Spot(who), start: self.now, length: 0.8, height: 2.6, landing: nil)
            self.holder = who; self.run()
        }
        let grump = o == 2 || looks[o] == .grump
        after(0.42 * 3.2 + 0.7) { [weak self] in if let self, self.free(o) { self.start(grump ? .roll : .glance, on: o, for: grump ? 2.4 : 1.6, aim: who) } }
    }

    /// A little raincloud over a grump, all its own. Under it, it's glum till it passes, unless a unicorn with a moment
    /// points her horn at it, and it's gone.
    private func rain(on who: Int) {
        guard here[who], awake[who] else { return }
        let length = 4.6
        wisps.append(Wisp(who: who, kind: .cloud, x: 0, y: 0, side: 1, size: who == 2 ? 1.25 : 1, start: now, life: length))
        interrupt(who, with: .cursed, for: length / slow(who), aim: -1)
        let unicorn = (0..<Twins.seats).first { $0 != who && $0 != 2 && looks[$0] == .unicorn && here[$0] && free($0) && abs(place($0) - place(who)) < 16 }
        if let unicorn {
            after(1.3) { [weak self] in
                guard let self, self.free(unicorn), self.here[who] else { return }
                self.start(.dispel, on: unicorn, for: 3.0, aim: who)
                after(0.45 * 3.0) { [weak self] in if let self, self.gesture[unicorn]?.move == .dispel { self.lift(who) } }
            }
        }
    }
    private func lift(_ who: Int) {     // the raincloud puffs up and is gone, and the one under it cheers up
        guard let n = wisps.lastIndex(where: { $0.who == who && $0.kind == .cloud && now - $0.start < $0.life }) else { return }
        wisps[n].gone = CGFloat((now - wisps[n].start) / wisps[n].life)
        if here[who], awake[who] { interrupt(who, with: .glad, for: 1.4) }
        run()
    }

    private func pratfall(_ who: Int) {
        start(.pratfall, on: who, for: 3.4)
        for o in 0..<Twins.seats where o != who && here[o] && free(o) && abs(place(o) - place(who)) < 14 {
            let grump = o == 2 || looks[o] == .grump
            if grump || o == nearest(who), rarely(2) {
                after(1.9) { [weak self] in if let self, self.free(o) { self.start(grump ? .roll : .giggle, on: o, for: 2.4, aim: who) } }
            }
        }
    }

    private func flutter(_ who: Int) {
        start(.flutter, on: who, for: 5.0)
        if let o = nearest(who), free(o), rarely(2) {
            after(1.7) { [weak self] in if let self, self.free(o) { self.start(.ooh, on: o, for: 3.0, aim: who) } }
        }
    }

    /// By a unicorn's magic, the braincell rises from wherever it is, turns a loop the loop, and floats down to the one
    /// beside her, who catches it.
    private func levitate(_ who: Int, to o: Int) {
        guard hop == nil, scene == nil, here[o], !cell.has(o), let g = gesture[who] else { return }
        if pose["perch"]! > 0 { move("perch", to: 0, over: 0.5) }
        hop = Hop(from: cell, to: Spot(o), start: g.start + 0.26 * g.length, length: 2.1, height: 3.2, path: .loop, landing: .catchIt)
        holder = o
        twinkle = g.start + 0.26 * g.length + 0.7
    }

    /// What goes with a huff (steam), a daydream (a cloud), and a fall (stars).
    private func dizzy(_ who: Int) {
        guard let g = gesture[who] else { return }
        for n in 0..<3 {
            wisps.append(Wisp(who: who, kind: .orbit, x: 0, y: 0, side: CGFloat(n) * 2 * .pi / 3, size: 0.85, start: g.start + 0.54 * g.length, life: 0.28 * g.length))
        }
    }
    private func steam(_ who: Int, at fraction: Double) {
        guard let g = gesture[who] else { return }
        let t = body(who)
        for (n, side) in [CGFloat(-1), 1, -1, 1].enumerated() {
            wisps.append(Wisp(who: who, kind: .puff, x: t.x + side * (t.width / 2 - 0.2), y: t.top - 1.4 * t.scale, side: side, size: t.scale,
                              start: g.start + fraction * g.length + (n >= 2 ? 0.18 : 0), life: 0.9))
        }
    }
    private func drift(_ who: Int) {
        guard let g = gesture[who] else { return }
        let t = body(who), way = sweep[who]
        wisps.append(Wisp(who: who, kind: .drift, x: t.x - 9 * way, y: t.top + 4.4, side: way, size: 0.7, start: g.start, vx: 18 * way / CGFloat(g.length), life: g.length))
    }

    /// Whoever's beside a twin up to its habits sometimes has something to say about it: a grump rolls its eyes at a
    /// snicker or a chuckle, or glares; anyone else might giggle along, or ooh at a unicorn's magic.
    private func react(to move: Move, by who: Int) {
        guard [.snicker, .chuckle, .magic, .prance].contains(move) else { return }
        if move != .magic, let g = (0..<Twins.seats).first(where: { $0 != who && here[$0] && free($0) && ($0 == 2 || looks[$0] == .grump) && abs(place($0) - place(who)) < 14 }), rarely(3) {
            let glare = rarely(2)
            after(0.8) { [weak self] in if let self, self.free(g) { self.start(glare ? .glare : .roll, on: g, for: glare ? 2.6 : 2.4, aim: who) } }
        } else if let o = nearest(who), free(o), looks[o] != .grump, rarely(4) {
            after(0.5) { [weak self] in if let self, self.free(o) { self.start(move == .magic ? .ooh : .giggle, on: o, for: move == .magic ? 3.0 : 2.4, aim: who) } }
        }
    }

    /// Something between two little ones side by side: a secret, a poke, copycat, a pat on the head, a staring
    /// contest, peekaboo, something drifting by overhead, patty-cake, a tickle, a jinx, the same idea at once, a
    /// song, or rock, paper, scissors. If one of them has the braincell to itself, it might show it off, or head
    /// it over for a quick volley. One of them on tiptoe at the back has no paws to speak of: only what they can do
    /// with their heads and eyes.
    private func duet(_ x: Int, _ y: Int, front: Bool) {
        let a = Bool.random() ? x : y, b = a == x ? y : x
        let held = front && hop == nil && pose["perch"]! == 0 ? [a, b].first(where: { cell.has($0) }) : nil
        let shared = cell.b != nil && Set([cell.a, cell.b!]) == Set([a, b])
        func together(_ one: Move, _ other: Move, for length: Double, by first: Int = a) {
            let second = first == a ? b : a
            start(one, on: first, for: length, aim: second); start(other, on: second, for: length, aim: first)
        }
        let pick = front ? Int.random(in: 0..<(held == nil ? 13 : 15)) : [0, 2, 4, 6, 9, 10, 11].randomElement()!
        switch pick {
        case 1: together(.poke, .poked, for: 1.9)
        case 2:
            start(.copycat, on: a, for: 2.4, aim: b)
            after(0.45) { [weak self] in if let self, self.free(b) { self.start(.copycat, on: b, for: 2.4, aim: a) } }   // a beat behind
        case 3 where hop == nil && pose["perch"]! == 0 && !shared:                                                 // (whoever has the braincell reaches over: it's in the way of the other's paw)
            together(.pat, .patted, for: 2.8, by: held ?? a)
        case 4: together(.stare, .blinks, for: 3.6)
        case 5 where hop == nil && (!shared || pose["perch"]! > 0.5):                                              // (whoever ducks leaves the braincell up)
            together(.duck, .startle, for: 3.4, by: held.map { $0 == a ? b : a } ?? a)
        case 6:
            let way: CGFloat = Bool.random() ? 1 : -1; sweep[a] = way; sweep[b] = way
            start(.watch, on: a, for: 3.8, aim: b)
            after(0.35) { [weak self] in if let self, self.free(b) { self.start(.watch, on: b, for: 3.8, aim: a) } }    // the other notices it a moment later
        case 7 where pose["perch"]! == 0: together(.clap, .clap, for: 2.8)                                     // (not with the braincell resting on their paws)
        case 8 where pose["perch"]! == 0: together(.tickle, .squirm, for: 3.4)
        case 9: together(.jinx, .jinx, for: 2.6)
        case 10: together(.brainwave, .brainwave, for: 3.4)
        case 11: together(.sing, .join, for: 4.4); tune(a); tune(b)
        case 12 where pose["perch"]! == 0: together(.paper, .rock, for: 3.6)                                   // (a wins)
        case 13: together(.show, .ooh, for: 3.0, by: held!); twinkle = now + 0.9
        case 14: together(.volley, .returnIt, for: 2.8, by: held!)
        default: together(.whisper, .hear, for: 2.6)
        }
    }

    // MARK: All together

    /// Everyone out and awake, left to right.
    private var everyone: [Int] { (0..<Twins.seats).filter { here[$0] && awake[$0] }.sorted { place($0) < place($1) } }

    /// The wave: one after another along the ledge, each bobs up, paws and all, with a smile (the big one too,
    /// in its own slow way). Anyone busy just misses its turn.
    @discardableResult private func wave() -> Bool {
        let all = everyone
        guard all.count >= 3 else { return false }
        for (n, who) in (Bool.random() ? all : all.reversed()).enumerated() {
            after(0.16 * Double(n)) { [weak self] in if let self, self.free(who) { self.start(.bob, on: who, for: 1.0) } }
        }
        return true
    }

    /// The braincell goes crowd-surfing: from whoever has it, over every head to the far end of the ledge, each
    /// one bumping it on its way (the big one nods it along); the last one catches it, and keeps it a while.
    @discardableResult private func crowdSurf() -> Bool {
        let all = everyone
        guard hop == nil, cell.b == nil, pose["perch"]! == 0, all.count >= 3, let at = all.firstIndex(of: cell.a) else { return false }
        let leftward = Array(all[..<at].reversed()), rightward = Array(all[(at + 1)...]), path = rightward.count >= leftward.count ? rightward : leftward
        guard path.count >= 2, ([cell.a] + path).allSatisfy({ free($0) }) else { return false }
        surf = path
        surfOn()
        return true
    }
    private func surfOn() {
        while let next = surf.first, !here[next] { surf.removeFirst() }       // (one that's gone is skipped)
        guard let next = surf.first else { return }
        surf.removeFirst()
        let from = cell.a, high = from == 2 || next == 2 || behind.contains(from) || behind.contains(next)
        start(from == 2 ? .nod : .nudge, on: from, for: from == 2 ? 0.6 : 0.8, aim: next)
        hop = Hop(from: cell, to: Spot(next), start: now + 0.3, length: high ? 0.75 : 0.6, height: high ? 2.4 : 1.7, landing: surf.isEmpty ? .catchIt : nil)
        if surf.isEmpty { holder = next }
        run()
    }

    /// The telephone game: a whisper goes along the ledge, ear to ear, little one to little one; the last to hear it giggles.
    @discardableResult private func telephone() -> Bool {
        let all = everyone.filter { $0 != 2 }, line = Bool.random() ? all : all.reversed()
        guard line.count >= 3, line.allSatisfy({ free($0) }) else { return false }
        for (n, (a, b)) in zip(line, line.dropFirst()).enumerated() {
            after(2.6 * Double(n)) { [weak self] in
                guard let self, self.here[a], self.here[b], self.awake[b] else { return }
                self.start(.whisper, on: a, for: 2.6, aim: b); self.start(.hear, on: b, for: 2.6, aim: a)     // (each whispers on once it's heard)
            }
        }
        let last = line.last!
        after(2.6 * Double(line.count - 1) + 0.3) { [weak self] in if let self, self.here[last], self.awake[last] { self.start(.giggle, on: last, for: 2.4) } }
        return true
    }

    /// A group together again after a long while: everyone leans in toward the middle for a moment's huddle, and a heart floats up.
    private func huddle() {
        let all = everyone
        guard let first = all.first, let last = all.last else { return }
        middle = (place(first) + place(last)) / 2
        for who in all { start(.huddle, on: who, for: 2.6 / slow(who)) }       // (all together, the big one too)
        guard let center = all.min(by: { abs(place($0) - middle) < abs(place($1) - middle) }), let g = gesture[center] else { return }
        wisps.append(Wisp(who: center, kind: .heart, x: middle, y: all.map { body($0).top }.max()! + 0.4, side: 0, size: 1, start: g.start + 0.4 * g.length, drift: 1))
    }

    /// The whole group out together, the first time today: once they all have a moment, they squeeze in and smile
    /// out at you, and there's a flash.
    func photo() { owed = (.cheese, []); settleUp() }
    private func snap() {
        let all = everyone
        guard all.count >= 3, let first = all.first, let last = all.last else { return }
        middle = (place(first) + place(last)) / 2
        for who in all { start(.cheese, on: who, for: 3.4 / slow(who)) }
        guard let g = gesture[first] else { return }
        wisps.append(Wisp(who: first, kind: .flash, x: middle, y: all.map { body($0).top }.max()! + 3.4, side: 0, size: 1, start: g.start + 0.56 * g.length, life: 0.55))
    }

    /// The big one sneezes: the little ones in front of it are blown back a step.
    private func blowOver() {
        guard let g = gesture[2], g.move == .sneeze else { return }
        let snap = g.start + 0.68 * g.length - now
        for o in 0..<Twins.seats where o != 2 && here[o] && awake[o] && !behind.contains(o) && abs(place(o) - place(2)) < 16 {
            after(max(0, snap - 0.12)) { [weak self] in if let self, self.free(o) { self.start(.blown, on: o, for: 2.0, aim: 2) } }
        }
    }

    /// The big one, sound asleep, snores: a big z, and the little ones in front of it cover their ears.
    private func rumble() {
        start(.snore, on: 2, for: 3.8)
        guard let g = gesture[2] else { return }
        let size: CGFloat = 2, from = zFrom(2, 1, size: size)
        wisps.append(Wisp(who: 2, kind: .z, x: from.x, y: from.y, side: 1, size: size, start: g.start + 0.46 * g.length))
        for o in 0..<Twins.seats where o != 2 && here[o] && !behind.contains(o) && abs(place(o) - place(2)) < 16 {
            after(max(0, g.start + 0.46 * g.length - 1.75 - now)) { [weak self] in
                if let self, self.free(o), self.gesture[2]?.move == .snore { self.start(.ears, on: o, for: 3.8, aim: 2) }
            }
        }
    }

    /// Midnight on New Year's Day: fireworks over the ledge, and everyone who's up watches them, wide-eyed.
    private func fireworks() {
        let left = Twins.frame - arranged, held = cell.b.map { (place(cell.a) + place($0)) / 2 } ?? place(cell.a)
        for n in 0..<4 {
            var x = left + arranged * [0.3, 0.72, 0.46, 0.6][n]
            if abs(x - held) < 5 { x += x < held ? -5 : 5 }      // (not right by the braincell: it isn't the one going off)
            let at = now + 0.3 + 0.85 * Double(n), y: CGFloat = [19.5, 21, 18.5, 20.5][n]
            for k in 0..<10 {
                let angle = 2 * .pi * CGFloat(k) / 10 + .random(in: -0.15...0.15), speed = CGFloat.random(in: 3.4...4.4)
                wisps.append(Wisp(who: mine, kind: .spark, x: x, y: y, side: 0, size: 0.75, start: at, vx: cos(angle) * speed, vy: sin(angle) * speed, fall: 3, life: 1.3, lit: true))
            }
        }
        for who in 0..<Twins.seats where here[who] && awake[who] { interrupt(who, with: .marvel, for: 4.6 / slow(who)) }
        run()
    }

    /// On Christmas Eve and Christmas Day, now and then, a snowflake drifts down past them.
    private func snowflake() {
        let left = Twins.frame - arranged
        wisps.append(Wisp(who: mine, kind: .snow, x: left + .random(in: 0...arranged), y: 22, side: .random(in: 0...6.3), size: .random(in: 0.75...1.0),
                          start: now + .random(in: 0...5), vy: -3.2, life: 7))
        run()
    }

    /// A yawn. The little one beside it, if it's up, sometimes catches it, and now and then passes it on, along the ledge.
    private func yawn(_ who: Int) {
        start(.yawn, on: who, for: 1.9)
        catchYawn(from: who, way: 0)
    }
    private func catchYawn(from who: Int, way: CGFloat) {
        guard who != 2, let o = (0..<Twins.seats).filter({ $0 != 2 && $0 != who && here[$0] && awake[$0] && (way == 0 || (place($0) - place(who)) * way > 0) })
                .min(by: { abs(place($0) - place(who)) < abs(place($1) - place(who)) }), way == 0 || free(o), rarely(2) else { return }
        start(.glance, on: o, for: 1.1, aim: who); start(.yawn, on: o, for: 1.9)     // (the yawn waits for the glance)
        let along: CGFloat = place(o) > place(who) ? 1 : -1
        after(2.0) { [weak self] in self?.catchYawn(from: o, way: along) }
    }

    /// The little one beside this one in the front row, if it's fast asleep (not out of usage) and keeping still.
    private func sleeper(beside who: Int) -> Int? {
        guard who != 2, !behind.contains(who), let o = nearest(who, sameRow: true), here[o], !awake[o] else { return nil }
        guard mood[o] != .spent, gesture[o] == nil, pose["sink\(o)"]! > 0.9, tweens["sink\(o)"] == nil, Date().timeIntervalSince(slept[o]) > long(20) else { return nil }
        return o
    }

    /// Something for the little one asleep beside it: a soft stroke of its head (it smiles in its
    /// sleep), a prod in the side (it sleeps on), or one of its z's, caught.
    private func tend(_ who: Int, _ o: Int) {
        switch Int.random(in: 0..<3) {
        case 0: start(.stroke, on: who, for: 3.4, aim: o); start(.dream, on: o, for: 3.4, aim: who); heart(o, at: 0.5)
        case 1:
            start(.prod, on: who, for: 3.4, aim: o); start(.jostled, on: o, for: 3.4, aim: who)
            if let g = gesture[o] {     // a z, as if to say no
                let side = -facing(o, who), from = zFrom(o, side)
                wisps.append(Wisp(who: o, kind: .z, x: from.x, y: from.y, side: side, size: 1, start: g.start + 0.55 * g.length))
            }
        default:
            start(.catchZ, on: who, for: 3.6, aim: o)
            guard let g = gesture[who], g.move == .catchZ else { return }
            let way = facing(o, who), from = zFrom(o, way)       // this z drifts its way
            wisps.append(Wisp(who: o, kind: .z, x: from.x, y: from.y, side: way, size: 1, start: g.start, drift: 4, gone: Twins.caught, by: who))
        }
    }

    /// In its sleep, now and then, a little one smiles at a dream, snores, or slumps over onto the one
    /// beside it. That one, if it's up and has a moment, smiles too, covers its ears, or holds it up.
    private func stir(_ who: Int) {
        let o = behind.contains(who) ? nil : nearest(who, sameRow: true), up = o.map { here[$0] && free($0) } ?? false
        switch Int.random(in: 0..<(up ? 3 : 2)) {
        case 0:
            start(.dream, on: who, for: 3.4, aim: o ?? -1)
            if up, let o { start(.aww, on: o, for: 3.4, aim: who) }
        case 1:
            start(.snore, on: who, for: 3.8, aim: o ?? -1)
            if let g = gesture[who] {
                let side = -facing(who, o), from = zFrom(who, side, size: 1.8)
                wisps.append(Wisp(who: who, kind: .z, x: from.x, y: from.y, side: side, size: 1.8, start: g.start + 0.46 * g.length))
            }
            if up, let o { start(.ears, on: o, for: 3.8, aim: who) }
        default:
            guard let o else { return }
            start(.slump, on: who, for: 7, aim: o); start(.prop, on: o, for: 7, aim: who); heart(o, with: who, at: 0.42)
        }
    }

    /// Where a z leaves a sleeper's head, on the side it drifts off to.
    private func zFrom(_ who: Int, _ side: CGFloat, size: CGFloat = 1) -> NSPoint {
        let t = body(who)
        return NSPoint(x: who == 2 ? t.x + t.width * 0.4 : t.x + side * (2.6 + 1.6 * size), y: t.top - Twins.doze * dozing(who) + 1.8)
    }

    /// Where a z drifting over from the sleeper beside it meets its inner paw: how far from where that paw rests.
    private func zCatch(_ who: Int, from o: Int) -> (x: CGFloat, y: CGFloat) {
        let way = facing(o, who), from = zFrom(o, way), u = Twins.caught
        let x = from.x + way * 4 * u + sin(u * 2 * .pi) * 0.4, y = from.y + 5 * u     // (as the z goes: see paint)
        return (x - (place(who) - way * body(who).paw), y - 0.7)
    }

    /// A little heart floats up, partway through what a twin is doing: from beside it, or from between it and
    /// another, over where their heads meet.
    private func heart(_ who: Int, with other: Int? = nil, at fraction: Double) {
        guard let g = gesture[who] else { return }
        let t = body(who), side = -facing(who)
        var x = t.x + side * (t.width / 2 + 0.6), y = t.top - Twins.doze * pose["sink\(who)"]! - 0.6
        if let other { let o = body(other); x = (t.x + o.x) / 2; y = max(t.top, o.top) + 0.4 }
        wisps.append(Wisp(who: who, kind: .heart, x: x, y: y, side: other == nil ? side : 0, size: 1, start: g.start + fraction * g.length, drift: 1))
    }

    /// A whistled tune, or a song: two notes float up and away (the one joining in a song sends its own a beat later).
    private func tune(_ who: Int) {
        guard let g = gesture[who] else { return }
        let notes = g.move == .whistle ? [0.15, 0.6] : g.move == .sing ? [0.2, 0.56] : g.move == .join ? [0.38, 0.72] : []
        let side = -facing(who, g.aim >= 0 ? g.aim : nil), t = body(who)
        for (n, at) in notes.enumerated() {
            wisps.append(Wisp(who: who, kind: .note, x: t.x + side * (t.width / 2 + 0.4), y: t.top - 1.4, side: side,
                              size: 0.9 + 0.1 * CGFloat(n), start: g.start + at * g.length, drift: 2.2))
        }
    }

    /// Another hour of working together.
    func highFive() {
        if company { owed = (.five, []); settleUp() }
    }

    /// What they do together waits until each of them has a moment. The little ones in front pair off with the
    /// one beside them (a hug is for whoever it's owed between); one left over smiles, or looks up at the big
    /// one, instead; one at the back smiles. The big one nods along.
    private func settleUp() {
        guard let owing = owed else { return }
        let move = owing.move, owedPair = owing.pair
        let up = (0..<Twins.seats).filter { here[$0] && awake[$0] }
        guard up.count > 1, up.allSatisfy({ free($0) }) else { return }
        owed = nil
        if move == .five, up.count >= 4 { wave(); return }      // a crowd's hour together: the wave
        if move == .cheese { snap(); return }
        var pairs: [(Int, Int)] = []
        if move == .hug {
            if owedPair.count == 2, owedPair.allSatisfy({ up.contains($0) }) { pairs = [(owedPair[0], owedPair[1])] }
        } else {
            var front = up.filter { $0 != 2 && !behind.contains($0) }.sorted { place($0) < place($1) }
            while front.count > 1 { pairs.append((front[0], front[1])); front.removeFirst(2) }
        }
        for (a, b) in pairs {
            for (who, other) in [(a, b), (b, a)] { start(move, on: who, for: move == .hug ? 2.4 : 1.3, aim: other) }
            if move == .hug { heart(a, with: b, at: 0.4) }
        }
        if pairs.isEmpty, let who = up.first(where: { $0 != 2 }) {                     // one on its own with the big one
            start(move == .five || !here[2] ? .glad : .lookUp, on: who, for: 1.4, aim: move == .five || !here[2] ? -1 : 2)
        } else if move == .five {
            for who in up where who != 2 && !pairs.contains(where: { $0.0 == who || $0.1 == who }) { start(.glad, on: who, for: 1.4) }
        }
        if up.contains(2) { start(.nod, on: 2, for: 1.3) }
    }

    // MARK: A little life

    private func scheduleLife() {
        life?.invalidate()
        let deep = !awake.contains(true) && Date().timeIntervalSince(slept.max()!) > 120    // everyone out here is sound asleep
        life = after(showOff ? .random(in: 2.5...4.5) : deep ? .random(in: 60...150) : .random(in: 6...10)) { [weak self] in self?.liveALittle() }
        if idling == nil { scheduleIdle() }
    }

    /// The blinks and musings run on a clock of their own, which stops while nobody's awake.
    private func scheduleIdle() {
        idling?.invalidate(); idling = nil
        let up = (0..<Twins.seats).filter { here[$0] && awake[$0] }
        guard let next = up.map({ min(nextBlink[$0], nextMuse[$0]) }).min() else { return }
        idling = after(max(0.2, next - now)) { [weak self] in self?.idle() }
    }

    /// A twin that's just come out, or woken, starts blinking soon, and musing a little after.
    private func rouse(_ who: Int) {
        nextBlink[who] = now + .random(in: 1.5...4); nextMuse[who] = now + .random(in: 5...10) * slow(who) * crowd
        scheduleIdle()
    }

    private func idle() {
        idling = nil
        for who in 0..<Twins.seats where here[who] && awake[who] {
            let quiet = scene == nil && gesture[who] == nil && musing[who] == nil && hop == nil && now >= settled[who]
                && tweens["up\(who)"] == nil && tweens["x\(who)"] == nil
            if now >= nextBlink[who] {      // every few seconds, now and then twice
                if scene == nil, gesture[who] == nil, tweens["lid\(who)"] == nil {
                    blink(who)
                    if Int.random(in: 0..<5) == 0 { after(0.3 * slow(who)) { [weak self] in if let self, self.awake[who], self.gesture[who] == nil, self.tweens["lid\(who)"] == nil { self.blink(who) } } }
                }
                nextBlink[who] = now + .random(in: 3...7.5) * slow(who) * crowd.squareRoot()
            }
            if now >= nextMuse[who] {       // not straight after a gesture: it gets a moment's stillness first
                if quiet, now - finished[who] > 2.5 { muse(who) } else { nextMuse[who] = now + .random(in: 1.5...3) }
            }
        }
        scheduleIdle()
    }

    /// Something small for a twin with nothing else going on, in keeping with what its Claude is doing:
    /// thinking, it ponders; reading, it looks down at the page; writing, it drums a paw; waiting, it looks
    /// out at you. Now and then, a look over at the little one beside it is met, and they share a smile.
    private func muse(_ who: Int) {
        let side: CGFloat = Bool.random() ? 1 : -1, o = who == 2 ? nil : nearest(who), toward = facing(who, o)
        func begin(_ who: Int, _ muse: Muse, after delay: Double = 0) {
            var length: Double
            switch muse {
            case .look: length = .random(in: 1.6...2.6)
            case .meet: length = 2.6
            case .tilt, .smile: length = 2.2
            case .nod: length = 1.3
            case .hmm: length = 2.6
            case .shift: length = 1.9
            case .tap: length = 1.5
            case .shimmer: length = 2.6
            }
            length *= slow(who) * (mood[who] == .weary ? 1.3 : 1)
            musing[who] = Musing(muse: muse, start: now + delay, length: length, cut: nil)
            nextMuse[who] = max(nextMuse[who], now + delay + length + .random(in: 7...15) * slow(who) * crowd)     // and then a while before the next
            run()
        }
        if let o, free(o), musing[o] == nil, Int.random(in: 0..<6) == 0 {
            begin(who, .meet(toward)); begin(o, .meet(-toward), after: 0.45)
            return
        }
        var some: [Muse]
        if who == 2 {       // the big one only looks about, ponders, nods, or shifts its weight
            some = [.look(0, -0.25), .look(0.35 * side, -0.7), .look(0.45 * side, 0.4), .hmm(side), .nod, .shift(side)]
            some += (0..<Twins.seats).filter { $0 != 2 && here[$0] }.prefix(2).map { .look(place($0) < place(2) ? -0.65 : 0.65, -0.35) }
        } else {
            let tiptoe = behind.contains(who)
            some = [.look(-0.8 * toward, 0.15), .look(0, -0.25), .shift(side)]                     // off to the side, out at you, a shift
            if o != nil { some.append(.look(0.85 * toward, toward > 0 ? 0.1 : -0.15)) }               // over at the other
            if cell.has(who) { some.append(.look(0.1 * side, 0.75)) }                                // up at its braincell
            let tap: [Muse] = tiptoe ? [.nod] : [.tap(-toward)]                                       // (on tiptoe, its paws are out of sight)
            switch doing[who] {
            case .think: some += [.look(0.55 * side, 0.55), .look(-0.55 * side, 0.5), .hmm(side), .hmm(-side), .tilt(side), .nod, .smile]
            case .read: some += [.look(0.3 * side, -0.7), .look(-0.3 * side, -0.65), .nod, .nod, .tilt(side), .hmm(side)]
            case .write: some += tap + tap + tap + [.nod, .nod, .look(0.2 * side, -0.7), .smile]
            case .run: some += [.look(0.25 * side, -0.75), .look(-0.25 * side, -0.7)] + tap + tap + [.hmm(side)]
            case .web: some += [.look(0.7 * side, 0.35), .look(-0.7 * side, -0.4), .look(0.4 * side, 0.6), .look(-0.85 * side, 0), .tilt(side)]
            case .plan: some += [.tilt(side), .tilt(-side), .hmm(side), .look(0.5 * side, 0.55), .nod]
            case .team: some += [.look(0.8 * side, 0.25), .look(-0.8 * side, 0.2), .nod, .nod, .smile]
            case .wait: some += [.look(0, -0.25), .look(0, -0.25)] + tap + tap + [.shift(side), .shift(-side)]
            case .tidy: some += [.shift(side), .smile, .nod]
            }
            if looks[who] == .unicorn { some += [.shimmer, .shimmer] }      // her rainbow, flowing up her horn
        }
        begin(who, some.randomElement()!)
    }

    /// A unicorn's rainbow flows up her horn as she comes up, so everyone sees she's here (and now and then after, see muse).
    private func shimmer(_ who: Int, after delay: Double) {
        guard who != 2, looks[who] == .unicorn, awake[who], musing[who] == nil else { return }
        musing[who] = Musing(muse: .shimmer, start: now + delay, length: 2.6 * slow(who), cut: nil)
        nextMuse[who] = max(nextMuse[who], now + delay + 2.6 + .random(in: 7...15) * slow(who) * crowd)
        run()
    }

    private func liveALittle() {
        defer { scheduleLife() }
        guard scene == nil else { return }
        let date = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: Date())
        season = date.month == 10 && date.day == 31 ? .pumpkin : date.month == 12 && [24, 25].contains(date.day) ? .snow : .none
        if date.month == 1, date.day == 1, date.hour == 0, (date.minute ?? 60) < 10, cheered != date.year { cheered = date.year ?? 0; fireworks() }
        if season == .snow, (0..<Twins.seats).contains(where: { here[$0] }) { for _ in 0..<Int.random(in: 0...2) { snowflake() } }
        let up = (0..<Twins.seats).filter { awake[$0] }
        let rested = up.filter { free($0) && now - acted[$0] > rest($0) }
        let pairs = neighbours(among: rested)
        let out = (0..<Twins.seats).filter { here[$0] }.count
        if owed != nil, up.count > 1, up.allSatisfy({ free($0) }) {
            settleUp()
        } else if !showOff, out > 1, rarely(squabbleOdds * out / 2), squabble() {
            onSquabble?()                                       // every few months, two of them fall out (each Mac that would see it rolls)
            return
        } else if let pair = pairs.filter({ doing[$0.a] == doing[$0.b] && doing[$0.a] != .think }).randomElement(), rarely(3) {
            for (who, other) in [(pair.a, pair.b), (pair.b, pair.a)] { start(.act(doing[who]), on: who, for: doing[who].beat, aim: other) }     // same work: side by side, they move as one
        } else if rested.count >= 3, rarely(60), [crowdSurf, telephone, wave].shuffled().contains(where: { $0() }) {
            // once in a long while, with three or more of them at a loose end, something they all do together
        } else if let who = rested.randomElement(), rarely(1500), signature(who) {
            // and now and then (a couple of times a day), something only its look does
        } else if let pair = pairs.filter({ doing[$0.a] == .think || doing[$0.b] == .think }).randomElement(), rarely(24) {
            let first = doing[pair.a] == .think ? pair.a : pair.b, other = first == pair.a ? pair.b : pair.a     // thinking it over, it says something
            start(.chat, on: first, for: 3.8, aim: other); start(.reply, on: other, for: 3.8, aim: first)
        } else if rested.contains(2), doing[2] == .think, let o = rested.filter({ $0 != 2 && abs(place($0) - place(2)) < 14 }).randomElement(), rarely(24) {
            start(.chat, on: 2, for: 3.8 / Twins.heavy, aim: o); start(.reply, on: o, for: 3.8, aim: 2)
        } else if let pair = pairs.randomElement(), rarely(12) {
            duet(pair.a, pair.b, front: pair.front)                                         // now and then, something between two side by side
        } else if !company, rested == [mine], now > nextTrick, cell.has(mine), hop == nil, doing[mine] != .wait {
            let (next, length) = tricks[trick % tricks.count]                               // on its own, it plays with the braincell
            start(next, on: mine, for: length)
            if next == .admire { twinkle = max(now, settled[mine]) + 1.1 * slow(mine) }
            nextTrick = now + long(.random(in: 100...260)); trick += 1
        } else if let who = rested.randomElement(), Double.random(in: 0..<1) < 1 / Double(max(2, up.count)) {    // a crowd is no busier than two
            let sleepy = mood[who] == .weary ? rarely(3) : Calendar.current.component(.hour, from: Date()) < 5 && rarely(6)
            if sleepy { if rarely(3) { start(.doze, on: who, for: 3.2) } else { yawn(who) } }
            else if doing[who] != .wait, let o = sleeper(beside: who), rarely(4) { tend(who, o) }                // something for the one asleep beside it
            else if doing[who] != .wait, rarely(4), let (fidget, length) = fidgets(who).randomElement() {     // now and then, a fidget (not while it's asking)
                start(fidget, on: who, for: length)
                tune(who); react(to: fidget, by: who)
            }
            else { start(.act(doing[who]), on: who, for: doing[who].beat) }
        }
        for who in up { relax(who) }
        for who in 0..<Twins.seats where here[who] && !awake[who] && tweens["sink\(who)"] == nil && now > nextWisp[who] { puff(who) }
        sparkle()
        if up.count > 1, now > nextPass {
            holder = up.first(where: { $0 > holder }) ?? up[0]         // the braincell takes turns
            nextPass = now + .random(in: 40...90)
        }
        placeCell()
    }

    /// On a Claude model it hasn't used before, a twin's braincell sparkles when it comes to rest, and now and then after.
    private func sparkle() {
        guard hop == nil, scene == nil, now > nextTwinkle,
              let who = (0..<Twins.seats).first(where: { awake[$0] && mood[$0] == .fresh && cell.has($0) }) else { return }
        twinkle = now; nextTwinkle = now + long(.random(in: 60...120))
        if free(who) { start(.glad, on: who, for: 1.4) }
        run()
    }

    /// How far shut a twin's eyes rest: tired after a long day, or bored of waiting.
    private func droop(_ who: Int) -> CGFloat {
        if mood[who] == .weary { return 0.4 }
        if doing[who] == .wait && now - since[who] > long(60) { return 0.45 }
        return 0
    }

    private func relax(_ who: Int) {
        let lid = "lid\(who)"
        if awake[who], tweens[lid] == nil, pose[lid]! != droop(who) { move(lid, to: droop(who), over: 0.6 * slow(who)) }
    }

    /// A z drifts up from a sleeper (a big one after a long day, and bigger again from the big one), or
    /// now and then a little one in front, sound asleep, stirs. A twin that's out of usage sweats instead.
    private func puff(_ who: Int) {
        guard here[who] else { return }
        if mood[who] == .spent {
            sweat(who)
        } else if who != 2, gesture[who] == nil, Date().timeIntervalSince(slept[who]) > long(120), rarely(3) {
            stir(who)
        } else if who == 2, gesture[2] == nil, Date().timeIntervalSince(slept[2]) > long(120), rarely(4) {
            rumble()
        } else {
            let side = -facing(who), size: CGFloat = (mood[who] == .weary ? 1.5 : 1) * (who == 2 ? 1.35 : 1), from = zFrom(who, side, size: size)
            wisps.append(Wisp(who: who, kind: .z, x: from.x, y: from.y, side: who == 2 ? 1 : side, size: size, start: now))
        }
        let sound = !showOff && Date().timeIntervalSince(slept[who]) > 120       // sound asleep, it barely stirs
        nextWisp[who] = now + (sound ? .random(in: 60...150) : .random(in: 5...9)) * slow(who) * crowd.squareRoot()
        run()
    }

    private func dozing(_ who: Int) -> CGFloat { who == 2 ? 1.3 : 1 }      // how far, relative to the little ones, a sleeper sinks

    private func sweat(_ who: Int) {
        let side = -facing(who), t = body(who)
        wisps.append(Wisp(who: who, kind: .sweat, x: t.x + side * (t.width / 2 + 1.5), y: t.top - pose["sink\(who)"]! * Twins.doze * dozing(who) - 0.3, side: side, size: t.scale, start: now))
        run()
    }

    private func blink(_ who: Int) {
        let s = slow(who)
        move("lid\(who)", to: 1, over: 0.07 * s) { [weak self] in
            guard let self, self.awake[who] else { return }
            self.move("lid\(who)", to: self.droop(who), over: 0.11 * s)
        }
    }

    private func start(_ move: Move, on who: Int, for length: Double, aim: Int = -1) {
        if gesture[who] != nil { queued[who] = (move, length, aim); return }    // never cut a movement short: it waits its turn
        gesture[who] = Gesture(move: move, start: max(now, settled[who]), length: length * slow(who), cut: nil, aim: aim)
        switch move {                                       // (what goes with it goes when it does)
        case .ship: confetti(who)
        case .sneeze where who == 2: blowOver()
        case .magic: twinkle = gesture[who]!.start + 0.45 * gesture[who]!.length         // the braincell glints, under her spell
        case .harrumph: steam(who, at: 0.28)
        case .temper: steam(who, at: 0.56)
        case .daydream: sweep[who] = Bool.random() ? 1 : -1; drift(who)
        case .pratfall: dizzy(who)
        case .flutter: sweep[who] = Bool.random() ? 1 : -1; wisps.append(Wisp(who: who, kind: .butterfly, x: 0, y: 0, side: sweep[who], size: 1, start: gesture[who]!.start, life: gesture[who]!.length))
        case .levitate where aim >= 0: levitate(who, to: aim)
        default: break
        }
        run()
    }

    /// Eases a twin out of whatever it's doing, rather than snapping it back to rest.
    private func calm(_ who: Int) {
        queued[who] = nil
        if musing[who] != nil, musing[who]!.cut == nil { musing[who]!.cut = now }
        guard let g = gesture[who], g.cut == nil else { return }
        gesture[who]!.cut = now
        wisps.removeAll { $0.who == who && ($0.start > now || [.butterfly, .drift].contains($0.kind)) }    // a note, or a snore, still to come; a butterfly, or a daydream
        for n in wisps.indices where wisps[n].by == who { wisps[n].gone = 1 }       // a z it was after gets away
        let pairs: [[Move]] = [[.slump, .prop], [.prod, .jostled], [.tickle, .squirm], [.paper, .rock]]     // one can't lean on the other alone, or flinch at nothing
        if g.aim >= 0, g.aim != who, let other = gesture[g.aim], other.aim == who, pairs.contains(where: { $0.contains(g.move) && $0.contains(other.move) }) { calm(g.aim) }
    }

    private func easing(_ who: Int) -> Double { 0.25 * (who == 2 ? 1.6 : 1) }     // how long that takes

    private func interrupt(_ who: Int, with move: Move, for length: Double, aim: Int = -1) {
        calm(who)
        start(move, on: who, for: length, aim: aim)
    }

    // MARK: The braincell

    /// Where it belongs. On its own, a twin keeps it; asleep, they leave it be; one still thinking keeps it; nobody
    /// using it, it's set down on the paws of two little ones side by side in front; the one who isn't stuck gets
    /// it; two side by side in front doing the same work share it; otherwise it takes turns.
    private func cellSpot() -> (at: Spot, perched: Bool, urgent: Bool) {
        let out = (0..<Twins.seats).filter { here[$0] }, up = out.filter { awake[$0] }, keen = up.filter { doing[$0] != .wait }
        func pairUp(_ among: [Int], same: Bool) -> Spot? {     // two side by side in front, starting with whoever has it now
            let first = [cell.a] + (cell.b.map { [$0] } ?? []) + [holder, mine]
            for a in first + among where among.contains(a) && a != 2 && !behind.contains(a) {
                if let b = nearest(a, sameRow: true), among.contains(b), !same || (doing[a] == doing[b] && doing[a] != .think) {
                    return Spot(min(a, b), max(a, b))
                }
            }
            return nil
        }
        if out.isEmpty { return (cell, false, false) }                                  // (all gone)
        if out.count == 1 { return (Spot(out[0]), false, true) }                        // on its own, a twin keeps it
        if up.isEmpty {                                                                 // all dozing: leave it be (unless whoever had it has gone)
            return here[cell.a] && cell.b.map { here[$0] } ?? true ? (cell, false, false) : (Spot(out[0]), false, true)
        }
        if up.count == 1 { return (Spot(up[0]), false, true) }                          // whoever is still thinking keeps it
        if keen.isEmpty {                                                               // nobody's using it:
            if let pair = pairUp(up, same: false) { return (pair, true, true) }         // it's set down on two little ones' paws
            return (cell.b == nil && up.contains(cell.a) ? cell : Spot(up[0]), false, false)
        }
        if keen.count == 1 { return (Spot(keen[0]), false, true) }                      // the one who isn't stuck gets it
        if holder != 2 || !keen.contains(2), let pair = pairUp(keen, same: true) { return (pair, false, false) }    // same work: side by side, they share it
        return (Spot(keen.contains(holder) ? holder : keen[0]), false, false)
    }

    /// Sends the braincell where it belongs, once it has sat still for a while. How it travels depends on
    /// what they're up to, and it takes longer to get up to the big one, or to the back, and back down.
    private func placeCell(tossedAfter toss: Double? = nil) {
        let stranded = !here[cell.a] || cell.b.map { !here[$0] } ?? false                       // whoever had it has gone
        guard scene == nil, !shuffling || stranded, !playing else { return }
        let spot = cellSpot()
        if (pose["perch"]! > 0.5) != spot.perched { move("perch", to: spot.perched ? 1 : 0, over: 0.7) }
        guard hop == nil, tweens["cellUp"] == nil, spot.at != cell, now - lastHop > (spot.urgent || stranded ? 1 : showOff ? 3 : 20) else { return }
        let giver = cell.b == nil ? cell.a : nil, taker = spot.at.b == nil ? spot.at.a : nil
        let involved = Set([cell.a, spot.at.a] + [cell.b, spot.at.b].compactMap { $0 })
        let work = involved.map { doing[$0] }, big = involved.contains(2), high = big || involved.contains { behind.contains($0) }
        let dozing = giver.map { here[$0] && !awake[$0] && pose["sink\($0)"]! > 0.9 } ?? false
        var little = false, beside = false, reaches = false     // from one little one to another, the giver up; side by side in front; close enough to take it
        if let giver, let taker {
            little = giver != 2 && taker != 2 && awake[giver]
            reaches = !behind.contains(taker) && !behind.contains(giver)
                && (taker == 2 || giver == 2 ? abs(place(giver) - place(taker)) < 14 : nearest(taker, sameRow: true) == giver)
            beside = little && reaches
        }
        let far = abs((taker.map(place) ?? place(spot.at.a)) - (giver.map(place) ?? place(cell.a))) / 16.4       // how far it has to go, against two side by side
        if let giver, let taker, little, !spot.urgent, toss == nil, !free(giver) || !free(taker) { return }     // no hurry: once they both have a moment
        var next = Hop(from: cell, to: spot.at, start: now, length: .random(in: 0.8...1.05), height: .random(in: 1.4...2.4), landing: nil)   // an easy lob, never quite the same twice
        if stranded {       // from where it was: whoever it was over may come back, and stand somewhere else
            let a = body(cell.a), b = cell.b.map(body) ?? a
            next.origin = NSPoint(x: (a.x + b.x) / 2, y: (a.top + b.top) / 2 + 3.1)
        }
        var grabbed = false
        func grab(_ who: Int) {
            let length = 1.7 * slow(who)
            gesture[who] = Gesture(move: .grab, start: now, length: length, cut: nil, aim: giver ?? cell.a)     // (the side it reaches over to)
            next.start = now + 0.36 * length; next.length = 0.34 * length; next.height = 1.0; grabbed = true
        }
        if let toss {                                                                                    // flicked over on the way to sleep
            next.start = now + toss; next.length = 0.7; next.height = 2.2; next.landing = .catchIt
        } else if let giver, !here[giver] {                                                              // left behind: it settles over whoever stayed
            next.length = 0.6; next.height = 0.5
        } else if let taker, dozing, reaches {                                                          // nobody throws in their sleep: one beside it takes it
            guard free(taker) else { after(0.5) { [weak self] in self?.placeCell() }; return }
            grab(taker)
        } else if let taker, beside, !spot.urgent, rarely(5) {                                           // and now and then one just takes it
            grab(taker)
            if let giver, rarely(3) { let mad = giver != 2 && looks[giver] == .unicorn; start(mad ? .temper : .huff, on: giver, for: mad ? 3.0 : 2.8, aim: taker) }                    // (which the other doesn't always like)
        } else if let giver, let taker, little, !spot.urgent, rarely(2) {                                // or it goes over in one of a few ways:
            switch beside ? Int.random(in: 0..<6) : [0, 2, 4, 5].randomElement()! {                      // (from paw to paw, or off a tipped head, only side by side)
            case 0: next.path = .skip; next.length = 1.1; next.height = 1.6                                                                                // it skips across by itself
            case 1: start(.tip, on: giver, for: 1.6, aim: taker); next.path = .roll; next.start = now + 0.1; next.length = 1.1; next.height = 0.3; next.landing = .catchIt     // it rolls off a tipped head
            case 2: start(.blow, on: giver, for: 1.6, aim: taker); next.start = now + 0.35; next.length = 2.0; next.height = 1.0; next.wobble = 0.45; next.landing = .catchIt  // it's blown over, like a bubble
            case 3: start(.offer, on: giver, for: 2.4, aim: taker); start(.take, on: taker, for: 2.4, aim: giver); next.path = .handed; next.start = now + 0.29; next.length = 1.75      // it's handed over, paw to paw
            case 4: start(.nudge, on: giver, for: 1.2, aim: taker); next.start = now + 0.46; next.length = 0.9; next.height = 2.6; next.landing = .catchIt                    // it's nudged over with a head
            default: start(.beckon, on: taker, for: 1.4, aim: giver); next.start = now + 1.05; next.landing = .catchIt                                                       // it's asked for, and lobbed over
            }
        } else if work.contains(.web) {                                                                  // surfing: it weaves across
            next.length = 1.1; next.height = 1.4; next.wobble = 0.9
        } else if work.contains(.plan) || work.contains(.team) {                                         // big ideas: a high, slow lob
            next.length = 1.3; next.height = 3.0
        } else if let giver, let taker, free(giver), work.contains(.run) || work.contains(.write) {      // busy hands: a flick and a catch
            start(.toss, on: giver, for: 0.55, aim: taker)
            next.start = now + 0.2 * slow(giver); next.length = 0.6; next.height = 0.9; next.landing = .catchIt
        } else {
            next.header = taker != nil && rarely(6)                                                      // or it lands on a head and pops back up,
            if little, !next.header { next.landing = rarely(10) ? .fumble : rarely(3) ? .thanks : nil }   // or it's nearly dropped, or there's a nod of thanks
        }
        if !grabbed {
            if high { next.length *= 1.35; next.height += 0.8 }                    // up to the big one, or the back, or down from there, is a longer way
            if far > 1.2, next.path != .handed { next.length *= Double(far).squareRoot() / 1.1; next.height += 0.6 * (far - 1) }    // and further along, a longer one
        }
        hop = next
        for who in 0..<Twins.seats where musing[who] != nil && musing[who]!.cut == nil { musing[who]!.cut = now }       // everyone watches it go
        run()
    }

    // MARK: Tweening (a frame clock that exists only while something is moving, and ticks no faster than it must)

    private func move(_ key: String, to: CGFloat, over length: Double, _ ease: Ease = .smooth, delay: Double = 0, then: (() -> Void)? = nil) {
        tweens[key] = Tween(start: now + delay, length: length, from: pose[key]!, to: to, ease: ease, then: then)
        run()
    }

    private func run() {
        if frames == nil { pace(60) }
    }
    private func pace(_ hz: Double) {
        frames?.invalidate()
        rate = hz
        frames = after(1.0 / hz, repeats: true) { [weak self] in self?.step() }
    }

    private func step() {
        if unseen { lookAgain(restart: false) }     // (in case a change of sight went unannounced)
        let now = self.now
        for (key, t) in tweens where tweens[key]?.start == t.start {     // skips any replaced earlier in this pass
            let p = max(0, min(1, (now - t.start) / t.length))
            let eased: Double
            switch t.ease {
            case .smooth: eased = p * p * (3 - 2 * p)
            case .spring: eased = 1 + 2.7 * pow(p - 1, 3) + 1.7 * pow(p - 1, 2)
            case .windUp: eased = 2.7 * p * p * p - 1.7 * p * p
            case .settle: eased = 1 + 1.6 * pow(p - 1, 3) + 0.6 * pow(p - 1, 2)
            }
            pose[key] = p >= 1 ? t.to : t.from + (t.to - t.from) * CGFloat(eased)
            if p >= 1 { tweens[key] = nil; t.then?() }
        }
        if let h = hop, now - h.start >= h.length {
            cell = h.to; hop = nil; lastHop = now
            if !surf.isEmpty { surfOn() }
            if hop == nil, let who = h.to.b == nil ? h.to.a : nil, let landing = h.header ? Move.catchIt : h.landing, awake[who], gesture[who] == nil {
                let from = h.from.b == nil ? h.from.a : -1
                start(landing, on: who, for: landing == .fumble ? 1.6 : landing == .thanks ? 1.0 : 0.4, aim: from)
                if h.header { hop = Hop(from: h.to, to: h.to, start: now, length: 0.4 * slow(who), height: -1.2, landing: nil) }      // down onto the head, and back up
            }
            sparkle()
        }
        if var s = scene {      // the squabble's sweat and sparkles, and its end
            let t = now - s.start, owner = s.owner, taker = s.taker
            let cues: [(at: Double, run: () -> Void)] = [
                (9.1, { self.sweat(owner) }), (9.25, { self.sweat(taker) }), (10.3, { self.sweat(taker) }),
                (16.8, { self.twinkle = now }), (19.9, { self.twinkle = now }),
            ]
            while s.cue < cues.count, t >= cues[s.cue].at { cues[s.cue].run(); s.cue += 1 }
            scene = s
            if t >= Twins.squabbleLength {
                scene = nil; cell = Spot(owner); holder = owner; lastHop = now
                after(0.05) { [weak self] in self?.onFree?() }
            }
        }
        var ended = false
        for who in 0..<Twins.seats {
            if let m = musing[who], now - m.start >= m.length || m.cut.map({ now - $0 >= 0.25 }) == true || gesture[who].map({ now - $0.start >= 0.25 }) == true {
                musing[who] = nil       // over, or given way
            }
            guard let g = gesture[who], now - g.start >= g.length || g.cut.map({ now - $0 >= easing(who) }) == true else { continue }
            switch g.move {
            case .act, .juggle, .header, .admire, .seek, .hum, .scratch, .hop, .sneeze, .whisper, .hear, .poke, .poked, .copycat,
                 .pat, .patted, .stare, .blinks, .duck, .startle, .watch, .clap, .show, .ooh, .volley, .returnIt,
                 .hiccup, .slowBlink, .peer, .doze, .whistle, .polish, .balance, .stroke, .prod, .catchZ, .aww, .ears, .prop,
                 .giggle, .eureka, .sigh, .bashful, .wink, .tickle, .squirm, .jinx, .brainwave, .sing, .join, .paper, .rock, .bob, .huddle,
                 .cheese, .bunny, .ship, .blown, .marvel, .scheme, .snicker, .fork, .simmer, .loaf, .howdy, .chuckle, .pratfall, .chew, .siesta,
                 .shrug, .daydream, .flutter, .bask, .prance, .magic, .temper, .levitate, .dispel, .preen, .stargaze,
                 .harrumph, .roll, .glare, .cursed, .tsk, .mutter, .chat, .reply: acted[who] = now
            default: break
            }
            gesture[who] = nil; ended = true; finished[who] = now
            if let next = queued[who] { queued[who] = nil; start(next.move, on: who, for: next.length, aim: next.aim) }
        }
        if ended { settleUp(); placeCell() }
        let dt = CGFloat(min(0.25, now - swirled))
        swirled = now
        for who in 0..<Twins.seats where thinking(who) || swirl[who].speed > 0 {
            let goal: CGFloat = thinking(who) ? 1 : 0
            swirl[who].speed += (goal - swirl[who].speed) * min(1, dt / 0.7)
            if goal == 0, swirl[who].speed < 0.03 { swirl[who].speed = 0 }
            swirl[who].at = (swirl[who].at + Twins.swirlPace * swirl[who].speed * dt).truncatingRemainder(dividingBy: 6)     // (6: once round, and as it was)
        }
        let swirling = swirl.contains { $0.speed > 0 }
        wisps.removeAll { now - $0.start >= $0.life || CGFloat((now - $0.start) / $0.life) > $0.gone + ($0.kind == .cloud ? 0.1 : 0.04) }
        let still = tweens.isEmpty && hop == nil && !gesture.contains(where: { $0 != nil }) && !musing.contains(where: { $0 != nil }) && now - twinkle > 1.4
        // The big one's gestures, and anyone's blinks and musings, are so small that 30 frames a second will do (in a crowd, 20);
        // a z drifts so slowly that 20 will. The clock ticks only as fast as that, and stops once nothing moves.
        let gentle = (0..<Twins.seats).allSatisfy { $0 == 2 || gesture[$0] == nil } && hop == nil && now - twinkle > 1.4
            && tweens.keys.allSatisfy { $0.hasPrefix("lid") || $0 == "sink2" || $0 == "ko2" }
        var wanted: Double = still ? (!wisps.isEmpty ? 20 : swirling && !unseen ? Twins.swirlRate : 0) : gentle ? (awakeOut >= 4 ? 20 : 30) : 60
        if unseen { wanted = min(wanted, 4) }       // out of sight: the story goes on, a few times a second, and nothing is drawn
        if wanted == 0 { frames?.invalidate(); frames = nil; rate = 0 } else if wanted != rate { pace(wanted) }
        var due = true
        if !still || swirling, hop == nil, scene == nil, wisps.isEmpty, now - twinkle > 1.4 {     // (a pose held still: no need to draw it again)
            let shows = sight(at: now)
            if shows == drawn { due = false } else { drawn = shows }
        } else {
            drawn = []
        }
        if unseen { drawn = [] } else if due { redraw(copy: !gentle || still && !swirling) }     // (a rainbow alone isn't worth copying)
    }

    /// Everything a frame shows, as numbers, so one that would look just like the last needn't be drawn. Each is
    /// counted in steps of about a fifth of a Retina pixel's movement (a tenth of a point, or less than a degree, or
    /// a twentieth of a smile): two frames no further apart than that look the same, so the second isn't drawn. On
    /// a slow ease most frames are like that, and since every frame drawn also costs macOS a fresh snapshot of the
    /// whole menu bar item, they're worth skipping. (The last frame of a movement is always drawn exactly.)
    private static let parts = ["cellUp", "perch", "center"] + (0..<Twins.seats).flatMap { i in ["paws", "up", "sink", "lid", "ko", "x", "rise", "reach"].map { $0 + "\(i)" } }
    private static let partSteps: [CGFloat] = [0.006, 0.012, 0.012] + (0..<Twins.seats).flatMap { _ in [0.025, 0.008, 0.03, 0.06, 0.06, 0.1, 0.1, 0.1] }
    private static let limbSteps: [CGFloat] = [1, 0.08, 0.08, 0.08, 0.6, 0.08, 0.08, 0.08, 0.08, 0.08, 0.05, 0.05, 0.04, 0.04, 0.1, 0.05, 0.05, 0.05,
                                               0.008, 0.008, 0.04, 0.08, 0.08, 0.006, 0.006, 0.08, 0.08, 0.08, 0.08, 0.05, 0.08, 0.05, 0.05, 0.05, 0.05, 0.05, 0.04, 0.04, 0.05]
    private func sight(at now: CFTimeInterval) -> [CGFloat] {
        var all = zip(Twins.parts, Twins.partSteps).map { (pose[$0.0]! / $0.1).rounded() } + [CGFloat(cell.a), CGFloat(cell.b ?? -1)]
        for i in 0..<Twins.seats where pose["up\(i)"]! > 0 || pose["paws\(i)"]! > 0 {
            let l = limbs(i, at: now)
            let shows = [CGFloat(i), l.gazeX, l.gazeY, l.head, l.tilt, l.lean, l.pawX.0, l.pawX.1, l.pawY.0, l.pawY.1, l.squint, l.smile, l.mouth, l.squash, l.wide, l.frown,
                         l.derp, l.daze, l.reach.x, l.reach.y, l.grip, l.rub.x, l.rub.y, l.pat.x, l.pat.y, l.tap, l.along, l.toy.x, l.toy.y, l.shine, l.front, l.wink, l.fuss, l.glow, l.brow, l.talk, l.fork, l.flow, l.spread]
            all += zip(shows, Twins.limbSteps).map { ($0 / $1).rounded() }
        }
        return all
    }

    // MARK: Gestures

    private struct Limbs {
        var gazeX: CGFloat = 0, gazeY: CGFloat = 0, head: CGFloat = 0, tilt: CGFloat = 0, lean: CGFloat = 0
        var pawX: (CGFloat, CGFloat) = (0, 0), pawY: (CGFloat, CGFloat) = (0, 0)
        var squint: CGFloat = 0, smile: CGFloat = 0, mouth: CGFloat = 0, squash: CGFloat = 0
        var wide: CGFloat = 0, frown: CGFloat = 0, derp: CGFloat = 0, daze: CGFloat = 0
        var reach: (x: CGFloat, y: CGFloat) = (0, 0)    // how far its inner paw has gone toward the braincell...
        var grip: CGFloat = 0                           // ...to lift it from below (0), or to hold its near side (1; -1 for its own, from beside it)
        var rub: (x: CGFloat, y: CGFloat) = (0, 0)      // ...and rub it there
        var pat: (x: CGFloat, y: CGFloat) = (0, 0)      // or over to the top of the other's head...
        var tap: CGFloat = 0                            // ...how far above it (or below it, down its side)...
        var along: CGFloat = 0                          // ...and how far along it from the near side (back from there: out by its side)
        var toy: (x: CGFloat, y: CGFloat) = (0, 0)      // where its playing carries the braincell
        var shine: CGFloat = 0                          // a glint on the braincell, once it's polished
        var front: CGFloat = 0                          // 1 = it looks out at you, and not to the braincell
        var wink: CGFloat = 0                           // shuts one eye: the right one (> 0), or the left (< 0)
        var fuss: CGFloat = 0                           // what its look does: a sprout sways, a mane is tossed (see adorn)
        var glow: CGFloat = 0                           // ...a sprout flowers, a unicorn's horn glints, a devil's horns go red-hot
        var brow: CGFloat = 0                           // brows down, in a temper
        var talk: CGFloat = 0                           // a mouth, talking: how far open (0: none at all)
        var fork: CGFloat = 0                           // a devil's pitchfork, up from below the ledge in its inner paw (1), and jabbed (2)
        var flow: CGFloat = 0                           // how far a unicorn's rainbow has flowed up her horn, in bands (6: once round)
        var spread: CGFloat = 0                         // how far a sprout's leaves are spread wide, in the sun
    }

    /// Where everything is on a twin just now: what it's doing, and whatever it's musing on, over the top.
    private func limbs(_ who: Int, at now: CFTimeInterval) -> Limbs {
        var l = acting(who, at: now)
        if awake[who], who == 2 || looks[who] == .grump { l.frown = max(l.frown, 0.35) }      // a grump always looks a little cross, whatever it's doing
        if who != 2, looks[who] == .unicorn { l.flow += swirl[who].at }                        // a unicorn's rainbow, as far as it's flowed while she thinks
        guard let m = mused(who, at: now) else { return l }
        l.gazeX += m.gazeX; l.gazeY += m.gazeY; l.head += m.head; l.tilt += m.tilt; l.lean += m.lean; l.squash += m.squash
        l.pawY = (l.pawY.0 + m.pawY.0, l.pawY.1 + m.pawY.1)
        l.squint = min(1, l.squint + m.squint); l.smile = max(l.smile, m.smile); l.frown = max(l.frown, m.frown); l.front = max(l.front, m.front)
        l.flow += m.flow
        return l
    }

    /// A musing, as small movements to add to everything else.
    private func mused(_ who: Int, at now: CFTimeInterval) -> Limbs? {
        guard let m = musing[who], now > m.start else { return nil }
        var l = Limbs()
        let p = CGFloat(min(1, (now - m.start) / m.length))
        var fade = CGFloat(m.cut.map { max(0, 1 - (now - $0) / 0.25) } ?? 1)
        if let g = gesture[who] { let u = CGFloat(max(0, min(1, (now - g.start) / 0.25))); fade *= 1 - u * u * (3 - 2 * u) }    // something bigger: it gives way
        let size: CGFloat = who == 2 ? 0.6 : 1        // the big one moves its head less
        func k(_ frames: (Double, CGFloat)...) -> CGFloat { key(Double(p), frames) * fade }
        func hump(_ from: CGFloat, _ length: CGFloat) -> CGFloat { pow(sin(.pi * max(0, min(1, (p - from) / length))), 2) * fade }
        switch m.muse {
        case .look(let x, let y):       // its eyes wander off somewhere, rest there a moment, and come back
            let w = k((0, 0), (0.14, 1), (0.74, 1), (1, 0))
            l.front = w; l.gazeX = x * w; l.gazeY = y * w; l.tilt = -2.5 * x * w * size
        case .meet(let toward):         // a look over at the one beside it, which looks back: a smile between them
            let w = k((0, 0), (0.14, 1), (0.8, 1), (1, 0))
            l.front = w; l.gazeX = 0.85 * toward * w; l.gazeY = (toward > 0 ? 0.1 : -0.15) * w; l.tilt = -2 * toward * w
            l.smile = 0.8 * k((0.32, 0), (0.48, 1), (0.82, 1), (1, 0)); l.head = 0.2 * hump(0.36, 0.3)
        case .tilt(let side):           // a curious tilt of its head
            let w = k((0, 0), (0.3, 1), (0.72, 1), (1, 0))
            l.tilt = 4.5 * side * w * size; l.gazeY = 0.2 * w; l.gazeX = -0.2 * side * w
        case .nod:                      // a nod to itself: mm-hm
            l.head = -0.32 * (hump(0.1, 0.36) + hump(0.46, 0.36)) * size; l.smile = 0.4 * k((0, 0), (0.25, 1), (0.75, 1), (1, 0))
        case .smile:                    // a happy thought
            let w = k((0, 0), (0.25, 1), (0.72, 1), (1, 0))
            l.smile = 0.8 * w; l.head = 0.2 * w * size; l.gazeY = 0.15 * w
        case .hmm(let side):            // ponders something, eyes narrowed, up and off to one side
            let w = k((0, 0), (0.2, 1), (0.76, 1), (1, 0))
            l.front = w; l.gazeX = 0.4 * side * w; l.gazeY = 0.5 * w; l.squint = 0.35 * w; l.frown = 0.3 * w; l.tilt = -2.5 * side * w * size
        case .shift(let side):          // shifts its weight on the ledge, and settles
            let w = hump(0, 0.8), settle = hump(0.68, 0.32)
            l.lean = 0.45 * side * w * size; l.tilt = -2 * side * w * size; l.squash = 0.12 * settle; l.head = -0.1 * settle
        case .shimmer:                  // her rainbow flows up her horn, once round, and she beams
            l.flow = 6 * key(Double(p), [(0.05, 0), (0.95, 1)]) * fade
            l.smile = 0.6 * k((0, 0), (0.25, 1), (0.8, 1), (1, 0)); l.head = 0.15 * hump(0.1, 0.8) * size
        case .tap(let side):            // drums its outer paw on the ledge, three times
            let taps = hump(0.08, 0.26) + hump(0.36, 0.26) + hump(0.64, 0.26)
            if side < 0 { l.pawY.0 = 0.8 * taps } else { l.pawY.1 = 0.8 * taps }
            l.gazeY = -0.3 * k((0, 0), (0.15, 1), (0.85, 1), (1, 0))
        }
        return l
    }

    private func acting(_ who: Int, at now: CFTimeInterval) -> Limbs {
        var l = Limbs()
        func smooth(_ x: CGFloat) -> CGFloat { let c = max(0, min(1, x)); return c * c * (3 - 2 * c) }
        if let slide = tweens["x\(who)"], now > slide.start, abs(slide.to - slide.from) > 1 {       // shuffling along the ledge
            let u = CGFloat(min(1, (now - slide.start) / slide.length)), swing = pow(sin(.pi * u), 2), stride: CGFloat = who == 2 ? 0.4 : 1
            if awake[who] {     // it leans into the move, paw over paw, with an eye on the others
                let step = u * 4, lift = pow(sin(.pi * step.truncatingRemainder(dividingBy: 1)), 2) * 0.9 * swing * stride
                l.tilt = (slide.to > slide.from ? -5 : 5) * swing * stride; l.gazeX = 0.8 * swing * (who == 2 ? -1 : facing(who))
                l.pawY = Int(step) % 2 == 0 ? (lift, 0) : (0, lift)
            } else {            // asleep, it's nudged along, or slumps into the space
                l.tilt = -5 * swing * stride
            }
        }
        guard let g = gesture[who] else { return l }
        if g.move == .squabble, let s = scene { return who == s.owner || who == s.taker ? quarrel(who, now - s.start, s) : onlooker(who, now - s.start, s) }
        if who == 2 { return heavy(g, at: now, from: l) }
        let p = CGFloat(min(1, max(0, (now - g.start) / g.length)))
        let fade = CGFloat(g.cut.map { max(0, 1 - (now - $0) / 0.25) } ?? 1)   // easing out early, if it was asked to stop
        let ease = smooth(min(p, 1 - p) * 4) * fade                             // glides in, holds, glides out
        let bell = pow(sin(.pi * p), 2) * fade                                  // one smooth rise and fall
        let o = g.aim >= 0 && g.aim != who ? g.aim : nearest(who) ?? who        // whoever it's turned to: the one beside it, unless it's turned to another
        let toward = facing(who, o)                                             // which way that is
        let upward: CGFloat = g.aim == 2 || (g.aim >= 0 && back(g.aim) > back(who) + 0.5) ? 1 : 0     // looking to the big one, or one on tiptoe, it looks up
        func wave(_ cycles: CGFloat) -> CGFloat { sin(p * cycles * 2 * .pi) }
        func inner(_ v: CGFloat) -> (CGFloat, CGFloat) { toward > 0 ? (0, v) : (v, 0) }
        func k(_ frames: (Double, CGFloat)...) -> CGFloat { key(Double(p), frames) * fade }     // keyframes through the gesture
        func hump(_ from: CGFloat, _ length: CGFloat) -> CGFloat { pow(sin(.pi * max(0, min(1, (p - from) / length))), 2) * fade }
        func shakes(_ from: CGFloat, _ length: CGFloat, _ n: CGFloat) -> CGFloat { p > from && p < from + length ? pow(sin(.pi * n * (p - from) / length), 2) * fade : 0 }
        switch g.move {
        case .act(.think):      // gazes up, pondering
            l.gazeY = 0.45 * ease
        case .act(.read):       // eyes travel along two lines, gliding back to the start of the second
            let line = (p * 2).truncatingRemainder(dividingBy: 1)
            l.gazeX = (2 * smooth(line < 0.8 ? line / 0.8 : 1 - (line - 0.8) / 0.2) - 1) * 0.85 * ease; l.gazeY = -0.35 * ease
        case .act(.write):      // four soft taps, one paw and then the other
            let beat = p * 4, tap = pow(sin(.pi * beat.truncatingRemainder(dividingBy: 1)), 2) * 0.9 * ease
            l.pawY = Int(beat) % 2 == 0 ? (tap, 0) : (0, tap); l.gazeY = -0.4 * ease
        case .act(.run):        // leans in and narrows its eyes at the output
            l.squint = 0.5 * ease; l.gazeY = -0.3 * ease; l.head = -0.3 * ease
        case .act(.web):        // looks all around, once
            l.gazeX = wave(1) * 0.9 * ease; l.gazeY = cos(p * 2 * .pi) * 0.4 * ease
        case .act(.plan):       // tilts its head one way, then the other
            l.tilt = wave(1) * 6 * ease; l.gazeY = 0.4 * ease
        case .act(.team):       // conducts with both paws
            l.pawY = (2.2 * ease, 2.2 * ease); l.pawX = (wave(1) * 0.7 * ease, -wave(1) * 0.7 * ease)
        case .act(.wait):       // leans out and waves at whoever it's waiting for
            l.tilt = 5 * toward * ease; l.gazeY = -0.3 * ease
            if toward > 0 { l.pawY.0 = 2.8 * ease; l.pawX.0 = wave(2) * 0.7 * ease } else { l.pawY.1 = 2.8 * ease; l.pawX.1 = wave(2) * 0.7 * ease }
        case .act(.tidy):       // squeezes itself down, the way its Claude is squeezing its memory
            l.squash = bell; l.squint = 0.6 * bell
        case .catchIt:          // dips as the braincell lands
            l.head = -0.6 * bell
        case .bump:             // the paws they hold bump once
            l.pawY = inner(1.3 * bell)
        case .greet:            // another one just woke up: a glance over, and it sits up a little
            l.gazeX = 0.9 * toward * ease; l.head = 0.6 * bell
        case .lookUp:           // the big one is up, or awake: a look up at it
            l.gazeX = 0.5 * toward * ease; l.gazeY = 0.6 * ease; l.head = 0.4 * bell
        case .glad:             // a to-do item is done: its eyes smile
            l.smile = ease; l.head = 0.5 * bell
        case .toss:             // flicks the braincell over, or up
            l.pawY = inner(2.2 * bell); l.pawX = inner(0.9 * toward * bell)
        case .grab:             // reaches up and over, takes the braincell from above the other's head, and brings it home
            l.reach = p < 0.5 ? (smooth((p - 0.08) / 0.24) * fade, smooth(p / 0.24) * fade)
                              : ((1 - smooth((p - 0.72) / 0.2)) * fade, (1 - smooth((p - 0.78) / 0.22)) * fade)
        case .five:             // a high five
            l.pawY = inner(4.2 * bell); l.pawX = inner(0.4 * toward * bell); l.gazeX = 0.8 * toward * ease; l.smile = bell
        case .yawn:             // a big yawn
            let wide = smooth(min(p, 1 - p) * 3.5) * fade
            l.mouth = wide; l.squint = wide; l.head = 0.5 * wide
        case .stretch:          // a long stint is over: it stretches
            l.pawY = (3.2 * ease, 3.2 * ease); l.pawX = (-0.9 * ease, 0.9 * ease); l.head = 0.7 * ease; l.smile = ease
        case .hug:              // it's been a while: they lean in until their heads touch, and stay there a moment
            let close = smooth(min(p, 1 - p) * 3) * fade
            l.lean = 2.0 * toward * close; l.tilt = -6 * toward * close + wave(2) * 1.5 * close; l.smile = ease
        case .peek:             // the other is asleep: it leans over for a look
            l.lean = 0.9 * toward * ease; l.tilt = -6 * toward * ease; l.gazeX = 0.9 * toward * ease; l.gazeY = -0.35 * ease
        case .bye:              // one of them is off: it watches it go, with a little wave
            l.gazeX = (0.9 - 0.4 * upward) * toward * ease; l.gazeY = (0.8 * upward - 0.3) * ease
            l.pawY = inner(2.4 * ease); l.pawX = inner(wave(2) * 0.7 * ease)
        case .juggle:           // tosses the braincell from paw to paw
            let swing = wave(2), right = pow(max(0, swing), 2) * ease, left = pow(max(0, -swing), 2) * ease
            l.toy = (6.5 * swing * ease, -3.4 * swing * swing * ease)
            l.pawY = (4.6 * left, 4.6 * right); l.pawX = (0.4 * left, -0.4 * right)
            l.gazeX = 0.9 * swing * ease; l.gazeY = 0.2 * ease
        case .header:           // keeps the braincell up with its head: down onto it and up again, three times
            let fall: CGFloat = p < 0.2 ? pow(p / 0.2, 2) : p > 0.8 ? pow((1 - p) / 0.2, 2) : 1
            let bounce = p > 0.2 && p < 0.8 ? abs(sin(.pi * (p - 0.2) / 0.3)) : 0
            let knock = [0.2, 0.5, 0.8].map { pow(max(0, 1 - abs(p - $0) / 0.07), 2) }.reduce(0, +)
            l.toy = (0, (3.6 * bounce - 1.2 * fall) * fade); l.head = -0.7 * knock * fade; l.gazeY = 0.5 * ease
        case .admire:           // takes the braincell in a paw to admire it
            l.toy = (6.5 * ease, -3.4 * ease * ease); l.pawY.1 = 4.6 * ease; l.pawX.1 = -0.4 * ease
            l.gazeX = 0.9 * ease; l.tilt = -4 * ease; l.smile = smooth((p - 0.35) / 0.15) * ease
        case .seek:             // looks one way and then the other for its friend, and sighs
            let look = key(Double(p), [(0, 0), (0.16, 1), (0.36, 1), (0.56, -1), (0.76, -1), (0.9, 0)]) * fade
            let sigh = pow(sin(.pi * max(0, min(1, (p - 0.78) / 0.22))), 2) * fade
            l.gazeX = 0.95 * look; l.lean = 1.3 * look; l.tilt = -3.5 * look; l.head = 0.8 * abs(look) - 0.6 * sigh; l.squint = 0.5 * sigh
        case .hum:              // hums to itself, eyes closed, swaying to it
            l.tilt = wave(2) * 5 * ease; l.lean = wave(2) * 0.5 * ease; l.squint = 0.7 * ease; l.smile = 0.8 * ease
        case .scratch:          // scratches its head with one paw, puzzled
            let side = toward > 0 ? 0 : 1, rub = wave(5) * 0.35 * ease
            if side == 0 { l.pawY.0 = 5.6 * ease; l.pawX.0 = (2.4 + rub) * ease } else { l.pawY.1 = 5.6 * ease; l.pawX.1 = (rub - 2.4) * ease }
            l.tilt = 4 * toward * ease; l.gazeY = 0.5 * ease; l.gazeX = -0.4 * toward * ease
        case .hop:              // a happy little hop: crouch, up, and a squashy landing
            let crouch = pow(max(0, 1 - abs(p - 0.15) / 0.15), 2), up = pow(sin(.pi * max(0, min(1, (p - 0.25) / 0.4))), 2)
            let land = pow(max(0, 1 - abs(p - 0.72) / 0.14), 2)
            l.squash = (0.5 * crouch + 0.6 * land) * fade; l.head = 1.4 * up * fade; l.smile = ease; l.pawY = (1.2 * up * fade, 1.2 * up * fade)
        case .sneeze:           // it builds and builds... and sneezes, and blinks it off
            let build = smooth(p / 0.55) * (1 - smooth((p - 0.57) / 0.05)), snap = pow(max(0, 1 - abs(p - 0.63) / 0.06), 1.5)
            let after = smooth((p - 0.66) / 0.08) * (1 - smooth((p - 0.85) / 0.15))
            l.head = (0.8 * build - 1.0 * snap) * fade; l.gazeY = 0.6 * build * fade; l.squint = (0.8 * build + snap) * fade
            l.mouth = 0.5 * build * fade; l.squash = 0.7 * snap * fade; l.wide = 0.6 * after * fade
        case .whisper:          // leans right in and tells the other something
            l.lean = 1.6 * toward * ease; l.tilt = -5 * toward * ease; l.gazeX = 0.9 * toward * ease
            l.mouth = 0.3 * pow(max(0, wave(4)), 2) * ease; l.squint = 0.25 * ease
        case .hear:             // leans in to listen, eyes going wide, and then smiles
            let wow = pow(sin(.pi * max(0, min(1, (p - 0.3) / 0.35))), 2)
            l.lean = 0.7 * toward * ease; l.gazeX = 0.5 * toward * ease; l.tilt = -2 * toward * ease
            l.wide = 0.7 * wow * fade; l.smile = smooth((p - 0.62) / 0.15) * ease
        case .poke:             // pokes the other with its inner paw, and looks pleased with itself
            let jab = pow(max(0, 1 - abs(p - 0.4) / 0.16), 2) * fade
            l.pawY = inner(0.6 * ease + 1.4 * jab); l.pawX = inner(1.7 * toward * jab)
            l.gazeX = 0.8 * toward * ease; l.smile = smooth((p - 0.5) / 0.15) * ease
        case .poked:            // jumps, gives the other a look, and lets it go
            let jolt = pow(max(0, 1 - abs(p - 0.45) / 0.09), 2) * fade, look = smooth((p - 0.5) / 0.12) * ease
            l.head = 0.9 * jolt; l.wide = 0.8 * jolt; l.gazeX = 0.85 * toward * look
            l.squint = 0.45 * look * (1 - smooth((p - 0.78) / 0.12)); l.smile = smooth((p - 0.78) / 0.12) * ease
        case .copycat:          // tilts one way and then the other, the other copying a beat behind, and they grin
            l.tilt = wave(1) * 6 * ease; l.gazeY = 0.3 * ease; l.gazeX = 0.4 * toward * ease; l.smile = smooth((p - 0.7) / 0.15) * ease
        case .glance:           // a look over at the other
            l.gazeX = 0.85 * toward * ease
        case .pat:              // reaches up and over, and pats the other on the head, twice
            l.pat = (k((0.04, 0), (0.24, 1), (0.7, 1), (0.86, 0)), k((0, 0), (0.18, 1), (0.78, 1), (0.95, 0)))
            l.tap = key(Double(p), [(0.24, 1.4), (0.36, 0), (0.45, 0.9), (0.54, 0), (0.68, 1.4)])
            l.gazeX = 0.8 * toward * ease; l.gazeY = 0.25 * ease; l.lean = 0.5 * toward * ease; l.smile = ease
        case .patted:           // shuts its eyes, smiles, and gives a little under each pat
            l.head = -0.3 * k((0.3, 0), (0.36, 1), (0.43, 0), (0.48, 0), (0.54, 1), (0.61, 0))
            l.squint = 0.85 * k((0.26, 0), (0.34, 1), (0.7, 1), (0.82, 0)); l.smile = k((0.3, 0), (0.4, 1), (0.82, 1), (0.95, 0))
        case .stare:            // a staring contest: eyes locked, very still, till the other blinks; then a grin
            let lock = k((0.04, 0), (0.16, 1), (0.72, 1), (0.88, 0)), won = k((0.64, 0), (0.72, 1), (0.88, 1), (1, 0))
            l.gazeX = 0.95 * toward * lock; l.wide = 0.35 * lock; l.lean = 0.4 * toward * lock
            l.smile = won; l.tilt = -3 * toward * won; l.head = 0.5 * k((0.64, 0), (0.74, 1), (0.84, 0))
        case .blinks:           // ...it blinks first, and looks away, a little sheepish
            let lock = k((0.04, 0), (0.16, 1), (0.6, 1), (0.68, 0)), away = k((0.64, 0), (0.74, 1), (0.9, 1), (1, 0))
            l.gazeX = (0.95 * lock - 0.45 * away) * toward; l.gazeY = -0.35 * away; l.lean = 0.4 * toward * lock
            l.wide = k((0.04, 0), (0.16, 0.3), (0.5, 0.35), (0.58, 0.7), (0.61, 0)); l.squint = k((0.58, 0), (0.61, 1), (0.65, 0))
            l.smile = 0.6 * away; l.head = -0.3 * away
        case .duck:             // peekaboo: down under the ledge, a moment out of sight, and back up
            l.head = k((0.06, 0), (0.2, -12), (0.5, -12), (0.58, 1.1), (0.68, 0))
            l.wide = 0.8 * k((0.54, 0), (0.58, 1), (0.68, 1), (0.78, 0)); l.mouth = 0.45 * k((0.55, 0), (0.59, 1), (0.66, 1), (0.72, 0))
            l.gazeX = 0.8 * toward * k((0.5, 0), (0.58, 1), (0.88, 1), (1, 0)); l.smile = k((0.66, 0), (0.76, 1), (0.9, 1), (1, 0))
        case .startle:          // ...the other leans over to see where it went, jumps when it pops up, and giggles
            let look = k((0.12, 0), (0.26, 1), (0.5, 1), (0.58, 0)), jump = k((0.53, 0), (0.58, 1), (0.7, 0))
            l.lean = (1.0 * look - 0.4 * jump) * toward; l.tilt = -6 * toward * look; l.gazeX = 0.9 * toward * look; l.gazeY = -0.45 * look
            l.head = 0.9 * jump + 0.25 * pow(sin(.pi * 3 * max(0, p - 0.72) / 0.2), 2) * k((0.72, 0), (0.76, 1), (0.88, 1), (0.92, 0))
            l.wide = 0.9 * k((0.53, 0), (0.58, 1), (0.72, 0.6), (0.82, 0)); l.smile = k((0.66, 0), (0.76, 1), (0.9, 1), (1, 0))
        case .watch:            // something drifts by overhead: it follows it across, then looks at the other
            let up = k((0.04, 0), (0.16, 1), (0.76, 1), (0.86, 0)), along = key(Double(p), [(0.08, -1), (0.8, 1)]) * sweep[who]
            let after = k((0.78, 0), (0.86, 1), (0.95, 1), (1, 0))
            l.gazeX = 0.9 * along * up + 0.8 * toward * after; l.gazeY = (0.7 + 0.12 * sin(p * 6 * .pi)) * up
            l.tilt = -4 * along * up; l.head = 0.3 * up; l.smile = after
        case .clap:             // patty-cake: their inner paws come up and meet, three times
            let hands = k((0.06, 0), (0.22, 1), (0.82, 1), (0.96, 0))
            let meet = [0.36, 0.52, 0.68].map { pow(max(0, 1 - abs(p - $0) / 0.08), 2) }.reduce(0, +)
            l.pawY = inner((2.6 + 0.3 * meet) * hands); l.pawX = inner((0.8 * meet - 0.8) * toward * hands)
            l.head = 0.25 * meet * hands; l.smile = hands; l.gazeX = 0.5 * toward * hands
        case .show:             // holds the braincell out on a paw, for the other to see
            l.toy = (5.8 * toward * ease, -(3.2 + body(who).top - 8.7) * ease * ease)
            l.pawY = inner(4.4 * ease); l.pawX = inner(-0.6 * toward * ease)
            l.gazeX = 0.8 * toward * ease; l.tilt = -3 * toward * ease; l.smile = smooth((p - 0.35) / 0.15) * ease
        case .ooh:              // leans in for a look at it, eyes wide: ooh
            l.lean = 0.8 * toward * ease; l.tilt = -4 * toward * ease; l.gazeX = 0.5 * toward * ease; l.gazeY = -0.25 * ease
            l.wide = 0.6 * k((0.25, 0), (0.4, 1), (0.7, 1), (0.85, 0)); l.mouth = 0.4 * k((0.3, 0), (0.42, 1), (0.6, 1), (0.7, 0))
            l.smile = k((0.62, 0), (0.75, 1), (0.9, 1), (1, 0))
        case .volley:           // heads the braincell over to the other, and it comes back
            let flight = max(0, min(1, (p - 0.12) / 0.32)), home = max(0, min(1, (p - 0.48) / 0.32)), there = smooth(flight) - smooth(home)
            l.toy = ((place(o) - place(who)) * there * fade,
                     (2.8 * (sin(.pi * flight) + sin(.pi * home)) + (body(o).top - body(who).top) * there - 1.2 * key(Double(p), [(0.4, 0), (0.45, 1), (0.5, 0)])) * fade)
            l.head = k((0, 0), (0.1, -0.4), (0.16, 0.4), (0.26, 0)) - 0.5 * k((0.74, 0), (0.8, 1), (0.9, 0))
            l.gazeX = 0.8 * toward * there * ease; l.gazeY = 0.35 * ease; l.smile = k((0.82, 0), (0.9, 1), (1, 0))
        case .returnIt:         // ...a bump of its head sends it back
            l.head = k((0.38, 0), (0.44, -0.5), (0.5, 0.45), (0.6, 0)); l.gazeY = 0.45 * k((0.15, 0), (0.35, 1), (0.6, 1), (0.8, 0))
            l.gazeX = -0.4 * toward * k((0.25, 0), (0.4, 1), (0.5, 1), (0.65, 0)); l.smile = k((0.82, 0), (0.9, 1), (1, 0))
        case .tip:              // tips its head toward the other, and the braincell rolls off
            let over = k((0, 0), (0.25, 1), (0.6, 1), (0.9, 0))
            l.tilt = -9 * toward * over; l.gazeX = 0.6 * toward * over; l.gazeY = 0.25 * over
        case .blow:             // a breath in, and it blows the braincell over like a bubble
            let puff = k((0.15, 0), (0.28, 1), (0.6, 1), (0.75, 0))
            l.head = 0.3 * k((0, 0), (0.14, 1), (0.28, 0)); l.lean = toward * k((0, 0), (0.14, -0.3), (0.3, 0.4), (0.6, 0.4), (0.8, 0))
            l.mouth = 0.4 * puff; l.squint = 0.3 * puff; l.gazeX = 0.6 * toward * ease
        case .offer:            // holds the braincell out on its paw, till the other takes it
            l.reach = (k((0.12, 0), (0.3, 1), (0.55, 1), (0.7, 0)), k((0.1, 0), (0.26, 1), (0.57, 1), (0.74, 0)))
            l.gazeX = 0.7 * toward * ease; l.smile = 0.6 * ease
        case .take:             // takes it by the side, and lets it float home
            l.reach = (k((0.32, 0), (0.46, 1), (0.58, 1), (0.74, 0)), k((0.3, 0), (0.44, 1), (0.6, 1), (0.76, 0))); l.grip = 1
            l.gazeX = 0.5 * toward * k((0.25, 0), (0.4, 1), (0.55, 1), (0.75, 0)); l.smile = k((0.7, 0), (0.85, 1), (1, 0))
        case .nudge:            // bumps the braincell over with its head
            l.head = k((0, 0), (0.25, -0.5), (0.42, 0.9), (0.75, 0)); l.gazeX = 0.6 * toward * ease; l.gazeY = 0.3 * ease
        case .beckon:           // asks for the braincell with a curl of its paw
            let up = k((0, 0), (0.2, 1), (0.75, 1), (0.92, 0)), curl = pow(sin(.pi * 2 * max(0, min(1, (p - 0.2) / 0.55))), 2)
            l.pawY = inner(2.4 * up); l.pawX = inner((0.6 - 1.0 * curl) * toward * up); l.gazeX = 0.8 * toward * ease; l.smile = 0.5 * ease
        case .fumble:           // nearly drops it: it wobbles about, a paw steadies it, and phew
            let shake = (1 - smooth(p / 0.7)) * fade, wobble = sin(p * 5 * .pi)
            l.toy = (-toward * 1.3 * wobble * shake, 0.8 * abs(wobble) * shake)
            l.reach = (k((0.25, 0), (0.42, 1), (0.68, 1), (0.86, 0)), k((0.22, 0), (0.4, 1), (0.7, 1), (0.88, 0)))
            l.wide = 0.8 * k((0, 0), (0.08, 1), (0.5, 1), (0.65, 0)); l.gazeY = 0.5 * ease
            l.smile = k((0.68, 0), (0.8, 1), (1, 0)); l.squint = 0.4 * k((0.68, 0), (0.8, 1), (1, 0)); l.head = -0.3 * k((0.7, 0), (0.82, 1), (1, 0))
        case .thanks:           // a little nod to whoever passed it
            l.head = -0.45 * bell; l.gazeX = 0.8 * toward * ease; l.smile = 0.7 * ease
        case .hiccup:           // hiccups, three times, with a jolt and wide eyes each time; then a sheepish smile
            let hic = [0.2, 0.47, 0.72].map { pow(max(0, 1 - abs(p - $0) / 0.045), 2) }.reduce(0, +) * fade
            let wary = k((0.2, 0), (0.27, 1), (0.76, 1), (0.84, 0)), sheepish = k((0.78, 0), (0.86, 1), (0.95, 1), (1, 0))
            l.head = 0.75 * hic; l.wide = 0.65 * hic + 0.25 * wary; l.gazeY = 0.2 * wary - 0.3 * sheepish
            l.smile = sheepish; l.gazeX = -0.5 * toward * sheepish; l.tilt = 3 * toward * sheepish
        case .slowBlink:        // looks out at you, and gives you a slow blink
            let look = k((0, 0), (0.18, 1), (0.84, 1), (1, 0))
            l.front = look; l.gazeY = -0.3 * look; l.head = 0.25 * look
            l.squint = k((0.34, 0), (0.47, 1), (0.58, 1), (0.74, 0)); l.smile = 0.75 * k((0.3, 0), (0.46, 1), (0.84, 1), (1, 0))
        case .peer:             // peers down over the ledge at your screen, curious, and comes back up
            let down = k((0.04, 0), (0.2, 1), (0.74, 1), (0.9, 0))
            l.front = down; l.gazeY = -0.95 * down; l.head = -0.7 * down; l.squint = 0.25 * down
            l.gazeX = 0.4 * k((0.2, 0), (0.36, -1), (0.56, 1), (0.72, 0)); l.tilt = -3 * toward * k((0.24, 0), (0.4, 1), (0.66, 1), (0.8, 0))
        case .doze:             // nods off, and catches itself with a start; blinks, and shakes it off
            l.head = k((0.04, 0), (0.44, -1.4), (0.5, 0.5), (0.6, 0))
            l.squint = k((0.02, 0), (0.4, 0.95), (0.46, 0.95), (0.5, 0)) + k((0.64, 0), (0.67, 1), (0.7, 0)) + k((0.75, 0), (0.78, 1), (0.81, 0))
            l.wide = 0.7 * k((0.46, 0), (0.5, 1), (0.62, 0.4), (0.7, 0))
            l.tilt = -4 * toward * k((0.1, 0), (0.44, 1), (0.5, 0)) + 2.5 * sin(.pi * 4 * max(0, min(1, (p - 0.84) / 0.12))) * fade
        case .whistle:          // looks off into the distance and whistles a little tune, swaying to it
            l.gazeX = -0.5 * toward * ease; l.gazeY = 0.45 * ease; l.mouth = (0.38 + 0.06 * wave(3)) * ease
            l.tilt = 3 * wave(1.5) * ease; l.lean = 0.3 * wave(1.5) * ease; l.squint = 0.15 * ease
        case .polish:           // rubs its braincell with a paw, up and down, till it gleams
            let hold = k((0.06, 0), (0.2, 1), (0.74, 1), (0.88, 0)), rubbing = k((0.18, 0), (0.24, 1), (0.62, 1), (0.68, 0))
            let turn = 2 * .pi * 3 * (p - 0.18) / 0.5
            l.reach = (hold, hold); l.grip = -1; l.rub = (0.3 * cos(turn) * rubbing, 0.85 * sin(turn) * rubbing)
            l.toy = (0.25 * l.rub.x, 0.25 * l.rub.y)     // it jiggles a little under the paw
            l.shine = pow(sin(.pi * max(0, min(1, (p - 0.68) / 0.22))), 2) * fade
            l.gazeX = 0.35 * toward * ease; l.gazeY = 0.6 * ease; l.squint = 0.2 * rubbing; l.smile = k((0.68, 0), (0.78, 1), (0.92, 1), (1, 0))
        case .balance:          // its braincell starts to roll off: it gets under it, this way and that, till it's steady
            let roll = k((0.06, 0), (0.2, 1.5), (0.34, -1.25), (0.47, 0.85), (0.58, -0.4), (0.68, 0)) * toward
            let under = k((0.1, 0), (0.24, 1.5), (0.38, -1.25), (0.51, 0.85), (0.62, -0.4), (0.72, 0)) * toward
            l.toy = (roll, -0.3 * abs(roll)); l.lean = 0.65 * under; l.tilt = 5 * (roll - 0.65 * under)
            l.gazeX = 0.4 * roll; l.gazeY = 0.75 * ease; l.squint = 0.15 * k((0.06, 0), (0.16, 1), (0.66, 1), (0.74, 0))
            l.smile = k((0.68, 0), (0.78, 1), (0.92, 1), (1, 0)); l.head = 0.3 * k((0.7, 0), (0.78, 1), (0.86, 0))
        case .stroke:           // reaches over and strokes the sleeper's head, softly, twice
            l.pat = (k((0.04, 0), (0.2, 1), (0.8, 1), (0.94, 0)), k((0, 0), (0.15, 1), (0.85, 1), (0.98, 0)))
            l.along = key(Double(p), [(0.22, 0), (0.42, 2.6), (0.48, 2.6), (0.56, 0.3), (0.74, 2.6), (0.82, 2.6)])
            l.tap = key(Double(p), [(0, 1.2), (0.22, 0), (0.44, 0), (0.5, 1.0), (0.54, 1.0), (0.58, 0), (0.76, 0), (0.86, 1.4)])
            l.gazeX = 0.8 * toward * ease; l.gazeY = -0.35 * ease; l.lean = 0.5 * toward * ease; l.tilt = -3 * toward * ease; l.smile = 0.8 * ease
        case .dream:            // smiles in its sleep, and nestles into it
            let warm = k((0.25, 0), (0.4, 1), (0.84, 1), (1, 0))
            l.smile = warm; l.head = 0.3 * warm; l.tilt = -2.5 * toward * warm
        case .aww:              // looks over at the sleeper smiling in its sleep, and smiles too
            l.gazeX = 0.85 * toward * ease; l.gazeY = -0.35 * ease; l.tilt = -3 * toward * ease; l.head = 0.2 * ease
            l.smile = k((0.3, 0), (0.45, 1), (0.85, 1), (1, 0))
        case .prod:             // prods the sleeper in the side, twice: it sleeps on. A shrug
            let there = k((0.04, 0), (0.2, 1), (0.56, 1), (0.68, 0)), shrug = k((0.72, 0), (0.8, 1), (0.9, 1), (0.98, 0))
            let jab = [0.3, 0.45].map { pow(max(0, 1 - abs(p - $0) / 0.06), 2) }.reduce(0, +)
            l.pat = (there, k((0, 0), (0.16, 1), (0.6, 1), (0.72, 0))); l.along = 0.2 - body(o).width / 2 + 1.2 * jab; l.tap = -4.1
            l.gazeX = 0.85 * toward * k((0, 0), (0.12, 1), (0.66, 1), (0.74, 0))
            l.gazeY = -0.4 * k((0, 0), (0.12, 1), (0.5, 1), (0.58, 0)) + 0.3 * k((0.56, 0), (0.62, 1), (0.68, 1), (0.74, 0))
            l.lean = 0.5 * toward * there; l.front = shrug; l.pawY = (1.1 * shrug, 1.1 * shrug); l.head = -0.4 * shrug; l.smile = 0.6 * shrug
        case .jostled:          // ...it gives a little with each prod, and sleeps on
            let jab = [0.31, 0.46].map { pow(max(0, 1 - abs(p - $0) / 0.07), 2) }.reduce(0, +) * fade
            l.lean = -0.7 * toward * jab; l.tilt = 3.5 * toward * jab
        case .catchZ:           // watches one of the sleeper's z's drift its way, snaps it up in a paw, and peeks in: gone
            let at = zCatch(who, from: o), rise = k((0.22, 0), (0.42, 1), (0.5, 1), (0.62, 0)), look = k((0.48, 0), (0.6, 1), (0.74, 1), (0.86, 0))
            let watch = k((0.02, 0), (0.12, 1), (0.42, 1), (0.48, 0)), after = k((0.76, 0), (0.86, 1), (0.95, 1), (1, 0))
            l.pawX = inner(at.x * rise - 1.0 * toward * look); l.pawY = inner(at.y * rise + 3.4 * look + 0.5 * k((0.4, 0), (0.43, 1), (0.47, 0)))
            l.gazeX = 0.85 * toward * watch + 0.5 * toward * look; l.gazeY = 0.5 * watch - 0.35 * look
            l.wide = 0.5 * k((0.5, 0), (0.6, 1), (0.72, 1), (0.8, 0)); l.front = after; l.smile = after; l.tilt = 3 * toward * after
        case .snore:            // a long breath in, and a snore that shakes it
            l.head = 0.9 * k((0.05, 0), (0.38, 1), (0.44, 1), (0.52, -0.2), (0.66, 0)); l.squash = 0.4 * k((0.43, 0), (0.47, 1), (0.6, 0))
        case .ears:             // sees the snore coming, and covers its ears till it's over; then a look
            let cover = k((0.2, 0), (0.34, 1), (0.6, 1), (0.72, 0)), look = k((0.66, 0), (0.74, 1), (0.88, 1), (0.96, 0))
            l.pawY = (4.8 * cover, 4.8 * cover); l.pawX = (2.1 * cover, -2.1 * cover)
            l.squint = 0.55 * cover + 0.35 * look; l.head = -0.3 * cover + 0.35 * k((0.43, 0), (0.47, 1), (0.55, 0))
            l.gazeX = 0.85 * toward * (k((0.06, 0), (0.16, 1), (0.3, 1), (0.38, 0)) + look); l.gazeY = -0.3 * look; l.frown = 0.35 * look
        case .slump:            // in its sleep, it slumps over onto the other, rests there a while, and slides back
            let over = k((0.04, 0), (0.3, 1), (0.76, 1), (0.96, 0))
            l.lean = 2.1 * toward * over; l.tilt = -12 * toward * over; l.head = 0.5 * over; l.smile = 0.5 * k((0.3, 0), (0.4, 1), (0.76, 1), (0.86, 0))
        case .prop:             // ...the other looks down at it, and lets it, leaning in to hold it up
            let hold = k((0.16, 0), (0.32, 1), (0.76, 1), (0.94, 0)), soft = k((0.26, 0), (0.38, 1), (0.84, 1), (1, 0))
            l.lean = 1.3 * toward * hold; l.tilt = -4 * toward * hold
            l.gazeX = 0.8 * toward * k((0.1, 0), (0.18, 1), (0.8, 1), (0.92, 0)); l.gazeY = -0.4 * k((0.1, 0), (0.18, 1), (0.8, 1), (0.92, 0))
            l.wide = 0.4 * k((0.1, 0), (0.16, 1), (0.26, 0)); l.smile = soft; l.squint = 0.3 * soft
        case .giggle:           // something funny occurs to it: it giggles to itself, eyes squeezed shut, shaking with it
            let fit = k((0.04, 0), (0.16, 1), (0.72, 1), (0.9, 0)), shake = shakes(0.14, 0.6, 5)
            l.squint = 0.7 * fit; l.smile = fit; l.head = 0.15 * fit + 0.3 * shake; l.squash = 0.1 * shake; l.tilt = 3 * toward * fit
        case .eureka:           // mulls something over, and then it has it: eyes wide, the braincell lights up, and a firm nod
            let mull = k((0.02, 0), (0.14, 1), (0.36, 1), (0.42, 0))
            l.gazeY = 0.5 * mull + 0.55 * k((0.38, 0), (0.44, 1), (0.6, 1), (0.68, 0)); l.gazeX = -0.35 * toward * mull
            l.squint = 0.35 * mull; l.frown = 0.3 * mull; l.tilt = 3 * toward * mull
            l.head = k((0.37, 0), (0.43, 0.75), (0.55, 0.2), (0.64, -0.45), (0.74, 0))
            l.wide = 0.8 * k((0.37, 0), (0.43, 1), (0.56, 1), (0.63, 0)); l.shine = hump(0.4, 0.34); l.smile = k((0.6, 0), (0.7, 1), (0.9, 1), (1, 0))
        case .sigh:             // a long, contented breath in, and out, eyes closing: ahh
            l.head = k((0.04, 0), (0.34, 0.6), (0.5, -0.25), (0.8, -0.25), (0.98, 0)); l.gazeY = 0.35 * k((0.04, 0), (0.28, 1), (0.42, 0))
            l.squint = 0.85 * k((0.36, 0), (0.5, 1), (0.8, 1), (0.95, 0)); l.squash = 0.25 * k((0.38, 0), (0.5, 1), (0.8, 1), (0.95, 0))
            l.mouth = 0.45 * k((0.36, 0), (0.42, 1), (0.5, 1), (0.56, 0)); l.smile = 0.85 * k((0.44, 0), (0.56, 1), (0.84, 1), (1, 0))
        case .bashful:          // catches your eye, and goes all shy: looks down and away, smiling, with a peek back at you
            let caught = k((0, 0), (0.12, 1), (0.28, 1), (0.36, 0)), shy = k((0.3, 0), (0.42, 1), (0.84, 1), (0.98, 0))
            let peek = k((0.56, 0), (0.62, 1), (0.68, 1), (0.74, 0)), away = -toward
            l.front = max(caught, shy); l.gazeX = 0.75 * away * (shy - peek); l.gazeY = -0.2 * caught - 0.55 * shy + 0.35 * peek
            l.wide = 0.35 * k((0.08, 0), (0.16, 1), (0.26, 1), (0.32, 0)); l.smile = 0.85 * shy * (1 - 0.7 * peek); l.squint = 0.3 * shy * (1 - peek)
            l.tilt = (-5 * away + 1.5 * sin(.pi * 4 * p)) * shy; l.head = -0.3 * shy; l.lean = 0.3 * away * shy
        case .wink:             // looks out at you, and winks
            let look = k((0, 0), (0.18, 1), (0.8, 1), (0.98, 0)), shut = k((0.32, 0), (0.42, 1), (0.6, 1), (0.7, 0))
            l.front = look; l.gazeY = -0.2 * look; l.wink = -toward * shut; l.tilt = 4 * toward * shut; l.head = 0.2 * shut
            l.smile = 0.9 * k((0.28, 0), (0.4, 1), (0.74, 1), (0.9, 0))
        case .huff:             // its braincell's just been taken: hey! A huff, nose in the air; then a peek back, and it lets it go
            let hey = k((0.04, 0), (0.12, 1), (0.22, 1), (0.3, 0)), sulk = k((0.28, 0), (0.38, 1), (0.66, 1), (0.74, 0)), fine = k((0.74, 0), (0.84, 1), (0.94, 1), (1, 0))
            l.wide = 0.6 * hey; l.gazeY = 0.4 * hey; l.front = sulk
            l.squint = 0.75 * sulk + 0.25 * fine; l.frown = 0.6 * sulk; l.tilt = 6 * toward * sulk; l.head = 0.35 * sulk
            l.gazeX = 0.8 * toward * k((0.64, 0), (0.7, 1), (0.88, 1), (0.98, 0)); l.smile = 0.8 * fine
        case .cheer:            // a to-do of the other's is done: paws up, waving, and a bounce or two for it
            let up = k((0.04, 0), (0.18, 1), (0.78, 1), (0.95, 0)), bounce = shakes(0.16, 0.6, 3), swing = 0.35 * wave(3) * up
            l.pawY = (3.2 * up + 0.4 * bounce, 3.2 * up + 0.4 * bounce); l.pawX = (-0.7 * up + swing, 0.7 * up + swing)
            l.head = 0.35 * bounce; l.smile = up; l.squint = 0.4 * up; l.gazeX = 0.6 * toward * up
        case .tickle:           // sneaks its inner paw over to the other's side, and tickles it; then grins
            let there = k((0.04, 0), (0.2, 1), (0.66, 1), (0.8, 0)), busy = k((0.2, 0), (0.25, 1), (0.62, 1), (0.66, 0))
            l.pat = (there, k((0, 0), (0.16, 1), (0.7, 1), (0.82, 0))); l.along = 0.3 - body(o).width / 2 + 0.35 * sin(p * 24 * .pi) * busy
            l.tap = -6.6 + 0.3 * cos(p * 24 * .pi) * busy
            l.gazeX = 0.8 * toward * ease; l.gazeY = -0.3 * there; l.lean = 0.5 * toward * there; l.tilt = -3 * toward * there
            l.squint = 0.3 * there + 0.4 * k((0.66, 0), (0.76, 1), (0.9, 1), (1, 0)); l.smile = max(0.6 * there, k((0.62, 0), (0.74, 1), (0.9, 1), (1, 0)))
        case .squirm:           // ...and it squirms, giggling, eyes squeezed shut; then gets its breath back, and gives it a look
            let fit = k((0.2, 0), (0.28, 1), (0.64, 1), (0.74, 0)), squirm = sin(p * 14 * .pi) * fit, shake = shakes(0.24, 0.42, 4)
            l.squint = 0.9 * fit + 0.25 * k((0.72, 0), (0.8, 1), (1, 0)); l.smile = k((0.2, 0), (0.28, 1), (0.88, 1), (1, 0))
            l.tilt = 4 * squirm + 3 * toward * fit; l.lean = -0.5 * toward * fit + 0.2 * squirm; l.head = 0.3 * shake
            l.wide = 0.5 * k((0.12, 0), (0.2, 1), (0.26, 0)); l.gazeX = 0.8 * toward * k((0.76, 0), (0.84, 1), (0.94, 1), (1, 0))
        case .jinx:             // they look at each other at the same moment, blink at the same moment, and laugh
            let look = k((0.04, 0), (0.18, 1), (0.84, 1), (0.98, 0))
            l.front = look; l.gazeX = 0.85 * toward * look; l.gazeY = (toward > 0 ? 0.1 : -0.15) * look
            l.squint = k((0.33, 0), (0.37, 1), (0.42, 1), (0.46, 0)) + 0.7 * k((0.6, 0), (0.7, 1), (0.84, 1), (0.94, 0))
            l.wide = 0.7 * k((0.45, 0), (0.49, 1), (0.56, 1), (0.62, 0)); l.head = 0.45 * k((0.45, 0), (0.49, 1), (0.58, 0)) + 0.25 * shakes(0.62, 0.24, 2)
            l.smile = k((0.58, 0), (0.68, 1), (0.88, 1), (1, 0)); l.tilt = -3 * toward * k((0.6, 0), (0.7, 1), (0.86, 1), (0.96, 0))
        case .brainwave:        // both look up at the braincell, wondering; it lights up, and they look at each other: same idea. A nod
            let up = k((0.04, 0), (0.18, 1), (0.46, 1), (0.54, 0)), at = k((0.5, 0), (0.58, 1), (0.88, 1), (0.98, 0))
            l.gazeY = 0.45 * up + (toward > 0 ? 0.1 : -0.15) * at; l.squint = 0.3 * k((0.04, 0), (0.18, 1), (0.36, 1), (0.42, 0)); l.tilt = 2.5 * toward * up
            l.wide = 0.7 * k((0.38, 0), (0.42, 1), (0.52, 1), (0.58, 0)); l.shine = hump(0.38, 0.36)
            l.front = at; l.gazeX = 0.85 * toward * at; l.head = 0.25 * k((0.38, 0), (0.42, 1), (0.52, 0)) - 0.4 * hump(0.7, 0.16)
            l.smile = k((0.66, 0), (0.74, 1), (0.92, 1), (1, 0))
        case .sing, .join:      // one hums a tune, eyes shut, and the other looks over and joins in: they sway together
            let lead = g.move == .sing, on = lead ? k((0.03, 0), (0.13, 1), (0.86, 1), (0.97, 0)) : k((0.2, 0), (0.3, 1), (0.86, 1), (0.97, 0))
            let sway = wave(2.5) * on
            l.tilt = 4 * sway; l.lean = 0.3 * sway; l.squint = 0.7 * on; l.smile = 0.75 * on; l.mouth = (0.32 + 0.08 * wave(5)) * on
            if !lead { let look = k((0.04, 0), (0.12, 1), (0.2, 1), (0.28, 0)); l.front = look; l.gazeX = 0.8 * toward * look; l.smile += 0.5 * look }
        case .paper, .rock:     // rock, paper, scissors: three shakes of the inner paw, and out. Paper hops for joy; rock pouts, then grins
            let ready = k((0.02, 0), (0.12, 1), (0.6, 1), (0.7, 0)), shake = shakes(0.12, 0.36, 3), out = k((0.44, 0), (0.5, 1), (0.6, 1), (0.68, 0))
            let won = g.move == .paper, after = k((0.84, 0), (0.9, 1), (0.96, 1), (1, 0))
            l.pawY = inner((2.2 + 1.1 * shake) * ready - 0.4 * out + (won ? 2.6 * hump(0.62, 0.26) : 0)); l.pawX = inner((-0.9 + 0.5 * out) * toward * ready)
            l.gazeX = 0.5 * toward * ready + 0.8 * toward * after; l.gazeY = -0.3 * k((0.42, 0), (0.5, 1), (0.6, 1), (0.66, 0)); l.head = 0.15 * shake
            l.squint = 0.25 * k((0.04, 0), (0.12, 1), (0.44, 1), (0.5, 0))
            if won {
                l.head += 0.9 * hump(0.62, 0.2); l.wide = 0.5 * k((0.58, 0), (0.62, 1), (0.68, 0)); l.smile = k((0.6, 0), (0.68, 1), (0.92, 1), (1, 0))
            } else {
                let sulk = k((0.62, 0), (0.7, 1), (0.8, 1), (0.86, 0))
                l.head -= 0.45 * sulk; l.frown = 0.5 * sulk; l.squint += 0.4 * sulk; l.tilt = 4 * toward * sulk; l.smile = after
            }
        case .bob:              // its turn in the wave: up it comes, paws and all, and back down
            let up = hump(0.04, 0.78)
            l.head = 1.2 * up; l.pawY = (1.8 * up, 1.8 * up); l.smile = up; l.squint = 0.3 * up
        case .huddle:           // leans in toward the middle with the rest of them, and holds it a moment
            let close = smooth(min(p, 1 - p) * 3) * fade, inward = max(-1, min(1, (middle - place(who)) / 7))
            l.lean = 1.5 * inward * close; l.tilt = -7 * inward * close + wave(2) * close; l.smile = ease; l.squint = 0.3 * close
        case .cheese:           // a group photo: it squeezes in toward the middle and smiles out at you, and blinks at the flash
            let close = smooth(min(p, 1 - p) * 3.5) * fade, inward = max(-1, min(1, (middle - place(who)) / 7))
            l.lean = 1.1 * inward * close; l.tilt = -5 * inward * close; l.front = close; l.gazeY = -0.2 * close; l.head = 0.2 * close
            l.smile = close; l.squint = 0.2 * close + 0.8 * k((0.56, 0), (0.6, 1), (0.66, 0))
        case .bloom:            // a to-do is done, and its sprout flowers: it beams up at it
            l.glow = k((0.08, 0), (0.28, 1), (0.74, 1), (0.96, 0)); l.fuss = 0.6 * hump(0.06, 0.3)
            l.smile = ease; l.squint = 0.3 * ease; l.head = 0.5 * bell; l.front = ease; l.gazeY = 0.6 * ease; l.gazeX = -0.35 * ease
        case .scheme:           // hatches a plan: drumming its fingertips on the ledge, a look aside, and a grin as its horns heat up
            let on = k((0.04, 0), (0.18, 1), (0.82, 1), (0.96, 0)), drum = k((0.16, 0), (0.22, 1), (0.74, 1), (0.8, 0))
            let taps = [0.24, 0.34, 0.44, 0.56, 0.66].map { pow(max(0, 1 - abs(p - $0) / 0.045), 2) }.reduce(0, +)
            l.pawY = (0.5 * drum + 0.7 * taps * drum, 0.5 * drum + 0.7 * taps * drum); l.pawX = (1.0 * drum, -1.0 * drum)
            l.head = -0.15 * on; l.front = on
            l.gazeX = 0.75 * toward * k((0.3, 0), (0.4, 1), (0.62, 1), (0.72, 0)); l.smile = 0.8 * k((0.52, 0), (0.64, 1), (0.88, 1), (1, 0))
            l.glow = k((0.22, 0), (0.6, 1), (0.86, 1), (0.97, 0))
        case .snicker:          // a cheeky snicker: eyes creased shut in a grin, a little shake of its shoulders, and its horns go red-hot
            let fit = k((0.04, 0), (0.16, 1), (0.7, 1), (0.88, 0)), shake = shakes(0.14, 0.56, 4)
            l.squint = 0.75 * fit; l.smile = fit; l.head = 0.2 * fit + 0.22 * shake; l.squash = 0.05 * shake; l.tilt = 3 * toward * fit; l.front = fit
            l.talk = 0.3 * shake * fit; l.glow = fit
        case .fork:             // up comes a pitchfork, from below the ledge: a look over, one flick, and down it goes; then a grin out at you
            let up = k((0.04, 0), (0.2, 1), (0.8, 1), (0.95, 0)), tipped = k((0.3, 0), (0.38, 1), (0.6, 1), (0.68, 0))
            let flick = pow(max(0, 1 - abs(p - 0.44) / 0.06), 2) * fade
            l.fork = up + tipped * (1 + 0.6 * flick); l.pawY = inner(1.0 * up); l.pawX = inner(0.5 * toward * tipped)
            l.gazeX = 0.85 * toward * up * (1 - k((0.62, 0), (0.72, 1))); l.lean = 0.35 * toward * tipped
            l.front = k((0.62, 0), (0.72, 1), (0.9, 1), (1, 0)); l.smile = k((0.5, 0), (0.62, 1), (0.9, 1), (1, 0)); l.glow = k((0.22, 0), (0.36, 1), (0.74, 1), (0.88, 0))
        case .howdy:            // a slow, easy nod and half a smile, as if tipping its hat to you: howdy
            let look = k((0.04, 0), (0.2, 1), (0.82, 1), (0.96, 0)), dip = hump(0.3, 0.36)
            l.front = look; l.smile = 0.6 * look; l.head = -0.45 * dip; l.tilt = 2.5 * toward * look; l.gazeY = -0.1 * look; l.fuss = -0.8 * dip
        case .chew:             // chews on its straw, miles away: it bobs up and down in the corner of its mouth as it gazes off
            let on = k((0.04, 0), (0.16, 1), (0.84, 1), (0.96, 0)), chomp = sin(p * 9 * .pi) * on
            l.fuss = chomp; l.head = 0.1 * chomp; l.gazeY = 0.2 * on; l.gazeX = -0.15 * on
        case .chuckle:          // a quiet chuckle to itself: eyes creased shut, a couple of small bobs, and its straw bobbing along
            let fit = k((0.04, 0), (0.16, 1), (0.72, 1), (0.9, 0)), heh = shakes(0.16, 0.5, 2)
            l.squint = 0.8 * fit; l.smile = fit; l.head = 0.15 * fit + 0.25 * heh; l.fuss = 0.6 * heh; l.tilt = 2 * toward * fit; l.front = fit
        case .pratfall:         // leans out too far, and slips right off the ledge: gone. Back up it comes, seeing stars; it shakes it off, and grins
            let gone = k((0.08, 0), (0.15, 1), (0.42, 1), (0.52, 0))
            l.head = k((0.02, 0), (0.08, 0.5), (0.16, -12), (0.42, -12), (0.54, 0.4), (0.62, 0)); l.lean = -0.8 * toward * k((0, 0), (0.08, 1), (0.14, 0))
            l.tilt = -9 * toward * k((0, 0), (0.08, 1), (0.14, 0)) + 7 * sin(p * 9 * .pi) * k((0.54, 0), (0.6, 1), (0.78, 1), (0.86, 0))
            l.pawY = (-5 * gone, -5 * gone); l.wide = 0.9 * k((0.02, 0), (0.06, 1), (0.12, 1), (0.15, 0))
            l.daze = k((0.5, 0), (0.55, 1), (0.78, 1), (0.84, 0)); l.smile = k((0.84, 0), (0.92, 1), (1, 0)); l.squint = 0.4 * k((0.84, 0), (0.92, 1), (1, 0))
            if hop == nil, cell.a == who || cell.b == who { l.toy = (0, -min(0, l.head) * (cell.b == nil ? 1 : 0.5) * (1 - pose["perch"]!)) }     // (the braincell stays where it was)
        case .shrug:            // a shrug: whatever. Paws up a little, head to one side, eyes half shut
            let up = k((0.08, 0), (0.26, 1), (0.6, 1), (0.82, 0))
            l.pawY = (1.4 * up, 1.4 * up); l.pawX = (-0.5 * up, 0.5 * up); l.head = 0.35 * up
            l.tilt = 5 * toward * up; l.squint = 0.55 * up; l.gazeX = -0.45 * toward * up; l.gazeY = 0.15 * up; l.front = up
        case .daydream:         // head in the clouds: one drifts by overhead, and it gazes up after it, swaying, miles away
            let up = k((0.04, 0), (0.18, 1), (0.84, 1), (0.97, 0)), along = key(Double(p), [(0.1, -1), (0.86, 1)]) * sweep[who]
            l.gazeY = 0.75 * up; l.gazeX = 0.6 * along * up; l.tilt = -3 * along * up; l.squint = 0.4 * up; l.smile = 0.7 * up
            l.fuss = 0.7 * sin(p * 4 * .pi) * up; l.head = 0.2 * up
        case .flutter:          // a butterfly comes down and settles on its sprout: it looks up at it, wide-eyed, and keeps very still till it's gone
            let up = k((0.08, 0), (0.22, 1), (0.8, 1), (0.92, 0)), still = k((0.26, 0), (0.32, 1), (0.7, 1), (0.76, 0))
            l.gazeY = 0.95 * up; l.wide = 0.5 * k((0.22, 0), (0.28, 1), (0.4, 1), (0.48, 0)) + 0.25 * still; l.front = up
            l.smile = k((0.74, 0), (0.84, 1), (0.96, 1), (1, 0)); l.head = 0.2 * up; l.gazeX = 0.5 * sweep[who] * k((0.72, 0), (0.86, 1), (0.92, 1), (1, 0))
        case .prance:           // a playful prance: two bouncy hops, tossing her mane, and a grin
            let hops = shakes(0.08, 0.6, 2), on = k((0.04, 0), (0.14, 1), (0.8, 1), (0.94, 0))
            l.head = 0.9 * hops; l.tilt = 5 * sin(p * 4 * .pi) * on; l.fuss = sin(p * 4 * .pi) * on; l.smile = on; l.squint = 0.3 * on; l.flow = 6 * key(Double(p), [(0.06, 0), (0.9, 1)])
            l.pawY = (0.8 * hops, 0.8 * hops); l.front = on
        case .magic:            // a little magic: the tip of her horn glints, and wherever the braincell is, it rises, turns a slow circle, and settles
            let glow = k((0.06, 0), (0.18, 1), (0.7, 1), (0.86, 0)), lift = k((0.14, 0), (0.32, 1), (0.7, 1), (0.88, 0))
            let turn = 2 * .pi * smooth((p - 0.3) / 0.42)
            l.glow = glow; l.toy = (0.9 * sin(turn) * lift, 1.6 * lift + 0.8 * (1 - cos(turn)) * lift); l.flow = 6 * key(Double(p), [(0.08, 0), (0.88, 1)])
            l.gazeY = 0.6 * glow; l.tilt = -2 * toward * glow; l.head = 0.25 * glow; l.smile = k((0.24, 0), (0.38, 1), (0.88, 1), (1, 0))
        case .temper:           // loses her temper: brows down, she stamps, three times, and huffs; then tosses her mane, over it
            let mad = k((0.04, 0), (0.12, 1), (0.66, 1), (0.78, 0)), stamp = [0.24, 0.38, 0.52].map { pow(max(0, 1 - abs(p - $0) / 0.06), 2) }.reduce(0, +) * fade
            l.brow = mad; l.frown = 0.95 * mad; l.squint = 0.3 * mad; l.gazeX = 0.8 * toward * mad
            l.pawY = (1.6 * mad - 1.5 * stamp, 1.6 * mad - 1.5 * stamp); l.squash = 0.35 * stamp; l.head = -0.3 * stamp
            l.fuss = shakes(0.8, 0.16, 2); l.smile = 0.5 * k((0.84, 0), (0.92, 1), (1, 0))
        case .levitate:         // a glint at the tip of her horn, and she sends the braincell over to the one beside her by magic, watching it go
            let up = k((0.04, 0), (0.16, 1), (0.84, 1), (0.96, 0))
            l.glow = k((0.08, 0), (0.2, 1), (0.6, 1), (0.72, 0)); l.tilt = -4 * toward * up; l.head = 0.3 * up; l.flow = 6 * key(Double(p), [(0.08, 0), (0.75, 1)])
            l.smile = k((0.5, 0), (0.62, 1), (0.9, 1), (1, 0)); l.squint = 0.25 * k((0.08, 0), (0.2, 1), (0.3, 1), (0.4, 0))
        case .dispel:           // she points her horn at the raincloud over the other: a glint at its tip, and the cloud is gone
            let aim = k((0.04, 0), (0.18, 1), (0.6, 1), (0.74, 0))
            l.glow = k((0.3, 0), (0.4, 1), (0.48, 1), (0.6, 0)); l.tilt = -6 * toward * aim; l.lean = 0.6 * toward * aim; l.flow = 6 * key(Double(p), [(0.2, 0), (0.7, 1)])
            l.gazeX = 0.8 * toward * aim; l.gazeY = 0.55 * aim; l.head = 0.3 * aim; l.smile = k((0.54, 0), (0.64, 1), (0.9, 1), (1, 0)); l.fuss = shakes(0.66, 0.2, 2)
        case .simmer:           // simmers, content: eyes shut, a smile and a slow sway, and its horns warm to red right down to the roots, and cool off again
            let on = k((0.04, 0), (0.2, 1), (0.8, 1), (0.95, 0)), sway = sin(p * 2 * .pi) * on
            l.squint = 0.85 * on; l.smile = 0.8 * on; l.head = 0.15 * on; l.tilt = 2.5 * sway; l.lean = 0.2 * sway
            l.glow = k((0.1, 0), (0.5, 1), (0.66, 1), (0.92, 0))
        case .loaf:             // takes it easy: up comes its pitchfork, beside it, and it leans that way on it, eyes shut, smiling; then down it goes
            let up = k((0.04, 0), (0.2, 1), (0.82, 1), (0.96, 0)), rest = k((0.18, 0), (0.32, 1), (0.72, 1), (0.84, 0))
            l.fork = up; l.pawY = inner(0.6 * up)
            l.lean = 0.45 * toward * rest; l.tilt = -4 * toward * rest; l.squint = 0.85 * rest; l.smile = 0.75 * rest; l.head = -0.15 * rest
            l.gazeX = 0.5 * toward * k((0.04, 0), (0.14, 1), (0.22, 1), (0.3, 0))
        case .siesta:           // forty winks: its head dips, eyes shut, and it dozes a while, breathing slow, its straw drooping; one eye opens to
                                // check on things, and shuts again; and it comes to, with a slow smile
            let off = k((0.04, 0), (0.16, 1), (0.84, 1), (0.92, 0)), peek = k((0.48, 0), (0.52, 1), (0.62, 1), (0.66, 0)), breath = sin(p * 4 * .pi) * off
            l.squint = off * (1 - peek); l.wink = -toward * peek; l.gazeX = 0.5 * toward * peek
            l.head = -0.4 * off + 0.1 * breath; l.squash = 0.08 * off; l.fuss = 2.2 * off + 0.3 * breath
            l.smile = 0.4 * off * (1 - peek) + k((0.86, 0), (0.92, 1), (1, 0))
        case .bask:             // basks in the sun: face up, eyes shut, smiling, and its leaves spread wide to soak it in, swaying a little
            let up = k((0.04, 0), (0.22, 1), (0.82, 1), (0.96, 0)), sway = sin(p * 2 * .pi) * up
            l.gazeY = 0.55 * up; l.squint = 0.9 * up; l.smile = 0.85 * up; l.head = 0.3 * up; l.front = up
            l.spread = up; l.fuss = 0.35 * sway; l.tilt = 2 * sway
        case .preen:            // tosses her mane, pleased with herself: chin up, eyes shut, a little smile, and a toss
            let up = k((0.04, 0), (0.18, 1), (0.8, 1), (0.95, 0)), toss = hump(0.3, 0.3)
            l.head = 0.3 * up; l.gazeY = 0.2 * up; l.squint = 0.8 * up; l.smile = 0.8 * up; l.front = up
            l.tilt = -3 * toward * up + 4 * toward * toss; l.fuss = 1.2 * toss
        case .stargaze:         // gazes up at the sky, dreamy, and makes a wish: eyes shut a moment, a glint at the tip of her horn, and her rainbow flows up it
            let up = k((0.04, 0), (0.2, 1), (0.84, 1), (0.96, 0)), wish = k((0.42, 0), (0.5, 1), (0.66, 1), (0.74, 0))
            l.gazeY = 0.75 * up; l.gazeX = 0.3 * sin(p * 2 * .pi) * up * (1 - wish); l.head = 0.25 * up; l.front = up; l.smile = 0.6 * up + 0.3 * wish
            l.squint = 0.85 * wish; l.glow = wish; l.flow = 6 * key(Double(p), [(0.44, 0), (0.86, 1)])
        case .tsk:              // shakes its head, slowly, at the state of things: eyes shut, brow down. Tsk, tsk
            let on = k((0.06, 0), (0.2, 1), (0.8, 1), (0.94, 0)), shake = sin(4 * .pi * max(0, min(1, (p - 0.2) / 0.6))) * on
            l.squint = 0.8 * on; l.frown = 0.5 * on; l.tilt = 3 * shake; l.lean = 0.3 * shake; l.gazeX = 0.45 * shake; l.head = -0.2 * on
        case .mutter:           // mutters something to itself, under its breath, with a look off to one side; and a nod: so there
            let on = k((0.04, 0), (0.16, 1), (0.84, 1), (0.96, 0)), saying = k((0.16, 0), (0.2, 1), (0.72, 1), (0.78, 0))
            let words = pow(abs(sin(p * 13 * .pi)), 1.4) * (0.6 + 0.4 * abs(sin(p * 4 * .pi)))
            l.talk = saying * (0.15 + 0.35 * words); l.gazeX = -0.6 * toward * on; l.gazeY = -0.3 * on; l.frown = 0.35 * on
            l.head = 0.1 * saying * sin(p * 7 * .pi) - 0.35 * hump(0.8, 0.16)
        case .harrumph:         // harrumph: a sharp huff, brow down hard, and a puff of steam either side; then back to glowering
            let huff = k((0.16, 0), (0.28, 1), (0.44, 1), (0.62, 0)), snort = pow(max(0, 1 - abs(p - 0.3) / 0.06), 2) * fade
            l.frown = 0.6 * huff; l.squint = 0.55 * huff; l.head = 0.35 * huff - 0.45 * snort; l.squash = 0.2 * snort; l.front = huff
        case .roll:             // rolls its eyes: up, across, and down, with a tilt of the head. Ugh
            let up = k((0.08, 0), (0.2, 1), (0.66, 1), (0.8, 0)), across = key(Double(p), [(0.18, -0.8), (0.64, 0.8)]) * toward
            l.gazeY = 0.9 * up; l.gazeX = across * up; l.squint = 0.25 * up; l.tilt = -3 * across * up; l.front = up
            l.head = -0.25 * k((0.66, 0), (0.76, 1), (0.88, 1), (1, 0))
        case .glare:            // turns, slowly, and glares at whoever it was, brow down as far as it goes; holds it; and looks away
            let at = k((0.06, 0), (0.24, 1), (0.8, 1), (0.94, 0))
            l.gazeX = 0.9 * toward * at; l.gazeY = (0.5 * upward - 0.1) * at; l.frown = at; l.squint = 0.45 * at; l.tilt = -2 * toward * at; l.head = -0.2 * at
        case .cursed:           // a raincloud, all its own: it looks up at it, and slumps, glum, till it passes
            let up = k((0.1, 0), (0.2, 1), (0.34, 1), (0.42, 0)), glum = k((0.34, 0), (0.46, 1), (0.86, 1), (0.98, 0))
            l.gazeY = 0.85 * up - 0.3 * glum; l.wide = 0.5 * up; l.head = -0.6 * glum; l.squint = 0.45 * glum; l.frown = 0.4 * glum; l.front = glum
        case .chat, .reply:     // a word between them: one says something, the other nods along, and answers; then a smile
            let first = g.move == .chat, turn = k((0.02, 0), (0.12, 1), (0.88, 1), (0.98, 0))
            let saying = first ? k((0.1, 0), (0.13, 1), (0.44, 1), (0.47, 0)) : k((0.53, 0), (0.56, 1), (0.85, 1), (0.88, 0))
            let theirs: (Double, Double) = first ? (0.53, 0.85) : (0.1, 0.44)
            let words = pow(abs(sin(p * 21 * .pi + (first ? 0 : 0.8))), 1.4) * (0.6 + 0.4 * abs(sin(p * 5 * .pi)))
            l.talk = saying * (0.22 + 0.78 * words); l.head = 0.12 * saying * sin(p * 9 * .pi) - 0.28 * (hump(CGFloat(theirs.0) + 0.08, 0.1) + hump(CGFloat(theirs.0) + 0.2, 0.1))
            l.gazeX = 0.85 * toward * turn; l.gazeY = (0.55 * upward - 0.1) * turn; l.lean = 0.35 * toward * turn; l.tilt = -2 * toward * turn
            l.smile = 0.45 * k((theirs.0 + 0.1, 0), (theirs.0 + 0.16, 1), (theirs.1, 1), (theirs.1 + 0.04, 0)) + 0.8 * k((0.88, 0), (0.93, 1), (1, 0))
            l.wide = 0.3 * saying
        case .bunny:            // nothing on its head: it puts its paws up there for ears, and wiggles them at you
            let up = k((0.04, 0), (0.2, 1), (0.76, 1), (0.92, 0)), flop = sin(p * 9 * .pi) * k((0.24, 0), (0.3, 1), (0.66, 1), (0.72, 0)), b = body(who)
            l.pawY = ((b.top - 0.1 + 0.5 * flop) * up, (b.top - 0.1 - 0.5 * flop) * up); l.pawX = ((b.paw - 2.7) * up, (2.7 - b.paw) * up)
            l.front = k((0.1, 0), (0.22, 1), (0.84, 1), (0.96, 0)); l.smile = k((0.2, 0), (0.32, 1), (0.88, 1), (1, 0)); l.squint = 0.35 * up
            l.head = 0.2 * shakes(0.76, 0.18, 2)
            if cell.has(who), hop == nil { l.toy = (0, 1.3 * up) }
        case .ship:             // its Claude has pushed: a crouch, and up it springs with its paws in the air (and the braincell with it)
            let crouch = k((0.02, 0), (0.14, 1), (0.22, 0)), up = k((0.16, 0), (0.3, 1), (0.7, 1), (0.88, 0)), land = k((0.84, 0), (0.9, 1), (1, 0))
            let jig = shakes(0.32, 0.36, 3)
            l.squash = 0.45 * crouch + 0.35 * land; l.head = 1.5 * up - 0.4 * crouch + 0.3 * jig
            l.pawY = ((4.4 + 0.5 * jig) * up, (4.4 + 0.5 * jig) * up); l.pawX = (-0.9 * up, 0.9 * up)
            l.smile = up; l.squint = 0.5 * up; l.front = up; l.gazeY = 0.3 * up
            if cell.has(who), hop == nil { l.toy = (0, 3.6 * k((0.18, 0), (0.34, 1), (0.62, 1), (0.8, 0))) }
        case .blown:            // the big one sneezes on it: blown back, eyes screwed shut; it shakes it off, and gives the big one a look
            let away: CGFloat = place(who) >= place(2) ? 1 : -1, blow = k((0.03, 0), (0.09, 1), (0.32, 1), (0.5, 0))
            let wobble = p > 0.5 && p < 0.68 ? sin(.pi * 6 * (p - 0.5) / 0.18) * fade : 0, look = k((0.66, 0), (0.74, 1), (0.92, 1), (1, 0))
            l.lean = 1.4 * away * blow; l.tilt = -11 * away * blow + 4 * wobble; l.squint = 0.9 * blow; l.head = -0.4 * blow
            l.gazeX = -0.85 * away * look; l.gazeY = 0.3 * look; l.frown = 0.55 * k((0.7, 0), (0.78, 1), (0.9, 1), (0.97, 0))
        case .marvel:           // fireworks: it looks up, eyes wide, following them, and smiles
            let up = k((0.03, 0), (0.12, 1), (0.88, 1), (0.98, 0))
            l.front = up; l.gazeY = 0.8 * up; l.gazeX = 0.5 * sin(p * 3 * .pi + CGFloat(who)) * up; l.head = 0.35 * up
            l.wide = 0.6 * k((0.06, 0), (0.12, 1), (0.5, 1), (0.6, 0)); l.smile = k((0.4, 0), (0.55, 1), (0.9, 1), (1, 0))
            l.mouth = 0.25 * k((0.08, 0), (0.14, 1), (0.3, 1), (0.38, 0))
        case .nod, .squabble:
            break
        }
        if [.slump, .prop].contains(g.move), cell.has(who), hop == nil {      // a braincell over its head goes with it
            l.toy = (l.lean - (body(who).top + 3.1) * sin(l.tilt * .pi / 180), 0)
        }
        if behind.contains(who) { l.head += 0.12 * max(l.pawY.0, l.pawY.1) }     // on tiptoe, its paws are out of sight: it bobs along with them
        return l
    }

    /// The big one's version of everything: slower, smaller in its movements for its size, and with a
    /// straight face. Its paws are mostly hidden behind the little ones, so it acts with its head and eyes.
    private func heavy(_ g: Gesture, at now: CFTimeInterval, from rest: Limbs) -> Limbs {
        var l = rest
        func smooth(_ x: CGFloat) -> CGFloat { let c = max(0, min(1, x)); return c * c * (3 - 2 * c) }
        let p = CGFloat(min(1, max(0, (now - g.start) / g.length)))
        let fade = CGFloat(g.cut.map { max(0, 1 - (now - $0) / easing(2)) } ?? 1)
        let ease = smooth(min(p, 1 - p) * 3) * fade                             // a longer glide in and out than the little ones'
        let bell = pow(sin(.pi * p), 2) * fade
        let aim: CGFloat = g.aim >= 0 && g.aim != 2 ? (place(g.aim) < place(2) ? -1 : 1) : 0     // toward the little one it's turned to
        let little = (0..<Twins.seats).filter { $0 != 2 && here[$0] }
        let side: CGFloat = little.filter { place($0) > place(2) }.count > little.filter { place($0) < place(2) }.count ? -1 : 1     // the side with room to lean out on
        func wave(_ cycles: CGFloat) -> CGFloat { sin(p * cycles * 2 * .pi) }
        func k(_ frames: (Double, CGFloat)...) -> CGFloat { key(Double(p), frames) * fade }
        switch g.move {
        case .act(.think):      // stares into the middle distance, brow furrowed, chin down a little
            l.frown = 0.3 + 0.55 * ease; l.squint = 0.3 * ease; l.gazeY = 0.3 * ease; l.gazeX = -0.3 * ease; l.head = -0.35 * ease
        case .act(.read):       // reads one long line, slowly
            l.gazeX = (2 * smooth(p / 0.85) - 1) * 0.75 * ease; l.gazeY = -0.3 * ease; l.frown = 0.25 * ease
        case .act(.write):      // two heavy taps, and its head nods with each
            let beat = p * 2, tap = pow(sin(.pi * beat.truncatingRemainder(dividingBy: 1)), 2) * ease
            l.pawY = Int(beat) % 2 == 0 ? (1.6 * tap, 0) : (0, 1.6 * tap); l.head = -0.35 * tap; l.gazeY = -0.35 * ease; l.frown = 0.3 * ease
        case .act(.run):        // leans in and narrows its eyes
            l.squint = 0.45 * ease; l.gazeY = -0.3 * ease; l.head = -0.45 * ease; l.frown = 0.3 * ease
        case .act(.web):        // looks all around, once, slowly
            l.gazeX = wave(1) * 0.8 * ease; l.gazeY = cos(p * 2 * .pi) * 0.35 * ease
        case .act(.plan):       // tilts its head one way, then the other
            l.tilt = wave(1) * 3.5 * ease; l.gazeY = 0.35 * ease; l.frown = 0.35 * ease
        case .act(.team):       // conducts, slowly, both paws raised high over the little ones
            l.pawY = (5.6 * ease, 5.6 * ease); l.pawX = ((wave(1) * 0.6 - 1.2) * ease, (1.2 - wave(1) * 0.6) * ease); l.head = 0.3 * ease
        case .act(.wait):       // leans out, lifts a paw high over the little ones, and waves it, once
            l.tilt = 3 * side * ease; l.gazeY = -0.3 * ease
            if side > 0 { l.pawY.1 = 5.8 * ease; l.pawX.1 = (1 + wave(1.5) * 0.6) * ease } else { l.pawY.0 = 5.8 * ease; l.pawX.0 = (wave(1.5) * 0.6 - 1) * ease }
        case .act(.tidy):       // squeezes itself down
            l.squash = 0.8 * bell; l.squint = 0.5 * bell
        case .catchIt:          // the braincell lands on its head: it gives a little
            l.head = -0.5 * bell
        case .glad:             // a to-do item is done: a small smile, and a nod
            l.smile = 0.7 * ease; l.head = -0.45 * bell
        case .toss, .nod:       // a slow nod toward one of them: hello, or the braincell sent down its way
            l.head = -0.7 * bell; l.squint = 0.2 * bell; l.gazeX = 0.6 * aim * ease; l.tilt = 2.5 * aim * bell
        case .bob:              // its turn in the wave: slow, and not very high, but it does it
            let up = pow(sin(.pi * p), 2) * fade
            l.head = 0.8 * up; l.pawY = (2.4 * up, 2.4 * up); l.smile = 0.6 * up
        case .huddle:           // the others lean in to it: it dips its head, and very nearly beams
            let inward = max(-1, min(1, (middle - place(2)) / 7))
            l.lean = 0.6 * inward * ease; l.head = -0.3 * bell; l.smile = 0.7 * ease; l.squint = 0.3 * ease
        case .pat:              // reaches a big paw over to the little one in front of it, and pats it on the head, twice
            l.pat = (k((0.04, 0), (0.24, 1), (0.7, 1), (0.86, 0)), k((0, 0), (0.18, 1), (0.78, 1), (0.95, 0)))
            l.tap = key(Double(p), [(0.24, 1.4), (0.36, 0), (0.45, 0.9), (0.54, 0), (0.68, 1.4)])
            l.gazeX = 0.6 * aim * ease; l.gazeY = -0.35 * ease; l.smile = 0.5 * ease
        case .greet, .peek, .bye, .lookUp:      // a look over at one of them
            l.gazeX = 0.8 * aim * ease; l.gazeY = (g.move == .peek ? -0.4 : g.move == .bye ? -0.3 : 0) * ease; l.head = 0.25 * bell
            if g.move == .peek { l.lean = 0.5 * aim * ease }
        case .yawn:             // an enormous, slow yawn
            let wide = smooth(min(p, 1 - p) * 3) * fade
            l.mouth = wide; l.squint = wide; l.head = 0.4 * wide
        case .stretch:          // stretches, all of it, paws up high
            l.pawY = (5.8 * ease, 5.8 * ease); l.pawX = (-1.5 * ease, 1.5 * ease); l.head = 0.6 * ease; l.smile = 0.6 * ease
        case .grab:             // reaches up from behind and takes the braincell, as the little ones do
            l.reach = p < 0.5 ? (smooth((p - 0.08) / 0.24) * fade, smooth(p / 0.24) * fade)
                              : ((1 - smooth((p - 0.72) / 0.2)) * fade, (1 - smooth((p - 0.78) / 0.22)) * fade)
        case .admire:           // takes the braincell in a paw, turns it to the light, and very nearly smiles
            l.toy = (6.5 * ease, -3.4 * ease * ease); l.pawY.1 = 4.6 * ease; l.pawX.1 = -0.4 * ease
            l.gazeX = 0.8 * ease; l.tilt = -3 * ease; l.smile = 0.6 * smooth((p - 0.4) / 0.2) * ease
        case .header:           // keeps the braincell up with its head, twice: it's heavy going
            let fall: CGFloat = p < 0.2 ? pow(p / 0.2, 2) : p > 0.85 ? pow((1 - p) / 0.15, 2) : 1
            let bounce = p > 0.2 && p < 0.85 ? abs(sin(.pi * (p - 0.2) / 0.325)) : 0
            let knock = [0.2, 0.525, 0.85].map { pow(max(0, 1 - abs(p - $0) / 0.07), 2) }.reduce(0, +)
            l.toy = (0, (3.0 * bounce - 1.2 * fall) * fade); l.head = -0.6 * knock * fade; l.gazeY = 0.5 * ease
        case .seek:             // looks one way, then the other, for the little ones, and sighs
            let look = key(Double(p), [(0, 0), (0.18, 1), (0.38, 1), (0.58, -1), (0.78, -1), (0.92, 0)]) * fade
            let sigh = pow(sin(.pi * max(0, min(1, (p - 0.8) / 0.2))), 2) * fade
            l.gazeX = 0.9 * look; l.lean = 0.8 * look; l.tilt = -2.5 * look; l.head = 0.5 * abs(look) - 0.5 * sigh; l.squint = 0.5 * sigh
        case .hum:              // a low hum, eyes shut, swaying ever so slightly
            l.tilt = wave(1.5) * 2.5 * ease; l.squint = 0.7 * ease; l.smile = 0.4 * ease; l.frown = 0.15 * ease
        case .scratch:          // scratches the top of its head, one paw over the little ones, mulling it over
            let rub = wave(4) * 0.4 * ease
            if side > 0 { l.pawY.1 = 8.2 * ease; l.pawX.1 = (rub - 6.0) * ease } else { l.pawY.0 = 8.2 * ease; l.pawX.0 = (6.0 + rub) * ease }
            l.gazeY = 0.4 * ease; l.frown = 0.5 * ease; l.tilt = 2 * side * ease
        case .hop:              // not one for hopping: it shifts its weight, and settles back down with a thud
            let lift = pow(sin(.pi * max(0, min(1, p / 0.6))), 2), thud = pow(max(0, 1 - abs(p - 0.68) / 0.12), 2)
            l.head = 0.5 * lift * fade; l.squash = 0.5 * thud * fade; l.squint = 0.3 * thud * fade
        case .sneeze:           // one enormous, slow sneeze
            let build = smooth(p / 0.6) * (1 - smooth((p - 0.61) / 0.06)), snap = pow(max(0, 1 - abs(p - 0.68) / 0.07), 1.5)
            l.head = (0.6 * build - 0.9 * snap) * fade; l.gazeY = 0.5 * build * fade; l.squint = (0.7 * build + snap) * fade
            l.mouth = 0.6 * build * fade; l.squash = 0.6 * snap * fade; l.frown = 0.3 * smooth((p - 0.72) / 0.1) * fade
        case .hiccup:           // one big hiccup, which it doesn't find funny
            let hic = pow(max(0, 1 - abs(p - 0.42) / 0.05), 2) * fade, after = k((0.48, 0), (0.58, 1), (0.88, 1), (1, 0))
            l.head = 0.7 * hic; l.wide = 0.5 * hic; l.frown += 0.45 * after; l.squint = 0.25 * after
        case .slowBlink:        // looks out at you, and gives you one slow, solemn blink
            let look = k((0, 0), (0.18, 1), (0.84, 1), (1, 0))
            l.front = look; l.gazeY = -0.3 * look; l.squint = k((0.36, 0), (0.5, 1), (0.6, 1), (0.76, 0)); l.smile = 0.3 * k((0.6, 0), (0.72, 1), (0.88, 1), (1, 0))
        case .peer:             // looks down at your screen, over the little ones, and frowns at what it sees
            let down = k((0.04, 0), (0.2, 1), (0.76, 1), (0.92, 0))
            l.front = down; l.gazeY = -0.9 * down; l.head = -0.4 * down; l.frown += 0.5 * k((0.3, 0), (0.42, 1), (0.76, 1), (0.9, 0)); l.squint = 0.3 * down
        case .doze:             // nods off, catches itself, and looks as if it never did
            l.head = k((0.04, 0), (0.46, -1.1), (0.52, 0.35), (0.62, 0))
            l.squint = k((0.02, 0), (0.42, 0.9), (0.48, 0.9), (0.52, 0)); l.wide = 0.4 * k((0.48, 0), (0.52, 1), (0.64, 0))
            l.frown += 0.4 * k((0.55, 0), (0.65, 1), (0.9, 1), (1, 0))
        case .giggle:           // a low chuckle, to itself
            let fit = k((0.06, 0), (0.2, 1), (0.7, 1), (0.88, 0)), shake = (p > 0.18 && p < 0.72 ? pow(sin(.pi * 3 * (p - 0.18) / 0.54), 2) : 0) * fade
            l.squint = 0.55 * fit; l.smile = 0.5 * fit; l.head = 0.25 * shake; l.squash = 0.08 * shake
        case .eureka:           // mulls it over, brow furrowed... and has it: the braincell lights up, and a slow nod
            let mull = k((0.02, 0), (0.14, 1), (0.38, 1), (0.44, 0))
            l.frown += 0.4 * mull; l.squint = 0.3 * mull; l.gazeY = 0.35 * mull + 0.4 * k((0.4, 0), (0.46, 1), (0.6, 1), (0.68, 0))
            l.head = k((0.4, 0), (0.46, 0.45), (0.56, 0.1), (0.66, -0.4), (0.78, 0)); l.wide = 0.5 * k((0.4, 0), (0.46, 1), (0.56, 1), (0.62, 0))
            l.shine = pow(sin(.pi * max(0, min(1, (p - 0.42) / 0.34))), 2) * fade; l.smile = 0.5 * k((0.62, 0), (0.72, 1), (0.9, 1), (1, 0))
        case .sigh:             // a long, slow sigh: up, and out, and it sinks a little
            l.head = k((0.04, 0), (0.36, 0.45), (0.52, -0.25), (0.8, -0.25), (0.98, 0)); l.squint = 0.6 * k((0.38, 0), (0.52, 1), (0.8, 1), (0.95, 0))
            l.squash = 0.2 * k((0.4, 0), (0.52, 1), (0.8, 1), (0.95, 0)); l.mouth = 0.45 * k((0.36, 0), (0.42, 1), (0.52, 1), (0.58, 0))
        case .snore:            // sound asleep: a long breath in, and a snore that rattles it
            l.head = 0.6 * k((0.05, 0), (0.38, 1), (0.44, 1), (0.5, -0.3), (0.64, 0)); l.squash = 0.3 * k((0.43, 0), (0.47, 1), (0.6, 0))
            l.mouth = 0.4 * k((0.36, 0), (0.42, 1), (0.48, 1), (0.54, 0))
        case .ship:             // its Claude has pushed: it hauls both paws up high, and very nearly grins
            l.pawY = (5.8 * ease, 5.8 * ease); l.pawX = (-1.4 * ease, 1.4 * ease); l.head = 0.6 * ease; l.smile = 0.8 * ease; l.squint = 0.3 * ease; l.front = ease
        case .marvel:           // fireworks: it looks up, eyes wide, and lets itself smile
            let up = k((0.03, 0), (0.14, 1), (0.88, 1), (0.98, 0))
            l.front = up; l.gazeY = 0.6 * up; l.gazeX = 0.35 * sin(p * 2 * .pi) * up; l.wide = 0.4 * k((0.06, 0), (0.14, 1), (0.5, 1), (0.6, 0))
            l.smile = 0.6 * k((0.45, 0), (0.6, 1), (0.9, 1), (1, 0))
        case .harrumph:         // harrumph: a deep huff, its brow right down, and steam
            let huff = k((0.16, 0), (0.3, 1), (0.46, 1), (0.64, 0)), snort = pow(max(0, 1 - abs(p - 0.32) / 0.07), 2) * fade
            l.frown = 0.35 + 0.65 * huff; l.squint = 0.5 * huff; l.head = 0.3 * huff - 0.5 * snort; l.squash = 0.25 * snort; l.front = huff
        case .roll:             // a long, slow roll of its eyes
            let up = k((0.08, 0), (0.2, 1), (0.66, 1), (0.8, 0)), across = key(Double(p), [(0.18, -0.7), (0.64, 0.7)]) * (aim == 0 ? side : aim)
            l.gazeY = 0.8 * up; l.gazeX = across * up; l.squint = 0.25 * up; l.tilt = -2 * across * up; l.front = up
        case .glare:            // a long, slow glare down at whoever it was
            let at = k((0.06, 0), (0.24, 1), (0.8, 1), (0.94, 0))
            l.gazeX = 0.85 * aim * at; l.gazeY = -0.35 * at; l.frown = 0.35 + 0.65 * at; l.squint = 0.4 * at; l.head = -0.3 * at
        case .cursed:           // a raincloud of its own, naturally: a look up at it, and it sinks, glowering
            let up = k((0.1, 0), (0.2, 1), (0.34, 1), (0.42, 0)), glum = k((0.34, 0), (0.46, 1), (0.86, 1), (0.98, 0))
            l.gazeY = 0.75 * up - 0.25 * glum; l.head = -0.7 * glum; l.squint = 0.35 * glum; l.frown = 0.35 + 0.6 * glum; l.front = glum
        case .tsk:              // shakes its head, slowly, at the state of things, eyes shut. Tsk, tsk
            let on = k((0.06, 0), (0.2, 1), (0.8, 1), (0.94, 0)), shake = sin(4 * .pi * max(0, min(1, (p - 0.2) / 0.6))) * on
            l.squint = 0.75 * on; l.frown = 0.35 + 0.45 * on; l.tilt = 2 * shake; l.lean = 0.2 * shake; l.gazeX = 0.4 * shake; l.head = -0.25 * on
        case .mutter:           // mutters something to itself, under its breath, with a look off to one side; and a nod: so there
            let on = k((0.04, 0), (0.16, 1), (0.84, 1), (0.96, 0)), saying = k((0.16, 0), (0.2, 1), (0.72, 1), (0.78, 0))
            let words = pow(abs(sin(p * 13 * .pi)), 1.4) * (0.6 + 0.4 * abs(sin(p * 4 * .pi)))
            l.talk = saying * (0.18 + 0.4 * words); l.gazeX = -0.5 * side * on; l.gazeY = -0.25 * on; l.frown = 0.35 + 0.3 * on
            l.head = 0.08 * saying * sin(p * 7 * .pi) - 0.3 * k((0.8, 0), (0.86, 1), (0.93, 0))
        case .chat, .reply:     // a few gruff words with the little one in front of it, and a nod at its answer
            let first = g.move == .chat, turn = k((0.02, 0), (0.12, 1), (0.88, 1), (0.98, 0))
            let saying = first ? k((0.1, 0), (0.13, 1), (0.44, 1), (0.47, 0)) : k((0.53, 0), (0.56, 1), (0.85, 1), (0.88, 0))
            let nods: CGFloat = first ? 0.6 : 0.18, words = pow(abs(sin(p * 15 * .pi)), 1.4)
            l.talk = saying * (0.2 + 0.6 * words); l.gazeX = 0.8 * aim * turn; l.gazeY = -0.35 * turn
            l.head = -0.3 * (pow(sin(.pi * max(0, min(1, (p - nods) / 0.12))), 2) + pow(sin(.pi * max(0, min(1, (p - nods - 0.14) / 0.12))), 2)) * fade
            l.frown = 0.35 + 0.25 * saying
        case .cheese:           // a group photo: it leans in, stands tall, and smiles (a little)
            let inward = max(-1, min(1, (middle - place(2)) / 7))
            l.lean = 0.4 * inward * ease; l.front = ease; l.smile = 0.7 * ease; l.head = 0.25 * ease; l.gazeY = -0.2 * ease
            l.squint = 0.6 * k((0.56, 0), (0.6, 1), (0.66, 0))
        case .bump, .five, .hug, .juggle, .squabble, .whisper, .hear, .poke, .poked, .copycat, .glance, .patted, .stare, .blinks, .duck, .startle,
             .watch, .clap, .show, .ooh, .volley, .returnIt, .tip, .blow, .offer, .take, .nudge, .beckon, .fumble, .thanks,
             .whistle, .polish, .balance, .stroke, .prod, .catchZ, .aww, .ears, .prop, .dream, .jostled, .slump,
             .bashful, .wink, .tickle, .squirm, .jinx, .brainwave, .sing, .join, .paper, .rock, .huff, .cheer,
             .bloom, .bunny, .blown, .scheme, .snicker, .fork, .simmer, .loaf, .howdy, .chuckle, .pratfall, .chew, .siesta, .shrug, .daydream, .flutter, .bask,
             .prance, .magic, .temper, .levitate, .dispel, .preen, .stargaze:
            break       // just the little ones
        }
        return l
    }

    /// Whoever's watching the squabble (the big one, or any other little one): unimpressed, then resigned, then
    /// impressed in spite of itself.
    private func onlooker(_ who: Int, _ t: Double, _ s: Scene) -> Limbs {
        var l = Limbs()
        func k(_ frames: (Double, CGFloat)...) -> CGFloat { key(t, frames) }
        func beat(_ at: Double, _ length: Double) -> CGFloat {
            let u = (t - at) / length
            return u > 0 && u < 1 ? pow(sin(.pi * CGFloat(u)), 2) : 0
        }
        let towardA = facing(who, s.owner), towardB = facing(who, s.taker), little: CGFloat = who == 2 ? 1 : 0.7
        l.frown = little * k((1.0, 0), (1.6, 0.4), (3.3, 0.5), (5.3, 0.8), (5.6, 0), (9.6, 0), (10.0, 0.5), (11.4, 0.5), (11.8, 0))
        l.gazeY = k((5.5, 0), (6.1, 0.7), (7.4, 0.7), (8.1, 0))                             // watches it go, and keeps looking a while
        l.wide = k((5.4, 0), (5.7, 0.5), (6.6, 0.5), (7.2, 0)) + k((19.85, 0), (20.15, 0.7), (20.9, 0.7), (21.3, 0))
        l.squint = beat(7.2, 0.6) + 0.5 * k((9.6, 0), (10.0, 1), (11.4, 1), (11.8, 0))     // a slow blink; at the panic, eyes half shut
        l.head = -0.6 * k((9.6, 0), (10.1, 1), (11.3, 1), (11.8, 0)) - 0.7 * beat(16.85, 0.9)   // a sigh, and a nod when the halves meet
        l.gazeX = 0.6 * (towardB * k((12.4, 0), (12.7, 1), (13.9, 1), (14.2, 0)) + towardA * k((15.0, 0), (15.3, 1), (15.9, 1), (16.2, 0))
                         + towardB * k((19.2, 0), (19.4, 1), (19.8, 1), (20.0, 0)))
        l.smile = 0.5 * k((16.9, 0), (17.3, 1), (18.2, 1), (18.6, 0)) + 0.4 * k((20.2, 0), (20.5, 1), (21.0, 1), (21.4, 0))
        return l
    }

    // MARK: The squabble

    /// Every few months, the little one beside the one with the braincell helps itself, and it gets out of
    /// hand. It's all here as keyframes, in seconds from the start: A is whose braincell it was, B the one
    /// who took it. Anyone else who's up looks on.
    private struct Scene { let start: CFTimeInterval, owner: Int, taker: Int; var cue = 0 }
    private var scene: Scene?
    static let squabbleLength = 22.0
    var absorbed: Bool { scene != nil }

    /// Starts it, if two little ones side by side in front are up with nothing else going on, one of them with the braincell.
    @discardableResult func squabble() -> Bool {
        let a = cell.a
        guard scene == nil, cell.b == nil, a != 2, here[a], !behind.contains(a), let b = nearest(a, sameRow: true), free(a), free(b),
              hop == nil, tweens.isEmpty, pose["perch"]! == 0 else { return false }
        let watchers = (0..<Twins.seats).filter { $0 != a && $0 != b && here[$0] && awake[$0] }
        guard watchers.allSatisfy({ free($0) }) else { return false }
        scene = Scene(start: now, owner: a, taker: b)
        queued = Array(repeating: nil, count: Twins.seats)
        for who in [a, b] + watchers { gesture[who] = Gesture(move: .squabble, start: now, length: Twins.squabbleLength, cut: nil, aim: who == a ? b : a) }
        log("twins: squabble")
        run()
        return true
    }

    private func quarrel(_ who: Int, _ t: Double, _ s: Scene) -> Limbs {
        var l = Limbs()
        let a = who == s.owner, toward = facing(who, a ? s.taker : s.owner)
        func k(_ frames: (Double, CGFloat)...) -> CGFloat { key(t, frames) }
        func beat(_ at: Double, _ length: Double) -> CGFloat {      // one smooth pulse
            let u = (t - at) / length
            return u > 0 && u < 1 ? pow(sin(.pi * CGFloat(u)), 2) : 0
        }
        var gaze: CGFloat = 0, paw: CGFloat = 0     // toward the other one: its eyes, and its inner paw

        // B eyes the braincell and helps itself. A takes it back, B hangs on, and they pull.
        let hold = a ? k((2.5, 0), (2.8, 1), (5.4, 1), (5.62, 0))
                     : k((0.7, 0), (1.05, 1), (1.7, 1), (2.0, 0), (2.85, 0), (3.15, 1), (5.4, 1), (5.62, 0))
        let strain = k((3.3, 0), (3.8, 0.4), (5.3, 1), (5.45, 1.5), (6.1, 0))       // leaning back on it, and thrown back when it goes
        l.reach = (hold, hold); l.grip = k((3.1, 0), (3.5, 1))
        l.lean = -1.7 * toward * strain; l.tilt = 8 * toward * strain
        l.squint = 0.5 * k((3.4, 0), (3.8, 1), (5.35, 1), (5.45, 0))
        l.frown = a ? k((1.9, 0), (2.3, 1), (5.4, 1), (5.6, 0)) : k((2.9, 0), (3.2, 1), (5.4, 1), (5.6, 0))
        if a {
            l.head = 0.5 * beat(1.9, 0.8)
        } else {
            let sly = k((0.1, 0), (0.5, 1), (0.9, 1), (1.3, 0))
            l.squint += 0.4 * sly; l.lean += 0.6 * toward * sly
            l.smile = k((1.6, 0), (1.8, 1), (2.4, 1), (2.6, 0))
        }

        // It shoots off the top of the screen. They watch it go, blink, and without a braincell their minds wander.
        let came = a ? 8.4 : 8.85                   // A comes round first, and gives B a nudge
        let blank = k((7.2, 0), (7.9, 1), (came, 1), (came + 0.15, 0))
        l.gazeY = k((5.4, 0), (5.6, 1), (7.2, 1), (7.9, 0.2), (came, 0.2), (came + 0.1, 0))
        l.head += 0.6 * k((5.5, 0), (5.9, 1), (7.2, 1), (7.7, 0))
        l.squint += beat(6.3, 0.2) + beat(6.68, 0.2) + 0.3 * blank
        l.derp = blank; l.tilt += (a ? 6 : -5) * toward * blank
        gaze = k((5.6, 0), (5.9, 0.3), (7.2, 0.3), (7.6, 0))
        if a {
            l.gazeX = sin((t - 8.4) * 8 * .pi) * 0.7 * beat(8.4, 0.5)
            gaze += k((8.6, 0), (8.75, 0.8), (9.0, 0.8), (9.1, 0)); paw = 0.62 * beat(8.7, 0.35)
        } else {
            l.tilt += 3 * sin((t - 8.85) * 6 * .pi) * beat(8.85, 0.6)
        }

        // Panic: they look everywhere, one over the top while the other ducks under the ledge. Then it's the other one's fault.
        let panic = k((9.0, 0), (9.2, 1), (11.0, 1), (11.2, 0)), blame = k((11.1, 0), (11.3, 1), (12.3, 1), (12.6, 0))
        l.gazeX += sin((t - 9.0) * 3.4 * .pi + (a ? 0 : 2)) * panic
        let over = a ? k((9.4, 0), (9.7, 1), (10.2, 1), (10.4, 0)) : k((10.4, 0), (10.7, 1), (11.0, 1), (11.2, 0))
        let under = a ? k((10.4, 0), (10.62, 1), (10.9, 1), (11.1, 0)) : k((9.4, 0), (9.62, 1), (9.95, 1), (10.15, 0))
        l.head += 2 * over - 12 * under; l.gazeY += over
        l.frown += blame; l.lean += 0.8 * toward * blame; l.tilt -= 4 * toward * blame; gaze += 0.8 * blame
        for at in a ? [11.3, 11.78, 12.15] : [11.55, 11.98] { paw += beat(at, 0.24) }      // they slap at each other's paws

        // B has an idea: half a braincell each. It squeezes one out, a little dizzy after; A sighs and does the same.
        let pop = a ? 15.35 : 13.55
        let squeeze = k((pop - 0.45, 0), (pop, 1), (pop + 0.12, -0.45), (pop + 0.45, 0)), woozy = beat(pop + 0.1, 0.7)
        l.squash = squeeze; l.squint += 0.8 * max(0, squeeze); l.derp += 0.5 * woozy
        l.tilt += 2.5 * sin((t - pop) * 3 * .pi) * woozy
        if a {
            gaze += k((12.3, 0), (12.5, 0.9), (14.2, 0.9), (14.5, 0))
            l.gazeY += k((12.3, 0), (12.5, 0.3), (14.2, 0.3), (14.5, 1), (14.9, 1), (15.1, 0))
            l.head -= 0.6 * beat(14.5, 0.5); l.squint += 0.6 * beat(14.5, 0.5)
        } else {
            let idea = k((12.3, 0), (12.45, 1), (13.0, 1), (13.15, 0))
            l.gazeY += 0.9 * idea; l.head += 0.8 * beat(12.3, 0.9)
            l.smile += k((12.7, 0), (12.9, 1), (13.1, 1), (13.2, 0)) + k((14.1, 0), (14.3, 1), (14.9, 1), (15.1, 0))
            gaze += k((14.1, 0), (14.3, 0.8), (15.9, 0.8), (16.1, 0))
        }

        // The halves click together. Relief, and a high five.
        let watch = k((15.9, 0), (16.2, 1), (16.8, 1), (17.0, 0))
        gaze += 0.6 * watch; l.gazeY += 0.6 * watch
        l.smile += k((16.8, 0), (17.0, 1), (18.4, 1), (18.7, 0)); l.head += 0.5 * beat(16.8, 0.5)
        let five = beat(17.3, 1.1)

        // The old one drops back in, onto B's head, and bounces into the new one: for a moment, a big brain.
        if a {
            gaze += k((18.9, 0), (19.05, 0.9), (19.3, 0.9), (19.9, 0))
            l.gazeY += k((18.9, 0), (19.05, 0.8), (19.3, 0.1), (19.9, 1), (20.9, 1), (21.3, 0))
            l.head -= 0.6 * k((19.9, 0), (20.1, 1), (20.9, 1), (21.3, 0))
            l.smile += k((20.4, 0), (20.6, 1), (21.2, 1), (21.5, 0))
        } else {
            l.squash += k((19.3, 0), (19.38, 1), (19.6, -0.2), (19.9, 0)); l.head -= 1.4 * beat(19.3, 0.5)
            l.daze = k((19.3, 0), (19.36, 1), (20.4, 1), (20.7, 0))
            gaze += k((20.5, 0), (20.7, 0.9), (21.2, 0.9), (21.3, 0))
        }
        l.wide = a ? k((5.4, 0), (5.5, 1), (7.2, 0.7), (7.9, 0.2), (8.4, 0.2), (8.6, 0.8), (9.0, 1), (11.1, 1), (11.3, 0.1), (12.3, 0.1), (12.5, 0.5),
                       (14.9, 0.5), (15.1, 0), (15.9, 0), (16.1, 0.5), (16.8, 0.5), (17.0, 0), (18.9, 0), (19.05, 1), (20.9, 1), (21.3, 0))
                   : k((5.4, 0), (5.5, 1), (7.2, 0.7), (7.9, 0.2), (8.85, 0.2), (9.0, 1), (11.1, 1), (11.3, 0.1), (12.3, 0.1), (12.45, 0.8),
                       (13.0, 0.8), (13.15, 0), (15.9, 0), (16.1, 0.5), (16.8, 0.5), (17.0, 0), (20.5, 0), (20.7, 0.9), (20.9, 0.9), (21.3, 0))

        // And back to work, with a look at each other.
        gaze += k((21.3, 0), (21.5, 0.8), (21.8, 0.8), (22, 0)); l.squint += beat(21.55, 0.2); l.tilt += 4 * toward * beat(21.3, 0.6)
        l.gazeX += gaze * toward
        let lift = 2.6 * paw + 4.2 * five, across = (2.4 * paw + 0.4 * five) * toward
        if toward > 0 { l.pawY.1 = lift; l.pawX.1 = across } else { l.pawY.0 = lift; l.pawX.0 = across }
        return l
    }

    /// What isn't a twin, in the squabble: the braincell, the two halves, the old one coming back, and B's idea.
    private struct Stage {
        var c: CGFloat = 0, x: CGFloat = 0, y: CGFloat = 0      // the braincell: between A (0) and B (1), and where that is
        var wide: CGFloat = 1, tall: CGFloat = 1, shown = true, watched: CGFloat = 1
        var halves: [(x: CGFloat, y: CGFloat, turn: CGFloat, size: CGFloat)] = []
        var spare: NSPoint?, idea: (x: CGFloat, y: CGFloat, size: CGFloat) = (0, 0, 0)
    }

    private func staged(_ t: Double, _ scene: Scene, ceiling: CGFloat) -> Stage {
        var s = Stage()
        let a = scene.owner, b = scene.taker, x = [a: place(a), b: place(b)], top = [a: body(a).top, b: body(b).top]
        let aloft = [a: top[a]! + 3.1, b: top[b]! + 3.1], middle = (x[a]! + x[b]!) / 2, between = (aloft[a]! + aloft[b]!) / 2
        func k(_ frames: (Double, CGFloat)...) -> CGFloat { key(t, frames) }
        func span(_ from: Double, _ length: Double) -> CGFloat { CGFloat(max(0, min(1, (t - from) / length))) }

        // Carried off, carried halfway back, pulled this way and that, and gone. It's back once the halves have met.
        s.c = k((1.1, 0), (1.6, 1), (2.85, 1), (3.3, 0.5), (3.8, 0.37), (4.25, 0.62), (4.7, 0.39), (5.1, 0.6), (5.4, 0.5), (18.4, 0.5), (18.9, 0))
        s.wide = k((3.4, 1), (3.8, 1.5), (4.0, 1.3), (4.25, 1.7), (4.5, 1.45), (4.7, 1.9), (4.9, 1.65), (5.1, 2.1), (5.4, 2.3), (5.5, 0.6), (6, 0.6),
                   (6.1, 1), (16.7, 1), (16.8, 1.4), (17.0, 0.85), (17.2, 1.08), (17.4, 1))
        s.tall = pow(s.wide, -0.8)
        let size = k((19.9, 1), (20.08, 1.7), (20.25, 1.5), (20.9, 1.5), (21.3, 1))
        s.wide *= size; s.tall *= size
        s.x = x[a]! + (x[b]! - x[a]!) * s.c
        s.y = aloft[a]! + (aloft[b]! - aloft[a]!) * s.c + pow(sin(.pi * span(1.1, 0.5)), 2) + k((2.9, 0), (3.5, -2.6), (6, -2.6), (6.1, 0))
        if t < 6 { s.y += (ceiling + 5 - s.y) * pow(span(5.4, 0.45), 2) }
        s.shown = t < 5.85 || t >= 16.8
        s.watched = k((5.4, 1), (5.7, 0), (16.8, 0), (17.1, 1))

        // Each half rises out of a head as a dome, then turns on its side and drifts in to meet the other.
        for who in [a, b] where t >= (who == a ? 15.35 : 13.55) && t < 16.8 {
            let pop = who == a ? 15.35 : 13.55, away = -facing(who, who == a ? b : a)
            s.halves.append((x: k((16.0, x[who]!), (16.65, middle + 0.4 * away), (16.8, middle)),
                             y: k((pop, top[who]! - 1), (pop + 0.22, aloft[who]! + 0.6), (pop + 0.45, aloft[who]! - 0.9), (16.0, aloft[who]! - 0.9), (16.65, between)),
                             turn: -90 * away * k((16.0, 0), (16.6, 1)), size: k((pop, 0.3), (pop + 0.2, 1))))
        }
        s.idea = (x[b]!, top[b]! + 5, pow(sin(.pi * span(12.4, 0.8)), 2))

        // The old one falls back onto B's head, and bounces across into the new one.
        if t >= 18.9, t < 19.9 {
            let landing = top[b]! + 1.9, fall = pow(span(18.9, 0.4), 2), u = span(19.3, 0.6)
            s.spare = NSPoint(x: x[b]! + (x[a]! - x[b]!) * u, y: ceiling + 3 + (landing - ceiling - 3) * fall + (aloft[a]! - landing) * u + 5 * sin(.pi * u))
        }
        return s
    }

    // MARK: Drawing

    /// The view draws only for snapshots (the copies on other menu bars): on screen, the canvas has it already.
    override func draw(_ dirtyRect: NSRect) { if inButton, NSGraphicsContext.current?.isDrawingToScreen == false { render() } }

    /// The twins as they are just now, into whichever graphics context is current: the view's, or the canvas's.
    fileprivate func render() {
        let dark = (button ?? self).effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        // The ledge: the menu bar's bottom edge, or a line level with the other icons (in the button, its
        // bottom edge is that line already). Below it is clipped away.
        let ledge = inButton ? 0 : (bounds.midY - Twins.ledgeBelowCenter) * pose["center"]!
        let shift = NSAffineTransform()
        shift.translateX(by: 0, yBy: ledge)
        shift.concat()
        NSBezierPath(rect: NSRect(x: bounds.minX, y: 0, width: bounds.width, height: bounds.height)).addClip()
        // The slot's right edge stays where it is when the menu bar makes room, so everything is measured from there.
        paint(dark: dark, originX: (edge ?? bounds.width) - Twins.frame, ceiling: bounds.height - ledge, at: now)
    }

    /// A head peeking over the ledge: straight sides, and a dome on top (a touch squarer, for a cowboy). wide is half its width.
    private static func dome(_ cx: CGFloat, _ wide: CGFloat, _ top: CGFloat, square: Bool = false) -> NSBezierPath {
        let shoulder = top - wide * (square ? 0.86 : 0.95), rise = wide * (square ? 0.52 : 0.55), round = wide * (square ? 0.6 : 0.56), head = NSBezierPath()
        head.move(to: NSPoint(x: cx - wide, y: -24))
        head.line(to: NSPoint(x: cx - wide, y: shoulder))
        head.curve(to: NSPoint(x: cx, y: top), controlPoint1: NSPoint(x: cx - wide, y: shoulder + rise), controlPoint2: NSPoint(x: cx - round, y: top))
        head.curve(to: NSPoint(x: cx + wide, y: shoulder), controlPoint1: NSPoint(x: cx + round, y: top), controlPoint2: NSPoint(x: cx + wide, y: shoulder + rise))
        head.line(to: NSPoint(x: cx + wide, y: -24))
        head.close()
        return head
    }

    /// Colour on a look, over its ink: shapes to fill and lines to draw, each in a colour of its own, and only within
    /// `within`, if there is one.
    struct Tint { var within: NSBezierPath? = nil; var fills: [(path: NSBezierPath, colour: NSColor)] = []; var lines: [(path: NSBezierPath, colour: NSColor)] = [] }

    /// A point on a (round) dome (see dome), u of the way from its left shoulder (0) to its top (1), or as far round on
    /// the right; and the way out from there.
    static func on(_ cx: CGFloat, _ wide: CGFloat, _ top: CGFloat, _ u: CGFloat, right: Bool = false) -> (p: NSPoint, out: CGVector) {
        let shoulder = top - wide * 0.95, v = 1 - u
        let c = [NSPoint(x: cx - wide, y: shoulder), NSPoint(x: cx - wide, y: shoulder + wide * 0.55), NSPoint(x: cx - wide * 0.56, y: top), NSPoint(x: cx, y: top)]
        var p = NSPoint(x: v * v * v * c[0].x + 3 * v * v * u * c[1].x + 3 * v * u * u * c[2].x + u * u * u * c[3].x,
                        y: v * v * v * c[0].y + 3 * v * v * u * c[1].y + 3 * v * u * u * c[2].y + u * u * u * c[3].y)
        let dx = 3 * v * v * (c[1].x - c[0].x) + 6 * v * u * (c[2].x - c[1].x) + 3 * u * u * (c[3].x - c[2].x)
        let dy = 3 * v * v * (c[1].y - c[0].y) + 6 * v * u * (c[2].y - c[1].y) + 3 * u * u * (c[3].y - c[2].y)
        let n = max(0.001, hypot(dx, dy))
        var out = CGVector(dx: -dy / n, dy: dx / n)
        if right { p.x = 2 * cx - p.x; out.dx = -out.dx }
        return (p, out)
    }
    /// Where a sprout's stem ends, on its dome: its leaves are either side of that (and the braincell between them, when
    /// it's the sprout's). It sways (fuss), and wilts as it sleeps (droop).
    static func sprig(_ cx: CGFloat, _ wide: CGFloat, _ top: CGFloat, fuss: CGFloat, droop: CGFloat) -> NSPoint {
        let (p, n) = on(cx, wide, top, 0.93), sway = 0.5 * fuss - 0.9 * droop
        return NSPoint(x: p.x + n.dx * 0.3 + sway, y: p.y + 2.1 - 0.7 * droop)
    }

    /// What sets a little one apart, on its dome (see dome): shapes to fill, and lines to draw, in the same ink as the rest of it,
    /// and thin lines to cut out of them; and its colours (see Tint), for a dark menu bar or a light one (dark), or none at all
    /// in a menu's picture (which the menu draws in one colour). fuss, glow and flow: what its habit is doing to it (see Limbs).
    /// droop: 1 = asleep. spread: how far a sprout's leaves are spread wide, to the sun. horn: how long a unicorn's horn is
    /// (shorter in a menu's picture).
    static func adorn(_ look: Look, _ cx: CGFloat, _ wide: CGFloat, _ top: CGFloat, fuss: CGFloat = 0, glow: CGFloat = 0, droop: CGFloat = 0, flow: CGFloat = 0,
                      spread: CGFloat = 0, horn length: CGFloat = 6.2, dark: Bool? = nil)
        -> (fill: NSBezierPath, lines: NSBezierPath, lit: NSBezierPath, cuts: NSBezierPath, tint: Tint?) {
        let fill = NSBezierPath(), lines = NSBezierPath(), lit = NSBezierPath(), cuts = NSBezierPath()     // lit: in the braincell's colour, as strong as glow
        var tint: Tint?
        lines.lineWidth = 0.6; lines.lineCapStyle = .round; lines.lineJoinStyle = .round
        cuts.lineWidth = 0.38; cuts.lineCapStyle = .round
        func on(_ u: CGFloat, right: Bool = false) -> (p: NSPoint, out: CGVector) { Twins.on(cx, wide, top, u, right: right) }
        switch look {
        case .plain, .cowboy, .grump:        // (a straw, or a brow, is part of its face)
            break
        case .devil:        // two big horns, curving up and in, with red tips (red-hot right down to the roots as it gets up to something, as much as glow)
            let (p, n) = on(0.58), d = CGVector(dx: n.dy, dy: -n.dx)       // out from the dome, and along it toward the top
            func at(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: p.x + x * d.dx + y * n.dx, y: p.y + x * d.dy + y * n.dy) }
            let horn = NSBezierPath()       // thick at the root, bowed outward, and hooked in to a sharp point
            horn.move(to: at(-1.0, -0.7))
            horn.curve(to: at(1.7, 4.1), controlPoint1: at(-2.1, 1.7), controlPoint2: at(-0.6, 3.9))
            horn.curve(to: at(0.85, -0.7), controlPoint1: at(0.55, 2.6), controlPoint2: at(0.95, 1.1))
            horn.close()
            let low = Twins.redTips - (Twins.redTips + 0.8) * min(1, glow), tip = NSBezierPath()       // its red: all of it out past a line across it
            tip.move(to: at(-2.5, low)); tip.line(to: at(2.5, low)); tip.line(to: at(2.5, 5)); tip.line(to: at(-2.5, 5)); tip.close()
            var mirror = AffineTransform(translationByX: 2 * cx, byY: 0); mirror.scale(x: -1, y: 1)
            for path in [horn, tip] { let other = path.copy() as! NSBezierPath; other.transform(using: mirror); path.append(other) }
            fill.append(horn)
            if let dark { tint = Tint(within: horn, fills: [(tip, dark ? Twins.red.dark : Twins.red.light)]) }
        case .sprout:       // a little green sprout, two round leaves on a short stem (it sways, wilts as it sleeps, spreads its leaves in the sun, and flowers when a to-do is done)
            let (p, _) = on(0.93), sway = 0.5 * fuss - 0.9 * droop, tip = Twins.sprig(cx, wide, top, fuss: fuss, droop: droop)
            let stem = NSBezierPath(), leaves = NSBezierPath()
            stem.move(to: NSPoint(x: p.x, y: p.y - 0.4))
            stem.curve(to: tip, controlPoint1: NSPoint(x: p.x - 0.1, y: p.y + 1.0), controlPoint2: NSPoint(x: tip.x - 0.35 * sway, y: tip.y - 0.9))
            for side: CGFloat in [-1, 1] {
                let leaf = NSBezierPath(ovalIn: NSRect(x: -1.25, y: -0.66, width: 2.5, height: 1.32))
                var put = AffineTransform(translationByX: tip.x + side * (1.05 + Twins.spread.wider * spread), byY: tip.y + 0.35 - 0.3 * droop)
                put.rotate(byDegrees: side * (24 + Twins.spread.turn * spread - 50 * droop + 10 * fuss * side)); leaf.transform(using: put); leaves.append(leaf)
            }
            if let dark {       // all in green, and none of it in ink
                let green = dark ? Twins.green.dark : Twins.green.light
                stem.lineWidth = lines.lineWidth; stem.lineCapStyle = .round
                tint = Tint(fills: [(leaves, green)], lines: [(stem, green)])
            } else { lines.append(stem); fill.append(leaves) }
            if glow > 0 { lit.appendOval(in: NSRect(x: tip.x - 0.9 * glow, y: tip.y + 0.55 - 0.9 * glow, width: 1.8 * glow, height: 1.8 * glow)) }
        case .unicorn:      // a big spiral horn on top, leaning forward, in all the colours of the rainbow, and a curl of mane behind it (its tip glints when she makes magic)
            let (p, _) = on(0.9, right: true), lean: CGFloat = 0.12 + 0.05 * fuss, half = 0.21 * length
            let base = NSPoint(x: p.x - 0.1, y: p.y - 0.55), up = CGVector(dx: sin(lean), dy: cos(lean)), across = CGVector(dx: cos(lean), dy: -sin(lean))
            let tip = NSPoint(x: base.x + length * up.dx, y: base.y + length * up.dy)
            let horn = NSBezierPath()
            horn.move(to: NSPoint(x: base.x - half * across.dx, y: base.y - half * across.dy))
            horn.line(to: tip)
            horn.line(to: NSPoint(x: base.x + half * across.dx, y: base.y + half * across.dy))
            horn.close()
            fill.append(horn)
            for u: CGFloat in [0.3, 0.58] {      // its spiral (seen only where there's no colour: in a menu's picture)
                let c = NSPoint(x: base.x + (tip.x - base.x) * u, y: base.y + (tip.y - base.y) * u), w = half * (1 - u) - 0.12
                cuts.move(to: NSPoint(x: c.x - w * across.dx, y: c.y - w * across.dy - 0.3))
                cuts.line(to: NSPoint(x: c.x + w * across.dx, y: c.y + w * across.dy + 0.3))
            }
            if dark != nil {        // its rainbow: a slanting band of each colour, red at the bottom, all flowing up it as it shimmers (flow, in bands)
                let shift = flow - flow.rounded(.down), turned = Int(flow.rounded(.down))
                var bands: [(path: NSBezierPath, colour: NSColor)] = []
                for j in (shift > 0 ? -1 : 0)...5 {
                    let low = (CGFloat(j) + shift) / 6 * length, high = low + length / 6
                    func at(_ along: CGFloat, _ side: CGFloat) -> NSPoint {
                        NSPoint(x: base.x + along * up.dx + side * (2 * across.dx + 0.55 * up.dx), y: base.y + along * up.dy + side * (2 * across.dy + 0.55 * up.dy))
                    }
                    let band = NSBezierPath()
                    band.move(to: at(low, -1)); band.line(to: at(low, 1)); band.line(to: at(high, 1)); band.line(to: at(high, -1)); band.close()
                    bands.append((band, Twins.rainbow[((j - turned) % 6 + 6) % 6]))
                }
                tint = Tint(within: horn, fills: bands)
            }
            if glow > 0 { lit.append(glint(tip.x, tip.y + 0.2, 1.25 * min(1, glow))) }       // (a glint at its tip, as she makes magic)
            let (q, m) = on(0.74)       // the mane: two curls, tossed now and then
            for (n, size) in [(CGFloat(0), CGFloat(1.0)), (1, 0.78)] {
                let curl = NSBezierPath(ovalIn: NSRect(x: -1.1 * size, y: -0.7 * size, width: 2.2 * size, height: 1.4 * size))
                var put = AffineTransform(translationByX: q.x + m.dx * (0.5 + 0.2 * n) - 1.3 * n, byY: q.y + m.dy * 0.5 - 0.9 * n)
                put.rotate(byDegrees: 35 + 25 * n + 30 * fuss); curl.transform(using: put); fill.append(curl)
            }
        }
        return (fill, lines, lit, cuts, tint)
    }
    /// How fast a unicorn's rainbow flows up her horn while she thinks (in bands a second: once round every ten seconds),
    /// and how often the clock ticks for it then (each tick moves it a fraction of a pixel).
    static let swirlPace: CGFloat = 0.6, swirlRate: Double = 5
    /// A unicorn's rainbow, bottom to top.
    static let rainbow = [NSColor(srgbRed: 1, green: 0.36, blue: 0.36, alpha: 1), NSColor(srgbRed: 1, green: 0.62, blue: 0.22, alpha: 1),
                          NSColor(srgbRed: 1, green: 0.86, blue: 0.27, alpha: 1), NSColor(srgbRed: 0.33, green: 0.82, blue: 0.45, alpha: 1),
                          NSColor(srgbRed: 0.3, green: 0.62, blue: 1, alpha: 1), NSColor(srgbRed: 0.7, green: 0.45, blue: 1, alpha: 1)]
    /// A devil's red, and how far down its horns it goes (across them, out from its head: they run from -0.7 to 4.1); and a
    /// sprout's green. Each on a dark menu bar, and a light one.
    static let red = (dark: NSColor(srgbRed: 0.92, green: 0.36, blue: 0.32, alpha: 1), light: NSColor(srgbRed: 0.76, green: 0.2, blue: 0.17, alpha: 1))
    static let redTips: CGFloat = 2.4
    static let green = (dark: NSColor(srgbRed: 0.47, green: 0.83, blue: 0.36, alpha: 1), light: NSColor(srgbRed: 0.24, green: 0.6, blue: 0.14, alpha: 1))
    /// How a sprout's leaves spread in the sun (further apart, and turned up more, in degrees). Where the braincell sits: at
    /// least this far above where a sprout's stem ends, clear of its leaves; this far above the dip in the big one's brow;
    /// this far to the side of a unicorn's horn; and the gap round it, wherever it is.
    static let spread: (wider: CGFloat, turn: CGFloat) = (1.5, 12)
    static let overLeaves: CGFloat = 4.4, inBrow: CGFloat = 0.4, besideHorn: CGFloat = 2.7, cellGap: CGFloat = 0.5

    /// Fine lines of a face's own, for its look: the grump's one long brow, low over both eyes and furrowed in the middle
    /// (as much as cross), and the cowboy's mouth (see mouth), opening below as it talks or laughs (as far as open).
    /// Cut out of mine; in ink on a friend's.
    static func marks(_ look: Look, _ cx: CGFloat, eyes y: CGFloat, gap: CGFloat, size es: CGFloat, cross: CGFloat, grin: CGFloat, open: CGFloat = 0) -> NSBezierPath {
        let path = NSBezierPath()
        path.lineWidth = es > 1 ? 0.72 : 0.5; path.lineCapStyle = .round; path.lineJoinStyle = .round
        if look == .grump {
            let over = y + 1.2 * es + 0.55, reach = gap + 1.15 * es, dip = (0.25 + 0.45 * min(1, cross)) * es
            path.move(to: NSPoint(x: cx - reach, y: over + 0.15 * es))
            path.curve(to: NSPoint(x: cx, y: over - dip), controlPoint1: NSPoint(x: cx - 0.55 * reach, y: over + 0.2 * es), controlPoint2: NSPoint(x: cx - 0.55 * es, y: over - dip))
            path.curve(to: NSPoint(x: cx + reach, y: over + 0.15 * es), controlPoint1: NSPoint(x: cx + 0.55 * es, y: over - dip), controlPoint2: NSPoint(x: cx + 0.55 * reach, y: over + 0.2 * es))
        } else if look == .cowboy {
            let m = mouth(cx, eyes: y, size: es, grin: grin)
            path.move(to: m[0]); path.curve(to: m[3], controlPoint1: m[1], controlPoint2: m[2])
            if open > 0.03 {
                let drop = 2 * min(1.2, open) * es, low = y - 2.5 * es - drop
                path.curve(to: m[0], controlPoint1: NSPoint(x: m[3].x - 0.1, y: low), controlPoint2: NSPoint(x: m[0].x + 0.1, y: low))
                path.close()
            }
        }
        return path
    }
    /// The cowboy's mouth, as a curve's four points: short and flat, its straw in the left corner, its ends curving up as
    /// it grins (as much as grin).
    static func mouth(_ cx: CGFloat, eyes y: CGFloat, size es: CGFloat, grin: CGFloat) -> [NSPoint] {
        let my = y - 2.5 * es, bend = 0.5 * max(-1, min(1, grin)) * es, left = cx - Twins.lips.left * es, right = cx + Twins.lips.right * es, third = 0.3 * (right - left)
        return [NSPoint(x: left, y: my + bend), NSPoint(x: left + third, y: my - 0.6 * bend), NSPoint(x: right - third, y: my - 0.6 * bend), NSPoint(x: right, y: my + bend)]
    }
    static let lips: (left: CGFloat, right: CGFloat) = (0.85, 0.95)
    /// The cowboy's stalk of straw: held in the left corner of its mouth, arcing up and out past the side of its head, and
    /// dangling at the end under its head of grain: a plump ear (husk), kernels on it in a paler shade (grain), and whiskers
    /// off its tip. It bobs as it chews (chew), and droops as it nods off (droop). Drawn in straw's own colours (see
    /// Twins.straw), over a thin gap cleared round it.
    static func straw(_ cx: CGFloat, eyes y: CGFloat, size es: CGFloat, grin: CGFloat, chew: CGFloat, droop: CGFloat)
        -> (stalk: NSBezierPath, grain: NSBezierPath, husk: NSBezierPath, whiskers: NSBezierPath) {
        let m = mouth(cx, eyes: y, size: es, grin: grin)
        let stalk = NSBezierPath(), grain = NSBezierPath(), husk = NSBezierPath(), whiskers = NSBezierPath()
        let end = NSPoint(x: -3.9, y: 0.95)
        stalk.move(to: .zero)
        stalk.curve(to: end, controlPoint1: NSPoint(x: -1.5, y: 0.65), controlPoint2: NSPoint(x: -3.0, y: 1.5))
        let angle = Twins.dangle * CGFloat.pi / 180, along = CGVector(dx: cos(angle), dy: sin(angle)), out = CGVector(dx: -along.dy, dy: along.dx)
        func at(_ a: CGFloat, _ o: CGFloat) -> NSPoint { NSPoint(x: end.x + a * along.dx + o * out.dx, y: end.y + a * along.dy + o * out.dy) }
        let w = Twins.ear.wide, l = Twins.ear.long
        husk.move(to: at(-0.1, 0))
        husk.curve(to: at(0.38 * l, w), controlPoint1: at(0.0, 0.6 * w), controlPoint2: at(0.15 * l, w))
        husk.curve(to: at(l, 0), controlPoint1: at(0.62 * l, w), controlPoint2: at(0.86 * l, 0.5 * w))
        husk.curve(to: at(0.38 * l, -w), controlPoint1: at(0.86 * l, -0.5 * w), controlPoint2: at(0.62 * l, -w))
        husk.curve(to: at(-0.1, 0), controlPoint1: at(0.15 * l, -w), controlPoint2: at(0.0, -0.6 * w))
        husk.close()
        for (n, a) in [CGFloat(0.22), 0.45, 0.68].enumerated() {      // kernels, in pairs down it, smaller toward the tip
            let size: CGFloat = 1 - 0.12 * CGFloat(n)
            for side: CGFloat in [-1, 1] {
                let kernel = NSBezierPath(ovalIn: NSRect(x: -0.42 * size, y: -0.26 * size, width: 0.84 * size, height: 0.52 * size))
                let c = at(a * l, side * 0.42 * w * size)
                var put = AffineTransform(translationByX: c.x, byY: c.y); put.rotate(byRadians: angle + side * 0.5); kernel.transform(using: put)
                grain.append(kernel)
            }
        }
        let last = NSBezierPath(ovalIn: NSRect(x: -0.3, y: -0.2, width: 0.6, height: 0.4))
        var tip = AffineTransform(translationByX: at(0.87 * l, 0).x, byY: at(0.87 * l, 0).y); tip.rotate(byRadians: angle); last.transform(using: tip); grain.append(last)
        for o: CGFloat in [-1, 0, 1] { whiskers.move(to: at(0.94 * l, 0.12 * o)); whiskers.line(to: at(l + 0.75, 0.5 * o)) }
        var place = AffineTransform(translationByX: m[0].x + 0.15 * es, byY: m[0].y + 0.05)
        place.rotate(byDegrees: 5 * chew + 15 * min(1, droop)); place.scale(es)
        for path in [stalk, grain, husk, whiskers] { path.transform(using: place) }
        stalk.lineWidth = 0.6; stalk.lineCapStyle = .round
        husk.lineWidth = 0.7          // (the gap round it: half that)
        whiskers.lineWidth = 0.28; whiskers.lineCapStyle = .round
        return (stalk, grain, husk, whiskers)
    }
    /// How a cowboy's ear of grain hangs (degrees: 180 is straight out), and how long it is and half how wide.
    static let dangle: CGFloat = 208
    static let ear: (long: CGFloat, wide: CGFloat) = (3.3, 0.98)
    /// A cowboy's straw: its stalk (and its ear's husk), and the paler kernels on that, on a dark menu bar and on a light one.
    static let straw = (stalk: NSColor(srgbRed: 0.84, green: 0.67, blue: 0.4, alpha: 1), grain: NSColor(srgbRed: 0.95, green: 0.8, blue: 0.5, alpha: 1),
                        stalkLight: NSColor(srgbRed: 0.6, green: 0.43, blue: 0.2, alpha: 1), grainLight: NSColor(srgbRed: 0.76, green: 0.56, blue: 0.27, alpha: 1))

    /// A four-pointed glint, centred on (x, y).
    static func glint(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> NSBezierPath {
        let pinch = r * 0.22, path = NSBezierPath()
        path.move(to: NSPoint(x: x, y: y + r)); path.line(to: NSPoint(x: x + pinch, y: y + pinch))
        path.line(to: NSPoint(x: x + r, y: y)); path.line(to: NSPoint(x: x + pinch, y: y - pinch))
        path.line(to: NSPoint(x: x, y: y - r)); path.line(to: NSPoint(x: x - pinch, y: y - pinch))
        path.line(to: NSPoint(x: x - r, y: y)); path.line(to: NSPoint(x: x - pinch, y: y + pinch))
        path.close()
        return path
    }

    /// A twin as a menu's picture: a little one with its look, or the big one, solid if it's mine and
    /// outlined if not, as on the ledge.
    private static var portraits: [String: NSImage] = [:]
    static func portrait(_ look: Look?, solid: Bool) -> NSImage {
        let named = "\(look?.rawValue ?? "big") \(solid)"
        if let image = portraits[named] { return image }
        let image = NSImage(size: NSSize(width: 18, height: 14), flipped: false) { _ in
            guard let cg = NSGraphicsContext.current?.cgContext else { return false }
            let big = look == nil, s: CGFloat = big ? 0.74 : 1, cx: CGFloat = 9, ledge: CGFloat = 0.6
            let b = look?.build ?? (width: 16.6, top: 15.8, eyeGap: 3.4, eyeDrop: 7.3, paw: 11.6)
            let edge: CGFloat = solid ? 0 : 0.55, wide = b.width * s / 2 - edge, top = ledge + b.top * s - edge
            cg.saveGState()
            NSBezierPath(rect: NSRect(x: 0, y: ledge, width: 18, height: 14)).addClip()
            let head = dome(cx, wide, top, square: look == .cowboy), extra = look.map { adorn($0, cx, wide, top, horn: 4.3) }
            let eyes = NSBezierPath(), lazy: CGFloat = look == .sprout ? 0.42 : 0
            for side: CGFloat in [-1, 1] {
                let w = (big ? 1.45 : 1) * s, k = 1.6 * w, x = cx + side * b.eyeGap * s, y = ledge + (b.top - b.eyeDrop) * s, cross: CGFloat = big || look == .grump ? 0.35 : 0
                let lid = k * (1 - lazy), scowl = lid * (1 - 0.9 * cross)
                eyes.move(to: NSPoint(x: x - w, y: y))
                eyes.curve(to: NSPoint(x: x + w, y: y), controlPoint1: NSPoint(x: x - w, y: y + (side > 0 ? scowl : lid)), controlPoint2: NSPoint(x: x + w, y: y + (side < 0 ? scowl : lid)))
                eyes.curve(to: NSPoint(x: x - w, y: y), controlPoint1: NSPoint(x: x + w, y: y - k), controlPoint2: NSPoint(x: x - w, y: y - k))
            }
            let es = (big ? 1.45 : 1) * s, y = ledge + (b.top - b.eyeDrop) * s
            let marks = Twins.marks(look ?? .grump, cx, eyes: y, gap: b.eyeGap * s, size: es, cross: 0.35, grin: 0)
            let held = look == .cowboy ? Twins.straw(cx, eyes: y, size: es, grin: 0, chew: 0, droop: 0) : (stalk: NSBezierPath(), grain: NSBezierPath(), husk: NSBezierPath(), whiskers: NSBezierPath())
            let straw = held.stalk, ear = held.husk      // (its kernels, in one colour, are lost in it)
            NSColor.black.set()
            if solid {
                head.fill(); extra?.fill.fill(); extra?.lines.stroke(); straw.stroke(); ear.fill()
                cg.setBlendMode(.destinationOut); eyes.fill(); extra?.cuts.stroke(); marks.stroke()
                cg.saveGState(); head.addClip(); straw.stroke(); cg.restoreGState()       // (cut across its head, inked past it)
                cg.setBlendMode(.normal)
            } else {
                head.lineWidth = 1.1; head.stroke(); extra?.fill.fill(); extra?.lines.stroke(); eyes.fill(); marks.stroke(); straw.stroke(); ear.fill()
                cg.setBlendMode(.destinationOut); extra?.cuts.stroke(); cg.setBlendMode(.normal)
            }
            cg.restoreGState()
            return true
        }
        image.isTemplate = true
        portraits[named] = image
        return image
    }

    private func paint(dark: Bool, originX ox: CGFloat, ceiling: CGFloat, at now: CFTimeInterval) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        let ink = dark ? NSColor(white: 1, alpha: 0.92) : NSColor(white: 0, alpha: 0.85)
        let perch = pose["perch"]!, cellUp = pose["cellUp"]!, seats = 0..<Twins.seats
        let limb = seats.map { limbs($0, at: now) }, bod = seats.map { body($0) }, at = bod.map(\.x)
        let shown = seats.map { pose["up\($0)"]! > 0 || pose["paws\($0)"]! > 0 }
        func sunk(_ i: Int) -> CGFloat { pose["sink\(i)"]! * Twins.doze * dozing(i) }
        func drop(_ i: Int) -> CGFloat { (pose["up\(i)"]! - 1) * (bod[i].top + 2.5) - sunk(i) + limb[i].head * bod[i].scale }
        func oval(_ cx: CGFloat, _ cy: CGFloat, _ rx: CGFloat, _ ry: CGFloat) -> NSRect {
            NSRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2)
        }
        func star(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) {
            let pinch = r * 0.22, path = NSBezierPath()
            path.move(to: NSPoint(x: x, y: y + r)); path.line(to: NSPoint(x: x + pinch, y: y + pinch))
            path.line(to: NSPoint(x: x + r, y: y)); path.line(to: NSPoint(x: x + pinch, y: y - pinch))
            path.line(to: NSPoint(x: x, y: y - r)); path.line(to: NSPoint(x: x - pinch, y: y - pinch))
            path.line(to: NSPoint(x: x - r, y: y)); path.line(to: NSPoint(x: x - pinch, y: y + pinch))
            path.close(); path.fill()
        }

        // Where the braincell is: over a head, between two, or on its way from one to another. While it's coming
        // or going it passes behind them, as if popping out of one. Some have a place of their own for it (nest):
        // up over a sprout's leaves, in the dip of the big one's brow, and to the side of a unicorn's horn.
        func float(_ i: Int) -> CGFloat { bod[i].top - sunk(i) + limb[i].head * bod[i].scale + 3.1 }
        func nest(_ i: Int) -> NSPoint {
            let t = bod[i], l = limb[i], cx = at[i] + l.lean * t.scale, rise = -sunk(i) + l.head * t.scale
            var p = NSPoint(x: at[i], y: float(i))
            if i == 2 {         // (where figure puts its brow, looking up at it)
                let es: CGFloat = 1.45, ko = max(pose["ko2"]!, l.daze), dip = (0.25 + 0.45 * min(1, l.frown)) * es
                let gaze = (0.55 * max(0, min(1, cellUp)) * (1 - l.front) + l.gazeY + 0.25 * l.smile) * es
                p = NSPoint(x: cx + 0.6 * l.gazeX * es * (1 - ko), y: t.eyeY + rise + 0.6 * gaze * (1 - ko) + 1.2 * es + 0.55 - dip + Twins.inBrow)
            } else if looks[i] == .sprout {
                let edge: CGFloat = i == mine ? 0 : 0.55, tip = Twins.sprig(cx, t.width / 2 - edge, t.top + rise - edge, fuss: 0, droop: pose["sink\(i)"]!)
                p.y = max(p.y, tip.y + Twins.overLeaves)
            } else if looks[i] == .unicorn {
                p.x -= Twins.besideHorn
            }
            if l.tilt != 0 || l.squash != 0 {       // (and it tilts with its head)
                var bend = AffineTransform(translationByX: cx, byY: 0)
                bend.rotate(byDegrees: l.tilt); bend.scale(x: 1 + 0.08 * l.squash, y: 1 - 0.2 * l.squash); bend.translate(x: -cx, y: 0)
                p = bend.transform(p)
            }
            return p
        }
        func point(_ s: Spot) -> NSPoint {
            guard let b = s.b else { return nest(s.a) }
            return NSPoint(x: (at[s.a] + at[b]) / 2, y: (float(s.a) + float(b)) / 2)
        }
        var spot = point(cell), arc: CGFloat = 0
        if let h = hop {
            let u = CGFloat(min(1, max(0, (now - h.start) / h.length)))
            var e = u * u * (3 - 2 * u)
            arc = sin(.pi * u) * (h.height + sin(.pi * u * 4) * h.wobble)
            switch h.path {
            case .arc: break
            case .skip: e = (u + e) / 2; arc = h.height * (u < 0.6 ? sin(.pi * u / 0.6) : 0.45 * sin(.pi * (u - 0.6) / 0.4))    // a hop, and a smaller one
            case .roll: e = u * u * (2 - u)                                                                                      // slow off the head, then away
            case .handed:                                                                                                         // held out between them, lower down, then taken
                e = key(Double(u), [(0, 0), (0.3, 0.45), (0.55, 0.45), (1, 1)]); arc = -1.5 * key(Double(u), [(0, 0), (0.3, 1), (0.55, 1), (1, 0)])
            case .loop: break                                                                                                     // by magic: up, a loop the loop, and down
            }
            let from = h.origin ?? point(h.from), to = point(h.to)
            spot = NSPoint(x: from.x + (to.x - from.x) * e, y: from.y + (to.y - from.y) * e)
            if h.path == .loop {
                let v = max(0, min(1, (u - 0.3) / 0.4)), turn = 2 * .pi * v * v * (3 - 2 * v), way: CGFloat = to.x >= from.x ? 1 : -1
                spot.x += 1.6 * sin(turn) * way; arc += 1.6 * (1 - cos(turn))
            }
        }
        var toy = CGPoint.zero
        for i in seats where shown[i] { toy.x += limb[i].toy.x * bod[i].scale; toy.y += limb[i].toy.y * bod[i].scale }
        let aloft = min(spot.y + arc, ceiling - 2.2)      // never quite off the top of the menu bar
        var cellSpot = oval(ox + spot.x + toy.x, -3 + (aloft + (3.6 - aloft) * perch + 3) * cellUp + toy.y, 1.9, 1.9)
        var watching = max(0, min(1, cellUp)), stage: Stage?
        if let s = scene {      // in the squabble, it goes where the story takes it
            let set = staged(now - s.start, s, ceiling: ceiling)
            watching *= set.watched
            cellSpot = oval(ox + set.x, set.y, 1.9 * set.wide, 1.9 * set.tall)
            stage = set
        }
        if cellUp < 1 { accent.setFill(); NSBezierPath(ovalIn: cellSpot).fill() }

        // Each twin: its head (and its look), and its face (eyes, and a mouth when it yawns). One on tiptoe at the back is drawn fainter.
        struct Figure { let head, halo, face, marks, brows, crosses, extra, lines, lit, cuts, straw, grain, husk, whiskers: NSBezierPath; let tint: Tint?; let ko, fade, brow: CGFloat }
        func figure(_ i: Int) -> Figure {
            let t = bod[i], s = t.scale, big = i == 2, l = limb[i], cx = ox + at[i] + l.lean * s, down = drop(i), hollow = i != mine
            let look = big ? Look.grump : looks[i]
            let es: CGFloat = big ? 1.45 : 1                            // the big one's eyes: bigger, but not as much bigger as the rest of it
            let edge: CGFloat = hollow ? (big ? 0.66 : 0.55) : 0        // keeps the outline inside the same silhouette
            let wide = t.width / 2 - edge, top = t.top + down - edge
            let square = look == .cowboy && !big
            let head = Twins.dome(cx, wide, top, square: square), halo = big ? NSBezierPath() : Twins.dome(cx, wide + edge + 0.65, top + edge + 0.65, square: square)     // (see gap)
            let adorned = big ? nil : Twins.adorn(look, cx, wide, top, fuss: l.fuss, glow: l.glow, droop: pose["sink\(i)"]!, flow: l.flow, spread: l.spread, dark: dark)
            let extra = adorned?.fill ?? NSBezierPath(), lines = adorned?.lines ?? NSBezierPath(), lit = adorned?.lit ?? NSBezierPath(), cuts = adorned?.cuts ?? NSBezierPath(), tint = adorned?.tint

            // Eyes drift toward the braincell: the one with it glances up, the others look across at it, and up if it's higher.
            let ko = max(pose["ko\(i)"]!, l.daze), aside = watching * (1 - l.front)
            var gazeX: CGFloat, gazeY: CGFloat
            if big {
                let dx = cellSpot.midX - cx, dy = cellSpot.midY - (t.eyeY + down), d = max(1, hypot(dx, dy))
                gazeX = max(-1.7, min(1.7, (0.9 * dx / d * aside + l.gazeX) * es))
                gazeY = (0.55 * dy / d * aside + l.gazeY + 0.25 * l.smile) * es
            } else {
                let dx = cellSpot.midX - ox - at[i], above = cellSpot.midY - float(i), reach: CGFloat = hollow ? 0.55 : 1.2
                let holds = max(0, 1 - abs(dx) / 9) * max(0, 1 - max(0, abs(above) - 2) / 6)
                let across = 0.55 * max(-1, min(1, dx / 12)) * (1 - holds), up = 0.55 * max(0, min(1, above / 7)) * (1 - holds)
                gazeX = max(-reach, min(reach, across * aside + l.gazeX))
                gazeY = (0.35 * holds * (1 - perch) - 0.45 * perch + up) * aside + l.gazeY + 0.25 * l.smile
            }
            let open = 1.2 * (1 - 0.75 * pose["lid\(i)"]!) * (1 - 0.75 * min(1, l.squint)) * (1 - ko)
            // A sprout's lids hang a little: flat across the top. A start opens them.
            let lazy = (look == .sprout ? 0.42 : 0) * (1 - min(1, 1.6 * l.wide))
            let face = NSBezierPath(), crosses = NSBezierPath(), brows = NSBezierPath()
            brows.lineWidth = 0.5 * es; brows.lineCapStyle = .round
            for side: CGFloat in [-1, 1] {
                // Wide with alarm, the eyes grow. Without a braincell, they wander off in different directions.
                let x = cx + side * (t.eyeGap + 0.5 * l.derp * es) + gazeX * (1 - ko), y = t.eyeY + down + gazeY * (1 - ko) + side * 0.7 * l.derp * es
                let winks = min(1, max(0, side * l.wink)), stays = min(1, max(0, -side * l.wink))      // winking: this eye shuts, or stays open
                let w = es * (1 + 0.3 * l.wide) * (1 + 0.22 * side * l.derp), k = open * (1 - 0.75 * winks) * 4 / 3 * w
                let low = k * (1.55 * l.smile * (1 - stays) - 1)        // the lower lid curves down (an oval) or, smiling, up
                let lid = k * (1 - lazy), scowl = lid * (1 - 0.9 * l.frown)                   // cross: the upper lid slopes down toward the nose
                face.move(to: NSPoint(x: x - w, y: y))
                face.curve(to: NSPoint(x: x + w, y: y), controlPoint1: NSPoint(x: x - w, y: y + (side > 0 ? scowl : lid)), controlPoint2: NSPoint(x: x + w, y: y + (side < 0 ? scowl : lid)))
                face.curve(to: NSPoint(x: x - w, y: y), controlPoint1: NSPoint(x: x + w, y: y + low), controlPoint2: NSPoint(x: x - w, y: y + low))
                face.close()
                for slant: CGFloat in [-1, 1] {
                    crosses.move(to: NSPoint(x: x - 0.75 * es, y: y - 0.75 * es * slant)); crosses.line(to: NSPoint(x: x + 0.75 * es, y: y + 0.75 * es * slant))
                }
                if l.brow > 0.01 {      // a brow, down in a temper: a short, fine line just over the eye, down toward the middle
                    let over = y + 1.2 * es + 0.5, inner = NSPoint(x: x - side * 0.75 * w, y: over - 0.4 * es), outer = NSPoint(x: x + side * 1.05 * w, y: over + 0.45 * es)
                    brows.move(to: inner)
                    brows.curve(to: outer, controlPoint1: NSPoint(x: inner.x + side * 0.6 * w, y: inner.y + 0.12), controlPoint2: NSPoint(x: outer.x - side * 0.5 * w, y: outer.y - 0.05))
                }
            }
            // Lines of its look's own (the grump's brow; the cowboy's mouth, and its straw), and on the rest a mouth only while
            // it talks (or yawns, or sings): otherwise there's none at all.
            let eyeY = t.eyeY + down, mx = cx + gazeX * 0.6 * (1 - ko), my = eyeY + gazeY * 0.6 * (1 - ko)
            let marks = Twins.marks(look, mx, eyes: my, gap: t.eyeGap, size: es, cross: l.frown, grin: l.smile, open: look == .cowboy ? max(1.1 * l.talk, 1.4 * l.mouth) : 0)
            var straw = (stalk: NSBezierPath(), grain: NSBezierPath(), husk: NSBezierPath(), whiskers: NSBezierPath())
            if look == .cowboy && !big {
                straw = Twins.straw(mx, eyes: my, size: es, grin: l.smile, chew: l.fuss, droop: pose["sink\(i)"]!)
            } else {
                if l.mouth > 0 { face.appendOval(in: oval(cx, eyeY - 2.4 * es, 0.85 * l.mouth * es, 1.15 * l.mouth * es)) }
                if l.talk > 0.01 { face.appendOval(in: oval(cx + 0.15 * es, eyeY - 2.35 * es, (0.5 + 0.32 * l.talk) * es, (0.12 + 0.55 * l.talk) * es)) }
            }
            if l.tilt != 0 || l.squash != 0 {
                var bend = AffineTransform(translationByX: cx, byY: 0)
                bend.rotate(byDegrees: l.tilt)
                bend.scale(x: 1 + 0.08 * l.squash, y: 1 - 0.2 * l.squash)
                bend.translate(x: -cx, y: 0)
                let tinted = tint.map { t in (t.within.map { [$0] } ?? []) + t.fills.map { $0.path } + t.lines.map { $0.path } } ?? []
                for path in [head, halo, face, marks, brows, crosses, extra, lines, lit, cuts, straw.stalk, straw.grain, straw.husk, straw.whiskers] + tinted { path.transform(using: bend) }
            }
            head.lineWidth = big ? 1.3 : 1.1
            crosses.lineWidth = 0.6 * es; crosses.lineCapStyle = .round
            return Figure(head: head, halo: halo, face: face, marks: marks, brows: brows, crosses: crosses, extra: extra, lines: lines, lit: lit, cuts: cuts,
                          straw: straw.stalk, grain: straw.grain, husk: straw.husk, whiskers: straw.whiskers, tint: tint, ko: ko, fade: 1 - (1 - Twins.backInk) * back(i), brow: min(1, l.brow))
        }
        func render(_ i: Int, _ f: Figure) {
            let ink = ink.withAlphaComponent(ink.alphaComponent * f.fade)
            if i != mine {      // a friend's is an outline with solid eyes, and fine lines
                ink.setStroke(); f.head.stroke(); f.lines.stroke(); f.marks.stroke()
                ink.setFill(); f.extra.fill(); f.face.fill()
                ink.withAlphaComponent(ink.alphaComponent * f.brow).setStroke(); f.brows.stroke()
                cg.setBlendMode(.clear); f.cuts.stroke(); cg.setBlendMode(.normal)
                ink.withAlphaComponent(ink.alphaComponent * f.ko).setStroke(); f.crosses.stroke()
            } else {            // mine is solid, with its eyes and lines cut out
                ink.setFill(); f.head.fill()
                cg.setBlendMode(.copy); f.extra.fill(); cg.setBlendMode(.normal)        // (where it overlaps the head, not inked twice)
                ink.setStroke(); f.lines.stroke()
                cg.setBlendMode(.destinationOut)
                NSColor.black.setFill(); f.face.fill()
                NSColor.black.setStroke(); f.cuts.stroke(); f.marks.stroke()
                NSColor.black.withAlphaComponent(f.brow).setStroke(); f.brows.stroke()
                NSColor.black.withAlphaComponent(f.ko).setStroke(); f.crosses.stroke()
                cg.setBlendMode(.normal)
            }
            if !f.straw.isEmpty {       // a cowboy's straw, in straw's colours, with a thin gap round it, so it stands out from whatever it's in front of
                let gap = f.straw.copy() as! NSBezierPath
                gap.lineWidth = f.straw.lineWidth + 0.6
                cg.setBlendMode(.clear); gap.stroke(); f.husk.fill(); f.husk.stroke(); cg.setBlendMode(.normal)
                let stalk = (dark ? Twins.straw.stalk : Twins.straw.stalkLight).withAlphaComponent(f.fade)
                stalk.setStroke(); f.straw.stroke(); f.whiskers.stroke(); stalk.setFill(); f.husk.fill()
                (dark ? Twins.straw.grain : Twins.straw.grainLight).withAlphaComponent(f.fade).setFill(); f.grain.fill()
            }
            if let tint = f.tint {      // its look's colours: a devil's red horns, a sprout's green, a unicorn's rainbow
                cg.saveGState(); tint.within?.addClip()
                for (path, colour) in tint.fills { colour.withAlphaComponent(f.fade).setFill(); path.fill() }
                for (path, colour) in tint.lines { colour.withAlphaComponent(f.fade).setStroke(); path.stroke() }
                cg.restoreGState()
            }
            accent.withAlphaComponent(f.fade).setFill(); f.lit.fill()      // a sprout's flower, or the glint at the tip of a unicorn's horn
        }
        func clear(_ paths: [NSBezierPath]) { cg.setBlendMode(.clear); paths.forEach { $0.fill() }; cg.setBlendMode(.normal) }
        func gap(_ f: Figure) { clear([f.halo]) }     // a thin gap around one in front, so whoever's behind it stands apart, at full strength
        func paws(_ i: Int, only: Int? = nil, skip: Int? = nil) {   // the ledge cuts the paws into flat-bottomed mitts (on tiptoe at the back, they're out of sight)
            let t = bod[i], s = t.scale, l = limb[i], lift = (pose["paws\(i)"]! - 1) * 4 * s, hidden = back(i)
            guard hidden < 1 else { return }
            ink.withAlphaComponent(ink.alphaComponent * (1 - hidden)).setFill()
            let aim = gesture[i].flatMap { $0.aim >= 0 && $0.aim != i && shown[$0.aim] ? $0.aim : nil }
            let inner: Int      // the paw that can go and fetch the braincell, or reach over to another
            if i == 2 { inner = (aim.map { at[$0] < at[2] } ?? (cellSpot.midX < ox + at[2])) ? 0 : 1 }     // the big one: the side it's turned to
            else { inner = facing(i, aim) > 0 ? 1 : 0 }                                                       // a little one: toward whoever it's turned to
            for (n, side) in [CGFloat(-1), 1].enumerated() where (only == nil || only == n) && skip != n {
                var x = ox + at[i] + side * t.paw + (n == 0 ? l.pawX.0 : l.pawX.1) * s, y = lift + 0.7 * s + (n == 0 ? l.pawY.0 : l.pawY.1) * s
                if n == inner {     // from below, or by its near side
                    let hold = NSPoint(x: cellSpot.midX + (n == 1 ? -1 : 1) * l.grip * (cellSpot.width / 2 + 0.3 * s), y: cellSpot.midY - 2.6 * s + 2.3 * s * abs(l.grip))
                    x += (hold.x - x) * l.reach.x + l.rub.x * s; y += (hold.y - y) * l.reach.y + l.rub.y * s
                    if l.pat.y > 0, let o = aim ?? nearest(i) {     // or onto the near side of another's head, with a thin gap around it so it stands out there
                        let away = facing(i, o)
                        let top = NSPoint(x: ox + at[o] + limb[o].lean - 0.8 * away + away * l.along, y: bod[o].top + drop(o) + 1.1 * s + l.tap - 0.12 * max(0, l.along) * l.along)
                        x += (top.x - x) * l.pat.x; y += (top.y - y) * l.pat.y
                        clear([NSBezierPath(ovalIn: oval(x, y, 2.1 + 1.1 * (s - 1), 1.85 + (s - 1)))])
                    }
                }
                let raised = n == 0 ? l.pawY.0 : l.pawY.1
                if i != 2, raised > 6 && abs(x - ox - at[i]) < t.width / 2 - 0.5 || raised > 1.8 && abs(x - ox - at[i]) < t.width / 2 - 2 {    // over its own head or face: a gap around it
                    clear([NSBezierPath(ovalIn: oval(x, y, 2.1, 1.85))])
                }
                NSBezierPath(ovalIn: oval(x, y, 1.6 * s, 1.35 * s)).fill()
                if n == inner, l.fork > 0 {     // a pitchfork in it: up from below the ledge, and tipped over toward the other
                    let way: CGFloat = n == 1 ? 1 : -1, tip = max(0, l.fork - 1), a = way * 0.95 * min(1, tip), d = CGVector(dx: sin(a), dy: cos(a))
                    let hold = NSPoint(x: x + d.dx * 1.3 * max(0, tip - 1), y: y - 9 * (1 - min(1, l.fork)) + d.dy * 1.3 * max(0, tip - 1))
                    let end = NSPoint(x: hold.x + d.dx * 3.4, y: hold.y + d.dy * 3.4), across = CGVector(dx: d.dy, dy: -d.dx)
                    let fork = NSBezierPath()
                    fork.move(to: NSPoint(x: hold.x - d.dx * 3.5, y: hold.y - d.dy * 3.5)); fork.line(to: end)
                    fork.move(to: NSPoint(x: end.x - across.dx * 1.05, y: end.y - across.dy * 1.05)); fork.line(to: NSPoint(x: end.x + across.dx * 1.05, y: end.y + across.dy * 1.05))
                    for prong: CGFloat in [-1.05, 0, 1.05] {
                        let base = NSPoint(x: end.x + across.dx * prong, y: end.y + across.dy * prong)
                        fork.move(to: base); fork.line(to: NSPoint(x: base.x + d.dx * 1.5, y: base.y + d.dy * 1.5))
                    }
                    fork.lineWidth = 0.5; fork.lineCapStyle = .round; fork.lineJoinStyle = .round
                    ink.withAlphaComponent(ink.alphaComponent * (1 - hidden)).setStroke(); fork.stroke()
                }
            }
        }

        // From the back: the big one, then the little ones on tiptoe (the highest first), and then the front row.
        // Nothing behind a twin shows through it.
        var figures: [Int: Figure] = [:]
        for i in seats where shown[i] { figures[i] = figure(i) }
        let patting = figures[2] != nil && limb[2].pat.y > 0, reaching = (gesture[2]?.aim).flatMap { $0 >= 0 && at[$0] < at[2] ? 0 : 1 } ?? 1
        if let big = figures[2] {
            clear([big.head])
            render(2, big)
            paws(2, skip: patting ? reaching : nil)
        }
        let tiptoe = seats.filter { $0 != 2 && figures[$0] != nil && back($0) > 0.5 }.sorted { pose["rise\($0)"]! > pose["rise\($1)"]! }
        for i in tiptoe { if figures[2] != nil { gap(figures[i]!) }; clear([figures[i]!.head, figures[i]!.extra]); render(i, figures[i]!); paws(i) }
        let front = seats.filter { $0 != 2 && figures[$0] != nil && back($0) <= 0.5 }
        if figures[2] != nil || !tiptoe.isEmpty { for i in front { gap(figures[i]!) } }
        clear(front.flatMap { [figures[$0]!.head, figures[$0]!.extra] })
        for i in front { render(i, figures[i]!) }
        for i in front { paws(i) }
        if patting { paws(2, only: reaching) }      // the big one's paw, over a little head

        if cellUp >= 1, stage?.shown != false {        // in front of everyone, with a thin gap round it: never behind a horn or a leaf
            clear([NSBezierPath(ovalIn: cellSpot.insetBy(dx: -Twins.cellGap, dy: -Twins.cellGap))])
            accent.setFill()
            NSBezierPath(ovalIn: cellSpot).fill()
            if season == .pumpkin, stage == nil {       // on Halloween, a jack-o'-lantern
                let face = NSBezierPath(), c = NSPoint(x: cellSpot.midX, y: cellSpot.midY), r = cellSpot.width / 2
                for side: CGFloat in [-1, 1] {
                    face.move(to: NSPoint(x: c.x + side * 0.62 * r - 0.3 * r, y: c.y + 0.12 * r)); face.line(to: NSPoint(x: c.x + side * 0.62 * r + 0.3 * r, y: c.y + 0.12 * r))
                    face.line(to: NSPoint(x: c.x + side * 0.62 * r, y: c.y + 0.52 * r)); face.close()
                }
                face.move(to: NSPoint(x: c.x - 0.55 * r, y: c.y - 0.3 * r)); face.line(to: NSPoint(x: c.x + 0.55 * r, y: c.y - 0.3 * r)); face.line(to: NSPoint(x: c.x, y: c.y - 0.62 * r)); face.close()
                NSColor(white: 0, alpha: 0.6).setFill(); face.fill(); accent.setFill()
            }
        }
        accent.setFill()
        if let stage {
            for half in stage.halves {
                let dome = NSBezierPath()
                dome.appendArc(withCenter: .zero, radius: 1.9 * half.size, startAngle: 0, endAngle: 180)
                dome.close()
                var put = AffineTransform(translationByX: ox + half.x, byY: half.y)
                put.rotate(byDegrees: half.turn)
                dome.transform(using: put); dome.fill()
            }
            if let spare = stage.spare { NSBezierPath(ovalIn: oval(ox + spare.x, spare.y, 1.9, 1.9)).fill() }
            if stage.idea.size > 0 { star(ox + stage.idea.x, stage.idea.y, 2 * stage.idea.size) }
        }
        let glint = CGFloat((now - twinkle) / 1.4)
        if glint < 1 {
            for (n, at) in ([(-3.8, 0.6), (3.6, 1.8), (0.4, 4.3)] as [(CGFloat, CGFloat)]).enumerated() {
                star(cellSpot.midX + at.0, cellSpot.midY + at.1, 1.6 * pow(sin(.pi * max(0, min(1, (glint - 0.2 * CGFloat(n)) / 0.6))), 2) * min(1, cellUp))
            }
        }
        if let shine = limb.map(\.shine).max(), shine > 0 { star(cellSpot.midX + 1.9, cellSpot.midY + 1.9, 1.7 * shine * min(1, cellUp)) }     // freshly polished

        for w in wisps {        // they fade as they go, and with their twin if it ducks away; a caught one is gone at once
            let p = CGFloat((now - w.start) / w.life), t = CGFloat(now - w.start)
            guard p > 0, p < 1, p < w.gone + (w.kind == .cloud ? 0.1 : 0.04) else { continue }
            let envelope: CGFloat
            switch w.kind {
            case .spark: envelope = min(1, p * 10) * min(1, (1 - p) * 2.5)
            case .flash: envelope = 1
            case .snow, .orbit: envelope = min(1, p * 6) * min(1, (1 - p) * 4)
            case .cloud, .drift, .butterfly: envelope = min(1, p * 8) * min(1, (1 - p) * 6)
            case .puff: envelope = min(1, p * 6) * (1 - p)
            default: envelope = min(1, p * 4) * (1 - p)
            }
            let tail: CGFloat = w.kind == .cloud ? 0.1 : 0.04
            let fade = envelope * max(0, min(1, pose["up\(w.who)"]!)) * min(1, (w.gone + tail - p) / tail) * (1 - (1 - Twins.backInk) * back(w.who))
            let shade = ink.withAlphaComponent(ink.alphaComponent * fade), path = NSBezierPath()
            switch w.kind {
            case .sweat:        // a bead of sweat runs down beside the head
                let x = ox + w.x, y = w.y - 3 * p * w.size, z = w.size
                path.move(to: NSPoint(x: x, y: y + 1.4 * z))
                path.curve(to: NSPoint(x: x, y: y - 0.9 * z), controlPoint1: NSPoint(x: x + 1.2 * z, y: y - 0.1 * z), controlPoint2: NSPoint(x: x + 0.9 * z, y: y - 0.9 * z))
                path.curve(to: NSPoint(x: x, y: y + 1.4 * z), controlPoint1: NSPoint(x: x - 0.9 * z, y: y - 0.9 * z), controlPoint2: NSPoint(x: x - 1.2 * z, y: y - 0.1 * z))
                shade.setFill(); path.fill()
            case .z:            // a z drifts up and away
                let half = (1.0 + 0.6 * p) * w.size
                let x = ox + w.x + w.side * w.drift * p + sin(p * 2 * .pi) * 0.4, y = w.y + 5 * p
                path.move(to: NSPoint(x: x - half, y: y + half)); path.line(to: NSPoint(x: x + half, y: y + half))
                path.line(to: NSPoint(x: x - half, y: y - half)); path.line(to: NSPoint(x: x + half, y: y - half))
                path.lineWidth = w.who == 2 ? 0.85 : 0.7; path.lineCapStyle = .round; path.lineJoinStyle = .round
                shade.setStroke(); path.stroke()
            case .note:         // a note floats up, rocking a little
                let x = ox + w.x + w.side * w.drift * p + sin(p * 2 * .pi) * 0.5, y = w.y + 4.6 * p, z = w.size
                let dot = NSBezierPath(ovalIn: NSRect(x: -0.78 * z, y: -0.58 * z, width: 1.56 * z, height: 1.16 * z))
                dot.transform(using: AffineTransform(rotationByDegrees: 22))
                path.move(to: NSPoint(x: 0.66 * z, y: 0.1 * z)); path.line(to: NSPoint(x: 0.66 * z, y: 2.8 * z))
                path.curve(to: NSPoint(x: 1.6 * z, y: 1.5 * z), controlPoint1: NSPoint(x: 0.9 * z, y: 2.3 * z), controlPoint2: NSPoint(x: 1.7 * z, y: 2.2 * z))
                var put = AffineTransform(translationByX: x, byY: y)
                put.rotate(byDegrees: 8 * sin(p * 3 * .pi))
                dot.transform(using: put); path.transform(using: put)
                path.lineWidth = 0.55; path.lineCapStyle = .round
                shade.setFill(); dot.fill(); shade.setStroke(); path.stroke()
            case .heart:        // a heart, in the braincell's colour, floats up, swaying
                let x = ox + w.x + w.side * w.drift * p + sin(p * 2 * .pi) * 0.5, y = w.y + 4.4 * p, z = 0.75 + 0.25 * min(1, p * 4)
                path.move(to: NSPoint(x: x, y: y - 1.15 * z))
                path.curve(to: NSPoint(x: x - 1.25 * z, y: y + 0.45 * z), controlPoint1: NSPoint(x: x - 0.45 * z, y: y - 0.55 * z), controlPoint2: NSPoint(x: x - 1.25 * z, y: y - 0.15 * z))
                path.curve(to: NSPoint(x: x, y: y + 0.55 * z), controlPoint1: NSPoint(x: x - 1.25 * z, y: y + 1.25 * z), controlPoint2: NSPoint(x: x - 0.2 * z, y: y + 1.25 * z))
                path.curve(to: NSPoint(x: x + 1.25 * z, y: y + 0.45 * z), controlPoint1: NSPoint(x: x + 0.2 * z, y: y + 1.25 * z), controlPoint2: NSPoint(x: x + 1.25 * z, y: y + 1.25 * z))
                path.curve(to: NSPoint(x: x, y: y - 1.15 * z), controlPoint1: NSPoint(x: x + 1.25 * z, y: y - 0.15 * z), controlPoint2: NSPoint(x: x + 0.45 * z, y: y - 0.55 * z))
                path.close()
                accent.withAlphaComponent(fade).setFill(); path.fill()
            case .spark:        // confetti, or a firework's spark: it flies out, slows, and falls (a bit of confetti tumbles as it goes)
                let air = w.drag > 0 ? (1 - exp(-w.drag * t)) / w.drag : t        // (in the air, it soon slows)
                let x = ox + w.x + w.vx * air + (w.drag > 0 ? 0.5 * sin(t * 6 + 3 * w.side) * min(1, t) : 0)
                let y = min(w.y + (w.drag > 0 ? (w.vy + w.fall) * air - w.fall * t : w.vy * t - 0.5 * w.fall * t * t), ceiling - 1)
                if w.lit {
                    accent.withAlphaComponent(fade).setFill(); star(x, y, 1.15 * w.size)
                } else {
                    let bit = NSBezierPath(rect: NSRect(x: -0.6 * w.size, y: -0.35 * w.size, width: 1.2 * w.size, height: 0.7 * w.size))
                    var put = AffineTransform(translationByX: x, byY: y)
                    put.rotate(byDegrees: w.side * 420 * t); bit.transform(using: put)
                    shade.setFill(); bit.fill()
                }
            case .flash:        // a camera's flash: a glint that pops, and is gone
                accent.withAlphaComponent(fade).setFill(); star(ox + w.x, min(w.y, ceiling - 2.8), 2.6 * pow(sin(.pi * min(1, p * 1.6)), 2))
            case .cloud, .drift:    // a little raincloud over a grump's head, all its own, or a cloud drifting by overhead: just its outline
                let rain = w.kind == .cloud, popped = w.gone < 1 ? max(0, min(1, (p - w.gone) / 0.1)) : 0      // (lifted, it puffs up and is gone)
                let z = w.size * (1 + 0.25 * popped), x = rain ? ox + at[w.who] : ox + w.x + w.vx * t
                let y = rain ? min(bod[w.who].top + (w.who == 2 ? 4.2 : 3.6), ceiling - 2.7 * z) : min(w.y, ceiling - 2.6 * z)
                path.move(to: NSPoint(x: x + 2.05 * z, y: y)); path.line(to: NSPoint(x: x - 2.05 * z, y: y))
                path.appendArc(withCenter: NSPoint(x: x - 1.25 * z, y: y + 0.72 * z), radius: 0.8 * z, startAngle: 205, endAngle: 75, clockwise: true)
                path.appendArc(withCenter: NSPoint(x: x + 0.05 * z, y: y + 1.12 * z), radius: 1.05 * z, startAngle: 150, endAngle: 28, clockwise: true)
                path.appendArc(withCenter: NSPoint(x: x + 1.3 * z, y: y + 0.66 * z), radius: 0.76 * z, startAngle: 105, endAngle: -35, clockwise: true)
                path.close()
                path.lineWidth = 0.5; path.lineJoinStyle = .round
                shade.setStroke(); path.stroke()
                if rain, p > 0.12, popped == 0 {      // and a few fine drops, falling
                    for n in 0..<3 {
                        let fall = (CGFloat(t) * 1.5 + CGFloat(n) / 3).truncatingRemainder(dividingBy: 1), drop = NSBezierPath()
                        let dx = x + (CGFloat(n) - 1) * 1.2 * z - 0.2, dy = y - 0.6 - 2.2 * fall
                        drop.move(to: NSPoint(x: dx, y: dy)); drop.line(to: NSPoint(x: dx - 0.1, y: dy - 0.6))
                        drop.lineWidth = 0.4; drop.lineCapStyle = .round
                        ink.withAlphaComponent(ink.alphaComponent * fade * min(1, (1 - fall) * 2)).setStroke(); drop.stroke()
                    }
                }
            case .puff:         // a little puff, off the side of a head in a huff: a ring that grows as it rises, and fades
                let x = ox + w.x + w.side * 1.0 * p, y = w.y + 2.0 * p, r = (0.35 + 0.65 * p) * w.size
                path.appendOval(in: oval(x, y, r, r * 0.9)); path.lineWidth = 0.4
                shade.setStroke(); path.stroke()
            case .butterfly:    // a butterfly flutters down, settles on a sprout a while, and flutters off
                let tip = NSPoint(x: ox + at[w.who] + limb[w.who].lean - 0.1, y: bod[w.who].top + drop(w.who) + 3.2), way = w.side
                var x = tip.x, y = tip.y, flap = 0.55 + 0.45 * abs(sin(CGFloat(t) * 2.2))
                if p < 0.3 {
                    let u = p / 0.3, e = u * u * (3 - 2 * u)
                    x = tip.x - way * 8 * (1 - e) + 0.7 * sin(u * 3 * .pi) * (1 - u); y = tip.y + 4.5 * (1 - e) + 1.0 * sin(u * .pi); flap = abs(sin(CGFloat(t) * 22))
                } else if p > 0.7 {
                    let u = (p - 0.7) / 0.3, e = u * u
                    x = tip.x + way * 8 * e + 0.5 * sin(u * 3 * .pi); y = tip.y + 5.5 * e; flap = abs(sin(CGFloat(t) * 22))
                }
                y = min(y, ceiling - 1.2)
                for side: CGFloat in [-1, 1] {      // a tiny silhouette, wings beating
                    let wing = NSBezierPath(ovalIn: NSRect(x: 0, y: -0.1, width: 1.05, height: 0.9)), low = NSBezierPath(ovalIn: NSRect(x: 0, y: -0.75, width: 0.75, height: 0.65))
                    var put = AffineTransform(translationByX: x, byY: y); put.scale(x: side * (0.2 + 0.8 * flap), y: 1)
                    wing.transform(using: put); low.transform(using: put); path.append(wing); path.append(low)
                }
                shade.setFill(); path.fill()
            case .orbit:        // little stars, round and round a dazed head
                let a = CGFloat(t) * 6 + w.side, cx = ox + at[w.who] + limb[w.who].lean, cy = bod[w.who].top + drop(w.who) + 1.3
                shade.setFill(); Twins.glint(cx + 2.8 * cos(a), cy + 0.7 * sin(a), 0.75 * w.size).fill()
            case .snow:         // a snowflake drifts down, rocking a little
                let x = ox + w.x + 0.9 * sin(p * 5 + w.side), y = w.y + w.vy * t
                for n in 0..<3 {
                    let a = CGFloat(n) * .pi / 3 + 0.5 * p + w.side
                    path.move(to: NSPoint(x: x - cos(a) * w.size, y: y - sin(a) * w.size)); path.line(to: NSPoint(x: x + cos(a) * w.size, y: y + sin(a) * w.size))
                }
                path.lineWidth = 0.42; path.lineCapStyle = .round
                shade.setStroke(); path.stroke()
            }
        }
    }
}

// MARK: - Menu bar item

/// A friend, as the menu bar item sees them: what they're up to, when they went quiet (nil while they
/// work), whether they joined as the big one, what they're called and how they look, and when we last
/// and first heard from them.
struct Friend { var mind = Mind(); var stopped: Date?; var big = false; var name: String?; var look: Look?; var heard = Date(), met = Date.distantPast }

/// Owns the status item. Shy ("Disappear when idle", the usual way), the twins come out while I and at
/// least one friend are working: whoever stops falls asleep, a friend who stops leaves after its nap,
/// and they all leave once it has been down to one of us for a nap. Otherwise my twin is always out,
/// asleep whenever I'm not working, and my friends' join it while they work, then nap, and leave.
@MainActor final class MenuBarItem: NSObject, NSMenuDelegate {
    var nap = napFor
    var hour: TimeInterval = 3600       // each one we've worked together today earns a high five
    var shy = false { didSet { if shy != oldValue { refresh() } } }
    var onSquabble: (() -> Void)?       // my twins have fallen out: time to tell my friends'
    var paired = true                   // false until a friend's Mac has ever been heard from
    var crowded = false { didSet { crowd.isHidden = !crowded } }      // a seventh Mac is using our pairing code
    var trouble: String? { didSet { woe.title = trouble ?? ""; woe.isHidden = trouble == nil } }      // why my friends can't see me, if they can't
    let mine: Int                       // my seat: 0, in front on the left, or 2, at the back in the middle, if I joined as the big one
    var look = Look.plain { didSet { if mine != 2 { twins.setLook(mine, look) } } }     // how mine looks
    private let item = NSStatusBar.system.statusItem(withLength: Twins.pair)
    private let twins = Twins()
    private let you = NSMenuItem(), pals = (0..<5).map { _ in NSMenuItem() }, tally = NSMenuItem()
    private let crowd = NSMenuItem(title: "This pairing code is on more than six Macs", action: nil, keyEquivalent: "")
    private let woe = NSMenuItem(), hint = NSMenuItem()
    private var out = Array(repeating: false, count: Twins.seats)       // which seats are on the ledge
    private var seats = Array(repeating: String?.none, count: Twins.seats)    // who sits in each: a friend's id, or "" for me
    private var room = Twins.pair                   // how wide a slot they need for now
    private var fits = Twins.frame                  // the widest the menu bar has room for, beside its other icons, as far as I know
    private var squeezed: Timer?
    private var joined = Array(repeating: 0, count: Twins.seats), turn = 0     // when each sat down, in turns
    private var latest: (me: Mind, stopped: Date?, friends: [String: Friend])?
    private var napTimer: Timer?
    private var fiveTimer: Timer?
    private var inkWatch: NSKeyValueObservation?
    private var ticked: [String: Int] = [:], shipped: [String: Int] = [:]      // to-do items each of us had finished, and pushes, last I looked
    private var photoDay = Date.distantPast         // when the whole group last had a photo
    private var together: TimeInterval = 0, bothSince: Date?, day = Date()   // how long I and a friend have both been working today

    init(extras: [NSMenuItem], big: Bool = false) {
        mine = big ? 2 : 0
        super.init()
        twins.mine = mine
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        for line in [you] + pals + [tally, crowd, hint, woe] { line.isEnabled = false; menu.addItem(line) }
        crowd.isHidden = true; hint.isHidden = true; woe.isHidden = true; pals.dropFirst().forEach { $0.isHidden = true }
        if !extras.isEmpty { menu.addItem(.separator()) }
        extras.forEach { menu.addItem($0) }
        item.isVisible = false
        item.menu = menu
        twins.button = item.button
        twins.autoresizingMask = [.width, .height]
        twins.onWidth = { [weak self] width in self?.room = width; self?.seat() }
        twins.onSquabble = { [weak self] in self?.onSquabble?() }
        twins.onFree = { [weak self] in self?.refresh() }
        inkWatch = item.button?.observe(\.effectiveAppearance) { [twins] _, _ in
            MainActor.assumeIsolated { twins.redraw(copy: false) }      // (see Twins.viewDidChangeEffectiveAppearance)
        }
        // A display plugged in or out, or the menu bar's window moved or resized: sit down again.
        for name in [NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(seat), name: name, object: nil)
        }
        seat()
    }

    /// The twins live in the status item's window rather than its button: the window is as tall as
    /// the menu bar on every Mac, so they can sit on its bottom edge with headroom above. Where the
    /// menu bar leaves room around each item (that window is wider than the button), the slot is
    /// exactly as wide as the twins. Where it doesn't, they keep a little room of their own.
    /// With more than one display, the menu bars on the others copy only the button, so then the
    /// twins live in the button, level with the other icons, and every menu bar shows them alike.
    static var oneScreen: Bool { NSScreen.screens.count < 2 }
    @objc func seat() {
        guard let button = item.button else { return }
        let content = button.window?.contentView
        var host: NSView = button
        if MenuBarItem.oneScreen, let content, content.bounds.height < 64, content.bounds.width < button.bounds.width + 64 {
            host = content      // only while that window is what it is today: one menu bar slot
        }
        let pad: CGFloat = (content?.bounds.width ?? 0) >= button.bounds.width + 8 ? 0 : 2
        if item.length != room + pad * 2 {
            let was = item.length - pad * 2
            item.length = room + pad * 2; log("slot: \(item.length) pt wide")
            if room > max(was, Twins.pair), item.isVisible { check(from: was) }
        }
        if twins.superview !== host { host.addSubview(twins); log("twins: in the \(host === button ? "button" : "window")") }
        if twins.frame != host.bounds { twins.frame = host.bounds }
        twins.inButton = host === button
        twins.edge = button.convert(button.bounds, to: host).maxX - pad
    }

    func setCentered(_ on: Bool, animated: Bool) { twins.setCentered(on, animated: animated) }

    /// A menu bar that's full hides whatever no longer fits beside the notch (and this item, the leftmost,
    /// first). So when the slot has grown wider than a pair, a moment later I look: if the item is out of
    /// sight while the other icons aren't, there's no room for it, and the group keeps to the slot it had,
    /// the latest to arrive waiting till there's room. Plugging a display in or out, or waking, tries again.
    private func check(from was: CGFloat) {
        squeezed?.invalidate()
        squeezed = after(1.2) { [weak self] in
            guard let self, self.item.isVisible, self.room > was, !MenuBarItem.away, let window = self.item.button?.window, !window.occlusionState.contains(.visible) else { return }
            let others = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []).contains {
                $0[kCGWindowLayer as String] as? Int == 25 && ($0[kCGWindowOwnerPID as String] as? Int).map { $0 != getpid() } ?? false
            }
            guard others else { return }        // the whole menu bar is out of sight (full screen, say): nothing to learn
            self.fits = max(Twins.pair, was); self.twins.room = self.fits; log("slot: no room for \(self.room) pt; \(self.fits) at most")
            self.refresh()
        }
    }

    /// Room enough, maybe, again. Or, back from a locked screen, a look at whether there's room for as many as are out.
    func roomier() {
        guard fits < Twins.frame else {
            if room > Twins.pair, item.isVisible { check(from: Twins.pair) }
            return
        }
        fits = Twins.frame; twins.room = fits; log("slot: trying wider again")
        refresh()
    }

    /// The screen is locked, or the displays are asleep: nothing in the menu bar can be seen.
    static var away: Bool {
        asleep || (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
    }
    static var asleep = false

    func menuWillOpen(_ menu: NSMenu) {
        let minutes = Int((together + (bothSince.map { Date().timeIntervalSince($0) } ?? 0)) / 60)
        let time = minutes < 1 ? "under a minute" : (minutes < 60 ? "" : "\(minutes / 60)h ") + "\(minutes % 60)m"
        tally.title = "Together: \(time) today"
    }

    /// This Mac is going to sleep: time asleep isn't time together.
    func pause() {
        if let since = bothSince { together += Date().timeIntervalSince(since); bothSince = nil }
        fiveTimer?.invalidate(); fiveTimer = nil
    }

    /// stopped: when I went quiet (nil while I work).
    func update(me: Mind, stopped: Date?, friends: [String: Friend]) {
        latest = (me, stopped, friends)
        let now = Date(), anyone = friends.values.contains { $0.mind.busy }, both = me.busy && anyone
        if !Calendar.current.isDate(now, inSameDayAs: day) { day = now; together = 0; bothSince = bothSince.map { _ in now }; fiveTimer?.invalidate(); fiveTimer = nil }
        if both { bothSince = bothSince ?? now } else if let since = bothSince { together += now.timeIntervalSince(since); bothSince = nil }
        if both != (fiveTimer != nil) { scheduleFive() }
        defer { describe(me, friends) }
        guard !twins.absorbed else { return }       // mid-squabble: they catch up when it's over

        seat()
        // Who belongs on the ledge. A friend's twin that's out and asleep stays until its nap is over.
        // Shy, they all leave once it has been down to one of us working for a nap: my nap, or the
        // nap of the last of them to stop.
        func napEnd(_ f: Friend) -> Date? { f.mind.busy ? nil : f.stopped?.addingTimeInterval(nap) }
        let seated = Set(seats.compactMap { $0 })
        let closing = [stopped?.addingTimeInterval(nap), anyone ? nil : friends.filter { seated.contains($0.key) }.values.compactMap(napEnd).max()].compactMap { $0 }.min()
        let open = !shy || both || (out[mine] && (closing.map { $0 > now } ?? false))
        let belongs = open ? Set(friends.filter { id, f in f.mind.busy || (seated.contains(id) && (napEnd(f).map { $0 > now } ?? false)) }.keys) : []

        // Each keeps its seat while it's out. A newcomer who joined as the big one takes the big one's seat, if
        // it's free; anyone else, the first little one's seat that's free (where each stands is up to the twins).
        // Six is the most: with no seat left, nobody else shows.
        var freed = Set<Int>(), waiting = false
        for n in 0..<Twins.seats where n != mine { if let id = seats[n], !belongs.contains(id) { seats[n] = nil; freed.insert(n) } }
        func width(_ seats: [String?]) -> CGFloat {      // how wide a slot they'd need, mine with them
            let little = (0..<Twins.seats).filter { $0 != 2 && $0 != mine && seats[$0] != nil }.count + (mine == 2 ? 0 : 1)
            return Twins.width(little: little, big: mine == 2 || seats[2] != nil, room: fits)
        }
        while width(seats) > fits, let n = (0..<Twins.seats).filter({ $0 != mine && seats[$0] != nil }).max(by: { joined[$0] < joined[$1] }) {
            seats[n] = nil; freed.insert(n)         // no room for them all: the latest to sit down waits
        }
        let little = (0..<Twins.seats).filter { $0 != 2 && $0 != mine }
        for id in belongs.subtracting(seats.compactMap { $0 }).sorted(by: { (friends[$0]!.big ? 0 : 1, friends[$0]!.met, $0) < (friends[$1]!.big ? 0 : 1, friends[$1]!.met, $1) }) {
            guard seats.filter({ $0?.isEmpty == false }).count < 5 else { break }
            let wants = (friends[id]!.big && mine != 2 ? [2] : []) + little
            if let n = wants.first(where: { seats[$0] == nil && !freed.contains($0) }) {
                var trial = seats; trial[n] = id
                guard width(trial) <= fits else { break }       // nor for any more
                seats[n] = id; turn += 1; joined[n] = turn
            }
            else if wants.contains(where: { freed.contains($0) }) { waiting = true }      // someone just left that seat: in a moment
        }
        seats[mine] = open ? "" : nil
        let want = seats.map { $0 != nil }

        napTimer?.invalidate()
        let wakes = ([closing] + seats.compactMap { $0 }.map { friends[$0].flatMap(napEnd) } + [waiting ? now.addingTimeInterval(1.6) : nil]).compactMap { $0 }.filter { $0 > now }
        napTimer = wakes.min().map { next in after(next.timeIntervalSince(now) + 0.05) { [weak self] in self?.refresh() } }

        func mind(_ n: Int) -> Mind? { seats[n].flatMap { $0.isEmpty ? me : friends[$0]?.mind } }
        for n in 0..<Twins.seats where n != mine && n != 2 { if let id = seats[n], let f = friends[id] { twins.setLook(n, f.look ?? .plain) } }
        for n in 0..<Twins.seats { if let m = mind(n) { if m.busy { twins.setDoing(n, m.doing) }; twins.setMood(n, m.mood) } }
        for n in 0..<Twins.seats {
            guard let id = seats[n], let m = mind(n) else { continue }
            let done = m.busy ? m.ticked : 0, pushes = m.busy ? m.pushed : 0
            if out[n], pushes > (shipped[id] ?? 0) { twins.ship(n) } else if out[n], done > (ticked[id] ?? 0) { twins.tick(n) }
            ticked[id] = done; shipped[id] = pushes
        }
        if want[mine] {
            if !out[mine] { item.isVisible = true; seat() }
            if out != want { log("twins: \(want.filter { $0 }.count) out") }
            out = want
            twins.show(want)
        } else if out[mine] {
            out = Array(repeating: false, count: Twins.seats)
            log("twins: leave")
            twins.leave { [weak self] in
                guard let self, !self.out[self.mine] else { return }   // they came back mid-exit
                self.item.isVisible = false
            }
        }
        for n in 0..<Twins.seats { if let m = mind(n) { twins.setAwake(n, m.busy) } }
        // All of us (four or more) out and at work at once, the first time today: a group photo.
        if want[mine], me.busy, friends.count >= 3, friends.allSatisfy({ seats.contains($0.key) && $0.value.mind.busy }), !Calendar.current.isDate(photoDay, inSameDayAs: now) {
            photoDay = now; twins.photo()
        }
    }

    /// The menu's lines: mine, and then my friends', each by name, beside a picture of their twin, so it's
    /// plain which is whose. Those out on the ledge come first, and the rest after, each lot by name.
    private func describe(_ me: Mind, _ friends: [String: Friend]) {
        you.title = "You: " + me.words
        you.image = Twins.portrait(mine == 2 ? nil : look, solid: true)
        let ranked = friends.keys.sorted { a, b in
            let outA = seats.contains(a), outB = seats.contains(b)
            let nameA = friends[a]!.name ?? "~", nameB = friends[b]!.name ?? "~"
            return outA != outB ? outA : nameA != nameB ? nameA.localizedCaseInsensitiveCompare(nameB) == .orderedAscending : a < b
        }
        var lines: [(text: String, image: NSImage?)] = []
        for id in ranked.prefix(pals.count) {
            let f = friends[id]!, name = f.name ?? (f.big ? "Big brother" : "Friend")
            lines.append((name + ": " + f.mind.words, Twins.portrait(f.big ? nil : f.look ?? .plain, solid: false)))
        }
        if lines.isEmpty { lines = [("Friend: " + (paired ? Mind().words : "hasn't joined yet"), nil)] }
        for (n, line) in pals.enumerated() {
            line.title = n < lines.count ? lines[n].text : ""; line.image = n < lines.count ? lines[n].image : nil; line.isHidden = n >= lines.count
        }

        // Joined with the wrong line: how to put it right. Counts whoever's out or at work, and heard from lately,
        // but not one that went quiet before another joined as the same: that was most likely it, reinstalled.
        let now = Date(), here = friends.filter { id, f in
            (seats.contains(id) || f.mind.busy) && now.timeIntervalSince(f.heard) < 900 && !friends.contains { $0.key != id && $0.value.big == f.big && $0.value.met > f.heard }
        }
        let bigs = here.values.filter(\.big).count + (mine == 2 ? 1 : 0)
        hint.title = crowded || bigs < 2 ? "" : "Two big ones: one of you can rerun their line without big"
        hint.isHidden = hint.title.isEmpty
        item.button?.toolTip = ([you.title] + lines.map(\.text)).joined(separator: "\n")
    }

    private func refresh() {
        if let latest { update(me: latest.me, stopped: latest.stopped, friends: latest.friends) }
    }

    private func scheduleFive() {
        fiveTimer?.invalidate(); fiveTimer = nil
        guard let since = bothSince else { return }
        let done = together + Date().timeIntervalSince(since)
        fiveTimer = after(hour - done.truncatingRemainder(dividingBy: hour) + 0.5) { [weak self] in
            self?.twins.highFive(); self?.scheduleFive()
        }
    }

    /// The demo runs on a fast clock, and rare moments come up often.
    func showOff() {
        nap = 8; hour = 30; twins.showOff = true
    }

    /// The rarest moment, on request. False if the twins are in the middle of something.
    func squabble() -> Bool { twins.squabble() }
    var squabbling: Bool { twins.absorbed }

    /// On a friend's Mac the twins have just fallen out, so here they do too, as soon as they have a moment.
    func squabbleToo() {
        var tries = 0, timer: Timer?
        timer = after(0.5, repeats: true) { [weak self] in
            tries += 1
            if self?.twins.squabble() != false || tries == 10 { timer?.invalidate() }
        }
    }
}

/// `Braincell --demo` acts out a script, rare moments included, so you can see the twins without
/// friends: me and a friend, then a third who joined as the big one (`--big` shows it from the big one's
/// Mac), and then three more, till the ledge is full. It runs with "Disappear when idle" unticked, to show
/// what a twin does on its own as well.
@MainActor func demo() {
    let big = CommandLine.arguments.contains("--big")
    let item = MenuBarItem(extras: [], big: big)
    if !big { item.look = .devil }
    func m(_ doing: Doing, _ label: String? = nil, ticked: Int = 0, pushed: Int = 0, mood: Mood = .fine) -> Mind {
        Mind(busy: true, doing: doing, label: label, ticked: ticked, pushed: pushed, mood: mood)
    }
    let cast: [(id: String, name: String, look: Look, big: Bool)] = [
        ("sam", "Sam", .cowboy, false), ("ollie", "Ollie", .grump, !big), ("alex", "Alex", .sprout, false), ("jo", "Jo", .unicorn, false), ("kai", "Kai", .grump, false),
    ]
    let o = Mind()
    var script: [(at: Double, me: Mind, pals: [Mind])] = [
        (0.5, m(.think), [m(.think), o, o, o, o]),
        (5, m(.write, "adding custom widgets"), [m(.read, "tracing the login bug"), o, o, o, o]),
        (10, m(.run, "running the tests"), [o, o, o, o, o]),
        (15, m(.run, "running the tests"), [m(.think), m(.think, "weighing it up"), o, o, o]),        // the big one arrives
        (20, m(.write, "fixing the layout"), [m(.write, "patching the login"), m(.think, "weighing it up"), m(.read, "reading the spec"), o, o]),
        (25, m(.plan, "polishing the menu", ticked: 1), [m(.team, "reviewing with agents"), m(.read, "reading the spec"), m(.read, "reading the spec"), m(.web, "reading the docs"), o]),
        (30, m(.tidy, ticked: 1), [m(.write, "patching the login", ticked: 1), m(.think, "weighing it up"), m(.write, "drawing the chart"), m(.web, "reading the docs"), m(.think)]),
        (36, m(.wait, ticked: 1), [m(.write, "patching the login", ticked: 1), m(.run, "migrating data"), m(.write, "drawing the chart", ticked: 1), m(.plan, "sorting the backlog"), m(.read, "reading the notes")]),
        (42, m(.think, ticked: 1, pushed: 1), [m(.web, "reading the docs", ticked: 1, mood: .fresh), m(.run, "migrating data", ticked: 1), m(.write, "drawing the chart", ticked: 1),
                                    m(.plan, "sorting the backlog"), m(.read, "reading the notes")]),
        (48, m(.think, ticked: 1, pushed: 1), [m(.think, ticked: 1, mood: .weary), m(.think, "weighing it up", ticked: 1), o, m(.plan, "sorting the backlog", ticked: 1), m(.write, "writing tests")]),
        (54, o, [m(.think, ticked: 1, mood: .weary), m(.think, ticked: 1), o, o, m(.write, "writing tests")]),
        (59, Mind(mood: .spent), [m(.think, ticked: 1, mood: .weary), o, o, o, m(.run, "running the build")]),
        (64, m(.think), [Mind(mood: .weary), o, o, o, o]),            // from here they're away, and my twin stays out on its own
        (90, o, [Mind(mood: .weary), o, o, o, o]),
        (95, o, [m(.read, "tracing the login bug"), o, o, o, o]),
        (100, o, [m(.read, "tracing the login bug"), m(.think, "weighing it up"), o, o, o]),
        (104, m(.think), [m(.read, "tracing the login bug"), m(.think, "weighing it up"), m(.think), o, o]),
    ]
    var ends = script.last!.at + 9
    if CommandLine.arguments.contains("--squabble") {       // not in the demo: it's meant to be a surprise
        let more = CommandLine.arguments.contains("--six") ? 4 : CommandLine.arguments.contains("--three") ? 1 : 0
        script = [(0.5, m(.think), (0..<5).map { $0 <= more ? m(.think) : o })]
        ends = 300
        var began = false
        after(6) {
            after(0.5, repeats: true) { if !began { began = item.squabble() } else if !item.squabbling { after(3) { exit(0) } } }
        }
    } else {
        item.showOff()
    }
    var quiet: [String: Date] = [:], met: [String: Date] = [:]      // when each of us last stopped, and first showed up
    for act in script {
        after(act.at) {
            for (id, mind) in [("", act.me)] + zip(cast.map(\.id), act.pals) {
                if mind.busy { quiet[id] = nil; met[id] = met[id] ?? Date() } else if quiet[id] == nil { quiet[id] = Date() }
            }
            var friends: [String: Friend] = [:]
            for (n, c) in cast.enumerated() where met[c.id] != nil {
                friends[c.id] = Friend(mind: act.pals[n], stopped: quiet[c.id], big: c.big, name: c.name, look: c.big ? nil : c.look, met: met[c.id]!)
            }
            item.update(me: act.me, stopped: quiet[""], friends: friends)
        }
    }
    after(ends) { exit(0) }
}

// MARK: - Relay (one ntfy topic shared by the few of us)

struct Config: Decodable { let server: String, room: String, id: String; var role: String?; var name: String? }     // role: "big", or a twin

/// What a friend's line said: what they're up to, when, whether their twins just fell out, whether they
/// joined as the big one, their name, and their look and when they took it.
struct Heard { let id: String, mind: Mind, sent: Date, squabble: Bool, big: Bool, name: String?, look: Look?, took: TimeInterval }

@MainActor final class Relay {
    private let server: URL, topic: URL, key: SymmetricKey, me: String, big: Bool, name: String?
    private let onFriend: (Heard) -> Void
    private var stream: Task<Void, Never>?
    private var posting: URLSessionDataTask?
    private var lastMessage: String?
    private var skew: TimeInterval = 0      // this Mac's clock minus the relay's, so a wrong clock can't expire a friend early

    init(_ config: Config, onFriend: @escaping (Heard) -> Void) {
        // The pairing code never leaves this Mac. The topic's name and the key that seals every
        // message are both derived from it, so the relay sees neither the code nor anything readable.
        let code = SymmetricKey(data: Data(config.room.utf8))
        func derive(_ purpose: String, bytes: Int) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: code, info: Data(purpose.utf8), outputByteCount: bytes)
        }
        key = derive("braincell key", bytes: 32)
        let hashed = derive("braincell topic", bytes: 16).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
        server = URL(string: config.server)!
        topic = server.appendingPathComponent("braincell-" + hashed)
        me = config.id; big = config.role == "big"; name = config.name.flatMap(Relay.tidy)
        self.onFriend = onFriend
    }

    var host: String { server.host ?? "the relay" }

    /// A name as it's shown: printable, and short.
    static func tidy(_ name: String) -> String? {
        let kept = String(String.UnicodeScalarView(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(16)))
        let trimmed = kept.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Everything that ever leaves this Mac: this one line, sealed so only we can read it.
    func send(_ mind: Mind, look: (look: Look, took: TimeInterval)?, squabble: Bool = false, then done: @escaping @MainActor @Sendable (_ status: Int) -> Void = { _ in }) {
        var line: [String: Any] = ["id": me, "busy": mind.busy]
        if let name { line["name"] = name }         // my first name, so my friends know which twin is mine
        if let look { line["look"] = look.look.rawValue; line["took"] = Int(look.took) }
        if mind.busy { line["doing"] = mind.doing.rawValue; line["ticked"] = mind.ticked }
        if mind.busy, mind.pushed > 0 { line["pushed"] = mind.pushed }
        if mind.busy, let label = mind.label { line["label"] = label }
        if mind.mood != .fine { line["mood"] = mind.mood.rawValue }
        if squabble { line["squabble"] = true }     // my twins have just fallen out: yours should too
        if big { line["big"] = true }               // I joined as the big one
        guard let plain = try? JSONSerialization.data(withJSONObject: line),
              let sealed = try? ChaChaPoly.seal(plain, using: key).combined else { return }
        var r = URLRequest(url: topic)
        r.httpMethod = "POST"
        r.httpBody = Data(sealed.base64EncodedString().utf8)
        r.timeoutInterval = 20
        let what = "busy=\(mind.busy) \(mind.doing.rawValue) \(mind.label ?? "-") ticked=\(mind.ticked) pushed=\(mind.pushed) \(mind.mood.rawValue)"
        posting?.cancel()       // only the newest state matters
        posting = web.dataTask(with: r) { _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            log("sent \(what): \(status) \(error?.localizedDescription ?? "")")
            if (error as? URLError)?.code == .cancelled { return }
            Task { @MainActor in done(status) }
        }
        posting?.resume()
    }

    /// What a relay that's ntfy says about this network's daily allowance (it tells anyone who asks):
    /// how many messages are left, and when its count starts over. Nil for anything it doesn't say.
    func quota(then done: @escaping @MainActor @Sendable (_ left: Int?, _ resets: Date?) -> Void) {
        web.dataTask(with: server.appendingPathComponent("v1/account")) { data, _, _ in
            let stats = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["stats"] as? [String: Any]
            let left = stats?["messages_remaining"] as? Int, resets = (stats?["reset_at"] as? Double).map { Date(timeIntervalSince1970: $0) }
            Task { @MainActor in done(left, resets) }
        }.resume()
    }

    /// (Re)opens the one long-lived stream. Recent messages are replayed first.
    func listen() {
        stream?.cancel()
        stream = Task { [weak self] in
            var wait = 2.0
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    var url = URLComponents(url: self.topic.appendingPathComponent("json"), resolvingAgainstBaseURL: false)!
                    url.queryItems = [URLQueryItem(name: "since", value: self.lastMessage ?? "\(Int(friendLease))s")]
                    var r = URLRequest(url: url.url!)
                    r.timeoutInterval = 150     // the server sends a keepalive every 45 s; silence means a dead link
                    let (lines, response) = try await web.bytes(for: r)
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                    log("listening on \(self.topic.lastPathComponent)")
                    for try await line in lines.lines {
                        wait = 2
                        self.receive(line)
                    }
                } catch {
                    log("stream ended: \(error.localizedDescription)")
                }
                try? await Task.sleep(nanoseconds: UInt64(wait * 1e9))
                wait = min(wait * 2, 300)
            }
        }
    }

    private func receive(_ line: String) {
        guard let outer = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
        let time = outer["time"] as? Double
        guard outer["event"] as? String == "message", let sealed = outer["message"] as? String else {
            if let time { skew = Date().timeIntervalSince1970 - time }      // "open" and "keepalive" lines carry the relay's time
            return
        }
        lastMessage = outer["id"] as? String ?? lastMessage
        guard let box = Data(base64Encoded: sealed).flatMap({ try? ChaChaPoly.SealedBox(combined: $0) }),
              let plain = try? ChaChaPoly.open(box, using: key),      // only someone with our pairing code could have sealed it
              let inner = try? JSONSerialization.jsonObject(with: plain) as? [String: Any],
              let id = inner["id"] as? String, id != me, let busy = inner["busy"] as? Bool else { return }
        // A friend's words are shown as plain text, but keep them short and printable all the same.
        let label = (inner["label"] as? String).map { String(String.UnicodeScalarView($0.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(40))) }
        let mind = Mind(busy: busy, doing: Doing(rawValue: inner["doing"] as? String ?? "") ?? .think,
                        label: label?.isEmpty == false ? label : nil, ticked: inner["ticked"] as? Int ?? 0, pushed: inner["pushed"] as? Int ?? 0,
                        mood: Mood(rawValue: inner["mood"] as? String ?? "") ?? .fine)
        let sent = time.map { Date(timeIntervalSince1970: $0 + skew) } ?? Date()
        onFriend(Heard(id: id, mind: mind, sent: min(sent, Date()), squabble: inner["squabble"] as? Bool == true, big: inner["big"] as? Bool == true,
                       name: (inner["name"] as? String).flatMap(Relay.tidy), look: Look(rawValue: inner["look"] as? String ?? ""), took: (inner["took"] as? Double) ?? 0))
    }
}

// MARK: - App

@MainActor final class App: NSObject, NSApplicationDelegate {
    private var item: MenuBarItem!
    private var relay: Relay?
    private var watcher: DispatchSourceFileSystemObject?
    private var sessions: [String: Session] = [:]                   // my Claude Code sessions, by id
    private var friends: [String: (until: Date, since: Date, heard: Heard)] = [:]  // what each friend last said, when, and how long it holds
    private var met: [String: Date] = [:]                           // when each was first heard from
    private var crowdedAt: Date?                                    // when six of them last proved to be different Macs, all in use
    private var me = "", big = false                                // my id, and whether I joined as the big one
    private let lookFile = home.appendingPathComponent("look")      // how my twin looks, and when it took that look: "cat 1764435000"
    private var look: (look: Look, took: TimeInterval)?
    private var toldLook: Look?                                     // the look my friends last heard
    private let pairedFlag = home.appendingPathComponent("paired")  // exists once a friend has ever been heard from
    private var latest = Mind()                                     // what I was last doing
    private var told = Mind()                                       // what my friends currently believe about me
    private var lastSent = Date.distantPast
    private var retryAt: Date?, backoff: TimeInterval = 15, failed = 0     // the last message didn't get through
    private var quietUntil: Date?                                   // the relay has had its fill of this network until then
    private var network: (left: Int, resets: Date)?, compared = false   // what it last said of this network's daily allowance...
    private var sentSince = 0, askedAt = Date.distantPast           // ...how many of mine have got through since, and when I asked
    private var sharers = 1                                         // how many of us seem to use this network, me included
    private var pace: TimeInterval = 0                              // so what can wait goes no more often than this...
    private var tight = false                                       // ...and "busy" and "idle" stretch out too
    private let allowanceFile = home.appendingPathComponent("allowance")
    private var every = allowance.every                             // how fast my allowance refills just now
    private lazy var fullAt: Date = {                               // when my allowance of messages will be full again
        // Saved with the pace it was counted at, and counted again at the slowest, so a restart never adds to it.
        let saved = ((try? String(contentsOf: allowanceFile, encoding: .utf8)) ?? "").split(separator: " ").compactMap { Double($0) }
        let now = Date().timeIntervalSince1970, owed = max(0, (saved.first ?? 0) - now) * allowance.every / (saved.count > 1 ? max(1, saved[1]) : allowance.every)
        return Date(timeIntervalSince1970: now + min(owed, allowance.full * allowance.every))
    }()
    private var idleSince: Date?
    private var worked: TimeInterval = 0, workingSince: Date?, workDay = Date()    // how long my Claude has worked today
    private var version = "0", updating: DispatchSourceProcess?
    private var wake: Timer?
    private var settling = false
    // Each setting is a tick in the menu, remembered as a flag file that exists while it's off.
    private let placement = NSMenuItem(title: "Sit on the bottom edge", action: #selector(togglePlacement), keyEquivalent: "")
    private let sharing = NSMenuItem(title: "Share what I'm working on", action: #selector(toggleSharing), keyEquivalent: "")
    private let shyness = NSMenuItem(title: "Disappear when idle", action: #selector(toggleShyness), keyEquivalent: "")
    private let update = NSMenuItem(title: "", action: #selector(runUpdate), keyEquivalent: "")
    private let centeredFlag = home.appendingPathComponent("centered"), privateFlag = home.appendingPathComponent("private")
    private let stayFlag = home.appendingPathComponent("stay")

    func applicationDidFinishLaunching(_ note: Notification) {
        guard let data = try? Data(contentsOf: home.appendingPathComponent("config.json")),
              let config = try? JSONDecoder().decode(Config.self, from: data), URL(string: config.server) != nil else {
            log("no usable config.json in \(home.path); run install.sh")
            exit(0)
        }
        version = (try? String(contentsOf: home.appendingPathComponent("version"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
        let remove = NSMenuItem(title: "Remove Braincell… (v\(version))", action: #selector(remove), keyEquivalent: "")
        remove.target = self
        for (entry, flag) in [(placement, centeredFlag), (sharing, privateFlag), (shyness, stayFlag)] {
            entry.target = self
            entry.state = FileManager.default.fileExists(atPath: flag.path) ? .off : .on
        }
        update.target = self
        update.isHidden = true
        me = config.id; big = config.role == "big"
        item = MenuBarItem(extras: [placement, sharing, shyness, remove, update], big: big)
        item.setCentered(placement.state == .off, animated: false)
        item.shy = shyness.state == .on
        if !big {       // my look, if I've taken one; if not, I take one once I've heard who's about
            let saved = ((try? String(contentsOf: lookFile, encoding: .utf8)) ?? "").split(separator: " ")
            let took = saved.count > 1 ? Double(saved[1]).map { $0.isFinite ? min(max($0, 0), 4e9) : 0 } ?? 0 : 0
            if let first = saved.first, let kept = Look(rawValue: String(first)) { look = (kept, took); item.look = kept }
            else { after(2) { [weak self] in if self?.look == nil { self?.takeLook() } } }
        }

        relay = Relay(config) { [weak self] heard in
            guard let self else { return }
            let id = heard.id, mind = heard.mind
            if self.met[id] == nil { self.met[id] = heard.sent }
            self.friends[id] = (mind.busy ? heard.sent.addingTimeInterval(friendLease) : .distantPast, heard.sent, heard)
            if self.crowd() { self.crowdedAt = Date(); log("crowded: \(self.friends.count + 1) Macs") }
            log("friend \(id): busy=\(mind.busy) \(mind.doing.rawValue) \(mind.label ?? "-") ticked=\(mind.ticked) pushed=\(mind.pushed) \(mind.mood.rawValue)\(heard.big ? " big" : "") \(heard.look?.rawValue ?? "-")")
            if !self.item.paired { self.item.paired = true; FileManager.default.createFile(atPath: self.pairedFlag.path, contents: nil) }
            if heard.squabble, Date().timeIntervalSince(heard.sent) < 30 { self.item.squabbleToo() }       // (not one replayed from earlier)
            // A friend with my look, who took it first (we hadn't heard of each other then): I take another.
            // (A look chosen for good, with BRAINCELL_LOOK, stays, even if a friend chose the same.)
            if let mine = self.look, mine.took > 0, !heard.big, heard.look == mine.look, (heard.took, id) < (mine.took, self.me) { self.takeLook() }
            self.settle()
        }
        item.paired = FileManager.default.fileExists(atPath: pairedFlag.path)
        item.onSquabble = { [weak self] in
            if let self { self.spend(Date()); self.relay?.send(self.told, look: self.look, squabble: true) { [weak self] status in self?.delivered(status) } }
        }
        relay?.listen()

        // Hooks write to log files in busyDir; a kernel event tells us, so there's no polling.
        try? FileManager.default.createDirectory(at: busyDir, withIntermediateDirectories: true)
        let fd = open(busyDir.path, O_EVTONLY)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { [weak self] in self?.settle() } }
            source.resume()
            watcher = source
        }

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        center.addObserver(self, selector: #selector(screensSlept), name: NSWorkspace.screensDidSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(screensBack), name: NSWorkspace.screensDidWakeNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(screensBack), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        screensChanged()
        evaluate()

        checkForUpdate()
        after(1800, repeats: true) { [weak self] in self?.checkForUpdate() }
    }

    /// Braincell takes up to six Macs. A new one on the code is fine if another has gone quiet for good
    /// (a reinstall). Six others that have each kept talking since all the rest arrived make seven.
    private func crowd() -> Bool {
        let ids = Array(friends.keys)
        func both(_ a: String, _ b: String) -> Bool { friends[a]!.since > met[b]! && friends[b]!.since > met[a]! }
        func more(_ group: [String], from i: Int) -> Bool {
            group.count == 6 || (i..<ids.count).contains { j in group.allSatisfy { both($0, ids[j]) } && more(group + [ids[j]], from: j + 1) }
        }
        return more([], from: 0)
    }

    /// Takes a look nobody else here has, of those I've heard from lately (which one, of those left, is up to
    /// this Mac's id, so two new Macs at once rarely land on the same one), and keeps it. While my twin is out
    /// on my friends' Macs, it goes out at once; otherwise with my next line. With none left, I keep mine.
    private func takeLook() {
        let taken = Set(friends.values.filter { !$0.heard.big }.compactMap(\.heard.look)), big = friends.values.contains { $0.heard.big }
        let left = Look.allCases.filter { !taken.contains($0) }
        if left.isEmpty, look != nil { return }
        let fancy = left.filter { $0 != .plain && !(big && $0 == .grump) }      // (plain only once the rest are taken; and one grump is plenty)
        let pool = !fancy.isEmpty ? fancy : left.isEmpty ? Look.allCases : left
        let pick = pool[me.unicodeScalars.reduce(0) { ($0 * 31 + Int($1.value)) % 9973 } % pool.count]
        look = (pick, Date().timeIntervalSince1970.rounded())
        try? "\(pick.rawValue) \(Int(look!.took))".write(to: lookFile, atomically: true, encoding: .utf8)
        item.look = pick
        log("look: \(pick.rawValue)")
        settle()
    }

    /// How many messages I may send right now, and when that will have grown to a given number.
    private func left(_ now: Date) -> Double { allowance.full - max(0, fullAt.timeIntervalSince(now)) / every }
    private func whenLeft(_ messages: Double) -> Date { fullAt.addingTimeInterval((messages - allowance.full) * every) }
    private func spend(_ now: Date) {
        fullAt = max(fullAt, now).addingTimeInterval(every)
        save()
    }
    private func save() { try? "\(fullAt.timeIntervalSince1970) \(every)".write(to: allowanceFile, atomically: true, encoding: .utf8) }
    /// A new refill pace, with what's left kept as it is.
    private func refill(every new: TimeInterval) {
        guard abs(new - every) > 1 else { return }
        let now = Date()
        fullAt = now.addingTimeInterval(max(0, fullAt.timeIntervalSince(now)) * new / every)
        every = new
        save()
    }

    /// Coalesces bursts (a replayed backlog, several hooks at once) into one evaluation.
    private func settle() {
        guard !settling else { return }
        settling = true
        after(0.25) { [weak self] in self?.settling = false; self?.evaluate() }
    }

    /// The whole state machine: who is doing what, what to tell the friend, how to pose the twins,
    /// and when to look again.
    private func evaluate() {
        let now = Date()
        var next: Date?
        func consider(_ d: Date) { if d > now, next == nil || d < next! { next = d } }     // (one already past is dealt with now, or waits on another)
        // A clock set back: what I'd last sent, and my allowance, can't be in the future.
        if lastSent > now { lastSent = now }
        if fullAt > now.addingTimeInterval(allowance.full * every) { fullAt = now.addingTimeInterval(allowance.full * every); save() }

        // Me: the session that did something most recently, if any is mid-turn.
        var me = Mind()
        if let newest = liveSessions(now).max(by: { $0.touched < $1.touched }) {
            me = sessions[newest.id]?.mind ?? Mind(busy: true)
            consider(newest.touched.addingTimeInterval(staleAfter))
        }

        // My mood: out of usage, on a Claude model I haven't used before, or worn out by a long day.
        // The hook leaves a flag file for the first two.
        if !Calendar.current.isDate(now, inSameDayAs: workDay) { workDay = now; worked = 0; workingSince = workingSince.map { _ in now } }
        if me.busy { workingSince = workingSince ?? now } else if let since = workingSince { worked += now.timeIntervalSince(since); workingSince = nil }
        let today = worked + (workingSince.map { now.timeIntervalSince($0) } ?? 0)
        func flagged(_ name: String, hours: Double) -> Bool {
            let made = (try? FileManager.default.attributesOfItem(atPath: home.appendingPathComponent(name).path))?[.modificationDate] as? Date
            guard let ends = made?.addingTimeInterval(hours * 3600), ends > now else { return false }
            consider(ends)
            return true
        }
        me.mood = flagged("spent", hours: 5) ? .spent : flagged("fresh", hours: 12) ? .fresh : today >= longDay ? .weary : .fine
        if me.busy {
            latest = me
            if today < longDay { consider(now.addingTimeInterval(longDay - today)) }
        }

        // My friends hear "busy" at once, "idle" after the grace period, and what I'm doing every few
        // minutes, all out of the allowance, and no faster than this network's share of the relay's.
        // Nearly out, "idle" waits until it's sure to last.
        let grace = idleGrace * (left(now) < allowance.spare / 2 || tight ? 5 : 1), remind = reannounce * (tight ? 1.9 : 1)
        if me.busy { idleSince = nil } else if idleSince == nil { idleSince = now }
        let say = me.busy || (told.busy && now.timeIntervalSince(idleSince!) < grace)
        if !me.busy && say { consider(idleSince!.addingTimeInterval(grace)) }
        var news = say ? latest : Mind()
        news.mood = me.mood
        if sharing.state == .off { news.label = nil }
        // A turn starts with "thinking": give it a moment to get going, so the first word is about the work.
        let hold = news.busy && !told.busy && news.doing == .think && news.label == nil && workingSince.map { now < $0.addingTimeInterval(firstWords) } == true
        if hold { consider(workingSince!.addingTimeInterval(firstWords)) }
        let flipped = !hold && (news.busy != told.busy || lastSent == .distantPast || (!say && news.mood != told.mood) || (say && toldLook != look?.look))
        let overdue = say && now.timeIntervalSince(lastSent) >= remind
        let retry = retryAt.map { now >= $0 } ?? false
        let must = flipped || overdue || retry
        let detail = !must && say && news != told && !pace.isInfinite
        let soon = news.pushed > told.pushed        // a push: my friends' twins should cheer while it's news
        let ready = detail ? max(lastSent.addingTimeInterval(max(soon ? 20 : detailEvery, pace)), whenLeft(allowance.spare + 1)) : whenLeft(1)
        if let quiet = quietUntil, now < quiet {
            consider(quiet)
        } else if must || detail {
            if now >= ready {
                spend(now); told = news; toldLook = look?.look; lastSent = now; retryAt = nil
                relay?.send(news, look: look) { [weak self] status in self?.delivered(status) }
            } else {
                consider(ready)
            }
        }
        if say { consider(lastSent.addingTimeInterval(remind)) }
        if let retryAt { consider(retryAt) }

        // My friends: each busy until their lease runs out, and quiet since their last "idle" or since a
        // lapsed "busy" ran out. One not heard from in two days has moved on (or reinstalled as another).
        friends = friends.filter { now.timeIntervalSince($0.value.since) < 2 * 86400 }
        met = met.filter { friends[$0.key] != nil }
        var pals: [String: Friend] = [:]
        for (id, f) in friends {
            let live = f.until > now, mind = f.heard.mind
            if live { consider(f.until) }
            pals[id] = Friend(mind: live ? mind : Mind(mood: mind.mood), stopped: live ? nil : mind.busy ? f.until : f.since, big: f.heard.big,
                              name: f.heard.name, look: f.heard.look, heard: f.since, met: met[id] ?? f.since)
        }

        log("me: \(me.words) [\(me.doing.rawValue) \(me.mood.rawValue)]  friends: " + pals.map { "\($0.key) \($0.value.mind.words) [\($0.value.mind.doing.rawValue) \($0.value.mind.mood.rawValue)]" }.sorted().joined(separator: ", ") + "  say=\(say)")
        let crowdedUntil = crowdedAt?.addingTimeInterval(86400)                 // the menu says so for a day
        item.crowded = crowdedUntil.map { $0 > now } ?? false
        if item.crowded { consider(crowdedUntil!) }
        let host = relay?.host ?? "", many = friends.count > 1
        if let quiet = quietUntil, now < quiet {
            item.trouble = "\(host)'s daily limit is used up. Your friend\(many ? "s see" : " sees") you again at \(DateFormatter.localizedString(from: quiet, dateStyle: .none, timeStyle: .short))"
        } else {
            item.trouble = failed >= 3 ? "Can't reach \(host), so your friend\(many ? "s" : "") can't see you" : nil
        }
        item.update(me: me, stopped: me.busy ? nil : idleSince, friends: pals)

        wake?.invalidate()
        wake = next.map { after(max(1, $0.timeIntervalSince(now) + 0.2)) { [weak self] in self?.evaluate() } }
    }

    /// A message that didn't get through goes again later, after a pause that grows each time. Every so
    /// often, and whenever the relay says no, I ask it how this network's allowance is going.
    private func delivered(_ status: Int) {
        let ok = status == 200
        backoff = ok ? 15 : min(backoff * 2, 900)
        failed = ok ? 0 : failed + 1
        if ok { quietUntil = nil; sentSince += 1 } else { retryAt = Date().addingTimeInterval(backoff) }
        let asked = Date().timeIntervalSince(askedAt)
        let due = asked > netCheck.minGap && (sentSince >= netCheck.every || asked > netCheck.maxGap || (network != nil && !compared))
        if status == 429 || (ok && due) { askNetwork() }
        settle()
    }

    /// The relay allows each network so many messages a day (ntfy.sh: 250). If the count left falls
    /// faster than my own messages account for, someone else here uses it too (a friend on the same
    /// Wi-Fi, say), and my share is a half, or less with more of us there. When that's less than my own allowance could spend before the
    /// count starts over, half of it is spread out over what can wait, and the other half kept for
    /// "busy", "idle" and the reminders; nearly gone, those stretch out too; gone, nothing goes.
    private func askNetwork() {
        askedAt = Date()
        let counted = sentSince
        relay?.quota { [weak self] left, resets in
            guard let self else { return }
            guard let left, let resets, resets > Date(), resets < Date().addingTimeInterval(2 * 86400) else { self.pace = 0; self.refill(every: allowance.every); return }   // not ntfy, or it isn't saying
            if let before = self.network, abs(before.resets.timeIntervalSince(resets)) < 300 {
                let others = before.left - left - counted     // what everyone else here sent meanwhile
                if others > 2 {         // someone else uses it too: two of us, or, once I've sent enough to tell, as many as they sent of mine
                    let guess = counted >= 5 ? 1 + Int((Double(others) / Double(counted)).rounded()) : 2
                    self.sharers = max(self.sharers, min(6, max(2, guess)))
                }
                self.compared = true
            } else {
                self.sharers = 1        // a new day
            }
            self.network = (left, resets); self.sentSince -= counted
            let span = resets.timeIntervalSinceNow, mine = Double(left / self.sharers) - allowance.spare
            let enough = mine >= self.left(Date()) + span / allowance.every      // as much as my own allowance could spend by then
            self.pace = enough ? 0 : mine >= 2 ? span / (mine / 2) : .infinity
            self.tight = !enough && mine < span / tightBelow
            // Plenty left: refill fast enough to spend my share by then, beyond what's in hand already.
            self.refill(every: enough ? min(allowance.every, max(allowance.fastest, span / max(1, mine - self.left(Date())))) : allowance.every)
            if left == 0 { self.quietUntil = resets.addingTimeInterval(60); self.retryAt = self.quietUntil }
            log("network: \(left) left, resets in \(Int(span / 60)) min, sharing \(self.sharers), pace \(self.pace.isInfinite ? "none" : String(Int(self.pace))), tight \(self.tight), refill \(Int(self.every))")
            self.settle()
        }
    }

    /// Reads what's new in each live session's log, and deletes stale ones.
    private func liveSessions(_ now: Date) -> [(id: String, touched: Date)] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .creationDateKey, .fileSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: busyDir, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
        let live: [(id: String, touched: Date)] = files.compactMap { file in
            guard let facts = try? file.resourceValues(forKeys: keys), let touched = facts.contentModificationDate else { return nil }
            guard now.timeIntervalSince(touched) < staleAfter else { try? FileManager.default.removeItem(at: file); return nil }
            let id = file.lastPathComponent
            var session = sessions[id] ?? Session()
            if session.born != facts.creationDate || UInt64(facts.fileSize ?? 0) < session.offset {   // a new turn's log
                session.born = facts.creationDate; session.offset = 0
            }
            if let handle = try? FileHandle(forReadingFrom: file) {
                try? handle.seek(toOffset: session.offset)
                let fresh = (try? handle.readToEnd()) ?? Data()
                try? handle.close()
                if let end = fresh.lastIndex(of: 0x0A) {                                              // whole lines only
                    session.offset += UInt64(end + 1)
                    for line in String(decoding: fresh[...end], as: UTF8.self).split(separator: "\n") { session.apply(String(line)) }
                }
            }
            sessions[id] = session
            return (id, touched)
        }
        if sessions.count > 60 { sessions = sessions.filter { id, _ in live.contains { $0.id == id } } }
        return live
    }

    @objc private func willSleep() {
        let now = Date()
        if let since = workingSince { worked += now.timeIntervalSince(since); workingSince = nil }     // asleep isn't at work
        item.pause()
        if told.busy { told = Mind(); lastSent = now; spend(now); relay?.send(told, look: look) { [weak self] status in self?.delivered(status) } }
    }

    /// Displays plugged in or out: with more than one, the twins sit level with the icons on all of
    /// them, so where they sit is no longer up to the menu.
    @objc private func screensChanged() {
        placement.isEnabled = MenuBarItem.oneScreen
        item.seat()
        item.roomier()
    }

    @objc private func didWake() {
        MenuBarItem.asleep = false
        relay?.listen()
        item.roomier()
        settle()
        if Date().timeIntervalSince(checked) > 1800 { after(20) { [weak self] in self?.checkForUpdate() } }     // (its timer doesn't count the time it slept)
    }

    @objc private func screensSlept() { MenuBarItem.asleep = true }
    @objc private func screensBack() {
        MenuBarItem.asleep = false
        after(2.5) { [weak self] in self?.item.roomier() }      // (once the menu bar is back)
    }

    private func flip(_ entry: NSMenuItem, _ flag: URL) -> Bool {
        let on = entry.state != .on
        entry.state = on ? .on : .off
        if on { try? FileManager.default.removeItem(at: flag) } else { FileManager.default.createFile(atPath: flag.path, contents: nil) }
        return on
    }

    /// Unticked, the twins float level with the other menu bar icons instead of sitting on the bar's bottom edge.
    @objc private func togglePlacement() { item.setCentered(!flip(placement, centeredFlag), animated: true) }

    /// Unticked, my friend sees the kind of work I'm doing but not the few words about it.
    @objc private func toggleSharing() {
        _ = flip(sharing, privateFlag)
        lastSent = .distantPast
        evaluate()
    }

    /// Unticked, my twin stays out all the time: asleep whenever I'm not working, with my friend's beside it whenever they are.
    @objc private func toggleShyness() { item.shy = flip(shyness, stayFlag) }

    /// Every half hour the Mac's awake, and soon after it wakes, reads one line from GitHub: the newest
    /// version's number. If it's newer than this one, it installs it then and there (and the menu offers
    /// it too, should that go wrong: a version that failed to install isn't tried again by itself for six hours).
    private var unfinished: (version: String, at: Date)?, checked = Date.distantPast
    private func checkForUpdate() {
        guard updating == nil, let url = URL(string: "https://raw.githubusercontent.com/\(repo)/main/version") else { return }
        checked = Date()
        web.dataTask(with: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)) { [weak self] data, response, _ in
            guard (response as? HTTPURLResponse)?.statusCode == 200, let data, data.count <= 16 else { return }
            let newest = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !newest.isEmpty, newest.allSatisfy({ "0123456789.".contains($0) }) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.updating == nil else { return }
                let newer = newest.compare(self.version, options: .numeric) == .orderedDescending
                self.update.title = "Update to \(newest)"
                self.update.isHidden = !newer
                if newer, self.unfinished.map({ $0.version != newest || Date().timeIntervalSince($0.at) > 6 * 3600 }) ?? true { self.install(newest) }
            }
        }.resume()
    }
    @objc private func runUpdate() { install(nil) }

    /// Fetches the newest Braincell and installs it over this one, just as the line in the README
    /// does. It runs in a session of its own, because installing stops this app partway through.
    private func install(_ newest: String?) {
        let command = "exec >/dev/null 2>\"$0\"; d=$(mktemp -d) && GIT_TERMINAL_PROMPT=0 git clone -q --depth 1 https://github.com/\(repo) \"$d\" && \"$d/install.sh\"; s=$?; rm -rf \"$d\"; exit $s"
        let arguments = ["/bin/sh", "-c", command, home.appendingPathComponent("update.log").path].map { strdup($0) } + [nil]
        defer { arguments.forEach { free($0) } }
        var how: posix_spawnattr_t?, pid: pid_t = 0
        posix_spawnattr_init(&how)
        posix_spawnattr_setflags(&how, Int16(POSIX_SPAWN_SETSID))
        defer { posix_spawnattr_destroy(&how) }
        guard posix_spawn(&pid, "/bin/sh", nil, &how, arguments, environ) == 0 else { return }
        update.title = "Updating…"
        update.isEnabled = false
        let done = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        done.setEventHandler { MainActor.assumeIsolated { [weak self] in
            var status: Int32 = 0
            waitpid(pid, &status, 0)
            self?.update.title = "Couldn't update. Try again"      // had it worked, this app would have been replaced by now
            if let newest { self?.unfinished = (newest, Date()) }
            self?.update.isEnabled = true
            self?.updating = nil
        } }
        done.resume()
        updating = done
    }

    @objc private func remove() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Remove Braincell?"
        alert.informativeText = "This removes the app, its login item, and its Claude Code hooks from this Mac."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        relay?.send(Mind(), look: look) { [weak self] _ in self?.uninstall() }      // a goodbye first, so my twin doesn't linger on my friends' Macs
        after(3) { [weak self] in self?.uninstall() }
    }

    private var leaving = false
    private func uninstall() {
        guard !leaving else { return }
        leaving = true
        let script = Process()
        script.executableURL = URL(fileURLWithPath: "/bin/sh")
        script.arguments = [home.appendingPathComponent("uninstall.sh").path]
        try? script.run()      // its last step stops this app
    }
}

// MARK: - Main

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)     // no Dock icon, no windows
    let delegate = App()
    if CommandLine.arguments.contains("--demo") || CommandLine.arguments.contains("--squabble") { demo() } else { app.delegate = delegate }
    withExtendedLifetime(delegate) { app.run() }
}
