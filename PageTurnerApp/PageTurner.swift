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
    @FocusState private var focusedField: Field?
    private enum Field: Hashable { case host, pin }

    var body: some View {
        NavigationView {
            Form {
                Section("VeraDroid 网页管理") {
                    TextField("Kindle IP，例如 192.168.1.23", text: $remote.host)
                        .autocapitalization(.none)
                        .keyboardType(.numbersAndPunctuation)
                        .submitLabel(.done)
                        .focused($focusedField, equals: .host)
                        .onSubmit { focusedField = nil }
                    SecureField("传输网页 PIN", text: $remote.pin)
                        .keyboardType(.numberPad)
                        .submitLabel(.done)
                        .focused($focusedField, equals: .pin)
                        .onSubmit { focusedField = nil }
                }

                Section("快捷翻页") {
                    GeometryReader { geo in
                        HStack(spacing: 10) {
                            Button {
                                remote.turn("prev")
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            } label: {
                                VStack(spacing: 6) {
                                    Image(systemName: "chevron.left")
                                        .font(.title)
                                    Text("上一页")
                                        .font(.headline)
                                }
                            }
                            .frame(width: (geo.size.width - 10) * 0.25)
                            .buttonStyle(PageButtonStyle(color: .gray))

                            Button {
                                remote.turn("next")
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            } label: {
                                VStack(spacing: 6) {
                                    Image(systemName: "chevron.right")
                                        .font(.title)
                                    Text("下一页")
                                        .font(.headline.bold())
                                }
                            }
                            .frame(width: (geo.size.width - 10) * 0.75)
                            .buttonStyle(PageButtonStyle(color: Color(hex: 0x2B7BFF)))
                        }
                        .frame(width: geo.size.width, height: 130)
                    }
                    .frame(height: 130)

                    Text(remote.status)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 4)

                    if remote.isRunning {
                        Text("最近按键：\(remote.lastKey)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                }

                Section("连接与监听") {
                    Button("连接") { remote.testLogin() }
                    Button(remote.isRunning ? "停止监听" : "启动监听") {
                        if remote.isRunning { remote.stop() } else { remote.start() }
                    }
                }

                Section("按键映射") {
                    Text("音量+ 或 中间单击 → 下一页\n音量- 或 中间双击 → 上一页\n熄屏后仍可操作：保持 App 在后台运行，直接按音量键或耳机线控即可。静音模式下音量键可能无效，请用耳机线控。")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section {
                    Button("清除历史记录") { remote.clearHistory() }
                        .foregroundColor(.red)
                }
            }
            .navigationTitle("翻页遥控器")
            .toolbar {
                ToolbarItem(placement: .keyboard) {
                    Button("完成") { focusedField = nil }
                }
            }
        }
    }
}

private struct PageButtonStyle: ButtonStyle {
    let color: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(configuration.isPressed ? color.opacity(0.72) : color)
            .cornerRadius(18)
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .shadow(color: color.opacity(0.25), radius: configuration.isPressed ? 2 : 8, y: configuration.isPressed ? 1 : 4)
    }
}

private extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xff) / 255,
                  green: Double((hex >> 8) & 0xff) / 255,
                  blue: Double(hex & 0xff) / 255,
                  opacity: 1)
    }
}

class RemoteManager: ObservableObject {
    // 自动持久化：输入一次后下次打开自动填好
    @Published var host: String = "" {
        didSet { UserDefaults.standard.set(host, forKey: "pt_host") }
    }
    @Published var pin: String = ""
    @Published var isRunning = false
    @Published var status = "未启动"
    @Published var lastKey = "无"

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
    private var pendingTap: DispatchWorkItem?
    private var lastCenterTapAt = Date.distantPast
    private var lastMultiTapAt = Date.distantPast
    private var restoreWork: DispatchWorkItem?

    init() {
        host = UserDefaults.standard.string(forKey: "pt_host") ?? ""
        pin = ""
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
        c.playCommand.isEnabled = true
        c.pauseCommand.isEnabled = true
        c.nextTrackCommand.isEnabled = true
        c.previousTrackCommand.isEnabled = true
        // 中间单击：延迟 420ms；期间若收到第二次线控事件就取消，改判为上一页
        c.playCommand.addTarget { [weak self] _ in self?.onCenterTap(); return .success }
        c.pauseCommand.addTarget { [weak self] _ in self?.onCenterTap(); return .success }
        // 耳机双击/三击（或系统发来的 next/previous）直接上一页
        c.nextTrackCommand.addTarget { [weak self] _ in self?.onMultiTap("线控双击"); return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in self?.onMultiTap("线控三击"); return .success }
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

    // 中间按键：420ms 内第二次点击视为双击，取消单击并翻上一页
    private func onCenterTap() {
        let now = Date()
        if now.timeIntervalSince(lastMultiTapAt) < 0.35 { return }
        let isDouble = now.timeIntervalSince(lastCenterTapAt) < 0.38
        lastCenterTapAt = now
        if isDouble {
            onMultiTap("中间双击")
            return
        }
        scheduleSingleTap()
        restorePlaybackSoon()
    }

    private func scheduleSingleTap() {
        pendingTap?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingTap = nil
            self.turn("next")
            self.setLastKey("中间单击 → 下一页")
            self.restorePlaybackSoon()
        }
        pendingTap = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42, execute: work)
    }

    // 双击/三击：取消排队的单击，直接翻上一页；0.35s 内不重复触发
    private func onMultiTap(_ label: String) {
        let now = Date()
        if now.timeIntervalSince(lastMultiTapAt) < 0.35 { return }
        lastMultiTapAt = now
        lastCenterTapAt = .distantPast
        pendingTap?.cancel()
        pendingTap = nil
        turn("prev")
        setLastKey("\(label) → 上一页")
        restorePlaybackSoon()
    }

    private func setLastKey(_ s: String) {
        DispatchQueue.main.async { self.lastKey = s }
    }

    // 系统会把静音音频的播放/暂停交给线控，若不主动拉回来，第二次按键就收不到
    private func restorePlaybackSoon() {
        restoreWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.restorePlaybackNow() }
        restoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func restorePlaybackNow() {
        try? AVAudioSession.sharedInstance().setActive(true)
        if let p = audioPlayer {
            if !p.isPlaying { p.play() }
        } else {
            playSilence()
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "翻页遥控器", MPMediaItemPropertyArtist: "运行中"
        ]
    }

    private func keepAlive() {
        restorePlaybackSoon()
    }

    func stop() {
        audioPlayer?.stop(); audioPlayer = nil
        pendingTap?.cancel(); pendingTap = nil
        restoreWork?.cancel(); restoreWork = nil
        lastCenterTapAt = .distantPast
        lastMultiTapAt = .distantPast
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.isEnabled = false
        c.pauseCommand.isEnabled = false
        c.nextTrackCommand.isEnabled = false
        c.previousTrackCommand.isEnabled = false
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
        // 复位引起的音量变化直接忽略，不参与翻页判定
        guard !resettingVolume else { return }
        if lastVolume < 0 { lastVolume = cur; return }
        let delta = cur - lastVolume
        if abs(delta) < 0.005 { return }
        lastVolume = cur
        let dir = delta > 0 ? "next" : "prev"
        let sign = delta > 0 ? "+" : "-"
        let label = dir == "next" ? "下一页" : "上一页"
        setLastKey("音量" + sign + " → " + label)
        // 短步长内只翻一次，避免一格变化触发多次
        if Date().timeIntervalSince(lastTurnAt) < 0.25 { return }
        lastTurnAt = Date()
        turn(dir)
        // 立即把音量复位到中点并锁住，防止下一次按键因音量到顶/到底而失效
        resettingVolume = true
        setOutputVolume(0.5)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self = self else { return }
            self.lastVolume = AVAudioSession.sharedInstance().outputVolume
            self.resettingVolume = false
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
