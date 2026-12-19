import SwiftUI
import Vision
@main @MainActor enum Preview {
    static func main() throws {
        let app=NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.applicationIconImage=NSImage(contentsOfFile:"build/Icon.png")
        let host=Host.shared
        let demo="http://127.0.0.1:8966/#ABCDEFGHJKLMNPQRSTUV"
        for name in ["setup","pair"]{
            if name=="pair" {host.screen=true;host.input=true;host.running=true;host.qr=makeQR(demo)}
            let renderer=ImageRenderer(content:HostView(host:host))
            renderer.scale=1
            guard let cg=renderer.cgImage else {exit(1)}
            let bmp=NSBitmapImageRep(cgImage:cg)
            try bmp.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:"build/"+name+".png"))
            if name=="pair" {
                let request=VNDetectBarcodesRequest()
                request.symbologies=[.qr]
                try VNImageRequestHandler(cgImage:cg).perform([request])
                guard request.results?.first?.payloadStringValue==demo else {print("QR failed");exit(1)}
                print("PASS rendered pairing QR")
            }
        }
    }
}
