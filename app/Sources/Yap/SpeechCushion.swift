import Foundation

/// Decides when speech that has arrived may be played. On a busy Mac speech can be made
/// slower than it is heard, and then it has to stop somewhere: this puts the stops
/// between phrases, each as short as it can be.
///
/// No audio and no clock: `AudioPlayer` holds it on its queue, tests run it.
struct SpeechCushion {
    /// Enough to begin with, in seconds.
    var start = 0.35
    /// How fast it is listened to.
    var rate = 1.0

    /// Seconds in hand, as they are heard, before going on after running dry inside a phrase.
    static let refill = 3.0
    /// Never hold more than this, whether or not a phrase has ended in it. Under
    /// `AudioPlayer.maxQueuedSeconds`, or the stream would wait for the player and the
    /// player for the stream.
    static let most = 8.0
    /// This long this quiet is between phrases. A word can close for up to about 0.1 s.
    private static let quietSamples = 2880, quietLevel: Float = 0.008
    /// Nothing at all, this long, is the pause the backend puts after a sentence, however
    /// short the user has set it. Inside a sentence it is under 1 ms.
    private static let silentSamples = 1200

    private enum State {
        case starting   // nothing has been played yet
        case first      // the first phrase is played as it comes
        case playing    // whole phrases only
        case dry        // ran out: waiting for the next phrase, or for more if it broke off
    }
    private var state = State.starting
    private var held: [Float] = []
    private var whole = 0           // how much of `held` ends with a phrase
    private var quiet = 0           // samples of quiet at its end
    private var silent = 0          // samples of nothing at all at its end
    private var cut = false         // what was handed over last ends inside a phrase

    var heldSamples: Int { held.count }

    /// A new read.
    mutating func begin() {
        (state, held, whole, quiet, silent, cut) = (.starting, [], 0, 0, 0, false)
    }

    /// `samples` arrived; returns what to play now.
    mutating func feed(_ samples: [Float]) -> [Float] {
        for x in samples {
            held.append(x)
            quiet = abs(x) < Self.quietLevel ? quiet + 1 : 0
            silent = x == 0 ? silent + 1 : 0
            if quiet >= Self.quietSamples || silent >= Self.silentSamples { whole = held.count }
        }
        let full = Double(held.count - whole) / 24000 >= Self.most
        switch state {
        case .starting:
            guard Double(held.count) / 24000 >= start else { return [] }
            // As soon as ever: the rest of this phrase is made already, and on its way.
            state = .first
            return take(held.count)
        case .first:
            if whole == 0 { return take(held.count) }
            state = .playing
            return take(whole)
        case .playing:
            return take(full ? held.count : whole)
        case .dry:
            // Between two phrases a pause is a breath: the next one is played once it is there.
            let enough = cut ? min(Self.refill * rate, Self.most) : 0
            guard full || whole > 0 && Double(whole) / 24000 >= enough else { return [] }
            state = .playing
            return take(full ? held.count : whole)
        }
    }

    /// Everything handed over has been heard, and more is coming.
    mutating func ranDry() { state = .dry }

    /// Nothing more comes; returns what is left to play.
    mutating func end() -> [Float] {
        state = .playing
        return take(held.count)
    }

    private mutating func take(_ n: Int) -> [Float] {
        guard n > 0 else { return [] }
        cut = n > whole
        let out = Array(held[..<n])
        held.removeFirst(n)
        whole = max(0, whole - n)
        return out
    }
}
