// Environment changes invalidate an existing pairing. Re-enabling is an explicit local action.
enum Availability {
    enum Event {case check, sleep, wake}
    enum Decision {case idle, start, stop}
    static func decide(_ event:Event, sharing:Bool, allowed:Bool, sameNetwork:Bool, paused:Bool)->Decision {
        if sharing && (event != .check || !allowed || !sameNetwork) {return .stop}
        if !sharing && event == .check && !paused && allowed {return .start}
        return .idle
    }
}
