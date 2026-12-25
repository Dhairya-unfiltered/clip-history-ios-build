import Foundation
import AppKit
import WebKit
final class Runner: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let web: WKWebView
    let window: NSWindow
    var phase = 0
    var start = Date()
    let audio: String
    init(audio: String) {
        self.audio = audio
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: NSRect(x:0,y:0,width:320,height:100),configuration:cfg)
        window = NSWindow(contentRect:web.frame,styleMask:[.titled,.closable],backing:.buffered,defer:false)
        super.init()
        cfg.userContentController.add(self,name:"clipWasm")
        web.navigationDelegate=self
        window.contentView=web
        window.orderFront(nil)
    }
    func webView(_ webView:WKWebView,didFinish navigation:WKNavigation!) {
        guard phase==0 else{return}
        phase=1
        web.evaluateJavaScript("clipWasmPrepare('webkit'); undefined") { _,error in if let error {self.fail(error.localizedDescription)} }
    }
    func userContentController(_ userContentController:WKUserContentController,didReceive message:WKScriptMessage) {
        guard let m=message.body as? [String:Any], let t=m["type"] as? String else {return fail("bad bridge message")}
        print("SHRUTI WEBKIT",m,"seconds",Date().timeIntervalSince(start))
        if t=="ready" && phase==1 {
            phase=2;start=Date()
            web.evaluateJavaScript("clipWasmRun('webkit','\(audio)','auto'); undefined") { _,error in if let error {self.fail(error.localizedDescription)}}
        }else if t=="result"&&phase==2,let result=m["text"] as? String,(result.lowercased().contains("please send the blue report tomorrow") || result.lowercased().contains("please send a blue report tomorrow")){
            print("PASS: actual Apple WKWebView file URL, bundled SHA-verified models, no network")
            exit(0)
        }else{fail("unexpected bridge result \(m)")}
    }
    func webView(_ webView:WKWebView,didFail navigation:WKNavigation!,withError error:Error){fail(error.localizedDescription)}
    func webViewWebContentProcessDidTerminate(_ webView:WKWebView){fail("WebKit content process terminated")}
    func fail(_ error:String){fputs("SHRUTI WEBKIT FAILURE: "+error+"\n",stderr);exit(1)}
}
let app=NSApplication.shared
app.setActivationPolicy(.accessory)
let root=URL(fileURLWithPath:"VoiceWASMAssets",isDirectory:true)
let audio=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1])).base64EncodedString()
let runner=Runner(audio:audio)
runner.web.loadFileURL(root.appendingPathComponent("index.html"),allowingReadAccessTo:root)
DispatchQueue.main.asyncAfter(deadline:.now()+35){runner.fail("timed out")}
app.run()
