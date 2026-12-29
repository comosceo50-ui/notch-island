#!/bin/bash
set -e
mkdir -p ~/Downloads/NotchIsland
cd ~/Downloads/NotchIsland
pkill NotchIsland || true

cat > main.swift <<'SWIFT_EOF'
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
SWIFT_EOF
APP=NotchIsland.app
mkdir -p "$APP/Contents/MacOS"

swiftc -O -swift-version 5 -target arm64-apple-macos13.0 main.swift -o "$APP/Contents/MacOS/NotchIsland"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>NotchIsland</string>
  <key>CFBundleIdentifier</key><string>local.notchisland</string>
  <key>CFBundleName</key><string>NotchIsland</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSLocationUsageDescription</key><string>주변 Wi-Fi 이름을 표시하기 위해 필요합니다.</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>주변 Wi-Fi 이름을 표시하기 위해 필요합니다.</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>NSMicrophoneUsageDescription</key><string>음성 질문을 듣기 위해 마이크를 사용합니다.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>말한 질문을 글로 바꾸기 위해 음성 인식을 사용합니다.</string>
</dict></plist>
EOF

mkdir -p "$APP/Contents/Resources"
base64 -D > "$APP/Contents/Resources/AppIcon.icns" <<'ICON_EOF'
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
yGpCEQFSUCkH7HsjZFmf8jLW3U9e11uIO6yLkdgEUPOWx88MVUqVj7LhXyTL7mZPEoGoE6WgbAcm
cKdI6S+xy5/Y87ahSI7xrpfEJ4Ca6+47slFb+jfYmA9QKtXDvg9ZTyCWA2kLZNswnjdBWt1LrO/+
3k39z8Yd13JomgRQc/2DI2sVSu9lw+8FcCVZNtj3ZJxALAlpHT7PNwYmCF4ipb/M2r5nz66+RN/x
z9V0CaDmusePZHTRupGB29gEu4loXfgLDapHMDMAjjtM0SBIKUBb4UadxgcCPsqEh5Syv5rpsB98
YEd3pCf2RKVpE8BsOx8a7fSDyrUM8xY2wQ1g3kZEPWSnwi9gAzYGYAMwwCzJoRkRqfCKJxVWeAqn
wXDggQMzToR9IPUEkX6QUvzEY29eGdkpvXFpiQRwrrc8fmaoVPK2aFJbDQeXc+BvUEoPGg66EZgs
KZVlkCKQZIEmwGAigDkIiqSoDGUNM5sTROoQEfYxWc8Hyuz//umBV/BuaqkR5JZMAHO5/SecOnX6
5azrplOplNXtQlmAG3dYYplobRvP9YfJd73O9aun7ttMMotMCCGEEEIIIYQQQgghhBBCCCGEEEII
IYQQQgghhBBCCCGEEEIIIYQQQgghhBBCCCGEEEIIIYQQQgghhBB19f8BkqyTY3qaBvcAAAAASUVO
RK5CYIJpYzA5AABMyolQTkcNChoKAAAADUlIRFIAAAIAAAACAAgGAAAA9HjU+gAATIlJREFUeJzt
3Xl8Hdd5H/zfc2bujh0gCAJcJYoUZe2UbFmWRdmyLVmWtySS7cRtncapE2/J+yaN7aZv/Sqp4zhN
2sRp2jp24rRNUi9tFltW5C2xdmuhJGsXJZEUdxIkiO2uM3Oe/nEvQIAEV9yLmTvz+35MU1h474MB
cJ/fnHPmDEBERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERE
RERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERE
RERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERE
RERERERERERERERERERERERERERERERERERERERERGdEwi6AomvLli3u9PS0AMDRo715QDJh10RE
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
IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIi
IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiorP1fwF5XeloDvdDOwAAAABJRU5ErkJggmlj
MTAAAKusiVBORw0KGgoAAAANSUhEUgAABAAAAAQACAYAAAB/HSuDAACra0lEQVR4nOz9eZxl51Xf
/37Xs/c5NVfPo8aWWpYRtgy05UGWXLImy5ZkbJz2BUzgR8BgwpwbEwi5lxBCIMPvxiQhxjhgwpxf
YxtPgG15aGvwRCXgQUaDrcnqoXrums/Z+1n3j31O1anq6u7q7qo60+f9ejU21dXVu1371Nnr+6xn
PRIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAArBJr9gUA6Dj8XAEAYGV5sy8AQGfgQR3A+Sz6ObE37NnzzbDUJ46OjlbX4oIAAOgq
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
OQiKpKgMZQ0zmxNE6hAR9jFZzwfK7P/+6YFX8G5qqRHklkwAc7n9J5w6dfrlrOumU6mU1e1CWYAb
d1himWhtG8/1h8l3vc71q6fu20wyi0wIIYQQQgghhBBCCCGEEEIIIYQQQgghhBBCCCGEEEIIIYQQ
QgghhBBCCCGEEEIIIYQQQgghhBBCCCGEEHX1/wGSrJNjepoG9wAAAABJRU5ErkJggmljMTQAAEzK
iVBORw0KGgoAAAANSUhEUgAAAgAAAAIACAYAAAD0eNT6AABMiUlEQVR4nO3deXwd13kf/N9zZu6O
HSAIAlwlihRl7ZRsWZZF2bItWZa3JJLtxG2dxqkTb8n7Jo3tpm/9KqnjOE3axGnaOnbitE1SL20W
W1bkLbF2a6EkaxclkRR3EiSI7a4zc57+cS9AgARX3IuZO/P7fkxTWHjvgwFwn9+cc+YMQERERERE
RERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERE
RERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERE
RERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERE
REREREREREREREREREREREREZ0TCLoCia8uWLe709LQAwNGjvXlAMmHXRESnVnZrttcdnczlcgoA
W7du9cKuiaKJASDh1qzZkvVyvYV04K20aldB5DxF0CdwemCcCwAIoAJrz1egB1ANu2YiOhkRUfXE
OM+qiAdVR1R3qwa7VRBAzDMiqVGnNvXKZLpSevOLI6Vv4ptB2FVTOBgAkkP6N76royul62w1eI0I
NkDcjVBdYxGcL5A8YHIi6s78WOi8Xs++T9Q+jr20ixx7W9UGCvFEbRHG7AHMTlX/OajuEMd5JuX7
L4+MlI/ec889fjh101JiAIgvWbPm3d1OJrg4gFwFkddD7ZWADolIh4g0zuUtgJnzejZ5oiQQESgE
gNQDgiostCJWj4pxnlTrPwJxHjaePL569eQRBoJ4YgCIkYsuuihdCdZstFauVcd9M6zdDMFKEcmg
0ezZ6InoZERmQoHAWvUBe0TEedxa/UdX8OMJMT858uK3psKuk5qDAaDNXXTRRemSt26TNfpWUedW
wF4pIp31b609bhifiOjMzQQCAFCgCsgLUPt9cTLfLorz+Ohz35wOt0JaDAaA9iRrL3jbpda4M01/
sxjTAdVGw2fTJ6LmEzGACNTaGsQ8Xw8Dzrfz8vKPn3vuuVrY9dHZYQBoI+ed95ZuNdm3qCsfULVv
ETHdbPpEFIbZMKBaBfCwAH/tBv53Xn757j1h10ZnhgGgDZx//jvXByl8QBU/LdBLAQibPhFFhYiB
QiCwe1TlLtfon77yQv5J8BLDSGMAiLDVF950pbGpjwH6XojpVSigNuyyiIgWVF8zYADVIozcqxZf
fHVb9vsMAtHEABBBM41fobcZMZ0WlvvvEFFbETEANIA431OrDAIRxAAQISc0frXgMD8RtTMGgehi
AIiA1Rveuc6BfsZC38/GT0RxNCcIfD+w9nO7t915f9g1JR0DQIjOO+8t3TaV/YQC/0ogq5SNn4hi
TowDtUEJMH+lkM/v2vbtHWHXlFQMACE574J332LF/20YcyWUG/YQUZLIzIjAbhX8p1oBX9q/9c5S
2FUlDQPAEluz8d1rIcG/h+L9gDhc1U9ESSWQ+t2KBPdbi0/v2vbtB8KuKUkYAJbQeRtv/Vkr8jlA
1qrlGhgiImBmWsBOQeQ/ZnHkD1588UHeb2AJMAAsgTUbb1oLSf17Ufk5QDncT0R0AoEYA0A5GrBE
TNgFxN3qC971DkHqHwXm55Rz/UREJ6Goj4zKdQLcvfqCW38dn/0se1QLcQSgRdavvznjOanPAPi0
ABnlXD8R0RlqLBJU/WsnMJ9+5ZW/3x12RXHEANACqze8c52BfBGCW3lpHxHRuRFxANVn4AQf2/n8
XfeGXU/cMAA02ZqN77hBIH8OMeu40I+IaHFEDFR1SoHP7Np2538Bz6iahgGgidZsuPWjMPhdUenk
kD8RUbMIIFCB+RM3qP36yy/fXQ27ojhgAGiCiy66LV30a/8e8P9fiDi8cQ8RUQuIgUC/4wX+L+19
+e49YZfT7hgAFmn9+pszvpP+j4B8VDUAR6eIiFpHjANY+6Dx8YHt2+/cFXY97YwBYBFG1t+8MuW4
/00h7+COfkRES6NxhcCzcMwv7Hz+Ww+HXU+7YgA4RyPrb16ZMu7XIeba+pk/EREtFREDhexRyPt2
vfj3D4ZdTztiADgHs83fyLVqeeZPRBQKMQBDwDljADhLI+tvXplyU1+HsPkTEYVuJgQoGALOErdZ
PAts/kREEVPfbG2lCL6+euO7rw27nHbCAHCGRi55L5s/EVEUMQScE04BnIGLLrotXQoqfwNj3sHd
/YiIIkoMBNhhrd64a9u3d4RdTtRxBOA0LrrotnRJq/8JImz+RERRphaArBODvxxZ/96VYZcTdQwA
p1G01c9B5aPc2peIKPpUA4jIta7j/dXKlbflwq4nyhgATmHNhls/Csgn2PyJiNqHWgsRc71bqP7+
+vU3Z8KuJ6oYAE5i7aZ3XQ/B7wM2w+19iYjai6qFiny05mQ+EXYtUcVFgAtYveGd64yRHwK6Tnlj
HyKiNiWASFWBn971wre+E3Y1UcMRgOOsWbMla0S+CAibPxFRW1MINCPAH6/e8M51YVcTNQwAx8t2
fRoit3J/fyKi9qeqEMg6I/LFNWu2ZMOuJ0oYAOZYfeG73iGQT3HRHxFRfKgGgMityHZ8OuxaooRr
ABrWrv2pNZr1/0mAdQwARERxIxCYihr89KvP//1dYVcTBQwAAIDbnNUbqv/DOOZnudkPEVE81W8h
jKeMa9+245lvHwy7nrBxCgDAmo2194nB+9j8iYjiS9VCIJda33wGPAHmAVi76afWqA3ugegacNU/
EVHMCVSkIsKpgISPANzm2MD/HTHC5k9ElAgKA2Sh+Pyai24ZCruaMCU6AKy+sPJ2EbmdQ/9ERMmh
aiEil6p1E71LYGKnANavv7mr5mR+ZARXcNU/EVHCiADAJAQ3vPr8t54Iu5wwJHYEwHMyHzdG2PyJ
iJKovkFQFxR3bNmyxQ27nDAkMgCs3vDOdRD7MbVs/kRESaVqAZW37zjYe3PYtYQhiQFAROTfiDjD
vMsfEVHCCVyo/tb69Td3hV3KUktcAFhzwS2XQeR2nv0TERHUwggur5nUbWGXstSSFgBEHPfjItLF
s38iIgIABUSMfCJpowCJCgBrLrjlMoXcxsv+iIhoVmOHwKSNAiRp5aOIk/44BF1QzFwCQkRESacK
yOwowDdffvnuybBLWgqJGQFY+5r3XgrR2xqDPWGXQ0REUSECqMKIuTRIZRIzCpCUAGAQ6CdETBe3
/CUiooUoIKry8fM2v6U77FqWQiICwNpNt6wC9L1c+U9ERCelFiK4NCjm3xx2KUshEQEA4v4LEenj
yn8iIjolgRHIL27evDkVdimtFvsAcN7m27ph5XZl8yciotNojBRvGS2uujTsWlot9gFAp2tvgcgm
zv0TEdGZEGPyAn1f2HW0WswDwGeNGPMBEYn510lERM2iaiHAzwxf+J7+sGtppVg3xvMufOqiQO1b
uPiPiIjOmCpEZE0awa1hl9JKsQ4AVuwtxphuLv4jIqKzZEScdwO3OWEX0iqxDQDr19+cEeAW5dw/
ERGdJVWFhb5x7aZgZdi1tEpsA0BgUhtVcRWUw/9ERHS2FAbSbzV4a9iVtEpsA4A65mYRUwi7DiIi
alcijsgtcZ0GiOXNgNavX58JYG6pD/5z338iIjp7qhYq8sa1m4KVO5/Hq2HX02yxHAGwzms2qNXN
vPafiIgWw0D6Lby3hF1HK8QzAIi8XowUuPqfiIgWRUSMuq9HDPtl7L6g23CbI0ZuBMf+iYhokVQt
AH3zmjVbusKupdliFwAeXl3qUrVXhV0HERHFgCpEsMLJdL0m7FKaLXYBwM2aiwQyrLz8j4iImsJk
1cjrwq6i2WIXAOrfJJMNuw4iIooLBYy87raYXQ4YqwBw221wYOR1XPxHRETNpIqrHr6kFKt1ALEK
AFu3vqVDLTj/T0RETaNqAZVh1NxNYdfSTLEKAOrm1gAyqOD8PxERNY+IZBzBRWHX0UyxCgDWOK8R
kTxnAIiIqKlExAIXh11GM8UqACjsBoiJ1ddEREThU1UY42zYsmVLbLbQj1OzNEbcjdz+l4iImk+h
Ntiwcyc6wq6kWWKTZFauvC0DBGtUAG4CSERETSem33b09gMYD7uUZojNCEBHh5dXBBfwEkAiImoN
KaR9sz7sKpolNgGg4shKESfLAEBERK0gIo4VXRV2Hc0SmwBgrIxAkWP/JyKilhAxVi0DQNQEqhtF
JDZrGoiIKGoU4rgbbrstHlsCxyYAQG03hIv/iIioNVQVAtN96NChWDSb2AQANaaT8/9ERNRKqrbz
lVcGU2HX0QyxCACbN29OOXAvUu4BQERELaNQBBvTab8z7EqaIRYBAAAg7P5ERNRysek18QkAMfqm
EBFRdBlTjkW/iUUAGB0d6rAabGQGICKillFAIJ3WZDeGXUozxCIAuG46BWh32HUQEVGcKQBJwUgs
+k0sAkCDDbsAIiKKPYWYWPSbGG2cE6csQ0RE0RSLLQAAsGsSERElEgMAERFRAjEAEBERJRADABER
UQIxABARESUQAwAREVECxegyQIot3uaZ2pHO/h9RJDEAUMik0d+l0egFgAJa32dD1SLwayHWR3Ru
jHFhjAuoAmIaP9/a+J82/psBgcLDAEBLqN7kpXFGr6rQoAY/qCHwyvC8afi1Mqz14NemAQDWevBq
0zyRoraiULipPFw3B6iFk87BcXMwThrpTBeMk4GbysKYNERMI/cq6rc05w87LQ0GAGotMZDGzln1
xl5CtXwEtcoE/FoRXm0agV+Fqt948SOKh1pQQw3j9TeKx94vIhBxIMZFOtMFN5VHOtuNTK4fqXQB
xs3UP5GBgFqMAYCarHGGLwaqPrzqJKrlMVTKY6iVx+DVilDrh10kUWhUFao+YH2U/crs+0VMIwz0
IpvvQybXh1SmC8ZJNaYNLKcMqKliFQAaM2y0xKQxdy9iYIMaKuVxlIuHUCkeRrVylA2f6AyoWni1
aXi1aRQnd0PEIJXpRDY/iFxhAJl8P1w32wgQsbgXDYUsNgFABLNzy7RUBGIMoIpadRLl6QOYHt+F
WnWCw/lEi6RqUatMoFaZwOTYS0ilO5DvHEahawSZXC/EOFBrwdOepSaxGYmJTQCgpSMQwBhYv4bS
1CimJ3ahPH0Q1nphl0YUW15tGhNHtmFy7GVkc/0o9KxGoXMFHDdXv6qAowJ0lhgA6IxJ44zf90qY
PPIqihO7UatMhF0WUaKoWpRLoyiXRjGeyiPfMYSuvvORzvU0Fg4yCNCZYQCg05rb+KcO78Tk0R3w
vVLYZRElnu+VMHl0O6YndqHQvRLd/Rcgne1hEKAzwgBApyAwbPxEkWetj6mjO1Gc2MMgQGeMAYAW
JOLA2hqOjr6CybHtbPxEbWB+EFiF3mWb4KYLXCxIC2IAoHlE6veHKk3vx9jBZ1GrHA25IiI6W/Ug
sAPl6YPo7t+Art61ECcFtUHYpVGEMADQLDEO/FoJYwefxvTEbvCMgai9+V4JRw48ieLkHvQvvwSZ
/ACgtnEvAko6BgCCiIGqYvLISxg/vI3D/UQxUykdxr5X70VX7/noWXYhHDfD0QBiAEi6+ll/EWMH
n8H0xK6wyyGiFlEbYOLINlRKhzGw4jJk8gNcG5BwJuwCKCz1G5KUpvZj/4572PyJEqJaHsP+nfdh
4vA2ANxBNck4ApBAIgJVxdHRZzE++gIvEyJKGGt9HDnwE1TLR9E3dClcNwdVTgkkTYwCgDT+0Mkp
RBz4XgmH9z+O0tT+sAsiohBNT+xCrTKBgZHNyOYHGusCFHwtPZX43HaOUwAJYoyLSnkMB169n82f
iAAAteoEDu56EFNj2yHigG0hOWI0AkCnIsZBefoQDu59GIFXDrscIoqQwK9gdN9WqFp09Z3fuNld
PM5y6eQYABJAxMHk2CsYO/ATWOuHXQ4RRZLi8P7HUatOYmDoMmiMhrppYQwAMTfT/I/sf5ybfxDR
aU2OvQxAMTB0OUNAzHGyJ8Zmm/+BJ9j8ieiMTY69gsMHnoRwQWCsMQDE1Lzmz8v8iOgsMQTEHwNA
DLH5E1EzMATEGwNAzLD5E1EzzYYAARgC4oUBIEaMcVAuHsKRA0+y+RNR00yOvYKJIy819gmguGAA
iAkxDsrFwzi092Fu6UlETTd28GlMjr3MEBAjDAAxIGIa2/tu5SY/RNQSqhZHDjyJSvEQxDAExAED
QNsTqFoc3rsVtcpE2MUQUYypBji071H4tSJE2D7aXXw2AhIBEndbS4UYB0cPPoPSNPf2J6LW82tF
HN7/BJavvrb+mquasNdeAZx4tE5GuDYmxkVpah/GR18IuxQiSpD6687z9amARDX/eGEAaFMipp7E
9z3ORX9EtOTGR19AaWo/xMTjbDiJGADakgCwGDvwFPxaMexiiCiBVAOMHfgJfK/E9QBtit+1NlTf
7Gc7pid2hV0KESVYrTKBsQNPhl0GnSMGgDZTv+RvGkdHnw+7FCIiFCd2N6YCeGlgu+HkTRsaO/gU
r/ePELcjDzebBQAEtRr8YhkacF1Gs/E4R5Oq4ujBp5HJ98E46fpVAdQWGADaiBgHpcl9KE7sDruU
xHM78lj97rdi5c1b0HX+GmSX9UIV8ItlTO3YhQP3PoJX/8/dKO7m5ZmLwePcHqqVcUwc3oa+oUu5
KLmNxOL6jfPOe++gzTlPG5FBjWn6FBFY62P/jn9CtTwedjmJZVIuznv/O7HxIz+Lvss2ASJQ34fa
xr0XRGAcB+I6KO7ah5f/8u+w7StfR/nAaLiFtxke5/ZjjIvh896MdLYn5vciMZ4Yeff2p7/+D2FX
slgMAG1CjIOjh57D0YNPh11KYuWHl+OaL34WIzdtgdoAtuad8vPFceBk0zj69DY89PHP4vCjP1mi
Stsbj3P7yncOY2jNGxDX1+G6+AQALgJsByIIvBKmxl4Ou5LE6jx/Da7/H3+AlbfcgKBSOW1TAgAN
AvjFMnouWo8tf/WfsOLGa5eg0vbG49zeytP7UZ4+yAWBbYIBoA2IGEyObYfPhX+hyA8vx3Vf+V0M
vv5K+MWz/x4ElSpyywfwxq98AcuuuaIFFcYDj3P7U1WMH94GxHoKID4YAKJu5uz/6PawK0kkN5/F
dV/5PAauvhR+6dwDmK15SPd24/q/+AP0XHRBEyuMBx7n+KgUD3IUoE3EKABILP/MbPrDs/8QiOCy
3/wEhq5/HYJyZdEPZz0P+ZFBvPYP/g3cQq4JBcYEj3OsHBsFUIT9+tm6P/EQowAQQzz7D9WKN70e
F37kAwiq1aY9ZlCpYmjL63DhL3+waY/Z7nic44ejAO2BASDC6nP/r/DsPwTGdbDp4/8MJpOG2uau
aLbVGjb+wvuQHx5s6uO2Ix7neKqPArwY88sB2x8DQEQJBDaooTixJ+xSEmloyzVYccM1sNVa0x/b
+gHyq1dg/T//6aY/drvhcY6vSmkUtfI4bxQUYfzORJUxKE8fQq06GXYliWNSLi786AdhUqmWXc+s
VQ/r/8VPIT+yvCWP3w54nONNbVC/YZnEZ848bhgAokoV0+M7AcR5Q41o6t64DoPXXtmSs9IZNgjQ
sWoYwze+oWXPEXU8zvFXnNiNwK8gTgvn4oQBIIJEDGrVCZSnD4ZdSiKtuPE6pDs7Wr6bmapi5Kbr
ISaZv4Y8zvHneyWUpvbD8NhHEr8rESRiUJrcD2tPvwsaNZdJp7Dy5uuhtvU3NLGeh2XXXIHCyqGW
P1fU8DgnhaI0uTfmWwO3LwaAyBEEQQ3FiV1hF5JI+RWD6Nm0HtbzW/5cGlhkB/rQv/mSlj9X1PA4
J0e5eBC16gSEawEihwEgYkQMauUx1KoTYZeSSANXXYJ0b3fTL0k7GXEMBq6+dEmeK0p4nJPDBh5K
k/sgwj0BooYBIGJEBOXiIV4/G5LO89fApNyle0Jr0XPRBRAnWS+OPM7JUi6OQrX10z10dhgAIsZa
H+Ui72keBjEGPa+5ABosXfjSIEDH6mGkOgpL9pxh43FOnlp5DL5X4iWBEcMAECEiBl5tCrXyWNil
JJKIINPd1djDfGmoAm5HHuIm58yUxzl5gqCK8vRBGE4DRMoSjsG1UAcgVtp+kYkRg2p5DNa2fmEU
ncjtKKCwehgaLOFQpbVId3ei64K1GD1ydOmeN0Q8zslULR2B9K9v+9fp+p4G8biqgSMAUSJAtXQ4
7CoSy6RduB35pTwxharCpNNId3cs3ZOGjMc5mSrlMQSBx1mACGEAiAgRIAg8VEoc/g+N6pIOS8+z
RKvhI4HHOZH82jT8WhHcFTA6GAAiQxq/INNhF0JE1HTW+qiWj/DmQBHC70RECOf/oyGsk5OkjYvy
OCdSpcgpzihhAIgIBVAtc3FSmFQV6odwrbK1S7IjXlTwOCdXrTrJk5wIYQCICFULj8P/ofImpzG1
ffeSXiomjkF1bBzjz7+8ZM8ZNh7n5PKqUwiCWgyuBIgHBoAIEBHYoIZadSrsUhJNrcIvV5Z4dFpg
PQ+2lpwbP/E4J5dVH36tBC4EjAYGgEioBwAbVMMuJNE0CDD21AtLe2bqOpjauQfeVHJGf3ick0ut
5Y6AEcIAEBG+V1qSW6PSqRV37VvSLWqNMZjesTucOfEQ8TgnlaJWGYdwBCASGAAiQETg14q8Z3YE
HHnsaXiT00t2hqKqGP3xk4n73vM4J1fglRGXnfTaHQNAJAi8WhH8pQjf1PZdmNq5B8Zt/S7ZIoLa
5DQOP/5My58ranick8v3y7zbaUQwAESAQmEtFydFgV+uYN8P7l+SW9WatIujTz2PyW07W/5cUcPj
nFzW+o0AwGmAsMUoAEj7/lGFxysAImPf9+6rr1Jv8fC0OC723n0vrJfM8MfjnExedRI28Brf93b9
E4+7GsYoALQ7puGoOPLEsxh/7iVIC89OxRhUj05g7/fva9lzRB2Pc5Lx9S4KGABCJ1C1nAKIEL9U
wbYvfw1iWvfr4WTTePVvv4eJ519p2XNEHY9zMqnOTHkyBISNASBkIoANavCqk2GXQnO8+rffxdhP
nodJp5r+2GIMauNTePFLf5X4Vek8zsmj1mvcFZDCxgBAtABvuoQXv/TXMKb5c31OLoOdf3M3jj6z
remP3W54nInCwwBAdBI7vnkXdt/9Izi5bNMe06RcTL2yC0//3p827THbHY8zUTgYAIhOIqhU8eiv
fw7TO/fAZNKLfjxxDDQI8Oiv/w6Ku/c1ocJ44HEmCgcDANEpTL+6D/f/wqdQOXgYziLmqcUxgAge
/dQXsOe79zaxwnjgcSZaegwARKcx+vCTeOCXfhPl0bFzak7iOlCrePKOL2LbV77eggrjgceZaGkx
ABCdgf0/fBD3/NyvorjnANx87swuXROBm83AVmt47FO/i2f/8M9bX2ib43EmWjoMAJHBy5SibvTh
J/G9W34e2776TQSVCtx8FsZ1IWbO9cwiEMeBk8tCjGDfPz6IH7znI9j2Z98Ir/A2w+OcBHy9i4JY
7MRw3qXvHVSbftqIDLbb9b4CwGqAfdt/iGr5aNjl0Bnqu2wTNvzC+zC05bXIDvTBLeSgALTmoTI2
jrEnnsNLf/G/se8HD0AD3oL2XPE4x48xLkbOfwvS2d42vSmQ8SDy7u1P//U/hF3JYrX+ThxLRWTJ
bi3aTKoK46TguHkADADtYuwnz+PHn/z/keosoGPtShSGl0MBeJPTmNi2A9WxcaDNwmgU8TjHjxgH
TioHiKI9z0HbseaFxScAtKvZ0NKOSZi8qSKOPv0ijj79YtilxBqPc5zMBDYBpwLCxTUAESBi4Kby
YZdBRNRybqoAMTz3jAIGgEgQOAwARJQAjpuDMS7vzxABDAARYZzm3wyFiChqjEkhTvPo7YwBIAJU
FelMD6QNFzHSiYzrwrjNv7lNUhnXgXE5ZBwXqUwHRNh6ooC/VZGgcNwMRByo+mEXQ+egY80Ill9/
NQavuRIdq4ahajH+/Cs49NDjOHDvw6gd5e2ez0a6twtD178Og6+/Ej2bzoeIwfTufTj048dx8N5H
Mf3q3rBLpHMicNMd4OK/aGAAiASFm87BOClYywDQTtxCHq/5lZ/Hhn/1fmT7e+tXddj6FR3DN16H
C3/5g5javgtPff6/Ysc37gy52vaw7vZbcelnfhmd562GcRyobVzfbwzW//OfQuXIUWz706/h2T/6
KvxiKdxi6ayICNKZTs7/RwQDQATU9wJII5Xphu+Vwy6HzlB+eDne8JXPY8UN1yCo1BBUqgt+Xue6
lbjuK7+LZddcjsc+/QXYmrfElbYHk07hqt/9FDZ++P1QG8DWagteHJvu6sRl//ZjGLxuMx748GdQ
2ndwyWulc2OMCzddAEcAooETMRFhxEEqzSsB2oVbyOG6L38eK7ZcA79YPuUudNbzEdRquPCXfg5X
fPZXlrDK9nLFZ38FF/7SzyGo1WC9k4+EaRDAL5axYss1uO7Ln4dbyC1hlbQYTioP46TBABANDACR
IUhle8Iugs7QRZ/8EIZuuAZ+6QxHbFQRlMvY+JGfxchNW1pbXBsauXkLNn7kZxGUy2e8s59fKmPo
hmtw0Sc/1NriqGnS2W4YJ8XNGyOCASAiVC2y+QGujm0DhVUrsPEXP4CgWjurf6dW4aRTuPjXPgyz
iHvex40Yg4t/9V/CSaeh9uw6Q1CtYeMvfgCFVStaVB01UybfD7ad6OB3IipUkc50cUfANjB0w+uQ
XdZ3TjefCao1LHvdZbj6C5+GSXEJDgBs+IXbMXD1pQhqZxeogPp0QHZZH4ZueF0LKqNmEjHI5geA
trwBUDzFLABI2/5RAMbJIJPra8FxoWYRYzB4zZWL2rPBej42/uL78bo//P+QHexvYnXtRYzBRZ/8
EDZ//jfq7zjHcWERqX9PTMxezmLGTeWRznQ1pv/Df81d3J944G9MlIhBpjAQdhV0CmIEhdXDULuI
sxhV+OUKLvjQbbjhr/4QPRdd0LwC20RuaBmu+aPPYvPn/jUgWNTxVGtRWD0MMfF5YY6jTK4PxslA
uQAwMhgAokQtsvllXAcQYaqYvc5/sfxSGcteezne+u2vYNNH/1lipgRGbroeb/m7P8X6n/8ZBJUK
cJbz/guylgvLIi5TGGjLW7bHGTtNlKgine1GKtMddiV0EhoEGH/2JYjTnF+doFZDurcbV/3up3DD
1/4YfZdvasrjRlFh1Qpc/Xufxg1/9YfovvB8BOVKUx5XHIPxZ186pzUZtDSMSSHXMXTO0zzUGgwA
EaJQOE4GuY7lYZdCp3Dwocdh/eY1Gw0CBNUqRt52Hd72nT/H6//kDvRdFp8gUFi1Apf95sdw8/f/
Jy786AcBANZr3mZI1vNx8KHHm/Z41HzpbA/SmW4oFwBGSjLGHNuIQpHrGMTE4RfBzTKi6dADj2Fq
+250rlt5yg1rzlZQqcHJZnHBh34Ga97zNrz6t9/D9q/fiUMPPt6WZ7e9F2/Amve8Ded98D0orFoB
W/UQlBfeLfFcmZSL4t4DOPTAY019XGqubGEZjHFgbfv9HMcZA0DEqLXIFpbBTefh14phl0MLqI5N
4Ce/8ye47s++UJ/TbOKwploLv1SBk81i/Yd+Buve/y4cvP8RvPo338WBex7G9K59kR5GzfT1YPl1
V2HlLTdg1a03It3TBVvzEJSaM9w/jwhgBM/8hy+jOjbR/MenphAxKHSNRPnHNrEYACJH4bh5dHSv
wfjoc2EXQyfx6t/cjcFrrsDGX/rZ+lltk1/d1Nr6HLkIht98LYZvfAMqo0cw+vCT2PMP9+LAfY+g
tPcg7DlcO99MxnWQ7uvB4DVXYOSm6zF0/WvrK/IdB7Zaa9o8/0KcbAYvful/4aX//n9a9hy0eNnC
ADL5AQ7/RxADQBSpotA1gonDL/CXJqI0sHjs01+AGION/+r98FsQAupPpLM7Dqa7u7Dq1hux6tYb
UTkyjqmXX8Xooz/Bka1PY+KF7ZjeuQdBpQrrt+aOkmIMnGwGuRXL0L3xPPReciEGr7kCPZvWIzc0
AOO6CDy/cbOjFt7wSAG3kMWBex7B1n/7+5EeESEg3zkCMS6UdzqNHAaACFK1yBQGkM0PoFw8FHY5
dBLW8/Hob3weAFobAhrU2tk7DqY7Cxi4+hIMXnMF1AbwpoooHRxFac8BjD//Mqa378bUjj2wnofx
51+Gej5UFd7UNNTqwluZCODkc3DSKQCCrgvWwu3IIz+0DB1rV6L3ko3IjwyhsHII6e5OmFQKGgSw
fgDr+U1dD3HygwC4+SwOPvg47v/wp1s6wkCLZ5wMCj2rocq5/yhiAIgkhREXHT1rGQAibqlDwAy1
FlqzsI0zbSebRte61ehevxbDN74BarU+EmAtqmPj9c/3A0xt311//wLXY4sAhVXDcDvygALpni44
mRTEGIjj1B8jCKCBXbqGP++LbjT/hx7Hff/i13kb4DZQ6BpGKtXBkcyIYgCIKGsD5LtH4B7Kw/dK
YZdDpxBWCJhLrdaHWBfoyZn+HgACAZBfteKUG5naIGjULlBrl77Jnwybf9sRMejoWdtYKBt2NbQQ
BoDIUqRSHch3jWDyyEthF0OnMTcEbPjF9yOoVpuzw10TaFA/+1IAaMPLCQHALeRw8IHHcN+H/jWb
f5tIZ3uQ7Rjk2X+ExSYAGMiibtASTYrugQ2YHt8JG7RwURU1hfV8PPJrn8PUjt24/N99EiblRucM
uk2JMTDpNF766jfxxG99EZVDR8Iuic5Q98AGOCZdn/+P1WuzQI0TdhFNwZ0AI0zVIpPrQ0fPmrBL
oTOk1uK5L/4F7v3g/4Pi7v1wspmwS2pbJp1CUK1h62/+B/z4k3ew+beRTK4XHT1rePYfcQwAUaeK
7oGNME4q7EroLOy5+x58/52/gL3fvRdOJgNx4nHGsBREBG4ui4nnt+Mff+ajeO6Lf7G4uy/Skute
thGOkwEn/6ONASDiOArQvqZ37sWP3v9JPPaZL6B2dAJuNhunW4m3RP0SROD5//KX+MF7PoxDD24N
uSI6W+lcLzq613Db3zbAANAOOArQtqzv4/k/+Z/4/js/jD3fvQfGdeGk02GXFTniOnBzGYw99SJ+
9HO/ikd/4/MoHzgcdll0Dnp49t82GADaAEcB2t/4cy/hn973cdz/4c9g7JkX4WQzMG5s1uCeMzEG
Ti6LyqEjePK3/xjfu+Xnsfe794ZdFp2jDM/+2wpfgdqFKnoHL0Zxci8Crxx2NXQONLDY+b/vwp67
f4R1P/12XPxrv4jO81eFs6lOyMRxYNIp1MYn8OIffRUvffV/o7h7X9hl0SKICPqGLodx0lAGgLbA
ANAmVC1S6S70Dl6Mw3sfDbscWgR/uoSX/vv/wd7v34+Rm7dgw7+8DX2Xbarv+1/zYr23vUml6rfw
3b0Pr/zl3+HVv/0ejj67LeyyqAkK3Wvqd/3jgs22wQDQVgJ09Z+P6aM7UClxfrTdlfYdxEt//g3s
+MadWP2ut+K829+BweuugpvLIvA8qB+Psyhx6tfyw1qMPfUCdnzjTrz6t99Dcff+sEujJnHcLPqW
X9J4K74BNm4YANqIqsIxKQyMbMbeV37Iu2vFhD9dwva//nvs+PqdGLz2Sqy8eQtWvfNGdKwZgXEc
BJ4Pnd2itz2I48Ck6i8v1cNj2HP3vdjzD/dg/48ehDdZDLk6arbe5Zcgnevh0H+bYQBoM9YGyBYG
0dW/HhOjL4RdDjWRBgEO3vcoDt73KJ75gy9j+XVXY+Tm67H8DVcjPzwIt5CD9QKo70dumFWMQBx3
dvfD8sFRHHn8Gey5+x4cuOdhTO/cG3aJ1CLZ/AC6+s8HuOlP22EAaEOqFn3LL0G1eJhTATFVHZvA
rm/9ALu+9QOkuzvRe+mFWP6GzRi64Rr0XLge6Z6Z2/Ha+g18rF2yUCDGQIwAjgNjnPrtiKeLmNrx
Cg7c8whGf/wEDv34CVRGx9pq1ILOnuNmsWzl1TDicte/NsQA0I5U4bpZDIxsxr5XfgjLqYBYq01M
zRkZ+DMUVg2h+8Lz0XvJRix77eXoXLcKmf4epLo7YVwXIvU7+anqnKkDAaCzNwY6GTFmdt92AQDX
gUAgTv191qs3e29iClM79mDs6RdwZOvTmHhhOya3v4qgVGnpsaBo6Vt+CTL5ZZyObFMxCgCCJG2z
Zq1FtrAcfUOX4/C+x8Iuh5aI9TxMbd+Nqe27seeuH0EcB24+i+xgP7rWr0XnulVI93ShZ9N6pHu7
UVg5BLcjD1iFk0kj1dN10scWEfjTRXjTRcAI1AswtWM3gnIFR558Dn6pgsmXdmB6514U9+yHXywl
7vJFOqazZy26BzY2Rp6S89obp681RgEgedRa9Cy7ENXSYUyN7wy7HAqBBgG8qSK8qSKmXtl17AMC
GMeFk8/CSaeh1iLd04Wu9WtOOiwvxkFx3wGU9h6AGAO1Cm9qGhos3fQCtYd0rgf9I1eh3gz5s9Gu
GADamgIw6B+5CtXqOGrl8bALoqjQ+jbEdnIaMzeSro6NY2r7rlP+M6LTEXGwbOR1cFN5rvpvc9wK
uM2pWripPAZXXgPH5a1niai1BoavQq5jOZt/DDAAxIDaALnCcvSv2AwRfkuJqDW6Bzaie2ADm39M
sFvEhLU+uvrXY2D4asRpkQoRRUNX3wUYGLkKyks7Y4MBIEbUBuge2IDugY1hl0JEMZIrLEP/8JWY
uZyU4oEBIGZUFctGrmIIIKKmyOYHMbR2CxwnzY2dYoYBIHYUqsCykasZAohoUbL5QaxYdz0cN8ed
/mKIASCWGAKIaHHY/OOPASC2GAKI6Nyw+ScDA0CsMQQQ0dnJFgYxxOafCNwJMPYUqoKBkauRSnfi
yP7H+UtNRAvq6r8A/SuuhOOk+TqRADEJAAXACC9/PyVB7/KLYRwXh/duhbXe6f8JESVG97ILMTB8
df1ukmpn7wpJx4vPcYlJAKDT0/pmQQMbkcp049DuB+BVp8MuiohCZkwKA8Ob0TWwoX4LaZ75JwbX
ACSM2gC5jiEMn/82FLpWhl0OEYUone3BivNvRNeyjY3Gz+v8k4QBIIFUA6TSHRhadwP6hi6HiBN2
SUS0xDp712H4/Lfyxj4JximAhKqnfUHf0GXIFgZweO9jqFXGwy6LiFrMcbPoG7oU3f0bARE2/wRj
AEg0hWqAQtdKpLO9OLJvK6aO7gCHAYniKdsxiIGRq5ErLIMNAoDz/YnGAECw1oebymH5muvQ2bsO
h/c/jlr5aNhlEVGTOKkc+pZfgq7+CyDGhQ38sEuiCGAAIACYXfmb716FkUI/Jg69gPHDz8MGvFyQ
qH0JOnrXom/oUmSyvbAacMifZjEA0DxqfThOBv3DV6DQswZjB55EcXIP7wJG1GYy+X70D12OfNcI
gPpIH9FcDAB0gvq1wAEyuT4MrbsB5akDGB99HqWpvQwCRBGXyfWhe9mF6OhZC2NSUOUZPy2MAYBO
auaFI981jHznEEoMAkSRNbfxO04a1gZs/nRKDAB0WjNzhscHgfL0ASiHFYlCJI3Gv/FY49eAw/10
RmIUAOKzP3NU1YOAIN81gnznClTLRzF1dAeK46/Cq02FXR5RYjhOBvnulejsPQ/ZwiCMUx/qP9b4
+XrYOoK4XCodowBArVd/UZkZEcjk+pDJD6B3+cUoTexBcXI3SlP7YYNamEUSxZKIQbYwiEL3KhS6
VyOV7gQEUGvnrOxn46czxwBA50zVAmphnDQ6+y9AZ9961CpHUZrcg9L0AVRLhxH41bDLJGpbxkkh
k+1DpjCAju7VyOQHYIxbv5xPg7iciFJIGABo8VShWh96TGV70JvrQ/fgxQhq0yhPH0C5eAjV0mF4
1SnOTRKdgogDN51HJjeAbGEA+c4VSGW6IeJiZudO/g5RszAAUHOphW1sKuSmCujqvwCd/RfABjV4
tWnUiodRLh5CrToJrzoJaz1uTEKJJGIgjotUqoB0tgeZ/ACy+UGksl1wnAwgAqiFqp0N2ETNxABA
LaPQ2eYu4iKT7UUm14fOgQ1QG8yGAr9WRK0yDt8rwvdKsIEHrzpZfwy1jSsNONZJ7UXEgRgXCkUq
VYCbykOMi1S2C6l0B1LpLqQyHTBOGsakADEAtD6nz+F9WgIMALREFKo670XNcTNw3CxQWIaZlbX1
zwkQBDUIABv48GrTIdVMdK4UTioHx83NrpMxxgUgEDFQaGMvDW1svGV5Yx5acgwAFBptvACeeKYj
cN0sAMBxgVSma6lLI2oChULr0VaP3W+Dm/NQVDAAUCTpvJ0G+YJJ7Ysj+RRVJuwCiIiIaOkxABAR
ESUQAwAREVECMQAQERElUGwWAYoIhNtgExFRSwmcmJw7x+OrICIiorPCAEBERJRADABEREQJxABA
RESUQAwARERECcQAQERElEAMAERERAnEAEBERJRADABEREQJxABARESUQAwARERECcQAQERElECx
uRkQwDsBERFRq8Wn13AEgIiIKIEYAIiIiBKIAYCIiCiBGACIiIgSiAGAiIgogWJ0FQARxY1Cm/p4
EqMV3ESLxQBARC2nUEBn2rnOf/+xNyDGQFQabwhSJgOR5jVtL6hC1c5/pwhULVT1hOcSGEAYHCie
GACIaNGOb/D1twERA2k0ciMGuVTXbDMVMehI98JIfSZSUH9bZt+WeZ+/aAJUvGkE6p/woWJtHIF6
mK6Nw7de/RlnPt/68Gw9OOjM1zb7kDJbO4MCtRsGACI6rTNu8G4njHHRke6FI26jwbvIpTphxCBl
MoDUz/BFBWIM5g8C6HHPqvM+vliZbH7B9/flRiACqCoUFoAACvi2BotgNjgUZwJCo89P18YR2Boq
fvGEoAAwGFC0MQAQ0ayZhquoNzHB2Td4EamfxetMQ2+0Q9XZIDH7XNaeqpzmf30anOKDJ77hmhQg
KWScenDoy40ca+WNwAAovGB+UCh5ExivHMJ0bQzWBvNHEBpTDTPHligsDABECXTaRp/qRk92GTrT
/WfY4HX2bVUFjp9nb1PHvq4FgsOcwLBQUFjZtQleUIGFnTeCEKiHYm0C07UxVPwigwGFhgGAKOZm
m3KjURs4SDlzG/0gOtN9xzX6LIwxjX83dwogXg2+WU4WFFyTBgTzRxAaIweeraBUmzxtMADAUEAt
EZ8AIAD4C0IJd3yjNmKQdnLIp7pgxEVXph/dmWXIpbpnz+iNceYFhJkz+cAuNFzO37GzoY3/q68r
mPtOwJUMurODAAR9uZULBoOZqYSid7S+zkADAAoBRwrCI7PTWO0uPgGAKIHqjd7ONvuUkz12Zp9Z
hq7MMhTSPUibXD0jN87qFXZOoz9xVTy13rGRmdl3AABcSTeCwZyphEYomKwdRmA9FL1jIwV2zroG
hgI6GwwARG1kpnnPPbsvpHvQnVk2/8y+EQSOfb6t95clXnRHZ68eDI6bSmiEgu7sckjjc+qhYAqT
tVFMVEYRaP1qhLmhgIGAToUBgCii5jZ7MQYCzGv4s2f3Tm5es6/PAlgEnKePjZOHggF0Zwexqqs+
fePbWmOkoB4KZqYOGAhoIQwARBFxqrP7zkw/DFzk010nNHw2+2Q6NoVw7HvvSmpeKDh+lICBgOZi
ACAKyaka/kJn9zOL9Njw6WSODwXHjxKcSSDgxkXJwQBAtETOtuHz7J4W62wDwbR3bOOiQAMYyOzW
zBQ/DABELcKGT1Fz2kAQVGDVouxP42BxO45W9qPqlzhlEFMMAERNwoZP7eaEQGDSAICMm0dPdpBr
CGKOAYBoEVQVVgM2fIqF2ds9NRr8uawhYCBoHwwARGdh3lm+McimOrAstxq9uRVs+BQ7zVhUyEAQ
XQwARKdwumH9zkwvUiZX/1w2fIo5BoJ4YQAgmkP12KV2ZzSsr3beVqxEScJA0N5iFAAEvFEJna1T
n+EPcFif6CyceSA43AgEY6j4JVj1G2GgHS45rG/GHAcxCgBEp3f6lfrdbPhETXImgaBcm8J49RAO
lV5FsXYUtvG7xtGB1mMAoFhjwyeKjoUCQVd2Gbpzgxjp2oDp2jgmq6OYqByeMzrA6YJWYQCgWGHD
J2ofszc5UkDgNO5qudD6AQaCVmAAoLbGhk8UFzpvQe2pFxQyEDQDAwCdnWbfT16k/ucMzazQZ8Mn
irezu8LgWCBQtbMbGjEUnBoDQFJZC0AAe9wlbHZmdavWG7MxmL26QgAp5M+qYZ+OlsuAH+CEKzhs
vXHXn6u+6lbEIOPmUMj0oCu3DF2ZQTZ8ooQ4s0AwiUB9lLwJjM+7yoCjBAthAIir2QZvAWi9sQvq
DV0Eks8Brgsz0Ft/nyrgOHCGlwOOU/83jgNneAhwpP5x4zQ+v/HxRRPo2Di0VsW8ACCAPXAYqFSh
h44A5Rq6svUz/N5yHlmbRqoGILBQa4GaP1tNPS/I7MOp4S87URwtHAgGAQB9uWGs7Np00lGCQAMA
CoEkOhQwALSrs2nwrltv7OlU/e8575d8bk7vldl/P9vg7XGN3i5wtn7OFNJZODbAIAYCAyMOnE0u
xBiI1cYCIYMpWBQrPhBYpCdrEE+RHavAqdjZx8gcqcLU6h83noVTCSBW64+DY4GAwYAoXmYXFM5x
qmmDwPooeuOYrs0fJQCSM1IQmwCgqvHcB2hmzt1q/b+dc2nwM4298TjQ4wLEHMGZ7Gq3+LN/adxn
3MABFDDi1H/pIPWHtxaAxbEJiXpdQVqg4sIv1H90p9d0zB88aAQGpxpAAp0NApmxGvL7SsiOVmD8
ucEA9dENqYcCBgOi+DjVtIE0Pn78boWBeqj4RVT8YuxHCmIRADoKy+F7VSgCeEEVVv3ZjwnqjU+i
ng5O2egdmMEBOGtWwlk1XH/7bBv8go299btZzRx3kfqZvRFn9u1z+p4oIHqsbjnJ12DTBioyGxSm
1gpweT/cij8bDGZHEKoWmbEqsofKSE35EGUwIIqj4wMBcOIogULh2xpKtckTRgrKfmnev213sQgA
lw69Dcb3oWJR9qYaG0nUk1zZLyKwPnxbi04wsArYAIrGGavrQAo5wDlNo3edyDX4+QSmsZXnTLOf
2dpzyY/z8UEhqP/38cFgdgTBAm7FR2asCuMrMmMVmEYwyM0LBsemEhgKiNrfwqEgtfBIgTcJ1fqV
S9ue/GpoNTdLLAIApqfh5rsgBkibDHoyg9CueqP0ghpUA1SCIiaroxivHkZgPVT8aQTqw7P1j+ts
s5DGGjKZfRsiEAVmV8bX/2t+S5vTbCCN81LVY+8PbGOhnYHp6oAM9EFSLszKYThrRmAGBwCnEQRO
1uhrxyfPpd+Peu4ZPQA4jTP6mWZ/ukZ/7CiH5LhgoNDZnb1t2qA8nIeiHgxUALGAMxsMjk0l5EbL
SE37EF8hqtDGSAHmhILQv1YiOkcKqwqZMw3pShrdmUG4Jg17/NqoNhWPAAAAqM/91q8BPdYoUyYF
IIWMm6vvMIW5wcCiHEzDWh/T3jgC62Han2gEhCkEGtQDgg1Qv7JUIdpogDDQuXPPM3NDqoAfQKxd
4Mx+BGb1CMzQMkhHoR4mHFNv7jM/UCE3+lM1+LnvP9cz+qg1Q5n7twIIFMciXp02ggEATK8VHGlM
JaSP1pA/UIJTmzOFMO3D+LY+a9i4gpEjBUTt58Tf2voiw0ADSEymAWIUABY2syHECUM8JgUASLtZ
AILe3PDsUM9MQLCNkYOZOSBfPRS9CQRBDeXGCIJofRjf96sIHMB0FmCWL4NZPQxnzUrIYD9k5sze
cQG19dGA2aF7H0vRFo9v2K1q8LGkx6YQ5k4llFfkUBqpB4OZKYSZUJDfV4bjWaQma0hNeTB+/fvN
qQMiiorYB4CTmR8MTuTOGTkABH25YRir9evOVeGhBgsLP59CtT+DI8ssppenYYYGIB0FqCNQG8w2
emst1J8JIKbpPX+mkc8wx719/G022eAXqREKZgIBMCcUDOchVxy7GmE2FOwvIzt6bJQAYCAgovAk
NgCcjqK+4EsbZ/jqCKp5F9X+HIor8qgM5evv683Az7uAa5C2qO9gZxXwFYDT+IPG3HA85o3oJGZC
ARYOBdDjRgkYCIgoRAwAc8xuOtNo+H7eRaU/W38BX5FDpT8LP+9CHZldDV7//Pq8/anbO5t/Ih0X
Cs4lEMz9m4ioWRIdAM664Tc+V2KyApRCcNaBoFLf0bAa1BcXcoSAiJokUQGADZ8i5wwCgVhFeryG
nhcm0LF7Gi6nDIioCWIdANjwqe0sEAhU6j+7xZEC3DLXEBBRc8QvAFjA2PpQKRs+tb05GxcJlIsK
iUIkVmFUYeKxDUB8AoDxA8AxqHWmMHlBJ4qrCmz4FD9NWFTIQEB0Zk4YRS64KC3vQK0rC9wZdnWL
F4sAULx2CBPpHCpDeZT60wgK9TvMseFT7DEQEDXNmUwb2+4OBCYAfjvsahcvFgHgwLXLYd0MjArU
DyA+Gz4lFAMB0Rk7l3Vijipc//SP3Q5iEQAwDTgFW99b/yQ7+xEl0hkHgjLy+0vIjlaO3c9ABDpv
Q8mZzawYEKhdHP/zWr/Vt1htrBNLodKfSew6sXgEAMy9Tx8RndQpA0HjJkfj9Tsedm+bRPZwFSao
35FSjXJ0gNqMHHeWb+DnHZSHchi/sBulodw5NXyNyV7qsQgA6VTOVuH7MfmeEC2dhQLBUA6lFXkc
vaQXmcPVxuhAuTE6MHNjI4Ea7lBI0bPwsH4G5RX5xll+fft2NTLb7M/uDF9V1Hgt+wKWUCwCwOjW
Byb7ttzwjNpghdog7HKI2tecQKCOzBkdULiVYM50AQMBRcMZN/wmDOuLMbBebdJVfaYFX8qSi0UA
yA0fVTjixeQWzUTRcMrpAgYCWnqiOu8Kr1Y3/AVrAKxqLRbLAGMRAIDNgI3L10IUUecSCKY8iM68
+DIU0NmZd3bvCoKsAzWCSt/SNfzjqarjjTvm9J8ZfbFomrfu2xz84Lz9uyQe3xOi9nAGgSAzVoXx
FZmxKvL7OEpAp3ba4fy+DNQ0goC79Cv1xThQcfY4pXKp5U+2BGIRAO64Q+w1d+3c7bq5sEshSq4F
AkFpOA8AmFrbAVx+mmmDxhVb3IsgGWaa98x/n+lw/sz22OKFcGmeGDip1B5n94Hy0j9588UiAACA
GuXqP6IoaQQC4Njfp5o2cGr1EYPsoepsKFBI/TJu4UhBO1tw7r7gotpbP6MvD2VRWpFf8uH8c2KD
2Kw2i00AcJz0M9aqjxh9TUSxc7Jpg5H6SAHscZsT7SvD8QKkJj2kpjhS0A5OOLM/2dx9XwZBwYFC
ot3w5xBjENTKz9x/x5u4CDBKrMVhI4EHEZe7ARK1iZlAEBz7nZ07SiBXNLZfrZ5kpGCBRYYARwuW
ytymDeDkZ/anmrtHdBv+8RQKhRwKu45miU0AcAPZFgTVkjhOThkAiNrXcaMEwMlHChZaZGj8AE7F
zjmTZDA4V3OH7oH5jV7RmLMfyKA8mIO6gvJgDpWBDIL8iWf2oc7dN4mq+iaV2hZ2Hc0SmwBgaxMV
yXftFUG/2thM0RARcNKRgoUWGUqgSE/WYLxTBQPU7xsigMqcdQYJ3VBcZk6aGi+dc4furWNQ60lD
HUFlWQaB66CyLAN1BdWeDPxCfc5+5t+145n9GRGB2KAMk9obdinNEpsAkHria2X/zR/bDj+4lDsC
EyXDTIOZ+dtmTP3MtKP+0ja1rgO4Yn4wEE+RHavCqQbIHKnC1CzSkx6Md4qAMPuE9b9mQ0NEzZ65
zzjuDH723Y5ARRDkGo2+O10/k1/eGLrvzUAdgc2axs2hZPZMHgBgG2f1x9+BNcLH5lyJMQgCfwrB
+O6wa2mWWH2bXv+9nb/jpHOfCSqxuEKDiJpF5jdtFTTO6I6tMThpQKja2RGC9MT8oDD78DOB4fjn
a9WXc3yDb5jb0OvvqE971HoajX1ZFmhMg6gBysuyULf+cWvMvEZ//NB90plUBjDmHw8+tfWWl3/l
lmrY9TRDbEYAAEDg7FBreb9SIprvuCYmM+9ssOl64/ML9ZfE6TWFeQFhxrGg4MF4dvbBMkeqcCp2
9pUnc6RyLDg0+euAM7+Rz37ouIauRmZrD3LOsTP4OY81e0zmztFrzIbum0REYG2w4+Wxh2NxIyAg
ZgEA6dQz8G0FIjleCUBEZ+w0AWHG8UFhxtTqwrwbkh8fHJptXiOffedxDf2497OxL5IAtlZ9Bnfc
EZtFZrEKAN7Y2Da3UBgXMTnlvkBE1GwnGQ4/WWBoFTbypaeqNWRysbgL4IxYbZ5f/MkzU046+6Q4
sco1REQUIjEOrO+NBSgzAETVc3fcXvMqlUfAmwIREVGTiOPCSaWfsNuOHAm7lmaKXad0U6mHEdjY
LNIgIqKQOQZepfrI1o9cFaveErsAUKtUn7CBd0SME3YpREQUB4H13FTq4bDLaLbYBQC798gRk84+
KS7XARAR0eLMzP/XKtUnwq6l2WIXALZ+5CpP/co/SUK39CQiouYR14WkUg/kH915OOxami12AQAA
NJW531pb5X5ARES0KCIIvNoD98TkFsBzxTIApA+OPgXoi5wGICKicyYC63tFV80Pwy6lFWIZAO65
/eJptXo3AwAREZ0r46YAYx7rfPHpF8KupRViGQAAwFFzl9qA0wBERHRujIH4wV13x+TmP8eLbQDI
qTwGBacBiIjo7DWG/wNH7g67lFaJbQD4/k0rimrt3dwWmIiIzpZxUxBjHut99ukXw66lVWIbAAAA
xnxHbVAFLwkkIqKzYRxYG3wnrsP/QMwDwGj1yYch8rBxU2GXQkRE7cIYaFA7on7wzbBLaaVYB4CX
b7mlaq3+L5hYf5lERNREJpUGYL7z8I//YlfYtbRS7DujdYI7NbB7xOG9AYiI6DREoNZ61g/+F+64
w4ZdTivFPgA88qZVe8TIneKmwy6FiIgiThwXsPZpr3bo3rBrabXYBwAACKrVL2vglbgYkIiITkUc
BxB8eeu7riqFXUurJSIAeLsOPw3IvfV5HSIiohOJ40CDYI9f0zvDrmUpJCIAbP3IVZ71a3+kqh5H
AYiIaCHipqBq/+yRW1btCbuWpZCIAAAA3qtHfgjoDzkKQERExxPHgQ2CPYFX/krYtSyVxASArR+5
yrMeRwGIiOhE4qYAtX/2yC0bEnH2DyQoAAAcBSAiohMl8ewfSFgAmBkFsNb6HAUgIiIgmWf/QMIC
AFAfBRAxPzDpTNilEBFRyMRxoTbYm7SzfyCBAWDrR67yYIPf0sCfFo4CEBElmhijKub3knb2DyQw
AADAg29d+ZAKvsZRACKi5DJuCgo8KZPjXw27ljAkMgAAQOD7vxPYYJ84btilEBHRUhOBivhq5d89
+J5NU2GXE4bEBoBHblq7A4rf402CiIiSx6QzgLXfXHn0vn8Iu5awJDYAAEBHYL5irf8QpwKIiJKj
sd//ATHO5755++1B2PWEJdEB4Ps3rSj6nvyaWr8oJtGHgogoMcRx1Vr9/AM3rng27FrClPiu9+jb
Vz6kit8Xbg5ERBR7JpMFRO5KS+VPw64lbIkPAABQtO5/sIHHqQAiohibGfp3fHzmnjetq4RdT9gY
AAA81ZgKsDbgVAARUUyJk1Jr9fP3vnXo6bBriQJ2u4ZH377yIRjzWXHTGnYtRETUTAqTzUGt/7XR
ytSXwq4mKhgA5hitTP9ntf7XTDYHgDmAiCgOjJsGLJ7xa6XfePmWDdWw64kK7oV7nNfetW1lKtv9
D7D+xdb3wi6HiIgWQYyBGlMUV97+4A0j94VdT5RwBOA4j9yyYY8a+aiqlrgegIiovUkqAxjzWTb/
E7HDLeDBGwbvU+Bfw3EtbxtMRNSeTDYPqP3KaGX6P4ddSxQxAJzEQ/d/+b/BmP9quD8AEVHbMak0
1K894Ir9DOf9F8bT21O46BlN9xzc/zfiuO+wlVLY5RAR0RkwqTRUzA7Hq9x4301rd4RdT1RxBOAU
nrtYar4Jfkl978H6JkG8MoCIKMrEcQHH7HEc+SCb/6lxBOAMvOH7r6yG23knNLjE1jiSREQURfW7
u0pZjbn5oRuH7w27nqjjCMAZeOCt5+9SsR+BMXuMyzUBRERRI8YAjlMD8Gts/meGIwBn4fU/PHit
EXwdNlhp/VrY5RARERrN33VrUPzqgzcO/9ew62kXHAE4Cw/duPxBq3gfjMORACKiCGDzP3ccATgH
HAkgIgqfGAdwHTb/c8QAcI5mQ4DaldbjwkAioqUkjgMY4wHyK2z+54ZTAOdoZjpARXZwsyAioqUj
jgtx3ClA2fwXgSMAi/TG7+5fFzj2L8V1r7WVctjlEBHFmkllAJE9fuD9s4ffuupHYdfTzjgCsEj3
3bRih18rvk+D4Ecmkw27HCKi2JJUGiqyw6q8j81/8RgAmuCRWzbswdTEu2DMfzHZHHgDISKi5nKy
eUDxgOPpjQ/duPzBsOuJAwaAJnnwPZumhg/+6JMaeL8hbqoqjht2SUREbU/EwMlkAWO+FMD89H03
reD2vk3CU9UWeOM9+98RBPrHImadrVbCLoeIqC0ZNwWITAXW/+0f37/qD3CH2LBrihMGgBZ57T37
16VUvgjFrbZWBZQ3EiIiOlMmkwUUz1i1H+PWvq3BKYAWeWTLih2dpcmfsVbvENetSioVdklERJEn
xoFJZ6DQv67W/FvY/FuHIwBL4A0/OvR2BP7vwTgX21qFowFERAsw6SzEmH028H9/5Mj9X/zm7bcH
YdcUZwwAS+Tav3t+2Okd+PXAq30cQEp9L+ySiIgiQYwDcV1A5C4L/dRDb1rxTNg1JQEDwBK79keH
bpHA/wIc92KtVqDKNS1ElFwmk4MY2Wdr1d+v9h78z1uvuopnR0uEASAE137v1WGTzv+yDbxPiEi3
9aoAZwWIKEGMm4YKAlj9prrB5x5602qe9S8xBoAQXfODnVc6kv4thd4sKg7vLEhEcSeOAzEO1Jit
bir17+69rv+usGtKKgaAkN32DXUOLB+9ObD2DlHdrNaC6wOIKG7EOJBUCiqyC573RyhOffnB92ya
CruuJGMAiIhr/+75Tu3svM0Y52NQXMkgQERxMNv4gV1i5Ksm5/7Zfa/t3x12XcQAEDkMAkQUB+I4
ELfe+I1j/lyyzp+z8UcLA0BEHQsC7sfU2isgIurVuIcAEUWYQFwXYlwodJdx2fijjAEg4l5717Yu
N9v9VnHwL9X3txjHLVivBg24PwYRRYMYA0mlYQM/EGOeNCb1p47KXfe8aWBP2LXRyTEAtInGYsHL
/Grtg8Z136lq14sYqF+DWu4lQERLTATipiDGgfVqR0069feA+cbUrn33PvXPLy+GXR6dHgNAG7ru
qfFeu3/63ZLL3KqVyg3iuv0AoL7HMEBErTO36fvetLjuViPmW36l8q0f37z65bDLo7PDANDOVOWN
9x5Y63n2Riedvnk2DIgcCwNcM0BEizC7Ta8xsF696QvsnXCd7x/dP/r8c7dfzA1M2hQDQFw0woDv
4wZRfaOKbhGVEXGcDFShAQMBEZ2eGAfi1Bu+BoGvNjgiqdQDsPZ++PafxifGn2PTjwcGgJja8k87
enw3fzGq/lWSSr9evdpmCxkxRrIwBggs1PqAVd6PgCiJRCBiII4DmPqd4dWqp7435qQzjwe1yiPG
ST1cq1SfePQdaw9ChGcPMcMAkAQK2fJ3O7q9ZV2bUCm+RgO5zCkUzreV8nob+ENOKpOFakocA7UK
aCMU2GNXGqgqRw+I2oQ0Gnr9vxsNXuvvVyhU4avvVwQ6IenMCxrYnWL0SbV2m2dqT+Wx9vA9bxI/
xC+BlgADQEJt/tJjqcxrNmfd0p4hzefWeaXSathgjZPrWC8i3Tbwu+B56wErqhBxUp3iOA5DAFG0
qaqqX5sUgVWFEcfdK6n0XrU2CKrlZ5xUZr8x2KHW7A680d2Tk5jmkH4yMQDQfAJs/m9fSnWkNzjB
+Rs7g9GSWFckPdBzfuBVe8TnfQuJIst1Ad/z1U4+a3zHCxwjUvbKqScOlAHgnjvexLN6IiIiIiIi
IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIi
IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIi
IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIi
IiIiIiIiIiIiIiIiIiIiIiKis/V/AXld6WgO90M7AAAAAElFTkSuQmCC
ICON_EOF
codesign --force --sign - "$APP"
tccutil reset ScreenCapture local.notchisland || true
mkdir -p ~/Applications
rm -rf ~/Applications/NotchIsland.app
cp -R "$APP" ~/Applications/
echo "완료: v13"
touch ~/Applications/NotchIsland.app   # Finder 아이콘 새로고침
open ~/Applications/NotchIsland.app
