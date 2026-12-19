// Run with swiftc Sources/Control.swift Tests/touch.swift -o build/touch/validation
import Foundation

@main struct TouchValidation {
    static func main() throws {
        let box = CGRect(x: -1920,y: 0,width:1920,height:1080)
        for bad: Any in [false,true,NSNull(),"0",[],Double.infinity,Double.nan] as [Any] {
            precondition(RemoteInput.point(["x":bad,"y":0.5],in:box)==nil)
            precondition(RemoteInput.point(["x":0,"y":bad],in:box)==nil)
            precondition(RemoteInput.wheel(bad)==nil)
        }
        precondition(RemoteInput.point([:],in:box)==nil)
        precondition(RemoteInput.point(["x":-1,"y":0],in:box)==nil)
        precondition(RemoteInput.point(["x":0,"y":1.1],in:box)==nil)
        precondition(RemoteInput.point(["x":1,"y":1],in:box)==CGPoint(x:-1,y:1079))
        precondition(RemoteInput.wheel(1e300)==800)
        precondition(RemoteInput.wheel(-1e300) == -800)
        for value in [0.0,0.5,1.0] {
            let json=Data("{\"x\":\(value),\"y\":\(value),\"cmd\":true}".utf8)
            let m=try JSONSerialization.jsonObject(with:json) as! [String:Any]
            precondition(RemoteInput.validFlags(m))
            precondition(RemoteInput.point(m,in:box) != nil)
            precondition(!RemoteInput.validFlags(["cmd":value]))
        }
        for i in 0...1000 {
            let p=RemoteInput.point(["x":Double(i)/1000,"y":1-Double(i)/1000],in:box)!
            precondition(box.contains(p))
        }
        print("RemoteInput validation passed, 1001 points, invalid coordinates and flags, scroll bounds")
    }
}
