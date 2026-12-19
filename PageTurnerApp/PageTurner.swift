import SwiftUI
import AVFoundation
import MediaPlayer
import UIKit

@main
struct PageTurnerApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct ContentView: View {
    @StateObject private var remote = RemoteManager()
    var body: some View {
        NavigationView {
            Form {
                Section("VeraDroid 网页管理") {
                    TextField("Kindle IP，例如 192.168.1.23", text: $remote.host)
                        .autocapitalization(.none)
                        .keyboardType(.numbersAndPunctuation)
                    SecureField("传输网页 PIN", text: $remote.pin)
                        .keyboardType(.numberPad)
                    Button("清除历史记录") { remote.clearHistory() }
                        .foregroundColor(.red)
                }
                Section {
                    Button("测试连接") { remote.testLogin() }
                    Button(remote.isRunning ? "停止监听" : "启动监听") {
                        if remote.isRunning { remote.stop() } else { remote.start() }
                    }
                    Button("测试下一页") { remote.turn("next") }
                    Button("测试上一页") { remote.turn("prev") }
                }
                Section("状态") {
                    Text(remote.status).foregroundColor(.secondary)
                        .font(.system(.caption, design: .monospaced))
                }
                Section("按键映射") {
                    Text("音量+ / 中间按一下 = 下一页；音量- / 中间双击 = 上一页。熄屏也能用（静音模式下音量键无效，请用线控）。IP 和 PIN 会自动记住，可手动改或清除。")
                        .font(.caption)
                }
            }
            .navigationTitle("翻页遥控器")
        }
    }
}

class RemoteManager: ObservableObject {
    // 自动持久化：输入一次后下次打开自动填好
    @Published var host: String = "" {
        didSet { UserDefaults.standard.set(host, forKey: "pt_host") }
    }
    @Published var pin: String = "" {
        didSet { UserDefaults.standard.set(pin, forKey: "pt_pin") }
    }
    @Published var isRunning = false
    @Published var status = "未启动"

    private var audioPlayer: AVAudioPlayer?
    private var cookie: String?
    private var token: String?
    private var authAt = Date.distantPast
    private var lastTurnAt = Date.distantPast

    // 音量键监测（KVO 监听 outputVolume，iOS 公开的稳定方式）
    private var volumeView: MPVolumeView?
    private var volumeObservation: NSKeyValueObservation?
    private var notificationTokens: [NSObjectProtocol] = []
    private var lastVolume: Float = -1
    private var resettingVolume = false

    init() {
        host = UserDefaults.standard.string(forKey: "pt_host") ?? ""
        pin = UserDefaults.standard.string(forKey: "pt_pin") ?? ""
    }

    func clearHistory() {
        host = ""
        pin = ""
        UserDefaults.standard.removeObject(forKey: "pt_host")
        UserDefaults.standard.removeObject(forKey: "pt_pin")
        cookie = nil; token = nil
        setStatus("已清除 IP / PIN 历史")
    }

    // 容错：用户常把 http:// 或 :8080 一起粘进来，这里统一清洗成纯 IP
    private var normalizedHost: String {
        var h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = h.range(of: "://") { h = String(h[r.upperBound...]) }
        if let i = h.firstIndex(of: "/") { h = String(h[..<i]) }
        if h.hasSuffix(":8080") { h = String(h.dropLast(5)) }
        return h
    }

    private func brief(_ s: String) -> String { String(s.prefix(160)) }

    // 防抖：单击/双击偶尔被系统拆成多个事件，150ms 内只翻一次
    private func throttledTurn(_ dir: String) {
        let now = Date()
        if now.timeIntervalSince(lastTurnAt) < 0.15 { return }
        lastTurnAt = now
        turn(dir)
    }

    func testLogin() {
        ensureAuth { [weak self] ok in
            if ok { self?.setStatus("连接成功，可以翻页了") }
        }
    }

    func start() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? s.setActive(true)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "翻页遥控器", MPMediaItemPropertyArtist: "运行中"
        ]
        let c = MPRemoteCommandCenter.shared()
        // 中间按一下：正在播放时系统发 pause，暂停时发 play —— 两个都当下一页
        c.playCommand.addTarget { [weak self] _ in self?.throttledTurn("next"); return .success }
        c.pauseCommand.addTarget { [weak self] _ in self?.throttledTurn("next"); return .success }
        // 中间双击 = 上一页；三击也归到上一页
        c.nextTrackCommand.addTarget { [weak self] _ in self?.throttledTurn("prev"); return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in self?.throttledTurn("prev"); return .success }
        playSilence()
        setupVolumeKeys()
        // 回到前台/进入后台都确保静音音频在播，维持后台音频会话，熄屏也能收按键
        let t1 = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.keepAlive() }
        let t2 = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.keepAlive() }
        notificationTokens = [t1, t2]
        isRunning = true
        status = "已启动，熄屏可用"
    }

    private func keepAlive() {
        try? AVAudioSession.sharedInstance().setActive(true)
        if let p = audioPlayer, !p.isPlaying { p.play() }
    }

    func stop() {
        audioPlayer?.stop(); audioPlayer = nil
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.removeTarget(nil)
        c.pauseCommand.removeTarget(nil)
        c.nextTrackCommand.removeTarget(nil)
        c.previousTrackCommand.removeTarget(nil)
        for t in notificationTokens { NotificationCenter.default.removeObserver(t) }
        notificationTokens = []
        volumeObservation?.invalidate(); volumeObservation = nil
        volumeView?.removeFromSuperview(); volumeView = nil
        try? AVAudioSession.sharedInstance().setActive(false)
        isRunning = false; status = "已停止"
    }

    // MARK: - 音量键翻页
    // iOS 无法直接监听音量键，改用 KVO 观察 outputVolume；每次翻页后把音量悄悄拉回 0.5，
    // 这样音量不会走到头失效。音量+ = 下一页，音量- = 上一页。
    private func setupVolumeKeys() {
        let vv = MPVolumeView(frame: CGRect(x: -100, y: -100, width: 1, height: 1))
        vv.alpha = 0.01
        vv.isHidden = false
        if let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
           let win = scene.windows.first {
            win.addSubview(vv)
        }
        volumeView = vv
        lastVolume = AVAudioSession.sharedInstance().outputVolume
        volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let self = self, let new = change.newValue else { return }
            DispatchQueue.main.async { self.handleVolumeChange(new) }
        }
    }

    private func handleVolumeChange(_ cur: Float) {
        guard !resettingVolume else { return }
        if lastVolume < 0 { lastVolume = cur; return }
        let delta = cur - lastVolume
        if abs(delta) < 0.01 { return }
        lastVolume = cur
        throttledTurn(delta > 0 ? "next" : "prev")
        resettingVolume = true
        setOutputVolume(0.5)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self = self else { return }
            self.resettingVolume = false
            self.lastVolume = AVAudioSession.sharedInstance().outputVolume
        }
    }

    private func setOutputVolume(_ value: Float) {
        guard let vv = volumeView, let slider = findSlider(in: vv) else { return }
        slider.value = value
    }

    private func findSlider(in view: UIView) -> UISlider? {
        if let s = view as? UISlider { return s }
        for sub in view.subviews {
            if let s = findSlider(in: sub) { return s }
        }
        return nil
    }

    // MARK: - VeraDroid 真实协议
    // POST /login (pin=xxxx) -> Set-Cookie vdt=...
    // GET /api/state (Cookie) -> JSON token
    // POST /api/sys/page (Cookie + X-VD-Token, {"dir":"next"|"prev"})
    func turn(_ dir: String) {
        ensureAuth { [weak self] ok in
            guard let self = self, ok, let token = self.token,
                  let url = URL(string: "http://\(self.normalizedHost):8080/api/sys/page") else {
                self?.setStatus("登录失败：看“测试连接”给出的具体原因")
                return
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(token, forHTTPHeaderField: "X-VD-Token")
            if let ck = self.cookie { req.setValue(ck, forHTTPHeaderField: "Cookie") }
            URLSession.shared.dataTask(with: req) { data, resp, error in
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let body = String(data: data ?? Data(), encoding: .utf8) ?? ""
                let msg: String
                if let e = error { msg = "请求失败：\(e.localizedDescription)" }
                else if code == 200 { msg = "已翻页 \(dir)" }
                else if code == 423 { msg = "Kindle 已锁屏，先在设备上解锁" }
                else { msg = "HTTP \(code)：\(self.brief(body))" }
                self.setStatus(msg)
                if code == 401 || code == 403 || code == 423 {
                    self.cookie = nil; self.token = nil
                }
            }.resume()
        }
    }

    private func setStatus(_ s: String) {
        DispatchQueue.main.async { self.status = s }
    }

    private func cookieHeader(from http: HTTPURLResponse) -> String? {
        for (k, v) in http.allHeaderFields {
            if let key = k as? String, key.lowercased() == "set-cookie", let s = v as? String {
                for part in s.split(separator: ",") {
                    let p = String(part).trimmingCharacters(in: .whitespaces)
                    if p.hasPrefix("vdt=") { return p }
                }
            }
        }
        if let url = http.url, let cookies = HTTPCookieStorage.shared.cookies(for: url) {
            let arr = cookies.filter { $0.name == "vdt" }.map { "\($0.name)=\($0.value)" }
            if !arr.isEmpty { return arr.joined(separator: "; ") }
        }
        return nil
    }

    private func ensureAuth(_ done: @escaping (Bool) -> Void) {
        let h = normalizedHost
        guard !h.isEmpty, !pin.isEmpty else {
            setStatus("请先填 IP 和 PIN"); done(false); return
        }
        if let _ = cookie, let _ = token, Date().timeIntervalSince(authAt) < 20 * 60 {
            done(true); return
        }
        guard let url = URL(string: "http://\(h):8080/login") else {
            setStatus("IP 格式不对"); done(false); return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = "pin=\(pin)".data(using: .utf8)
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, error in
            guard let self = self else { done(false); return }
            if let e = error {
                self.setStatus("登录请求失败：\(e.localizedDescription)"); done(false); return
            }
            guard let http = resp as? HTTPURLResponse else {
                self.setStatus("登录无响应"); done(false); return
            }
            if http.statusCode != 200 {
                let b = String(data: data ?? Data(), encoding: .utf8) ?? ""
                self.setStatus("登录 HTTP \(http.statusCode)：\(self.brief(b))")
                done(false); return
            }
            let ck = self.cookieHeader(from: http)
            self.cookie = ck
            guard let stateURL = URL(string: "http://\(h):8080/api/state") else {
                done(false); return
            }
            var sr = URLRequest(url: stateURL)
            if let ck = ck { sr.setValue(ck, forHTTPHeaderField: "Cookie") }
            URLSession.shared.dataTask(with: sr) { [weak self] d, r, e in
                guard let self = self else { done(false); return }
                if let e = e {
                    self.setStatus("状态请求失败：\(e.localizedDescription)"); done(false); return
                }
                guard let sh = r as? HTTPURLResponse else { done(false); return }
                if sh.statusCode != 200 {
                    let b = String(data: d ?? Data(), encoding: .utf8) ?? ""
                    self.setStatus("取令牌 HTTP \(sh.statusCode)：\(self.brief(b))")
                    done(false); return
                }
                guard let dd = d,
                      let obj = (try? JSONSerialization.jsonObject(with: dd)) as? [String: Any],
                      let t = obj["token"] as? String else {
                    let b = String(data: d ?? Data(), encoding: .utf8) ?? ""
                    self.setStatus("令牌解析失败：\(self.brief(b))")
                    done(false); return
                }
                self.token = t
                self.authAt = Date()
                done(true)
            }.resume()
        }.resume()
    }

    private func playSilence() {
        let rate = 44100
        let ch = 1
        let bits = 16
        let byteRate = rate * ch * bits / 8
        let blockAlign = ch * bits / 8
        let dataSize = rate * 2
        var d = Data()
        d.append(contentsOf: Array("RIFF".utf8))
        d.append(contentsOf: withUnsafeBytes(of: UInt32(36 + dataSize).littleEndian) { Array($0) })
        d.append(contentsOf: Array("WAVEfmt ".utf8))
        d.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian) { Array($0) })
        d.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })
        d.append(contentsOf: withUnsafeBytes(of: Int16(ch).littleEndian) { Array($0) })
        d.append(contentsOf: withUnsafeBytes(of: Int32(rate).littleEndian) { Array($0) })
        d.append(contentsOf: withUnsafeBytes(of: Int32(byteRate).littleEndian) { Array($0) })
        d.append(contentsOf: withUnsafeBytes(of: Int16(blockAlign).littleEndian) { Array($0) })
        d.append(contentsOf: withUnsafeBytes(of: Int16(bits).littleEndian) { Array($0) })
        d.append(contentsOf: Array("data".utf8))
        d.append(contentsOf: withUnsafeBytes(of: UInt32(dataSize).littleEndian) { Array($0) })
        d.append(Data(count: dataSize))
        do {
            audioPlayer = try AVAudioPlayer(data: d)
            audioPlayer?.numberOfLoops = -1
            audioPlayer?.volume = 0
            audioPlayer?.play()
        } catch { setStatus("音频会话失败：\(error.localizedDescription)") }
    }
}
