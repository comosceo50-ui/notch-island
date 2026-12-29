import AppKit
import SwiftUI
import IOKit.ps
import Speech
import AVFoundation
import ScreenCaptureKit
import CoreWLAN
import CoreLocation
import Security

// MARK: - 온도 센서 (Apple Silicon, 비공개 IOKit API)

final class Thermals {
    private typealias Create = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    private typealias Match = @convention(c) (AnyObject, CFDictionary) -> Int32
    private typealias Services = @convention(c) (AnyObject) -> Unmanaged<CFArray>?
    private typealias Property = @convention(c) (AnyObject, CFString) -> Unmanaged<AnyObject>?
    private typealias Event = @convention(c) (AnyObject, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
    private typealias Value = @convention(c) (AnyObject, Int32) -> Double

    private var client: AnyObject?
    private var sensors: [(name: String, service: AnyObject)] = []
    private var copyEvent: Event?
    private var floatValue: Value?

    init() {
        guard let lib = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) else { return }
        func load<T>(_ name: String, _: T.Type) -> T? {
            dlsym(lib, name).map { unsafeBitCast($0, to: T.self) }
        }
        guard let create = load("IOHIDEventSystemClientCreate", Create.self),
              let match = load("IOHIDEventSystemClientSetMatching", Match.self),
              let services = load("IOHIDEventSystemClientCopyServices", Services.self),
              let property = load("IOHIDServiceClientCopyProperty", Property.self),
              let client = create(kCFAllocatorDefault)?.takeRetainedValue() else { return }
        self.client = client
        copyEvent = load("IOHIDServiceClientCopyEvent", Event.self)
        floatValue = load("IOHIDEventGetFloatValue", Value.self)
        _ = match(client, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        let list = services(client)?.takeRetainedValue() as [AnyObject]? ?? []
        sensors = list.compactMap { s in
            guard let name = property(s, "Product" as CFString)?.takeRetainedValue() as? String else { return nil }
            return (name, s)
        }
    }

    /// 이름에 key가 들어간 센서들의 평균(°C). 없으면 nil.
    func average(_ key: String) -> Double? {
        guard let copyEvent, let floatValue else { return nil }
        let values = sensors.filter { $0.name.contains(key) }.compactMap { sensor -> Double? in
            guard let e = copyEvent(sensor.service, 15, 0, 0)?.takeRetainedValue() else { return nil }
            let v = floatValue(e, 15 << 16)
            return (v > 0 && v < 130) ? v : nil
        }
        return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }
}

// MARK: - 시스템 소리 크기 (저장하거나 전송하지 않음)

final class MusicMeter: NSObject, SCStreamOutput, SCStreamDelegate {
    var onLevel: (Double) -> Void = { _ in }
    private var capture: SCStream?
    private var busy = false

    func start() {
        guard capture == nil, !busy, CGPreflightScreenCaptureAccess() else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  let display = content.displays.first else { return }
            let config = SCStreamConfiguration()
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            let new = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                               configuration: config, delegate: self)
            do {
                try new.addStreamOutput(self, type: .audio, sampleHandlerQueue: DispatchQueue(label: "music"))
                try await new.startCapture()
                capture = new
            } catch {}
        }
    }

    func stop() {
        capture?.stopCapture { _ in }
        capture = nil
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        var sum: Float = 0
        var count = 0
        try? buffer.withAudioBufferList { list, _ in
            for channel in list {
                guard let data = channel.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let n = Int(channel.mDataByteSize) / MemoryLayout<Float>.size
                for i in 0..<n { sum += data[i] * data[i] }
                count += n
            }
        }
        guard count > 0 else { return }
        let rms = Double((sum / Float(count)).squareRoot())
        DispatchQueue.main.async { self.onLevel(rms) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.capture = nil }
    }
}

// MARK: - Wi-Fi

final class WiFi: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var current: String?
    @Published var networks: [CWNetwork] = []
    @Published var link = 0.0       // 연결 속도 (Mbps)
    @Published var down = 0.0       // 실제 수신 (MB/s)
    @Published var up = 0.0
    @Published var message = ""
    @Published var target: CWNetwork?   // 암호 입력이 필요한 네트워크
    @Published var busy = false
    private let location = CLLocationManager()
    private var last: (rx: UInt32, tx: UInt32, time: Date)?
    private var interface: CWInterface? { CWWiFiClient.shared().interface() }

    /// macOS는 네트워크 이름을 보려면 위치 권한이 필요함
    func open() {
        location.delegate = self
        if location.authorizationStatus == .notDetermined { location.requestWhenInUseAuthorization() }
        sample()
        scan()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { scan() }

    func scan() {
        guard !busy, let interface else { return }
        busy = true
        message = "검색 중…"
        DispatchQueue.global().async {
            let found = (try? interface.scanForNetworks(withName: nil)) ?? []
            var best: [String: CWNetwork] = [:]
            for n in found {
                guard let name = n.ssid, !name.isEmpty else { continue }
                if n.rssiValue > (best[name]?.rssiValue ?? -999) { best[name] = n }
            }
            DispatchQueue.main.async {
                self.busy = false
                self.networks = best.values.sorted { $0.rssiValue > $1.rssiValue }
                self.message = self.networks.isEmpty ? "목록이 없어요. Wi-Fi와 위치 서비스 권한을 확인하세요." : ""
                self.current = interface.ssid()
            }
        }
    }

    func join(_ network: CWNetwork, password: String?) {
        guard !busy, let interface else { return }
        busy = true
        message = "연결 중…"
        DispatchQueue.global().async {
            var failure: Error?
            do { try interface.associate(to: network, password: password) } catch { failure = error }
            DispatchQueue.main.async {
                self.busy = false
                if let failure {
                    if password == nil && !network.supportsSecurity(.none) {
                        self.target = network
                        self.message = ""
                    } else {
                        self.message = "연결 실패: \(failure.localizedDescription)"
                    }
                } else {
                    self.target = nil
                    self.message = ""
                    self.current = network.ssid
                }
            }
        }
    }

    func sample() {
        guard let interface, let name = interface.interfaceName else { return }
        current = interface.ssid()
        link = interface.transmitRate()
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return }
        defer { freeifaddrs(list) }
        var p = list
        while let item = p {
            let a = item.pointee
            if String(cString: a.ifa_name) == name, a.ifa_addr?.pointee.sa_family == UInt8(AF_LINK), let raw = a.ifa_data {
                let d = raw.assumingMemoryBound(to: if_data.self).pointee
                let now = Date()
                if let last, now.timeIntervalSince(last.time) < 3 {
                    let t = max(0.1, now.timeIntervalSince(last.time))
                    down = Double(d.ifi_ibytes &- last.rx) / t / 1e6
                    up = Double(d.ifi_obytes &- last.tx) / t / 1e6
                }
                last = (d.ifi_ibytes, d.ifi_obytes, now)
            }
            p = a.ifa_next
        }
    }
}

struct WiFiPage: View {
    @ObservedObject var m: Model
    @ObservedObject var wifi: WiFi
    let glass: Bool
    @State private var password = ""

    var icon: some View {
        Image(systemName: "wifi").resizable().scaledToFit().frame(width: 100, height: 76)
    }

    var body: some View {
        HStack(spacing: 16) {
            VStack(spacing: 4) {
                ZStack {
                    icon.foregroundColor(.white.opacity(0.18))
                    Liquid(level: wifi.link / 1200, color: .cyan, glass: glass)
                        .frame(width: 100, height: 76)
                        .mask(icon)
                }
                Text(String(format: "%.0f Mbps", wifi.link)).font(.system(size: 17, weight: .semibold))
                Text(String(format: "↓%.1f ↑%.1f MB/s", wifi.down, wifi.up))
                    .font(.system(size: 11)).monospacedDigit().foregroundColor(.gray)
            }
            .frame(width: 125)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(wifi.current ?? "Wi-Fi").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Spacer()
                    Button { wifi.scan() } label: { Image(systemName: "arrow.clockwise") }.disabled(wifi.busy)
                }
                if !wifi.message.isEmpty {
                    Text(wifi.message).font(.system(size: 11)).foregroundColor(.orange).lineLimit(2)
                }
                if let target = wifi.target {
                    Text("\(target.ssid ?? "") 암호").font(.system(size: 12))
                    SecureField("암호", text: $password).onSubmit { connect(target) }
                    HStack {
                        Button("연결") { connect(target) }.disabled(wifi.busy)
                        Button("취소") { m.onClose() }
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(wifi.networks, id: \.self) { n in
                                Button { wifi.join(n, password: nil) } label: {
                                    HStack {
                                        Image(systemName: n.ssid == wifi.current ? "checkmark" : "wifi").frame(width: 16)
                                        Text(n.ssid ?? "").lineLimit(1)
                                        Spacer()
                                        if !n.supportsSecurity(.none) { Image(systemName: "lock.fill").font(.system(size: 9)) }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .disabled(wifi.busy || n.ssid == wifi.current)
                            }
                        }
                        .font(.system(size: 12))
                    }
                }
            }
            .buttonStyle(.plain)
        }
        .onAppear { wifi.open() }
        .onChange(of: wifi.target) { target in
            password = ""
            m.pinned = target != nil    // 암호 입력 중에는 아일랜드를 접지 않음
        }
    }

    func connect(_ network: CWNetwork) {
        guard !password.isEmpty else { return }
        wifi.join(network, password: password)
    }
}

// MARK: - 시스템 정보

final class Model: ObservableObject {
    @Published var expanded = false
    @Published var cpu = 0.0
    @Published var memUsed = 0.0
    @Published var board: Double?
    @Published var chip: Double?
    @Published var battery: Int?
    @Published var plugged = false
    @Published var tab = 0
    @Published var charging = false
    @Published var banner = false
    @Published var aiOpen = false
    @Published var focusTick = 0
    @Published var mood = Mood.idle
    @Published var question = ""
    @Published var answer = ""
    @Published var weather = "—"
    @Published var music = false
    @Published var pinned = false
    let wifi = WiFi()
    @Published var volume = 0.0
    private var soundStart = Date.distantPast
    private var lastSound = Date.distantPast
    private var lastDraw = Date.distantPast

    func hear(_ rms: Double) {
        let now = Date()
        if rms > 0.004 {
            if now.timeIntervalSince(lastSound) > 0.5 { soundStart = now }
            lastSound = now
        }
        updateMusic()
        if music && now.timeIntervalSince(lastDraw) > 0.05 {
            lastDraw = now
            volume = min(1, rms * 5)
        }
    }

    /// 1초 넘게 이어지면 음악, 2초 조용하면 정지 (짧은 알림음은 무시)
    func updateMusic() {
        if Date().timeIntervalSince(lastSound) > 2 {
            if music { music = false; volume = 0 }
        } else if !music && lastSound.timeIntervalSince(soundStart) > 1 {
            music = true
        }
    }
    private var weatherNote = ""
    private var weatherTime = Date.distantPast
    @Published var sky = "cloud.fill"
    private var wasPlugged: Bool?
    @Published var listening = false
    @Published var level = 0.0
    var onMic: () -> Void = {}
    var onClose: () -> Void = {}
    private var engine: AVAudioEngine?
    private var speech: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var silence: Timer?

    private func fail(_ message: String) { mood = .sad; answer = message }

    var wakeEnabled: Bool { UserDefaults.standard.object(forKey: "wake") as? Bool ?? true }
    private var standby = false     // 호출어를 기다리는 상태
    private var heard = ""
    private var pcm = Data()        // 질문 녹음 (16비트 모노)
    private var rate = 16000

    private func wav() -> Data {
        var d = Data()
        func text(_ s: String) { d.append(contentsOf: Array(s.utf8)) }
        func num<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        text("RIFF"); num(UInt32(36 + pcm.count)); text("WAVEfmt ")
        num(UInt32(16)); num(UInt16(1)); num(UInt16(1))
        num(UInt32(rate)); num(UInt32(rate * 2)); num(UInt16(2)); num(UInt16(16))
        text("data"); num(UInt32(pcm.count)); d.append(pcm)
        return d
    }
    private var quietRounds = 0

    /// AI가 열려 있으면 질문을, 닫혀 있으면 호출어를 듣는다
    func listen() {
        guard mood != .thinking || !aiOpen else { return }
        if !aiOpen && !wakeEnabled { return stopListening() }
        SFSpeechRecognizer.requestAuthorization { status in
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                DispatchQueue.main.async {
                    if status == .authorized && ok { self.startAudio(standby: !self.aiOpen) }
                    else { self.fail("시스템 설정 → 개인정보 보호 및 보안에서 마이크와 음성 인식을 허용하세요.") }
                }
            }
        }
    }

    private func startAudio(standby: Bool) {
        stopListening()
        self.standby = standby
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ko-KR")), recognizer.isAvailable else {
            fail("음성 인식을 사용할 수 없어요. Siri 또는 받아쓰기 설정을 확인하세요.")
            return wait(10)
        }
        let engine = AVAudioEngine()
        let request = SFSpeechAudioBufferRecognitionRequest()
        // 호출어 대기 중에는 가능하면 기기 안에서만 인식
        if standby && recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        request.contextualStrings = ["헤이 로보", "고마워"]
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { return wait(10) }
        let step = max(1, Int(format.sampleRate / 16000))
        pcm = Data(); rate = Int(format.sampleRate) / step
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            request.append(buffer)
            guard !standby, let data = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
            var sum: Float = 0
            for i in 0..<Int(buffer.frameLength) { sum += data[i] * data[i] }
            let rms = Double((sum / Float(buffer.frameLength)).squareRoot())
            var chunk = Data()
            for i in stride(from: 0, to: Int(buffer.frameLength), by: step) {
                let v = Int16(max(-1, min(1, data[i])) * 32767).littleEndian
                withUnsafeBytes(of: v) { chunk.append(contentsOf: $0) }
            }
            DispatchQueue.main.async {
                self?.level = min(1, rms * 12)
                if self?.speech === request { self?.pcm.append(chunk) }
            }
        }
        do { try engine.start() } catch { return wait(10) }
        self.engine = engine
        speech = request
        heard = ""
        if !standby {
            listening = true
            if answer.isEmpty { mood = .listening }
            else { NSSound(named: "Pop")?.play() }   // 이어서 말해도 된다는 신호
        }
        wait(standby ? 50 : 20)      // 대기 세션은 주기적으로 새로 시작
        recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, self.speech === request else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    let key = text.lowercased().filter { $0.isLetter }
                    if standby {
                        if ["헤이로보", "해이로보", "헤이로봇", "해이로봇", "헤이로버", "에이로보", "하이로보", "heyrobo"].contains(where: { key.contains($0) }) {
                            self.stopListening()
                            NSSound(named: "Tink")?.play()
                            self.onMic()
                            if !self.aiOpen { self.wait(2) }
                        } else if result.isFinal { self.wait(0.5) }
                    } else {
                        if key.count <= 12 && ["고마워", "고맙", "땡큐", "thankyou", "thanks"].contains(where: { key.contains($0) }) { return self.onClose() }
                        self.heard = text
                        self.question = text
                        if result.isFinal { self.finishListening() } else { self.wait(1.3) }
                    }
                } else if error != nil {
                    if standby { self.wait(2) } else { self.finishListening() }
                }
            }
        }
    }

    private func wait(_ seconds: Double) {
        silence?.invalidate()
        silence = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            guard let self else { return }
            if self.standby { self.listen() } else { self.finishListening() }
        }
    }

    func stopListening() {
        silence?.invalidate()
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        speech?.endAudio()
        recognition?.cancel()
        engine = nil; speech = nil; recognition = nil
        listening = false
    }

    func finishListening() {
        guard listening else { return }
        stopListening()
        if !heard.isEmpty { quietRounds = 0; ask(audio: wav()); return }
        quietRounds += 1
        if quietRounds >= 3 { onClose() } else { listen() }   // 조용하면 자동으로 닫힘
    }

    @Published var disk = "—"
    @Published var notch = CGSize(width: 200, height: 32)

    let memTotal = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
    private let thermals = Thermals()
    private var lastTicks: (busy: Double, total: Double)?

    func readPower() {
        let blob = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        for src in IOPSCopyPowerSourcesList(blob).takeRetainedValue() as [CFTypeRef] {
            guard let d = IOPSGetPowerSourceDescription(blob, src)?.takeUnretainedValue() as? [String: Any],
                  let level = d[kIOPSCurrentCapacityKey] as? Int else { continue }
            battery = level
            plugged = d[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
            charging = d[kIOPSIsChargingKey] as? Bool ?? false
        }
        if wasPlugged == false && plugged {   // 어댑터를 꽂은 순간
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.banner = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.banner = false }
        }
        wasPlugged = plugged
    }

    static let cities: [(String, Double, Double)] = [
        ("전주", 35.82, 127.15), ("서울", 37.57, 126.98), ("부산", 35.18, 129.08), ("대구", 35.87, 128.60),
        ("광주", 35.16, 126.85), ("대전", 36.35, 127.38), ("인천", 37.46, 126.71), ("제주", 33.50, 126.53)]
    var city: String { UserDefaults.standard.string(forKey: "city") ?? "전주" }

    func loadWeather() {
        let c = Model.cities.first { $0.0 == city } ?? Model.cities[0]
        let url = URL(string: "https://api.open-meteo.com/v1/forecast?latitude=\(c.1)&longitude=\(c.2)&current=temperature_2m,weather_code,is_day&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max&forecast_days=2&timezone=auto")!
        URLSession.shared.dataTask(with: url) { data, _, _ in
            guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let now = json["current"] as? [String: Any],
                  let t = now["temperature_2m"] as? Double, let code = now["weather_code"] as? Int else { return }
            let day = now["is_day"] as? Int != 0
            // AI에게 알려줄 날씨 요약
            func word(_ c: Int) -> String {
                switch c {
                case 0: return "맑음"
                case 1...3: return "구름"
                case 45, 48: return "안개"
                case 71...77, 85, 86: return "눈"
                case 95...99: return "뇌우"
                default: return "비"
                }
            }
            var note = "\(c.0) 날씨. 지금: \(word(code)), \(t)°C."
            if let d = json["daily"] as? [String: Any],
               let codes = d["weather_code"] as? [Int],
               let high = d["temperature_2m_max"] as? [Double],
               let low = d["temperature_2m_min"] as? [Double] {
                let rain = d["precipitation_probability_max"] as? [Any] ?? []
                for i in 0..<min(2, codes.count, high.count, low.count) {
                    note += " \(i == 0 ? "오늘" : "내일"): \(word(codes[i])), 최고 \(high[i])°C, 최저 \(low[i])°C"
                    if i < rain.count, let p = rain[i] as? Int { note += ", 강수확률 \(p)%" }
                    note += "."
                }
            }
            let sky: String
            switch code {
            case 0: sky = day ? "sun.max.fill" : "moon.stars.fill"
            case 1...3: sky = day ? "cloud.sun.fill" : "cloud.moon.fill"
            case 45, 48: sky = "cloud.fog.fill"
            case 71...77, 85, 86: sky = "cloud.snow.fill"
            case 95...99: sky = "cloud.bolt.rain.fill"
            default: sky = "cloud.rain.fill"
            }
            DispatchQueue.main.async {
                self.weather = String(format: "%.0f°", t); self.sky = sky
                self.weatherNote = note; self.weatherTime = Date()
            }
        }.resume()
    }

    func ask(audio: Data? = nil) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard audio != nil || !q.isEmpty, mood != .thinking else { return }
        var parts: [[String: Any]] = [["text": q]]
        if let audio {   // 음성은 Gemini가 직접 듣고 한국어·영어를 구분
            parts = [["inline_data": ["mime_type": "audio/wav", "data": audio.base64EncodedString()]],
                     ["text": "이 음성의 질문에, 말한 언어로 답해."]]
        }
        guard let key = APIKey.load() else {
            mood = .sad; answer = "메뉴 막대 ☺︎에서 Gemini API 키를 먼저 설정하세요."; return
        }
        mood = .thinking; answer = ""; question = ""
        var guide = "사용자의 언어로 2~3문장 이내로 간결하게 답해. 마크다운은 쓰지 마."
        // 1시간 이내에 받은 날씨만 전달
        if !weatherNote.isEmpty && weatherNote.hasPrefix(city) && Date().timeIntervalSince(weatherTime) < 3600 {
            guide += " 날씨 질문에는 다음 정보를 사용해. \(weatherNote)"
        } else {
            guide += " 지금은 날씨 정보가 없으니 날씨를 지어내지 마."
        }
        guide += " 제공되지 않은 지역이나 날짜의 날씨는 모른다고 답해."
        var request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:streamGenerateContent?alt=sse")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "system_instruction": ["parts": [["text": guide]]],
            "contents": [["parts": parts]]])
        Task {
            var text = "", raw = "", status = 0
            do {
                let (bytes, response) = try await URLSession.shared.bytes(for: request)
                status = (response as? HTTPURLResponse)?.statusCode ?? 0
                for try await line in bytes.lines {
                    guard line.hasPrefix("data: ") else { raw += line; continue }
                    let json = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(6).utf8)) as? [String: Any]
                    let content = (json?["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any]
                    text += (content?["parts"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? ""
                    let partial = text
                    await MainActor.run { if !partial.isEmpty { self.mood = .happy; self.answer = partial } }
                }
            } catch {
                raw = error.localizedDescription
            }
            if text.isEmpty {
                let message = "오류 \(status): \(raw.prefix(300))"
                await MainActor.run { self.fail(message) }
            }
            await MainActor.run { if self.aiOpen && !self.listening { self.listen() } }
        }
    }

    func sampleCPU() {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return }
        let t = info.cpu_ticks
        let busy = Double(t.0) + Double(t.1) + Double(t.3)
        let total = busy + Double(t.2)
        if let last = lastTicks, total > last.total {
            cpu = (busy - last.busy) / (total - last.total)
        }
        lastTicks = (busy, total)
    }

    func sampleDetails() {
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        if result == KERN_SUCCESS {
            // 활성 상태 보기의 "사용된 메모리"와 비슷한 계산
            let pages = Double(vm.internal_page_count) - Double(vm.purgeable_count)
                + Double(vm.wire_count) + Double(vm.compressor_page_count)
            memUsed = pages * Double(sysconf(_SC_PAGESIZE)) / 1_073_741_824
        }

        board = thermals.average("tdev")   // 기판 쪽 센서
        chip = thermals.average("tdie")    // 칩 내부 센서

        let url = URL(fileURLWithPath: "/")
        if let free = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage {
            disk = String(format: "%.0f GB", Double(free) / 1e9)
        }
    }
}

// MARK: - 화면

let sideWidth: CGFloat = 60
let openSize = CGSize(width: 440, height: 220)   // 높이는 노치 아래 영역

enum Mood { case idle, listening, thinking, happy, sad }

struct Smile: View {
    var mood = Mood.idle
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: mood != .thinking)) { time in
            Canvas { ctx, _ in
                let color = GraphicsContext.Shading.color(mood == .sad ? .orange : .mint)
                let look = mood == .thinking ? sin(time.date.timeIntervalSinceReferenceDate * 4) * 2.5 : 0
                for x in [4.0, 13.0] {
                    ctx.fill(Path(ellipseIn: CGRect(x: x + look, y: 3, width: 3.5, height: 5)), with: color)
                }
                var mouth = Path()
                if mood == .listening {
                    mouth.addEllipse(in: CGRect(x: 7.5, y: 11, width: 6, height: 6))
                } else {
                    let ends = mood == .sad ? 16.0 : 12.0
                    let bend = mood == .sad ? 10.0 : mood == .thinking ? 12.0 : mood == .happy ? 23.0 : 19.0
                    mouth.move(to: CGPoint(x: 4, y: ends))
                    mouth.addQuadCurve(to: CGPoint(x: 16.5, y: ends), control: CGPoint(x: 10.25, y: bend))
                }
                ctx.stroke(mouth, with: color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
        }
        .frame(width: 21, height: 19)
    }
}

/// 평소에는 얼굴, 충전 중에는 차오르는 배터리 아이콘
struct Face: View {
    @ObservedObject var m: Model
    var body: some View {
        ZStack {
            if m.listening && (m.mood != .happy || !m.question.isEmpty) {
                VoiceIcon(level: m.level)
                    .transition(.scale(scale: 0.1).combined(with: .opacity))
            } else if m.music && !m.aiOpen {
                MusicIcon(level: m.volume)
                    .transition(.scale(scale: 0.1).combined(with: .opacity))
            } else if m.charging && !m.aiOpen {
                ChargeIcon()
                .transition(.scale.combined(with: .opacity))
            } else {
                Smile(mood: m.aiOpen ? m.mood : .idle).transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.6), value: m.charging)
        .animation(.spring(response: 0.5, dampingFraction: 0.55), value: m.listening)
        .animation(.spring(response: 0.5, dampingFraction: 0.6), value: m.music)
    }
}

struct ChargeIcon: View {
    @State private var shown = false
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20)) { time in
            let fill = time.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).stroke(Color.white.opacity(0.6))
                RoundedRectangle(cornerRadius: 2).fill(Color.green).frame(width: 20 * fill + 2).padding(2)
                Image(systemName: "bolt.fill").font(.system(size: 10)).frame(maxWidth: .infinity)
            }
            .frame(width: 26, height: 14)
        }
        .rotationEffect(.degrees(shown ? 0 : -360))
        .scaleEffect(shown ? 1 : 0.2)
        .onAppear { withAnimation(.spring(response: 0.7, dampingFraction: 0.65)) { shown = true } }
    }
}

struct MusicIcon: View {
    let level: Double
    @State private var shown = false
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { time in
            let t = time.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<6, id: \.self) { i in
                    let weight = [0.6, 0.65, 0.85, 1.0, 0.85, 0.75][i]
                    let wave = abs(sin(t * 7 + Double(i) * 1.7))
                    let height = 5 + 17 * weight * level * (0.6 + 0.4 * wave)
                    Capsule()
                        .fill(LinearGradient(colors: [Color(red: 0.55, green: 0.68, blue: 0.86),
                                                      Color(red: 0.86, green: 0.78, blue: 0.68)],
                                             startPoint: .top, endPoint: .bottom))
                        .frame(width: 3, height: shown ? height : 3)
                }
            }
            .animation(.easeOut(duration: 0.1), value: level)
        }
        .frame(width: 30, height: 24)
        .rotationEffect(.degrees(shown ? 0 : -180))
        .onAppear { withAnimation(.spring(response: 0.6, dampingFraction: 0.6)) { shown = true } }
    }
}

struct VoiceIcon: View {
    let level: Double
    @State private var shown = false
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { time in
            let t = time.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<5, id: \.self) { i in
                    let weight = 1 - Double(abs(i - 2)) * 0.25
                    let wave = abs(sin(t * 6 + Double(i) * 1.1))
                    Capsule()
                        .fill(LinearGradient(colors: [.mint, .cyan, .purple], startPoint: .top, endPoint: .bottom))
                        .frame(width: 3, height: shown ? 4 + 17 * weight * (0.25 * wave + 0.75 * level) : 3)
                }
            }
        }
        .frame(width: 26, height: 22)
        .rotationEffect(.degrees(shown ? 0 : -120))
        .onAppear { withAnimation(.spring(response: 0.5, dampingFraction: 0.5)) { shown = true } }
    }
}

struct IslandView: View {
    @ObservedObject var m: Model
    @AppStorage("liquidGlass") var glass = true
    @FocusState private var typing: Bool

    var body: some View {
        let banner = m.banner && !m.expanded
        let width = m.expanded ? openSize.width : m.notch.width + (banner ? 200 : sideWidth * 2)
        let height = m.notch.height + (m.expanded ? openSize.height : 0)

        ZStack(alignment: .top) {
            Color.black
            if m.aiOpen && m.expanded {
                assistant.padding(.horizontal, 20).padding(.top, m.notch.height + 8)
            } else if banner {
                HStack {
                    Label(m.charging ? "충전 중" : "전원 연결", systemImage: "bolt.fill")
                    Spacer()
                    Text("\(m.battery ?? 0)%")
                }
                .font(.system(size: 13, weight: .semibold)).foregroundColor(.green)
                .padding(.horizontal, 16).frame(height: m.notch.height)
            } else if m.expanded {
                VStack(spacing: 10) {
                    tabs
                    Group {
                        if m.tab == 0 { thermal } else if m.tab == 1 { batteryPage } else if m.tab == 2 { memory }
                        else { WiFiPage(m: m, wifi: m.wifi, glass: glass) }
                    }
                    .frame(height: 160)
                }
                .padding(.horizontal, 20)
                .padding(.top, m.notch.height + 8)
            } else {
                HStack(spacing: 0) {
                    HStack(spacing: 4) {
                        Image(systemName: m.sky).symbolRenderingMode(.multicolor).font(.system(size: 12))
                        Text(m.weather).font(.system(size: 12, weight: .semibold)).fixedSize()
                    }
                    .frame(width: sideWidth)
                    Spacer(minLength: 0)
                    Face(m: m).frame(width: sideWidth)
                }
                .frame(height: m.notch.height)
            }
        }
        .foregroundColor(.white)
        .frame(width: width, height: height)
        .clipShape(UnevenCorners(radius: m.expanded ? 26 : 10))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: m.expanded)
        .animation(.spring(response: 0.35, dampingFraction: 0.7), value: m.banner)
    }

    var tabs: some View {
        HStack(spacing: 6) {
            ForEach(Array(["기판·CPU", "배터리", "메모리", "Wi-Fi"].enumerated()), id: \.offset) { i, title in
                Button { m.tab = i } label: {
                    Text(title).font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(Capsule().fill(Color.white.opacity(m.tab == i ? 0.22 : 0.06)))
                        .glassy(glass && m.tab == i, Capsule())
                }
            }
            Spacer()
            Button { m.onMic() } label: { Image(systemName: "mic.fill").foregroundColor(.mint) }
            Button { glass.toggle() } label: {
                Text(glass ? "글래스 켬" : "글래스 끔").font(.system(size: 11)).foregroundColor(.gray)
            }
        }
        .buttonStyle(.plain)
    }

    func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 11)).foregroundColor(.gray)
            Text(value).font(.system(size: 20, weight: .semibold, design: .rounded)).monospacedDigit()
        }
    }

    func degrees(_ t: Double?) -> String { t.map { String(format: "%.0f°C", $0) } ?? "—" }

    var assistant: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 14) {
                Face(m: m).scaleEffect(2).frame(width: 52, height: 46)
                Button { m.onMic() } label: { Image(systemName: m.listening ? "stop.circle.fill" : "mic.circle.fill").font(.system(size: 24)) }
                    .buttonStyle(.plain)
                Button("닫기") { m.onClose() }.buttonStyle(.plain).font(.system(size: 11)).foregroundColor(.gray)
            }
            VStack(spacing: 8) {
                TextField(m.listening ? "듣고 있어요…" : "말하거나 입력하세요 (Esc로 닫기)", text: $m.question)
                    .textFieldStyle(.plain).focused($typing).onSubmit { m.stopListening(); m.ask() }
                    .padding(8).background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.12)))
                ScrollView {
                    Text(m.mood == .thinking && m.answer.isEmpty ? "생각 중…" : m.answer)
                        .font(.system(size: 13)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(height: 195)
        .onAppear { DispatchQueue.main.async { typing = true } }
        .onChange(of: m.focusTick) { _ in typing = true }
    }

    func heat(_ t: Double?) -> Color { (t ?? 0) > 80 ? .red : (t ?? 0) > 60 ? .orange : .teal }

    var thermal: some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        let chip = RoundedRectangle(cornerRadius: 6)
        return HStack(spacing: 16) {
            ZStack {
                Color(red: 0.04, green: 0.2, blue: 0.14)
                Liquid(level: (m.board ?? 0) / 100, color: heat(m.board).opacity(0.6), glass: glass)
                Path { p in   // 회로 패턴
                    for i in 0..<6 {
                        let y = 22.0 + Double(i) * 21
                        p.move(to: CGPoint(x: 0, y: y))
                        p.addLine(to: CGPoint(x: 55 + Double(i % 3) * 12, y: y))
                        p.addLine(to: CGPoint(x: 105, y: 75))
                        p.move(to: CGPoint(x: 270, y: y))
                        p.addLine(to: CGPoint(x: 215 - Double(i % 3) * 12, y: y))
                        p.addLine(to: CGPoint(x: 165, y: 75))
                    }
                }
                .stroke(Color.yellow.opacity(0.35), lineWidth: 1)
                ForEach([-95.0, 95.0], id: \.self) { x in
                    RoundedRectangle(cornerRadius: 3).fill(Color.black.opacity(0.8))
                        .frame(width: 36, height: 56).offset(x: x)
                }
                ZStack {
                    Color.black
                    Liquid(level: (m.chip ?? 0) / 100, color: heat(m.chip), glass: glass)
                    Text("CPU").font(.system(size: 13, weight: .bold))
                }
                .frame(width: 62, height: 62).clipShape(chip)
                .overlay(chip.stroke(Color.white.opacity(0.5)))
            }
            .frame(width: 270, height: 150)
            .clipShape(shape)
            .overlay(shape.stroke(Color.green.opacity(0.6), lineWidth: 1.5))
            .glassy(glass, shape)
            VStack(alignment: .leading, spacing: 8) {
                stat("CPU(칩) 온도", degrees(m.chip))
                stat("기판 온도", degrees(m.board))
                stat("CPU 사용량", String(format: "%.0f%%", m.cpu * 100))
            }
            .frame(width: 110, alignment: .leading)
        }
    }

    var batteryPage: some View {
        let level = m.battery ?? 0
        let shape = RoundedRectangle(cornerRadius: 22)
        return HStack(spacing: 40) {
            VStack(spacing: 2) {
                Capsule().fill(Color.white.opacity(0.4)).frame(width: 32, height: 7)
                Liquid(level: Double(level) / 100, color: level <= 20 ? .red : .green, glass: glass)
                    .frame(width: 90, height: 140)
                    .background(Color.white.opacity(0.08))
                    .clipShape(shape)
                    .overlay(shape.stroke(Color.white.opacity(0.35), lineWidth: 1.5))
                    .glassy(glass, shape)
            }
            VStack(alignment: .leading, spacing: 10) {
                stat("배터리 잔량", m.battery.map { "\($0)%" } ?? "—")
                stat("전원", m.plugged ? "어댑터 연결 ⚡︎" : "배터리 사용")
            }
        }
    }

    var memory: some View {
        let ratio = m.memUsed / m.memTotal
        let shape = RoundedRectangle(cornerRadius: 14)
        return HStack(spacing: 40) {
            ZStack {
                Liquid(level: ratio, color: .purple, glass: glass)
                Circle().stroke(Color.white.opacity(0.35), lineWidth: 1.5).frame(width: 84).offset(y: -18)
                Circle().fill(Color.white.opacity(0.5)).frame(width: 14).offset(y: -18)
                Capsule().fill(Color.white.opacity(0.5)).frame(width: 5, height: 62)
                    .rotationEffect(.degrees(42)).offset(x: 20, y: 24)
                ForEach(0..<4, id: \.self) { i in
                    Circle().fill(Color.white.opacity(0.4)).frame(width: 6)
                        .offset(x: i % 2 == 0 ? -46 : 46, y: i < 2 ? -68 : 68)
                }
            }
            .frame(width: 110, height: 154)
            .background(Color.white.opacity(0.08))
            .clipShape(shape)
            .overlay(shape.stroke(Color.white.opacity(0.35), lineWidth: 1.5))
            .glassy(glass, shape)
            VStack(alignment: .leading, spacing: 8) {
                stat("메모리 사용량", String(format: "%.1f / %.0f GB", m.memUsed, m.memTotal))
                stat("사용률", String(format: "%.0f%%", ratio * 100))
                stat("남은 저장 공간", m.disk)
            }
        }
    }
}

extension View {
    /// 유리 효과. macOS 26 SDK로 빌드하면 시스템 Liquid Glass도 함께 적용
    @ViewBuilder func glassy<S: Shape>(_ on: Bool, _ shape: S) -> some View {
        if on {
            let shine = overlay(
                shape.fill(LinearGradient(colors: [.white.opacity(0.35), .clear, .white.opacity(0.12)],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
                    .allowsHitTesting(false))
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) { shine.glassEffect(.clear, in: shape) } else { shine }
            #else
            shine
            #endif
        } else {
            self
        }
    }
}

struct Wave: Shape {
    var level: Double
    var phase: Double
    func path(in r: CGRect) -> Path {
        let top = r.maxY - r.height * min(max(level, 0), 1)
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.maxY))
        for x in stride(from: r.minX, through: r.maxX + 3, by: 3) {
            p.addLine(to: CGPoint(x: x, y: top + sin(Double(x) / 16 + phase) * 3))
        }
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

struct Liquid: View {
    let level: Double
    let color: Color
    let glass: Bool
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate * 3
            ZStack {
                if glass { Wave(level: level, phase: phase + 2.5).fill(color.opacity(0.4)) }
                Wave(level: level, phase: phase).fill(color.opacity(glass ? 0.65 : 1))
            }
        }
    }
}

/// 아래쪽 모서리만 둥근 모양 (macOS 13 지원)
struct UnevenCorners: Shape {
    var radius: CGFloat
    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.maxY), radius: radius)
        p.addArc(tangent1End: CGPoint(x: r.minX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.minY), radius: radius)
        p.closeSubpath()
        return p
    }
}

// MARK: - 창과 마우스 감지

enum APIKey {
    static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                       kSecAttrService as String: "local.notchisland"]
    static func load() -> String? {
        var q = query; q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func save(_ key: String) {
        SecItemDelete(query as CFDictionary)
        var q = query; q[kSecValueData as String] = Data(key.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }
}

final class KeyPanel: NSPanel {
    var onCancel: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel() }
}

/// 비활성 창에서도 첫 클릭이 바로 먹히게 함
final class ClickView: NSHostingView<IslandView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let model = Model()
    var panel: KeyPanel!
    let meter = MusicMeter()
    var statusItem: NSStatusItem!
    var screen: NSScreen?

    func applicationDidFinishLaunching(_ notification: Notification) {
        panel = KeyPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true   // 접혀 있을 때는 클릭 통과
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = ClickView(rootView: IslandView(m: model))

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "☺︎"
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(withTitle: "리퀴드 글래스", action: #selector(toggleGlass), keyEquivalent: "").target = self
        menu.addItem(withTitle: "NotchIsland 종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu

        NotificationCenter.default.addObserver(self, selector: #selector(layout),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        layout()
        model.sampleCPU()
        model.readPower()
        model.loadWeather()
        panel.onCancel = { [weak self] in self?.closeAI() }
        setUpMenus(menu)
        model.onClose = { [weak self] in self?.closeAI() }
        model.onMic = { [weak self] in self?.toggleAI() }
        model.listen()
        meter.onLevel = { [weak self] in self?.model.hear($0) }
        if musicOn {
            if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
            meter.start()
        }
        Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak self] _ in self?.model.loadWeather() }

        for (interval, action) in [(0.08, #selector(trackMouse)), (1.0, #selector(refresh))] {
            let timer = Timer(timeInterval: interval, target: self, selector: action, userInfo: nil, repeats: true)
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    var glassOn: Bool { UserDefaults.standard.object(forKey: "liquidGlass") as? Bool ?? true }
    @objc func toggleGlass() { UserDefaults.standard.set(!glassOn, forKey: "liquidGlass") }
    func menuNeedsUpdate(_ menu: NSMenu) { menu.items.first?.state = glassOn ? .on : .off }

    func setUpMenus(_ menu: NSMenu) {
        for (i, item) in [("AI 열기", #selector(toggleAI)), ("Gemini API 키 설정…", #selector(askKey))].enumerated() {
            let entry = NSMenuItem(title: item.0, action: item.1, keyEquivalent: "")
            entry.target = self
            menu.insertItem(entry, at: i + 1)
        }
        let cities = NSMenu()
        for c in Model.cities {
            cities.addItem(withTitle: c.0, action: #selector(pickCity(_:)), keyEquivalent: "").target = self
        }
        let parent = NSMenuItem(title: "날씨 지역", action: nil, keyEquivalent: "")
        parent.submenu = cities
        menu.insertItem(parent, at: 3)
        // 입력창에서 Cmd+C/V/A가 동작하도록 편집 메뉴 등록
        let main = NSMenu(), edit = NSMenu(title: "Edit"), holder = NSMenuItem()
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        holder.submenu = edit
        main.addItem(holder)
        NSApp.mainMenu = main
        let wake = NSMenuItem(title: "\"헤이 로보\" 듣기", action: #selector(toggleWake(_:)), keyEquivalent: "")
        wake.target = self
        wake.state = model.wakeEnabled ? .on : .off
        menu.insertItem(wake, at: 1)
        let music = NSMenuItem(title: "음악 반응", action: #selector(toggleMusic(_:)), keyEquivalent: "")
        music.target = self
        music.state = musicOn ? .on : .off
        menu.insertItem(music, at: 2)
    }

    @objc func toggleWake(_ item: NSMenuItem) {
        UserDefaults.standard.set(!model.wakeEnabled, forKey: "wake")
        item.state = model.wakeEnabled ? .on : .off
        if !model.aiOpen { model.stopListening(); model.listen() }
    }

    var musicOn: Bool { UserDefaults.standard.object(forKey: "music") as? Bool ?? true }
    @objc func toggleMusic(_ item: NSMenuItem) {
        UserDefaults.standard.set(!musicOn, forKey: "music")
        item.state = musicOn ? .on : .off
        if musicOn { _ = CGRequestScreenCaptureAccess(); meter.start() }
        else { meter.stop(); model.music = false }
    }

    @objc func pickCity(_ item: NSMenuItem) {
        UserDefaults.standard.set(item.title, forKey: "city")
        model.weather = "—"
        model.loadWeather()
    }

    @objc func askKey() {
        let alert = NSAlert()
        alert.messageText = "Gemini API 키"
        alert.informativeText = "AQ.로 시작하는 키를 붙여 넣으세요."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "저장")
        alert.addButton(withTitle: "취소")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty {
            APIKey.save(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    @objc func toggleAI() {
        guard screen != nil else { return }
        if model.listening { model.finishListening(); return }
        if !model.aiOpen && model.mood != .thinking { model.mood = .idle; model.answer = "" }
        model.aiOpen = true
        model.expanded = true
        panel.ignoresMouseEvents = false
        panel.orderFrontRegardless()   // 작업 중인 앱의 키보드 입력은 빼앗지 않음
        model.listen()
    }

    func closeAI() {
        model.stopListening()
        model.pinned = false
        model.wifi.target = nil
        model.aiOpen = false
        model.expanded = false
        panel.orderOut(nil)               // 키보드 입력을 이전 앱에 돌려줌
        panel.orderFrontRegardless()
        model.listen()                    // 다시 호출어 대기
    }

    @objc func layout() {
        screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 }
        guard let s = screen, let left = s.auxiliaryTopLeftArea, let right = s.auxiliaryTopRightArea else {
            screen = nil
            panel.orderOut(nil)   // 노치 화면이 없으면 숨김 (덮개 닫음 등)
            return
        }
        model.notch = CGSize(width: s.frame.width - left.width - right.width, height: s.safeAreaInsets.top)
        let size = CGSize(width: openSize.width + 40, height: openSize.height + model.notch.height + 20)
        panel.setFrame(NSRect(x: s.frame.midX - size.width / 2, y: s.frame.maxY - size.height,
                              width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
    }

    @objc func trackMouse() {
        guard let s = screen else { return }
        let n = model.notch
        let width = model.expanded ? openSize.width : n.width + sideWidth * 2
        let height = n.height + (model.expanded ? openSize.height : 0)
        let x = s.frame.midX - width / 2
        // +1: 화면 맨 위 끝에 붙은 커서도 포함
        let zone = NSRect(x: x, y: s.frame.maxY - height, width: width, height: height + 1)
        let inside = zone.contains(NSEvent.mouseLocation)
        panel.ignoresMouseEvents = !inside
        if model.aiOpen || model.pinned { return }
        if inside != model.expanded {
            if inside { model.sampleDetails() }
            model.expanded = inside
        }
    }

    @objc func refresh() {
        model.sampleCPU()
        model.readPower()
        model.updateMusic()
        if model.expanded && model.tab == 3 { model.wifi.sample() }
        if musicOn { meter.start() }
        if model.expanded { model.sampleDetails() }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
