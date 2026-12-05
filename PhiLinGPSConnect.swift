import SwiftUI
import CoreLocation
import Foundation
import UIKit
import AVFoundation

final class GPSLink: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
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
    func start() {
        guard !running else { return }
        running = true; status = "waiting"; count = 0; detail = ""; lastSent = .distantPast
        failures = 0; stoppedSamples = 0; filtered = nil; speedKmh = nil; lastFix = .distantPast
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
        status = "stopped"; location = nil; detail = ""; speedKmh = nil; filtered = nil
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { authorize() }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if running { status = "error"; detail = error.localizedDescription }
    }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard running, let l = locations.last, abs(l.timestamp.timeIntervalSinceNow) < 3,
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
        let interval = failures == 0 ? 0.8 : min(5.0, Double(failures))
        guard task == nil, Date().timeIntervalSince(lastSent) >= interval else { return }
        var fields = ["lat=\(l.coordinate.latitude)", "lon=\(l.coordinate.longitude)", "acc=\(l.horizontalAccuracy)"]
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

@main struct PhiLinGPSConnectApp: App {
    @StateObject private var gps = GPSLink()
    @StateObject private var nav = NavLink()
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
                let speed = l == nil ? nil : gps.speedKmh
                let status = gps.status == "connected" && l == nil ? "waiting" : gps.status
                let labels = ["ready":tr("พร้อม","Ready"), "waiting":tr("รอจีพีเอส","Waiting for GPS"), "connected":tr("ส่งข้อมูลสำเร็จ","PhiLin connected"), "stopped":tr("หยุดแล้ว","Stopped"), "denied":tr("เปิดสิทธิ์ตำแหน่งในการตั้งค่า","Enable location in Settings"), "retry":tr("กำลังเชื่อมต่อใหม่","Reconnecting"), "error":tr("ส่งข้อมูลไม่ได้ / GPS ผิดพลาด","Network / GPS error")]
                ScrollView {
                    VStack(spacing: 16) {
                        HStack { Text("PhiLin GPS Connect 1.2").font(.title2.bold()).foregroundColor(.cyan); Spacer(); Button("TH/EN") { thai.toggle() } }
                        Text("Wi-Fi: PhiLin • 192.168.4.1").font(.caption)
                        Text(labels[status] ?? status).foregroundColor(status == "connected" ? .green : .orange)
                        Text(tr("ความเร็วจีพีเอส", "GPS SPEED")).foregroundColor(.cyan)
                        Text(value(speed, "")).font(.system(size: 72, weight: .bold, design: .rounded)).foregroundColor(.green).monospacedDigit()
                        Text("KM/H")
                        HStack { tile(tr("ความแม่นยำ","Accuracy"), value(l?.horizontalAccuracy," m")); tile(tr("ความสูง","Altitude"), value(l.flatMap { $0.verticalAccuracy >= 0 ? $0.altitude : nil }," m")) }
                        HStack { tile(tr("ทิศทาง","Course"), value(l.flatMap { $0.course >= 0 ? $0.course : nil },"°")); tile(tr("ส่งสำเร็จ","Packets sent"), String(gps.count)) }
                        HStack { tile(tr("ละติจูด","Latitude"), value(l?.coordinate.latitude,"",5)); tile(tr("ลองจิจูด","Longitude"), value(l?.coordinate.longitude,"",5)) }
                        Button { gps.running ? gps.stop() : gps.start() } label: { Text(gps.running ? tr("หยุดส่ง GPS","STOP GPS") : tr("เริ่มส่ง GPS","START GPS")).bold().frame(maxWidth: .infinity).padding(10) }.buttonStyle(.borderedProminent).tint(gps.running ? .red : .green)
                        NavPanel(nav: nav, gps: gps, thai: thai)
                        if !gps.detail.isEmpty { Text(thai && gps.status == "retry" ? "ส่งข้อมูลไม่สำเร็จ กำลังลองใหม่" : gps.detail).font(.caption).foregroundColor(.orange) }
                        Text(tr("GPS ส่งไป PhiLin • ระบบแผนที่ใช้บริการออนไลน์", "GPS to PhiLin • Navigation uses online services")).font(.caption).foregroundColor(.secondary)
                    }.padding()
                }.background(Color(red: 0.03, green: 0.07, blue: 0.12)).preferredColorScheme(.dark)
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
    @Published var busy = false
    @Published var status = ""
    @Published var preview: UIImage?
    @Published var places: [OSMPlace] = []
    @Published var origin: OSMPlace?
    @Published var destination: OSMPlace?
    @Published var selectingOrigin = false
    private var route: RoadResponse.Road?
    private var tiles: [String:UIImage] = [:]
    private var lastSearch = Date.distantPast
    private var lastFrame = Date.distantPast
    private var lastReroute = Date.distantPast
    private var token = UUID()
    private let voice = AVSpeechSynthesizer()
    private var spoken = ""
    private let session: URLSession = {
        let c = URLSessionConfiguration.default; c.timeoutIntervalForRequest = 5
        c.httpAdditionalHeaders = ["User-Agent":"PhiLinGPSConnect/1.2 (https://github.com/Phithakphong/PhiLinGPSConnect)"]
        return URLSession(configuration:c)
    }()
    func search(_ q: String, origin: Bool) async {
        guard !busy, !active, !q.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, Date().timeIntervalSince(lastSearch)>1 else { return }
        busy=true; defer { busy=false }; lastSearch=Date(); selectingOrigin=origin
        do {
            var u=URLComponents(string:"https://nominatim.openstreetmap.org/search")!
            u.queryItems=[.init(name:"q",value:q),.init(name:"format",value:"jsonv2"),.init(name:"limit",value:"5")]
            let (d,r)=try await session.data(from:u.url!); guard (r as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            places=try JSONDecoder().decode([OSMPlace].self,from:d); status=places.isEmpty ? "No results / ไม่พบสถานที่" : ""
        } catch { status="Search failed / ค้นหาไม่ได้" }
    }
    func choose(_ p: OSMPlace) { if selectingOrigin { origin=p } else { destination=p }; places=[] }
    private func getRoute(_ a: CLLocationCoordinate2D,_ b: CLLocationCoordinate2D) async throws -> RoadResponse.Road {
        let u=URL(string:"https://router.project-osrm.org/route/v1/driving/\(a.longitude),\(a.latitude);\(b.longitude),\(b.latitude)?overview=full&geometries=geojson&steps=true")!
        let (d,r)=try await session.data(from:u); guard (r as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        guard let road=try JSONDecoder().decode(RoadResponse.self,from:d).routes.first,road.geometry.coordinates.count>1 else { throw URLError(.cannotParseResponse) }; return road
    }
    func start(_ fix: CLLocation?) async {
        guard !busy, let b=destination?.coordinate, let a=origin?.coordinate ?? fix?.coordinate else { status="Select destination and GPS / เลือกปลายทางและเปิด GPS";return }
        busy=true; defer {busy=false}; token=UUID()
        do { route=try await getRoute(a,b); active=true; spoken=""; lastFrame = .distantPast; status="Navigation / นำทาง"; UIApplication.shared.isIdleTimerDisabled=true }
        catch {status="Route unavailable / หาเส้นทางไม่ได้"}
    }
    func stop() async {
        active=false; token=UUID(); route=nil; preview=nil; voice.stopSpeaking(at:.immediate); UIApplication.shared.isIdleTimerDisabled=false
        var r=URLRequest(url:URL(string:"http://192.168.4.1/api/nav/stop")!);r.httpMethod="POST"; _ = try? await session.data(for:r)
    }
    private func point(_ lat: Double,_ lon: Double) -> CGPoint {
        let n=256.0*pow(2.0,16), a=min(85.0,max(-85.0,lat))*Double.pi/180
        return CGPoint(x:(lon+180)/360*n,y:(1-log(tan(a)+1/cos(a))/Double.pi)/2*n)
    }
    private func meters(_ a: CLLocationCoordinate2D,_ b: [Double]) -> Double {
        guard b.count>=2 else{return .infinity};return CLLocation(latitude:a.latitude,longitude:a.longitude).distance(from:CLLocation(latitude:b[1],longitude:b[0]))
    }
    func tick(_ fix: CLLocation?, speed: Double?, thai: Bool) async {
        guard active,!busy,let l=fix,abs(l.timestamp.timeIntervalSinceNow)<5,let dest=destination, var road=route,Date().timeIntervalSince(lastFrame)>=1.5 else{return}
        busy=true;defer{busy=false};lastFrame=Date();let id=token;let a=l.coordinate
        if meters(a,[dest.coordinate.longitude,dest.coordinate.latitude])<25 {await stop();status=thai ? "ถึงปลายทาง" : "Arrived";return}
        var coords=road.geometry.coordinates.filter{$0.count>=2}
        guard let nearest=coords.indices.min(by:{meters(a,coords[$0])<meters(a,coords[$1])}) else{return}
        if meters(a,coords[nearest])>100,Date().timeIntervalSince(lastReroute)>20 {
            lastReroute=Date();if let new=try? await getRoute(a,dest.coordinate){road=new;route=new;coords=new.geometry.coordinates.filter{$0.count>=2}}
        }
        guard let index=coords.indices.min(by:{meters(a,coords[$0])<meters(a,coords[$1])}) else{return}
        let center=point(a.latitude,a.longitude), left=center.x-240, top=center.y-160
        var images:[(UIImage,CGRect)]=[]
        for y in Int(floor(top/256))...Int(floor((top+320)/256)) {
            for x in Int(floor(left/256))...Int(floor((left+480)/256)) {
                guard x>=0,x<65536,y>=0,y<65536 else{continue};let key="16/\(x)/\(y)"
                if tiles[key]==nil,let url=URL(string:"https://tile.openstreetmap.org/\(key).png"),let (data,response)=try? await session.data(from:url),(response as? HTTPURLResponse)?.statusCode==200,let img=UIImage(data:data){if tiles.count>=64{tiles.removeAll()};tiles[key]=img}
                if let img=tiles[key]{images.append((img,CGRect(x:CGFloat(x*256)-left,y:CGFloat(y*256)-top,width:256,height:256)))}
            }
        }
        guard active,token==id else{return}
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
        let instruction="\(direction) \(Int(distance)) m"
        let fmt=UIGraphicsImageRendererFormat();fmt.scale=1;fmt.opaque=true
        let image=UIGraphicsImageRenderer(size:CGSize(width:480,height:320),format:fmt).image { ctx in
            UIColor.darkGray.setFill();ctx.fill(CGRect(x:0,y:0,width:480,height:320));for (im,rect) in images{im.draw(in:rect)}
            let path=UIBezierPath();for (i,c) in coords.enumerated(){let p=point(c[1],c[0]);let q=CGPoint(x:p.x-left,y:p.y-top);if i==0{path.move(to:q)}else{path.addLine(to:q)}};UIColor.systemBlue.setStroke();path.lineWidth=7;path.lineJoinStyle = .round;path.stroke()
            UIColor.systemBlue.setFill();UIBezierPath(ovalIn:CGRect(x:230,y:150,width:20,height:20)).fill();UIColor.white.setStroke();let dot=UIBezierPath(ovalIn:CGRect(x:230,y:150,width:20,height:20));dot.lineWidth=2;dot.stroke()
            func label(_ text:String,_ x:CGFloat,_ y:CGFloat,_ size:CGFloat){(text as NSString).draw(in:CGRect(x:x,y:y,width:480-x-5,height:size*1.5),withAttributes:[.font:UIFont.boldSystemFont(ofSize:size),.foregroundColor:UIColor.white])}
            UIColor(red:0.03,green:0.27,blue:0.21,alpha:1).setFill();ctx.fill(CGRect(x:0,y:0,width:480,height:60));label(instruction,12,4,23);label(upcoming?.name ?? "",12,33,15)
            UIColor.black.setFill();ctx.fill(CGRect(x:0,y:278,width:480,height:42));label(String(format:"%.0f km/h     %.1f km",speed ?? 0,remaining/1000),10,280,20);label("© OpenStreetMap contributors",10,304,10)
            if images.isEmpty{label(thai ? "โหลดแผนที่ไม่ได้" : "Map unavailable",10,75,18)}
        }
        preview=image
        if distance<100,let step=upcoming {let key="\(step.maneuver.location)";if spoken != key {spoken=key;let u=AVSpeechUtterance(string:instruction);u.voice=AVSpeechSynthesisVoice(language:thai ? "th-TH":"en-US");voice.speak(u)}}
        guard let cg=image.cgImage else{return};var rgba=[UInt8](repeating:0,count:480*320*4)
        let ok=rgba.withUnsafeMutableBytes { b -> Bool in guard let c=CGContext(data:b.baseAddress,width:480,height:320,bitsPerComponent:8,bytesPerRow:480*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else{return false};c.draw(cg,in:CGRect(x:0,y:0,width:480,height:320));return true }
        guard ok else{return};var pixels=Data(capacity:307200);for i in stride(from:0,to:rgba.count,by:4){let v=(UInt16(rgba[i]&248)<<8)|(UInt16(rgba[i+1]&252)<<3)|(UInt16(rgba[i+2])>>3);pixels.append(UInt8(v>>8));pixels.append(UInt8(v&255))}
        let boundary=UUID().uuidString;var body=Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"frame\"; filename=\"frame.raw\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8);body.append(pixels);body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var r=URLRequest(url:URL(string:"http://192.168.4.1/api/nav/frame")!);r.httpMethod="POST";r.setValue("multipart/form-data; boundary=\(boundary)",forHTTPHeaderField:"Content-Type");r.httpBody=body
        do{let (_,response)=try await session.data(for:r);if token==id{status=(response as? HTTPURLResponse)?.statusCode==200 ? (thai ? "ส่งแผนที่สำเร็จ":"Map sent") : "ESP32 rejected frame"}}catch{if token==id{status=thai ? "ส่งแผนที่ไม่ได้":"Map send failed"}}
    }
}
struct NavPanel: View {
    @ObservedObject var nav: NavLink
    @ObservedObject var gps: GPSLink
    let thai: Bool
    @State private var query=""
    var body: some View {
        VStack(spacing:10){
            Text(thai ? "ระบบนำทาง OSM" : "OSM Navigation").font(.headline)
            if !nav.active {
                TextField(thai ? "ค้นหาสถานที่" : "Search place",text:$query).textFieldStyle(.roundedBorder)
                HStack{Button(thai ? "ค้นหาต้นทาง":"Find origin"){Task{await nav.search(query,origin:true)}};Button(thai ? "ค้นหาปลายทาง":"Find destination"){Task{await nav.search(query,origin:false)}}}.disabled(nav.busy)
                ForEach(nav.places){p in Button(p.display_name){nav.choose(p)}.font(.caption)}
                Button(thai ? "ใช้ตำแหน่งปัจจุบันเป็นต้นทาง":"Use current location as origin"){nav.origin=nil}
                Text(nav.origin?.display_name ?? (thai ? "ต้นทาง: GPS":"Origin: GPS")).font(.caption)
                Text(nav.destination?.display_name ?? (thai ? "ยังไม่เลือกปลายทาง":"No destination")).font(.caption)
                Button(thai ? "เริ่มนำทาง":"Start navigation"){if !gps.running{gps.start()};Task{await nav.start(gps.location)}}.buttonStyle(.borderedProminent).disabled(nav.busy || nav.destination==nil)
            }else{Button(thai ? "หยุดนำทาง":"Stop navigation"){Task{await nav.stop()}}.buttonStyle(.borderedProminent).tint(.red)}
            if let image=nav.preview{Image(uiImage:image).resizable().aspectRatio(contentMode:.fit)}
            Text(nav.status).font(.caption)
            Text("© OpenStreetMap contributors • OSRM • Nominatim").font(.caption2)
        }.task(id:nav.active){while nav.active && !Task.isCancelled {await nav.tick(gps.location,speed:gps.speedKmh,thai:thai);try? await Task.sleep(nanoseconds:1_000_000_000)}}
    }
}
