import Foundation
@main enum PolicyTests {
    static func main(){
        var n=0
        for e:Availability.Event in [.check,.sleep,.wake] {
            for i in 0..<16 {
                let sharing=i&1>0, allowed=i&2>0, same=i&4>0, paused=i&8>0
                let d=Availability.decide(e,sharing:sharing,allowed:allowed,sameNetwork:same,paused:paused)
                if d == .start {precondition(allowed && !sharing && !paused && e == .check)}
                if sharing && (!allowed || !same || e != .check) {precondition(d == .stop)}
                if !sharing && paused {precondition(d == .idle)}
                if sharing && same && allowed && e == .check {precondition(d == .idle)}
                if !sharing && !paused && allowed && e == .check {precondition(d == .start)}
                n+=1
            }
        }
        print("PASS lifecycle matrix",n)
    }
}
