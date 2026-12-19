import SwiftUI
import AVFoundation
import MediaPlayer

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
                }
                Section {
                    Button(remote.isRunning ? "停止监听" : "启动监听") {
                        if remote.isRunning { remote.stop() } else { remote.start() }
                    }
                    Button("测试下一页") { remote.turn("next") }
                    Button("测试上一页") { remote.turn("prev") }
                }
                Section("状态") {
                    Text(remote.status).foregroundColor(.secondary)
                }
                Section("用法") {
                    Text("先填 IP 和 PIN，点「启动监听」，再打开一本书。耳机线控双击 = 下一页，三击 = 上一页；蓝牙耳机/遥控器按「下一曲」/「上一曲」。音量键被 iOS 拦截，收不到。Kindle 需解锁屏幕且传输网页服务开着。")
                        .font(.caption)
                }
            }
            .navigationTitle("翻页遥控器")
        }
    }
}

class RemoteManager: ObservableObject {
    @Published var host = ""
    @Published var pin = ""
    @Published var isRunning = false
    @Published var status = "未启动"

    private var audioPlayer: AVAudioPlayer?
    private var cookie: String?
    private var token: String?
    private var authAt = Date.distantPast

    func start() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .default, options: [])
        try? s.setActive(true)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "翻页遥控器", MPMediaItemPropertyArtist: "运行中"
        ]
        let c = MPRemoteCommandCenter.shared()
        c.nextTrackCommand.addTarget { [weak self] _ in self?.turn("next"); return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in self?.turn("prev"); return .success }
        c.playCommand.addTarget { [weak self] _ in self?.turn("next"); return .success }
        playSilence()
        isRunning = true
        status = "已启动，等待耳机/遥控器按键"
    }

    func stop() {
        audioPlayer?.stop(); audioPlayer = nil
        let c = MPRemoteCommandCenter.shared()
        c.nextTrackCommand.removeTarget(nil)
        c.previousTrackCommand.removeTarget(nil)
        c.playCommand.removeTarget(nil)
        try? AVAudioSession.sharedInstance().setActive(false)
        isRunning = false; status = "已停止"
    }

    // MARK: - VeraDroid 真实协议
    // POST /login (pin=xxxx) -> Set-Cookie vdt=...
    // GET /api/state (Cookie) -> JSON token
    // POST /api/sys/page (Cookie + X-VD-Token, {"dir":"next"|"prev"})
    func turn(_ dir: String) {
        ensureAuth { [weak self] ok in
            guard let self = self else { return }
            guard ok, let token = self.token, let cookie = self.cookie,
                  let url = URL(string: "http://\(self.host):8080/api/sys/page") else {
                self.setStatus("登录失败：检查 IP / PIN / Kindle 是否解锁")
                return
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(token, forHTTPHeaderField: "X-VD-Token")
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["dir": dir])
            URLSession.shared.dataTask(with: req) { data, resp, error in
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let body = String(data: data ?? Data(), encoding: .utf8) ?? ""
                let msg: String
                if let e = error { msg = "请求失败：\(e.localizedDescription)" }
                else if code == 200 { msg = "已翻页 \(dir)" }
                else if code == 423 { msg = "Kindle 已锁屏，先在设备上解锁" }
                else { msg = "HTTP \(code)：\(body)" }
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

    private func ensureAuth(_ done: @escaping (Bool) -> Void) {
        if let _ = cookie, let _ = token, Date().timeIntervalSince(authAt) < 20 * 60 {
            done(true); return
        }
        guard !host.isEmpty, !pin.isEmpty,
              let url = URL(string: "http://\(host):8080/login") else { done(false); return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = "pin=\(pin)".data(using: .utf8)
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, error in
            guard let self = self else { done(false); return }
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200, error == nil else {
                done(false); return
            }
            let setCookie = (http.allHeaderFields["Set-Cookie"] as? String) ?? ""
            self.cookie = setCookie.split(separator: ";").first.map(String.init)
            guard let stateURL = URL(string: "http://\(self.host):8080/api/state") else {
                done(false); return
            }
            var sr = URLRequest(url: stateURL)
            sr.setValue(self.cookie, forHTTPHeaderField: "Cookie")
            URLSession.shared.dataTask(with: sr) { d, r, e in
                guard let h = r as? HTTPURLResponse, h.statusCode == 200, let d = d, e == nil else {
                    done(false); return
                }
                guard let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                      let t = obj["token"] as? String else { done(false); return }
                self.token = t
                self.authAt = Date()
                done(true)
            }.resume()
        }.resume()
    }

    private func playSilence() {
        // 用 Int 计算，写 WAV 头时再显式转成定长类型，避免 Swift 混合整型报错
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
