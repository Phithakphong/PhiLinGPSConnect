import SwiftUI
import CoreLocation
import Foundation
import UIKit
import AVFoundation
import MapKit
import Network
import Darwin
import WebKit
import CryptoKit

final class GPSLink: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let wifiMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var monitoring = false
    private func gaugeSubnet() -> Bool {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return false }
        defer { freeifaddrs(head) }
        var cursor = head
        while let item = cursor {
            let a = item.pointee
            if String(cString:a.ifa_name) == "en0", let addr = a.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating:0,count:Int(NI_MAXHOST))
                if getnameinfo(addr,socklen_t(addr.pointee.sa_len),&host,socklen_t(host.count),nil,0,NI_NUMERICHOST) == 0, String(cString:host).hasPrefix("192.168.4.") { return true }
            }
            cursor = a.ifa_next
        }
        return false
    }
    func autoGPS() {
        guard !monitoring else { return }; monitoring = true
        wifiMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async { guard let self = self else { return }; if path.status == .satisfied && self.gaugeSubnet() { self.start() } else if self.running { self.stop() } }
        }
        wifiMonitor.start(queue:DispatchQueue(label:"philin.wifi"))
    }
    private var task: URLSessionDataTask?
    private var generation = UUID()
    private var lastSent = Date.distantPast
    private var lastFix = Date.distantPast
    private var failures = 0
    private var stoppedSamples = 0
    private var filtered: Double?
    @Published var speedKmh: Double?
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 3
        c.timeoutIntervalForResource = 5
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()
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
    @Published var searchLocation: CLLocation?
    @Published var locationState = "waiting"
    func prepareLocation() { authorize() }
    var freshSearchLocation: CLLocation? {
        searchLocation.flatMap { abs($0.timestamp.timeIntervalSinceNow) < 30 ? $0 : nil }
    }
    func start() {
        guard !running, gaugeSubnet() else { return }
        running = true; status = "waiting"; count = 0; detail = ""; lastSent = .distantPast
        failures = 0; stoppedSamples = 0; filtered = nil; speedKmh = nil; lastFix = .distantPast
        authorize()
    }
    private func authorize() {
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            manager.allowsBackgroundLocationUpdates = running
            manager.showsBackgroundLocationIndicator = running
            manager.startUpdatingLocation()
        default:
            stop(); manager.stopUpdatingLocation(); searchLocation = nil; locationState = "denied"; status = "denied"
        }
    }
    func stop() {
        running = false; generation = UUID(); task?.cancel(); task = nil
        manager.allowsBackgroundLocationUpdates = false; manager.showsBackgroundLocationIndicator = false
        status = "stopped"; detail = ""; speedKmh = nil; filtered = nil
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { authorize() }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        locationState = "error"
        if running { status = "error"; detail = error.localizedDescription }
    }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        if let fix = locations.last, abs(fix.timestamp.timeIntervalSinceNow) < 30, fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= 200, CLLocationCoordinate2DIsValid(fix.coordinate) {
            searchLocation = fix; locationState = "ready"
        }
        guard let l = locations.last, abs(l.timestamp.timeIntervalSinceNow) < 3,
              l.horizontalAccuracy >= 0, l.horizontalAccuracy <= 50,
              CLLocationCoordinate2DIsValid(l.coordinate) else { return }
        guard l.timestamp > lastFix else { return }
        if l.timestamp.timeIntervalSince(lastFix) > 5 { filtered = nil; stoppedSamples = 0 }
        lastFix = l.timestamp
        location = l
        if l.speed >= 0 && l.speed <= 120 && l.speedAccuracy >= 0 && l.speedAccuracy <= 3 && l.horizontalAccuracy <= 25 {
            let raw = l.speed
            if raw <= 0.7 { stoppedSamples += 1 } else { stoppedSamples = 0 }
            if stoppedSamples >= 2 { filtered = 0 }
            else if let old = filtered { filtered = old + 0.65 * (raw - old) }
            else { filtered = raw }
            speedKmh = filtered.map { $0 * 3.6 }
        } else { filtered = nil; speedKmh = nil; stoppedSamples = 0 }
        guard gaugeSubnet() else { if running { stop() }; return }
        if !running { start() }
        guard running else { return }
        let interval = failures == 0 ? 0.8 : min(5.0, Double(failures))
        guard task == nil, Date().timeIntervalSince(lastSent) >= interval else { return }
        var fields = ["appver=1.8.3", "lat=\(l.coordinate.latitude)", "lon=\(l.coordinate.longitude)", "acc=\(l.horizontalAccuracy)"]
        if let speed = filtered { fields.append("speed=\(speed)") }
        if l.verticalAccuracy >= 0 { fields.append("alt=\(l.altitude)") }
        if l.course >= 0 && l.course < 360 && (filtered ?? 0) > 0.7 { fields.append("heading=\(l.course)") }
        var request = URLRequest(url: URL(string: "http://192.168.4.1/api/gps")!)
        request.httpMethod = "POST"; request.timeoutInterval = 3
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(fields.joined(separator: "&").utf8)
        let token = generation
        lastSent = Date()
        task = session.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self = self, self.running, self.generation == token else { return }
                self.task = nil
                if let error = error { self.failures = min(5, self.failures + 1); self.status = "retry"; self.detail = error.localizedDescription }
                else if (response as? HTTPURLResponse)?.statusCode == 200 && data.flatMap({ String(data: $0, encoding: .utf8) })?.trimmingCharacters(in: .whitespacesAndNewlines) == "OK" {
                    self.failures = 0; self.status = "connected"; self.count += 1; self.detail = ""
                } else { self.failures = min(5, self.failures + 1); self.status = "retry"; self.detail = "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)" }
            }
        }
        task?.resume()
    }
}

class OrientationDelegate: NSObject, UIApplicationDelegate {
    static var mask: UIInterfaceOrientationMask = .landscape
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask { Self.mask }
    static func rotate(_ portrait: Bool) {
        mask = portrait ? .portrait : .landscape
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes where scene.activationState == .foregroundActive {
            scene.windows.first(where: { $0.isKeyWindow })?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
        }
    }
}
@main struct PhiLinGPSConnectApp: App {
    @UIApplicationDelegateAdaptor(OrientationDelegate.self) var orientationDelegate
    @State private var dash = 0
    @State private var live: [String: Double] = [:]
    @StateObject private var gps = GPSLink()
    @StateObject private var nav = NavLink()
    @AppStorage("thai") private var thai = true
    @State private var page = 0
    func tr(_ th: String, _ en: String) -> String { thai ? th : en }
    func value(_ v: Double?, _ unit: String, _ digits: Int = 1) -> String {
        guard let v = v, v.isFinite else { return "--" }
        return String(format: "%.*f", digits, v) + unit
    }
    func tile(_ name: String, _ val: String) -> some View {
        VStack(spacing: 8) { Text(name).font(.caption).foregroundColor(.cyan); Text(val).font(.headline).monospacedDigit() }
            .frame(maxWidth: .infinity, minHeight: 76).background(Color.white.opacity(0.07)).cornerRadius(12)
    }
    func menuCard(_ target: Int, _ name: String, _ detail: String, _ symbol: String, _ color: Color) -> some View {
        Button { page = target } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.title2).foregroundColor(color).frame(width:32,height:38).background(color.opacity(0.16)).cornerRadius(12)
                VStack(alignment:.leading,spacing:5) { Text(name).font(.subheadline).foregroundColor(.white); Text(detail).font(.caption).foregroundColor(.secondary) }
                Spacer(); Image(systemName:"chevron.right").foregroundColor(.secondary)
            }.padding(8).frame(minHeight:64).background(Color.white.opacity(0.07)).cornerRadius(16)
        }.buttonStyle(.plain)
    }
    var body: some Scene {
        WindowGroup {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let l = gps.location.flatMap { abs($0.timestamp.timeIntervalSince(context.date)) < 5 ? $0 : nil }
                let speed = l == nil ? nil : gps.speedKmh
                let status = gps.status == "connected" && l == nil ? "waiting" : gps.status
                let labels = ["ready":tr("พร้อม","Ready"), "waiting":tr("รอจีพีเอส","Waiting for GPS"), "connected":tr("ส่งข้อมูลสำเร็จ","PhiLin connected"), "stopped":tr("หยุดแล้ว","Stopped"), "denied":tr("เปิดสิทธิ์ตำแหน่งในการตั้งค่า","Enable location in Settings"), "retry":tr("กำลังเชื่อมต่อใหม่","Reconnecting"), "error":tr("ส่งข้อมูลไม่ได้ / GPS ผิดพลาด","Network / GPS error")]
                Group { if page == 12 {
                    NativeDash(index: dash, data: live, thai: thai).overlay(alignment: .topLeading) { Button { page = 4 } label: { Image(systemName: "chevron.left").padding(12) } }.onLongPressGesture { page = 4 }
                } else { ScrollView {
                    VStack(spacing: 16) {
                        HStack { Text("PhiLinapp 1.8.3").font(.title2.bold()).foregroundColor(.cyan); Spacer(); Button("TH/EN") { thai.toggle() } }
                        if page == 0 {
                            Text(tr("เมนูหลัก","Main menu")).font(.headline).foregroundColor(.cyan).frame(maxWidth:.infinity,alignment:.leading)
                            LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())], spacing:10) { menuCard(1, tr("นำทาง","Navigation"), "", "location.fill", .cyan); menuCard(4, tr("หน้าปัด","Dashboard"), "", "speedometer", .cyan); menuCard(5, tr("ค่ารถทั้งหมด","Live ECU data"), "", "waveform.path", .green); menuCard(6, tr("กราฟเรียลไทม์","Live graph"), "", "chart.xyaxis.line", .blue); menuCard(7, tr("วัดประสิทธิภาพ","Run history"), "", "timer", .yellow) }
                            Text(tr("จูนและไฟล์","Tuning and files")).foregroundColor(.cyan).frame(maxWidth:.infinity,alignment:.leading)
                            LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())], spacing:10) { menuCard(8, tr("จูนตาราง","Tune tables"), "", "slider.horizontal.3", .cyan); menuCard(9, tr("คลังรถและไฟล์จูน","ECU Library"), "", "bicycle", .purple); menuCard(10, tr("คลัง BIN / XDF","BIN / XDF library"), "", "folder", .yellow); menuCard(11, tr("ตาราง AFR","AFR table"), "", "tablecells", .green) }
                            LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())], spacing:10) { menuCard(2, tr("Smart Gauge","Smart Gauge"), "", "wifi", .green); menuCard(3, tr("ข้อมูล GPS","GPS information"), "", "location.circle", .purple) }
                        } else {
                            Button { page = page == 12 ? 4 : 0 } label: { Label(tr("หน้าหลัก","Home"),systemImage:"chevron.left") }.frame(maxWidth:.infinity,alignment:.leading)
                        }
                        if page == 2 {
                        Text("Wi-Fi: PhiLin • 192.168.4.1").font(.caption)
                        Text("Wi-Fi password: Luxury610 • App V1.8.3").font(.caption)
                        Text(labels[status] ?? status).foregroundColor(status == "connected" ? .green : .orange)
                        }
                        if page == 3 {
                        Text(tr("ความเร็วจีพีเอส", "GPS SPEED")).foregroundColor(.cyan)
                        Text(value(speed, "")).font(.system(size: 72, weight: .bold, design: .rounded)).foregroundColor(.green).monospacedDigit()
                        Text("KM/H")
                        HStack { tile(tr("ความแม่นยำ","Accuracy"), value(l?.horizontalAccuracy," m")); tile(tr("ความสูง","Altitude"), value(l.flatMap { $0.verticalAccuracy >= 0 ? $0.altitude : nil }," m")) }
                        HStack { tile(tr("ทิศทาง","Course"), value(l.flatMap { $0.course >= 0 ? $0.course : nil },"°")); tile(tr("ส่งสำเร็จ","Packets sent"), String(gps.count)) }
                        HStack { tile(tr("ละติจูด","Latitude"), value(l?.coordinate.latitude,"",5)); tile(tr("ลองจิจูด","Longitude"), value(l?.coordinate.longitude,"",5)) }
                        Text(gps.running ? tr("GPS อัตโนมัติ • เปิด","Auto GPS • ON") : tr("GPS อัตโนมัติ • รอ Wi-Fi","Auto GPS • Waiting Wi-Fi")).font(.caption).foregroundColor(.cyan)
                        }
                        if page == 4 {
                            Text(tr("เลือกรูปแบบหน้าปัด","Select dashboard")).font(.headline)
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3)) {
                                ForEach(0..<5) { i in
                                    Button { dash = i; page = 12 } label: { VStack { NativeDash(index:i, data:live, thai:thai).aspectRatio(1.8, contentMode:.fit); Text(thai ? ["สปอร์ตคลาสสิก","สปอร์ตดิจิทัล","สมรรถนะสนาม","ข้อมูลเครื่องยนต์","โหมดสนาม"][i] : ["Classic Sport","Sport Digital","Track Performance","Engine Monitor","Track Day"][i]).font(.caption) }.padding(6).background(Color.white.opacity(0.08)).cornerRadius(10) }.buttonStyle(.plain)
                                }
                            }
                        }
                        if [5,7].contains(page) {
                            GaugeWeb(tab: page == 12 ? "dashHome" : page == 5 ? "live" : "history", thai: thai, dash: dash).id("\(page)-\(thai)").frame(height: 720)
                        }
                        if page == 9 || page == 10 { ECULibraryView(thai: thai) }
                        if [6,8,11].contains(page) { Text(tr("เตรียมเมนูไว้ • ยังไม่เปิดใช้งาน","Coming soon • Not enabled")).foregroundColor(.secondary) }
                        NavPanel(nav: nav, gps: gps, thai: thai).frame(height: page == 1 ? nil : 0).clipped().opacity(page == 1 ? 1 : 0).allowsHitTesting(page == 1).accessibilityHidden(page != 1)
                        if page == 2 && !gps.detail.isEmpty { Text(thai && gps.status == "retry" ? "ส่งข้อมูลไม่สำเร็จ กำลังลองใหม่" : gps.detail).font(.caption).foregroundColor(.orange) }
                        Text(tr("GPS ส่งไป PhiLin • ระบบแผนที่ใช้บริการออนไลน์", "GPS to PhiLin • Navigation uses online services")).font(.caption).foregroundColor(.secondary)
                    }.padding()
                } } }.task(id: page) {
                    guard page == 4 || page == 12 else { return }
                    while !Task.isCancelled {
                        do { var req = URLRequest(url: URL(string:"http://192.168.4.1/api/live")!); req.timeoutInterval = 2; req.cachePolicy = .reloadIgnoringLocalCacheData
                            let (bytes, response) = try await URLSession.shared.data(for:req)
                            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                            let obj = try JSONSerialization.jsonObject(with:bytes) as? [String:Any] ?? [:]
                            var values = obj.compactMapValues { ($0 as? NSNumber)?.doubleValue }
                            if values["valid"] != 1 { values = [:] } else if values["raw_calibration"] == 1 { values["afr"] = values["afr_estimate"]; values["isc"] = values["isc_raw21"]; values["ign"] = nil; if values["trim_available"] != 1 { values["trim"] = nil } }
                            if !Task.isCancelled { live = values }
                        } catch { if !Task.isCancelled { live = [:] } }
                        try? await Task.sleep(nanoseconds: 400_000_000)
                    }
                }.background(Color(red: 0.03, green: 0.07, blue: 0.12)).preferredColorScheme(.dark).onAppear { gps.prepareLocation(); gps.autoGPS(); OrientationDelegate.rotate(page == 1) }.onChange(of: page) { p in OrientationDelegate.rotate(p == 1) }
            }
        }
    }
}

// Navigation is rendered on iPhone. Public endpoints are for low-volume testing.
struct OSMPlace: Decodable, Identifiable {
    let place_id: Int; let display_name: String; let lat: String; let lon: String
    var id: Int { place_id }
    var coordinate: CLLocationCoordinate2D { .init(latitude: Double(lat) ?? 0, longitude: Double(lon) ?? 0) }
}
struct RoadResponse: Decodable {
    struct Road: Decodable {
        struct Geometry: Decodable { let coordinates: [[Double]] }
        struct Leg: Decodable {
            struct Step: Decodable {
                struct Maneuver: Decodable { let location: [Double]; let type: String; let modifier: String? }
                let name: String; let distance: Double; let maneuver: Maneuver
            }
            let steps: [Step]
        }
        let geometry: Geometry; let distance: Double; let duration: Double; let legs: [Leg]
    }
    let routes: [Road]
}
@MainActor final class NavLink: ObservableObject {
    @Published var active = false
    @Published var candidates: [RoadResponse.Road] = []
    @Published var profiles: [Int] = []
    @Published var chosen = -1
    @Published var night = true
    @Published var portrait = false
    private var bearing: Double = 0
    private var hasBearing = false
    private var darkTiles: [String:UIImage] = [:]
    @Published var busy = false
    @Published var status = ""
    @Published var preview: UIImage?
    @Published var places: [OSMPlace] = []
    @Published var searchReference: CLLocation?
    func refreshSearchReference(_ fix: CLLocation?) {
        guard !busy, let fix = fix else { return }
        searchReference = fix
        places.sort { (distanceTo($0) ?? .infinity) < (distanceTo($1) ?? .infinity) }
    }
    func distanceTo(_ p: OSMPlace) -> Double? {
        searchReference?.distance(from: CLLocation(latitude:p.coordinate.latitude, longitude:p.coordinate.longitude))
    }
    @Published var origin: OSMPlace?
    @Published var destination: OSMPlace?
    @Published var selectingOrigin = false
    @Published private(set) var route: RoadResponse.Road?
    @Published private(set) var routeOrigin: CLLocationCoordinate2D?
    @Published private(set) var routeWarning = ""
    private var tiles: [String:UIImage] = [:]
    private var lastSearch = Date.distantPast
    private var lastFrame = Date.distantPast
    private var lastReroute = Date.distantPast
    private var token = UUID()
    private var openedSession: UUID?
    private let voice = AVSpeechSynthesizer()
    private var spoken = ""
    private let session: URLSession = {
        let c = URLSessionConfiguration.default; c.timeoutIntervalForRequest = 5
        c.httpAdditionalHeaders = ["User-Agent":"PhiLinGPSConnect/1.8.3 (https://github.com/Phithakphong/PhiLinGPSConnect)"]
        return URLSession(configuration:c)
    }()
    func search(_ q: String, origin: Bool, fix: CLLocation?, thai: Bool) async {
        let query = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !active, !query.isEmpty else { return }
        guard Date().timeIntervalSince(lastSearch) >= 1 else { return }
        busy = true; defer { busy = false }; lastSearch = Date()
        selectingOrigin = origin; places = []
        searchReference = fix.flatMap { $0.horizontalAccuracy >= 0 && abs($0.timestamp.timeIntervalSinceNow) < 30 ? $0 : nil }
        status = thai ? "กำลังค้นหา..." : "Searching..."
        let parts = query.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count == 2, let lat = Double(parts[0]), let lon = Double(parts[1]), CLLocationCoordinate2DIsValid(.init(latitude:lat,longitude:lon)) {
            places = [OSMPlace(place_id:-1,display_name:query,lat:String(lat),lon:String(lon))]
            status = ""; return
        }
        var candidates: [OSMPlace] = []
        var succeeded = false
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = [.address, .pointOfInterest]
        if let ref = searchReference {
            request.region = MKCoordinateRegion(center:ref.coordinate, latitudinalMeters:20000, longitudinalMeters:20000)
        }
        do {
            let result = try await MKLocalSearch(request:request).start()
            succeeded = true
            for (i,item) in result.mapItems.enumerated() {
                let c = item.placemark.coordinate
                guard CLLocationCoordinate2DIsValid(c) else { continue }
                let name = item.name ?? query
                let address = item.placemark.title ?? ""
                let label = address.isEmpty || address == name ? name : name + " • " + address
                candidates.append(OSMPlace(place_id: -1000-i, display_name:label,lat:String(c.latitude),lon:String(c.longitude)))
            }
        } catch { }
        do {
            var u = URLComponents(string:"https://nominatim.openstreetmap.org/search")!
            u.queryItems = [.init(name:"q",value:query),.init(name:"format",value:"jsonv2"),.init(name:"limit",value:"30"),.init(name:"accept-language",value:thai ? "th,en" : "en,th")]
            if let ref = searchReference {
                let c = ref.coordinate
                let dx = 0.09 / max(0.2,cos(c.latitude * .pi / 180))
                u.queryItems?.append(.init(name:"viewbox",value:"\(max(-180,c.longitude-dx)),\(min(90,c.latitude+0.09)),\(min(180,c.longitude+dx)),\(max(-90,c.latitude-0.09))"))
            }
            let (d,r) = try await session.data(from:u.url!)
            guard (r as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            candidates += try JSONDecoder().decode([OSMPlace].self,from:d)
            succeeded = true
        } catch { }
        var unique: [OSMPlace] = []
        for p in candidates {
            guard let lat = Double(p.lat), let lon = Double(p.lon), CLLocationCoordinate2DIsValid(.init(latitude:lat,longitude:lon)) else { continue }
            let loc = CLLocation(latitude:lat,longitude:lon)
            if !unique.contains(where: { $0.id == p.id || loc.distance(from:CLLocation(latitude:$0.coordinate.latitude,longitude:$0.coordinate.longitude)) < 35 }) { unique.append(p) }
        }
        if searchReference != nil { unique.sort { (distanceTo($0) ?? .infinity) < (distanceTo($1) ?? .infinity) } }
        places = Array(unique.prefix(30))
        status = places.isEmpty ? (succeeded ? (thai ? "ไม่พบสถานที่" : "No results") : (thai ? "ค้นหาไม่ได้ ตรวจสอบอินเทอร์เน็ต" : "Search failed — check internet")) : ""
    }
    func choose(_ p: OSMPlace) { if selectingOrigin { origin=p } else { destination=p }; places=[] }
    private struct RouteFailure: LocalizedError {
        let code: Int
        let message: String
        var errorDescription: String? { message }
    }
    private func getRoute(_ a: CLLocationCoordinate2D,_ b: CLLocationCoordinate2D, profile: Int = 0) async throws -> RoadResponse.Road {
        try Task.checkCancellation()
        do { return try await requestRoute(a,b,profile:profile) }
        catch let error as RouteFailure where error.code == 154 {
            let span = CLLocation(latitude:a.latitude,longitude:a.longitude).distance(from:CLLocation(latitude:b.latitude,longitude:b.longitude))
            guard span > 1000 else { throw error }
            status = "แบ่งคำนวณเส้นทางระยะไกล / Routing in sections"
            let delta = (b.longitude-a.longitude+540).truncatingRemainder(dividingBy:360)-180
            let mid = CLLocationCoordinate2D(latitude:(a.latitude+b.latitude)/2,longitude:(a.longitude+delta/2+540).truncatingRemainder(dividingBy:360)-180)
            let first = try await getRoute(a,mid,profile:profile)
            guard let end = first.geometry.coordinates.last, end.count >= 2 else { throw URLError(.cannotParseResponse) }
            let join = CLLocationCoordinate2D(latitude:end[1],longitude:end[0])
            let second = try await getRoute(join,b,profile:profile)
            guard let begin = second.geometry.coordinates.first, begin.count >= 2, meters(join,begin) <= 2 else {
                throw RouteFailure(code:0,message:"จุดเชื่อมเส้นทางไม่ต่อเนื่อง / Route sections do not connect")
            }
            let legs = first.legs.map { leg in
                RoadResponse.Road.Leg(steps:leg.steps.filter { $0.maneuver.type != "arrive" })
            } + second.legs.map { leg in
                RoadResponse.Road.Leg(steps:leg.steps.filter { $0.maneuver.type != "depart" })
            }
            return RoadResponse.Road(geometry:.init(coordinates:first.geometry.coordinates + second.geometry.coordinates),distance:first.distance+second.distance,duration:first.duration+second.duration,legs:legs)
        }
    }
    private func requestRoute(_ a: CLLocationCoordinate2D,_ b: CLLocationCoordinate2D, profile: Int = 0) async throws -> RoadResponse.Road {
        let filter: [String: Any] = ["max_road_class":"trunk", "exclude_toll":true, "exclude_ramp":true, "exclude_restricted":true]
        let options: [String: Any] = ["use_highways":profile == 0 ? 0.7 : profile == 1 ? 0.05 : 0.3, "shortest":profile == 3, "use_tolls":0, "use_trails":0, "exclude_highways":true, "exclude_tolls":true]
        let payload: [String: Any] = ["locations":[["lat":a.latitude,"lon":a.longitude,"search_filter":filter],["lat":b.latitude,"lon":b.longitude,"search_filter":filter]], "costing":"motorcycle", "costing_options":["motorcycle":options], "format":"osrm", "shape_format":"geojson", "units":"kilometers"]
        var request = URLRequest(url:URL(string:"https://valhalla1.openstreetmap.de/route")!)
        request.httpMethod = "POST"; request.timeoutInterval = 45
        request.setValue("application/json", forHTTPHeaderField:"Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject:payload)
        let (d,r) = try await session.data(for:request)
        let root = (try? JSONSerialization.jsonObject(with:d)) as? [String:Any] ?? [:]
        let http = (r as? HTTPURLResponse)?.statusCode ?? 0
        guard http == 200 else {
            let code = root["error_code"] as? Int ?? 0
            let message = root["error"] as? String ?? root["message"] as? String ?? "HTTP \(http)"
            throw RouteFailure(code:code,message:message)
        }
        if let warnings = root["warnings"] as? [Any], !warnings.isEmpty {
            routeWarning = "ตรวจสอบข้อจำกัดถนน / Check road restrictions: \(warnings)"
        }
        guard let road = try JSONDecoder().decode(RoadResponse.self,from:d).routes.first,
              road.geometry.coordinates.count > 1 else { throw URLError(.cannotParseResponse) }
        return road
    }
    func start(_ fix: CLLocation?) async {
        guard !busy, let b=destination?.coordinate, let a=origin?.coordinate ?? fix?.coordinate else { status="Select destination and GPS / เลือกปลายทางและเปิด GPS";return }
        busy=true; defer {busy=false}; token=UUID(); routeWarning=""; routeOrigin=a
        candidates=[]; profiles=[]; chosen = -1; route=nil
        for profile in [0,1,3] { if let r = try? await getRoute(a,b,profile:profile), !candidates.contains(where:{$0.geometry.coordinates == r.geometry.coordinates}) { candidates.append(r); profiles.append(profile) } }
        if candidates.isEmpty { status="No route / ไม่พบเส้นทาง" } else { pick(0); status="Select route / เลือกเส้นทาง" }
    }
    func pick(_ index:Int) { guard candidates.indices.contains(index) else{return}; chosen=index; route=candidates[index] }
    func activate() { guard route != nil, chosen >= 0 else{return}; active=true; hasBearing=false; bearing=0; spoken=""; lastFrame = .distantPast; status="Navigation / นำทาง"; UIApplication.shared.isIdleTimerDisabled=true }

    func stop() async {
        let old = token
        candidates=[]; profiles=[]; chosen = -1; active=false; token=UUID(); openedSession=nil; route=nil; routeOrigin=nil; routeWarning=""; preview=nil; voice.stopSpeaking(at:.immediate); UIApplication.shared.isIdleTimerDisabled=false
        status = "หยุดนำทาง / Navigation stopped"
        var r=URLRequest(url:URL(string:"http://192.168.4.1/api/nav/stop?session=\(old.uuidString)")!);r.httpMethod="POST"
        for _ in 0..<3 {
            if let (_,response)=try? await session.data(for:r), (response as? HTTPURLResponse)?.statusCode == 200 { return }
        }
        if !active { status = "หยุดนำทางแล้ว • จอรอหมดเวลา / Stopped • display timeout" }
    }
    private func point(_ lat: Double,_ lon: Double) -> CGPoint {
        let n=256.0*pow(2.0,16), a=min(85.0,max(-85.0,lat))*Double.pi/180
        return CGPoint(x:(lon+180)/360*n,y:(1-log(tan(a)+1/cos(a))/Double.pi)/2*n)
    }
    private func meters(_ a: CLLocationCoordinate2D,_ b: [Double]) -> Double {
        guard b.count>=2 else{return .infinity};return CLLocation(latitude:a.latitude,longitude:a.longitude).distance(from:CLLocation(latitude:b[1],longitude:b[0]))
    }
    private func darkMap(_ image: UIImage) -> UIImage {
        // Recolor raster luminance: white roads become light blue-gray,
        // pale land becomes navy and dark lettering becomes light gray.
        guard let cg = image.cgImage else { return image }
        let w = cg.width, h = cg.height
        var bytes = [UInt8](repeating: 0, count: w*h*4)
        let result: UIImage? = bytes.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w*4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
            ctx.draw(cg, in: CGRect(x:0,y:0,width:w,height:h))
            let p = raw.bindMemory(to: UInt8.self)
            for i in stride(from:0,to:p.count,by:4) {
                let r = Double(p[i]), g = Double(p[i+1]), b = Double(p[i+2])
                let l = 0.2126*r + 0.7152*g + 0.0722*b
                // Monotonic negative luminance, with blue tint. No reversal at white roads.
                let t = pow(max(0.0,min(1.0,1-l/255)),0.72)
                let rgb = (25.0+190*t, 40.0+190*t, 58.0+185*t)
                p[i] = UInt8(rgb.0); p[i+1] = UInt8(rgb.1); p[i+2] = UInt8(rgb.2); p[i+3] = 255
            }
            return ctx.makeImage().map { UIImage(cgImage:$0) }
        }
        return result ?? image
    }
    func tick(_ fix: CLLocation?, speed: Double?, thai: Bool) async {
        guard active,!busy,let l=fix,abs(l.timestamp.timeIntervalSinceNow)<5,let dest=destination, var road=route,Date().timeIntervalSince(lastFrame)>=1.5 else{return}
        busy=true;defer{busy=false};lastFrame=Date();let id=token;let a=l.coordinate
        if meters(a,[dest.coordinate.longitude,dest.coordinate.latitude])<25 {await stop();status=thai ? "ถึงปลายทาง" : "Arrived";return}
        var coords=road.geometry.coordinates.filter{$0.count>=2}
        guard let nearest=coords.indices.min(by:{meters(a,coords[$0])<meters(a,coords[$1])}) else{return}
        if meters(a,coords[nearest])>100,Date().timeIntervalSince(lastReroute)>20 {
            lastReroute=Date(); do { let new=try await getRoute(a,dest.coordinate); guard active,token==id,!Task.isCancelled else{return}; road=new;route=new;coords=new.geometry.coordinates.filter{$0.count>=2} } catch { guard active,token==id else{return}; await stop(); status=(thai ? "หาเส้นทางใหม่ไม่ได้: " : "Reroute failed: ") + error.localizedDescription; return }
        }
        guard let index=coords.indices.min(by:{meters(a,coords[$0])<meters(a,coords[$1])}) else{return}
        if l.course >= 0 && l.course < 360 && l.courseAccuracy >= 0 && l.courseAccuracy <= 45 && l.speed >= 1.0 {
            if hasBearing {
                let delta = (l.course - bearing + 540).truncatingRemainder(dividingBy:360) - 180
                bearing = (bearing + delta * 0.65 + 360).truncatingRemainder(dividingBy:360)
            } else { bearing = l.course; hasBearing = true }
        }
        let angle = CGFloat(-bearing * .pi / 180)
        let nightFrame = night
        let portraitFrame = portrait
        let w: CGFloat = portraitFrame ? 320 : 480, h: CGFloat = portraitFrame ? 480 : 320
        let cx=w/2, cy=h*0.66
        let center=point(a.latitude,a.longitude), left=center.x-cx, top=center.y-cy
        let radius: CGFloat = 370
        var images:[(UIImage,CGRect)]=[]
        for y in Int(floor((center.y-radius)/256))...Int(floor((center.y+radius)/256)) {
            for x in Int(floor((center.x-radius)/256))...Int(floor((center.x+radius)/256)) {
                guard active,token==id,!Task.isCancelled else{return}
                guard x>=0,x<65536,y>=0,y<65536 else{continue};let key="16/\(x)/\(y)"
                if tiles[key]==nil,let url=URL(string:"https://tile.openstreetmap.org/\(key).png"),let (data,response)=try? await session.data(from:url),(response as? HTTPURLResponse)?.statusCode==200,let img=UIImage(data:data){if tiles.count>=64{tiles.removeAll();darkTiles.removeAll()};tiles[key]=img}
                if let img=tiles[key]{
                    if nightFrame && darkTiles[key] == nil { darkTiles[key] = darkMap(img) }
                    images.append((nightFrame ? (darkTiles[key] ?? img) : img,CGRect(x:CGFloat(x*256)-left,y:CGFloat(y*256)-top,width:256,height:256)))}
            }
        }
        guard active,token==id,!Task.isCancelled else{return}
        let steps=road.legs.flatMap{$0.steps}
        let upcoming=steps.dropFirst().first { step in
            guard step.maneuver.location.count>=2 else{return false}
            let m=step.maneuver.location
            let c=CLLocationCoordinate2D(latitude:m[1],longitude:m[0])
            let j=coords.indices.min(by:{meters(c,coords[$0])<meters(c,coords[$1])}) ?? 0
            return j>index
        }
        let mod=upcoming?.maneuver.modifier ?? "straight"
        let direction=thai ? (mod.contains("left") ? "เลี้ยวซ้าย" : mod.contains("right") ? "เลี้ยวขวา" : "ไปตามเส้นทาง") : mod.capitalized
        let distance=upcoming.map{meters(a,$0.maneuver.location)} ?? meters(a,[dest.coordinate.longitude,dest.coordinate.latitude])
        var remaining=0.0
        if index+1<coords.count {for j in (index+1)..<coords.count {remaining += meters(.init(latitude:coords[j-1][1],longitude:coords[j-1][0]),coords[j])}}
        let instruction="\(direction) \(Int(distance)) " + (thai ? "ม." : "m")
        let fmt=UIGraphicsImageRendererFormat();fmt.scale=1;fmt.opaque=true
        let image=UIGraphicsImageRenderer(size:CGSize(width:w,height:h),format:fmt).image { ctx in
            let g=ctx.cgContext
            UIColor(red:0.08,green:0.15,blue:0.22,alpha:1).setFill();ctx.fill(CGRect(x:0,y:0,width:w,height:h))
            g.saveGState();g.translateBy(x:cx,y:cy);g.rotate(by:angle);g.translateBy(x:-cx,y:-cy)
            for (im,rect) in images { im.draw(in:rect) }

            let path=UIBezierPath();for (i,c) in coords.enumerated(){let p=point(c[1],c[0]);let q=CGPoint(x:p.x-left,y:p.y-top);if i==0{path.move(to:q)}else{path.addLine(to:q)}}
            path.lineJoinStyle = .round;path.lineCapStyle = .round
            UIColor(red:0.02,green:0.12,blue:0.28,alpha:1).setStroke();path.lineWidth=13;path.stroke()
            UIColor.cyan.setStroke();path.lineWidth=7;path.stroke();g.restoreGState()
            UIColor.systemBlue.withAlphaComponent(0.8).setFill();UIBezierPath(ovalIn:CGRect(x:cx-24,y:cy-24,width:48,height:48)).fill()
            let arrow=UIBezierPath();arrow.move(to:CGPoint(x:cx,y:cy-20));arrow.addLine(to:CGPoint(x:cx-16,y:cy+15));arrow.addLine(to:CGPoint(x:cx,y:cy+8));arrow.addLine(to:CGPoint(x:cx+16,y:cy+15));arrow.close();UIColor.white.setFill();arrow.fill()
            func label(_ text:String,_ x:CGFloat,_ y:CGFloat,_ size:CGFloat,_ width:CGFloat,_ color:UIColor = .white){
                let para=NSMutableParagraphStyle();para.lineBreakMode = .byTruncatingTail
                (text as NSString).draw(in:CGRect(x:x,y:y,width:width,height:size*1.5),withAttributes:[.font:UIFont.boldSystemFont(ofSize:size),.foregroundColor:color,.paragraphStyle:para])
            }
            func panel(_ rect:CGRect,_ color:UIColor){color.setFill();UIBezierPath(roundedRect:rect,cornerRadius:9).fill()}
            panel(CGRect(x:8,y:8,width:w-16,height:66),UIColor(red:0,green:0.36,blue:0.39,alpha:1))
            let symbol=mod.contains("left") ? "↰" : mod.contains("right") ? "↱" : "↑"
            label(symbol,19,10,40,55);label(instruction,80,10,23,w-98);label(upcoming?.name ?? "",80,40,17,w-98)
            panel(CGRect(x:8,y:h-116,width:76,height:61),UIColor.black.withAlphaComponent(0.9))
            label(speed.map{String(format:"%.0f",$0)} ?? "--",17,h-115,29,65);label("km/h",20,h-78,13,60)
            let seconds=road.duration * min(1,max(0,remaining/max(1,road.distance)))
            let minutes=Int(seconds/60);let eta=Date().addingTimeInterval(seconds).formatted(date:.omitted,time:.shortened)
            panel(CGRect(x:8,y:h-42,width:w-16,height:36),UIColor.black.withAlphaComponent(0.94))
            let durationText = minutes >= 60 ? (thai ? "\(minutes/60) ชม. \(minutes%60) น." : "\(minutes/60)h \(minutes%60)m") : (thai ? "\(minutes) นาที" : "\(minutes) min")
            label(durationText,14,h-39,w < 400 ? 14 : 18,w*0.36,.systemGreen)
            label(String(format:"%.1f km",remaining/1000),w*0.39,h-39,17,w*0.28);label(eta,w*0.72,h-39,17,w*0.25)
            panel(CGRect(x:w-220,y:h-60,width:212,height:16),UIColor.black.withAlphaComponent(0.75));label("© OpenStreetMap contributors",w-216,h-59,10,208)
            if images.isEmpty{label(thai ? "โหลดแผนที่ไม่ได้" : "Map unavailable",10,80,18,w-20)}
        }
        preview=image
        if distance<100,let step=upcoming {let key="\(step.maneuver.location)";if spoken != key {spoken=key;let u=AVSpeechUtterance(string:instruction);u.voice=AVSpeechSynthesisVoice(language:thai ? "th-TH":"en-US");voice.speak(u)}}
        guard let cg=image.cgImage else{return};var rgba=[UInt8](repeating:0,count:480*320*4)
        let ok=rgba.withUnsafeMutableBytes { b -> Bool in guard let c=CGContext(data:b.baseAddress,width:Int(w),height:Int(h),bitsPerComponent:8,bytesPerRow:Int(w)*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else{return false};c.draw(cg,in:CGRect(x:0,y:0,width:w,height:h));return true }
        guard ok else{return};var pixels=Data(capacity:307200);for i in stride(from:0,to:rgba.count,by:4){let v=(UInt16(rgba[i]&248)<<8)|(UInt16(rgba[i+1]&252)<<3)|(UInt16(rgba[i+2])>>3);pixels.append(UInt8(v>>8));pixels.append(UInt8(v&255))}
        let boundary=UUID().uuidString;var body=Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"frame\"; filename=\"frame.raw\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8);body.append(pixels);body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        guard active,token==id,!Task.isCancelled else{return}
        if openedSession != id {
            var start=URLRequest(url:URL(string:"http://192.168.4.1/api/nav/start?session=\(id.uuidString)")!);start.httpMethod="POST"
            guard let (_,response)=try? await session.data(for:start),(response as? HTTPURLResponse)?.statusCode==200 else{return}
            guard active,token==id,!Task.isCancelled else{return}
            openedSession=id
        }
        var r=URLRequest(url:URL(string:"http://192.168.4.1/api/nav/frame?session=\(id.uuidString)&rotation=\(portraitFrame ? 90 : 0)")!);r.httpMethod="POST";r.setValue("multipart/form-data; boundary=\(boundary)",forHTTPHeaderField:"Content-Type");r.httpBody=body
        do{let (_,response)=try await session.data(for:r);if token==id{status=(response as? HTTPURLResponse)?.statusCode==200 ? (thai ? "ส่งแผนที่สำเร็จ":"Map sent") : "ESP32 rejected frame"}}catch{if token==id{status=thai ? "ส่งแผนที่ไม่ได้":"Map send failed"}}
    }
}
struct NavPanel: View {
    @ObservedObject var nav: NavLink
    @ObservedObject var gps: GPSLink
    let thai: Bool
    @State private var query=""
    private func find(_ origin: Bool) async {
        gps.prepareLocation()
        await nav.search(query, origin: origin, fix: gps.freshSearchLocation, thai: thai)
        nav.refreshSearchReference(gps.freshSearchLocation)
    }
    var body: some View {
        VStack(spacing:10){
            Text(thai ? "นำทางรถจักรยานยนต์" : "Motorcycle Navigation").font(.headline)
            if let fix = gps.freshSearchLocation {
                Text((thai ? "GPS พร้อม • ±" : "GPS ready • ±") + String(format: "%.0f m", fix.horizontalAccuracy)).font(.caption).foregroundColor(.green)
            } else {
                Text(gps.locationState == "denied" ? (thai ? "ไม่ได้รับสิทธิ์ GPS" : "Location denied") : (thai ? "กำลังรอตำแหน่ง GPS" : "Waiting for GPS")).font(.caption).foregroundColor(.orange)
            }
            if !nav.active {
                TextField(thai ? "ชื่อร้าน สถานที่ หรือพิกัด lat,lon" : "Place, shop or lat,lon",text:$query).textFieldStyle(.roundedBorder)
                HStack{Button(thai ? "ค้นหาต้นทาง":"Find origin"){Task{await find(true)}};Button(thai ? "ค้นหาปลายทาง":"Find destination"){Task{await find(false)}}}.disabled(nav.busy)
                if nav.busy { ProgressView() }
                if !nav.places.isEmpty {
                    VStack(alignment:.leading,spacing:8) {
                        Text(thai ? "ผลการค้นหา \(nav.places.count)/30" : "Results \(nav.places.count)/30").font(.headline)
                        Text(nav.searchReference == nil ? (thai ? "ยังไม่มี GPS — ไม่สามารถเรียงตามระยะทาง" : "No GPS — distance sorting unavailable") : (thai ? "ใกล้ → ไกล • ระยะเส้นตรงจาก GPS" : "Nearest → farthest • straight-line distance")).font(.caption).foregroundColor(.secondary)
                        ForEach(Array(nav.places.enumerated()),id: \.element.id) { index,p in
                            Button { nav.choose(p) } label: {
                                HStack(alignment:.center,spacing:10) {
                                    Text("\(index+1)").monospacedDigit().foregroundColor(.secondary)
                                    Image(systemName:"mappin.circle.fill").foregroundColor(.cyan)
                                    Text(p.display_name).font(.subheadline).foregroundColor(.primary).multilineTextAlignment(.leading).frame(maxWidth:.infinity,alignment:.leading)
                                    if let d = nav.distanceTo(p) {
                                        Text(d < 1000 ? String(format:"%.0f %@",d,thai ? "ม." : "m") : String(format:"%.1f %@",d/1000,thai ? "กม." : "km")).font(.caption.bold()).monospacedDigit().foregroundColor(.cyan)
                                    } else { Text("—").foregroundColor(.secondary) }
                                    Image(systemName:"chevron.right").font(.caption).foregroundColor(.secondary)
                                }.padding(10).background(Color.white.opacity(0.07)).cornerRadius(9)
                            }.buttonStyle(.plain).disabled(nav.busy)
                        }
                    }
                }
                Button(thai ? "ใช้ตำแหน่งปัจจุบันเป็นต้นทาง":"Use current location as origin"){nav.origin=nil}
                Text(nav.origin?.display_name ?? (thai ? "ต้นทาง: GPS":"Origin: GPS")).font(.caption)
                Text(nav.destination?.display_name ?? (thai ? "ยังไม่เลือกปลายทาง":"No destination")).font(.caption)
                Button(thai ? "หาเส้นทาง":"Find routes"){Task{await nav.start(gps.location)}}.buttonStyle(.borderedProminent).disabled(nav.busy || nav.destination==nil)
                ForEach(nav.candidates.indices,id: \.self) { i in
                    Button { nav.pick(i) } label: { HStack { Circle().fill(nav.profiles[i] == 0 ? Color.green : nav.profiles[i] == 1 ? Color.blue : Color.purple).frame(width:12,height:12); Text(nav.profiles[i] == 0 ? "Main / หลัก" : nav.profiles[i] == 1 ? "Secondary / รอง" : "Shortest / ใกล้"); Spacer(); Text(String(format:"%.1f km • %.0f min",nav.candidates[i].distance/1000,nav.candidates[i].duration/60)); if nav.chosen == i { Image(systemName:"checkmark.circle.fill") } } }.buttonStyle(.bordered)
                }
                Text("Traffic: live data unavailable / ไม่มีข้อมูลจราจรสด").font(.caption)
                Button(thai ? "เริ่มนำทาง":"Start navigation"){nav.activate()}.buttonStyle(.borderedProminent).disabled(nav.chosen < 0 || nav.busy)
            }else{Button(thai ? "หยุดนำทาง":"Stop navigation"){Task{await nav.stop()}}.buttonStyle(.borderedProminent).tint(.red)}
            if nav.destination != nil || nav.active {
                InteractiveRouteMap(nav:nav,gps:gps,thai:thai)
            }
            if !nav.routeWarning.isEmpty { Text(nav.routeWarning).font(.caption).foregroundColor(.orange) }
            if let image=nav.preview{Image(uiImage:image).resizable().aspectRatio(contentMode:.fit)}
            Text(nav.status).font(.caption)
            Text("© OpenStreetMap contributors • Valhalla • Nominatim • Apple Maps search").font(.caption2)
        }.onReceive(gps.$searchLocation) { fix in nav.refreshSearchReference(fix) }.task(id:nav.active){while nav.active && !Task.isCancelled {await nav.tick(gps.location,speed:gps.speedKmh,thai:thai);try? await Task.sleep(nanoseconds:1_000_000_000)}}
    }
}


// Independent phone map: browsing never changes the ESP32 navigation frame.
struct InteractiveRouteMap: View {
    @ObservedObject var nav: NavLink
    @ObservedObject var gps: GPSLink
    let thai: Bool
    @State private var command = 0
    @State private var action = "overview"
    @State private var follow = false
    @State private var headingUp = false
    private func move(_ value: String) { action=value; follow=value == "car"; command += 1 }
    var body: some View {
        VStack(spacing: 8) {
            RouteMapView(alternatives:nav.candidates.map{$0.geometry.coordinates}, profiles:nav.profiles, chosen:nav.chosen, coords:nav.route?.geometry.coordinates ?? [], origin:nav.routeOrigin ?? nav.origin?.coordinate ?? gps.location?.coordinate, destination:nav.destination?.coordinate, fix:gps.location, command:command, action:action, follow:$follow, headingUp:headingUp)
                .frame(height:320).clipShape(RoundedRectangle(cornerRadius:12))
            Text(thai ? "ควบคุมแผนที่" : "Map controls").font(.headline)
            HStack {
                Button("A • \(thai ? "ต้นทาง" : "Origin")") { move("origin") }
                Button("B • \(thai ? "ปลายทาง" : "Destination")") { move("destination") }
            }.buttonStyle(.bordered)
            HStack {
                Button(thai ? "ทั้งเส้นทาง" : "Overview") { move("overview") }
                Button(thai ? "ตามรถ" : "Recenter") { move("car") }
            }.buttonStyle(.bordered)
            HStack {
                Button("−") { move("out") }; Button("+") { move("in") }
            }.buttonStyle(.bordered)
            HStack {
                Button(headingUp ? "Heading Up" : "North Up") { headingUp.toggle(); if follow { move("car") } }
                Button(nav.night ? (thai ? "กลางคืน" : "Night") : (thai ? "กลางวัน" : "Day")) { nav.night.toggle() }
            }.buttonStyle(.bordered)
            Button(nav.portrait ? "90° → 0°" : "0° → 90°") { nav.portrait.toggle() }.buttonStyle(.bordered)
        }
    }
}
struct RouteMapView: UIViewRepresentable {
    let alternatives: [[[Double]]]
    let profiles: [Int]
    let chosen: Int
    let coords: [[Double]]
    let origin: CLLocationCoordinate2D?
    let destination: CLLocationCoordinate2D?
    let fix: CLLocation?
    let command: Int
    let action: String
    @Binding var follow: Bool
    let headingUp: Bool
    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: RouteMapView
        var lastCommand = -1
        var lastCoords: [[Double]] = []
        var lastAlternatives: [[[Double]]] = []
        var lastChosen = -2
        var pinKey = ""
        var lastHeadingUp = false
        init(_ parent: RouteMapView) { self.parent=parent }
        @objc func touched(_ gesture: UIGestureRecognizer) { if gesture.state == .began { parent.follow=false } }
        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let line=overlay as? MKPolyline { let r=MKPolylineRenderer(polyline:line); r.strokeColor = line.title == "0" ? .systemGreen : line.title == "1" ? .systemBlue : line.title == "3" ? .systemPurple : .systemTeal; r.lineWidth=line.subtitle == "selected" ? 6 : 3; return r }
            return MKOverlayRenderer(overlay:overlay)
        }
        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is MKUserLocation { return nil }
            let v=MKMarkerAnnotationView(annotation:annotation,reuseIdentifier:nil)
            let title=annotation.title ?? ""; v.glyphText=title; v.markerTintColor=title == "A" ? .systemGreen : title == "B" ? .systemRed : .systemBlue; v.canShowCallout=true; return v
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> MKMapView {
        let m=MKMapView(); m.delegate=context.coordinator; m.showsCompass=true; m.showsScale=true; m.isPitchEnabled=false; m.isRotateEnabled=false
        for g in m.gestureRecognizers ?? [] { if g is UIPanGestureRecognizer || g is UIPinchGestureRecognizer { g.addTarget(context.coordinator,action:#selector(Coordinator.touched(_:))) } }
        return m
    }
    func updateUIView(_ m: MKMapView, context: Context) {
        let c=context.coordinator; c.parent=self
        let points=coords.compactMap { a -> CLLocationCoordinate2D? in guard a.count>=2 else{return nil}; let p=CLLocationCoordinate2D(latitude:a[1],longitude:a[0]); return CLLocationCoordinate2DIsValid(p) ? p : nil }
        let changed=c.lastCoords != coords || c.lastAlternatives != alternatives || c.lastChosen != chosen
        if changed { c.lastCoords=coords; c.lastAlternatives=alternatives; c.lastChosen=chosen; m.removeOverlays(m.overlays); for i in alternatives.indices where i != chosen { let pts=alternatives[i].filter{$0.count>=2}.map{CLLocationCoordinate2D(latitude:$0[1],longitude:$0[0])}; if pts.count>1 { let line=MKPolyline(coordinates:pts,count:pts.count); line.title=String(profiles[i]); m.addOverlay(line) } }; if points.count>1 { let line=MKPolyline(coordinates:points,count:points.count); line.title=profiles.indices.contains(chosen) ? String(profiles[chosen]) : ""; line.subtitle="selected"; m.addOverlay(line) } }
        let pins:[(String,CLLocationCoordinate2D?)]=[("A",origin),("B",destination),("•",fix?.coordinate)]
        let key=pins.map { name,p in p.map { "\(name):\($0.latitude),\($0.longitude)" } ?? name }.joined(separator:";")
        if key != c.pinKey { c.pinKey=key; m.removeAnnotations(m.annotations); for (name,p) in pins { if let p=p,CLLocationCoordinate2DIsValid(p) { let a=MKPointAnnotation(); a.coordinate=p; a.title=name; m.addAnnotation(a) } } }
        func center(_ p: CLLocationCoordinate2D?) { if let p=p { m.setRegion(MKCoordinateRegion(center:p,latitudinalMeters:1200,longitudinalMeters:1200),animated:false) } }
        func overview() { let all=points + [origin,destination].compactMap{$0}; if all.count>1 { let rect=all.reduce(MKMapRect.null) { r,p in let q=MKMapPoint(p); return r.union(MKMapRect(x:q.x,y:q.y,width:1,height:1)) }; m.setVisibleMapRect(rect,edgePadding:UIEdgeInsets(top:35,left:35,bottom:35,right:35),animated:false) } else { center(all.first) } }
        if c.lastCommand != command { c.lastCommand=command; switch action { case "origin":center(origin); case "destination":center(destination); case "car":center(fix?.coordinate); case "in","out":let r=m.region; let f=action == "in" ? 0.5 : 2.0; m.setRegion(MKCoordinateRegion(center:r.center,span:MKCoordinateSpan(latitudeDelta:min(160,max(0.0002,r.span.latitudeDelta*f)),longitudeDelta:min(350,max(0.0002,r.span.longitudeDelta*f)))),animated:false); default:overview() } } else if changed && !follow && action == "overview" { overview() }
        if follow,let l=fix { m.setCenter(l.coordinate,animated:false); if headingUp && l.course>=0 && l.speed>=1 { m.camera.heading=l.course } }
        if !headingUp && (c.lastHeadingUp || m.camera.heading != 0) { m.camera.heading=0 }
        c.lastHeadingUp=headingUp
    }
}

struct GaugeWeb: UIViewRepresentable {
    let tab: String; let thai: Bool; let dash: Int
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let script = "if(typeof show==='function'){show('\(tab)'); if(typeof webEnglish!=='undefined'){webEnglish=\(!thai);applyWebLanguage();} if('\(tab)'==='dashHome' && typeof renderDash==='function'){dashPage=\(dash);renderDash();}}"
        config.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let web = WKWebView(frame: .zero, configuration: config)
        web.load(URLRequest(url: URL(string:"http://192.168.4.1/")!, cachePolicy:.reloadIgnoringLocalCacheData))
        return web
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct NativeDash: View {
 let index:Int; let data:[String:Double]; let thai:Bool
 var body: some View { Canvas { ctx,size in
 let w=size.width/480, h=size.height/260
 var c=ctx; c.scaleBy(x:w,y:h)
 c.fill(Path(CGRect(x:0,y:0,width:480,height:260)),with:.color(Color(red:0.025,green:0.045,blue:0.075)))
 let colors:[Color]=[.cyan,.green,.yellow,.orange,.red,.purple]
 func txt(_ s:String,_ x:Double,_ y:Double,_ n:CGFloat,_ color:Color = .white) { c.draw(Text(s).font(.system(size:n,weight:.bold,design:.rounded)).foregroundColor(color),at:CGPoint(x:x,y:y)) }
 func val(_ k:String)->String { guard let v=data[k],v.isFinite else{return "--"}; return String(format: ["afr","charging_v","ign","trim","inj_ms","o2_v"].contains(k) ? "%.1f":"%.0f",v) }
 func tile(_ k:String,_ label:String,_ x:Double,_ y:Double,_ width:Double,_ height:Double,_ i:Int) { let r=CGRect(x:x,y:y,width:width,height:height); c.stroke(Path(roundedRect:r,cornerRadius:6),with:.color(colors[i%6].opacity(0.7)),lineWidth:1); txt(label,x+width/2,y+height*0.23,10,colors[i%6]);txt(val(k),x+width/2,y+height*0.65,20) }
 txt(["CLASSIC SPORT","SPORT DIGITAL","TRACK PERFORMANCE","ENGINE MONITOR","TRACK DAY"][index],240,13,12,.cyan)
 txt(data["valid"] == 1 ? (data["test"] == 1 ? "TEST":"LIVE") : "WAIT ECU",425,13,10,data["valid"] == 1 ? .green:.orange)
 let keys=["rpm","coolant_c","charging_v","tps_pct","isc","trim","inj_ms","o2_v","ign"]
 let labels=["RPM",thai ? "น้ำหล่อเย็น":"COOLANT","VOLT","TPS", "ISC","TRIM","INJ*","O2*","IGN"]
 if index == 3 { for i in 0..<9 { tile(keys[i],labels[i],Double(i%3)*156+7,Double(i/3)*72+30,150,65,i) } }
 else if index < 2 {
 let cx:Double=index == 0 ? 240:155; let cy=125.0; let rpm=data["rpm"] ?? 0
 for i in 0..<41 { let a=Double(i)/40*Double.pi*1.5+Double.pi*0.75; var p=Path();p.move(to:CGPoint(x:cx+cos(a)*88,y:cy+sin(a)*88));p.addLine(to:CGPoint(x:cx+cos(a)*73,y:cy+sin(a)*73));c.stroke(p,with:.color(colors[min(4,i/9)].opacity(Double(i)*250 <= rpm ? 1:0.4)),lineWidth:4) }
 txt(val("speed_kmh"),cx,cy,44);txt("KM/H",cx,cy+30,12,.cyan);txt(val("rpm")+" RPM",cx,cy+49,14,.green)
 if index == 0 { for i in 0..<3 {tile(keys[i+1],labels[i+1],7,Double(i)*69+30,110,62,i);tile(keys[i+4],labels[i+4],363,Double(i)*69+30,110,62,i+3)} } else {for i in 0..<3 {tile(keys[i+1],labels[i+1],275,Double(i)*69+30,195,62,i)}}
 } else { for i in 0..<40 {c.fill(Path(roundedRect:CGRect(x:10+Double(i)*11.5,y:35,width:9,height:22),cornerRadius:2),with:.color(colors[min(4,i/9)].opacity(Double(i)*250 <= (data["rpm"] ?? 0) ? 1:0.35)))};txt(val("rpm"),120,105,45);txt("RPM",120,137,13,.orange);txt(val("speed_kmh"),355,105,45);txt("KM/H",355,137,13,.cyan);for i in 0..<3 {tile(index == 4 && i == 0 ? "elapsed":keys[i+1],index == 4 && i == 0 ? "TIME (s)":labels[i+1],Double(i)*156+7,160,150,75,i)} }
 txt("PhiLinapp",240,251,10,.cyan)
 } }
}

// PhiLin offline catalog. Selection is for inspection only; no ECU write path.
private struct ECUFileInfo: Codable, Identifiable {
    let name: String, kind: String, sha256: String
    let size: Int
    var id: String { kind + sha256 }
}
private struct ECUModelInfo: Codable, Identifiable {
    let id: String, name: String, family: String, ecuCode: String
    let hasBin: Bool, hasXdf: Bool
    let files: [ECUFileInfo]
}
private struct ECULibraryView: View {
    let thai: Bool
    @State private var models: [ECUModelInfo] = []
    @State private var query = ""
    @State private var family = ""
    @State private var filter = 0
    @State private var selected: ECUModelInfo?
    @AppStorage("ecuFavoriteIDs") private var favorites = ""
    @AppStorage("ecuRecentID") private var recent = ""
    @AppStorage("ecuAPIBase") private var apiBase = ""
    @State private var apiKey = ""
    @State private var configure = false
    @State private var busy = false
    @State private var message = ""
    @State private var loadFailed = false
    private let accent = Color.cyan
    init(thai: Bool) { self.thai = thai }
    func tr(_ th: String,_ en: String) -> String { thai ? th : en }
    var favoriteSet: Set<String> { Set(favorites.split(separator: "|").map(String.init)) }
    var visible: [ECUModelInfo] { models.filter { m in
        (family.isEmpty || m.family == family) && (query.trimmingCharacters(in: .whitespaces).isEmpty || (m.id + " " + m.name + " " + m.ecuCode).localizedCaseInsensitiveContains(query.trimmingCharacters(in: .whitespaces))) && (filter == 0 || (filter == 1 && m.hasBin && m.hasXdf) || (filter == 2 && favoriteSet.contains(m.id)) || (filter == 3 && recent == m.id))
    } }
    func toggle(_ m: ECUModelInfo) { var set = favoriteSet; if set.contains(m.id) { set.remove(m.id) } else { set.insert(m.id) }; favorites = set.sorted().joined(separator: "|") }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Label(tr("คลังรถและไฟล์จูน","ECU Library"), systemImage: "externaldrive").font(.title2.bold()).foregroundColor(accent); Spacer(); Button { configure.toggle() } label: { Label(tr("ตั้งค่า Cloud","Cloud settings"),systemImage: "cloud") } }
            Text(tr("ออฟไลน์ • ตรวจสอบไฟล์เท่านั้น","Offline catalog • inspection only")).font(.caption).foregroundColor(.secondary)
            HStack { stat(tr("รายการ ECU","ECU entries"),models.count); stat(tr("มี BIN + XDF","Has BIN + XDF"),models.filter{$0.hasBin && $0.hasXdf}.count); stat(tr("ตระกูลรถ","Families"),Set(models.map(\.family)).count) }
            TextField(tr("ค้นหารุ่นรถ / รหัส ECU","Search model / ECU code"),text:$query).textFieldStyle(.roundedBorder)
            HStack { Picker(tr("ตระกูลรถ","Family"),selection:$family) { Text(tr("ทุกรุ่น","All models")).tag(""); ForEach(Array(Set(models.map(\.family))).sorted(),id:\.self) { Text($0).tag($0) } }; Spacer(); Picker(tr("ตัวกรอง","Filter"),selection:$filter) { Text(tr("ทั้งหมด","All")).tag(0); Text(tr("ครบคู่","Both files")).tag(1); Text(tr("รายการโปรด","Favorites")).tag(2); Text(tr("ล่าสุด","Recent")).tag(3) }.pickerStyle(.menu) }
            Text(tr("พบ \(visible.count) รายการ","\(visible.count) results")).font(.caption).foregroundColor(.secondary)
            if loadFailed { Text(tr("อ่านฐานข้อมูลไม่ได้","Cannot read catalog")).foregroundColor(.orange) }
            else if visible.isEmpty { Text(tr("ไม่พบรายการ","No results")).foregroundColor(.secondary) }
            LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())],spacing:10) { ForEach(visible) { m in
                VStack(alignment:.leading,spacing:8) {
                    HStack { Image(systemName:"bicycle").font(.title2).foregroundColor(accent); Text(m.id).font(.headline).foregroundColor(accent); Spacer(); Button { toggle(m) } label: { Image(systemName:favoriteSet.contains(m.id) ? "star.fill" : "star").foregroundColor(.yellow) }.buttonStyle(.plain) }
                    Text(m.name).font(.subheadline); Text(m.ecuCode).font(.caption).foregroundColor(.secondary)
                    HStack { fileBadge("BIN",m.hasBin); fileBadge("XDF",m.hasXdf) }
                    Button { selected = m; recent = m.id; message = "" } label: { Text(tr("ดู / เลือกไฟล์","View / select files")).frame(maxWidth:.infinity) }.buttonStyle(.bordered)
                }.padding(12).frame(maxWidth:.infinity,alignment:.leading).background(Color.white.opacity(0.055)).overlay(RoundedRectangle(cornerRadius:12).stroke(accent.opacity(0.5))).cornerRadius(12)
            } }
        }.onAppear { if models.isEmpty { do { guard let url = Bundle.main.url(forResource:"ecu_catalog",withExtension:"json") else { throw URLError(.fileDoesNotExist) }; models = try JSONDecoder().decode([ECUModelInfo].self,from:Data(contentsOf:url)) } catch { loadFailed = true } } }
        .sheet(isPresented:$configure) { NavigationStack { Form { TextField("HTTPS API URL",text:$apiBase).textInputAutocapitalization(.never).autocorrectionDisabled(); SecureField(tr("รหัส API (ใช้ในรอบนี้)","API key (this session)"),text:$apiKey); Text(tr("ใช้ URL ของ Render และ PHILIN_API_KEY ของคุณ ไม่ต้องใส่ GitHub Token","Use your Render URL and PHILIN_API_KEY, not your GitHub token.")) }.navigationTitle(tr("ตั้งค่า Cloud","Cloud settings")).toolbar { ToolbarItem(placement:.confirmationAction) { Button(tr("เสร็จ","Done")) { configure = false } } } } }
        .sheet(item:$selected) { m in NavigationStack { List { Section { Text(m.name); Text(m.ecuCode); Text(tr("ยังไม่ยืนยันความเข้ากันได้กับ ECU จริง • ห้ามแฟลช","ECU compatibility not verified • Do not flash")).foregroundColor(.orange) }; Section(tr("ไฟล์ในฐานข้อมูล","Catalog files")) { ForEach(m.files) { f in VStack(alignment:.leading,spacing:6) { Text(f.name).font(.subheadline); Text("\(f.kind.uppercased()) • \(f.size) B").font(.caption); Button(tr("ดาวน์โหลดตรวจ SHA-256","Download & verify SHA-256")) { Task { await download(f) } }.disabled(busy) } } }; if !message.isEmpty { Text(message) }; if busy { ProgressView() } }.navigationTitle(m.id).toolbar { ToolbarItem(placement:.confirmationAction) { Button(tr("ปิด","Close")) { selected = nil }.disabled(busy) } }.interactiveDismissDisabled(busy) } }
    }
    func stat(_ label:String,_ count:Int) -> some View { VStack { Text("\(count)").font(.title2.bold()).foregroundColor(accent); Text(label).font(.caption) }.frame(maxWidth:.infinity).padding(8).background(Color.white.opacity(0.06)).cornerRadius(10) }
    func fileBadge(_ label:String,_ exists:Bool) -> some View { Label(label,systemImage:exists ? "checkmark.circle" : "minus.circle").font(.caption).foregroundColor(exists ? .green : .secondary) }
    @MainActor func download(_ f:ECUFileInfo) async {
        guard !busy else { return }; guard let url = URL(string:apiBase.trimmingCharacters(in:.whitespacesAndNewlines)), url.scheme == "https", url.host != nil, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil, !apiKey.isEmpty else { message = tr("ตั้งค่า HTTPS API และรหัส API ก่อน","Set HTTPS API and API key first"); return }
        busy = true; defer { busy = false }; message = tr("กำลังดาวน์โหลด","Downloading")
        do {
            let target = url.appendingPathComponent("v1").appendingPathComponent("file").appendingPathComponent(f.sha256)
            var req = URLRequest(url:target); req.timeoutInterval = 60; req.setValue("Bearer " + apiKey,forHTTPHeaderField:"Authorization")
            let (data,response) = try await URLSession.shared.data(for:req)
            guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.host == target.host, response.url?.scheme == "https", data.count == f.size, SHA256.hash(data:data).map({String(format:"%02x",$0)}).joined() == f.sha256 else { throw URLError(.cannotDecodeContentData) }
            let folder = try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true).appendingPathComponent("ECUCache",isDirectory:true)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:nil)
            try data.write(to:folder.appendingPathComponent(f.sha256+"."+f.kind),options:.atomic)
            message = tr("ตรวจ SHA-256 ผ่าน • เก็บในแอปแล้ว (ไม่ใช่การรับรอง ECU)","SHA-256 verified • saved in app (not ECU compatibility)")
        } catch { message = tr("ดาวน์โหลดหรือยืนยันไฟล์ไม่สำเร็จ","Download or verification failed") }
    }
}
