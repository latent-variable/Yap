import Foundation

/// Decides when speech that has arrived may be played. On a busy Mac speech can be made
/// slower than it is heard, and then it has to stop somewhere: this puts the stops
/// between phrases, each as short as it can be.
///
/// No audio and no clock of its own: `AudioPlayer` holds it on its queue, tests run it.
struct SpeechCushion {
    /// Enough to begin with while speech is made fast enough, in seconds.
    var start = 0.35
    /// How fast it is listened to.
    var rate = 1.0

    /// Seconds in hand, as they are heard, before going on after running dry inside a
    /// phrase, or before starting when speech is being made slowly.
    static let refill = 3.0
    /// Never hold more than this, whether or not a phrase has ended in it. Under
    /// `AudioPlayer.maxQueuedSeconds`, or the stream would wait for the player and the
    /// player for the stream.
    static let most = 8.0
    /// This long this quiet is between phrases. A word can close for up to about 0.1 s.
    private static let quietSamples = 2880, quietLevel: Float = 0.008
    /// Nothing at all, this long, is the pause the backend puts after a sentence, however
    /// short the user has set it.
    private static let silentSamples = 1200
    /// Made this much faster than heard is fast enough.
    private static let margin = 1.3

    private var held: [Float] = []
    private var whole = 0           // how much of `held` ends with a phrase
    private var quiet = 0           // samples of quiet at its end
    private var silent = 0          // samples of nothing at all at its end
    private var cut = false         // what was handed over last ends inside a phrase
    private var waiting = true      // nothing plays until there is enough in hand
    private var dry = false         // ... because it ran out, not because it is the start
    private var through = false     // the first phrase is played as it comes

    // How fast speech is made, measured as it arrives. `slow` is kept from one read to
    // the next: at the start of a read there is nothing yet to measure.
    private var made = 0.0, spent = 0.0, last = 0.0, full = false
    private(set) var slow = false

    var heldSamples: Int { held.count }
    private var fast: Bool { made >= spent * rate * Self.margin }
    private var enough: Double { min(Self.refill * rate, Self.most) }

    /// A new read, asked for at `now`.
    mutating func begin(at now: Double) {
        judge()
        (held, whole, quiet, silent) = ([], 0, 0, 0)
        (waiting, dry, through, cut) = (true, false, false, false)
        (made, spent, last, full) = (0, 0, now, false)
    }

    /// Less than a second says more about the start of the engine than about its speed.
    private mutating func judge() { if made >= 1 { slow = !fast } }

    /// `samples` arrived; returns what to play now. `queued`: seconds that wait to be heard.
    mutating func feed(_ samples: [Float], at now: Double, queued: Double) -> [Float] {
        // While the player is full the stream stands still, and that is not slowness.
        if !full {
            spent += now - last
            made += Double(samples.count) / 24000
        }
        last = now
        full = queued + Double(held.count + samples.count) / 24000 > AudioPlayer.maxQueuedSeconds

        let before = whole
        for x in samples {
            held.append(x)
            quiet = abs(x) < Self.quietLevel ? quiet + 1 : 0
            silent = x == 0 ? silent + 1 : 0
            if quiet >= Self.quietSamples || silent >= Self.silentSamples { whole = held.count }
        }
        if waiting {
            // Between two phrases a pause is a breath: the next one is played once it is there.
            let ready = dry && !cut ? whole > 0 : Double(whole) / 24000 >= enough
            if !dry && Double(held.count) / 24000 >= start && (!slow || fast) {
                // As soon as ever: the rest of this phrase is made already, and on its way.
                waiting = false
                through = true
                return take(held.count)
            }
            guard ready || Double(held.count) / 24000 >= Self.most else { return [] }
            waiting = false
            return take(ready ? whole : held.count)
        }
        if through {
            if whole == before { return take(held.count) }
            through = false
        }
        return take(Double(held.count - whole) / 24000 >= Self.most ? held.count : whole)
    }

    /// Everything handed over has been heard, and more is coming.
    mutating func ranDry() {
        (waiting, dry, through) = (true, true, false)
    }

    /// Nothing more comes; returns what is left to play.
    mutating func end() -> [Float] {
        judge()
        waiting = false
        return take(held.count)
    }

    private mutating func take(_ n: Int) -> [Float] {
        guard n > 0 else { return [] }
        defer {
            held.removeFirst(n)
            whole = max(0, whole - n)
        }
        cut = n > whole
        return Array(held[..<n])
    }
}
