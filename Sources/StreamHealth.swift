import Foundation

// AVPlayer pulls the live stream in two-second pieces and sometimes halts an AirPlay
// session although the next piece is ready. These two pure state machines keep it going:
// QueueKeeper holds a safety margin, StallWatch restarts playback quickly.
// All times are seconds of system uptime.

/// Keeps the player queue near `target` by adding silence or skipping input.
/// A fixed queue also keeps the AirPlay delay, and so the sync with the Mac, constant.
struct QueueKeeper {
    /// Two whole pieces plus a margin. The Mac is delayed by the same amount.
    static let target = 4.3
    static let tolerance = 0.5
    /// Supply both initial reads before starting instead of injecting silence mid-song.
    static let prefill = 4.1
    /// Ask AVPlayer to keep reading past the live edge. This is a read-ahead
    /// preference, not extra audio in the sync queue.
    static let readAhead = target + 2.0
    private var steady = 0

    /// Seconds of silence to add (positive) or input to skip (negative).
    /// Acts only after about a second of undisturbed playback.
    mutating func correction(queue: Double, moving: Bool) -> Double {
        guard moving, queue.isFinite else { steady = 0; return 0 }
        steady += 1
        guard steady >= 3 else { return 0 }
        guard abs(queue - Self.target) > Self.tolerance else { return 0 }
        steady = 0
        return min(6, Self.target - queue)
    }
    mutating func reset() { steady = 0 }
}

/// Decides when a silent player needs a push and when its stream must be rebuilt.
struct StallWatch {
    enum Action { case none, resume, kick, restart }
    private(set) var position = 0.0
    private var lastProgress: Double
    private var stalledAt: Double?
    private var confirmed = false
    private var stallPosition: Double?
    private var attempts = 0
    private var nextAttempt = 0.0

    init(now: Double) { lastProgress = now }
    var stalled: Bool { stalledAt != nil }

    /// The player stopped. `confirmed` when AVPlayer itself reported a stall.
    mutating func reportStall(now: Double, confirmed isStall: Bool) {
        confirmed = confirmed || isStall
        guard stalledAt == nil else { return }
        stalledAt = now
        stallPosition = nil
        // A delayed stall notification may arrive just after a transport
        // retry. Do not interrupt the same startup again a few ms later.
        nextAttempt = max(now, nextAttempt)
    }

    /// A playhead sample. Returns whether playback is moving.
    mutating func observe(_ time: Double, sampled: Double) -> Bool {
        guard time.isFinite else { return false }
        if let since = stalledAt {
            // Samples from before the stall must not count as recovery.
            guard sampled > since else { return false }
            guard let start = stallPosition else { stallPosition = time; return false }
            guard time > start + 0.05 else { return false }
            stalledAt = nil
            confirmed = false
        }
        guard time > position else { return false }
        position = time
        lastProgress = sampled
        attempts = 0
        nextAttempt = 0
        return true
    }

    mutating func step(now: Double) -> Action {
        // Choosing a speaker holds the playhead for several seconds. Only a confirmed
        // stall is rebuilt early.
        if confirmed, let since = stalledAt, now - since >= 6 { return .restart }
        if now - lastProgress > 8 { return .restart }
        guard stalled || (position > 0 && now - lastProgress >= 1), now >= nextAttempt else { return .none }
        attempts += 1
        // Starting takes a second or two. Pushing sooner would interrupt it.
        nextAttempt = now + 3
        // A stalled AVPlayer may still believe it is playing, so play alone can do nothing.
        return attempts == 1 && !stalled ? .resume : .kick
    }
}

/// Rebuilding the stream is allowed a few times in a row, not forever.
struct StallRecovery {
    static let limit = 4, window = 120.0
    private var restarts = [Double]()
    mutating func canRetry(now: Double) -> Bool {
        restarts.removeAll { now - $0 >= Self.window }
        guard restarts.count < Self.limit else { return false }
        restarts.append(now)
        return true
    }
}

/// A healthy player can be consuming silence after the process tap loses
/// its source. Only reattach a previously audible, still running source.
/// After one attempt require sustained sound before arming again.
struct CaptureWatch {
    private var audible = 0
    private var armed = false
    private var since: Double?
    private var last: Double?
    private var lastRepair = -Double.infinity
    var monitoring: Bool { armed }

    mutating func observe(now: Double, peak: Float, running: Bool, ready: Bool) -> Bool {
        defer { last = now }
        if let last, now - last > 2.5 { since = nil; audible = 0 }
        guard ready else { since = nil; audible = 0; return false }
        if peak > 0.00001 {
            since = nil
            audible = min(3, audible + 1)
            if audible == 3 { armed = true }
            return false
        }
        audible = 0
        guard armed, peak == 0, running else { since = nil; return false }
        guard let start = since else { since = now; return false }
        guard now - start >= 6, now - lastRepair >= 60 else { return false }
        lastRepair = now
        armed = false
        since = nil
        return true
    }
}

/// One snapshot for both the menu and the window. "Receiving" only describes
/// PCM reaching the player. The AirPlay picker owns receiver selection.
enum DirectState: Equatable {
    case idle, starting, access, waiting, buffering, recovering, checking, noSignal, receiving(Int)
    var startingCapture: Bool { self == .starting || self == .access }

    var title: String {
        switch self {
        case .idle: return "Ready"
        case .starting: return "Starting…"
        case .access: return "Starting…"
        case .waiting: return "Waiting for audio"
        case .buffering: return "Buffering…"
        case .recovering: return "Recovering…"
        case .checking: return "Checking input…"
        case .noSignal: return "No signal"
        case .receiving: return "Receiving audio"
        }
    }

    var detail: String {
        switch self {
        case .idle: return ""
        case .starting: return "Starting audio capture…"
        case .access: return "Check for a macOS System Audio Recording prompt. Allow access to continue."
        case .waiting: return "Play audio in a routed app."
        case .checking: return "The selected app is active but silent."
        case .noSignal: return "If music is playing, retry capture."
        case .buffering: return "Waiting for the player to start."
        case .recovering: return "Restoring the player buffer…"
        case let .receiving(db): return "Peak \(db) dBFS"
        }
    }

    var hasAudio: Bool {
        if case .receiving = self { return true }
        return false
    }
}

/// Handle silence separately from a slow player. An active process may
/// output digital silence even while paused, so offer a manual retry if
/// an automatic repair is unsafe or has already been attempted.
struct SignalMonitor {
    private var watch = CaptureWatch()
    private var silenceSince: Double?
    private var previous: Double?

    mutating func update(now: Double, input: Float, output: Int, scale: Double,
                         ready: Bool, recovering: Bool, running: Bool, canRepair: Bool)
        -> (state: DirectState, repair: Bool) {
        defer { previous = now }
        if let previous, now - previous > 2.5 { silenceSince = nil }
        let silent = input == 0 && output == 0
        let live = ready && !recovering
        let repair = watch.observe(now:now, peak:input, running:running && silent, ready:live && canRepair)
        if !live || !running || !silent { silenceSince = nil }
        if recovering { return (.recovering, false) }
        guard ready else { return (.buffering, false) }
        if output > 0 {
            return (.receiving(Int((20 * log10(Double(output)/scale)).rounded())), false)
        }
        guard running && silent else { return (.waiting, false) }
        if silenceSince == nil { silenceSince = now }
        let elapsed = now - (silenceSince ?? now)
        if repair { return (.starting, true) }
        if elapsed >= 6 { return (.noSignal, false) }
        return (elapsed >= 2 ? .checking : .waiting, false)
    }
}
