import UIKit
import WebKit

/// EXPERIMENTAL in-keyboard microphone capture via a hidden WKWebView
/// (technique from stephancill/ios-keyboard-dictation, MIT — see README).
///
/// A keyboard extension cannot use AVAudioEngine/the microphone
/// directly, but it can host a WKWebView, and WebKit captures media in
/// its own processes: `getUserMedia` inside the page holds the mic and
/// streams raw PCM back to native code. This could one day remove the
/// background session (and its orange dot) entirely — but it is an
/// unofficial workaround Apple may break in any iOS update, so it is
/// OFF by default behind a toggle and the session architecture remains
/// the fallback. Audio never leaves the device: chunks go over the
/// loopback socket to the main app's tinyasr, same as session audio.
final class WebAudioCapture: NSObject, WKScriptMessageHandler, WKUIDelegate, WKNavigationDelegate {
    var onAudio: ((Data, Double) -> Void)?   // 16kHz Int16 PCM, rms 0...1
    var onEvent: ((String) -> Void)?
    private(set) var isCapturing = false
    private var webView: WKWebView?
    private var heartbeat: Timer?
    private weak var hostView: UIView?
    private var pageReady = false
    private var pendingStart = false

    /// Must be called with the keyboard's view; the web view has to
    /// stay in the window hierarchy (1x1, alpha 0.01 — not hidden or
    /// detached, or WebKit throttles it as inactive).
    func attach(to view: UIView) {
        hostView = view
        guard webView == nil else { return }
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(self, name: "capture")
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1),
                           configuration: config)
        wv.alpha = 0.01
        wv.isUserInteractionEnabled = false
        wv.uiDelegate = self
        wv.navigationDelegate = self
        view.addSubview(wv)
        webView = wv
        // getUserMedia needs a secure context: load inline HTML with an
        // https base URL that is never fetched.
        loadPage(wv)
    }

    private func loadPage(_ wv: WKWebView) {
        pageReady = false
        // getUserMedia needs a secure context: inline HTML, https base
        // URL that is never fetched. Fresh page per dictation: after
        // stopCapture() closes the AudioContext/stops tracks, a second
        // getUserMedia on the same page silently captures nothing
        // (Rabee: first recording works, second doesn't).
        wv.loadHTMLString(Self.page, baseURL: URL(string: "https://hams.invalid/"))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageReady = true
        if pendingStart { pendingStart = false; beginCapture(webView) }
    }

    func start() {
        guard let webView = webView else { onEvent?("web capture: no webview"); return }
        if webView.superview == nil, let hostView = hostView { hostView.addSubview(webView) }
        isCapturing = true
        if pageReady { beginCapture(webView) }
        else { pendingStart = true; loadPage(webView) }
        // Dead-man's switch: page stops the mic if heartbeats stop
        // (keyboard dismissed/crashed).
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.webView?.evaluateJavaScript("captureHeartbeat()", completionHandler: nil)
        }
    }

    private func beginCapture(_ webView: WKWebView) {
        webView.evaluateJavaScript("startCapture()") { [weak self] _, error in
            if let error = error { self?.onEvent?("web capture start error: \(error.localizedDescription)") }
        }
    }

    func stop() {
        isCapturing = false
        heartbeat?.invalidate(); heartbeat = nil
        pendingStart = false
        // Explicitly stop tracks BEFORE anything else: previously stop()
        // only reloaded the page and never called JS stopCapture(), so
        // WebKit could keep the mic (orange dot) alive after dictation.
        // Then destroy the web view entirely — a fresh one is created on
        // next attach(), guaranteeing no stream survives between
        // dictations and the dot goes off immediately on stop.
        guard let wv = webView else { return }
        webView = nil
        pageReady = false
        wv.evaluateJavaScript("stopCapture()") { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                wv.stopLoading()
                wv.removeFromSuperview()
            }
        }
        // Safety net if JS evaluation never returns.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            wv.stopLoading()
            wv.removeFromSuperview()
        }
    }

    // Grant the mic without WebKit's per-origin prompt (the app's own
    // microphone permission still applies).
    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(type == .microphone ? .grant : .deny)
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        switch type {
        case "audio":
            guard isCapturing, let b64 = body["data"] as? String,
                  let data = Data(base64Encoded: b64) else { return }
            onAudio?(data, (body["rms"] as? NSNumber)?.doubleValue ?? 0)
        case "started":
            onEvent?("web capture started (getUserMedia granted in keyboard)")
        case "error":
            isCapturing = false
            onEvent?("web capture error: \(body["message"] as? String ?? "unknown")")
        default:
            break
        }
    }

    private static let page = """
    <!doctype html><html><body><script>
    let stream=null, ctx=null, processor=null, lastBeat=0, watchdog=null;
    function post(m){ window.webkit.messageHandlers.capture.postMessage(m); }
    function encode(int16){
      let bytes=new Uint8Array(int16.buffer), bin='';
      for(let i=0;i<bytes.length;i+=8192){
        bin+=String.fromCharCode.apply(null, bytes.subarray(i,i+8192));
      }
      return btoa(bin);
    }
    async function startCapture(){
      try{
        if(stream||ctx){ stopCapture(); }
        if(navigator.audioSession){ try{ navigator.audioSession.type='play-and-record'; }catch(e){} }
        stream=await navigator.mediaDevices.getUserMedia({audio:{
          echoCancellation:true, noiseSuppression:true, autoGainControl:true}});
        ctx=new (window.AudioContext||window.webkitAudioContext)();
        if(ctx.state==='suspended'){ await ctx.resume(); }
        const source=ctx.createMediaStreamSource(stream);
        processor=ctx.createScriptProcessor(4096,1,1);
        const ratio=ctx.sampleRate/16000;
        processor.onaudioprocess=event=>{
          const input=event.inputBuffer.getChannelData(0);
          const outLen=Math.floor(input.length/ratio);
          const out=new Int16Array(outLen);
          let sum=0;
          for(let i=0;i<outLen;i++){
            const start=Math.floor(i*ratio), end=Math.min(input.length,Math.floor((i+1)*ratio));
            let acc=0; for(let j=start;j<end;j++) acc+=input[j];
            const v=acc/Math.max(1,end-start);
            sum+=v*v;
            out[i]=Math.max(-32768,Math.min(32767,Math.round(v*32767)));
          }
          post({type:'audio', data:encode(out), rms:Math.sqrt(sum/Math.max(1,outLen))});
        };
        source.connect(processor);
        processor.connect(ctx.destination);
        lastBeat=Date.now();
        watchdog=setInterval(()=>{ if(Date.now()-lastBeat>3000) stopCapture(); },1000);
        post({type:'started'});
      }catch(e){ post({type:'error', message:String(e&&e.message||e)}); }
    }
    function captureHeartbeat(){ lastBeat=Date.now(); }
    function stopCapture(){
      if(watchdog){ clearInterval(watchdog); watchdog=null; }
      if(processor){ try{processor.disconnect();}catch(e){} processor=null; }
      if(stream){ stream.getTracks().forEach(t=>{ try{t.stop();}catch(e){} }); stream=null; }
      if(ctx){ try{ctx.close();}catch(e){} ctx=null; }
      post({type:'stopped'});
    }
    </script></body></html>
    """
}
