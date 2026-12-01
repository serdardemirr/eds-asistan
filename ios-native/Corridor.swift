
// ===================== EDS Koridor Motoru (yerel) =====================
// Derleme sırasında AppDelegate.swift'in sonuna eklenir (UIKit, Capacitor, AVFoundation, CoreLocation orada import edilir).
// Uygulama kapalıyken bile çalışır: EDS çevresindeki bölgeye girilince iOS uygulamayı arka planda uyandırır.

struct EdsRoute {
    let key: String
    let name: String
    let to: CLLocation
    let distance: Double
    let minTime: Double
}

final class CorridorEngine: NSObject, CLLocationManagerDelegate, AVSpeechSynthesizerDelegate {
    static let shared = CorridorEngine()

    // index.html içindeki CONFIG ile aynı tutulmalı
    let bafra = CLLocation(latitude: 41.5460744, longitude: 35.9287965)
    let engiz = CLLocation(latitude: 41.5042759, longitude: 36.0511263)
    let triggerRadius = 80.0
    let wakeRadius = 1500.0       // iOS bu çembere girilince uygulamayı uyandırır
    let sleepDistance = 3000.0    // arka planda ve iki EDS'den de bu kadar uzaksa hassas GPS kapanır
    let speedLimit = 110.0
    let safetyMargin = 10.0
    let warnInterval = 15.0
    let warnMinElapsed = 10.0
    let maxAccuracy = 50.0

    lazy var routes: [String: EdsRoute] = [
        "gidis": EdsRoute(key: "gidis", name: "Gidiş Koridoru", to: engiz, distance: 11796, minTime: 386),
        "donus": EdsRoute(key: "donus", name: "Dönüş Koridoru", to: bafra, distance: 11616, minTime: 380)
    ]

    let lm = CLLocationManager()
    let synth = AVSpeechSynthesizer()
    var voiceOn = true
    var tracking = false

    var route: EdsRoute?
    var startTime = Date()
    var traveled = 0.0
    var minEnd = Double.infinity
    var lastPos: CLLocation?
    var prevBafra: Double?
    var prevEngiz: Double?
    var armed = true
    var lastWarn = Date.distantPast
    var curSpeed: Double?
    var accuracy: Double?
    var summary: [String: Any]?

    func boot() {
        lm.delegate = self
        synth.delegate = self
        lm.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        lm.activityType = .automotiveNavigation
        lm.pausesLocationUpdatesAutomatically = false
        lm.allowsBackgroundLocationUpdates = true   // Info.plist'te UIBackgroundModes: location gerekir
        lm.showsBackgroundLocationIndicator = true
        lm.requestAlwaysAuthorization()
        for (id, c) in [("bafra", bafra), ("engiz", engiz)] {
            let r = CLCircularRegion(center: c.coordinate, radius: wakeRadius, identifier: "eds-" + id)
            r.notifyOnEntry = true
            r.notifyOnExit = false
            lm.startMonitoring(for: r)
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.startTracking()
        }
        startTracking()  // uzaktaysa ve arka plandaysa ilk konumda kendini kapatır
    }

    func startTracking() {
        guard !tracking else { return }
        tracking = true
        lm.startUpdatingLocation()
    }

    func stopTracking() {
        tracking = false
        lm.stopUpdatingLocation()
    }

    // MARK: konum
    func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
        startTracking()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if tracking { manager.startUpdatingLocation() }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        for loc in locations { handle(loc) }
    }

    func handle(_ loc: CLLocation) {
        accuracy = loc.horizontalAccuracy
        guard loc.horizontalAccuracy >= 0, loc.horizontalAccuracy <= maxAccuracy else { return }
        curSpeed = loc.speed >= 0 ? loc.speed * 3.6 : nil
        let dB = loc.distance(from: bafra)
        let dE = loc.distance(from: engiz)
        let pB = prevBafra
        let pE = prevEngiz
        prevBafra = dB
        prevEngiz = dE

        if let r = route {
            if let last = lastPos { traveled += loc.distance(from: last) }
            lastPos = loc
            // kamera hizasında bitir: yarıçapta en yakın noktayı izle, uzaklaşmaya başlayınca bitir
            let dEnd = loc.distance(from: r.to)
            if dEnd <= triggerRadius {
                minEnd = min(minEnd, dEnd)
                if dEnd <= 20 || dEnd > minEnd + 15 { finish(); return }
            } else if traveled > r.distance * 1.1 {
                finish(); return   // bitiş noktası GPS'te kaçırıldıysa yedek
            }
            checkWarning()
            return
        }

        if dB > triggerRadius && dE > triggerRadius {
            armed = true
        } else if armed, let pB = pB, let pE = pE {
            // yalnızca diğer EDS'ye doğru ilerlerken başlat
            if dB <= triggerRadius && dE < pE { start("gidis") }
            else if dE <= triggerRadius && dB < pB { start("donus") }
        }
        lastPos = loc
        if route == nil && min(dB, dE) > sleepDistance && UIApplication.shared.applicationState != .active {
            stopTracking()  // pil: bölge takibi uygulamayı yine uyandırır
        }
    }

    // MARK: koridor
    func start(_ key: String) {
        guard let r = routes[key] else { return }
        route = r
        startTime = Date()
        traveled = 0
        minEnd = .infinity
        lastWarn = .distantPast
        lastPos = nil
        armed = false
        summary = nil
        startTracking()
        let t = Int(r.minTime)
        say("EDS koridoruna girildi. Hedef süre \(t / 60) dakika \(t % 60) saniye.")
    }

    func finish() {
        guard let r = route else { return }
        let elapsed = Date().timeIntervalSince(startTime)
        let avg = elapsed > 0 ? traveled / elapsed * 3.6 : 0
        summary = ["name": r.name, "elapsed": elapsed, "minTime": r.minTime, "avg": avg]
        route = nil
        say("Koridor tamamlandı, ortalama hızınız \(Int(avg.rounded())) kilometre.")
    }

    func reset() {
        route = nil
        summary = nil
        armed = true
        synth.stopSpeaking(at: .immediate)
    }

    func checkWarning() {
        let elapsed = Date().timeIntervalSince(startTime)
        let avg = elapsed > 1 ? traveled / elapsed * 3.6 : 0
        if avg > speedLimit && elapsed >= warnMinElapsed && Date().timeIntervalSince(lastWarn) >= warnInterval {
            lastWarn = Date()
            say("Dikkat, ortalama hızınız \(Int(avg.rounded())) kilometre, yavaşlayın.")
        }
    }

    func snapshot() -> [String: Any] {
        var d: [String: Any] = ["voiceOn": voiceOn]
        if let v = curSpeed { d["speed"] = v }
        if let a = accuracy { d["accuracy"] = a }
        switch lm.authorizationStatus {
        case .authorizedAlways: d["auth"] = "always"
        case .authorizedWhenInUse: d["auth"] = "whenInUse"
        default: d["auth"] = "none"
        }
        if let r = route {
            d["active"] = ["key": r.key, "name": r.name, "elapsed": Date().timeIntervalSince(startTime),
                           "traveled": traveled, "distance": r.distance, "minTime": r.minTime,
                           "target": r.minTime + safetyMargin] as [String: Any]
        }
        if let s = summary { d["summary"] = s }
        return d
    }

    // MARK: ses — konuşurken müziği kıs, bitince geri aç
    func say(_ text: String) {
        guard voiceOn else { return }
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, options: [.duckOthers])
        try? s.setActive(true)
        let u = AVSpeechUtterance(string: text)
        u.voice = bestVoice()
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 0.95
        u.pitchMultiplier = 1.0
        synth.stopSpeaking(at: .immediate)
        synth.speak(u)
    }

    func bestVoice() -> AVSpeechSynthesisVoice? {
        // en yüksek kaliteli Türkçe ses (Enhanced/Premium Yelda vb.)
        let tr = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("tr") }
        return tr.max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: "tr-TR")
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { unduckSoon() }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { unduckSoon() }

    func unduckSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self = self, !self.synth.isSpeaking else { return }  // yeni konuşma başladıysa müziği açma
            let s = AVAudioSession.sharedInstance()
            try? s.setActive(false, options: .notifyOthersOnDeactivation)
            try? s.setCategory(.playback, options: [.mixWithOthers])
        }
    }
}

@objc(EdsCorridorPlugin)
public class EdsCorridorPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "EdsCorridorPlugin"
    public let jsName = "EdsCorridor"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "getState", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "start", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "reset", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setVoice", returnType: CAPPluginReturnPromise)
    ]

    @objc func getState(_ call: CAPPluginCall) {
        DispatchQueue.main.async { call.resolve(CorridorEngine.shared.snapshot()) }
    }
    @objc func start(_ call: CAPPluginCall) {
        let key = call.getString("key") ?? ""
        DispatchQueue.main.async { CorridorEngine.shared.start(key); call.resolve() }
    }
    @objc func reset(_ call: CAPPluginCall) {
        DispatchQueue.main.async { CorridorEngine.shared.reset(); call.resolve() }
    }
    @objc func setVoice(_ call: CAPPluginCall) {
        let on = call.getBool("on") ?? true
        DispatchQueue.main.async {
            CorridorEngine.shared.voiceOn = on
            if !on { CorridorEngine.shared.synth.stopSpeaking(at: .immediate) }
            call.resolve()
        }
    }
}

class EDSViewController: CAPBridgeViewController {
    override func capacitorDidLoad() {
        bridge?.registerPluginInstance(EdsCorridorPlugin())
    }
}
