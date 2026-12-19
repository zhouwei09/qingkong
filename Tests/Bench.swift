// Local-only synthetic AV source. This executable has no input injection or desktop capture path.
import Foundation
import CoreVideo
import CoreMedia
import AVFoundation
import AppKit
import CoreImage

let mode = CommandLine.arguments.dropFirst().first ?? "normal"
let width = Int(CommandLine.arguments.dropFirst(2).first ?? "1920") ?? 1920
let height = width * 9 / 32 * 2
let highEntropy = ProcessInfo.processInfo.environment["HIGH_ENTROPY"] == "1"
let measures = Measures()
func hostTime() -> CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }
func wallMS() -> Int64 { Int64(Date().timeIntervalSince1970*1000) }
func record(_ obj:[String:Any]) {
    var msg = obj
    msg["time"] = wallMS()
    guard let bytes = try? JSONSerialization.data(withJSONObject:msg,options:.sortedKeys) else {return}
    FileHandle.standardOutput.write(bytes+Data([10]))
}
final class Measures {
    private let lock = NSLock()
    private var timings = [Double]()
    private var bytes = 0
    func sample(_ ts:CMTime,_ size:Int) {
        let latency = (hostTime().seconds-ts.seconds)*1000
        lock.lock(); defer {lock.unlock()}
        bytes += size;timings.append(latency)
    }
    func take(_ seq:Int)->[String:Any] {
        lock.lock();defer{lock.unlock()}
        timings.sort()
        defer {bytes=0;timings.removeAll(keepingCapacity:true)}
        return ["t":"encoder","seq":seq,"frames":timings.count,"bytes":bytes,
                "encodeP50ms":timings.isEmpty ? 0:timings[timings.count/2],
                "encodeP95ms":timings.isEmpty ? 0:timings[timings.count*95/100]]
    }
}

final class Synth {
    let video:VideoEncoder
    private var pacer:FramePacer
    let width:Int
    let height:Int
    private let encodingQueue=DispatchQueue(label:"bench.video",qos:.userInteractive)
    func updateRate(_ playback:Playback) {
        encodingQueue.async {[weak self] in
            self?.video.setFrameRate(playback.fps)
            self?.video.setBitrate(playback.bitrateMbps)
            self?.pacer.changeRate(playback.fps)
        }
        videoTimer.schedule(deadline:.now()+playback.interval,repeating:playback.interval,leeway:.microseconds(300))
    }
    let stereo:Stereo
    let id:Int64
    lazy var videoTimer = DispatchSource.makeTimerSource(flags:.strict,queue:encodingQueue)
    lazy var audioTimer = DispatchSource.makeTimerSource(flags:.strict,queue:DispatchQueue(label:"bench.audio",qos:.userInteractive))
    var pool:CVPixelBufferPool!
    var highEntropyRow = [UInt8]()
    var vTick=0, aTick=0
    var base:UInt64=0
    var priorVideo = -1, priorAudio = -1
    // ScreenCaptureKit supplies float PCM sample buffers. Go through the shipping converter.
    static func audioSample(_ tone:Bool, interleaved:Bool)->CMSampleBuffer {
        let f=AVAudioFormat(commonFormat:.pcmFormatFloat32,sampleRate:48000,channels:2,interleaved:interleaved)!
        let pcm=AVAudioPCMBuffer(pcmFormat:f,frameCapacity:960)!
        pcm.frameLength=960
        for ch in 0..<2 {
            for i in 0..<960 {
                let sample:Float=tone ? Float(0.36*sin(Double(i)*Double.pi/24)):0
                if interleaved {pcm.floatChannelData![0][i*2+ch]=sample}
                else {pcm.floatChannelData![ch][i]=sample}
            }
        }
        var timing=CMSampleTimingInfo(duration:CMTime(value:1,timescale:48000),presentationTimeStamp:.zero,decodeTimeStamp:.invalid)
        var buffer:CMSampleBuffer?
        precondition(CMSampleBufferCreate(allocator:nil,dataBuffer:nil,dataReady:false,makeDataReadyCallback:nil,refcon:nil,formatDescription:f.formatDescription,sampleCount:960,sampleTimingEntryCount:1,sampleTimingArray:&timing,sampleSizeEntryCount:0,sampleSizeArray:nil,sampleBufferOut:&buffer) == noErr)
        precondition(CMSampleBufferSetDataBufferFromAudioBufferList(buffer!,blockBufferAllocator:nil,blockBufferMemoryAllocator:nil,flags:0,bufferList:pcm.audioBufferList)==noErr)
        precondition(CMSampleBufferSetDataReady(buffer!)==noErr)
        return buffer!
    }
    let silent=audioSample(false,interleaved:false)
    let tone=audioSample(true,interleaved:false)
    let interleaved=audioSample(true,interleaved:true)
    init?(_ id:Int64,width:Int,playback:Playback) {
        pacer=FramePacer(fps:playback.fps)
        self.width=width
        height=width*9/32*2
        let negotiated = id > 0 ? (VideoCodec(rawValue: peerVideoProfile(id)) ?? .h264Baseline) : .h264Baseline
        guard let video = VideoEncoder.createBest(id, width: width, height: height, fps: playback.fps, lowLatency: playback.lowLatency, bitrateMbps: playback.bitrateMbps, negotiated: negotiated) else {return nil}
        if id > 0 { notifyPeer(id, "codec \(video.codecLabel)") }
        self.video=video;self.id=id;stereo=Stereo(id)
        let attributes:[CFString:Any] = [kCVPixelBufferWidthKey:width,kCVPixelBufferHeightKey:height,
                                      kCVPixelBufferPixelFormatTypeKey:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                      kCVPixelBufferIOSurfacePropertiesKey:[:]]
        guard CVPixelBufferPoolCreate(nil,nil,attributes as CFDictionary,&pool)==kCVReturnSuccess else {return nil}
        if highEntropy {
            // Precompute a realistic high-density scrolling desktop (fine text-like columns + UI cards) producing 18-30 Mbps real-world 4K frames.
            highEntropyRow = [UInt8](repeating: 236, count: width * 2)
            var state: UInt64 = 0xA0761D6478BD642F
            for idx in 0..<highEntropyRow.count {
                state &+= 0x9E3779B97F4A7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                let glyph = (idx % 12 < 9) && ((z >> 40) & 3 == 0)
                highEntropyRow[idx] = glyph ? UInt8(36 + ((z >> 24) % 90)) : UInt8(224 + ((z >> 32) % 20))
            }
        }
        _ = measures.take(0)
        let start = DispatchTime.now() + .milliseconds(50)
        base=start.uptimeNanoseconds
        videoTimer.schedule(deadline:start,repeating:playback.interval,leeway:.microseconds(300))
        audioTimer.schedule(deadline:start,repeating:.milliseconds(20),leeway:.microseconds(300))
        videoTimer.setEventHandler { [weak self] in self?.draw() }
        audioTimer.setEventHandler { [weak self] in self?.sound() }
        videoTimer.activate();audioTimer.activate()
    }
    func stop(){videoTimer.cancel();audioTimer.cancel()}
    func draw(){
        let i=Int((max(base,DispatchTime.now().uptimeNanoseconds) - base) / 1_000_000)
        vTick+=1
        let ts=hostTime()
        if i/1000 != priorVideo {
            priorVideo=i/1000
            let now = wallMS()
            notifyPeer(id,"{\"t\":\"marker\",\"ms\":\(now),\"seq\":\(i/1000)}")
            record(measures.take(i/1000))
            record(["t":"video","ms":now,"seq":i/1000,"session":id])
        }
        var buffer:CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil,pool,&buffer)==0,let buffer else {return}
        CVPixelBufferLockBaseAddress(buffer,[])
        let stride=CVPixelBufferGetBytesPerRowOfPlane(buffer,0)
        let y=CVPixelBufferGetBaseAddressOfPlane(buffer,0)!
        let uv=CVPixelBufferGetBaseAddressOfPlane(buffer,1)!
        let uvStride=CVPixelBufferGetBytesPerRowOfPlane(buffer,1)
        let sweep = (vTick*13)%(width-128)
        if highEntropy {
            highEntropyRow.withUnsafeBytes { src in
                let base = src.baseAddress!
                // Vertical desktop scroll (8 px/frame) with crisp text rows and blank margins.
                for row in 0..<height {
                    let vRow = row + vTick * 8
                    if vRow % 24 < 10 {
                        memset(y + row * stride, 240, width)
                    } else {
                        let off = ((vRow / 24) * 53) % width
                        memcpy(y + row * stride, base + off, width)
                    }
                    if row < height/8 { memset(y + row * stride, i%1000<200 ? 235:16, width/8) }
                }
            }
            for row in 0..<(height/2) {
                let line = uv + row * uvStride
                memset(line, Int32(118 + (((row + vTick * 4) / 12) % 20)), width)
                if row < height/16 { memset(line, 128, width/8) }
            }
        } else {
            for row in 0..<height {
                let line = y+row*stride
                memset(line,Int32(32+((row/20*18+vTick*2)%180)),width)
                memset(line+sweep,225,128)
                if row < height/8 {memset(line,i%1000<200 ? 235:16,width/8)}
            }
            for row in 0..<(height/2){
                let line = uv+row*uvStride
                memset(line,Int32(80+(row/128*9+vTick)%96),width)
                if row<height/16 {memset(line,128,width/8)}
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer,[])
        pacer.capture()
        pacer.submit(buffer,to:video,at:ts)
    }
    func sound(){
        aTick=Int((max(base,DispatchTime.now().uptimeNanoseconds) - base)/1_000_000)
        if aTick/1000 != priorAudio {priorAudio=aTick/1000;record(["t":"audio","ms":wallMS(),"seq":aTick/1000,"session":id])}
        stereo.push(aTick%1000<200 ? (priorAudio%2==0 ? tone:interleaved) : silent)

    }
}

@_cdecl("hostEvent") func hostEvent(_ id:Int64,_ msg:UnsafePointer<CChar>) {
    let text=String(cString:msg)
    DispatchQueue.main.async {Bench.handle(id,text)}
}
@main struct Bench {
    static var session:Int64=0
    static var current:Synth?
    static func handle(_ id:Int64,_ text:String){
        if text.hasPrefix("open ") {
            current?.stop();current=nil;session=id;setInbox(id,FileManager.default.currentDirectoryPath+"/build/bench-inbox");record(["t":"connected","session":id]);return
        }
        guard session==id else {return}
        if text=="closed" {
            current?.stop();current=nil;session=0;record(["t":"closed","session":id]);return
        }
        if mode=="settings" && text.hasPrefix("received ") {
            let file=String(text.dropFirst(9))
            let path=FileManager.default.currentDirectoryPath+"/build/bench-inbox/"+file
            record(["t":"file","name":file,"offered":offerFile(id,path)==1])
            return
        }
        if mode=="settings" && text=="file-cancelled" {
            record(["t":"file-cancelled"])
            notifyPeer(id,"{\"t\":\"file-cancelled\"}")
            return
        }
        guard let m=try? JSONSerialization.jsonObject(with:Data(text.utf8)) as? [String:Any] else {return}
        if m["t"] as? String == "ping",let ms=m["ms"] as? Int {notifyPeer(id,"pong \(ms)");return}
        if mode=="settings", m["t"] as? String == "clipGet" {
            let text = (m["multiline"] as? Bool == true) ? "第一行\\n第二行\\n轻控测试" : "轻控 HTTP 剪贴板测试 123"
            notifyPeer(id,"{\"t\":\"clip\",\"text\":\"\(text)\"}")
            return
        }
        if mode=="settings", m["t"] as? String == "testSendFile" {
            let size = max(1024 * 1024, min(32 * 1024 * 1024, m["size"] as? Int ?? 12 * 1024 * 1024))
            let dir = FileManager.default.currentDirectoryPath + "/build/bench-inbox"
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let path = dir + "/下行取消测试.bin"
            try? Data(repeating: 0x4b, count: size).write(to: URL(fileURLWithPath: path))
            let ok = offerFile(id, path) == 1
            record(["t":"testSendFile","size":size,"offered":ok])
            return
        }
        if m["t"] as? String == "play" {
            let playback=Playback(m)
            let requested=mode=="settings" ? playback.width:width
            if let current,current.width==requested {
                current.updateRate(playback)
                record(["t":"rate","fps":playback.fps])
                return
            }
            current?.stop()
            current=Synth(id,width:requested,playback:playback)
            if mode=="settings" {notifyPeer(id,"cursor 0.4 0.5")}
            record(["t":"play","session":id,"ok":current != nil])
            if current==nil {notifyPeer(id,"failed")}
        } else if mode=="settings", m["t"] as? String == "detail",let req=DetailRequest(m),let current {
            let w=current.width,h=current.height
            let ctx=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor.white);ctx.fill(CGRect(x:0,y:0,width:w,height:h))
            let line=CTLineCreateWithAttributedString(NSAttributedString(string:"轻控  原图文字测试  0123456789",attributes:[.font:NSFont.systemFont(ofSize:22),.foregroundColor:NSColor.black]))
            for y in stride(from:25,to:h,by:42) {
                for x in stride(from:10,to:w,by:380) {
                    ctx.textPosition=CGPoint(x:x,y:y);CTLineDraw(line,ctx)
                }
            }
            req.send(CIImage(cgImage:ctx.makeImage()!),to:id)
        } else {notifyPeer(id,text)}
    }
    // Virtual monotonic clock. Capture arrives 3 ms before a target timer tick.
    static func testCadence() {
        for fps in [30,60,120] {
            for source in [1,15,30,60,120] {
                var clock=FramePacer(fps:fps)
                var total=0,repeated=0,immediate=0
                func attempt(_ t:Double, incoming:Bool) {
                    if incoming { clock.capture() }
                    guard clock.due(t,sync:false) else {return}
                    if !clock.fresh {repeated+=1}
                    if incoming {immediate+=1}
                    total+=1
                    clock.submitted(t)
                }
                for index in 0..<1200 {
                    let t=100.0+Double(index)/120
                    if index % (120/source)==0 { attempt(t-0.003,incoming:true) }
                    if index % (120/fps)==0 { attempt(t,incoming:false) }
                }
                record(["source":source,"fps":fps,"duration":10,"submitted":total,"repeat":repeated,"immediate":immediate])
                precondition(total-repeated==min(source,fps)*10)
                precondition(source==1 ? repeated<=10 : repeated==0)
                precondition(immediate==min(source,fps)*10)
            }
        }
        var clock=FramePacer(fps:30)
        clock.capture()
        precondition(clock.due(10,sync:false))
        clock.submitted(10)
        clock.capture()
        precondition(!clock.due(10.005,sync:false))
        clock.changeRate(120)
        precondition(clock.due(10.009,sync:false))
        clock.submitted(10.009)
        precondition(clock.due(10.010,sync:true))
        // A full hardware encoder must not swallow the pending keyframe.
        precondition(clock.due(10.011,sync:false) && clock.force)
        clock.submitted(10.011)
        precondition(!clock.due(10.2,sync:false) && !clock.force)
        precondition(clock.due(10.52,sync:false))
        clock.submitted(10.52)
        clock.capture()
        precondition(clock.due(10.521,sync:false))
        // Verify DetailRequest dirtyRects filtering (CFDictionary, NSValue, NSNumber rejection, downscaled top-left, fail-safe nil).
        let viewport = CGRect(x: 600, y: 300, width: 720, height: 480)
        let frame = CGSize(width: 1920, height: 1080)
        let statusBarDict = CGRect(x: 1750, y: 0, width: 150, height: 36).dictionaryRepresentation
        let cursorBlinkVal = NSValue(rect: NSRect(x: 40, y: 900, width: 16, height: 28))
        let parsedDisjoint = DesktopStream.parseDirtyRects([statusBarDict, cursorBlinkVal])
        precondition(parsedDisjoint?.count == 2)
        precondition(DesktopStream.parseDirtyRects([NSNumber(value: 42)]) == nil)
        precondition(DesktopStream.parseDirtyRects([NSValue(point: NSPoint(x: 1, y: 2))]) == nil)
        precondition(!DesktopStream.detailAffected(detailRect: viewport, dirtyRects: parsedDisjoint, frameSize: frame, contentScale: 1.0))
        precondition(!DesktopStream.detailAffected(detailRect: viewport, dirtyRects: [], frameSize: frame, contentScale: 1.0))
        precondition(DesktopStream.detailAffected(detailRect: viewport, dirtyRects: nil, frameSize: frame, contentScale: 1.0))
        precondition(DesktopStream.detailAffected(detailRect: viewport, dirtyRects: [CGRect(x: 700, y: 400, width: 80, height: 30)], frameSize: frame, contentScale: 1.0))
        precondition(!DesktopStream.detailAffected(detailRect: viewport, dirtyRects: [CGRect(x: 3500, y: 0, width: 300, height: 60)], frameSize: frame, contentScale: 0.5))
        precondition(DesktopStream.detailAffected(detailRect: viewport, dirtyRects: [CGRect(x: 1300, y: 700, width: 200, height: 100), CGRect(x: 3500, y: 0, width: 300, height: 60)], frameSize: frame, contentScale: 0.5))
        // Downscaled top-left quadrant edit whose unscaled rect still fits within frameSize must NOT be missed.
        let topLeftView = CGRect(x: 0, y: 0, width: 800, height: 500)
        precondition(DesktopStream.detailAffected(detailRect: topLeftView, dirtyRects: [CGRect(x: 900, y: 400, width: 40, height: 24)], frameSize: frame, contentScale: 0.5))
        precondition(!DesktopStream.detailAffected(detailRect: viewport, dirtyRects: [CGRect(x: 1750, y: 0, width: 150, height: 30)], frameSize: frame, contentScale: 0.5))
        // Verify DesktopStream idle-backoff decision matrix, 0.85x capture frame interval, and SettleScheduler.
        precondition(!DesktopStream.shouldIdle(now: 10.4, lastUpdate: 10.0, cursorActiveUntil: 9.0, cursorMoved: false, hasPendingFrame: false))
        precondition(!DesktopStream.shouldIdle(now: 11.0, lastUpdate: 10.0, cursorActiveUntil: 9.0, cursorMoved: true, hasPendingFrame: false))
        precondition(!DesktopStream.shouldIdle(now: 11.0, lastUpdate: 10.0, cursorActiveUntil: 11.2, cursorMoved: false, hasPendingFrame: false))
        precondition(!DesktopStream.shouldIdle(now: 11.0, lastUpdate: 10.0, cursorActiveUntil: 9.0, cursorMoved: false, hasPendingFrame: true))
        precondition(DesktopStream.shouldIdle(now: 11.0, lastUpdate: 10.0, cursorActiveUntil: 10.5, cursorMoved: false, hasPendingFrame: false))
        let iv60 = DesktopStream.captureFrameInterval(for: 60)
        precondition(iv60.value == 85 && iv60.timescale == 6000)
        let iv120 = DesktopStream.captureFrameInterval(for: 120)
        precondition(iv120.value == 85 && iv120.timescale == 12000)
        var settle = SettleScheduler()
        precondition(!settle.hasPending && !settle.due(at: 10.0))
        settle.onMotion(at: 10.0)
        precondition(settle.hasPending && !settle.due(at: 10.02))
        var tSettle = 10.0
        var settleCount = 0
        for stepIv in SettleScheduler.intervals {
            tSettle += stepIv + 0.001
            precondition(settle.due(at: tSettle))
            settle.advance(at: tSettle)
            settleCount += 1
        }
        precondition(settleCount == SettleScheduler.intervals.count && !settle.hasPending && !settle.due(at: tSettle + 1.0))
        let (cw1610, ch1610) = DesktopStream.captureSize(contentRect: CGRect(x: 0, y: 0, width: 2560, height: 1600), pointPixelScale: 2.0, displayWidth: 2560, displayHeight: 1600, maxWidth: 3840)
        precondition(cw1610 * ch1610 <= 3840 * 2160 && cw1610 % 2 == 0 && ch1610 % 2 == 0)
        let (cw169, ch169) = DesktopStream.captureSize(contentRect: CGRect(x: 0, y: 0, width: 1920, height: 1080), pointPixelScale: 2.0, displayWidth: 1920, displayHeight: 1080, maxWidth: 3840)
        precondition(cw169 == 3840 && ch169 == 2160)
        // Verify real libopus Stereo DTX/silence suppression: 2 flush frames sent, rest suppressed, instant resume on audio.
        let stereo = Stereo(-1)
        let silentBuf = Synth.audioSample(false, interleaved: false)
        let toneBuf = Synth.audioSample(true, interleaved: false)
        for _ in 0..<35 { stereo.push(silentBuf) }
        precondition(stereo.transmittedFrames == 2 && stereo.suppressedFrames == 33,
                     "expected 2 flush + 33 suppressed silent frames, got tx=\(stereo.transmittedFrames) sup=\(stereo.suppressedFrames)")
        for _ in 0..<5 { stereo.push(toneBuf) }
        precondition(stereo.transmittedFrames == 7 && stereo.suppressedFrames == 33,
                     "expected instant audio resume, got tx=\(stereo.transmittedFrames) sup=\(stereo.suppressedFrames)")
        record(["t":"PASS cadence"])
    }
    static func main(){
        if mode=="cadence" {testCadence();return}
        // Independent hardware load for reproducing contention, with no listener.
        if mode=="load" {
            guard let s=Synth(-1,width:3840,playback:Playback(["fps":60])) else {exit(1)}
            record(["t":"load","width":3840,"fps":60])
            DispatchQueue.main.asyncAfter(deadline:.now()+25){s.stop();exit(0)}
            dispatchMain()
        }
        guard ["normal","settings"].contains(mode), (640...3840).contains(width), width%2==0 else {exit(2)}
        guard startLink("127.0.0.1","ABCDEFGHJKLMNPQRSTUV")==1 else {record(["error":"port"]);exit(1)}
        record(["t":"ready","mode":mode,"width":width,"height":height])
        let input=DispatchSource.makeSignalSource(signal:SIGUSR1,queue:.main)
        signal(SIGUSR1,SIG_IGN)
        input.setEventHandler {
            StopHost()
            record(["t":"interrupt"])
            DispatchQueue.main.asyncAfter(deadline:.now()+0.5) {
                let ok=startLink("127.0.0.1","ABCDEFGHJKLMNPQRSTUV")
                record(["t":"restart","ok":ok==1])
            }
        }
        input.resume()
        withExtendedLifetime(input){dispatchMain()}
    }
}
