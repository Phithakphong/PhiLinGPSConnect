import SwiftUI
import CoreLocation
import Foundation

final class GPSLink: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var task: URLSessionDataTask?
    private var generation = UUID()
    private var lastSent = Date.distantPast
    @Published var running = false
    @Published var status = "ready"
    @Published var location: CLLocation?
    @Published var count = 0
    @Published var detail = ""
    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.activityType = .automotiveNavigation
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
    }
    func start() {
        guard !running else { return }
        running = true; status = "waiting"; count = 0; detail = ""; lastSent = .distantPast
        authorize()
    }
    private func authorize() {
        guard running else { return }
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            manager.allowsBackgroundLocationUpdates = true
            manager.showsBackgroundLocationIndicator = true
            manager.startUpdatingLocation()
        default: stop(); status = "denied"
        }
    }
    func stop() {
        running = false; generation = UUID(); task?.cancel(); task = nil
        manager.stopUpdatingLocation(); manager.allowsBackgroundLocationUpdates = false
        status = "stopped"; location = nil; detail = ""
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { authorize() }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if running { status = "error"; detail = error.localizedDescription }
    }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard running, let l = locations.last, abs(l.timestamp.timeIntervalSinceNow) < 3,
              l.horizontalAccuracy >= 0, l.horizontalAccuracy <= 1000,
              CLLocationCoordinate2DIsValid(l.coordinate) else { return }
        location = l
        guard task == nil, Date().timeIntervalSince(lastSent) >= 0.8 else { return }
        var fields = ["lat=\(l.coordinate.latitude)", "lon=\(l.coordinate.longitude)", "acc=\(l.horizontalAccuracy)"]
        if l.speed >= 0 && l.speed <= 120 && l.speedAccuracy >= 0 && l.horizontalAccuracy <= 50 { fields.append("speed=\(l.speed)") }
        if l.verticalAccuracy >= 0 { fields.append("alt=\(l.altitude)") }
        if l.course >= 0 && l.course <= 360 { fields.append("heading=\(l.course)") }
        var request = URLRequest(url: URL(string: "http://192.168.4.1/api/gps")!)
        request.httpMethod = "POST"; request.timeoutInterval = 3
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(fields.joined(separator: "&").utf8)
        let token = generation
        lastSent = Date()
        task = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self = self, self.running, self.generation == token else { return }
                self.task = nil
                if let error = error { self.status = "error"; self.detail = error.localizedDescription }
                else if (response as? HTTPURLResponse)?.statusCode == 200 && data.flatMap({ String(data: $0, encoding: .utf8) })?.trimmingCharacters(in: .whitespacesAndNewlines) == "OK" {
                    self.status = "connected"; self.count += 1; self.detail = ""
                } else { self.status = "error"; self.detail = "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)" }
            }
        }
        task?.resume()
    }
}

@main struct PhiLinGPSConnectApp: App {
    @StateObject private var gps = GPSLink()
    @AppStorage("thai") private var thai = true
    func tr(_ th: String, _ en: String) -> String { thai ? th : en }
    func value(_ v: Double?, _ unit: String, _ digits: Int = 1) -> String {
        guard let v = v, v.isFinite else { return "--" }
        return String(format: "%.*f", digits, v) + unit
    }
    func tile(_ name: String, _ val: String) -> some View {
        VStack(spacing: 8) { Text(name).font(.caption).foregroundColor(.cyan); Text(val).font(.headline).monospacedDigit() }
            .frame(maxWidth: .infinity, minHeight: 76).background(Color.white.opacity(0.07)).cornerRadius(12)
    }
    var body: some Scene {
        WindowGroup {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let l = gps.location.flatMap { abs($0.timestamp.timeIntervalSince(context.date)) < 5 ? $0 : nil }
                let speed = l.flatMap { $0.speed >= 0 && $0.speedAccuracy >= 0 && $0.horizontalAccuracy <= 50 && $0.speed <= 120 ? $0.speed * 3.6 : nil }
                let status = gps.status == "connected" && l == nil ? "waiting" : gps.status
                let labels = ["ready":tr("พร้อม","Ready"), "waiting":tr("รอจีพีเอส","Waiting for GPS"), "connected":tr("ส่งข้อมูลสำเร็จ","PhiLin connected"), "stopped":tr("หยุดแล้ว","Stopped"), "denied":tr("เปิดสิทธิ์ตำแหน่งในการตั้งค่า","Enable location in Settings"), "error":tr("ส่งข้อมูลไม่ได้ / GPS ผิดพลาด","Network / GPS error")]
                ScrollView {
                    VStack(spacing: 16) {
                        HStack { Text("PhiLin GPS Connect").font(.title2.bold()).foregroundColor(.cyan); Spacer(); Button("TH/EN") { thai.toggle() } }
                        Text("Wi-Fi: PhiLin • 192.168.4.1").font(.caption)
                        Text(labels[status] ?? status).foregroundColor(status == "connected" ? .green : .orange)
                        Text(tr("ความเร็วจีพีเอส", "GPS SPEED")).foregroundColor(.cyan)
                        Text(value(speed, "")).font(.system(size: 72, weight: .bold, design: .rounded)).foregroundColor(.green).monospacedDigit()
                        Text("KM/H")
                        HStack { tile(tr("ความแม่นยำ","Accuracy"), value(l?.horizontalAccuracy," m")); tile(tr("ความสูง","Altitude"), value(l.flatMap { $0.verticalAccuracy >= 0 ? $0.altitude : nil }," m")) }
                        HStack { tile(tr("ทิศทาง","Course"), value(l.flatMap { $0.course >= 0 ? $0.course : nil },"°")); tile(tr("ส่งสำเร็จ","Packets sent"), String(gps.count)) }
                        HStack { tile(tr("ละติจูด","Latitude"), value(l?.coordinate.latitude,"",5)); tile(tr("ลองจิจูด","Longitude"), value(l?.coordinate.longitude,"",5)) }
                        Button { gps.running ? gps.stop() : gps.start() } label: { Text(gps.running ? tr("หยุดส่ง GPS","STOP GPS") : tr("เริ่มส่ง GPS","START GPS")).bold().frame(maxWidth: .infinity).padding(10) }.buttonStyle(.borderedProminent).tint(gps.running ? .red : .green)
                        if !gps.detail.isEmpty { Text(gps.detail).font(.caption).foregroundColor(.orange) }
                        Text(tr("ส่งเฉพาะผ่าน Wi-Fi ไปยัง PhiLin • ไม่ส่งขึ้นคลาวด์", "Local Wi-Fi only • No cloud upload")).font(.caption).foregroundColor(.secondary)
                    }.padding()
                }.background(Color(red: 0.03, green: 0.07, blue: 0.12)).preferredColorScheme(.dark)
            }
        }
    }
}
