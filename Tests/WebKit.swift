import AppKit
import WebKit

@main @MainActor final class Smoke:NSObject,WKNavigationDelegate,WKScriptMessageHandler {
    var view:WKWebView!
    var window:NSWindow!
    static func main(){
        let app=NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let run=Smoke()
        let cfg=WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.mediaTypesRequiringUserActionForPlayback=[]
        cfg.userContentController.add(run,name:"trace")
        cfg.userContentController.addUserScript(WKUserScript(source:"""
        window.onerror=(msg)=>webkit.messageHandlers.trace.postMessage(String(msg))
        window.onunhandledrejection=e=>webkit.messageHandlers.trace.postMessage(String(e.reason))
        console.error=e=>webkit.messageHandlers.trace.postMessage(String(e))
        """,injectionTime:.atDocumentStart,forMainFrameOnly:true))
        let rect=NSRect(x:0,y:0,width:1024,height:768)
        run.window=NSWindow(contentRect:rect,styleMask:.borderless,backing:.buffered,defer:false)
        run.view=WKWebView(frame:rect,configuration:cfg)
        run.window.contentView=run.view
        run.view.navigationDelegate=run
        run.view.load(URLRequest(url:URL(string:"http://127.0.0.1:8966/#ABCDEFGHJKLMNPQRSTUV")!))
        DispatchQueue.main.asyncAfter(deadline:.now()+14){print("timeout");exit(1)}
        withExtendedLifetime(run){app.run()}
    }
    func userContentController(_ userContentController:WKUserContentController,didReceive message:WKScriptMessage){
        print(message.body)
        if message.body as? String == "PASS" {exit(0)}
    }
    func webView(_ webView:WKWebView,didFinish navigation:WKNavigation!){
        webView.evaluateJavaScript("""
        const trace=x=>webkit.messageHandlers.trace.postMessage(String(x))
        mute=true
        trace(typeof RTCPeerConnection)
        document.querySelector('#join').click()
        function checkTouch(){
          const fire=(type,id,x,y)=>video.dispatchEvent(new PointerEvent('pointer'+type,
            {pointerType:'touch',pointerId:id,clientX:x,clientY:y,button:0,cancelable:true}))
          const start=()=>{fire('down',1,412,384);fire('down',2,612,384)}
          const lift=(left,right,y)=>{fire('up',2,right,y);fire('up',1,left,y)}
          start();fire('move',1,312,384);fire('move',2,712,384);lift(312,712,384)
          const zoom=video.style.transform
          start();fire('down',3,812,384)
          fire('move',1,412,450);fire('move',2,612,450);fire('move',3,812,450)
          fire('up',3,812,450);lift(412,612,450)
          if(!zoom.includes('scale(2)') || video.style.transform!==zoom || !nav.hidden)
            throw Error('unexpected pinch or third contact: '+video.style.transform)
          fire('down',1,512,384);fire('move',1,512,434);fire('up',1,512,434)
          trace('WebKit zoomed single-finger pan: '+video.style.transform)
          if(!video.style.transform.includes('50px'))throw Error('single-finger pan failed: '+video.style.transform)
          const panned=video.style.transform
          start();fire('move',1,412,334);fire('move',2,612,334);lift(412,612,334)
          if(video.style.transform!==panned)throw Error('zoomed 2-finger scroll changed pan: '+video.style.transform)
          fire('down',1,312,384);fire('down',2,712,384);fire('move',1,412,384);fire('move',2,612,384);lift(412,612,384)
          if(video.style.transform!=='')throw Error('pinch-in zoom-out failed: '+video.style.transform)
          if(codecLabel!=='H.265 (HEVC)')throw Error('WebKit expected H.265 (HEVC), got: '+codecLabel)
          trace('WebKit codec: '+codecLabel)
          end('test');trace('PASS')
        }
        let peak=0,analyser
        const poll=setInterval(()=>{
          trace([hint.textContent,call?.pc.connectionState,call?.dc.readyState,video.videoWidth,video.currentTime,sound?.state,peak].join(' / '))
          if(call?.source && !analyser){
            analyser=sound.createAnalyser()
            call.source.connect(analyser)
            analyser.fftSize=32768;const buf=new Float32Array(32768)
            setInterval(()=>{analyser.getFloatTimeDomainData(buf);peak=Math.max(peak,...buf)},25)
          }
          if(call?.shown && video.videoWidth>0 && video.currentTime>1 && peak>.08){
            clearInterval(poll);checkTouch()
          }
        },500)
        """){_,error in if let error {print(error);exit(2)}}
    }
}
