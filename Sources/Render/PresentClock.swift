import QuartzCore

/// When a drawn frame should appear, for displays that can be told (the iPad's).
enum PresentTiming: Equatable {
    /// As soon as it's drawn. Least delay; on a 120 Hz iPad a 60 fps picture's frames last anything from 8 to 25 ms.
    case immediate
    /// At a fixed time after its release (`PresentClock`). About 3 ms more, and most frames last equally long.
    case steady
    /// Never sooner than one 60 Hz frame after the one before. About 10 ms more, and practically every frame lasts
    /// 16.7 ms.
    case held

    /// Just under 1/60 s, so a frame isn't pushed to the refresh after the one it belongs on.
    static let hold: CFTimeInterval = 0.016
}

/// Gives every frame an exact time to appear: when it was released to the renderer, plus a fixed lead.
///
/// Frames reach the renderer very evenly, captured frames and generated ones alike, but the GPU takes 4–8 ms over each
/// and real frames take longer than generated ones, so neighbours land on different refreshes. The lead covers the time
/// nearly every frame needs, plus what the display needs to take it over.
///
/// Measured on an iPad Pro (M2, 120 Hz) with the capture card and frame generation: frames lasting exactly 16.7 ms went
/// from 50% to 88% with a 4 ms handover. 1 ms wasn't enough (56%) and 6 ms was worse again (64%).
struct PresentClock {
    static let handover: CFTimeInterval = 0.004
    static let history = 120
    static let longestLead: CFTimeInterval = 0.028
    /// The lead only moves when it's off by more than this: every change is itself an uneven frame.
    static let tolerance: CFTimeInterval = 0.0015

    private(set) var lead: CFTimeInterval = 0
    private var recent: [CFTimeInterval] = []

    /// Notes how long a frame took from its release until the GPU had finished it.
    mutating func finished(after seconds: CFTimeInterval) {
        guard seconds > 0, seconds < 0.1 else { return }
        recent.append(seconds)
        if recent.count > Self.history { recent.removeFirst(recent.count - Self.history) }
        guard recent.count >= 12 else { return }
        let usual = recent.sorted()[Int(Double(recent.count - 1) * 0.95)]
        let wanted = min(Self.longestLead, usual + Self.handover)
        if lead == 0 || abs(wanted - lead) > Self.tolerance { lead = wanted }
    }

    /// When a frame released at `time` should appear, or nil while there's nothing to go on yet.
    func target(releasedAt time: CFTimeInterval) -> CFTimeInterval? { lead > 0 ? time + lead : nil }
}
