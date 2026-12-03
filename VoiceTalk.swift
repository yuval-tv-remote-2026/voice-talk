import SwiftUI
import AVFoundation
import WebKit

// No workspace identifiers live in the source. After the in-app login the
// workspace domain, own user id and target channel are discovered and stored
// on the device only.
let CHANNEL_NAME = "iphone-voice"

@main
struct VoiceTalkApp: App {
    @StateObject private var core = Core()
    var body: some Scene {
        WindowGroup {
            ContentView(core: core)
        }
    }
}

// MARK: - Slack web session client

final class Slack {
    var token: String {
        get { UserDefaults.standard.string(forKey: "slack_tok") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "slack_tok") }
    }
    var domain: String {
        get { UserDefaults.standard.string(forKey: "slack_domain") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "slack_domain") }
    }
    var channelId: String {
        get { UserDefaults.standard.string(forKey: "slack_chan") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "slack_chan") }
    }
    var selfId: String {
        get { UserDefaults.standard.string(forKey: "slack_self") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "slack_self") }
    }
    var dcookie: String {
        get { UserDefaults.standard.string(forKey: "slack_d") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "slack_d") }
    }

    lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.httpCookieStorage = nil
        c.timeoutIntervalForRequest = 30
        return URLSession(configuration: c)
    }()

    private func esc(_ s: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    func call(_ method: String, _ params: [String: String]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "https://" + domain + ".slack.com/api/" + method)!)
        req.httpMethod = "POST"
        var p = params
        p["token"] = token
        let body = p.map { esc($0.key) + "=" + esc($0.value) }.joined(separator: "&")
        req.httpBody = body.data(using: .utf8)
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("d=" + dcookie, forHTTPHeaderField: "Cookie")
        let (data, _) = try await session.data(for: req)
        let obj = try JSONSerialization.jsonObject(with: data)
        guard let dict = obj as? [String: Any] else { throw NSError(domain: "slack", code: 1) }
        return dict
    }

    var lastError: String = ""

    func valid() async -> Bool {
        lastError = ""
        if token.isEmpty || dcookie.isEmpty || domain.isEmpty { lastError = "חסרים נתוני התחברות"; return false }
        do {
            let r = try await call("auth.test", [:])
            guard (r["ok"] as? Bool) == true else { lastError = "auth: " + ((r["error"] as? String) ?? "?"); return false }
            if let u = r["user_id"] as? String { selfId = u }
            if channelId.isEmpty {
                var cursor = ""
                for _ in 0..<10 {
                    var p: [String: String] = ["types": "private_channel", "limit": "200", "exclude_archived": "true"]
                    if !cursor.isEmpty { p["cursor"] = cursor }
                    let c = try await call("conversations.list", p)
                    if (c["ok"] as? Bool) != true { lastError = "list: " + ((c["error"] as? String) ?? "?"); return false }
                    if let chans = c["channels"] as? [[String: Any]] {
                        for ch in chans where (ch["name"] as? String) == CHANNEL_NAME && (ch["is_private"] as? Bool) == true {
                            channelId = (ch["id"] as? String) ?? ""
                        }
                    }
                    if !channelId.isEmpty { break }
                    cursor = ((c["response_metadata"] as? [String: Any])?["next_cursor"] as? String) ?? ""
                    if cursor.isEmpty { break }
                }
            }
            if channelId.isEmpty { lastError = "הערוץ iphone-voice לא נמצא (אין גישה)" }
            return !channelId.isEmpty
        } catch {
            lastError = "רשת: " + error.localizedDescription
            return false
        }
    }

    // Uploads the voice clip into the channel. Returns the Slack file id.
    func upload(_ fileURL: URL, turn: String) async throws -> String {
        let data = try Data(contentsOf: fileURL)
        let r1 = try await call("files.getUploadURLExternal", ["filename": "iphone-voice-" + turn + ".wav", "length": String(data.count)])
        guard (r1["ok"] as? Bool) == true,
              let uploadURL = r1["upload_url"] as? String,
              let fileId = r1["file_id"] as? String else {
            throw NSError(domain: "slack", code: 2, userInfo: [NSLocalizedDescriptionKey: "getUploadURL " + String(describing: r1["error"])])
        }
        var up = URLRequest(url: URL(string: uploadURL)!)
        up.httpMethod = "POST"
        up.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (_, resp) = try await session.upload(for: up, from: data)
        if let h = resp as? HTTPURLResponse, h.statusCode >= 300 {
            throw NSError(domain: "slack", code: 3, userInfo: [NSLocalizedDescriptionKey: "upload http " + String(h.statusCode)])
        }
        let filesArr: [[String: String]] = [["id": fileId, "title": "IPHONE-VOICE voice turn=" + turn]]
        let filesJSON = String(data: try JSONSerialization.data(withJSONObject: filesArr), encoding: .utf8) ?? "[]"
        let r3 = try await call("files.completeUploadExternal", [
            "files": filesJSON,
            "channel_id": channelId,
            "initial_comment": "IPHONE-VOICE voice turn=" + turn
        ])
        if (r3["ok"] as? Bool) != true {
            throw NSError(domain: "slack", code: 4, userInfo: [NSLocalizedDescriptionKey: "complete " + String(describing: r3["error"])])
        }
        return fileId
    }

    struct Reply {
        let ts: String
        let text: String
        let fileURL: String?
        var ext: String = "m4a"
    }

    // Looks for a reply from Instinct posted after `since` (unix seconds).
    func findReply(since: Double, ignoring seen: Set<String>) async throws -> Reply? {
        let r = try await call("conversations.history", [
            "channel": channelId,
            "oldest": String(format: "%.6f", since),
            "limit": "15"
        ])
        guard (r["ok"] as? Bool) == true, let msgs = r["messages"] as? [[String: Any]] else { return nil }
        for m in msgs.reversed() {
            let user = (m["user"] as? String) ?? ""
            let isBot = m["bot_id"] != nil
            // Only app/bot senders are accepted, never human users.
            if !isBot {
                if user.isEmpty || user == selfId { continue }
                let info = try? await call("users.info", ["user": user])
                let u = info?["user"] as? [String: Any]
                if (u?["is_bot"] as? Bool) != true { continue }
            }
            guard let ts = m["ts"] as? String, !seen.contains(ts) else { continue }
            let text = (m["text"] as? String) ?? ""
            var fileURL: String? = nil
            var ext = "m4a"
            if let files = m["files"] as? [[String: Any]], let f = files.first {
                fileURL = (f["url_private_download"] as? String) ?? (f["url_private"] as? String)
                if let ft = f["filetype"] as? String, !ft.isEmpty { ext = ft }
                else if let nm = f["name"] as? String, let e = nm.split(separator: ".").last { ext = String(e) }
            }
            if fileURL == nil && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            var rep = Reply(ts: ts, text: text, fileURL: fileURL)
            rep.ext = ext
            return rep
        }
        return nil
    }

    func download(_ urlString: String, ext: String = "m4a") async throws -> URL {
        var req = URLRequest(url: URL(string: urlString)!)
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.setValue("d=" + dcookie, forHTTPHeaderField: "Cookie")
        let (data, resp) = try await session.data(for: req)
        if let h = resp as? HTTPURLResponse, h.statusCode >= 300 {
            throw NSError(domain: "slack", code: 4, userInfo: [NSLocalizedDescriptionKey: "download http " + String(h.statusCode)])
        }
        if data.count < 200 || data.prefix(15).elementsEqual(Array("<!DOCTYPE html>".utf8)) || data.prefix(5).elementsEqual(Array("<html".utf8)) {
            throw NSError(domain: "slack", code: 5, userInfo: [NSLocalizedDescriptionKey: "download not audio"])
        }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("reply-" + UUID().uuidString + "." + ext)
        try data.write(to: out)
        return out
    }
}

// MARK: - Playback and speech helpers

final class DoneDelegate: NSObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    var cont: CheckedContinuation<Void, Never>?
    func finish() {
        let c = cont
        cont = nil
        c?.resume()
    }
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { finish() }
    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) { finish() }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { finish() }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { finish() }
}

// MARK: - Core loop

@MainActor
final class Core: ObservableObject {
    @Published var status: String = "מוכן"
    @Published var needLogin: Bool = false
    @Published var running: Bool = false
    @Published var showLogin: Bool = false

    let slack = Slack()
    private var loopTask: Task<Void, Never>?
    private let doneDelegate = DoneDelegate()
    private let synth = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private var rec: AVAudioRecorder?
    private var vadFloor: Float = -66
    private var diagCount = 0
    private var lastDiag = Date.distantPast
    private var keepAlive: AVAudioPlayer?

    // Silent looping audio keeps the audio session active so iOS does not suspend the app in the background.
    private func ensureKeepAlive() {
        if let k = keepAlive, k.isPlaying { return }
        let n = 8000 * 2
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + n)); d.append("WAVEfmt ".data(using: .ascii)!)
        u32(16); u16(1); u16(1); u32(8000); u32(16000); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(UInt32(n)); d.append(Data(count: n))
        if let p = try? AVAudioPlayer(data: d, fileTypeHint: "wav") {
            p.numberOfLoops = -1
            p.volume = 0.01
            p.prepareToPlay()
            p.play()
            keepAlive = p
        }
    }
    private var seenReplies = Set<String>()

    init() {
        synth.delegate = doneDelegate
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self = self else { return }
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
            Task { @MainActor in self.postDiag("interruption type=" + String(raw)) }
            if AVAudioSession.InterruptionType(rawValue: raw) == .ended {
                try? AVAudioSession.sharedInstance().setActive(true)
                Task { @MainActor in
                    self.ensureKeepAlive()
                    if let r = self.rec, !r.isRecording { _ = r.record() }
                }
            }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                if !self.running && !self.needLogin && self.slack.token.count > 0 { self.start() }
            }
        }
    }

    func start() {
        if running { return }
        running = true
        loopTask = Task { await self.mainLoop() }
    }

    func stop() {
        running = false
        loopTask?.cancel()
        loopTask = nil
        if let r = rec { r.stop(); try? FileManager.default.removeItem(at: r.url) }
        rec = nil
        player?.stop()
        keepAlive?.stop()
        keepAlive = nil
        synth.stopSpeaking(at: .immediate)
        status = "נעצר"
    }

    func credentialsFound(token: String, d: String, domain: String) {
        slack.token = token
        slack.dcookie = d
        slack.domain = domain
        slack.channelId = ""
        needLogin = false
        showLogin = false
        status = "התחברות נקלטה, בודק"
        start()
    }

    private func setupSession() {
        let s = AVAudioSession.sharedInstance()
        let opts: AVAudioSession.CategoryOptions = [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker]
        if s.category != .playAndRecord || s.categoryOptions != opts {
            try? s.setCategory(.playAndRecord, mode: .default, options: opts)
        }
        try? s.setActive(true)
        ensureKeepAlive()
    }

    func postDiag(_ m: String) {
        guard diagCount < 80, Date().timeIntervalSince(lastDiag) > 2, !slack.channelId.isEmpty else { return }
        diagCount += 1
        lastDiag = Date()
        let bg = UIApplication.shared.applicationState == .background ? "bg" : "fg"
        let msg = "IPHONE-VOICE log: " + bg + " " + m
        let sl = slack
        Task { _ = try? await sl.call("chat.postMessage", ["channel": sl.channelId, "text": msg]) }
    }

    private func say(_ text: String) async {
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: "he-IL")
        u.rate = 0.5
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            doneDelegate.cont = c
            synth.speak(u)
        }
    }

    private func playFile(_ url: URL) async {
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = doneDelegate
            player = p
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                doneDelegate.cont = c
                if !p.play() { doneDelegate.finish() }
            }
        } catch {
            status = "שגיאת השמעה: " + error.localizedDescription
            await say("לא הצלחתי להשמיע את התשובה")
        }
    }

    private func requestMic() async -> Bool {
        await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            AVAudioSession.sharedInstance().requestRecordPermission { ok in c.resume(returning: ok) }
        }
    }

    private func mainLoop() async {
        var okLogin = await slack.valid()
        var tries = 0
        while !okLogin && !slack.lastError.hasPrefix("auth:") && !slack.lastError.hasPrefix("חסרים") && tries < 4 {
            tries += 1
            status = "שגיאה זמנית: " + slack.lastError
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            okLogin = await slack.valid()
        }
        if !okLogin {
            needLogin = true
            running = false
            status = "שגיאה: " + slack.lastError
            await say("צריך להתחבר לסלאק")
            return
        }
        if !(await requestMic()) {
            running = false
            status = "אין הרשאת מיקרופון"
            return
        }
        setupSession()
        status = "מקשיב"
        await say("מקשיב")
        var failures = 0
        var stage = "record"
        var lastLog = Date.distantPast
        while running && !Task.isCancelled {
            do {
                stage = "record"
                guard let clip = try await recordTurn() else { continue }
                stage = "upload"
                status = "שולח"
                let turn = String(Int(Date().timeIntervalSince1970), radix: 36)
                let since = Date().timeIntervalSince1970 - 2
                let fileId = try await slack.upload(clip, turn: turn)
                try? FileManager.default.removeItem(at: clip)
                status = "מחכה לתשובה"
                stage = "reply"
                await waitForReply(since: since)
                stage = "cleanup"
                _ = try? await slack.call("files.delete", ["file": fileId])
                failures = 0
                setupSession()
                status = "מקשיב"
            } catch {
                failures += 1
                let ns = error as NSError
                status = "שגיאה: " + error.localizedDescription
                if (failures == 1 || failures % 20 == 0) && Date().timeIntervalSince(lastLog) > 20 {
                    lastLog = Date()
                    let bg = UIApplication.shared.applicationState == .background ? "bg" : "fg"
                    let msg = "IPHONE-VOICE log: stage=" + stage + " " + bg + " err=" + ns.domain + "/" + String(ns.code) + " " + error.localizedDescription
                    _ = try? await slack.call("chat.postMessage", ["channel": slack.channelId, "text": msg])
                }
                if stage == "record" { try? await Task.sleep(nanoseconds: 2_000_000_000) } else if failures == 1 || failures % 5 == 0 { await say("לא הבנתי") }
                if !(await slack.valid()) {
                    let le = slack.lastError
                    let authBad = le.hasPrefix("auth:") && !le.contains("ratelimited")
                    if authBad {
                        needLogin = true
                        running = false
                        status = "צריך להתחבר מחדש (" + le + ")"
                        await say("צריך להתחבר מחדש לסלאק")
                        return
                    }
                    status = "שגיאה זמנית: " + le
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                setupSession()
            }
        }
    }

    // One recorder runs for the whole session (never restarted between turns). Turns are cut out of its file.
    private func newRecorder() throws -> AVAudioRecorder {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("session-" + UUID().uuidString + ".caf")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        let r = try AVAudioRecorder(url: url, settings: settings)
        r.isMeteringEnabled = true
        if !r.record() { throw NSError(domain: "rec", code: 1, userInfo: [NSLocalizedDescriptionKey: "המיקרופון תפוס או לא התחיל"]) }
        return r
    }

    private func ensureRecorder() async throws {
        if let r = rec, r.isRecording { return }
        if let r = rec {
            if r.record() { return }
            r.stop()
            try? FileManager.default.removeItem(at: r.url)
            rec = nil
        }
        setupSession()
        do { rec = try newRecorder() } catch {
            try? await Task.sleep(nanoseconds: 700_000_000)
            setupSession()
            rec = try newRecorder()
        }
    }

    private func rotateRecorder() {
        guard let old = rec, let n = try? newRecorder() else { return }
        rec = n
        old.stop()
        try? FileManager.default.removeItem(at: old.url)
    }

    private func cutClip(_ r: AVAudioRecorder, from: Double, to: Double) async throws -> URL {
        let src = r.url
        var attempts = 0
        while true {
            let f = try AVAudioFile(forReading: src)
            let sr = f.processingFormat.sampleRate
            let s = AVAudioFramePosition(max(0, from) * sr)
            let e = AVAudioFramePosition(to * sr)
            if f.length >= e - 1600 || attempts >= 4 {
                let end = min(e, f.length)
                guard end > s + 1600 else { throw NSError(domain: "rec", code: 3, userInfo: [NSLocalizedDescriptionKey: "הקלטה קצרה מדי"]) }
                f.framePosition = s
                let n = AVAudioFrameCount(end - s)
                guard let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: n) else {
                    throw NSError(domain: "rec", code: 4, userInfo: [NSLocalizedDescriptionKey: "אין זיכרון"])
                }
                try f.read(into: buf, frameCount: n)
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("turn-" + UUID().uuidString + ".wav")
                let settings: [String: Any] = [
                    AVFormatIDKey: Int(kAudioFormatLinearPCM),
                    AVSampleRateKey: sr,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false
                ]
                do {
                    let out = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
                    try out.write(from: buf)
                }
                return url
            }
            attempts += 1
            try await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    private func recordTurn() async throws -> URL? {
        try await ensureRecorder()
        guard var cur = rec else { return nil }
        status = "מקשיב"
        var speaking = false
        var aboveCount = 0
        var silentTicks = 0
        var speechTicks = 0
        var startT = 0.0
        var tick = 0
        var settle = 6
        var winMax: Float = -160
        var runMax: Float = -160
        var silentWins = 0
        var segMax: Float = -160
        while running && !Task.isCancelled {
            try await Task.sleep(nanoseconds: 100_000_000)
            try await ensureRecorder()
            guard let r = rec else { continue }
            if r !== cur {
                cur = r
                speaking = false; aboveCount = 0; silentTicks = 0; speechTicks = 0; settle = 6
            }
            r.updateMeters()
            let avg = r.averagePower(forChannel: 0)
            let p = max(avg, r.peakPower(forChannel: 0) - 6)
            let t = r.currentTime
            tick += 1
            if p > winMax { winMax = p }
            if p > runMax { runMax = p }
            if tick % 5 == 0 { status = "מקשיב " + String(Int(p)) + " מקס " + String(Int(runMax)) + " רצפה " + String(Int(vadFloor)) }
            if tick % 30 == 0 {
                if !speaking && winMax > vadFloor + 5 {
                    postDiag("heard winMax=" + String(Int(winMax)) + " floor=" + String(Int(vadFloor)) + " thr=" + String(Int(max(vadFloor + 8, -58))) + " t=" + String(Int(t)))
                }
                if winMax < -100 {
                    silentWins += 1
                    if silentWins >= 2 { postDiag("silent mic, restarting recorder"); silentWins = 0; rotateRecorder() }
                } else { silentWins = 0 }
                winMax = -160
            }
            if settle > 0 { settle -= 1; continue }
            let threshold = max(vadFloor + 8, -58)
            if speaking && p > segMax { segMax = p }
            let eff = speaking ? max(threshold, segMax - 26) : threshold
            if p > eff {
                aboveCount += 1
                silentTicks = 0
                if aboveCount >= 3 && !speaking { speaking = true; segMax = p; startT = max(0, t - 0.9); postDiag("speech start p=" + String(Int(p)) + " thr=" + String(Int(threshold))) }
            } else {
                aboveCount = 0
                if speaking { silentTicks += 1 } else { vadFloor = vadFloor * 0.97 + p * 0.03 }
            }
            if speaking { speechTicks += 1 }
            if speaking && silentTicks >= 14 {
                if speechTicks >= 8 { postDiag("segment end t=" + String(Int(t)) + " ticks=" + String(speechTicks)); return try await cutClip(r, from: startT, to: t - 0.7) }
                speaking = false; aboveCount = 0; silentTicks = 0; speechTicks = 0
            }
            if speaking && speechTicks > 250 { return try await cutClip(r, from: startT, to: t) }
            if !speaking && t > 900 { rotateRecorder() }
        }
        return nil
    }

    private func waitForReply(since: Double) async {
        let start = Date()
        while running && !Task.isCancelled && Date().timeIntervalSince(start) < 75 {
            do {
                if let r = try await slack.findReply(since: since, ignoring: seenReplies) {
                    seenReplies.insert(r.ts)
                    if let f = r.fileURL {
                        status = "משמיע תשובה"
                        do {
                            let local = try await slack.download(f, ext: r.ext)
                            setupSession()
                            await playFile(local)
                            try? FileManager.default.removeItem(at: local)
                        } catch {
                            status = "שגיאת הורדה: " + error.localizedDescription
                            await say("לא הצלחתי להשמיע את התשובה")
                        }
                    } else {
                        var text = r.text
                        if let range = text.range(of: ":"), text.hasPrefix("REPLY") {
                            text = String(text[range.upperBound...])
                        }
                        status = "משמיע תשובה"
                        await say(text)
                    }
                    return
                }
            } catch {
                // keep polling
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        if running { await say("אין תשובה") }
    }
}

// MARK: - Slack login web view

struct SlackLoginView: UIViewRepresentable {
    let onCreds: (String, String, String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCreds: onCreds) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = WKWebsiteDataStore.default()
        cfg.defaultWebpagePreferences.preferredContentMode = .desktop
        let w = WKWebView(frame: .zero, configuration: cfg)
        w.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
        context.coordinator.web = w
        w.load(URLRequest(url: URL(string: "https://slack.com/signin")!))
        context.coordinator.startPolling()
        return w
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject {
        var web: WKWebView?
        var timer: Timer?
        let onCreds: (String, String, String) -> Void
        var done = false

        init(onCreds: @escaping (String, String, String) -> Void) { self.onCreds = onCreds }

        func startPolling() {
            timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in self?.check() }
        }

        func check() {
            guard let w = web, !done else { return }
            let js = "(function(){try{var c=JSON.parse(localStorage.getItem('localConfig_v2'));var k=Object.keys(c.teams)[0];var t=c.teams[k];return t?JSON.stringify({t:t.token,d:t.domain}):'';}catch(e){return '';}})()"
            w.evaluateJavaScript(js) { [weak self] result, _ in
                guard let self = self, !self.done, let raw = result as? String, let jd = raw.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: jd) as? [String: String],
                      let tok = obj["t"], tok.hasPrefix("xoxc-"), let dom = obj["d"], !dom.isEmpty else { return }
                w.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                    for c in cookies where c.name == "d" && c.domain.contains("slack.com") {
                        if self.done { return }
                        self.done = true
                        self.timer?.invalidate()
                        DispatchQueue.main.async { self.onCreds(tok, c.value, dom) }
                        return
                    }
                }
            }
        }
    }
}

// MARK: - UI

struct ContentView: View {
    @ObservedObject var core: Core

    var body: some View {
        VStack(spacing: 24) {
            Text(core.status)
                .font(.system(size: 34, weight: .bold))
                .multilineTextAlignment(.center)
                .padding()
            if core.needLogin {
                Button("התחברות לסלאק") { core.showLogin = true }
                    .font(.title2)
                    .buttonStyle(.borderedProminent)
            } else if core.running {
                Button("עצור") { core.stop() }
                    .font(.title2)
                    .buttonStyle(.bordered)
            } else {
                Button("התחל") { core.start() }
                    .font(.title2)
                    .buttonStyle(.borderedProminent)
            }
            Button("התחברות מחדש") { core.showLogin = true }
                .font(.footnote)
        }
        .padding()
        .sheet(isPresented: $core.showLogin) {
            SlackLoginView { tok, d, dom in core.credentialsFound(token: tok, d: d, domain: dom) }
        }
        .onAppear {
            if !core.running {
                if core.slack.token.isEmpty { core.needLogin = true; core.status = "צריך להתחבר לסלאק" } else { core.start() }
            }
        }
    }
}
