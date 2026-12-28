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
    /// Silence written before playback starts: enough for the first piece.
    static let prefill = 2.1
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
        attempts = 0
        nextAttempt = now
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
