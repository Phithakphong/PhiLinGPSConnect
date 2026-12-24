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
import CoreBluetooth
import UniformTypeIdentifiers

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
        var fields = ["appver=1.8.29", "lat=\(l.coordinate.latitude)", "lon=\(l.coordinate.longitude)", "acc=\(l.horizontalAccuracy)"]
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

private enum PhiTheme: String, CaseIterable, Identifiable {
    case cyan, purple, green, orange, red, twotone, rainbow
    var id: String { rawValue }
    func label(_ thai: Bool) -> String {
        switch self {
        case .cyan: return thai ? "ฟ้า" : "Cyan"
        case .purple: return thai ? "ม่วง" : "Purple"
        case .green: return thai ? "เขียว" : "Green"
        case .orange: return thai ? "ส้ม" : "Orange"
        case .red: return thai ? "แดง" : "Red"
        case .twotone: return thai ? "สองสี" : "Two tone"
        case .rainbow: return thai ? "สีรุ้ง" : "Rainbow"
        }
    }
    var primary: Color {
        switch self {
        case .cyan: return .cyan
        case .purple: return Color(red: 0.68, green: 0.36, blue: 1.0)
        case .green: return Color(red: 0.20, green: 0.83, blue: 0.60)
        case .orange: return Color(red: 0.98, green: 0.63, blue: 0.18)
        case .red: return Color(red: 0.95, green: 0.33, blue: 0.33)
        case .twotone: return Color(red: 0.22, green: 0.84, blue: 0.97)
        case .rainbow: return Color(red: 0.98, green: 0.32, blue: 0.55)
        }
    }
    var primaryHex: String {
        switch self {
        case .cyan: return "#00FFFF"
        case .purple: return "#AD5CFF"
        case .green: return "#33D499"
        case .orange: return "#FAA12E"
        case .red: return "#F25454"
        case .twotone: return "#38D6F7"
        case .rainbow: return "#FA528C"
        }
    }
    var secondaryHex: String {
        switch self {
        case .cyan: return "#60A5FA"
        case .purple: return "#39D5FF"
        case .green: return "#86EFAC"
        case .orange: return "#FACC15"
        case .red: return "#F59E0B"
        case .twotone: return "#A78BFA"
        case .rainbow: return "#34D399"
        }
    }
    var secondary: Color {
        switch self {
        case .cyan: return Color(red: 0.22, green: 0.84, blue: 0.97)
        case .purple: return Color(red: 0.38, green: 0.74, blue: 1.0)
        case .green: return Color(red: 0.30, green: 0.97, blue: 0.68)
        case .orange: return Color(red: 1.0, green: 0.80, blue: 0.26)
        case .red: return Color(red: 1.0, green: 0.67, blue: 0.25)
        case .twotone: return Color(red: 0.68, green: 0.36, blue: 1.0)
        case .rainbow: return Color(red: 0.20, green: 0.84, blue: 0.60)
        }
    }
}
private func phiTheme(_ raw: String) -> PhiTheme { PhiTheme(rawValue: raw) ?? .purple }
private func vehicleEmoji(_ family: String) -> String {
    let v = family.lowercased()
    if v.contains("wave") || v.contains("dream") || v.contains("super cub") || v.contains("ct125") { return "🏍️" }
    if v.contains("forza") || v.contains("adv") || v.contains("pcx") || v.contains("click") || v.contains("giorno") || v.contains("scoopy") { return "🛵" }
    return "🏍️"
}
private struct BundledVehiclePhotos: Decodable {
    let image_map: [String:String]
    let images: [String:String]
    static let shared: BundledVehiclePhotos? = Bundle.main.url(forResource:"vehicle_photos",withExtension:"json").flatMap { try? Data(contentsOf:$0) }.flatMap { try? JSONDecoder().decode(BundledVehiclePhotos.self,from:$0) }
    func photo(_ id:String) -> UIImage? {
        guard let key=image_map[id],let uri=images[key],let comma=uri.firstIndex(of:","),let data=Data(base64Encoded:String(uri[uri.index(after:comma)...])) else{return nil}
        return UIImage(data:data)
    }
    func inject(_ controller:WKUserContentController) {
        func add(_ js:String){controller.addUserScript(WKUserScript(source:js,injectionTime:.atDocumentStart,forMainFrameOnly:true))}
        add("window.philinPhotoMap={};window.philinPhotoImages={};")
        if let data=try? JSONEncoder().encode(image_map),let json=String(data:data,encoding:.utf8){add("window.philinPhotoMap="+json+";")}
        for (key,uri) in images {
            if let data=try? JSONEncoder().encode([key:uri]),let json=String(data:data,encoding:.utf8) {
                add("Object.assign(window.philinPhotoImages,"+json+");")
            }
        }
    }
}
private struct VehicleThumb: View {
    let model: ECUModelInfo
    let primary: Color
    let secondary: Color
    var body: some View {
        ZStack {
            LinearGradient(colors:[primary.opacity(0.24), secondary.opacity(0.10)], startPoint:.topLeading, endPoint:.bottomTrailing)
            RoundedRectangle(cornerRadius: 12).stroke(primary.opacity(0.55), lineWidth: 1)
            HStack(spacing: 12) {
                ZStack {
                    if let photo=BundledVehiclePhotos.shared?.photo(model.id) {
                        Color.white
                        Image(uiImage:photo).resizable().scaledToFit().padding(3)
                    } else {
                        Circle().fill(primary.opacity(0.14))
                        Text(vehicleEmoji(model.family)).font(.system(size: 34))
                    }
                }.frame(width: 76, height: 64).clipShape(RoundedRectangle(cornerRadius:8))
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.family).font(.caption).foregroundColor(primary)
                    Text(model.name).font(.subheadline.bold()).foregroundColor(.white).lineLimit(2)
                    Text(model.id).font(.caption2).foregroundColor(.secondary)
                }
                Spacer()
            }.padding(10)
        }.frame(height: 88).clipShape(RoundedRectangle(cornerRadius: 12))
    }
}
// Direct read-only BLE link. No ECU writes; the gauge keeps its original notify channel.
struct AFRCell {
    var count=0; var sum=0.0; var sumSq=0.0
    var deviation: Double? { count>1 ? sqrt(max(0,sumSq/Double(count)-pow(sum/Double(count),2))) : nil }
    var mapCount=0; var mapSum=0.0
    var injCount=0; var injSum=0.0
    var referenceCount=0; var referenceSum=0.0
    var mean: Double? { count > 0 ? sum/Double(count) : nil }
}
// Advisory is a comparison only, never an ECU command or a validated fuel correction.
struct AFRProfile: Codable, Identifiable {
    struct Limit: Codable, Identifiable { let name: String; let values: [Double]; var id: String { name } }
    let id: String, name: String, ecuCode: String, binName: String, xdfName: String, binSHA: String, xdfSHA: String, mapName: String
    struct FileMap: Codable, Identifiable { let id: String, name: String, kind: String, formula: String; let values: [Double] }
    let rpm: [Double], tps: [Double], limits: [Limit]
    let fileMaps: [FileMap]?
    func bin(_ r: Double, _ t: Double) -> Int? {
        guard r.isFinite, t.isFinite, let lo=rpm.first, let hi=rpm.last, let tl=tps.first, let th=tps.last, r>=lo, r<=hi, t>=tl, t<=th else { return nil }
        guard let row=rpm.indices.min(by:{abs(rpm[$0]-r)<abs(rpm[$1]-r)}),let col=tps.indices.min(by:{abs(tps[$0]-t)<abs(tps[$1]-t)}) else{return nil}
        return row*tps.count+col
    }
    func rpmLabel(_ r:Int)->String { String(format:"%.0f",rpm[r]) }
    func tpsLabel(_ c:Int)->String { String(format:"%.1f%%",tps[c]) }
    func label(_ k:Int)->String { rpmLabel(k/tps.count)+" RPM | TPS "+tpsLabel(k%tps.count) }
}
private func afrHint(_ c: AFRCell, _ target: Double?, _ thai: Bool) -> String {
    if c.count==0 {return thai ? "รอข้อมูล":"No data"}
    return thai ? "O2 proxy • ต้องวัด Wideband":"O2 proxy • wideband required"
}
// Seat V2.11 legacy display scale is an uncalibrated O2 proxy.
private func seatAFRProxy(_ flags:UInt8,_ rpm:Double,_ injectorRaw:Double,_ o2:UInt8)->Double? {
    guard (flags & 7)==7,rpm>0,injectorRaw>0,o2<=51 else{return nil}
    return ((20-Double(o2)*0.17857)*100).rounded()/100
}
private func normalizeGaugeAFR(_ x:inout [String:Double]) {
    guard x["valid"]==1 else{x=[:];return}
    if x["raw_calibration"]==1 {
        let a=x["afr_estimate"];x["afr"]=nil;x["afr_proxy"]=nil
        if let a=a,a.isFinite,(8...25).contains(a) {x["afr"]=a;x["afr_proxy"]=1;x["afr_verified"]=0}
        x["isc"]=x["isc_raw21"];x["ign"]=nil;if x["trim_available"] != 1{x["trim"]=nil}
    }
}
final class SeatDirect: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let service = CBUUID(string:"6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let snapshot = CBUUID(string:"6E400004-B5A3-F393-E0A9-E50E24DCCA9E")
    static let ecmIdentity = CBUUID(string:"6E400005-B5A3-F393-E0A9-E50E24DCCA9E")

    static let monitorUUID=CBUUID(string:"6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    static let commandUUID=CBUUID(string:"6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    @Published var monitorLog=""
    @Published var monitorHistory:[String]=[]
    func rememberMonitorCommand(_ cmd:String){ if monitorHistory.last != cmd {monitorHistory.append(cmd);if monitorHistory.count>30{monitorHistory.removeFirst(monitorHistory.count-30)}} }
    @Published var monitorReady=false
    @Published var monitorIssue=false
    @Published var monitorVersion=0
    @Published var monitorWriting=false
    private var monitorChar:CBCharacteristic?
    private var commandChar:CBCharacteristic?
    private var monitorActive=false
    func openMonitor(){monitorActive=true;monitorIssue=false;configureMonitor()}
    func closeMonitor(){monitorActive=false;configureMonitor()}
    func clearMonitor(){monitorLog=""}
    private func resetMonitorLink(){monitorReady=false;monitorIssue=false;monitorVersion=0;monitorWriting=false;monitorChar=nil;commandChar=nil}
    private func configureMonitor(){guard let p=peer,let n=monitorChar else{return};if n.isNotifying != monitorActive{p.setNotifyValue(monitorActive,for:n)}else{monitorReady=monitorActive && n.isNotifying}}
    func monitorAppend(_ bytes:Data){
        guard monitorActive,bytes.count>1,bytes.count<=20,bytes.first==1 else{return}
        monitorLog += String(decoding:bytes.dropFirst(),as:UTF8.self)
        if monitorLog.utf8.count>32000{monitorLog=String(monitorLog.suffix(24000))}
    }
    var monitorCanCommand:Bool { monitorReady && monitorVersion>=206 && !monitorWriting && commandChar?.properties.contains(.write)==true }
    func monitorCommand(_ cmd:String){
        guard monitorCanCommand,["D:STATUS","D:SYSTEM","D:ID:PARKED"].contains(cmd),let p=peer,let c=commandChar else{return}
        monitorWriting=true;p.writeValue(Data(cmd.utf8),for:c,type:.withResponse)
        DispatchQueue.main.asyncAfter(deadline:.now()+3){[weak self] in if self?.monitorWriting==true{self?.monitorWriting=false;self?.monitorIssue=true}}
    }
    func peripheral(_ peripheral:CBPeripheral,didUpdateNotificationStateFor characteristic:CBCharacteristic,error:Error?) {
        guard peer?.identifier==peripheral.identifier,characteristic.uuid==Self.monitorUUID else{return};monitorIssue=error != nil;monitorReady=monitorActive && characteristic.isNotifying && error==nil
        if error==nil && characteristic.isNotifying != monitorActive{configureMonitor()}
    }
    func peripheral(_ peripheral:CBPeripheral,didWriteValueFor characteristic:CBCharacteristic,error:Error?) {
        guard peer?.identifier==peripheral.identifier,characteristic.uuid==Self.commandUUID else{return};monitorWriting=false;monitorIssue=error != nil
    }
    @Published var state = "off"
    @Published var simPaused=false
    @Published var simScenario=6
    private var simReplayIndex=0, simLastScenario = -1
    private lazy var advReplay:[[[String:Double]]] = Bundle.main.url(forResource:"adv160_replay",withExtension:"json").flatMap{try? Data(contentsOf:$0)}.flatMap{try? JSONDecoder().decode([[[String:Double]]].self,from:$0)} ?? []
    private var profileBeforeSim:AFRProfile?
    private func autoADVProfile(){
        if let u=Bundle.main.url(forResource:"ecu_catalog",withExtension:"json"),let data=try? Data(contentsOf:u),let models=try? JSONDecoder().decode([ECUModelInfo].self,from:data),let p=models.first(where:{$0.id=="K0WM-TA1"})?.afrProfiles?.first(where:{$0.binSHA=="f1fa68aaa8320300594464cf8b8670eacb9145c0e7a1c8fa9086153f34e5a1d8" && $0.xdfSHA=="c0dad3491814a2296cfa7c4d451451aac489632a26dade33aa499a271e2c44b4"}) {afrProfile=p;clearAFR()}
    }
    private func replayADV(_ t:Double)->[String:Double]?{
        let session=simScenario-6
        guard advReplay.indices.contains(session),!advReplay[session].isEmpty else{return nil}
        if simLastScenario != simScenario {simLastScenario=simScenario;simReplayIndex=0}
        let frames=advReplay[session];var x=frames[simReplayIndex % frames.count];simReplayIndex+=1
        x["simulated"]=1;x["replay"]=1;x["valid"]=1;x["test"]=1;x["scenario"]=Double(simScenario);x["elapsed"]=t;x["source_session"]=Double(session+1)
        return x
    }
    var simActive:Bool {state=="sim"}
    var telemetryActive:Bool {state=="live" || simActive}
    private var simClock=0.0, simSpeed=0.0, simDistance=0.0, simFuel=0.0, simPeak=0.0
    private var simTimer:Timer?
    func startSimulation() {
        stop();profileBeforeSim=afrProfile;clearAFR();autoADVProfile();samples=[];simPaused=false;simScenario=6;simLastScenario = -1;simReplayIndex=0
        simClock=0;simSpeed=0;simDistance=0;simFuel=0;simPeak=0
        state="sim";version="SIM";loadRuns();startRun()
        simTick()
        simTimer=Timer.scheduledTimer(withTimeInterval:0.4,repeats:true){[weak self] _ in self?.simTick()}
    }
    private func simTick(){
        guard simActive,!simPaused else{return}
        let t=simClock;simClock+=0.4
        if simScenario>=6 {
            guard let x=replayADV(t) else{values=[:];return}
            values=x;lastSample=Date();if let r=x["rpm"]{samples.append(r);if samples.count>120{samples.removeFirst()}};sampleAFR(x);appendRun(x);return
        }
        simLastScenario = -1
        let cycle=t.truncatingRemainder(dividingBy:80)
        let mode=simScenario==0 ? (cycle<8 ? 1:cycle<32 ? 2:cycle<52 ? 3:cycle<68 ? 4:5):simScenario
        let target:Double
        let throttle:Double
        switch mode {
        case 1: target=0;throttle=2
        case 2: target=35+18*sin(t*0.18);throttle=25+15*sin(t*0.18)
        case 3: target=112;throttle=84
        case 4: target=84+3*sin(t*0.12);throttle=38
        default: target=0;throttle=0
        }
        simSpeed=max(0,simSpeed+max(-4.8,min(2.4,(target-simSpeed)*0.15)))
        let rpm=max(1450,min(9000,1450+simSpeed*52+throttle*19+90*sin(t*1.3)))
        simPeak=max(simPeak,rpm);simDistance+=simSpeed*0.4/3600
        let rate=0.32+throttle*0.034+simSpeed*0.007
        simFuel+=rate*0.4/3600
        let afr=14.6-throttle*0.012+0.28*sin(t*1.8)
        let coolant=30+62*(1-exp(-t/95))
        let x:[String:Double]=["valid":1,"test":1,"simulated":1,"scenario":Double(mode),"rpm":rpm,"speed_kmh":simSpeed,"tps_pct":throttle,"map_kpa":28+throttle*0.73,"coolant_c":coolant,"charging_v":13.8+0.2*sin(t*0.7),"inj_ms":1.8+throttle*0.062,"o2_v":max(0.1,min(0.95,0.7+0.2*sin(t*1.8))),"trim":2*sin(t*0.16),"afr":afr,"lat_c":29+5*(1-exp(-t/60)),"isc":max(10,50-throttle*0.4),"ign":9+throttle*0.21,"bar_pct":rpm/90,"peak_rpm":simPeak,"engage_rpm":3200,"elapsed":t,"trip_km":simDistance,"fuel_pct":max(0,75-simFuel/8*100),"fuel_used_l":simFuel,"fuel_l_per_100km":simSpeed>1 ? min(99,rate/simSpeed*100):0,"fault_codes":0]
        values=x;lastSample=Date();samples.append(rpm);if samples.count>120{samples.removeFirst()};sampleAFR(x);appendRun(x)
    }
    @Published var values: [String:Double] = [:]
    @Published var devices: [CBPeripheral] = []
    @Published var version = "--"
    @Published var verifiedECMID = ""
    // Read-only interoperability reference: exact 5-byte IDs, no prefix matching.
    private static let ecmParts:[String:String] = [
        "0100020202":"38770-MEE-612",
        "0100020203":"38770-MEE-613",
        "0100020302":"38770-MEE-622",
        "01000F0102":"38770-MEL-643",
        "01000F0202":"38770-MEL-613",
        "01000F0302":"38770-MEL-622",
        "01001A0101":"38770-MEL-D01",
        "01001B0101":"38770-MEE-D01",
        "01001B0301":"38770-MEE-F02",
        "01001B0401":"38770-MEE-A02",
        "01002B0101":"38770-MEL-D21",
        "01002B0301":"38770-MEL-F21",
        "01002B0401":"38770-MEL-A21",
        "01002B0402":"38770-MEL-A22",
        "01002B0502":"38770-MEL-L22",
        "0100300101":"38770-MFA-D03",
        "0100330103":"38770-MFJ-D04",
        "0100330171":"38770-N1A-D00",
        "0100330302":"38770-MFJ-F03",
        "0100390101":"38770-MFG-D02",
        "0100450103":"38770-KTW-903",
        "01004C0601":"38770-MFM-702",
        "01004C0701":"38770-MFM-651",
        "0100530101":"38770-KTW-B02",
        "01005E0103":"38770-MFL-644",
        "01005E0301":"38770-MFL-622",
        "01005E0401":"38770-MFL-671",
        "01005E0503":"38770-MFL-773",
        "01005E0601":"38770-MFL-702",
        "01005EFD74":"38770-NLR-B31",
        "01006A0101":"38770-MFN-D01",
        "01006A0301":"38770-MFN-F01",
        "01006B0801":"38770-GFM-601",
        "01006D1101":"38770-GGE-941",
        "01007B0101":"38770-MFR-642",
        "01007C0102":"38770-MFJ-D42",
        "01008F0101":"38770-MFT-642",
        "01009C0101":"38770-MEW-D41",
        "0100AA0301":"38770-MGE-623",
        "0100B00102":"38770-MFL-761",
        "0100B00301":"38770-MFL-741",
        "0100B00401":"38770-MFL-691",
        "0100B00501":"38770-MFL-861",
        "0100B00601":"38770-MFL-J41",
        "0100B00801":"38770-MFL-871",
        "0100B41101":"38770-GGE-901",
        "0100B70101":"38770-MFL-D21",
        "0100B70301":"38770-MFL-F21",
        "0100B70401":"38770-MFL-A21",
        "0100B70501":"38770-MFL-L21",
        "0100B70601":"38770-MFL-J21",
        "0100B80502":"38770-KYJ-922",
        "0100B80F01":"38770-KYJ-971",
        "0100C50D02":"38770-KPP-T03",
        "0100C60102":"38770-KTY-H52",
        "0100CE0D01":"38770-KWW-642",
        "0100CE0D02":"38770-KWW-643",
        "0100E00101":"38770-MGM-D11",
        "0100E80F02":"38770-KYZ-713",
        "0100ED0101":"38770-MGF-D12",
        "0100F30101":"38770-MGP-D01",
        "0100F30301":"38770-MGP-F01",
        "0100F30401":"38770-MGP-A01",
        "0100F30501":"38770-MGP-L01",
        "0100F30601":"38770-MGP-J01",
        "0100F91103":"38770-KVG-V42",
        "0100FA1001":"38770-KPP-N02",
        "0100FB0E02":"38770-KYZ-T03",
        "0100FC0101":"38770-MGH-641",
        "0101021101":"38770-KZL-E12",
        "0101030101":"38770-MGE-D01",
        "0101030301":"38770-MGE-F11",
        "0101080801":"38770-KVK-B31",
        "01010C1101":"38770-KYZ-V21",
        "01010E0D01":"38770-KYZ-T03",
        "0101110F01":"38770-KPP-602",
        "0101190101":"38770-MGE-D41",
        "01011A0503":"38770-KZZ-914",
        "01011A0D01":"38770-KZZ-902",
        "01011B0F02":"38770-K15-903",
        "01011E0F01":"38770-KZL-C31",
        "0101200F01":"38770-K18-902",
        "0101220801":"38770-MCG-602",
        "0101250101":"38770-MGZ-D02",
        "0101250501":"38770-MGZ-A03",
        "0101250701":"38770-MGZ-U02",
        "0101250B01":"38770-MGZ-C02",
        "0101250B02":"38770-MGZ-C03",
        "0101310802":"38770-KWT-703",
        "0101320671":"38770-KYJ-R11",
        "0101340F01":"38770-K25-901",
        "0101350101":"38770-K26-931",
        "0101350501":"38770-K26-911",
        "0101350D01":"38770-K26-901",
        "0101390102":"38770-MGC-D32",
        "0101420101":"38770-MJC-D01",
        "0101420171":"38770-N1A-D11",
        "0101420401":"38770-MJC-A01",
        "01014E0401":"38770-MJE-A02",
        "01014E0D03":"38770-MJE-T15",
        "01014E1201":"38770-MJE-G12",
        "01015B0D01":"38770-KZZ-A22",
        "01015F1101":"38770-KYZ-V71",
        "0101610D01":"38770-K03-T61",
        "0101700F01":"38770-KYE-942",
        "0101740101":"38770-K33-D02",
        "0101790101":"38770-K33-D22",
        "0101790F02":"38770-K33-N03",
        "0101820101":"38770-MJL-Y11",
        "0101830101":"38770-MGP-D62",
        "0101830302":"38770-MGP-F63",
        "0101830401":"38770-MGP-A92",
        "0101830D01":"38770-MGP-T42",
        "0101870F02":"38770-K03-N32",
        "0101880D01":"38770-K03-H01",
        "01018B0F01":"38770-K41-N01",
        "0101990D01":"30400-K36F-T01",
        "01019C0101":"38770-MJE-D41",
        "01019C0D02":"38770-MJE-T52",
        "01019C1201":"38770-MJE-G52",
        "0101A10F01":"38770-K46-N01",
        "0101B10F01":"38770-K45-N01",
        "0101B80103":"38770-K53-D03",
        "0101BA0D01":"38770-KZV-A61",
        "0101C90F01":"38770-K56-N01",
        "0101CA0F01":"38770-K56-N11",
        "0101CB1101":"38770-K56-V01",
        "0101CD1801":"38770-K56-M01",
        "0101D00D01":"30400-K60F-T01",
        "0101DA0F01":"38770-K15-921",
        "0101DD0D01":"38770-MJW-T11",
        "0101DD0F01":"38770-MJW-N11",
        "0101DE0101":"38770-MJW-D91",
        "0101DE0F01":"38770-MJW-961",
        "0101E40601":"38770-K64-J01",
        "0101E40F03":"38770-K64-N04",
        "0101E40F11":"38770-K64-N01",
        "0101F20101":"38770-MJW-D51",
        "0101F20801":"38770-MJW-B41",
        "0101F20F01":"38770-MJW-N41",
        "0101F30F01":"38770-K18-941",
        "0101F80F01":"30400-K46-N31",
        "0101FA0F01":"30400-K46-N21",
        "0101FF0D01":"30400-K20J-T21",
        "0102040F01":"38770-K45-N42",
        "0102101011":"38770-MJE-S11",
        "0102130501":"38770-K26-B13",
        "0102130D01":"38770-K26-B02",
        "0102180D01":"30400-K36S-T31",
        "0102320F01":"38770-K84-901",
        "0102360101":"38770-KZZ-J81",
        "0102360D01":"38770-KZZ-J01",
        "0102360F01":"38770-KZZ-L41",
        "0102480401":"38770-MKF-A22",
        "0102490101":"38770-MKF-D43",
        "0102490501":"38770-MKF-L13",
        "0102490E01":"38770-MKF-H11",
        "0102560101":"38770-MJP-DA1",
        "0102570501":"38770-K26-C31",
        "0102580D01":"38770-K73-T32",
        "01025A0D01":"38770-K87-T52",
        "01025C0F01":"38770-MKG-N52",
        "0102681101":"38770-G90-V02",
        "0102780F01":"38770-MJW-NM1",
        "01027D0101":"38770-MJE-BB1",
        "01027D0701":"38770-MJE-VB1",
        "01027D0D01":"38770-MJE-TB1",
        "01027D0E02":"38770-MJE-HB3",
        "01027F0F01":"30400-K93-N01",
        "0102810D01":"30400-K93-T01",
        "0102850101":"38770-MKF-D72",
        "0102850111":"38770-MKFA-D72",
        "01028501FF":"38770-NLS-000",
        "0102890101":"38770-K95-A41",
        "0102990D01":"30400-K97F-T01",
        "01029E1801":"38770-K76-M02",
        "0102A00D01":"38770-K94-T02",
        "0102A10101":"38770-K98-E02",
        "0102A22101":"38770-K0A-R11",
        "0102A40101":"38770-MKK-D02",
        "0102AD1801":"38770-K73-M41",
        "0102B10101":"38770-K53-DB2",
        "0102B50D01":"38770-K76-T62",
        "0102B70401":"38770-K0A-A01",
        "0102B70D02":"38770-KOA-T11",
        "0102B90D01":"38770-K58-T81",
        "0102CA0501":"38770-K0F-A01",
        "0102D71F01":"38770-KPG-H01",
        "0102DD0501":"38770-K28-A62",
        "0102DE0501":"38770-KYK-D12",
        "0102E40F01":"38770-K58-N41",
        "0102E70F01":"38770-K18-961",
        "0102E80501":"38770-MKE-A71",
        "0102E90501":"38770-MKE-A81",
        "0102F20111":"38770-MJW-DR1",
        "0102F20511":"38770-MJW-AQ1",
        "0102F60102":"38770-MKJ-D02",
        "0102F80F01":"30400-K46-NA1",
        "0103050101":"38770-MKN-D51",
        "0103070D01":"30400-K59K-T11",
        "01030A0D01":"30400-K60S-T71",
        "01030E0501":"38770-K0G-962",
        "0103110F01":"30400-K0J-N01",
        "0103130F01":"38770-K15-601",
        "0103130F11":"38770-K15-888",
        "0103141101":"38770-K73-V42",
        "0103160801":"38770-K99-B02",
        "01031A0101":"38770-MKN-D11",
        "01031A0501":"38770-MKN-L32",
        "01031A0D01":"38770-MKN-T11",
        "01031A1201":"38770-MKN-DB1",
        "01031A1801":"38770-MKN-U11",
        "0103250F01":"38770-K45-NA1",
        "0103250F11":"38770-K45-NA1",
        "0103261801":"38770-K47-M01",
        "0103380101":"38770-MKFA-DK2",
        "0103380D01":"38770-MKFA-A22",
        "01033E0D01":"38770-K73-T61",
        "01033F1801":"38770-K73-M62",
        "01034C0D01":"38770-K58-TC2",
        "01034F1801":"38770-K73-TC2",
        "0103591101":"38770-K56-V51",
        "01037C0D01":"30400-K0WF-T01",
        "0103920F01":"38770-K56-NJ1",
        "0103931801":"38770-K56-M91",
        "0103B60503":"38770-MKE-AF3",
        "0103BE0E01":"38770-MKN-HB2",
        "0103BF0E01":"38770-MKN-HF2",
        "0103CF0D01":"30400-K1ZF-T11",
        "0103D00D01":"30400-K1ZF-T01",
        "0103DC0F01":"38770-K64-NB1",
        "0103FA0D01":"38770-K1M-T01",
        "0104070501":"38770-K1T-A11",
        "0104070D01":"38770-K1T-T01",
        "0104080F01":"38770-K2F-N01",
        "01040F0D01":"38770-K2J-T01",
        "0104130F01":"30400-K2F-N11",
        "01046D0D01":"30400-K2SF-T01",
        "0104780D01":"30400-K2TA-T02",
        "01047B0D01":"38770-K3F-T01",
        "01048E0D01":"30400-K0WM-TA1",
        "0104DC0D01":"30400-K2VH-T11",
        "0105040D01":"30400-K1ZP-T71",
        "0105050D01":"30400-K1ZP-T51",
        "01052A0D01":"30400-K3MF-T01",
        "0105550D01":"38770-K2J-TH1",
        "0105950D01":"30400-K2TG-T21",
        "0105B00D02":"30400-K1ZT-TC2",
        "0105B30D01":"30400-K1ZT-TC1",
        "0105B40D01":"30400-K1ZT-TF1",
        "0106270D01":"38770-K3F-T41",
        "0106900D11":"38770-K2TK-T51",
        "0106A70D01":"30400-K3MH-T71",
        "0800AB0101":"38770-MGE-D02",
        "0800AB0301":"38770-MGE-F02",
        "0801040101":"38770-MGH-D21",
        "0801040301":"38770-MGH-F21",
        "08017D0101":"38770-MGH-N12",
        "08017D0301":"38770-MGH-M12",
        "0801DF0101":"38770-MKA-D71",
        "0801EB0502":"38770-HL6-A05",
        "08024C0101":"38770-MKH-D01",
        "08024CFFFE":"38770-MKH-D42",
        "08024CFFFF":"38770-MKH-D22",
        "0802E60102":"38770-MKH-D23",
        "0802E60E01":"38770-MKH-C02",
        "0802E60E02":"38770-MKH-C03",
        "0D02FC0401":"38770-HR6-MO2"
    ]
    private lazy var vehicleCatalog:[ECUModelInfo] = Bundle.main.url(forResource:"ecu_catalog",withExtension:"json").flatMap{try? Data(contentsOf:$0)}.flatMap{try? JSONDecoder().decode([ECUModelInfo].self,from:$0)} ?? []
    var livePartCode:String { Self.ecmParts[verifiedECMID] ?? "" }
    private var liveModel:ECUModelInfo? {
        guard !livePartCode.isEmpty else{return nil}
        let matches=vehicleCatalog.filter{$0.ecuCode==livePartCode}
        return matches.count==1 ? matches.first : nil
    }
    var liveModelName:String { liveModel?.name ?? "" }
    private func acceptECMID(_ id:String) {
        guard id != verifiedECMID else{return}
        if !verifiedECMID.isEmpty {stopRun()}
        verifiedECMID=id;afrProfile=nil;clearAFR();ensureCatalogAFRProfile()
    }
    var liveProfileMatches:Bool { !livePartCode.isEmpty && liveModel != nil && afrProfile?.ecuCode == livePartCode }

    private var ecmIDChar:CBCharacteristic?
    private var lastECMIDCheck = Date.distantPast
    @Published var samples: [Double] = []
    @Published var afrProfile: AFRProfile?
    func setAFRProfile(_ p: AFRProfile) {
        if simActive && p.id != afrProfile?.id {return}
        if !simActive && enabled && (liveModel == nil || p.ecuCode != livePartCode) {return}
        if afrProfile?.id != p.id { afrProfile=p;clearAFR() }
        if !simActive && profileBeforeSim == nil {UserDefaults.standard.set(p.id,forKey:"PhiLinPreferredAFRPair")}
    }
    func ensureCatalogAFRProfile() {
        guard !simActive, enabled, afrProfile == nil, let model=liveModel else{return}
        let pairs=model.afrProfiles ?? []
        let preferred=UserDefaults.standard.string(forKey:"PhiLinPreferredAFRPair") ?? ""
        if let p=pairs.first(where:{$0.id==preferred}) {setAFRProfile(p);return}
        let fileSets=Set(pairs.map{$0.binSHA+"|"+$0.xdfSHA})
        if fileSets.count==1, let p=(pairs.first(where:{$0.mapName.contains("Fuel 1")}) ?? pairs.first) {setAFRProfile(p)}
    }
    @Published var afrSamples: [Double?] = []
    @Published var afrCells: [Int: AFRCell] = [:]
    @Published var phaseCells: [Int: [Int: AFRCell]] = [:]
    private var seenReplayFrames=Set<String>()
    @Published var simPreviewTarget:Double?
    private var phasePrevious: (Date,Double,Double)?
    private var steadySince: Date?
    private func phase(_ rpm:Double,_ tps:Double)->Int {
        let now=Date(); defer { phasePrevious=(now,rpm,tps) }
        guard let (last,r,t)=phasePrevious, now.timeIntervalSince(last)>0.05, now.timeIntervalSince(last)<1.5 else {steadySince=nil;return 4}
        let dt=now.timeIntervalSince(last), rate=(tps-t)/dt, dr=abs(rpm-r)/dt
        if rate>3 {steadySince=nil;return 2};if rate < -3 {steadySince=nil;return 3}
        if abs(rate)<=1.5 && dr<=250 {if steadySince==nil {steadySince=now};if let since=steadySince,now.timeIntervalSince(since)>=1 {return 1}} else {steadySince=nil}
        return 4
    }
    func phaseCell(_ k:Int,_ phase:Int)->AFRCell { phase==0 ? (afrCells[k] ?? AFRCell()) : (phaseCells[phase]?[k] ?? AFRCell()) }
    func correction(_ k:Int)->Double? { nil } // No measured AFR source in these recordings.

    @Published var afrTargets: [Int: Double] = [:]
    @Published var comparison: [Double] = []
    @Published var compareMessage = ""
    private var lastComparedSample = Date.distantPast
    private var compareURL: URL?
    func clearAFR() { seenReplayFrames.removeAll();simPreviewTarget=nil;afrSamples=[]; afrCells=[:]; phaseCells=[:]; phasePrevious=nil;steadySince=nil; afrTargets=[:]; comparison=[]; compareURL=nil; lastComparedSample = lastSample; compareMessage="" }
    func captureReference(_ raw: String, thai: Bool) {
        guard state == "live", Date().timeIntervalSince(lastSample)<1, let est=values["afr"], let rpm=values["rpm"], let tps=values["tps_pct"], lastComparedSample != lastSample else { compareMessage=thai ? "รอเฟรม AFR ใหม่ที่ใช้ได้" : "Wait for a fresh valid AFR frame"; return }
        guard let ref=Double(raw.replacingOccurrences(of:",",with:".")), ref.isFinite, (8...25).contains(ref), comparison.count<10000 else { compareMessage=thai ? "กรอก AFR อ้างอิง 8–25 (สูงสุด 10,000 คู่)" : "Enter reference AFR 8–25 (max 10,000 pairs)"; return }
        do {
            if compareURL == nil || !FileManager.default.fileExists(atPath:compareURL?.path ?? "") { let url=try runFolder().appendingPathComponent("afr_compare_"+UUID().uuidString+".csv");try Data("unix_ms,rpm,tps_pct,o2_proxy_uncalibrated,reference_afr,error_proxy_minus_ref\n".utf8).write(to:url,options:.atomic);compareURL=url }
            guard let url=compareURL else{return};let h=try FileHandle(forWritingTo:url);defer{try? h.close()};try h.seekToEnd();let err=est-ref
            try h.write(contentsOf:Data("\(Int64(Date().timeIntervalSince1970*1000)),\(rpm),\(tps),\(est),\(ref),\(err)\n".utf8));comparison.append(err);if liveProfileMatches, let key=afrProfile?.bin(rpm,tps) { var cell=afrCells[key] ?? AFRCell();cell.referenceCount+=1;cell.referenceSum+=ref;afrCells[key]=cell };lastComparedSample=lastSample;loadRuns();compareMessage=thai ? "บันทึกคู่เปรียบเทียบแล้ว" : "Comparison pair saved"
        } catch { compareMessage=thai ? "บันทึกไม่สำเร็จ" : "Save failed" }
    }
    private func sampleAFR(_ x:[String:Double]) {
        afrSamples.append(x["afr"]);if afrSamples.count>120{afrSamples.removeFirst()}
        guard let rpm=x["rpm"],let tps=x["tps_pct"],rpm.isFinite,tps.isFinite,rpm>0,(0...100).contains(tps) else {phasePrevious=nil;steadySince=nil;return}
        let ph=phase(rpm,tps)
        if simActive && x["replay"]==1,let session=x["source_session"],let elapsed=x["source_elapsed"] {guard seenReplayFrames.insert("\(session):\(elapsed)").inserted else{return}}
        guard simActive || liveProfileMatches else{return}
        guard let a=x["afr"],a.isFinite,(8...25).contains(a),let inj=x["inj_ms"],inj>0,let key=afrProfile?.bin(rpm,tps) else{return}
        func add(_ old:AFRCell)->AFRCell {var cell=old;guard cell.count<1000000 else{return cell};cell.count+=1;cell.sum+=a;cell.sumSq+=a*a
            if let map=x["map_kpa"],map.isFinite {cell.mapCount+=1;cell.mapSum+=map};cell.injCount+=1;cell.injSum+=inj;return cell}
        afrCells[key]=add(afrCells[key] ?? AFRCell());var group=phaseCells[ph] ?? [:];group[key]=add(group[key] ?? AFRCell());phaseCells[ph]=group
    }

    func previewDelta(_ k:Int,_ phase:Int)->Double? {
        let c=phaseCell(k,phase)
        if simActive {guard let a=c.mean,let t=afrTargets[k] ?? simPreviewTarget else{return nil};return a-t}
        guard correction(k) != nil,let a=phaseCell(k,1).mean,let t=afrTargets[k] else{return nil};return a-t
    }
    func afrReportFolder() throws -> URL {
        let u=try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:true).appendingPathComponent("PhiLinAFRReports",isDirectory:true)
        try FileManager.default.createDirectory(at:u,withIntermediateDirectories:true);return u
    }
    func afrReports()->[URL] {((try? FileManager.default.contentsOfDirectory(at:afrReportFolder(),includingPropertiesForKeys:nil)) ?? []).filter{$0.pathExtension=="csv"}.sorted{$0.lastPathComponent>$1.lastPathComponent}}
    func saveAFRReport() throws -> URL {
        guard let p=afrProfile else {throw CocoaError(.fileWriteUnknown)}
        let source=simActive ? "SIM":"LIVE_O2_PROXY_UNCALIBRATED"
        let u=try afrReportFolder().appendingPathComponent(source+"_AFR_"+String(Int(Date().timeIntervalSince1970))+"_"+UUID().uuidString.prefix(6)+".csv")
        var out="source,ecu,rpm,tps_pct,phase,n,mean_afr,sd,target,delta,steady_theoretical_pct,map_kpa,inj_ms,reference_afr,reference_n\n"
        func f(_ v:Double?)->String {v.map{String(format:"%.5f",$0)} ?? ""}
        let phases=["all","steady","opening","closing","uncertain"]
        for r in p.rpm.indices {for col in p.tps.indices {let k=r*p.tps.count+col
            for ph in 0..<5 {let c=phaseCell(k,ph);let target=afrTargets[k] ?? (simActive ? simPreviewTarget:nil)
                var row:[String]=[source,p.ecuCode,f(p.rpm[r]),f(p.tps[col]),phases[ph],String(c.count)]
                row += [f(c.mean),f(c.deviation),f(target),f(simActive ? c.mean.flatMap{a in target.map{a-$0}} : nil)]
                row += [f(ph==1 ? correction(k):nil),f(c.mapCount>0 ? c.mapSum/Double(c.mapCount):nil)]
                row += [f(c.injCount>0 ? c.injSum/Double(c.injCount):nil),f(c.referenceCount>0 ? c.referenceSum/Double(c.referenceCount):nil),String(c.referenceCount)]
                out+=row.joined(separator:",")+"\n"
            }
        }}
        try Data(out.utf8).write(to:u,options:.atomic);return u
    }
    @Published var runActive = false
    @Published var runCount = 0
    @Published var runError = false
    @Published var runFiles: [URL] = []
    private var runHandle: FileHandle?
    private var runKeys:[String] {simActive ? ["rpm","speed_kmh","tps_pct","map_kpa","coolant_c","charging_v","inj_ms","o2_v","trim","afr","lat_c","isc","ign","bar_pct","peak_rpm","engage_rpm","elapsed","trip_km","fuel_pct","fuel_used_l","fuel_l_per_100km","fault_codes","scenario","simulated","valid","test","replay","source_elapsed","source_session"] : ["rpm","speed_kmh","tps_pct","map_kpa","coolant_c","charging_v","inj_ms","o2_v","trim","afr","afr_proxy"]}
    private func runFolder(_ simulation:Bool?=nil) throws -> URL {
        let folder = try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:true).appendingPathComponent((simulation ?? simActive) ? "PhiLinSimRuns":"PhiLinRuns",isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        return folder
    }
    func loadRuns(_ simulation:Bool?=nil) { runFiles = ((try? FileManager.default.contentsOfDirectory(at:runFolder(simulation),includingPropertiesForKeys:nil)) ?? []).filter{$0.pathExtension=="csv"}.sorted{$0.lastPathComponent>$1.lastPathComponent} }
    func startRun() {
        guard telemetryActive, !runActive else{return}; runError=false;runCount=0
        do { let url=try runFolder().appendingPathComponent((simActive ? "SIM_":"run_")+"\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(6)).csv")
            try Data(("unix_ms,"+runKeys.joined(separator:",")+"\n").utf8).write(to:url,options:.atomic)
            runHandle=try FileHandle(forWritingTo:url);try runHandle?.seekToEnd();runActive=true;loadRuns()
        } catch { runError=true;stopRun() }
    }
    func stopRun() {
        let hasAFR = runActive && afrCells.values.contains(where:{$0.count>0})
        try? runHandle?.close();runHandle=nil;runActive=false
        if hasAFR { _ = try? saveAFRReport() }
        loadRuns()
    }
    func appendRun(_ x:[String:Double]) {
        guard runActive, let h=runHandle else{return}; if runCount>=100000 {stopRun();return}
        let fields=runKeys.map{key in x[key].map{String($0)} ?? ""}
        do {try h.write(contentsOf:Data(([String(Int64(Date().timeIntervalSince1970*1000))]+fields).joined(separator:",").appending("\n").utf8));runCount+=1} catch {runError=true;stopRun()}
    }
    func deleteRun(_ url:URL){guard !runActive,runFiles.contains(url) else{return};do{try FileManager.default.removeItem(at:url);loadRuns()}catch{runError=true}}

    private var central: CBCentralManager?
    private var peer: CBPeripheral?
    private var characteristic: CBCharacteristic?
    private var timer: Timer?
    private var lastReply = Date.distantPast
    private var lastSequence: Int?; private var lastSample = Date.distantPast
    private var pending = false; private var enabled = false
    private var retries = 0
    private var attempt = UUID()
    private var hybridEpoch = UUID()
    private var hybridBusy = false
    private func gaugeNetwork() -> Bool {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head)==0 else{return false}
        defer{freeifaddrs(head)}
        var cursor=head
        while let item=cursor {
            let a=item.pointee
            if String(cString:a.ifa_name)=="en0",let addr=a.ifa_addr,addr.pointee.sa_family==UInt8(AF_INET){
                var host=[CChar](repeating:0,count:Int(NI_MAXHOST))
                if getnameinfo(addr,socklen_t(addr.pointee.sa_len),&host,socklen_t(host.count),nil,0,NI_NUMERICHOST)==0,String(cString:host).hasPrefix("192.168.4."){return true}
            }
            cursor=a.ifa_next
        }
        return false
    }
    private func pollHybridGauge(){
        guard state=="gauge",!hybridBusy else{return}
        guard gaugeNetwork() else{values=[:];return}
        hybridBusy=true;let epoch=hybridEpoch
        var req=URLRequest(url:URL(string:"http://192.168.4.1/api/live")!)
        req.timeoutInterval=2;req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with:req){[weak self] data,response,error in
            var result:[String:Double]=[:]
            if error==nil,(response as? HTTPURLResponse)?.statusCode==200,let data=data,data.count<=32768,let obj=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any] {
                result=obj.compactMapValues{($0 as? NSNumber)?.doubleValue}
                normalizeGaugeAFR(&result)
            }
            let snapshot=result
            DispatchQueue.main.async{guard let self=self else{return};self.hybridBusy=false;guard self.state=="gauge",self.hybridEpoch==epoch else{return};self.values=self.gaugeNetwork() ? snapshot : [:];self.afrSamples.append(self.values["afr"]);if self.afrSamples.count>120{self.afrSamples.removeFirst()}}
        }.resume()
    }
    func scan() {
        enabled = true; devices = []; values = [:]; samples = []; verifiedECMID="";afrProfile=nil;clearAFR()
        if central == nil { central = CBCentralManager(delegate:self, queue:nil) }
        else if central?.state == .poweredOn { startScan() }
        else { state = "bluetooth" }
    }
    private func startScan() { guard enabled, peer == nil else { return }; state = "scan"; central?.scanForPeripherals(withServices:[Self.service],options:nil) }
    func choose(_ p: CBPeripheral) { retries=0; connect(p) }
    private func connect(_ p:CBPeripheral) { central?.stopScan(); devices=[]; peer=p;state="connecting";p.delegate=self;central?.connect(p,options:nil);let stamp=UUID();attempt=stamp;DispatchQueue.main.asyncAfter(deadline:.now()+12){[weak self] in guard let self=self,self.enabled,self.attempt==stamp,self.state=="connecting",self.peer?.identifier==p.identifier else{return};self.central?.cancelPeripheralConnection(p)} }
    func stop() { let wasSim=simActive;simTimer?.invalidate();simTimer=nil;simPaused=false;resetMonitorLink();hybridEpoch=UUID();afrSamples=[]; phasePrevious=nil;steadySince=nil; stopRun(); enabled=false; timer?.invalidate(); timer=nil; central?.stopScan(); if let p=peer { central?.cancelPeripheralConnection(p) }; peer=nil; characteristic=nil; pending=false; values=[:]; devices=[]; version="--"; verifiedECMID="";afrProfile=nil;clearAFR();ecmIDChar=nil;state="off"; lastSequence=nil;if wasSim {clearAFR();afrProfile=profileBeforeSim;profileBeforeSim=nil;samples=[];loadRuns()} }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard !simActive else{return}
        if central.state == .poweredOn { startScan() } else { resetMonitorLink();stopRun();values=[:]; state=enabled ? "bluetooth":"off"; timer?.invalidate(); timer=nil; peer=nil; characteristic=nil; pending=false; verifiedECMID="";afrProfile=nil;clearAFR();lastSequence=nil }
    }
    func centralManager(_ central: CBCentralManager,didDiscover peripheral:CBPeripheral,advertisementData:[String:Any],rssi RSSI:NSNumber) {
        guard enabled, peer == nil, (peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? "").hasPrefix("ADV_SEAT") else { return }
        if !devices.contains(where:{$0.identifier==peripheral.identifier}) { devices.append(peripheral) }
    }
    func centralManager(_ central:CBCentralManager,didConnect peripheral:CBPeripheral) { guard enabled, peer?.identifier==peripheral.identifier else { central.cancelPeripheralConnection(peripheral);return }; peripheral.delegate=self; peripheral.discoverServices([Self.service]) }
    func centralManager(_ central:CBCentralManager,didFailToConnect peripheral:CBPeripheral,error:Error?) { lost(peripheral) }
    func centralManager(_ central:CBCentralManager,didDisconnectPeripheral peripheral:CBPeripheral,error:Error?) { lost(peripheral) }
    private func lost(_ p:CBPeripheral) { guard peer?.identifier==p.identifier else { return };afrSamples=[];phasePrevious=nil;steadySince=nil;resetMonitorLink();hybridEpoch=UUID(); stopRun(); timer?.invalidate();timer=nil;characteristic=nil;pending=false;values=[:];version="--";verifiedECMID="";afrProfile=nil;clearAFR();ecmIDChar=nil;lastSequence=nil;peer=nil; if enabled && retries<3 { retries+=1; state="connecting";let stamp=UUID();attempt=stamp;DispatchQueue.main.asyncAfter(deadline:.now()+2){[weak self] in guard let self=self,self.enabled,self.peer==nil,self.attempt==stamp else{return};self.connect(p)} } else if enabled {startScan()} else {state="off"} }
    func peripheral(_ peripheral:CBPeripheral,didDiscoverServices error:Error?) { guard peer?.identifier==peripheral.identifier else{return}; guard error==nil,let service=peripheral.services?.first(where:{$0.uuid==Self.service}) else { state="unsupported";return }; peripheral.discoverCharacteristics([Self.snapshot,Self.monitorUUID,Self.commandUUID,Self.ecmIdentity],for:service) }
    func peripheral(_ peripheral:CBPeripheral,didDiscoverCharacteristicsFor service:CBService,error:Error?) {
        guard peer?.identifier==peripheral.identifier else{return}; guard error==nil,let c=service.characteristics?.first(where:{$0.uuid==Self.snapshot && $0.properties.contains(.read)}) else { state="unsupported";return }
        monitorChar=service.characteristics?.first(where:{$0.uuid==Self.monitorUUID && $0.properties.contains(.notify)});
        commandChar=service.characteristics?.first(where:{$0.uuid==Self.commandUUID});
        ecmIDChar=service.characteristics?.first(where:{$0.uuid==Self.ecmIdentity && $0.properties.contains(.read)});
        verifiedECMID="";afrProfile=nil;clearAFR();lastECMIDCheck = .distantPast;configureMonitor()
        characteristic=c; retries=0; state="waiting"; lastReply=Date();lastSequence=nil;timer?.invalidate()
        timer=Timer.scheduledTimer(withTimeInterval:0.4,repeats:true){[weak self] _ in self?.tick()};tick()
    }
    private func tick() {
        guard let p=peer,let c=characteristic else{return}
        if Date().timeIntervalSince(lastReply)>3 { values=[:];state="waiting";central?.cancelPeripheralConnection(p);return }
        if state != "gauge" && state != "priority" && Date().timeIntervalSince(lastSample)>2 { afrSamples=[];values=[:];state="waiting" };if state=="gauge"{pollHybridGauge()}
        if !pending {
            if let ecm=ecmIDChar, Date().timeIntervalSince(lastECMIDCheck)>=8 {
                lastECMIDCheck=Date();p.readValue(for:ecm)
            } else {pending=true;p.readValue(for:c)}
        }
    }
    func peripheral(_ peripheral:CBPeripheral,didUpdateValueFor characteristic:CBCharacteristic,error:Error?) {
        guard peer?.identifier==peripheral.identifier else{return}
        if characteristic.uuid==Self.monitorUUID {if error==nil,let d=characteristic.value{monitorAppend(d)};return}
        if characteristic.uuid==Self.ecmIdentity {
            if error==nil, let d=characteristic.value,let id=String(data:d,encoding:.ascii)?.uppercased(),
               id.count==10,id.allSatisfy({$0.isHexDigit}) {acceptECMID(id)}
            else {acceptECMID("")}
            return
        }
        guard characteristic.uuid==Self.snapshot else{return};pending=false
        guard error==nil,let d=characteristic.value,d.count==20 else{afrSamples=[];values=[:];state="waiting";return};let a=Array(d);guard a[0]==0xA6 else{afrSamples=[];values=[:];state="unsupported";return}
        lastReply=Date();let seq=Int(a[18])*256+Int(a[19]);let v=Int(a[16])*256+Int(a[17]);version="\(v/100).\(v%100)";monitorVersion=v
        if v>=202 && a[1]&0xC0 != 0 {
            let next=a[1]&0x80 != 0 ? "gauge":"priority"
            if state != next { hybridEpoch=UUID();stopRun();afrSamples=[];samples=[];phasePrevious=nil;steadySince=nil;lastSequence=nil;values=[:];state=next }
            if next=="gauge"{pollHybridGauge()};return
        }
        if state=="gauge" || state=="priority"{hybridEpoch=UUID();lastSequence=nil;lastSample=Date.distantPast;values=[:];state="waiting"}
        guard a[1]&1 != 0 else{afrSamples=[];phasePrevious=nil;steadySince=nil;values=[:];state="waiting";lastSequence=nil;return}
        let newSample = lastSequence != seq
        if newSample { lastSequence=seq;lastSample=Date();samples.append(Double(Int(a[2])*256+Int(a[3])));if samples.count>120{samples.removeFirst()} }
        guard Date().timeIntervalSince(lastSample)<2 else{values=[:];state="waiting";return}
        let rpm=Double(Int(a[2])*256+Int(a[3])),inj=Double(Int(a[10])*256+Int(a[11]))
        var x:[String:Double]=["valid":1,"raw_calibration":1,"rpm":rpm,"speed_kmh":Double(a[4]),"tps_pct":min(100,(Double(a[5])*100/155).rounded()),"isc":Double(a[13])]
        if a[6]<=125{x["map_kpa"]=Double(a[6])};x["coolant_c"]=Double(a[7])-40;x["lat_c"]=Double(a[8])-40
        if a[9]>=60 && a[9]<=180{x["charging_v"]=Double(a[9])/10}
        if rpm>0{x["inj_ms"]=inj/250;if a[1]&2 != 0{x["trim"]=(Double(a[15])/128-1)*100;if a[14]<=51{x["o2_v"]=Double(a[14])*2.5/128}}}
        if let proxy=seatAFRProxy(a[1],rpm,inj,a[14]) {x["afr"]=proxy;x["afr_proxy"]=1;x["afr_verified"]=0}
        values=x;state="live";if newSample { sampleAFR(x); appendRun(x) }
    }
    func label(_ thai:Bool)->String { switch state { case "sim":return thai ? "SIM • รถจำลอง":"SIM • Simulated vehicle";case "scan":return thai ? "เลือกกล่องใต้เบาะ":"Select seat module";case "connecting":return thai ? "กำลังเชื่อมต่อ":"Connecting";case "live":return thai ? "BLE • ECU เชื่อมต่อ":"BLE • ECU live";case "gauge":return gaugeNetwork() ? (thai ? "เกจเป็นหลัก • ผ่าน Wi-Fi":"Gauge priority • Via Wi-Fi") : (thai ? "เกจเป็นหลัก • เชื่อม Wi-Fi PhiLin":"Gauge priority • Join PhiLin Wi-Fi");case "priority":return thai ? "อุปกรณ์อื่นได้รับสิทธิ์ • รอเชื่อมต่อ":"Another device has priority • Waiting";case "waiting":return thai ? "BLE • รอข้อมูล ECU":"BLE • Waiting ECU";case "unsupported":return thai ? "ต้องอัปเดตกล่อง V2.0":"Seat V2.0 required";case "bluetooth":return thai ? "เปิด Bluetooth และอนุญาตสิทธิ์":"Enable Bluetooth and permission";default:return thai ? "ยังไม่เชื่อมต่อ":"Disconnected"} }
}
@main struct PhiLinGPSConnectApp: App {
    @UIApplicationDelegateAdaptor(OrientationDelegate.self) var orientationDelegate
    @State private var dash = 0
    @State private var live: [String: Double] = [:]
    @StateObject private var gps = GPSLink()
    @StateObject private var seat = SeatDirect()
    @State private var direct = false
    @StateObject private var nav = NavLink()
    @AppStorage("thai") private var thai = true
    @AppStorage("appTheme") private var appTheme = "purple"
    @State private var page = 0
    @State private var tuneFocused = false
    func tr(_ th: String, _ en: String) -> String { thai ? th : en }
    private var theme: PhiTheme { phiTheme(appTheme) }
    var accent: Color { theme.primary }
    var accent2: Color { theme.secondary }
    func value(_ v: Double?, _ unit: String, _ digits: Int = 1) -> String {
        guard let v = v, v.isFinite else { return "--" }
        return String(format: "%.*f", digits, v) + unit
    }
    func tile(_ name: String, _ val: String) -> some View {
        VStack(spacing: 8) { Text(name).font(.caption).foregroundColor(accent); Text(val).font(.headline).monospacedDigit() }
            .frame(maxWidth: .infinity, minHeight: 76)
            .background(Color.white.opacity(0.07))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(accent.opacity(0.45), lineWidth: 1))
            .cornerRadius(12)
    }
    func menuCard(_ target: Int, _ name: String, _ detail: String, _ symbol: String, _ color: Color) -> some View {
        Button { if !seat.simActive || ![13,15,16].contains(target) {if target==8 || target==11 {seat.ensureCatalogAFRProfile()}; page = target} } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.title2).foregroundColor(accent).frame(width:32,height:38).background(accent.opacity(0.16)).cornerRadius(12)
                VStack(alignment:.leading,spacing:5) { Text(name).font(.subheadline).foregroundColor(.white); if !detail.isEmpty { Text(detail).font(.caption).foregroundColor(.secondary) } }
                Spacer(); Image(systemName:"chevron.right").foregroundColor(accent.opacity(0.75))
            }.padding(8).frame(minHeight:64).background(Color(red:0.10,green:0.15,blue:0.21)).overlay(RoundedRectangle(cornerRadius: 16).stroke(accent.opacity(0.30), lineWidth: 1)).cornerRadius(16)
        }.buttonStyle(.plain).disabled(seat.simActive && [13,15,16].contains(target))
    }
    // Split the home and general page views to prevent the SwiftUI type-checker
    // from processing every tab inside one monolithic WindowGroup expression.
    @ViewBuilder private func homeMainSection() -> some View {
VStack(alignment:.leading,spacing:8) {
                                HStack { Label(seat.label(thai),systemImage:"antenna.radiowaves.left.and.right").foregroundColor(seat.state=="live" ? .green : accent);Spacer();Button(seat.simActive ? tr("ออก SIM","Exit SIM") : direct ? tr("ตัด BLE","Disconnect BLE") : tr("เชื่อมใต้เบาะ","Connect seat")){if direct {seat.stop();live=[:];direct=false}else{live=[:];direct=true;seat.scan()}} }.padding(10).overlay(RoundedRectangle(cornerRadius:12).stroke(accent.opacity(0.5)))
                                ForEach(seat.devices,id:\.identifier) { device in Button { seat.choose(device) } label: { Text((device.name ?? "ADV_SEAT") + " • " + String(device.identifier.uuidString.suffix(6))) } }
                                if direct && !seat.simActive {
                                    Text("Seat V"+seat.version).font(.caption)
                                    Text(seat.verifiedECMID.isEmpty ? tr("ECM-ID จากรถ: รอข้อมูลยืนยัน","Live ECM-ID: awaiting verified reply") : ("ECM-ID: "+seat.verifiedECMID+" • "+tr("อ่านยืนยันจาก ECU","ECU response validated")))
                                        .font(.caption2).foregroundColor(.orange)
                                    if !seat.verifiedECMID.isEmpty {
                                        Text(seat.liveModelName.isEmpty ? (tr("ยังไม่รู้จักรุ่นรถ","Unknown vehicle")+(seat.livePartCode.isEmpty ? "" : " • "+seat.livePartCode)) : seat.liveModelName+" • "+seat.livePartCode)
                                            .font(.caption2).foregroundColor(.secondary).lineLimit(1)
                                    }
                                }
                                Button { page=17 } label: {Label(tr("โหมดรถจำลอง SIM","Vehicle simulator SIM"),systemImage:"speedometer")}.buttonStyle(.borderedProminent).tint(.orange)
                                if seat.runActive { Text(tr("กำลังบันทึก \(seat.runCount) ตัวอย่าง","Recording \(seat.runCount) samples")).foregroundColor(.red) }
                                HStack { Button { page = 13 } label: { Label(tr("อัปเดตกล่องใต้เบาะ","Seat firmware update"),systemImage:"arrow.down.circle") }.disabled(seat.simActive); Button { page = 14 } label: { Label(tr("บันทึกในโทรศัพท์","Phone recordings"),systemImage:"folder") } }
                            Text(tr("เมนูหลัก","Main menu")).font(.headline).foregroundColor(accent).frame(maxWidth:.infinity,alignment:.leading)
                            LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())], spacing:10) { menuCard(1, tr("นำทาง","Navigation"), "", "location.fill", .cyan); menuCard(4, tr("หน้าปัด","Dashboard"), "", "speedometer", .cyan); menuCard(5, tr("ค่ารถทั้งหมด","Live ECU data"), "", "waveform.path", .green); menuCard(6, tr("กราฟเรียลไทม์","Live graph"), "", "chart.xyaxis.line", .blue); }
                            LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())], spacing:10) { menuCard(7, tr("วัดประสิทธิภาพ","Run history"), "", "timer", .yellow); menuCard(11, tr("ตาราง AFR","AFR table"), "", "tablecells", .green) }
                            Text(tr("จูนและไฟล์","Tuning and files")).foregroundColor(accent).frame(maxWidth:.infinity,alignment:.leading)
                            LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())], spacing:10) { menuCard(8, tr("จูนเรียลไทม์","Real-time Tune"), "", "slider.horizontal.3", .cyan); menuCard(9, tr("คลังรถและไฟล์จูน","ECU Library"), "", "bicycle", .purple); }
                            LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())], spacing:10) { menuCard(2, tr("Smart Gauge","Smart Gauge"), "", "wifi", .green); menuCard(3, tr("ข้อมูล GPS","GPS information"), "", "location.circle", .purple) }
                            LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())], spacing:10) { menuCard(16, tr("Serial Monitor ใต้เบาะ","Seat Serial Monitor"), "", "terminal", .green); menuCard(15, tr("ศูนย์อัปเดต","Update Center"), "", "arrow.up.circle", accent) }
    }
    }
    private func otherPagesContent(l:CLLocation?, speed:Double?, status:String, labels:[String:String]) -> some View {
ScrollView {
                     VStack(spacing: 16) {
                        HStack(spacing: 10) {
                            Text("PhiLinapp "+(Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "1.8.32")).font(.title2.bold()).foregroundColor(accent)
                            Spacer()
                            Menu {
                                ForEach(PhiTheme.allCases) { option in
                                    Button(option.label(thai)) { appTheme = option.rawValue }
                                }
                            } label: {
                                Label(theme.label(thai), systemImage: "paintpalette.fill")
                                    .padding(.horizontal, 10).padding(.vertical, 8)
                                    .background(accent.opacity(0.16))
                                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(accent.opacity(0.45), lineWidth: 1))
                                    .cornerRadius(10)
                            }
                            Button("TH/EN") { thai.toggle() }
                                .padding(.horizontal, 10).padding(.vertical, 8)
                                .background(accent.opacity(0.16))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(accent.opacity(0.45), lineWidth: 1))
                                .cornerRadius(10)
                        }
                        if page == 0 {
                            homeMainSection()
                        } else {
                            Button { page = page == 12 ? 4 : 0 } label: { Label(tr("หน้าหลัก","Home"),systemImage:"chevron.left") }.frame(maxWidth:.infinity,alignment:.leading)
                        }
                        if seat.simActive {Text(seat.simScenario>=6 ? tr("SIM • เล่น Log เดิม • ไม่ใช่ข้อมูลสด","SIM • Recorded replay • Not live ECU"):tr("SIM • ข้อมูลจำลองเท่านั้น • ไม่ใช่รถจริง","SIM • Synthetic data only • Not real ECU")).font(.caption.bold()).foregroundColor(.orange)}
                        if page == 18 { PhoneRunsView(seat:seat,thai:thai,accent:accent,simArchive:true) }
                        if page == 17 {
                            Text(tr("โหมดจำลองรถ ADV160","ADV160 driving simulator")).font(.title2.bold()).foregroundColor(accent)
                            Text(tr("ADV160 • K0WM-TA1 • เล่น Log เดิมหรือจำลอง • บันทึกแยก 2.5 Hz","ADV160 • K0WM-TA1 • Recorded replay or synthetic • Separate 2.5 Hz log")).font(.caption)
                            if seat.simActive {
                                Picker(tr("สถานการณ์","Scenario"),selection:$seat.simScenario){ForEach([6,7,8,0,1,2,3,4,5],id:\.self){n in Text(thai ? ["จำลองอัตโนมัติ","จำลองเดินเบา","จำลองในเมือง","จำลองเร่งสปีด","จำลองความเร็วคงที่","จำลองชะลอ","Log จริง • วิ่ง","Log จริง • เดินเบา 1","Log จริง • เดินเบา 2"][n]:["Synthetic auto","Synthetic idle","Synthetic city","Synthetic acceleration","Synthetic cruise","Synthetic deceleration","Recorded ride","Recorded idle 1","Recorded idle 2"][n]).tag(n)}}.pickerStyle(.menu)
                                HStack {Button(seat.simPaused ? tr("เล่นต่อ","Resume"):tr("พัก","Pause")){seat.simPaused.toggle()}; Button(tr("หยุดและออก SIM","Stop and exit SIM")){seat.stop();direct=false;live=[:]}}.buttonStyle(.bordered)
                                HStack {Button(tr("หน้าปัด","Dashboard")){page=4};Button(tr("ค่ารถทั้งหมด","All values")){page=5};Button(tr("กราฟ","Graphs")){page=6};Button(tr("ไฟล์ SIM","SIM recordings")){page=14}}.buttonStyle(.bordered)
                                Text(tr("บันทึก: ","Recorded: ")+String(seat.runCount));Button(tr("เปิด BIN/XDF ADV160 อัตโนมัติ","Open ADV160 BIN/XDF automatically")){page=8}.buttonStyle(.borderedProminent);Button(tr("ตาราง AFR อัตโนมัติ","Automatic AFR table")){page=11}.buttonStyle(.bordered)
                            } else {Button(tr("เริ่ม SIM + บันทึก","Start SIM + record")){live=[:];direct=true;seat.startSimulation()}.buttonStyle(.borderedProminent);Button(tr("ประวัติ SIM","SIM history")){page=18}}
                        }
                        if page == 2 {
                        Text("Wi-Fi: PhiLin • 192.168.4.1").font(.caption)
                        Text("Wi-Fi password: Luxury610 • App V"+(Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "1.8.32")).font(.caption)
                        Text(labels[status] ?? status).foregroundColor(status == "connected" ? .green : .orange)
                        }
                        if page == 3 {
                        Text(tr("ความเร็วจีพีเอส", "GPS SPEED")).foregroundColor(accent)
                        Text(value(speed, "")).font(.system(size: 72, weight: .bold, design: .rounded)).foregroundColor(.green).monospacedDigit()
                        Text("KM/H")
                        HStack { tile(tr("ความแม่นยำ","Accuracy"), value(l?.horizontalAccuracy," m")); tile(tr("ความสูง","Altitude"), value(l.flatMap { $0.verticalAccuracy >= 0 ? $0.altitude : nil }," m")) }
                        HStack { tile(tr("ทิศทาง","Course"), value(l.flatMap { $0.course >= 0 ? $0.course : nil },"°")); tile(tr("ส่งสำเร็จ","Packets sent"), String(gps.count)) }
                        HStack { tile(tr("ละติจูด","Latitude"), value(l?.coordinate.latitude,"",5)); tile(tr("ลองจิจูด","Longitude"), value(l?.coordinate.longitude,"",5)) }
                        Text(gps.running ? tr("GPS อัตโนมัติ • เปิด","Auto GPS • ON") : tr("GPS อัตโนมัติ • รอ Wi-Fi","Auto GPS • Waiting Wi-Fi")).font(.caption).foregroundColor(accent)
                        }
                        if page == 4 {
                            Text(tr("เลือกรูปแบบหน้าปัด","Select dashboard")).font(.headline)
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3)) {
                                ForEach(0..<5) { i in
                                    Button { dash = i; page = 12 } label: { VStack { NativeDash(index:i, data:direct ? seat.values : live, thai:thai).aspectRatio(1.8, contentMode:.fit); Text(thai ? ["สปอร์ตคลาสสิก","สปอร์ตดิจิทัล","สมรรถนะสนาม","ข้อมูลเครื่องยนต์","โหมดสนาม"][i] : ["Classic Sport","Sport Digital","Track Performance","Engine Monitor","Track Day"][i]).font(.caption) }.padding(6).background(Color.white.opacity(0.08)).cornerRadius(10) }.buttonStyle(.plain)
                                }
                            }
                        }
                        if (page == 5 && !direct) || (page == 7 && !direct) {
                            GaugeWeb(tab: page == 12 ? "dashHome" : page == 5 ? "live" : "history", thai: thai, dash: dash).id("\(page)-\(thai)").frame(height: 720)
                        }
                        if (page == 7 && direct) || page == 14 { PhoneRunsView(seat:seat,thai:thai,accent:accent) }
                        if page == 13 { SeatUpdateHelp(thai:thai,accent:accent,version:seat.version) }
                        if page == 15 { PhiLinUpdateCenter(thai: thai, accent: accent) }
                        if page == 16 { SeatSerialMonitor(seat:seat,thai:thai,accent:accent) }
                        if page == 9 || page == 10 { ECULibraryView(thai: thai, theme: appTheme, onProfile: { p in seat.setAFRProfile(p); page=11 }) }
                        if page == 5 && direct {
                            Text(seat.label(thai)).foregroundColor(accent)
                            Text(seat.simActive && seat.simScenario>=6 ? tr("เล่น Log เดิม • AFR เป็นค่าประมาณ","Recorded replay • AFR is estimated"):tr("AFR* เป็น O2 proxy • ไม่ใช่ AFR ที่วัดจริง","AFR* is an O2 proxy • not measured AFR")).font(.caption)
                            LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())]) { ForEach(seat.simActive ? ["rpm","speed_kmh","tps_pct","map_kpa","coolant_c","charging_v","inj_ms","o2_v","trim","afr","lat_c","isc","ign","bar_pct","peak_rpm","engage_rpm","elapsed","trip_km","fuel_pct","fuel_used_l","fuel_l_per_100km","fault_codes","scenario"] : ["rpm","speed_kmh","tps_pct","map_kpa","coolant_c","charging_v","inj_ms","o2_v","trim","afr"],id:\.self) { k in tile(["rpm":"RPM","speed_kmh":tr("ความเร็ว* (km/h)","Speed* (km/h)"),"tps_pct":"TPS* (%)","map_kpa":"MAP* (kPa)","coolant_c":tr("น้ำหล่อเย็น* (°C)","Coolant* (°C)"),"charging_v":tr("แรงดัน* (V)","Voltage* (V)"),"inj_ms":"INJ* (ms)","o2_v":"O2* (V)","trim":"TRIM* (%)","afr":"AFR*"][k] ?? k, value(seat.values[k],"")) } }
                        }
                        if page == 6 && direct {
                            Text(seat.simActive ? tr("กราฟรอบเครื่อง SIM","SIM RPM graph"):tr("กราฟรอบเครื่อง BLE","BLE RPM graph")).foregroundColor(accent)
                            Canvas { ctx,size in let a=seat.samples;guard a.count>1 else{return};var path=Path();for (i,v) in a.enumerated(){let pt=CGPoint(x:Double(i)*size.width/Double(max(1,a.count-1)),y:size.height*(1-min(v/15000,1)));if i==0{path.move(to:pt)}else{path.addLine(to:pt)}};ctx.stroke(path,with:.color(accent),lineWidth:2) }.frame(height:160)
                            AFRGraphView(seat:seat,thai:thai,accent:accent)
                        }
                        

                        if (page == 6 && !direct) { Text(tr("เตรียมเมนูไว้ • ยังไม่เปิดใช้งาน","Coming soon • Not enabled")).foregroundColor(.secondary) }
                        NavPanel(nav: nav, gps: gps, thai: thai).frame(height: page == 1 ? nil : 0).clipped().opacity(page == 1 ? 1 : 0).allowsHitTesting(page == 1).accessibilityHidden(page != 1)
                        if page == 2 && !gps.detail.isEmpty { Text(thai && gps.status == "retry" ? "ส่งข้อมูลไม่สำเร็จ กำลังลองใหม่" : gps.detail).font(.caption).foregroundColor(.orange) }
                        Text(tr("GPS ส่งไป PhiLin • ระบบแผนที่ใช้บริการออนไลน์", "GPS to PhiLin • Navigation uses online services")).font(.caption).foregroundColor(.secondary)
                    }.padding().padding(.bottom,20)
    }
    }
    var body: some Scene {
        WindowGroup {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let l = gps.location.flatMap { abs($0.timestamp.timeIntervalSince(context.date)) < 5 ? $0 : nil }
                let speed = l == nil ? nil : gps.speedKmh
                let status = gps.status == "connected" && l == nil ? "waiting" : gps.status
                let labels = ["ready":tr("พร้อม","Ready"), "waiting":tr("รอจีพีเอส","Waiting for GPS"), "connected":tr("ส่งข้อมูลสำเร็จ","PhiLin connected"), "stopped":tr("หยุดแล้ว","Stopped"), "denied":tr("เปิดสิทธิ์ตำแหน่งในการตั้งค่า","Enable location in Settings"), "retry":tr("กำลังเชื่อมต่อใหม่","Reconnecting"), "error":tr("ส่งข้อมูลไม่ได้ / GPS ผิดพลาด","Network / GPS error")]
                Group { if page == 12 {
                    NativeDash(index: dash, data: direct ? seat.values : live, thai: thai).overlay(alignment: .topLeading) { Button { page = 4 } label: { Image(systemName: "chevron.left").padding(12) } }.overlay(alignment:.topTrailing) { Button("TH/EN") { thai.toggle() }.font(.caption.bold()).padding(.horizontal,12).padding(.vertical,8).background(Color(red:0.10,green:0.15,blue:0.21)).overlay(RoundedRectangle(cornerRadius:10).stroke(accent.opacity(0.4))).cornerRadius(10).padding(8) }.onLongPressGesture { page = 4 }
                } else if page == 8 || page == 9 || page == 10 {
                     PhiLinTuneStudioWeb(thai:thai,autoADV:seat.simActive,browse:page != 8,theme:appTheme,profileID:seat.afrProfile?.id ?? "",liveCode:seat.livePartCode,liveConnected:direct && !seat.simActive,onPair:{p in seat.setAFRProfile(p)},onFocus:{on in tuneFocused=on},onExit:{tuneFocused=false;page=0},onLanguage:{on in thai=on}).id("tune-\(page)-\(seat.simActive)-\(direct)-\(seat.verifiedECMID)").frame(maxWidth:.infinity,maxHeight:.infinity).ignoresSafeArea(.container,edges:.bottom).statusBar(hidden:true).onDisappear{tuneFocused=false}
                 } else if page == 11 {
                     VStack(spacing:6) {
                         HStack(spacing:12) {
                             Button { page=0 } label: { Label(tr("หน้าหลัก","Home"),systemImage:"chevron.left") }
                             Spacer()
                             Menu { ForEach(PhiTheme.allCases) { option in Button(option.label(thai)) { appTheme=option.rawValue } } }
                                label: { Label(theme.label(thai),systemImage:"paintpalette.fill") }
                             Button("TH/EN") { thai.toggle() }
                         }.font(.caption.bold()).foregroundColor(accent).padding(.horizontal,12).padding(.vertical,7)
                          .background(Color(red:0.10,green:0.15,blue:0.21))
                          .overlay(RoundedRectangle(cornerRadius:12).stroke(accent.opacity(0.28))).cornerRadius(12)
                         AFRLabView(seat:seat,thai:thai,accent:accent,onSearch:{page=9},onHome:{page=0})
                     }.padding(.horizontal,8).padding(.bottom,14)
                 } else { otherPagesContent(l:l,speed:speed,status:status,labels:labels)
                } }.task(id: "\(page)-\(direct)") {
                    guard !direct && (page == 4 || page == 12) else { return }
                    while !Task.isCancelled {
                        do { var req = URLRequest(url: URL(string:"http://192.168.4.1/api/live")!); req.timeoutInterval = 2; req.cachePolicy = .reloadIgnoringLocalCacheData
                            let (bytes, response) = try await URLSession.shared.data(for:req)
                            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                            let obj = try JSONSerialization.jsonObject(with:bytes) as? [String:Any] ?? [:]
                            var values = obj.compactMapValues { ($0 as? NSNumber)?.doubleValue }
                            normalizeGaugeAFR(&values)
                            if !Task.isCancelled { live = values }
                        } catch { if !Task.isCancelled { live = [:] } }
                        try? await Task.sleep(nanoseconds: 400_000_000)
                    }
                }.tint(accent).background(Color(red: 0.03, green: 0.07, blue: 0.12).ignoresSafeArea()).preferredColorScheme(.dark).onAppear { gps.prepareLocation(); gps.autoGPS(); OrientationDelegate.rotate(page == 1) }.onChange(of: page) { p in OrientationDelegate.rotate(p == 1) }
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
        web.scrollView.pinchGestureRecognizer?.isEnabled=false
        config.userContentController.addUserScript(WKUserScript(source:"var m=document.querySelector('meta[name=viewport]');if(!m){m=document.createElement('meta');m.name='viewport';document.head.appendChild(m)}m.content='width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no';document.addEventListener('dblclick',function(e){e.preventDefault()},{passive:false});",injectionTime:.atDocumentEnd,forMainFrameOnly:true))
        web.load(URLRequest(url: URL(string:"http://192.168.4.1/")!, cachePolicy:.reloadIgnoringLocalCacheData))
        return web
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

private struct PhiLinDashMetric {
    let key:String
    let th:String
    let en:String
    func title(_ thai:Bool)->String { thai ? th : en }
    static let all:[PhiLinDashMetric] = [
        .init(key:"rpm",th:"RPM",en:"RPM"),
        .init(key:"speed_kmh",th:"ความเร็ว",en:"SPEED"),
        .init(key:"coolant_c",th:"น้ำหล่อเย็น °C",en:"COOLANT °C"),
        .init(key:"charging_v",th:"โวลต์",en:"VOLT"),
        .init(key:"tps_pct",th:"TPS %",en:"TPS %"),
        .init(key:"afr",th:"AFR",en:"AFR"),
        .init(key:"o2_v",th:"O2 V",en:"O2 V"),
        .init(key:"inj_ms",th:"INJ ms",en:"INJ ms"),
        .init(key:"ign",th:"IGN",en:"IGN"),
        .init(key:"isc",th:"ISC",en:"ISC"),
        .init(key:"trim",th:"TRIM",en:"TRIM"),
        .init(key:"map_kpa",th:"MAP kPa",en:"MAP kPa"),
        .init(key:"bar_pct",th:"BAR %",en:"BAR %"),
        .init(key:"fault_codes",th:"รหัสผิดปกติ",en:"FAULTS"),
        .init(key:"peak_rpm",th:"PEAK RPM",en:"PEAK RPM"),
        .init(key:"engage_rpm",th:"ENGAGE",en:"ENGAGE"),
        .init(key:"bv",th:"BAT V",en:"BAT V"),
        .init(key:"lat_c",th:"อุณหภูมิไอดี",en:"INTAKE °C"),
        .init(key:"elapsed",th:"เวลา s",en:"TIME s"),
        .init(key:"trip_km",th:"ระยะทาง km",en:"TRIP km"),
        .init(key:"fuel_pct",th:"น้ำมัน %",en:"FUEL %")
    ]
}
private struct PhiLinDashSlot:Identifiable { let id:Int }

struct NativeDash: View {
    let index:Int
    let data:[String:Double]
    let thai:Bool
    @State private var selectedKeys:[String]=[]
    @State private var choosing:PhiLinDashSlot?
    private var storageKey:String { "philin_dashboard_slots_v1_\(index)" }
    private var defaults:[String] {
        let all=["rpm","coolant_c","charging_v","tps_pct","isc","trim","inj_ms","o2_v","ign"]
        if index == 3 {return all}
        if index == 0 {return ["coolant_c","charging_v","tps_pct","isc","trim","inj_ms"]}
        if index == 4 {return ["elapsed","charging_v","tps_pct"]}
        return ["coolant_c","charging_v","tps_pct"]
    }
    private var count:Int {defaults.count}
    private func key(_ slot:Int)->String {
        let k=selectedKeys.indices.contains(slot) ? selectedKeys[slot] : defaults[slot]
        return PhiLinDashMetric.all.contains(where:{$0.key==k}) ? k : defaults[slot]
    }
    private func choose(_ newKey:String,slot:Int) {
        guard slot >= 0 && slot < count else {return}
        var next=selectedKeys.count==count ? selectedKeys : defaults
        next[slot]=newKey
        selectedKeys=next
        UserDefaults.standard.set(next,forKey:storageKey)
        choosing=nil
    }
    private func tileRect(_ slot:Int)->CGRect {
        if index == 3 {return CGRect(x:CGFloat(7+(slot%3)*156),y:CGFloat(30+(slot/3)*72),width:150,height:65)}
        if index == 0 {
            let side=slot<3, row=side ? slot : slot-3
            return CGRect(x:side ? 7:363,y:CGFloat(30+row*69),width:110,height:62)
        }
        if index == 1 {return CGRect(x:275,y:CGFloat(30+slot*69),width:195,height:62)}
        return CGRect(x:CGFloat(7+slot*156),y:160,width:150,height:75)
    }
    var body:some View {
        ZStack {
            Canvas { context,size in
                var c=context
                c.scaleBy(x:size.width/480,y:size.height/260)
                c.fill(Path(CGRect(x:0,y:0,width:480,height:260)),with:.color(Color(red:0.025,green:0.045,blue:0.075)))
                let colors:[Color]=[.cyan,.green,.yellow,.orange,.red,.purple]
                func txt(_ s:String,_ x:Double,_ y:Double,_ n:CGFloat,_ color:Color = .white) {
                    c.draw(Text(s).font(.system(size:n,weight:.bold,design:.rounded)).foregroundColor(color),at:CGPoint(x:x,y:y))
                }
                func val(_ k:String)->String {
                    guard data["valid"] == 1 else {return "--"}
                    if k=="afr" && data["raw_calibration"] == 1 && data["afr_proxy"] != 1 {return "--"}
                    guard let v=data[k],v.isFinite else {return "--"}
                    if k=="afr" && (v<=0 || v>30) {return "--"}
                    let digits = ["o2_v"].contains(k) ? 3 : (["afr","charging_v","ign","trim","inj_ms","elapsed","bv","trip_km"].contains(k) ? 1 : 0)
                    return String(format:"%.*f",digits,v)
                }
                func tile(_ slot:Int,_ x:Double,_ y:Double,_ width:Double,_ height:Double) {
                    let r=CGRect(x:x,y:y,width:width,height:height)
                    let metric=key(slot)
                    let caption=metric=="afr" && data["afr_proxy"]==1 ? "AFR* O2" : (PhiLinDashMetric.all.first(where:{$0.key==metric})?.title(thai) ?? metric)
                    c.stroke(Path(roundedRect:r,cornerRadius:7),with:.color(colors[slot%6].opacity(0.70)),lineWidth:1)
                    txt(caption,x+width/2,y+height*0.23,9,colors[slot%6])
                    txt(val(metric),x+width/2,y+height*0.65,19)
                    if metric=="afr" && data["afr_proxy"]==1 {txt(thai ? "ตัวแทนจาก O2":"O2 proxy",x+width/2,y+height*0.89,7,.orange)}
                    if metric=="afr" && val(metric)=="--" {
                        txt(data["valid"] == 1 ? (thai ? "ไม่มี AFR ยืนยัน":"AFR UNVERIFIED") : (thai ? "รอ ECU":"WAIT ECU"),x+width/2,y+height*0.89,7,.orange)
                    }
                }
                let titles=["CLASSIC SPORT","SPORT DIGITAL","TRACK PERFORMANCE","ENGINE MONITOR","TRACK DAY"]
                txt(titles[max(0,min(index,titles.count-1))],240,13,12,.cyan)
                let valid=data["valid"] == 1
                txt(valid ? (data["simulated"] == 1 ? "SIM":(data["test"] == 1 ? "TEST":"LIVE")) : "WAIT ECU",425,13,10,valid ? .green:.orange)
                if index == 3 {
                    for slot in 0..<9 {tile(slot,Double(slot%3)*156+7,Double(slot/3)*72+30,150,65)}
                } else if index < 2 {
                    let cx:Double=index==0 ? 240:155,cy=125.0,rpm=valid ? (data["rpm"] ?? 0) : 0
                    for i in 0..<41 {
                        let angle=Double(i)/40*Double.pi*1.5+Double.pi*0.75
                        var p=Path()
                        p.move(to:CGPoint(x:cx+cos(angle)*88,y:cy+sin(angle)*88))
                        p.addLine(to:CGPoint(x:cx+cos(angle)*73,y:cy+sin(angle)*73))
                        c.stroke(p,with:.color(colors[min(4,i/9)].opacity(Double(i)*250 <= rpm ? 1:0.4)),lineWidth:4)
                    }
                    txt(val("speed_kmh"),cx,cy,44)
                    txt("KM/H",cx,cy+30,12,.cyan)
                    txt(val("rpm")+" RPM",cx,cy+49,14,.green)
                    for slot in 0..<count {let r=tileRect(slot);tile(slot,Double(r.minX),Double(r.minY),Double(r.width),Double(r.height))}
                } else {
                    for i in 0..<40 {
                        c.fill(Path(roundedRect:CGRect(x:10+Double(i)*11.5,y:35,width:9,height:22),cornerRadius:2),
                           with:.color(colors[min(4,i/9)].opacity(Double(i)*250 <= (valid ? (data["rpm"] ?? 0):0) ? 1:0.35)))
                    }
                    txt(val("rpm"),120,105,45)
                    txt("RPM",120,137,13,.orange)
                    txt(val("speed_kmh"),355,105,45)
                    txt("KM/H",355,137,13,.cyan)
                    for slot in 0..<count {let r=tileRect(slot);tile(slot,Double(r.minX),Double(r.minY),Double(r.width),Double(r.height))}
                }
                txt("PhiLinapp",240,251,10,.cyan)
            }
            GeometryReader { geo in
                ForEach(0..<count,id:\.self) { slot in
                    let r=tileRect(slot)
                    Button {choosing=PhiLinDashSlot(id:slot)} label: {
                        Color.clear.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(width:r.width*geo.size.width/480,height:r.height*geo.size.height/260)
                    .position(x:r.midX*geo.size.width/480,y:r.midY*geo.size.height/260)
                    .accessibilityLabel(thai ? "เลือกข้อมูลช่อง \(slot+1)" : "Choose metric for tile \(slot+1)")
                }
            }
            VStack {
                Spacer()
                HStack {
                    Menu {
                        ForEach(0..<count,id:\.self) { slot in
                            Button {
                                choosing=PhiLinDashSlot(id:slot)
                            } label: {
                                let metric=PhiLinDashMetric.all.first(where:{$0.key==key(slot)})?.title(thai) ?? key(slot)
                                Text((thai ? "ช่อง " : "Tile ")+String(slot+1)+" • "+metric)
                            }
                        }
                    } label: {
                        Label(thai ? "ตั้งค่าช่อง" : "Edit tiles",systemImage:"slider.horizontal.3")
                            .font(.system(size:12,weight:.bold))
                            .padding(.horizontal,12).padding(.vertical,8)
                            .background(Color(red:0.10,green:0.15,blue:0.21))
                            .overlay(RoundedRectangle(cornerRadius:10).stroke(Color.green.opacity(0.8)))
                            .cornerRadius(10)
                    }
                    .accessibilityLabel(thai ? "ตั้งค่าช่องแสดงข้อมูล" : "Configure displayed metrics")
                    Spacer()
                }.padding(.horizontal,10).padding(.bottom,10)
            }
        }
        .onAppear {
            let saved=UserDefaults.standard.stringArray(forKey:storageKey) ?? []
            selectedKeys=saved.count==count ? saved : defaults
        }
        .sheet(item:$choosing) { slot in
            NavigationStack {
                List {
                    Section(thai ? "เลือกข้อมูลช่อง \(slot.id+1)" : "Select tile \(slot.id+1) metric") {
                        ForEach(PhiLinDashMetric.all,id:\.key) { m in
                            Button {choose(m.key,slot:slot.id)} label: {
                                HStack {
                                    Text(m.title(thai))
                                    Spacer()
                                    if key(slot.id)==m.key {Image(systemName:"checkmark").foregroundColor(.green)}
                                }
                            }
                        }
                    }
                    Section {
                        Text(thai ? "AFR จะแสดง -- จนกว่าจะมีข้อมูล AFR ที่ตรวจสอบแล้ว ส่วน O2 แสดงแรงดันเซ็นเซอร์ ไม่ใช่ค่า AFR จริง" : "AFR stays -- until verified data exists. O2 voltage is not a measured AFR.")
                            .font(.footnote)
                    }
                }
                .navigationTitle(thai ? "ตั้งค่าช่องแสดงผล" : "Configure gauge tiles")
                .toolbar {ToolbarItem(placement:.navigationBarTrailing) {
                    Button(thai ? "ปิด":"Close") {choosing=nil}
                }}
            }
            .presentationDetents([.medium,.large])
        }
    }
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
    let afrProfiles: [AFRProfile]?
}
private struct ECULibraryView: View {
    let thai: Bool
    let theme: String
    let onProfile: (AFRProfile)->Void
    @State private var models: [ECUModelInfo] = []
    @State private var query = ""
    @State private var exactCode = ""
    @State private var exactResult = ""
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
    var accent: Color { phiTheme(theme).primary }
    var accent2: Color { phiTheme(theme).secondary }
    init(thai: Bool, theme: String, onProfile: @escaping (AFRProfile)->Void) { self.thai = thai; self.theme = theme; self.onProfile=onProfile }
    func tr(_ th: String,_ en: String) -> String { thai ? th : en }
    var favoriteSet: Set<String> { Set(favorites.split(separator: "|").map(String.init)) }
    var visible: [ECUModelInfo] { models.filter { m in
        (family.isEmpty || m.family == family) && (query.trimmingCharacters(in: .whitespaces).isEmpty || (m.id + " " + m.name + " " + m.ecuCode).localizedCaseInsensitiveContains(query.trimmingCharacters(in: .whitespaces))) && (filter == 0 || (filter == 1 && m.hasBin && m.hasXdf) || (filter == 2 && favoriteSet.contains(m.id)) || (filter == 3 && recent == m.id))
    } }
    func matchCode(){
        let code=exactCode.trimmingCharacters(in:.whitespacesAndNewlines).uppercased()
        guard code.range(of:"^[0-9]{5}-[A-Z0-9]{3,5}-[A-Z0-9]{3,5}$",options:.regularExpression) != nil else{exactResult=tr("กรอกรหัสเต็มจากสติกเกอร์","Enter full label code");return}
        let matches=models.filter{$0.ecuCode.uppercased()==code}
        query=code;family="";filter=0;selected=nil
        if matches.count==1,let m=matches.first {recent=m.id;message="";selected=m;exactResult=tr("พบรหัสตรงฐานข้อมูล (ยังไม่ยืนยันจาก ECU)","Catalog code matched (not ECU-verified)")}
        else {exactResult=matches.isEmpty ? tr("ไม่พบรหัสตรง","No exact code match") : tr("พบหลายรายการ • ต้องตรวจสอบเอง","Multiple matches • verify manually")}
    }
    func toggle(_ m: ECUModelInfo) { var set = favoriteSet; if set.contains(m.id) { set.remove(m.id) } else { set.insert(m.id) }; favorites = set.sorted().joined(separator: "|") }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Label(tr("คลังรถและไฟล์จูน","ECU Library"), systemImage: "externaldrive").font(.title2.bold()).foregroundColor(accent); Spacer(); Button { configure.toggle() } label: { Label(tr("ตั้งค่า Cloud","Cloud settings"),systemImage: "cloud") } }
            Text(tr("ออฟไลน์ • ตรวจสอบไฟล์เท่านั้น","Offline catalog • inspection only")).font(.caption).foregroundColor(.secondary)
            HStack { stat(tr("รายการ ECU","ECU entries"),models.count); stat(tr("มี BIN + XDF","Has BIN + XDF"),models.filter{$0.hasBin && $0.hasXdf}.count); stat(tr("ตระกูลรถ","Families"),Set(models.map(\.family)).count) }
            TextField(tr("ค้นหารุ่นรถ / รหัส ECU","Search model / ECU code"),text:$query).textFieldStyle(.roundedBorder)
            HStack { TextField(tr("รหัส ECU จากสติกเกอร์กล่อง","ECU code from label"),text:$exactCode).textFieldStyle(.roundedBorder).textInputAutocapitalization(.characters).autocorrectionDisabled();Button(tr("จับคู่รหัส","Match code")){matchCode()}.buttonStyle(.bordered) }
            Text(tr("ยังอ่านรหัส ECU จริงผ่าน BLE ไม่ได้ • ระบุรหัสจากสติกเกอร์","Live ECU identification unavailable • Enter label code")).font(.caption).foregroundColor(.secondary)
            if !exactResult.isEmpty { Text(exactResult).font(.caption).foregroundColor(.orange) }

            HStack { Picker(tr("ตระกูลรถ","Family"),selection:$family) { Text(tr("ทุกรุ่น","All models")).tag(""); ForEach(Array(Set(models.map(\.family))).sorted(),id:\.self) { Text($0).tag($0) } }; Spacer(); Picker(tr("ตัวกรอง","Filter"),selection:$filter) { Text(tr("ทั้งหมด","All")).tag(0); Text(tr("ครบคู่","Both files")).tag(1); Text(tr("รายการโปรด","Favorites")).tag(2); Text(tr("ล่าสุด","Recent")).tag(3) }.pickerStyle(.menu) }
            Text(tr("พบ \(visible.count) รายการ","\(visible.count) results")).font(.caption).foregroundColor(.secondary)
            if loadFailed { Text(tr("อ่านฐานข้อมูลไม่ได้","Cannot read catalog")).foregroundColor(.orange) }
            else if visible.isEmpty { Text(tr("ไม่พบรายการ","No results")).foregroundColor(.secondary) }
            LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())],spacing:10) { ForEach(visible) { m in
                VStack(alignment:.leading,spacing:8) {
                    HStack { Text(m.id).font(.headline).foregroundColor(accent); Spacer(); Button { toggle(m) } label: { Image(systemName:favoriteSet.contains(m.id) ? "star.fill" : "star").foregroundColor(.yellow) }.buttonStyle(.plain) }
                    VehicleThumb(model: m, primary: accent, secondary: accent2)
                    Text(m.ecuCode).font(.caption).foregroundColor(.secondary)
                    HStack { fileBadge("BIN",m.hasBin); fileBadge("XDF",m.hasXdf) }
                    Button { selected = m; recent = m.id; message = "" } label: { Text(tr("ดู / เลือกไฟล์","View / select files")).frame(maxWidth:.infinity) }.buttonStyle(.borderedProminent).tint(accent)
                }.padding(12).frame(maxWidth:.infinity,alignment:.leading).background(Color.white.opacity(0.055)).overlay(RoundedRectangle(cornerRadius:12).stroke(accent.opacity(0.5))).cornerRadius(12)
            } }
        }.onAppear { if models.isEmpty { do { guard let url = Bundle.main.url(forResource:"ecu_catalog",withExtension:"json") else { throw URLError(.fileDoesNotExist) }; models = try JSONDecoder().decode([ECUModelInfo].self,from:Data(contentsOf:url)) } catch { loadFailed = true } } }
        .sheet(isPresented:$configure) { NavigationStack { Form { TextField("HTTPS API URL",text:$apiBase).textInputAutocapitalization(.never).autocorrectionDisabled(); SecureField(tr("รหัส API (ใช้ในรอบนี้)","API key (this session)"),text:$apiKey); Text(tr("ใช้ URL ของ Render และ PHILIN_API_KEY ของคุณ ไม่ต้องใส่ GitHub Token","Use your Render URL and PHILIN_API_KEY, not your GitHub token.")) }.navigationTitle(tr("ตั้งค่า Cloud","Cloud settings")).toolbar { ToolbarItem(placement:.confirmationAction) { Button(tr("เสร็จ","Done")) { configure = false } } } } }
        .sheet(item:$selected) { m in NavigationStack { List { Section { Text(m.name); Text(m.ecuCode); Text(tr("ยังไม่ยืนยันความเข้ากันได้กับ ECU จริง • ห้ามแฟลช","ECU compatibility not verified • Do not flash")).foregroundColor(.orange) }; Section(tr("ใช้แกนตารางจาก BIN/XDF","Use BIN/XDF table axes")) { if (m.afrProfiles ?? []).isEmpty { Text(tr("ยังไม่รองรับการอ่านแกนคู่นี้","Axes not supported for this pair")) }; ForEach(m.afrProfiles ?? []) { p in Button { selected=nil;onProfile(p) } label: { VStack(alignment:.leading) { Text(tr("ใช้ตาราง AFR","Use AFR table")+" • \(p.rpm.count) × \(p.tps.count)"); Text(p.binName+" / "+p.xdfName).font(.caption);Text(p.mapName).font(.caption2) } }.disabled(busy) } }; Section(tr("ไฟล์ในฐานข้อมูล","Catalog files")) { ForEach(m.files) { f in VStack(alignment:.leading,spacing:6) { Text(f.name).font(.subheadline); Text("\(f.kind.uppercased()) • \(f.size) B").font(.caption); Button(tr("ดาวน์โหลดไฟล์","Download file")) { Task { await download(f) } }.disabled(busy) } } }; if !message.isEmpty { Text(message) }; if busy { ProgressView() } }.navigationTitle(m.id).toolbar { ToolbarItem(placement:.confirmationAction) { Button(tr("ปิด","Close")) { selected = nil }.disabled(busy) } }.tint(accent).interactiveDismissDisabled(busy) } }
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
            message = tr("ดาวน์โหลดสำเร็จ • บันทึกไฟล์แล้ว (ยังไม่ยืนยันความเข้ากันได้กับ ECU)","Download complete • file saved (ECU compatibility unverified)")
        } catch { message = tr("ดาวน์โหลดหรือยืนยันไฟล์ไม่สำเร็จ","Download or verification failed") }
    }
}

private struct PhoneRunsView: View {
    @ObservedObject var seat: SeatDirect
    let thai: Bool
    let accent: Color
    var simArchive:Bool=false
    @State private var remove: URL?
    func tr(_ th:String,_ en:String)->String{thai ? th:en}
    var body: some View {
        VStack(alignment:.leading,spacing:10){
            Text(tr("บันทึกการวิ่งในโทรศัพท์","Phone run recordings")).font(.headline).foregroundColor(accent)
            Text((seat.simActive || simArchive) ? tr("ไฟล์ SIM เท่านั้น • ข้อมูลจำลอง","SIM files only • Synthetic data"):tr("บันทึกเฉพาะเฟรม BLE ใหม่ที่ใช้ได้ • ค่าทดลอง • แอปต้องเปิดอยู่","Fresh valid BLE frames only • Experimental values • Keep app open")).font(.caption)
            HStack { Button(tr("เริ่มบันทึก","Start recording")){seat.startRun()}.disabled(seat.runActive || !seat.telemetryActive || simArchive); Button(tr("หยุดและบันทึก","Stop & save")){seat.stopRun()}.disabled(!seat.runActive); Spacer();Text("\(seat.runCount) "+tr("ตัวอย่าง","samples")) }.buttonStyle(.bordered)
            if seat.runError { Text(tr("บันทึกไฟล์ไม่สำเร็จ","Recording file error")).foregroundColor(.orange) }
            if seat.runFiles.isEmpty { Text(tr("ยังไม่มีไฟล์บันทึก","No recordings")) }
            ForEach(seat.runFiles,id:\.self){url in HStack{Text(url.lastPathComponent).font(.caption);Spacer();ShareLink(item:url){Text(tr("ส่งออก CSV","Export CSV"))}.disabled(seat.runActive);Button(role:.destructive){remove=url}label:{Image(systemName:"trash")}.disabled(seat.runActive)} }
        }.tint(accent).onAppear{seat.loadRuns(simArchive ? true:nil)}.alert(tr("ลบไฟล์นี้?","Delete this file?"),isPresented:Binding(get:{remove != nil},set:{if !$0{remove=nil}})){Button(tr("ลบ","Delete"),role:.destructive){if let url=remove{seat.deleteRun(url);seat.loadRuns(simArchive ? true:nil)};remove=nil};Button(tr("ยกเลิก","Cancel"),role:.cancel){remove=nil}}
    }
}

private struct SeatSerialMonitor: View {
    @ObservedObject var seat:SeatDirect
    let thai:Bool
    let accent:Color
    @State private var confirmID=false
    @State private var copied=false
    @State private var command=""
    @State private var draft=""
    @State private var historyIndex:Int?=nil
    @State private var feedback=""
    @State private var typedId=false
    @State private var followLog=true
    @FocusState private var commandFocused:Bool
    func recall(_ previous:Bool) {
        guard !seat.monitorHistory.isEmpty else{return}
        if previous {
            if historyIndex==nil{draft=command}
            let i=max(0,(historyIndex ?? seat.monitorHistory.count)-1)
            historyIndex=i;command=seat.monitorHistory[i]
        }else if let i=historyIndex {
            if i+1<seat.monitorHistory.count {historyIndex=i+1;command=seat.monitorHistory[i+1]}
            else {historyIndex=nil;command=draft}
        }
    }
    func accepted(_ canonical:String) {seat.rememberMonitorCommand(canonical);command="";historyIndex=nil;draft="";feedback=""}
    func typedSend() {
        commandFocused=false
        let entered=command.split(whereSeparator:{$0.isWhitespace}).joined(separator:" ").lowercased()
        if entered.isEmpty{return}
        if entered=="help" {accepted("help");feedback="help";return}
        if entered=="clear" {seat.clearMonitor();accepted("clear");return}
        let wire:String,canonical:String
        switch entered {
        case "status","d:status":wire="D:STATUS";canonical="status"
        case "system","d:system":wire="D:SYSTEM";canonical="system"
        case "identify parked","d:id:parked":wire="D:ID:PARKED";canonical="identify parked"
        default:feedback="unknown";return
        }
        guard seat.monitorCanCommand else{feedback="unavailable";return}
        if wire=="D:ID:PARKED"{typedId=true;confirmID=true;return}
        seat.monitorCommand(wire);accepted(canonical);feedback="requested"
    }
    func message()->String {
        switch feedback {
        case "help":return tr("คำสั่ง: status • system • identify parked • help • clear","Commands: status • system • identify parked • help • clear")
        case "unknown":return tr("ไม่รองรับคำสั่งนี้ • พิมพ์ help ดูคำสั่ง","Unsupported command • Type help for commands")
        case "unavailable":return tr("ยังส่งไม่ได้ • เชื่อม Seat V2.6 และรอ BLE พร้อม","Cannot send • Connect Seat V2.6 and wait for BLE")
        case "requested":return tr("ขอส่งคำสั่งแล้ว • รอผลใน Log","Command queued • Await log response")
        default:return ""
        }
    }
    func tr(_ th:String,_ en:String)->String{thai ? th:en}
    var body:some View {
        VStack(alignment:.leading,spacing:10){
            Text("Serial Monitor").font(.title2.bold()).foregroundColor(accent)
            Text(seat.label(thai)+" • Seat V"+seat.version).font(.caption)
            Text(seat.monitorReady ? tr("รับ Log ผ่าน Bluetooth แล้ว","Receiving logs over Bluetooth"):tr("เชื่อมใต้เบาะจากหน้าหลักและรอ Log","Connect seat from Home and wait for logs")).foregroundColor(seat.monitorReady ? .green: .orange)
            if seat.monitorIssue {Text(tr("การรับส่ง BLE มีปัญหา • ปิดหน้าแล้วเปิดใหม่","BLE operation failed • Reopen monitor")).foregroundColor(.orange).font(.caption)}
            HStack {
                Button(tr("คัดลอกทั้งหมด","Copy all")){commandFocused=false;UIPasteboard.general.string=seat.monitorLog;copied=true}.disabled(seat.monitorLog.isEmpty)
                ShareLink(item:seat.monitorLog){Text(tr("แชร์ Log","Share log"))}.disabled(seat.monitorLog.isEmpty)
                Button(tr("ล้าง","Clear")){seat.clearMonitor();copied=false}
                Button(followLog ? tr("พักเลื่อน","Pause scroll"):tr("ตาม Log","Follow log")){commandFocused=false;followLog.toggle()}
                Spacer()
            }.buttonStyle(.bordered)
            if copied {Text(tr("คัดลอก Log แล้ว","Log copied")).font(.caption)}
            ScrollViewReader { reader in
                ScrollView { VStack(alignment:.leading){Text(verbatim:seat.monitorLog.isEmpty ? tr("รอข้อความจากใต้เบาะ…","Waiting for seat messages…"):seat.monitorLog).font(.system(size:12,design:.monospaced)).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading);Color.clear.frame(height:1).id("logEnd")} }
                .frame(height:206).padding(8).background(Color.black.opacity(0.4)).cornerRadius(10)
                .simultaneousGesture(TapGesture().onEnded{commandFocused=false})
                .simultaneousGesture(DragGesture(minimumDistance:12).onChanged{_ in commandFocused=false;followLog=false})
                .onChange(of:seat.monitorLog){_ in if followLog && !commandFocused {reader.scrollTo("logEnd",anchor:.bottom)}}
                .onChange(of:followLog){enabled in if enabled {reader.scrollTo("logEnd",anchor:.bottom)}}
                .onAppear{if followLog {reader.scrollTo("logEnd",anchor:.bottom)}}
            }
            HStack(spacing:6) {
                Button{recall(true)}label:{Image(systemName:"chevron.up")}.accessibilityLabel(tr("คำสั่งก่อนหน้า","Previous command")).disabled(seat.monitorHistory.isEmpty || historyIndex==0)
                Button{recall(false)}label:{Image(systemName:"chevron.down")}.accessibilityLabel(tr("คำสั่งถัดไป","Next command")).disabled(historyIndex==nil)
                TextField(tr("พิมพ์คำสั่ง เช่น status","Type a command, e.g. status"),text:$command)
                    .font(.system(size:14,design:.monospaced)).textFieldStyle(.roundedBorder).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.asciiCapable).focused($commandFocused).submitLabel(.send).onSubmit{typedSend()}
                Button(tr("ส่ง","Send")){typedSend()}.disabled(command.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                Button{commandFocused=false}label:{Image(systemName:"keyboard.chevron.compact.down")}.accessibilityLabel(tr("ซ่อนแป้นพิมพ์","Hide keyboard"))
            }.buttonStyle(.bordered)
            Text("status  •  system  •  identify parked  •  help  •  clear").font(.caption.monospaced())
            if !feedback.isEmpty{Text(message()).font(.caption).foregroundColor(feedback=="unknown" || feedback=="unavailable" ? .orange : accent)}
            if seat.monitorVersion>=206 {
                HStack { Button(tr("สถานะ","Status")){seat.monitorCommand("D:STATUS")};Button(tr("ข้อมูลระบบ","System")){seat.monitorCommand("D:SYSTEM")};Button(tr("ทดสอบอ่าน ECU","Test ECU ID")){typedId=false;confirmID=true} }.buttonStyle(.bordered).disabled(!seat.monitorCanCommand)
                Text(tr("อ่านอย่างเดียว • จอดรถ ดับเครื่อง ปิดเกจก่อนทดสอบ","Read-only • Park, engine off, turn gauge off before test")).font(.caption).foregroundColor(.orange)
            } else {
                Text(tr("V2.5 รับ Log ได้ • คำสั่งทดสอบต้องใช้ Seat V2.6","V2.5 supports logs • Test commands require Seat V2.6")).font(.caption)
            }
        }.onAppear{seat.openMonitor()}.onDisappear{commandFocused=false;seat.closeMonitor()}
        .alert(tr("ยืนยันว่ารถจอดและดับเครื่องแล้ว","Confirm vehicle is parked and engine off"),isPresented:$confirmID){
            Button(tr("ทดสอบอ่าน","Read test")){if seat.monitorCanCommand{seat.monitorCommand("D:ID:PARKED");if typedId{accepted("identify parked");feedback="requested"}}else{feedback="unavailable"};typedId=false}
            Button(tr("ยกเลิก","Cancel"),role:.cancel){typedId=false}
        } message:{ Text(tr("จะพักการอ่าน K-Line ชั่วคราว ไม่เขียน ECU","Temporarily pauses K-Line telemetry. No ECU write.")) }
    }
}

/* Store this device's Seat OTA password only after authenticating with the Seat.
   Do not ship the OTA secret in the app, and never disable Seat HTTP auth. */
private enum SeatOTACredential {
    private static let query:[String:Any]=[
        kSecClass as String:kSecClassGenericPassword,
        kSecAttrService as String:"PhiLin.Seat.OTA",
        kSecAttrAccount as String:"admin"
    ]
    static func load()->String? {
        var q=query
        q[kSecReturnData as String]=true
        q[kSecMatchLimit as String]=kSecMatchLimitOne
        var item:CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary,&item)==errSecSuccess,
              let data=item as? Data else{return nil}
        let str=String(data:data,encoding:.utf8)
        return str?.isEmpty==false ? str : nil
    }
    @discardableResult static func save(_ password:String)->Bool {
        guard !password.isEmpty else{return false}
        let data=Data(password.utf8)
        let attrs:[String:Any]=[
            kSecValueData as String:data,
            kSecAttrAccessible as String:kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let status=SecItemUpdate(query as CFDictionary,attrs as CFDictionary)
        if status==errSecItemNotFound {
            return SecItemAdd(query.merging(attrs){_,v in v} as CFDictionary,nil)==errSecSuccess
        }
        return status==errSecSuccess
    }
    static func clear(){SecItemDelete(query as CFDictionary)}
}

private final class SeatNativeOTA:NSObject,ObservableObject,URLSessionTaskDelegate {
    @Published var busy=false
    @Published var progress:Double=0
    @Published var name=""
    @Published var version=0
    @Published var digest=""
    @Published var state="idle"
    @Published var httpCode=0
    @Published var reply=""
    @Published var needsPassword=false
    private var image:Data?
    private var session:URLSession?
    static let maxBytes=1966080
    private static func validated(_ data:Data)->Int? {
        let b=Array(data)
        guard b.count>=1024,b.count<=maxBytes,b[0]==0xe9,b[12]==0,b[13]==0,b[23]==1,b[1]>0,b[1]<=16 else{return nil}
        var cursor=24,checksum:UInt8=0xef
        for _ in 0..<Int(b[1]) {
            guard cursor<=b.count-8 else{return nil}
            let len=Int(b[cursor+4]) | (Int(b[cursor+5])<<8) | (Int(b[cursor+6])<<16) | (Int(b[cursor+7])<<24)
            cursor+=8
            guard len>=0,len<=b.count-cursor else{return nil}
            for i in cursor..<cursor+len{checksum ^= b[i]}
            cursor+=len
        }
        let end=((cursor+16)/16)*16
        guard end>0,end+32==b.count,b[end-1]==checksum,Array(SHA256.hash(data:data.prefix(end)))==Array(b[end..<end+32]) else{return nil}
        let prefix=Data("PHILIN_SEAT_CODE=".utf8)
        var pos=0, versions=Set<Int>()
        while pos<data.count,let r=data.range(of:prefix,options:[],in:pos..<data.count) {
            pos=r.upperBound
            if pos+6<=b.count,b[pos+5]==59,b[pos..<pos+5].allSatisfy({$0>=48 && $0<=57}),let v=Int(String(decoding:b[pos..<pos+5],as:UTF8.self)),v>=201 {versions.insert(v)}
        }
        return versions.count==1 ? versions.first:nil
    }
    func select(_ url:URL) {
        guard !busy else{return}
        image=nil;name="";version=0;digest="";httpCode=0;reply="";progress=0
        let scoped=url.startAccessingSecurityScopedResource();defer{if scoped{url.stopAccessingSecurityScopedResource()}}
        do {
            let h=try FileHandle(forReadingFrom:url);defer{try? h.close()}
            let data=try h.read(upToCount:Self.maxBytes+1) ?? Data()
            guard let v=Self.validated(data) else{state="invalid";return}
            image=data;name=url.lastPathComponent;version=v;digest=SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined();state="ready"
        } catch {state="invalid"}
    }
    func fileError(){if !busy{state="invalid"}}
    func start(_ password:String){
        guard !busy,let img=image,version>=201,!password.isEmpty else{return}
        busy=true;progress=0;state="checking";httpCode=0;reply=""
        let configuration=URLSessionConfiguration.ephemeral
        configuration.allowsCellularAccess=false;configuration.timeoutIntervalForRequest=180;configuration.timeoutIntervalForResource=240;configuration.urlCache=nil;configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session=URLSession(configuration:configuration,delegate:self,delegateQueue:nil);self.session=session
        let auth="Basic "+Data(("admin:"+password).utf8).base64EncodedString()
        var req=URLRequest(url:URL(string:"http://192.168.4.1/seat-update")!);req.setValue(auth,forHTTPHeaderField:"Authorization")
        session.dataTask(with:req){[weak self] data,response,error in
            guard let self=self else{return}
            guard error==nil,let result=response as? HTTPURLResponse else{self.finish("network",0,"");return}
            guard result.statusCode==200 else{
                if result.statusCode==401 || result.statusCode==403 {
                    SeatOTACredential.clear()
                    DispatchQueue.main.async{self.needsPassword=true}
                }
                self.finish("preflightHTTP",result.statusCode,"");return
            }
            guard let data=data,data.count<=65536,let page=String(data:data,encoding:.utf8),page.contains("PhiLin Seat OTA"),page.contains("ADV_SEAT V") else{self.finish("wrongTarget",result.statusCode,"");return}
            // The password is proven only after a successful authenticated preflight.
            SeatOTACredential.save(password)
            let boundary="PhiLin-"+UUID().uuidString
            let prefix=Data(("--"+boundary+"\r\nContent-Disposition: form-data; name=\"firmware\"; filename=\"seat.bin\"\r\nContent-Type: application/octet-stream\r\n\r\n").utf8)
            let suffix=Data(("\r\n--"+boundary+"--\r\n").utf8)
            var body=prefix;body.append(img);body.append(suffix)
            var upload=URLRequest(url:URL(string:"http://192.168.4.1/update")!)
            upload.httpMethod="POST";upload.setValue(auth,forHTTPHeaderField:"Authorization");upload.setValue("seat-update",forHTTPHeaderField:"X-PhiLin-OTA")
            upload.setValue("multipart/form-data; boundary="+boundary,forHTTPHeaderField:"Content-Type");upload.setValue(String(body.count),forHTTPHeaderField:"Content-Length")
            DispatchQueue.main.async{self.state="uploading"}
            session.uploadTask(with:upload,from:body){[weak self] d,r,e in
                guard let self=self else{return}
                guard e==nil,let response=r as? HTTPURLResponse else{self.finish("uncertain",0,"");return}
                let raw=String(decoding:(d ?? Data()).prefix(64),as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)
                let safe=["OK","FAILED","DENIED"].contains(raw) ? raw:""
                self.finish(response.statusCode==200 && raw=="OK" ? "success":"uploadHTTP",response.statusCode,safe)
            }.resume()
        }.resume()
    }
    private func finish(_ state:String,_ code:Int,_ reply:String){
        DispatchQueue.main.async{self.state=state;self.httpCode=code;self.reply=reply;self.busy=false;self.session?.finishTasksAndInvalidate();self.session=nil}
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping (URLRequest?)->Void){completionHandler(nil)}
    func urlSession(_ session:URLSession,task:URLSessionTask,didSendBodyData bytesSent:Int64,totalBytesSent:Int64,totalBytesExpectedToSend:Int64){if totalBytesExpectedToSend>0{DispatchQueue.main.async{self.progress=min(1,Double(totalBytesSent)/Double(totalBytesExpectedToSend))}}}
}
private struct SeatNativeOTAPanel:View {
    @StateObject private var ota=SeatNativeOTA()
    let thai:Bool;let accent:Color
    @State private var choose=false
    @State private var confirm=false
    @State private var password=""
    @State private var hasSavedPassword=SeatOTACredential.load() != nil
    func tr(_ th:String,_ en:String)->String{thai ? th:en}
    func msg()->String{
        switch ota.state {
        case "invalid":return tr("ไฟล์ไม่ผ่านการตรวจ ESP32 Seat / checksum","Invalid ESP32 Seat image / checksum")
        case "ready":return tr("ตรวจไฟล์ผ่าน • พร้อมส่ง","Image verified • Ready")
        case "checking":return tr("ตรวจว่าเป็นหน้า OTA ใต้เบาะ…","Checking seat OTA endpoint…")
        case "wrongTarget":return tr("ไม่ใช่หน้า PhiLin Seat OTA • หยุดส่ง","Not PhiLin Seat OTA • Upload stopped")
        case "network":return tr("เชื่อมเว็บไม่ได้ • ตรวจ Wi-Fi และสิทธิ์เครือข่ายในเครื่อง","Cannot connect • Check Wi-Fi and local-network permission")
        case "preflightHTTP":return tr("ตรวจหน้า OTA ไม่ผ่าน","OTA preflight failed")+" • HTTP "+String(ota.httpCode)
        case "uploading":return tr("กำลังส่ง/รอกล่องตรวจไฟล์ • ห้ามตัดไฟ","Uploading / awaiting verification • Do not cut power")
        case "uploadHTTP":return tr("กล่องปฏิเสธไฟล์","Seat rejected upload")+" • HTTP "+String(ota.httpCode)+" "+ota.reply
        case "success":return tr("กล่องตอบ OK • รอรีบูตแล้วเชื่อม BLE ตรวจเวอร์ชัน","Seat returned OK • Wait for reboot and verify BLE version")
        case "uncertain":return tr("การเชื่อมต่อขาด • ห้ามส่งซ้ำจนกว่าจะตรวจเวอร์ชัน","Connection interrupted • Check version before retrying")
        default:return ""
        }
    }
    var body:some View{
        VStack(alignment:.leading,spacing:10){
            Text(tr("อัปเดตโดยตรงจากแอป","Direct update from app")).font(.headline).foregroundColor(accent)
            Text(tr("เชื่อม Wi-Fi PhiLin-SEAT-UPDATE ก่อน • แสดงรหัส HTTP เมื่อเกิดข้อผิดพลาด","Join PhiLin-SEAT-UPDATE Wi-Fi first • Shows HTTP response on failure")).font(.caption)
            Button(tr("เลือกไฟล์เฟิร์มแวร์ .bin","Select firmware .bin")){choose=true}.disabled(ota.busy).buttonStyle(.bordered)
            if !ota.name.isEmpty {Text(ota.name+" • V"+String(ota.version/100)+"."+String(ota.version%100)).font(.caption);Text("SHA-256: "+ota.digest).font(.system(size:10,design:.monospaced)).textSelection(.enabled)}
            if hasSavedPassword {
                HStack(spacing:8) {
                    Label(tr("จำรหัส OTA ไว้ในเครื่องแล้ว","OTA password saved on this device"),systemImage:"lock.shield.fill")
                        .font(.caption).foregroundColor(.green)
                    Spacer()
                    Button(tr("เปลี่ยนรหัส","Change password")){
                        SeatOTACredential.clear()
                        password=""
                        hasSavedPassword=false
                    }.font(.caption).disabled(ota.busy)
                }
            } else {
                SecureField(tr("ใส่รหัส OTA ครั้งแรก","Enter OTA password once"),text:$password)
                    .textFieldStyle(.roundedBorder).textInputAutocapitalization(.never)
                    .autocorrectionDisabled().disabled(ota.busy)
                Text(tr("หลังยืนยันสำเร็จ แอปจะจำรหัสไว้อย่างปลอดภัย","After successful authentication, the app remembers this password securely"))
                    .font(.caption2).foregroundColor(.secondary)
            }
            Button(tr("ส่งเฟิร์มแวร์","Upload firmware")){confirm=true}
                .buttonStyle(.borderedProminent)
                .disabled(ota.busy || ota.version==0 || (!hasSavedPassword && password.isEmpty) || ota.state=="success" || ota.state=="uncertain")
            if ota.busy{ProgressView(value:ota.progress);Text(String(Int(ota.progress*100))+"%").font(.caption)}
            Text(msg()).font(.caption).foregroundColor(ota.state=="success" || ota.state=="ready" ? .green: .orange).textSelection(.enabled)
        }.padding(10).overlay(RoundedRectangle(cornerRadius:12).stroke(accent.opacity(0.5)))
        .fileImporter(isPresented:$choose,allowedContentTypes:[.data]){r in switch r{case .success(let url):ota.select(url);case .failure:ota.fileError()}}
        .onChange(of:ota.needsPassword){need in
            if need {hasSavedPassword=false;password=""}
        }
        .onChange(of:ota.state){status in
            if status=="uploading" || status=="success" {
                hasSavedPassword=SeatOTACredential.load() != nil
            }
        }
        .alert(tr("ยืนยันเฟิร์มแวร์ใต้เบาะ","Confirm seat firmware"),isPresented:$confirm){
            Button(tr("อัปเดต","Update")){
                let entered=hasSavedPassword ? (SeatOTACredential.load() ?? "") : password
                ota.start(entered)
                password=""
            }
            Button(tr("ยกเลิก","Cancel"),role:.cancel){}
        } message:{Text(tr("ดับเครื่อง เปิดไฟเลี้ยงคงที่ และอยู่ในหน้า OTA ใต้เบาะ • ห้ามตัดไฟขณะส่ง","Engine off, stable power, seat OTA mode • Do not cut power during upload"))}
    }
}

private struct SeatUpdateHelp: View {
    let thai:Bool;let accent:Color;let version:String
    func tr(_ th:String,_ en:String)->String{thai ? th:en}
    var body:some View{VStack(alignment:.leading,spacing:12){
        Text(tr("อัปเดตเฟิร์มแวร์ใต้เบาะ","Seat firmware update")).font(.headline).foregroundColor(accent)
        Text("Seat V"+version)
        Text(tr("ดับเครื่อง รักษาไฟเลี้ยงให้คงที่ และใช้ไฟล์ .bin ของ ESP32 ใต้เบาะเท่านั้น","Engine off, stable power; use only the ESP32 seat application .bin."))
        Text(tr("กด BOOT ของบอร์ดใต้เบาะค้าง 3 วินาทีขณะบอร์ดทำงาน จากนั้นเชื่อม Wi-Fi PhiLin-SEAT-UPDATE ในการตั้งค่าโทรศัพท์","Hold seat BOOT for 3 seconds while running, then join PhiLin-SEAT-UPDATE in phone Wi-Fi settings."))
        Link(tr("เปิดหน้าอัปเดตใต้เบาะ","Open seat updater"),destination:URL(string:"http://192.168.4.1/seat-update")!).buttonStyle(.bordered)
        Text(tr("รองรับ V2.1 ขึ้นไป • หน้าอัปเดตเปิดในเบราว์เซอร์ • ใช้รหัส OTA เดิม","V2.1+ • Opens in browser • Use existing OTA credentials")).font(.caption)
        Text(tr("หลังบอร์ดเริ่มใหม่ ให้เชื่อม BLE แล้วตรวจเวอร์ชันอีกครั้ง","Reconnect BLE after reboot and verify firmware version.")).font(.caption)
        SeatNativeOTAPanel(thai:thai,accent:accent)
    }.tint(accent)}
}

private struct AFRGraphView: View {
    @ObservedObject var seat: SeatDirect
    let thai: Bool; let accent: Color
    var body: some View {
        VStack(alignment:.leading) {
            Text(thai ? "กราฟ AFR* • O2 proxy / SIM • 120 จุด" : "AFR* • O2 proxy / SIM • last 120 points").foregroundColor(accent)
            Text(seat.values["afr"].map{String(format:"%.2f",$0)} ?? "--").font(.title2.monospacedDigit())
            Canvas { ctx,size in
                let a=seat.afrSamples; let w=max(1,size.width-42); let h=max(1,size.height-12)
                for n in [10,12,14,16,18,20] { let y=6+h*(20-Double(n))/10;var p=Path();p.move(to:CGPoint(x:36,y:y));p.addLine(to:CGPoint(x:36+w,y:y));ctx.stroke(p,with:.color(.gray.opacity(0.3)),lineWidth:1);ctx.draw(Text("\(n)").font(.caption2).foregroundColor(.secondary),at:CGPoint(x:18,y:y)) }
                var path=Path();var active=false
                for (i,v) in a.enumerated(){guard let v=v else{active=false;continue};let point=CGPoint(x:36+w*Double(i)/119,y:6+h*(20-min(20,max(10,v)))/10);if active{path.addLine(to:point)}else{path.move(to:point)};active=true}
                ctx.stroke(path,with:.color(accent),lineWidth:2)
            }.frame(height:160)
            Text(thai ? "ช่องว่าง = รอเฟรมใหม่ • O2 proxy ไม่ใช่ AFR ที่วัด" : "Gaps = waiting for data • O2 proxy is not measured AFR").font(.caption)
        }
    }
}
private struct AFRGestureSurface:UIViewRepresentable {
    var onPan:(CGPoint,UIGestureRecognizer.State)->Void
    var onTap:(CGPoint)->Void
    var onPinch:(Double,UIGestureRecognizer.State)->Void
    var selecting:Bool
    class Coordinator:NSObject,UIGestureRecognizerDelegate {
        var parent:AFRGestureSurface
        init(_ parent:AFRGestureSurface){self.parent=parent}
        @objc func pan(_ g:UIPanGestureRecognizer){guard let view=g.view else{return};let q=g.location(in:view),d=g.translation(in:view);parent.onPan(parent.selecting ? (g.state == .began ? CGPoint(x:q.x-d.x,y:q.y-d.y):q):d,g.state)}
        @objc func tap(_ g:UITapGestureRecognizer){if let view=g.view{parent.onTap(g.location(in:view))}}
        @objc func pinch(_ g:UIPinchGestureRecognizer){parent.onPinch(Double(g.scale),g.state)}
        func gestureRecognizer(_ gestureRecognizer:UIGestureRecognizer,shouldRecognizeSimultaneouslyWith otherGestureRecognizer:UIGestureRecognizer)->Bool {true}
    }
    func makeCoordinator()->Coordinator{Coordinator(self)}
    func makeUIView(context:Context)->UIView{
        let v=UIView();v.backgroundColor = .clear;v.isMultipleTouchEnabled=true
        let pan=UIPanGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.pan(_:)));pan.maximumNumberOfTouches=1;pan.delegate=context.coordinator
        let pinch=UIPinchGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.pinch(_:)));pinch.delegate=context.coordinator
        let tap=UITapGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.tap(_:)));tap.require(toFail:pan);tap.require(toFail:pinch)
        v.addGestureRecognizer(pan);v.addGestureRecognizer(pinch);v.addGestureRecognizer(tap);return v
    }
    func updateUIView(_ uiView:UIView,context:Context){context.coordinator.parent=self}
}
private struct AFRLabView: View {
    @ObservedObject var seat: SeatDirect
    let thai: Bool; let accent: Color
    let onSearch:()->Void
    let onHome:()->Void
    @State private var full=false
    @State private var advanced=false
    @State private var editOpen=false
    @State private var rangeKeys:Set<Int>=[]
    @State private var pinchBase:Double?=nil
    @State private var rangeBase:Set<Int>=[]
    @State private var rangeStart:Int?=nil
    @State private var reference=""
    @State private var phaseFilter=0
    @State private var mapTab=0
    @State private var mapChoice=0
    @State private var mode=0
    @State private var zoom=1.0
    @State private var fit=false
    @State private var offset=CGSize.zero
    @State private var dragStart:CGSize? = nil
    @State private var code=""
    @State private var matchMessage=""
    @State private var matchedOnly=false

    @State private var profiles:[AFRProfile]=[]
    @State private var reset=false
    @State private var reportList:[URL]=[]
    @State private var reportOpen=false
    @State private var reportText=""
    @State private var reportStatus=""
    @State private var previewInput=""
    @FocusState private var previewFocus:Bool
    func tr(_ th:String,_ en:String)->String{thai ? th:en}
    @State private var selectedKey: Int? = nil
    @State private var targetInput = ""
    @State private var targetError = false
    @FocusState private var targetFocused: Bool
    func number(_ v: Double?) -> String { v.map { String(format:"%.2f",$0) } ?? "--" }
    func binLabel(_ key:Int) -> String { seat.afrProfile?.label(key) ?? "--" }
    func choose(_ key:Int) { selectedKey=key;targetInput=seat.afrTargets[key].map{String(format:"%.2f",$0)} ?? "";targetError=false }
    func saveTarget(_ key:Int) {
        let raw=targetInput.trimmingCharacters(in:.whitespacesAndNewlines).replacingOccurrences(of:",",with:".")
        guard let v=Double(raw),v.isFinite,(8...25).contains(v) else{targetError=true;return}
        for k in (rangeKeys.isEmpty ? Set([key]):rangeKeys) {seat.afrTargets[k]=v};targetError=false;targetFocused=false
    }
    func cellView(_ key:Int)->some View {
        let c=seat.phaseCell(key,phaseFilter)
        let active = seat.telemetryActive && seat.values["rpm"].flatMap { rpm in seat.values["tps_pct"].flatMap { seat.afrProfile?.bin(rpm,$0) } } == key
        return Button { choose(key) } label: {
            VStack(spacing:3) {
                Text(number(c.mean)).font(.system(size:19,weight:.bold,design:.rounded)).monospacedDigit().foregroundColor(.white)
                Text(seat.simActive ? "SIM" : afrHint(c,seat.afrTargets[key],thai)).font(.caption2).foregroundColor(.yellow).lineLimit(2).multilineTextAlignment(.center)
                Text(tr("\(c.count) เฟรม","\(c.count) frames")).font(.caption2).foregroundColor(.secondary)
            }.frame(width:96,height:58).background(active ? accent.opacity(0.20) : Color.white.opacity(0.055)).overlay(RoundedRectangle(cornerRadius:6).stroke(accent.opacity((active || selectedKey==key) ? 1:0.35),lineWidth:(active || selectedKey==key) ? 2:1))
        }.buttonStyle(.plain)
    }
    @ViewBuilder func detail(_ key:Int)->some View {
        let c=seat.phaseCell(key,phaseFilter)
        let target=seat.afrTargets[key]
        VStack(alignment:.leading,spacing:8) {
            Text(tr("วิเคราะห์ช่องที่เลือก","Selected cell analysis")).font(.headline).foregroundColor(accent)
            Text(binLabel(key)).font(.subheadline)
            Text(tr("AFR* เฉลี่ย (O2 proxy / SIM): ","Mean AFR* (O2 proxy / SIM): ")+number(c.mean)+"  |  "+tr("เฟรม: ","Frames: ")+String(c.count)).monospacedDigit()
            Text(tr("เป้าหมาย: ","Target: ")+number(target)+"  |  Δ "+number(seat.simActive ? c.mean.flatMap{m in target.map{m-$0}} : nil)).monospacedDigit()
            HStack { TextField(tr("ตั้ง AFR เป้าหมายช่องนี้","Set cell AFR target"),text:$targetInput).keyboardType(.decimalPad).textFieldStyle(.roundedBorder).focused($targetFocused);Button(tr("บันทึก","Save")){saveTarget(key)}.buttonStyle(.bordered);Button(tr("ล้าง","Clear")){for k in (rangeKeys.isEmpty ? Set([key]):rangeKeys) {seat.afrTargets.removeValue(forKey:k)};targetInput="";targetError=false;targetFocused=false}.buttonStyle(.bordered) }
            if targetError {Text(tr("กรอกตัวเลข 8–25 (ช่วงรับค่า ไม่ใช่ช่วงแนะนำ)","Enter 8–25 (input range, not a recommendation)")).font(.caption).foregroundColor(.yellow)}
            let steady=seat.phaseCell(key,1)
            Text(tr("ช่วงนิ่ง: ","Steady: ")+String(steady.count)+tr(" เฟรม • SD "," frames • SD ")+number(steady.deviation)).font(.caption)
            Text(tr("น้ำมันทางทฤษฎี (ช่วงนิ่ง): ","Theoretical fuel (steady): ")+(seat.correction(key).map{String(format:"%+.2f%%",$0)} ?? tr("ข้อมูลไม่พอ","Insufficient data"))).foregroundColor(.yellow)
            Text(tr("สมมติอากาศคงที่ • ไม่ใช่ค่าจูนจริง • AFR/TPS ยังประมาณ","Assumes constant air • not a tuning value • AFR/TPS estimated")).font(.caption)
            Text(tr("น้ำมัน: ","Fuel: ")+(seat.simActive ? "SIM" : afrHint(steady,target,thai))).foregroundColor(.yellow)
            Text(tr("อากาศ: ตรวจ MAP/TPS • ไม่สั่งเพิ่มหรือลด","Air: check MAP/TPS • no adjustment direction")).foregroundColor(.yellow)
            Text("MAP*: "+number(c.mapCount>0 ? c.mapSum/Double(c.mapCount):nil)+" kPa | INJ*: "+number(c.injCount>0 ? c.injSum/Double(c.injCount):nil)+" ms").font(.caption)
            Text(tr("ไฟจุดระเบิด: ต้องมีข้อมูลองศาไฟ แรงบิด และการน็อก","Ignition: requires timing, torque and knock data")).foregroundColor(.yellow)
            Text(tr("Wideband กรอกมือ: ","Manual wideband: ")+number(c.referenceCount>0 ? c.referenceSum/Double(c.referenceCount):nil)+" ("+String(c.referenceCount)+")").font(.caption)
            Text(tr("O2 proxy ใช้ดูแนวโน้มเท่านั้น ไม่ใช้คำนวณเพิ่มลดน้ำมัน ต้องวัดด้วย Wideband ก่อนจูน","O2 proxy is for trends only; fuel corrections require measured wideband AFR.")).font(.caption).foregroundColor(.secondary)
        }.padding(10).frame(maxWidth:.infinity,alignment:.leading).overlay(RoundedRectangle(cornerRadius:8).stroke(accent.opacity(0.65)))
    }
    func selectProfile(_ p:AFRProfile) { seat.setAFRProfile(p);selectedKey=nil;targetInput="";targetError=false;offset = .zero;mapChoice=0 }
    func matchCode() {
        let q=code.trimmingCharacters(in:.whitespacesAndNewlines).uppercased()
        let list=profiles.filter{$0.ecuCode.uppercased()==q}
        matchedOnly = !list.isEmpty
        if list.count==1 {selectProfile(list[0]);matchMessage=tr("พบคู่ไฟล์เดียว • อ้างอิงคลังเท่านั้น","One catalog pair matched • reference only")}
        else {matchMessage=list.isEmpty ? tr("ไม่พบคู่ที่รองรับ","No supported pair") : tr("พบหลายคู่ กรุณาเลือกไฟล์","Multiple pairs; choose file")}
    }
    func availableMaps(_ p:AFRProfile)->[AFRProfile.FileMap] { (p.fileMaps ?? []).filter{$0.kind == (mapTab==3 ? "fuel":"ignition")} }
    func table(_ p:AFRProfile)->some View {
        GeometryReader { geo in
            let scale=max(0.05,fit ? min(geo.size.width/(84+96*Double(p.tps.count)),max(1,geo.size.height-18)/(32+64*Double(p.rpm.count))) : zoom)
            let w=96*scale,h=64*scale,left=84*scale,top=32*scale
            let maxX=max(0,left+w*Double(p.tps.count)-geo.size.width),maxY=max(0,top+h*Double(p.rpm.count)+18-geo.size.height)
            let ox=min(max(0,offset.width),maxX),oy=min(max(0,offset.height),maxY)
            Canvas { ctx,size in
                func rect(_ x:Double,_ y:Double,_ w:Double,_ h:Double,_ color:Color) {ctx.fill(Path(CGRect(x:x,y:y,width:w,height:h)),with:.color(color))}
                func text(_ str:String,_ x:Double,_ y:Double,_ font:Double,_ color:Color) {ctx.draw(Text(str).font(.system(size:max(4,font*scale),weight:.medium)).foregroundColor(color),at:CGPoint(x:x,y:y))}
                let active=seat.telemetryActive ? seat.values["rpm"].flatMap{r in seat.values["tps_pct"].flatMap{p.bin(r,$0)}} : nil
                let maps=availableMaps(p)
                for r in p.rpm.indices {let y=top+Double(r)*h-oy;if y+h<=top || y>=size.height{continue}
                    for c in p.tps.indices {let x=left+Double(c)*w-ox;if x+w<=left || x>=size.width{continue};let k=r*p.tps.count+c;let cell=seat.phaseCell(k,phaseFilter);let corr=seat.correction(k)
                        var value=number(cell.mean),hint=seat.simActive ? "SIM" : afrHint(seat.phaseCell(k,1),seat.afrTargets[k],thai)
                        if mapTab==1 {value=number(seat.afrTargets[k]);hint=tr("เป้าหมาย","Target")}
                        if mapTab==2 {value=corr.map{String(format:"%+.2f%%",$0)} ?? "--";hint=tr("ทฤษฎี","Theoretical")}
                        if mapTab>=3 {value=maps.indices.contains(mapChoice) && maps[mapChoice].values.indices.contains(k) ? String(format:mapTab==3 ? "%.3f":"%.2f",maps[mapChoice].values[k]) : "--";hint=""}
                        var color=Color.gray
                        if let v=seat.previewDelta(k,phaseFilter) {color=v>0.2 ? .orange:v < -0.2 ? .cyan:.green}
                        if mapTab==0 && seat.simActive {hint=cell.count==0 ? "—":(seat.previewDelta(k,phaseFilter)==nil ? tr("ตั้งเป้า SIM","SIM target") : "SIM")}
                        if mapTab>=3 || mapTab==1 {color=accent}
                        rect(x+scale,y+scale,w-2*scale,h-2*scale,mapTab==0 ? color.opacity(active==k || rangeKeys.contains(k) ? 0.65:0.30) : (active==k || rangeKeys.contains(k) ? accent.opacity(0.35):Color(red:0.09,green:0.14,blue:0.20)))
                        text(value,x+w/2,y+h*(mapTab==0 ? 0.37:0.5),17,mapTab==1 && seat.afrTargets[k] != nil ? .red:.white);if scale>=0.35 && mapTab==0 {text(String(cell.count),x+w/2,y+h*0.76,10,.gray)};if rangeKeys.contains(k) {ctx.stroke(Path(CGRect(x:x+scale,y:y+scale,width:w-2*scale,height:h-2*scale)),with:.color(.white),lineWidth:max(1,scale))}
                    }
                }
                rect(0,0,size.width,top,Color(red:0.12,green:0.19,blue:0.27));rect(0,0,left,size.height,Color(red:0.12,green:0.19,blue:0.27))
                for r in p.rpm.indices {let y=top+Double(r)*h-oy+h/2;if y>=top && y<size.height {text(p.rpmLabel(r),left/2,y,12,accent)}}
                for c in p.tps.indices {let x=left+Double(c)*w-ox+w/2;if x>=left && x<size.width {text(p.tpsLabel(c),x,top/2,12,accent)}}
                rect(0,0,left,top,Color(red:0.12,green:0.19,blue:0.27));text("RPM/TPS",left/2,top/2,11,accent)
            }.contentShape(Rectangle()).clipped()
            .overlay {
                AFRGestureSurface(onPan:{point,state in
                    guard pinchBase==nil else{return}
                    func cell(_ q:CGPoint)->Int? {
                        guard q.x>=left,q.y>=top else{return nil}
                        let r=Int((q.y-top+oy)/h),c=Int((q.x-left+ox)/w)
                        return p.rpm.indices.contains(r) && p.tps.indices.contains(c) ? r*p.tps.count+c:nil
                    }
                    if state == .began {dragStart=CGSize(width:ox,height:oy);rangeBase=rangeKeys;rangeStart=cell(point)}
                    if mode != 2 {
                        if state == .began {return}
                        if let base=dragStart {offset=CGSize(width:min(max(0,base.width-point.x),maxX),height:min(max(0,base.height-point.y),maxY))}
                    } else if let first=rangeStart,let last=cell(point) {
                        let cols=p.tps.count
                        let loR=min(first/cols,last/cols),hiR=max(first/cols,last/cols),loC=min(first%cols,last%cols),hiC=max(first%cols,last%cols)
                        var keys=rangeBase
                        for r in loR...hiR {for c in loC...hiC {let k=r*cols+c;if rangeBase.contains(first){keys.remove(k)}else{keys.insert(k)}}}
                        rangeKeys=keys;choose(last)
                    }
                    if state == .ended || state == .cancelled {dragStart=nil;rangeStart=nil}
                },onTap:{point in
                    guard mode==2,point.x>=left,point.y>=top else{return}
                    let r=Int((point.y-top+oy)/h),c=Int((point.x-left+ox)/w)
                    guard p.rpm.indices.contains(r),p.tps.indices.contains(c) else{return}
                    let k=r*p.tps.count+c
                    if rangeKeys.contains(k){rangeKeys.remove(k)}else{rangeKeys.insert(k)}
                    choose(k)
                },onPinch:{factor,state in
                    if state == .began {pinchBase=scale;dragStart=nil;rangeStart=nil}
                    if let base=pinchBase {fit=false;zoom=min(2,max(0.08,base*factor))}
                    if state == .ended || state == .cancelled {pinchBase=nil}
                },selecting:mode==2)
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity).overlay(Rectangle().stroke(accent.opacity(0.5)))
    }

    func populatedLabel(_ p:AFRProfile)->String {
        let total=p.rpm.count * p.tps.count
        return tr("มีข้อมูล","Populated") + " \(seat.afrCells.count)/\(total)"
    }
    func openReport(_ u:URL) {
        let raw=(try? String(contentsOf:u,encoding:.utf8)) ?? ""
        let lines=raw.components(separatedBy:"\n")
        let entries=lines.dropFirst().filter { line in
            let a=line.components(separatedBy:",")
            return a.count>6 && a[5] != "0"
        }
        reportText=lines.prefix(1).joined() + "\n" + entries.joined(separator:"\n")
    }
    func saveReport() {
        do {
            let u=try seat.saveAFRReport()
            reportList=seat.afrReports()
            reportStatus=tr("บันทึกแล้ว: ","Saved: ") + u.lastPathComponent
        } catch {reportStatus=tr("บันทึกไม่สำเร็จ","Save failed")}
    }
    @ViewBuilder func reportControls(_ p:AFRProfile)->some View {
                if seat.simActive {
                    HStack {TextField(tr("AFR เป้าหมายทดสอบ SIM","SIM preview target AFR"),text:$previewInput).keyboardType(.decimalPad).textFieldStyle(.roundedBorder).focused($previewFocus)
                        Button(tr("ใช้เป้า SIM","Set SIM target")){if let n=Double(previewInput.replacingOccurrences(of:",",with:".")),(8...25).contains(n){seat.simPreviewTarget=n;previewFocus=false}else{reportStatus=tr("กรอกตัวเลข 8–25","Enter 8–25")}}
                    }
                    Text(tr("สี SIM เปรียบเทียบกับเป้าที่กรอกเองเท่านั้น ไม่ใช่คำแนะนำจูนจริง","SIM colors compare with your entered target only; not tuning advice")).font(.caption)
                }
                Text(tr("ส้ม = AFR สูงกว่าเป้า • ฟ้า = ต่ำกว่าเป้า • เขียว = ±0.2 • เทา = ไม่มีข้อมูล/เป้าไม่พอ","Orange = above target • cyan = below • green = ±0.2 • gray = missing data/target")).font(.caption)
                HStack {
                    Button(tr("บันทึกตาราง AFR","Save AFR table")){saveReport()}
                    Button(tr("เปิดตารางที่บันทึก","Saved tables")){reportList=seat.afrReports();reportOpen.toggle()}
                    Text(populatedLabel(p))
                }.buttonStyle(.bordered)
                Text(reportStatus).font(.caption)
                if reportOpen {
                    ForEach(reportList,id:\.self){u in
                        HStack {Button(u.lastPathComponent){openReport(u)};ShareLink(item:u){Text(tr("ส่งออก","Export"))}}
                    }
                    if !reportText.isEmpty {ScrollView([.horizontal,.vertical]){Text(reportText).font(.system(size:11,design:.monospaced)).textSelection(.enabled)}.frame(height:180)}
                }
    }
    @ViewBuilder func compactControls(_ p:AFRProfile)->some View {
                HStack(spacing:8) {
                    Picker(tr("ตาราง","Table"),selection:$mapTab) {Text("AFR").tag(0);Text(tr("เป้าหมาย","Target")).tag(1);Text(tr("น้ำมัน %","Fuel %")).tag(2);Text(tr("น้ำมัน","Fuel map")).tag(3);Text(tr("ไฟ","Ignition")).tag(4)}.pickerStyle(.menu).onChange(of:mapTab){_ in mapChoice=0;rangeKeys=[]}
                    if mapTab>=3 {let maps=availableMaps(p);if !maps.isEmpty {Picker(tr("ตาราง","Map"),selection:$mapChoice){ForEach(maps.indices,id:\.self){i in Text(maps[i].name).tag(i)}}.pickerStyle(.menu)}}
                    Picker(tr("ช่วง","Phase"),selection:$phaseFilter){Text(tr("ทั้งหมด","All")).tag(0);Text(tr("นิ่ง","Steady")).tag(1);Text(tr("เปิด","Opening")).tag(2);Text(tr("ถอน","Closing")).tag(3);Text(tr("ไม่แน่ชัด","Uncertain")).tag(4)}.pickerStyle(.menu)
                    Spacer(minLength:0)
                    Text(populatedLabel(p)).font(.caption2).lineLimit(1)
                    Button(tr("บันทึก","Save")){saveReport()}
                    Button(tr("ไฟล์","Files")){advanced=true;reportList=seat.afrReports();reportOpen=true}
                }.font(.caption).buttonStyle(.bordered)
                HStack(spacing:6) {
                    Picker(tr("โหมด","Mode"),selection:$mode){Text(tr("เลื่อน","Pan")).tag(0);Text(tr("เลือกช่วง","Select")).tag(2)}.pickerStyle(.segmented).frame(maxWidth:155)
                    Button(full ? tr("ออกเต็มจอ","Exit full") : tr("พอดีจอ","Fit")){full.toggle();if full {fit=true;offset = .zero}}
                    Button("100%"){fit=false;zoom=1;offset = .zero}
                    Slider(value:Binding(get:{zoom},set:{fit=false;zoom=$0}),in:0.08...2)
                    Text(fit ? tr("พอดี","Fit") : "\(Int(zoom*100))%").font(.caption2)
                    Button(tr("แก้ ","Edit ")+String(rangeKeys.count)){if let k=rangeKeys.first {choose(k);editOpen=true}}.disabled(rangeKeys.isEmpty)
                    Button(tr("ล้าง","Clear")){rangeKeys=[];selectedKey=nil}
                }.font(.caption).buttonStyle(.bordered)
    }
    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            if !full {
                HStack {
                    Button(action:onHome){Label(tr("หน้าหลัก","Home"),systemImage:"chevron.left")}
                    Spacer()
                    Text(seat.simActive ? "SIM • AFR*" : "AFR* • "+tr("ตามตารางน้ำมัน","Fuel map axes")).foregroundColor(.orange)
                    Text(seat.label(thai)).foregroundColor(.secondary).lineLimit(1)
                    Spacer()
                    Button(tr("รายละเอียด","Details")){advanced=true}
                }.font(.caption)
            }
            if let p=seat.afrProfile {
                compactControls(p)
                table(p)
                HStack(spacing:8){Text(tr("AFR* O2 proxy • แกนน้ำมัน RPM/TPS • ไม่ใช้จูนจริง","AFR* O2 proxy • shared RPM/TPS axes • not for tuning")).foregroundColor(.orange);Spacer();Text(tr("ส้ม ↑","Orange ↑")).foregroundColor(.orange);Text(tr("ฟ้า ↓","Cyan ↓")).foregroundColor(.cyan);Text(tr("เขียว ≈","Green ≈")).foregroundColor(.green);Text(tr("เทา —","Gray —")).foregroundColor(.gray)}.font(.caption2).lineLimit(1)
                if !reportStatus.isEmpty {Text(reportStatus).font(.caption2).lineLimit(1)}
            } else {
                Text(tr("รอรหัส ECU หรือค้นหารถ","Waiting for ECU ID or choose vehicle")).foregroundColor(.yellow)
                Button(tr("ค้นหาในคลังรถ","Search library")){onSearch()};Spacer()
            }
        }.padding(.top,4).sheet(isPresented:$editOpen){ScrollView {if let k=selectedKey {Text(tr("เลือก ","Selected ")+String(rangeKeys.count)).font(.headline);detail(k)}}.padding()}
        .sheet(isPresented:$advanced){ScrollView {VStack(alignment:.leading,spacing:10){Button(tr("ปิด","Close")){advanced=false};if let p=seat.afrProfile {reportControls(p)}
            AFRGraphView(seat:seat,thai:thai,accent:accent)
            Text(tr("เปรียบเทียบกับ Wideband ภายนอก","External wideband comparison")).font(.headline).foregroundColor(accent)
            Text(tr("กรอกค่าอ้างอิงจากเครื่องมือภายนอกที่ใช้สเกล AFR เดียวกัน เฉพาะช่วงคงที่โดยผู้ช่วย/บนแท่นทดสอบ ห้ามกดมือถือขณะขับ • ไม่ซิงก์เวลาอัตโนมัติ","Enter external reference on the same AFR scale at steady state with an assistant/on a test bench. Never operate while riding. Not time-synchronized.")).font(.caption)
            HStack {TextField(tr("ค่า Wideband","Wideband AFR"),text:$reference).keyboardType(.decimalPad).textFieldStyle(.roundedBorder);Button(tr("บันทึกคู่ค่า","Save pair")){seat.captureReference(reference,thai:thai)}.buttonStyle(.bordered).disabled(seat.state != "live" || seat.values["afr"] == nil)}
            let errors=seat.comparison;let n=errors.count
            Text(tr("คู่ตัวอย่าง: \(n)","Pairs: \(n)"))
            if n>0 {Text(String(format:"MAE %.3f AFR | ±0.2: %.1f%%",errors.map{abs($0)}.reduce(0,+)/Double(n),100*Double(errors.filter{abs($0)<=0.2}.count)/Double(n))).monospacedDigit()}
            Text(seat.compareMessage).font(.caption)
            Text(tr("ส่งออก CSV จากเมนูบันทึกในโทรศัพท์ • ผลเปรียบเทียบยังไม่ใช่การรับรอง ±0.2","Export CSV in phone recordings • Comparison does not certify ±0.2")).font(.caption)
            Button(tr("ล้างตารางและเริ่มชุดทดสอบใหม่","Reset table and start new test")){reset=true}.buttonStyle(.bordered)

        }.padding()}}
        .onAppear { if let u=Bundle.main.url(forResource:"ecu_catalog",withExtension:"json"),let data=try? Data(contentsOf:u),let models=try? JSONDecoder().decode([ECUModelInfo].self,from:data) { profiles=models.flatMap{$0.afrProfiles ?? []} };seat.ensureCatalogAFRProfile() }.tint(accent).alert(tr("เริ่มชุดใหม่? ไฟล์ CSV เดิมยังอยู่","Start new test? Existing CSV remains"),isPresented:$reset){Button(tr("เริ่มใหม่","Reset"),role:.destructive){seat.clearAFR();rangeKeys=[];selectedKey=nil;targetInput="";targetError=false};Button(tr("ยกเลิก","Cancel"),role:.cancel){}}
    }
}


// Shared HTTPS Update Center, opened in the system browser for file selection and GitHub login.
private struct PhiLinUpdateCenter: View {
    let thai: Bool
    let accent: Color
    @AppStorage("philinUpdateURL") private var server = "https://philin-update-center.onrender.com"
    @Environment(\.openURL) private var openURL
    func tr(_ th:String,_ en:String)->String { thai ? th : en }
    private var address: URL? {
        guard var c = URLComponents(string:server.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? "https://philin-update-center.onrender.com" : server.trimmingCharacters(in:.whitespacesAndNewlines)), c.scheme == "https", let host=c.host, !host.isEmpty, c.user == nil, c.password == nil, c.fragment == nil, c.query == nil else { return nil }
        c.queryItems = [URLQueryItem(name:"lang",value:thai ? "th":"en"), URLQueryItem(name:"platform",value:"ios"), URLQueryItem(name:"installed",value:Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "1.8.29"), URLQueryItem(name:"build",value:Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "34")]
        return c.url
    }
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Label(tr("ศูนย์อัปเดต","Update Center"),systemImage:"arrow.up.circle").font(.title2.bold()).foregroundColor(accent)
            Text(tr("เปิดศูนย์อัปเดตเพื่อตรวจเวอร์ชันและรับ IPA โดยตรง หรือเลือก ZIP เพื่อติดตาม Build","Open Update Center to check versions, receive IPA directly, or upload ZIP and track builds."))
            TextField("https://…",text:$server).textFieldStyle(.roundedBorder).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button { if let u=address { openURL(u) } } label: { Label(tr("เปิดศูนย์อัปเดต","Open Update Center"),systemImage:"arrow.up.right.square").frame(maxWidth:.infinity).padding(8) }.buttonStyle(.bordered).tint(accent).disabled(address == nil)
            Text(tr("เปิดผ่านเบราว์เซอร์ • IPA ยังต้องเซ็นและติดตั้งด้วยวิธีเดิม • ไม่มี TestFlight แบบเสียเงิน","Opens in browser • IPA still requires signing and installation • No paid TestFlight" )).font(.caption).foregroundColor(.secondary)
        }.padding(12).overlay(RoundedRectangle(cornerRadius:12).stroke(accent.opacity(0.5)))
    }
}

import Security
private struct PhiLinTuneStudioWeb: UIViewRepresentable {
 let thai: Bool
 var autoADV:Bool=false
 var browse:Bool=false
 var theme:String="green"
 var profileID:String=""
 var liveCode:String=""
 var liveConnected:Bool=false
 var onPair:(AFRProfile)->Void={_ in}
 var onFocus:(Bool)->Void={_ in}
 var onExit:()->Void={}
 var onLanguage:(Bool)->Void={_ in}
 private static let query: [String:Any] = [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"PhiLin.Tune.Cloud",kSecAttrAccount as String:"v1"]
 static func saved() -> [String:String] {
    var q=query
    q[kSecReturnData as String]=true
    var result: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary,&result)==errSecSuccess,let data=result as? Data,let pair=try? JSONDecoder().decode([String:String].self,from:data) else {return [:]}
    return pair
 }
 static func persist(_ pair:[String:String]) -> Bool {
    if pair["key"] == "" {
        let status=SecItemDelete(query as CFDictionary)
        return status==errSecSuccess || status==errSecItemNotFound
    }
    guard let data=try? JSONEncoder().encode(pair) else {return false}
    let attrs:[String:Any]=[kSecValueData as String:data,kSecAttrAccessible as String:kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
    let status=SecItemUpdate(query as CFDictionary,attrs as CFDictionary)
    if status==errSecItemNotFound {return SecItemAdd(query.merging(attrs){_,v in v} as CFDictionary,nil)==errSecSuccess}
    return status==errSecSuccess
 }
 final class Coordinator: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
     var onPair:(AFRProfile)->Void
     var onFocus:(Bool)->Void
     var onExit:()->Void
     var onLanguage:(Bool)->Void
     init(_ onPair:@escaping (AFRProfile)->Void,_ onFocus:@escaping (Bool)->Void,_ onExit:@escaping ()->Void,_ onLanguage:@escaping (Bool)->Void){self.onPair=onPair;self.onFocus=onFocus;self.onExit=onExit;self.onLanguage=onLanguage}
     func userContentController(_ controller:WKUserContentController,didReceive message:WKScriptMessage,replyHandler:@escaping (Any?,String?)->Void){
         guard message.frameInfo.isMainFrame,let value=message.body as? String else{replyHandler(nil,"Invalid request");return}
         if message.name=="offlinePair" {
             guard value.range(of:"^[a-f0-9]{64}$",options:.regularExpression) != nil,let c=value.first,let n=Int(String(c),radix:16),let u=Bundle.main.url(forResource:"offline_pairs_\(n%8)",withExtension:"json"),let d=try? Data(contentsOf:u),let obj=try? JSONDecoder().decode([String:String].self,from:d),let data=obj[value] else{replyHandler(nil,"Missing bundled file");return}
             replyHandler(data,nil);return
         }
         if message.name=="selectPair" {
             let models=Bundle.main.url(forResource:"ecu_catalog",withExtension:"json").flatMap{try? Data(contentsOf:$0)}.flatMap{try? JSONDecoder().decode([ECUModelInfo].self,from:$0)} ?? []
             if let p=models.flatMap({$0.afrProfiles ?? []}).first(where:{$0.id==value}) {onPair(p);replyHandler(true,nil)}else{replyHandler(false,nil)};return
         }
         if (message.name=="tuneDraft" || message.name=="tuneBin"),value.utf8.count<=24_000_000,
            let envelope=try? JSONDecoder().decode([String:String].self,from:Data(value.utf8)),
            let name=envelope["name"],let payload=envelope["data"],
            name.range(of:#"^[\p{L}\p{M}\p{N} _-]{1,110}\.(bin|json)$"#,options:.regularExpression) != nil,
            name.hasSuffix(message.name=="tuneBin" ? ".bin" : ".json"),
            let data=(message.name=="tuneBin" ? Data(base64Encoded:payload) : payload.utf8.count<=2_000_000 ? payload.data(using:.utf8) : nil),
            data.count>0,data.count<=16*1024*1024 {
             do {
                 let dir=try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:true).appendingPathComponent("PhiLinTuneDrafts",isDirectory:true).appendingPathComponent(UUID().uuidString,isDirectory:true)
                 try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
                 let u=dir.appendingPathComponent(name);try data.write(to:u,options:.atomic)
                 if let web=message.webView,let root=web.window?.rootViewController {var host=root;while let presented=host.presentedViewController{host=presented};let share=UIActivityViewController(activityItems:[u],applicationActivities:nil);share.popoverPresentationController?.sourceView=web;share.popoverPresentationController?.sourceRect=CGRect(x:web.bounds.midX,y:web.bounds.midY,width:1,height:1);host.present(share,animated:true)}
                 replyHandler(true,nil)
             }catch{replyHandler(false,nil)};return
         }
         replyHandler(false,nil)
     }
     func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
         if message.name=="tuneFocus",message.frameInfo.isMainFrame {onFocus((message.body as? String)=="1");return}
         if message.name=="tuneExit",message.frameInfo.isMainFrame {DispatchQueue.main.async {self.onExit()};return}
         if message.name=="tuneLanguage",message.frameInfo.isMainFrame,let v=message.body as? String {DispatchQueue.main.async {self.onLanguage(v=="1")};return}
         guard message.name == "tuneCloud", let v = message.body as? [String:String], let base=v["base"], let key=v["key"], let u=URL(string:base), u.scheme=="https",u.host != nil else { return }
         guard message.frameInfo.isMainFrame else {return}
         if !PhiLinTuneStudioWeb.persist(["base":base,"key":key]) {message.webView?.evaluateJavaScript("storageError()", completionHandler:nil)}
     }
 }
 func makeCoordinator() -> Coordinator { Coordinator(onPair,onFocus,onExit,onLanguage) }
 func makeUIView(context: Context) -> WKWebView {
     let cfg=WKWebViewConfiguration();cfg.userContentController.add(context.coordinator,name:"tuneCloud");cfg.userContentController.add(context.coordinator,name:"tuneFocus");cfg.userContentController.add(context.coordinator,name:"tuneExit");cfg.userContentController.add(context.coordinator,name:"tuneLanguage");for name in ["offlinePair","selectPair","tuneDraft","tuneBin"]{cfg.userContentController.addScriptMessageHandler(context.coordinator,contentWorld:.page,name:name)};BundledVehiclePhotos.shared?.inject(cfg.userContentController)
     if autoADV,let u=Bundle.main.url(forResource:"adv160_reference",withExtension:"json"),let d=try? Data(contentsOf:u),let ref=try? JSONDecoder().decode([String:String].self,from:d) {
         func inject(_ js:String){cfg.userContentController.addUserScript(WKUserScript(source:js,injectionTime:.atDocumentStart,forMainFrameOnly:true))}
         inject("window.advRef={bin:'',xdf:''};")
         for name in ["bin","xdf"] {if let val=ref[name] {let chars=Array(val);for start in stride(from:0,to:chars.count,by:24000){let chunk=String(chars[start..<min(start+24000,chars.count)]);inject("window.advRef."+name+"+='"+chunk+"';")}}}
     }
     let web=WKWebView(frame:.zero,configuration:cfg);web.scrollView.pinchGestureRecognizer?.isEnabled=false;web.scrollView.bounces=false;web.scrollView.contentInsetAdjustmentBehavior = .never;web.isOpaque=false;web.backgroundColor=UIColor(red:0.03,green:0.07,blue:0.12,alpha:1)
     let models:[ECUModelInfo] = (Bundle.main.url(forResource:"ecu_catalog",withExtension:"json").flatMap{try? Data(contentsOf:$0)}.flatMap{try? JSONDecoder().decode([ECUModelInfo].self,from:$0)}) ?? []
     let slim:[[String:Any]]=models.map{["id":$0.id,"name":$0.name,"family":$0.family,"ecuCode":$0.ecuCode,"hasBin":$0.hasBin,"hasXdf":$0.hasXdf,"pairs":($0.afrProfiles ?? []).map{p in ["id":p.id,"binSHA":p.binSHA,"xdfSHA":p.xdfSHA,"binName":p.binName,"xdfName":p.xdfName]}]}
     let data=(try? JSONSerialization.data(withJSONObject:slim)) ?? Data("[]".utf8)
     let pair=Self.saved()
     let html=Self.html.replacingOccurrences(of:"__PHI_ACCENT__",with:phiTheme(theme).primaryHex).replacingOccurrences(of:"__PHI_SECONDARY__",with:phiTheme(theme).secondaryHex).replacingOccurrences(of:"__TH__",with:thai ? "true":"false").replacingOccurrences(of:"__AUTO_ADV__",with:autoADV ? "true":"false").replacingOccurrences(of:"__BROWSE__",with:browse ? "true":"false").replacingOccurrences(of:"__PROFILE_B64__",with:Data(profileID.utf8).base64EncodedString()).replacingOccurrences(of:"__LIVE_CODE_B64__",with:Data(liveCode.utf8).base64EncodedString()).replacingOccurrences(of:"__LIVE_CONNECTED__",with:liveConnected ? "true":"false").replacingOccurrences(of:"__MODELS_B64__",with:data.base64EncodedString()).replacingOccurrences(of:"__BASE_B64__",with:Data((pair["base"] ?? UserDefaults.standard.string(forKey:"ecuAPIBase") ?? "").utf8).base64EncodedString()).replacingOccurrences(of:"__KEY_B64__",with:Data((pair["key"] ?? "").utf8).base64EncodedString())
     web.loadHTMLString(html,baseURL:nil);return web
 }
 static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator){uiView.configuration.userContentController.removeScriptMessageHandler(forName:"tuneCloud");uiView.configuration.userContentController.removeScriptMessageHandler(forName:"tuneFocus");for name in ["offlinePair","selectPair","tuneDraft"]{uiView.configuration.userContentController.removeScriptMessageHandler(forName:name,contentWorld:.page)}}
 func updateUIView(_ uiView: WKWebView, context: Context) {
     let color=phiTheme(theme)
     let script = """
     document.documentElement.style.setProperty('--phi-accent','\(color.primaryHex)');
     document.documentElement.style.setProperty('--phi-secondary','\(color.secondaryHex)');
     if(typeof setTuneLanguage==='function'){setTuneLanguage(\(thai ? "true" : "false"));}
     """
     uiView.evaluateJavaScript(script,completionHandler:nil)
 }
 private static let html = #"""
<!doctype html><html><head><meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src https:; img-src data:; base-uri 'none'; form-action 'none'"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover"><style>
*{box-sizing:border-box}html,body{height:100%;margin:0;overflow:hidden}body{display:flex;flex-direction:column;gap:3px;background:#07101d;color:#edf5ff;font:12px -apple-system,BlinkMacSystemFont,Roboto,sans-serif;padding:4px}header{display:flex;align-items:center;justify-content:space-between;gap:6px;color:#6ed7ff;min-height:20px}header strong{font-size:15px;font-style:italic}small,p{color:#a6bed3;margin:0}#offline{font-size:10px;color:#f7ce83}#filePanel{border:1px solid #254664;border-radius:5px;background:#101e31;padding:3px 6px}summary{cursor:pointer;color:#bce7ff;font-weight:700}.inputs{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:5px;margin-top:4px}label{display:block;color:#a5b6ca;font-size:10px}input,select,button{font:inherit;color:#eef7ff;background:linear-gradient(#1c3652,#0d2035);border:1px solid #3e78a4;border-radius:5px;padding:5px;min-width:0;min-height:28px}input[type=file]{width:100%;font-size:10px}button{cursor:pointer;white-space:nowrap}button.active{background:#075ed2;border-color:#66d8ff}#preview{background:#075a89}#tables{flex:1;width:100%;font-weight:700}#notice{color:#f8cb84;font-size:10px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.row{display:flex;gap:4px;align-items:center;flex:none;overflow-x:auto}.row button{flex:0 0 auto}#pct{width:62px;flex:none}#desc,#stat,#detail,#draft{font-size:10px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}#stat{color:#7dd3fc}#draft{color:#ffdc88}#grid{flex:1;min-height:0;overflow:auto;overscroll-behavior:contain;border:1px solid #3084c6;border-radius:4px;touch-action:pan-x pan-y;color:#a9c2dc;background:#091725}table{border-collapse:separate;border-spacing:1px;font-variant-numeric:tabular-nums;white-space:nowrap;width:max-content;min-width:100%}th,td{text-align:center;padding:1px 4px;min-width:var(--cellw,44px);height:var(--cellh,23px);line-height:1.1}th{background:#1b344d;position:sticky;top:0;z-index:2;color:#d4eaff}th:first-child,td:first-child{position:sticky;left:0;z-index:1;background:#152a40;font-weight:700}th:first-child{z-index:3}td{background:#1a2a3f;cursor:pointer;color:#fff;font-weight:600}.up{color:#ffc0a9;background:#792b36}.down{color:#c1eaff;background:#17577d}.selected{outline:2px solid #fff;outline-offset:-2px;box-shadow:inset 0 0 0 4px #07101d}#lock{color:#ffd17c;font-size:9px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.hidden{display:none}
#filePanel{display:none}#activeModel{flex:1;color:#d6ebff;text-align:left;overflow:hidden;text-overflow:ellipsis}#cloudModal{position:fixed;inset:0;z-index:20;background:#000a;display:flex;align-items:center;justify-content:center;padding:6px}#cloudModal.hidden{display:none}.cloudPanel{width:min(780px,100%);height:min(96%,520px);display:flex;flex-direction:column;gap:5px;background:#101d2d;border:1px solid #4399cf;border-radius:10px;padding:9px;overflow:auto}.cloudPanel h2{font-size:17px;margin:0;color:#7dd3fc}.cloudPanel .row{overflow:visible;flex-wrap:wrap}.cloudPanel input[type=search],.cloudPanel input[type=url],.cloudPanel input[type=password]{flex:1;min-width:120px}.modelList{display:grid;grid-template-columns:repeat(auto-fit,minmax(210px,1fr));gap:5px;overflow:auto;min-height:60px;flex:1}.modelList button{text-align:left;white-space:normal;min-height:48px}.modelList small{display:block;margin-top:3px}.cloudPanel select{max-width:100%;width:100%}.cloudPanel details{border:1px solid #31506a;padding:5px;border-radius:6px}.cloudPanel #cloudStatus{color:#ffd28a;white-space:normal;font-size:12px}#modelDetail{overflow:auto;min-height:0}#modelDetail.hidden,#modelList.hidden{display:none}#cloudConfig label{margin-top:3px}#cloudModal button:disabled{opacity:.45}
#modelList{display:block;overflow-y:auto;flex:1;min-height:64px;scroll-behavior:smooth}
#modelList.hidden,#modelFilters.hidden{display:none}
#modelFilters{display:flex;align-items:center;gap:5px;flex:none;min-width:0}
#familyFilter{max-width:36%;flex:1;font-size:11px}
#azIndex{display:flex;gap:3px;overflow-x:auto;flex:2;min-width:0}
#azIndex button{font-size:10px;min-width:24px;min-height:25px;padding:3px 5px;flex:none}
#azIndex button:disabled{opacity:.28}
.vehicleSection{padding:2px 0 8px}
.vehicleSection h3{position:sticky;top:0;z-index:1;background:#101d2d;margin:0 0 5px;padding:6px 2px;font-size:13px;color:#78d7ff;border-bottom:1px solid #31506a}
.vehicleCards{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:6px}
.vehicleCard{display:flex;gap:7px;align-items:center;text-align:left;min-height:82px;min-width:0;padding:6px;white-space:normal;overflow:hidden}
.vehicleCard img,.vehicleFallback{display:block;width:37%;min-width:60px;height:69px;flex:none;object-fit:contain;background:#eaf1f6;border-radius:6px}
.vehicleFallback{display:grid;place-items:center;background:#17334a;color:#7dd3fc;font-size:22px}
.vehicleCard .meta{min-width:0;flex:1}
.vehicleCard strong,.vehicleCard small{display:block;overflow-wrap:anywhere;line-height:1.3}
.vehicleCard strong{font-size:12px}
.vehicleCard small{font-size:10px;color:#a9c5dc;margin-top:3px}
.vehicleCard .badges{font-size:10px;color:#82dfb0;margin-top:4px;display:block}
#modelCount{font-size:10px;color:#9fb8cf}
#cloudModal .cloudPanel{height:100%;padding:6px;gap:4px}#modelList{min-height:145px;flex:1 0 145px}#modelDetail{flex:1 0 150px}.cloudPanel>div,.cloudPanel>details{flex-shrink:0}.vehicleSection h3{position:static;padding:2px}#lambdaPanel{position:fixed;inset:4%;z-index:40;background:#101d2d;border:1px solid #4399cf;border-radius:10px;padding:14px;overflow:auto}#lambdaPanel label{display:block;margin:10px 0}#lambdaPanel input{width:95px;margin-left:8px}#lambdaOut{font-size:21px;color:#78d7ff}#cloudModal .row{gap:4px}#cloudConfig[open] summary{margin-bottom:5px}#cloudModal #modelList.hidden{display:none}

#flashPanel{position:fixed;inset:4%;z-index:45;background:#101d2d;border:1px solid #4399cf;border-radius:10px;padding:12px;overflow:auto}
#flashPanel h2{color:#78d7ff;margin:0 0 8px;font-size:17px}
#flashPanel label{display:block;margin:8px 0 3px;font-size:12px}
#flashPanel input:not([type=file]){width:100%}
#flashPanel input[type=file]{width:100%}
#flashPanel .flashBox{border:1px solid #31506a;border-radius:6px;padding:8px;margin:8px 0}
#flashPanel pre{white-space:pre-wrap;overflow-wrap:anywhere;line-height:1.45;font:inherit;margin:4px 0;color:#bce7ff}
#flashPanel .flashWarn{color:#f7ce83;font-size:12px}
#flashPanel button:disabled{opacity:.45}
[hidden]{display:none!important}body{gap:3px;padding:4px;font-size:11px;-webkit-text-size-adjust:100%;text-size-adjust:100%}body>header{min-height:20px}header strong{font-size:12px}body>.row{gap:3px}body>.row button,body>.row select,body>.row input,header button{min-height:25px;padding:3px 5px;font-size:11px}#tables{font-size:12px;min-width:90px}#stat,#detail,#draft{font-size:10px;line-height:1.2}#detail:empty,#draft:empty,#stat:empty{display:none}#grid table{min-width:0}#grid th,#grid td{padding:0 2px}#grid{min-height:0}#zoomRange{min-width:55px;max-width:130px;flex:1;padding:0;accent-color:#36c9f0}#zoomLabel{min-width:34px;text-align:center}#lock{font-size:9px}#modelRow #activeModel{display:none}#modelRow{position:absolute;right:4px;top:4px;display:none}#openCloud{font-size:11px}#grid.zooming{touch-action:none}#grid.selecting{touch-action:none}#grid td.selected{outline-offset:-2px}#selectMode.active,#panMode.active,#zoomMode.active{background:#075ed2}
.draftEdit{color:#ff5252!important;text-shadow:0 1px 2px #000;font-weight:800!important}#cloudConfig,#archivePanel,#modelDetail>details,#flashCloud,#flashOpen{display:none!important}#pairChoices button{white-space:normal;text-align:left;width:100%;margin:3px 0}#pairChoices:empty{display:none}#fileChoices[hidden]{display:none!important}html,body{touch-action:manipulation;-webkit-user-select:none;user-select:none}input,select{-webkit-user-select:auto;user-select:auto}#grid,#grid.zooming,#grid.selecting{touch-action:none;overscroll-behavior:none;padding-bottom:28px;scroll-padding-bottom:28px}body{padding:4px 5px 12px}#grid table{margin-bottom:4px}body.focusGrid>header,body.focusGrid>#stat,body.focusGrid>#detail,body.focusGrid>#draft{display:none}body.focusGrid>#lock{font-size:9px}body.focusGrid{gap:3px;padding-top:4px}#grid td{touch-action:none}#grid table{table-layout:fixed}body>.row{scrollbar-width:thin} 
#vehicleIdentity{display:flex;align-items:center;gap:7px;min-height:28px;flex:none;padding:4px 8px;border:1px solid #3679a1;border-radius:6px;background:#11283d;white-space:nowrap;overflow:hidden;font-size:11px}
#vehicleIdentity.unselected{border-color:#94693f}
#vehicleTitle{font-weight:800;max-width:38%;overflow:hidden;text-overflow:ellipsis}
#vehicleMeta{font-weight:600;min-width:0;flex:1;color:#91dafa;overflow:hidden;text-overflow:ellipsis}
#vehicleVerify{font-size:10px;color:#f6d28c;max-width:36%;overflow:hidden;text-overflow:ellipsis}
#toolsPanel{position:fixed;inset:0;z-index:58;display:flex;align-items:center;justify-content:center;padding:10px;background:#000d}
#toolsPanel[hidden],#toolValueRow[hidden],#toolReferenceRow[hidden]{display:none}
#toolReferenceFile{max-width:70%;font-size:11px}
#toolsCard{background:#102237;border:1px solid #3899d1;border-radius:10px;padding:12px;display:flex;flex-direction:column;gap:9px;width:min(720px,100%);max-height:94vh;overflow:auto}
#toolsCard h2{margin:0;color:#86ddff;font-size:17px}
#toolsCard .row{flex-wrap:wrap;overflow:visible}
#toolsHelp,#toolExplain{white-space:normal;font-size:11px;line-height:1.5;color:#bdcfe1}
#toolExplain{color:#fbd595}
#toolOperation{min-width:180px;flex:1}
#toolNumber{width:135px;max-width:40%}

:root{--phi-accent:__PHI_ACCENT__;--phi-secondary:__PHI_SECONDARY__;--phi-bg:#08121e;--phi-card:#192331;--phi-ink:#eff8ff;--phi-muted:#a4bcc6}
html,body{background:var(--phi-bg)!important;color:var(--phi-ink)}
body{gap:5px!important;padding:6px 8px 10px!important}
header{min-height:30px;gap:10px;color:var(--phi-accent);padding:0 5px}
header strong{font-size:15px!important;color:var(--phi-accent);font-weight:800;font-style:normal!important}
#offline{color:var(--phi-muted);white-space:nowrap}
button,select,input{border-radius:10px!important;border:1px solid #31564d!important;background:linear-gradient(145deg,#213043,#152435)!important;color:var(--phi-ink)!important;min-height:30px;box-shadow:0 2px 9px #00000026}
button{font-weight:600;padding:5px 9px!important}
button:active{transform:scale(.97)}
button:focus-visible,select:focus-visible,input:focus-visible{outline:2px solid var(--phi-accent);outline-offset:1px}
button.active,#selectMode.active,#zoomMode.active,#panMode.active{background:var(--phi-accent)!important;border-color:var(--phi-secondary)!important;color:#06151b!important;font-weight:800}
#modelPick,#mapTools,#activeModel,#openCloud{border-color:var(--phi-accent)!important;color:var(--phi-accent)!important;background:#19342d!important}
#lambdaOpen{color:var(--phi-accent)!important}
#vehicleIdentity{background:linear-gradient(110deg,#1b2c3c,#152536)!important;border:1px solid #3b6957!important;border-radius:12px!important;min-height:33px;padding:6px 10px;box-shadow:0 3px 14px #00000029}
#vehicleTitle{color:#fff;font-weight:800}
#vehicleMeta{color:var(--phi-accent)!important}
#grid{border:1px solid #3c6859!important;border-radius:13px!important;background:#0b1928!important;box-shadow:inset 0 3px 14px #00000036,0 4px 14px #00000024;padding-bottom:30px}
#grid table{border-spacing:2px}
#grid th{background:#233647!important;color:#e8f9f1!important;font-weight:800}
#grid th:first-child,#grid td:first-child{background:#1a3041!important}
#grid td{border-radius:3px}
#grid td.selected{outline:2px solid var(--phi-accent)!important;box-shadow:inset 0 0 0 2px #06131e}
#stat,#detail,#draft{color:var(--phi-muted)}
#draft:not(:empty){color:#f8d196!important}
.cloudPanel,#toolsCard,#flashPanel,#lambdaPanel{background:linear-gradient(145deg,#1d2d40,#101e2e)!important;border:1px solid #457b67!important;border-radius:17px!important;box-shadow:0 16px 42px #0000008f;padding:12px!important}
.cloudPanel h2,#toolsCard h2,#flashPanel h2{color:var(--phi-accent)!important;font-weight:800}
.vehicleCard{background:linear-gradient(130deg,#223146,#192838)!important;border:1px solid #355c51!important;border-radius:14px!important;box-shadow:0 4px 14px #0000002b;padding:9px!important}
.vehicleCard .badges,.vehicleSection h3,summary{color:var(--phi-accent)!important}
.vehicleSection h3{border-bottom-color:#365e53!important}
#cloudStatus{color:#efd199!important}
#filePanel{background:#162739;border-color:#365e53;border-radius:12px}
@media(max-height:450px){body{gap:4px!important;padding:4px 6px 9px!important}header{min-height:25px}#vehicleIdentity{min-height:30px;padding:4px 8px}}

/* Full-width calibration workspace, compact toolbar, readable fixed-precision cells */
#mapHeader,#editorBar{display:flex;gap:6px;align-items:center;width:100%;flex-shrink:0;min-width:0;overflow:visible}
#mapHeader #tables{flex:1 1 50%;width:auto;min-width:82px}
#viewMode{flex:0 0 auto;min-width:112px;font-weight:800;border-color:var(--phi-accent)!important}
#editorBar{overflow-x:auto;scrollbar-width:none;justify-content:flex-start}
#editorBar::-webkit-scrollbar{display:none}
#editorBar button{flex:0 0 auto}
#gesturePick{flex:0 0 auto;min-width:120px;max-width:150px;color:var(--phi-accent)!important}
#moreEdit{margin-left:auto}
#advancedEdit{display:flex;flex-wrap:wrap;gap:6px;align-items:center;max-height:88px;padding:6px 7px;background:#132333;border:1px solid #335b50;border-radius:11px}
#advancedEdit[hidden]{display:none!important}
#advancedEdit #zoomRange{min-width:105px;max-width:170px}
#grid{min-width:0;width:100%;border-radius:12px}
#grid table{table-layout:fixed!important;min-width:0!important;white-space:nowrap}
#grid table th,#grid table td{box-sizing:border-box;min-width:var(--cellw,48px);max-width:var(--cellw,48px);width:var(--cellw,48px);overflow:hidden;text-overflow:clip;white-space:nowrap;text-align:center;vertical-align:middle;padding:0 3px!important;font-variant-numeric:tabular-nums}
#grid table th:first-child,#grid table td:first-child{min-width:var(--axisw,92px);max-width:var(--axisw,92px);width:var(--axisw,92px);overflow:hidden}
#graphStage{flex:1;min-height:0;width:100%;display:flex;flex-direction:column;background:linear-gradient(130deg,#102131,#071624);border:1px solid #396f5b;border-radius:14px;padding:7px;gap:4px}
#graphStage[hidden],#grid[hidden]{display:none!important}
#graphTop{display:flex;align-items:center;gap:7px;flex-shrink:0;min-height:29px}
#graphTop button{min-width:35px;min-height:27px}
#graphRowLabel{font-size:12px;font-weight:800;color:var(--phi-accent);white-space:nowrap}
#graphTip{margin-left:auto;color:#bdd6c9;font-size:10px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
#graphCanvas{display:block;flex:1;min-height:40px;width:100%;touch-action:none;user-select:none;cursor:crosshair;border-radius:10px;background:#081825}
#graphStatus{flex:none;color:#c0dacd;font-size:11px;min-height:16px;margin:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
body{width:100%;max-width:none!important}
@media(max-height:460px){#graphTop{min-height:24px}#graphTop button{min-height:24px}#graphStage{padding:4px}#advancedEdit{padding:4px}}
#ecuMatchRow{display:flex;gap:7px;align-items:center;padding:5px 8px;border:1px solid #356756;border-radius:12px;background:#152c36}
#ecuMatchLabel{color:var(--phi-accent);font-weight:800;white-space:nowrap;font-size:12px}
#ecuMatchInput{flex:1;width:100%;min-width:120px;text-transform:uppercase;font-variant-numeric:tabular-nums}
#ecuMatchBtn{border-color:var(--phi-accent)!important;white-space:nowrap}
#ecuMatchStatus{color:#f2ce8b;min-height:15px;font-size:11px;white-space:normal;margin:0 4px 4px}
#pairChoices button{display:block;white-space:pre-wrap!important;overflow-wrap:anywhere;text-align:left;line-height:1.5;padding:9px 11px}
.vehicleCard.exactMatch{border-color:var(--phi-accent)!important}
@media(max-height:450px){#ecuMatchRow{padding:3px 5px}#ecuMatchLabel{font-size:10px}}

/* STEP 1: informational Live Tune readiness panel. No ECU write transport. */
#liveTuneGate{flex:none;max-height:42vh;overflow:auto;background:linear-gradient(120deg,#142938,#101f2d);border:1px solid #3c6759;border-radius:11px;padding:5px 9px;color:#d6e7e4}
#liveTuneGate summary{display:flex;align-items:center;gap:8px;cursor:pointer;font-size:11px;font-weight:800;color:var(--phi-accent);min-height:22px;list-style-position:inside}
#liveTuneGate summary::marker{font-size:10px}
#liveTuneStatus{font-weight:700;color:#f2cc91;margin-left:auto;max-width:55%;text-align:right}
#liveTuneChecks{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:5px;margin-top:6px}
.liveCheck{border-radius:8px;border:1px solid #38534b;background:#1c2b39;padding:6px;min-width:0}
.liveCheck strong,.liveCheck span{display:block;font-size:10px;overflow-wrap:anywhere}
.liveCheck strong{color:#ecf9f2}
.liveCheck span{color:#e0c88d;margin-top:3px}
#liveTuneNote{font-size:10px;color:#bcd4c7;white-space:normal;line-height:1.4;margin-top:7px}
@media(max-height:460px){#liveTuneGate{padding:3px 7px;max-height:44vh}#liveTuneChecks{gap:4px}.liveCheck{padding:4px}#liveTuneGate summary{min-height:19px}}

/* PhiLin compact calibration workspace */
body{padding:3px 5px 4px!important;gap:3px!important}
body>header{min-height:29px;gap:5px;padding:0 2px}
#realtimeTitle{flex:1;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;min-width:0}
#lambdaOpen,#offline,#flashOpen,#modelRow{display:none!important}
#saveBin,#writeECU,#workspaceMore{flex:none;min-height:29px}
#saveBin{border-color:var(--phi-accent)!important;color:var(--phi-accent)!important}
#writeECU{color:#a9b7c6!important;border-style:dashed!important}
#mapHeader{gap:4px;overflow-x:auto;scrollbar-width:none;justify-content:flex-start}
#mapHeader::-webkit-scrollbar{display:none}
#categoryPick,#tables,#viewMode,#gesturePick{width:auto!important;flex:0 0 auto!important;min-width:0!important;max-width:165px;font-size:11px}
#categoryPick{max-width:125px}#tables{max-width:180px}#gesturePick{max-width:90px}
#mapHeader button{flex:none}#editorBar{display:none!important}
#workspacePanel{position:fixed;inset:6px 6px auto auto;z-index:55;width:min(420px,85vw);max-height:95vh;overflow:auto;background:#132333;border:1px solid var(--phi-accent);border-radius:12px;padding:8px;box-shadow:0 10px 30px #000b}
#workspacePanel .row{flex-wrap:wrap;overflow:visible;padding:3px 0}
#workspacePanel #vehicleIdentity{white-space:normal;flex-wrap:wrap;min-height:0}
#workspacePanel #vehicleTitle,#workspacePanel #vehicleMeta,#workspacePanel #vehicleVerify{max-width:none;flex:auto}
#workspacePanel #filePanel{margin:5px 0}#workspacePanel #liveTuneGate{margin:5px 0}
#grid{padding:0!important;scroll-padding:0!important;border-radius:8px!important}
#grid table{margin:0!important;border-spacing:0!important}
#grid table td,#grid table th{padding:0 1px!important;border-radius:0!important;border:1px solid #08121e66}
#grid table td:first-child,#grid table th:first-child{position:sticky;left:0;z-index:2}
#grid table th{position:sticky;top:0;z-index:3}
#grid table th:first-child{z-index:4}
#workspaceFooter{display:flex;flex-wrap:wrap;gap:4px;flex-shrink:0;align-items:center;min-height:14px}
#workspaceFooter p{margin:0;white-space:nowrap;font-size:10px;max-width:100%;overflow:hidden;text-overflow:ellipsis}
#workspaceFooter #lock{margin-left:auto;color:#f2cc91;font-size:9px}
body.focusGrid>header{display:flex!important}
@media(max-width:660px){#mapHeader{gap:3px}#categoryPick{max-width:95px}#tables{max-width:115px}#viewMode{max-width:80px}#mapHeader button,body>header button{padding:3px 5px!important}}
#tuneHome{font-size:19px!important;line-height:1;min-width:28px;padding:1px 7px!important;border-color:transparent!important;color:var(--phi-accent)!important}
#graphStage{padding:4px!important;gap:3px!important}
#graphTop{min-height:24px!important;gap:4px}
#graphReset{color:var(--phi-accent)!important;flex:none;min-width:0!important;padding:3px 7px!important}
#graphRange{flex:none;display:flex;align-items:center;gap:12px;flex-wrap:wrap;color:#aabed0;font-size:10px;line-height:1.25;padding:1px 3px}
#graphRange span{white-space:nowrap}
#graphCanvas{border-radius:7px}
#graphStatus{min-height:12px;font-size:10px}#graphStatus:empty{display:none}
body{padding:2px 4px 2px!important;gap:3px!important}
/* Explicit graph viewport: backing-store resizing must never change layout. */
#graphViewport{position:relative;flex:1 1 0;min-height:0;min-width:0;width:100%;overflow:hidden;border-radius:7px}
#graphCanvas{position:absolute;inset:0;display:block;width:100%!important;height:100%!important;min-height:0!important;flex:none!important}
#graphTop{flex-wrap:nowrap;min-width:0;overflow-x:auto;scrollbar-width:none}
#graphTop::-webkit-scrollbar{display:none}
#graphTop button{flex:none;white-space:nowrap;min-height:26px;padding:3px 7px!important}
#graphTip{min-width:0;flex:1}
#graphStatus{display:block!important;min-height:13px;line-height:13px}
#graphRange{flex-wrap:nowrap;overflow:hidden}
#graphStage{overflow:hidden}
@media(max-width:680px){#graphTip{display:none}#graphRowLabel{margin-right:auto}}
</style></head><body><header><button id="tuneHome" type="button" aria-label="Home">‹</button><strong id="realtimeTitle">PhiLinapp / REALTIME TUNE</strong><button id="saveBin"></button><button id="writeECU"></button><button id="workspaceMore" aria-label="More">⋯</button><button id="flashOpen" hidden></button><button id="lambdaOpen" hidden>AFR / λ</button><span id="offline" hidden></span></header><section id="workspacePanel" hidden><div class="row"><strong id="workspaceMenuTitle" style="flex:1"></strong><button id="tuneLanguage" type="button">TH/EN</button><button id="workspaceClose"></button></div><div class="row"><button id="modelPick"></button><button id="saveDraft"></button><button id="current"></button><button id="reference"></button><button id="delta"></button><button id="moreEdit"></button></div><div id="vehicleIdentity" class="unselected" role="status"><strong id="vehicleTitle"></strong><span id="vehicleMeta"></span><span id="vehicleVerify"></span></div><details id="liveTuneGate" aria-label="Live Tune readiness"><summary><span id="liveTuneTitle">Live Tune</span><span id="liveTuneStatus"></span></summary><div id="liveTuneChecks" role="list"></div><p id="liveTuneNote"></p></details><div id="modelRow" class="row"><button id="activeModel"></button><button id="openCloud"></button></div>
<details id="filePanel" open><summary id="files"></summary><div class="inputs"><label><span id="l1"></span><input id="bin" type="file"></label><label><span id="l2"></span><input id="stock" type="file"></label><label><span id="l3"></span><input id="xdf" type="file"></label></div><p id="notice"></p></details>
<div id="advancedEdit" class="row" hidden><div hidden><button id="panMode"></button><button id="zoomMode"></button><button id="selectMode" class="active"></button></div><button id="resetGrid">100%</button><input id="zoomRange" type="range" min="30" max="300" value="100" aria-label="Zoom"><span id="zoomLabel">100%</span><input id="pct" type="number" min="-100" max="100" step="0.1" value="0"><button id="minusPct"></button><button id="plusPct"></button><button id="preview"></button><button id="clear"></button></div>
</section><div class="row" id="mapHeader"><select id="categoryPick"></select><select id="tables"></select><select id="viewMode" aria-label="Map view"><option value="table">ตาราง</option><option value="2d">กราฟ 2D</option><option value="3d">กราฟ 3D</option></select><select id="gesturePick" aria-label="Gesture mode"><option value="pan">เลื่อน</option><option value="select">เลือกช่อง</option><option value="zoom">ซูม</option></select><button id="fitGrid"></button><button id="mapTools"></button><button id="undoDraft"></button></div><div id="editorBar" hidden></div>
<div id="grid"></div><section id="graphStage" hidden><div id="graphTop"><button id="graphPrev" type="button">◀</button><span id="graphRowLabel"></span><button id="graphNext" type="button">▶</button><span id="graphTip"></span><button id="graphLower45" type="button" hidden>−</button><button id="graphRaise45" type="button" hidden>+</button><button id="graphReset" type="button" hidden></button></div><div id="graphViewport"><canvas id="graphCanvas" aria-label="Interactive ECU map graph"></canvas></div><div id="graphRange" hidden></div><p id="graphStatus"></p></section><footer id="workspaceFooter"><p id="stat"></p><p id="detail"></p><p id="draft"></p><p id="lock"></p></footer><section id="binConfirm" hidden role="dialog" aria-modal="true" style="position:fixed;left:50%;top:50%;transform:translate(-50%,-50%);width:min(520px,88vw);max-height:90vh;z-index:60;background:#132333;border:1px solid var(--phi-accent);border-radius:14px;padding:13px;overflow:auto;box-shadow:0 0 0 100vmax #0008"><h3 id="binDialogTitle" style="margin:0 0 8px;color:var(--phi-accent)"></h3><label id="binNameLabel" for="binName"></label><div class="row" style="margin:5px 0 10px"><input id="binName" maxlength="110" autocomplete="off" spellcheck="false" style="flex:1;min-width:0;user-select:text;-webkit-user-select:text"><span id="binFileExt">.bin</span></div><p id="binConfirmText" style="font-size:11px;margin-bottom:10px"></p><p id="binNameError" style="color:#ffbc85;margin-bottom:6px"></p><div class="row"><button id="binCancel"></button><button id="binAccept"></button></div></section><section id="toolsPanel" hidden role="dialog" aria-modal="true" aria-labelledby="toolsTitle"><div id="toolsCard"><div class="row"><h2 id="toolsTitle" style="flex:1"></h2><button id="toolsClose" type="button"></button></div><p id="toolsHelp"></p><div class="row"><select id="toolOperation" aria-label="Map tool"></select><div id="toolValueRow" class="row"><label id="toolValueLabel" for="toolNumber"></label><input id="toolNumber" type="number" step="any" inputmode="decimal" value="0"></div><div id="toolReferenceRow" class="row" hidden><label id="toolReferenceLabel" for="toolReferenceFile"></label><input id="toolReferenceFile" type="file" accept=".bin,application/octet-stream"><span id="toolReferenceStatus"></span></div></div><p id="toolExplain"></p><div class="row"><button id="toolApply" type="button"></button></div></div></section><div class="hidden"><span id="sub"></span><span id="choose"></span><span id="desc"></span><span id="modehint"></span></div><div id="cloudModal" class="hidden"><section class="cloudPanel" role="dialog" aria-modal="true"><div class="row"><h2 id="cloudTitle" style="flex:1"></h2><button id="lambdaCloud">AFR / λ</button><button id="cloudBack"></button><button id="cloudClose"></button></div><details id="cloudConfig"><summary id="configTitle"></summary><div class="row"><input id="cloudBase" type="url" placeholder="https://…"><input id="cloudKey" type="password" autocomplete="off"><button id="connectCloud"></button><button id="forget"></button></div></details><div class="row"><input id="modelSearch" type="search"><button id="refreshCloud"></button></div><div id="ecuMatchRow" class="row"><label id="ecuMatchLabel" for="ecuMatchInput"></label><input id="ecuMatchInput" autocomplete="off" spellcheck="false" autocapitalize="characters" placeholder="ECU code"><button id="ecuMatchBtn" type="button"></button></div><p id="ecuMatchStatus" role="status"></p><p id="cloudStatus" role="status"></p><div id="modelFilters"><select id="familyFilter"></select><div id="azIndex"></div></div><p id="modelCount"></p><div id="modelList" class="modelList"></div><div id="modelDetail" class="hidden"><p id="modelName"></p><div id="pairChoices"></div><div id="fileChoices" hidden><label id="binLabel"></label><select id="cloudBin"></select><label id="xdfLabel"></label><select id="cloudXdf"></select><label id="stockLabel"></label><select id="cloudStock"></select><div class="row"><button id="loadPair"></button><button id="flashCloud"></button></div></div><details><summary id="uploadTitle"></summary><input id="uploadFile" type="file" accept=".bin,.xdf"><button id="uploadButton"></button></details></div><details id="archivePanel"><summary id="archiveTitle"></summary><input id="archiveFile" type="file" accept=".zip,application/zip"><button id="archiveButton"></button><p id="archiveHint"></p></details></section></div><section id="lambdaPanel" hidden><button id="lambdaClose" style="float:right"></button><h2>AFR / Lambda</h2><p id="lambdaHint"></p><label><span id="lambdaLabel"></span><input id="afrRead" inputmode="decimal" placeholder="13.0"></label><label><span id="scaleLabel"></span><input id="afrScale" inputmode="decimal" placeholder="14.7"></label><output id="lambdaOut"></output><p id="lambdaInfo"></p></section><section id="flashPanel" hidden aria-modal="true" role="dialog"><div class="row"><h2 id="flashTitle" style="flex:1"></h2><button id="flashClose"></button></div><div id="flashVehicle" class="flashBox"></div><p id="flashWarning" class="flashWarn"></p><label for="flashECU" id="flashECULabel"></label><input id="flashECU" type="text" autocomplete="off" autocapitalize="characters" placeholder="30400-…"><label for="flashSource" id="flashSourceLabel"></label><select id="flashSource"></select><div id="flashFileArea"><label for="flashFile" id="flashFileLabel"></label><input id="flashFile" type="file" accept=".bin,application/octet-stream"></div><p id="flashHint" class="flashWarn"></p><div class="row"><button id="flashCheck"></button></div><div class="flashBox" aria-live="polite"><pre id="flashResult"></pre></div><div class="flashBox"><strong id="flashProtocolTitle"></strong><pre id="flashProtocol"></pre></div></section><script>
'use strict';
const $=id=>document.getElementById(id);let th=__TH__;const tr=(a,b)=>th?a:b;document.documentElement.lang=th?'th':'en';
const words={sub:tr('วิเคราะห์ตารางออฟไลน์ • รุ่นทดลอง','Offline calibration review • Preview'),l1:tr('BIN ที่ใช้งาน','Current BIN'),l2:tr('BIN อ้างอิง (ไม่บังคับ)','Reference BIN (optional)'),l3:'XDF',choose:tr('เลือกหมวดและตาราง','Choose category and table'),current:tr('ปัจจุบัน','Current'),reference:tr('อ้างอิง','Reference'),delta:tr('ส่วนต่าง %','Delta %'),modehint:tr('แตะช่องเพื่อเลือก • ลากเพื่อเลื่อน • + / − ซูม','Tap cells to select • drag to scroll • + / − zoom'),preview:tr('ทดลองเปลี่ยน %','Preview change %'),clear:tr('ล้างการเลือก','Clear selection'),lock:tr('ร่างเท่านั้น • ห้ามแฟลช BIN ที่ยังไม่ตรวจสอบ','Draft only • Do not flash unverified BIN')};Object.assign(words,{files:tr('ไฟล์ BIN / XDF','BIN / XDF files'),selectMode:tr('เลือกช่อง','Select'),panMode:tr('เลื่อน','Pan'),minusPct:'−%',plusPct:'+%',offline:tr('ออฟไลน์ • จำลองเท่านั้น','OFFLINE • Preview only')});Object.keys(words).forEach(k=>$(k).textContent=words[k]);$('pct').setAttribute('aria-label',tr('เปอร์เซ็นต์ที่ต้องการจำลอง','Preview percentage'));$('tables').setAttribute('aria-label',words.choose);
let bin=null,stock=null,tables=[],mode='current',chosen=new Set(),scale=1,pan=false;
let edits=new Map(),history=[],pairIdentity=null;


/* Live Tune capability gates — informational only, never write ECU or RAM. */
function updateLiveTuneGate(model){
 $('liveTuneTitle').textContent=tr('Live Tune • ตรวจความพร้อม','Live Tune • readiness');
 $('liveTuneStatus').textContent=tr('ยังไม่เปิดใช้งาน','Not enabled');
 const checks=[
   [tr('รหัส ECU','ECU identity'),model
       ?tr('ทราบจากคลัง: ','Catalog ID: ')+(model.ecuCode||model.id||'—')+tr(' • ยังไม่อ่านยืนยันจากรถ',' • not verified from vehicle')
       :tr('ยังไม่ได้เลือกรถ','Vehicle not selected')],
   [tr('การสื่อสาร ECU','ECU communication'),
       tr('ต้องยืนยันเฟรมตอบกลับจริงและข้อมูลเซนเซอร์สด','Requires verified ECU replies and live sensors')],
   [tr('เขียนตารางลง RAM','RAM calibration access'),
       tr('ไม่พบโปรโตคอลที่ยืนยันสำหรับ ECU นี้ • ปิดคำสั่งเขียน','No verified ECU RAM-write protocol • write disabled')],
   [tr('ตรวจ AFR จริง','Real AFR reference'),
       tr('ต้องมี Wideband ที่สอบเทียบแล้วก่อนจูนจริง','Calibrated wideband needed before actual tuning')]
 ];
 const list=$('liveTuneChecks');list.replaceChildren();
 for(const [label,detail] of checks){
    const card=document.createElement('div');card.className='liveCheck';card.setAttribute('role','listitem');
    const title=document.createElement('strong'),value=document.createElement('span');
    title.textContent=label;value.textContent=detail;card.append(title,value);list.append(card);
 }
 $('liveTuneNote').textContent=tr('โหมดนี้ใช้ตรวจความพร้อมเท่านั้น • ปรับตารางได้เป็นร่าง ไม่ส่งคำสั่งเขียน ECU หรือ Flash • ยังไม่เปิดการเขียน ECU สด','Readiness review only • editing stays in draft; no ECU RAM/flash writes • live ECU writes are not enabled.');
}

let activeIdentitySource='offline';
function updateVehicleIdentity(m,source='offline'){
 if(m)activeIdentitySource=source;
 const root=$('vehicleIdentity');root.classList.toggle('unselected',!m);
 if(!m){$('vehicleTitle').textContent=tr('ยังไม่เลือกรถ','No vehicle selected');$('vehicleMeta').textContent=tr('เลือกคู่ BIN/XDF ก่อนสร้างร่าง','Choose a BIN/XDF pair');$('vehicleVerify').textContent='';updateLiveTuneGate(null);return}
 $('vehicleTitle').textContent=m.name||m.id||tr('ไม่ทราบรุ่น','Unknown model');
 $('vehicleMeta').textContent='ID: '+(m.id||'—')+'   •   ECU: '+(m.ecuCode||'—');
 $('vehicleVerify').textContent=source==='sim'?tr('จำลอง • ไม่ใช่ ECU สด','SIM • Not live ECU'):source==='local'?tr('ไฟล์จากเครื่อง • ตรวจรหัสเอง','Local files • Verify ID'):(__LIVE_CONNECTED__&&m.ecuCode===decode64('__LIVE_CODE_B64__')?tr('ตรง ECM-ID • ร่างไฟล์เท่านั้น','ECM-ID match • draft only'):tr('จากคลัง • ตรวจรหัสจริง','Catalog only • Verify ECU ID'));
 updateLiveTuneGate(m);
}
updateVehicleIdentity(null);
$('vehicleIdentity').onclick=()=>{if(!(__AUTO_ADV__&&!__BROWSE__))openCloud()};
function mapTransform(op,arg,selected,rows,cols,source,reference){
 const cells=[...selected].filter(i=>Number.isInteger(i)&&i>=0&&i<rows*cols),result=new Map();
 const at=(r,c)=>source[r*cols+c],ok=v=>typeof v==='number'&&Number.isFinite(v);
 if(['offset','multiply','divide','scale','fill','copyCompare'].includes(op)){
  for(const i of cells){const v=source[i];if(!ok(v))continue;let x=v;
   if(op==='offset')x=v+arg;else if(op==='multiply')x=v*arg;else if(op==='divide')x=v/arg;
   else if(op==='scale')x=v*arg/100;else if(op==='fill')x=arg;else if(op==='copyCompare')x=reference?.[i];
   if(ok(x))result.set(i,x);
  }
 }else if(op==='smooth'){
  for(const i of cells){const r=Math.floor(i/cols),c=i%cols;let sum=0,weight=0;
   for(let dr=-1;dr<=1;dr++)for(let dc=-1;dc<=1;dc++){
    const y=r+dr,x=c+dc;if(y<0||x<0||y>=rows||x>=cols)continue;
    const v=at(y,x);if(!ok(v))continue;
    const w=dr===0&&dc===0?4:(dr===0||dc===0?2:1);sum+=v*w;weight+=w;
   }
   if(weight>0)result.set(i,sum/weight);
  }
 }else if(op==='interpolateX'){
  const grouped=new Map();for(const i of cells){const r=Math.floor(i/cols);if(!grouped.has(r))grouped.set(r,[]);grouped.get(r).push(i%cols)}
  for(const [r,cs] of grouped){const l=Math.min(...cs),h=Math.max(...cs),vl=at(r,l),vh=at(r,h);if(l===h||!ok(vl)||!ok(vh))continue;
   for(const c of cs)result.set(r*cols+c,vl+(vh-vl)*(c-l)/(h-l));
  }
 }else if(op==='interpolateY'){
  const grouped=new Map();for(const i of cells){const c=i%cols;if(!grouped.has(c))grouped.set(c,[]);grouped.get(c).push(Math.floor(i/cols))}
  for(const [c,rs] of grouped){const l=Math.min(...rs),h=Math.max(...rs),vl=at(l,c),vh=at(h,c);if(l===h||!ok(vl)||!ok(vh))continue;
   for(const r of rs)result.set(r*cols+c,vl+(vh-vl)*(r-l)/(h-l));
  }
 }else if(op==='interpolateXY'&&cells.length){
  const rr=cells.map(i=>Math.floor(i/cols)),cc=cells.map(i=>i%cols),r0=Math.min(...rr),r1=Math.max(...rr),c0=Math.min(...cc),c1=Math.max(...cc);
  if(r0===r1)return mapTransform('interpolateX',arg,cells,rows,cols,source,reference);
  if(c0===c1)return mapTransform('interpolateY',arg,cells,rows,cols,source,reference);
  const a=at(r0,c0),b=at(r0,c1),c=at(r1,c0),d=at(r1,c1);
  if([a,b,c,d].every(ok))for(const i of cells){const r=Math.floor(i/cols),col=i%cols,x=(col-c0)/(c1-c0),y=(r-r0)/(r1-r0);
   result.set(i,a*(1-x)*(1-y)+b*x*(1-y)+c*(1-x)*y+d*x*y);
  }
 }
 return result;
}

const toolSpecs=[
 ['offset','บวก / ลบ (Offset ±)','Offset (+/−)',true,'เพิ่มหรือลบค่าตามตัวเลขที่กรอก','Add or subtract a fixed amount'],
 ['multiply','คูณ (Multiply)','Multiply',true,'คูณค่าที่เลือกด้วยตัวเลข','Multiply selected values'],
 ['divide','หาร (Divide)','Divide',true,'หารค่าที่เลือก ห้ามใช้ 0','Divide selected values; divisor cannot be zero'],
 ['scale','สเกลตาม % (Scale by %)','Scale by %',true,'100% เท่าเดิม • 110% เพิ่ม 10% • 90% ลด 10%','100% unchanged • 110% adds 10% • 90% subtracts 10%'],
 ['copyCompare','คัดลอกจาก BIN อ้างอิง','Copy from reference',false,'คัดลอกค่าจาก BIN อ้างอิงเฉพาะช่องที่เลือก','Copy selected cell values from the reference BIN'],
 ['fill','เติมค่าที่กำหนด','Fill with value',true,'กำหนดค่าทั้งหมดในช่องที่เลือก','Fill selected cells with one value'],
 ['smooth','เกลี่ยค่า (Smooth)','Smooth',false,'ค่าเฉลี่ยถ่วงน้ำหนักรอบช่อง 3×3 แก้เฉพาะช่องที่เลือก','Weighted 3×3 smoothing; selected cells only'],
 ['interpolateX','แทรกค่าแนวนอน (X)','Interpolate X',false,'ไล่ค่าระหว่างจุดแรกและสุดท้ายของแต่ละแถวที่เลือก','Interpolate between endpoints of each selected row'],
 ['interpolateY','แทรกค่าแนวตั้ง (Y)','Interpolate Y',false,'ไล่ค่าระหว่างจุดแรกและสุดท้ายของแต่ละคอลัมน์','Interpolate between endpoints of each selected column'],
 ['interpolateXY','แทรกค่าทั้ง X/Y (XY)','Interpolate XY',false,'ใช้ค่าที่ 4 มุมคำนวณ Bilinear ตามตำแหน่งช่อง ไม่ใช่ตำแหน่งแกนจริง','Bilinear interpolation from four corners using cell-index spacing']
];
for(const [id,thLabel,enLabel] of toolSpecs){let option=document.createElement('option');option.value=id;option.textContent=tr(thLabel,enLabel);$('toolOperation').append(option)}
$('mapTools').textContent=tr('เครื่องมือ ▼','Tools ▼');
$('toolsTitle').textContent=tr('เครื่องมือปรับตาราง (ร่าง)','Map editing tools (draft)');
$('toolsClose').textContent=tr('ปิด','Close');
$('toolApply').textContent=tr('ใช้กับช่องที่เลือก','Apply to selected cells');
$('toolsHelp').textContent=tr('เลือกช่องในตารางก่อน • ทำกับร่างเท่านั้น • กดย้อนกลับเพื่อคืนค่า','Select cells in the map • Draft only • Use Undo to revert');
let lastToolOperation='offset';
$('toolReferenceLabel').textContent=tr('BIN อ้างอิง','Reference BIN');
$('toolReferenceFile').onchange=async()=>{const f=$('toolReferenceFile').files?.[0];if(!f)return;
 if(!bin||f.size!==bin.byteLength||f.size>16*1024*1024){$('toolReferenceStatus').textContent=tr('ขนาด BIN ต้องตรงกับไฟล์ที่เปิด','BIN size must match current file');return}
 try{const bytes=await f.arrayBuffer();if(bytes.byteLength!==bin.byteLength)throw Error('size');stock=bytes;render();$('toolReferenceStatus').textContent=f.name+' • '+f.size+' B';}catch(e){$('toolReferenceStatus').textContent=tr('อ่าน BIN ไม่สำเร็จ','Cannot read BIN')}
};
function showToolDetails(){const spec=toolSpecs.find(x=>x[0]===$('toolOperation').value);if(!spec)return;
 $('toolValueRow').hidden=!spec[3];$('toolReferenceRow').hidden=spec[0]!=='copyCompare';$('toolValueLabel').textContent=spec[0]==='scale'?'%':tr('ค่าที่ใช้','Value');
 $('toolReferenceStatus').textContent=stock&&stock!==bin?tr('โหลด BIN เปรียบเทียบแล้ว','Reference BIN loaded'):tr('เลือก BIN อ้างอิงจากเครื่อง (ต้องขนาดเท่ากัน)','Choose a same-size reference BIN');
 if(spec[0]!==lastToolOperation){$('toolNumber').value=spec[0]==='scale'?'100':['multiply','divide'].includes(spec[0])?'1':'0';lastToolOperation=spec[0]}
 $('toolExplain').textContent=tr(spec[4],spec[5]);
 if(spec[0]==='scale'&&$('toolNumber').value==='0')$('toolNumber').value='100';
}
$('toolOperation').onchange=showToolDetails;
$('mapTools').onclick=()=>{showToolDetails();$('toolsPanel').hidden=false};
$('toolsClose').onclick=()=>{$('toolsPanel').hidden=true};
$('toolsPanel').onclick=e=>{if(e.target===$('toolsPanel'))$('toolsPanel').hidden=true};
function validDraftValue(t,v){
 if(!Number.isFinite(v)||!t.ab||!Number.isFinite(t.ab[0])||t.ab[0]===0)return false;
 const raw=(v-t.ab[1])/t.ab[0],signed=Boolean(t.f&1),bits=t.bits;
 const min=signed?-(2**(bits-1)):0,max=signed?(2**(bits-1)-1):(2**bits-1);
 return Number.isFinite(raw)&&raw>=min-1e-7&&raw<=max+1e-7;
}
function applyMapTool(){
 const t=tables[Number($('tables').value)],op=$('toolOperation').value,spec=toolSpecs.find(s=>s[0]===op);
 if(!t||!bin||!chosen.size||!spec||mode!=='current'){$('toolsPanel').hidden=true;$('draft').textContent=tr('เลือกช่องในตารางปัจจุบันก่อน','Select cells in Current map first');return}
 const input=$('toolNumber').value.trim().replace(',','.'),
       numeric=/^[+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?$/i.test(input),arg=spec[3]?Number(input):0;
 if(spec[3]&&(!numeric||!Number.isFinite(arg)||Math.abs(arg)>1e6||(op==='divide'&&arg===0)||(op==='scale'&&(arg<0||arg>1000)))){
  $('toolExplain').textContent=tr('ตัวเลขไม่ถูกต้อง: ห้ามหารด้วย 0 • สเกลต้องอยู่ 0–1000%','Invalid number: cannot divide by zero • scale 0–1000%');return;
 }
 if(op==='copyCompare'&&(!stock||stock.byteLength!==bin.byteLength)){
  $('toolExplain').textContent=tr('ยังไม่มี BIN อ้างอิงขนาดเท่ากัน','No equal-size reference BIN');return;
 }
 const snapshot=Array.from({length:t.r*t.c},(_,i)=>currentValue(t,i)),
       refs=op==='copyCompare'?Array.from({length:t.r*t.c},(_,i)=>value(t,stock,i)):null;
 const calculated=mapTransform(op,arg,chosen,t.r,t.c,snapshot,refs);
 const batch=[];let skipped=0;
 for(const [i,v] of calculated){
  const before=snapshot[i],original=value(t,bin,i);
  if(!Number.isFinite(before)||!Number.isFinite(original)||!validDraftValue(t,v)){skipped++;continue}
  if(Math.abs(v-before)<1e-9)continue;
  const key=editKey(t,i);batch.push([key,edits.get(key)]);
  if(Math.abs(v-original)<1e-9)edits.delete(key);
  else edits.set(key,{table:t.name,offset:t.a,bits:t.bits,row:Math.floor(i/t.c),column:i%t.c,index:i,original,value:v});
 }
 if(batch.length){history.push(batch);if(history.length>100)history.shift()}
 $('toolsPanel').hidden=true;render();
 $('draft').textContent=batch.length?tr('แก้ร่าง ','Draft changed ')+batch.length+tr(' ช่อง',' cells')+(skipped?' • '+skipped+tr(' ช่องเกินช่วง XDF',' outside XDF range'):''):tr('ไม่มีค่าที่เปลี่ยนหรือเกินช่วง XDF','No changes or values outside XDF range');
}
$('toolApply').onclick=applyMapTool;

const editKey=(t,i)=>t.a+':'+t.bits+':'+i;
function currentValue(t,i){return edits.get(editKey(t,i))?.value ?? value(t,bin,i)}
function resetDraft(){edits.clear();history=[];pairIdentity=null}
function changeDraft(p){let t=tables[Number($('tables').value)];if(!t||!bin||!chosen.size||!Number.isFinite(p)||Math.abs(p)>100||mode!=='current'){$('draft').textContent=tr('เลือกช่องในตารางปัจจุบันก่อน','Select cells in Current table first');return}
let changes=[];for(const i of chosen){const old=currentValue(t,i),original=value(t,bin,i);if(!Number.isFinite(old)||!Number.isFinite(original))continue;let v=old*(1+p/100);if(!Number.isFinite(v))continue;const k=editKey(t,i);changes.push([k,edits.get(k)]);if(Math.abs(v-original)<1e-9)edits.delete(k);else edits.set(k,{table:t.name,offset:t.a,bits:t.bits,row:Math.floor(i/t.c),column:i%t.c,index:i,original,value:v})}if(changes.length)history.push(changes);render();$('draft').textContent=tr('แก้ค่าร่างแล้ว • ต้นฉบับไม่เปลี่ยน','Draft changed • original unchanged')}
async function saveDraft(filename){if(!edits.size||!pairIdentity){$('draft').textContent=tr('ยังไม่มีค่าร่างที่บันทึกได้','No draft changes to save');return}const payload=JSON.stringify({format:'PhiLin Tune Draft v1',created:new Date().toISOString(),source:__AUTO_ADV__?'SIM':'CATALOG',pair:pairIdentity,flashable:false,changes:[...edits.values()]},null,2);try{let ok=window.webkit?.messageHandlers?.tuneDraft?await window.webkit.messageHandlers.tuneDraft.postMessage(JSON.stringify({name:filename,data:payload})):window.TuneCloud?.saveDraft(JSON.stringify({name:filename,data:payload}));if(!ok)throw Error('save');$('draft').textContent=tr('บันทึกไฟล์ร่างแล้ว • ไม่ใช่ BIN สำหรับแฟลช','Draft saved • not a flashable BIN')}catch(e){$('draft').textContent=tr('บันทึกไม่สำเร็จ','Save failed')}}

function msg(s){$('notice').textContent=s}
function n(v,d=0){return v==null||v===''?d:Number(v)}
function axis(t,k){return Array.from(t.children).find(e=>e.tagName==='XDFAXIS'&&e.getAttribute('id')===k)}
function repairThai(s){return String(s||'').replace(/[\u00a1-\u00fb]+/g,m=>{try{const v=new TextDecoder('windows-874').decode(Uint8Array.from(m,c=>c.charCodeAt(0)));return /[\u0e01-\u0e5b]/.test(v)&&!v.includes('�')?v:m}catch(e){return m}})}
function labelXDF(s){s=repairThai(s);const pairs=[['ปลดรอบ','Rev limiter'],['น้ำมัน','Fuel'],['แกน','Axis'],['ชดเชย','Compensation'],['ไฟจุดระเบิด','Ignition'],['ไฟ','Ignition'],['รหัสกล่อง','ECU code']];if(!th)for(const [a,b] of pairs)s=s.split(a).join(b);if(th){const cats={'Limiters':'จำกัดรอบ','Fuel':'น้ำมัน','Ignition':'ไฟจุดระเบิด','Axes':'แกนตาราง','Corrections':'ค่าชดเชย','Sensors':'เซนเซอร์'};s=cats[s]||s}return s}
function val(e,k,d=''){return e?.querySelector(k)?.textContent||d}
function linear(s){s=s.toUpperCase().replace(/[\s()]/g,'');let m=s.match(/^X(?:([*/])([+-]?\d*\.?\d+))?([+-]\d*\.?\d+)?$/);if(!m)return null;let a=m[1]==='/'?1/Number(m[2]):m[1]==='*'?Number(m[2]):1,b=Number(m[3]||0);return Number.isFinite(a)&&Number.isFinite(b)?[a,b]:null}
function parse(txt){let d=new DOMParser().parseFromString(txt,'application/xml');if(d.querySelector('parsererror')||d.documentElement.tagName!=='XDFFORMAT')throw Error(tr('XDF ไม่ถูกต้อง','Invalid XDF'));let h=d.querySelector('XDFHEADER BASEOFFSET');if(n(h?.getAttribute('offset'))!==0)throw Error(tr('ยังไม่รองรับ Base offset','Base offset unsupported'));let cats={};d.querySelectorAll('XDFHEADER CATEGORY').forEach(e=>cats[n(e.getAttribute('index'))]=e.getAttribute('name'));let out=[];d.querySelectorAll('XDFTABLE').forEach(t=>{let z=axis(t,'z'),e=z?.querySelector('EMBEDDEDDATA');if(!e)return;let a=n(e.getAttribute('mmedaddress'),-1),bits=n(e.getAttribute('mmedelementsizebits')),r=n(e.getAttribute('mmedrowcount'),n(val(axis(t,'y'),'indexcount'),1)),c=n(e.getAttribute('mmedcolcount'),n(val(axis(t,'x'),'indexcount'),1)),f=n(e.getAttribute('mmedtypeflags')),eq=z.querySelector('MATH')?.getAttribute('equation')||'X';let ab=linear(eq);if(![8,16].includes(bits)||!Number.isInteger(a)||a<0||r<1||c<1||r*c>10000||!Number.isInteger(r)||!Number.isInteger(c)||f>3||(!e.hasAttribute('mmedtypeflags')&&bits===16)||n(e.getAttribute('mmedmajorstridebits'))!==0||n(e.getAttribute('mmedminorstridebits'))!==0||!ab)return;let cat=n(t.querySelector('CATEGORYMEM')?.getAttribute('category'),0)-1;out.push({name:labelXDF(val(t,'title','Table')),desc:repairThai(val(t,'description')),cat:labelXDF(cats[cat])||tr('ไม่ระบุหมวด','Uncategorized'),a,bits,r,c,f,eq,ab,axes:['x','y'].map(k=>{let e=axis(t,k)?.querySelector('EMBEDDEDDATA');return n(e?.getAttribute('mmedaddress'),-1)})})});return out}
function value(t,b,i){if(!b||b.byteLength!==bin?.byteLength||t.a+(i+1)*t.bits/8>b.byteLength)return null;let v=new DataView(b),o=t.a+i*t.bits/8,raw=t.bits===8?(t.f&1?v.getInt8(o):v.getUint8(o)):(t.f&1?v.getInt16(o,!!(t.f&2)):v.getUint16(o,!!(t.f&2)));return raw*t.ab[0]+t.ab[1]}
function fmt(x){return x==null||!Number.isFinite(Number(x))?'—':Number(Number(x).toFixed(2)).toString()}
function axisVal(t,k,i,b){let a=tables.find(v=>v.a===t.axes[k]&&v.r*v.c===(k===0?t.c:t.r));return a?fmt(value(a,b,i)):'#'+(i+1)}

/* 2D & isometric 3D calibration graphs: read-only values with draft-edit overlay */
const DEFAULT_YAW44=-.70,DEFAULT_PITCH44=.70;let graphViewMode='table',graphRow=0,graphYaw=DEFAULT_YAW44,graphPitch=DEFAULT_PITCH44,graphZoom=1,graphPoints=[],graphDrag=null,graphFrame=0,graphSpan=1;let graphEdit45=false,graphSurface46=null;
const graphCanvas=$('graphCanvas');
const graphAccent=()=>getComputedStyle(document.documentElement).getPropertyValue('--phi-accent').trim()||'#33d499';
function graphModel(){
 const t=tables[Number($('tables').value)];if(!t||!bin)return null;
 const vals=Array.from({length:t.r*t.c},(_,i)=>{const v=mode==='reference'?value(t,stock,i):currentValue(t,i);
  if(mode!=='delta')return v;const old=value(t,stock,i);return old===null||old===0||!Number.isFinite(v)?null:(v-old)/Math.abs(old)*100;
 });
 const nums=vals.filter(Number.isFinite),a=nums.length?Math.min(...nums):0,b=nums.length?Math.max(...nums):1;
 const gap=Math.max((b-a)*.1,Math.abs(b)*.03,Math.abs(t.ab?.[0]||1)*2,.005);
 return {t,vals,lo:a-gap,hi:b+gap,min:a,max:b};
}
function graphStatusMessage(t,idx){
 if(!t||idx===undefined||idx===null)return tr('แตะจุดแล้วลากขึ้น/ลงเพื่อปรับร่าง','Tap point and drag vertically to edit draft');
 const r=Math.floor(idx/t.c),c=idx%t.c;
 return 'X: '+axisVal(t,0,c,bin)+' • Y: '+axisVal(t,1,r,bin)+' • Z: '+fmt(currentValue(t,idx))+' • '+tr('ร่างเท่านั้น','Draft only');
}
function graphCanvasContext(){
 const box=$('graphViewport').getBoundingClientRect(),w=Math.max(1,box.width),h=Math.max(1,box.height),dpr=Math.min(2,window.devicePixelRatio||1);
 const pw=Math.round(w*dpr),ph=Math.round(h*dpr);
 if(graphCanvas.width!==pw||graphCanvas.height!==ph){graphCanvas.width=pw;graphCanvas.height=ph}
 const ctx=graphCanvas.getContext('2d');ctx.setTransform(pw/w,0,0,ph/h,0,0);ctx.clearRect(0,0,w,h);
 const grad=ctx.createLinearGradient(0,0,w,h);grad.addColorStop(0,'#102a35');grad.addColorStop(1,'#071520');ctx.fillStyle=grad;ctx.fillRect(0,0,w,h);return {ctx,w,h};
}
function graphDot(ctx,p,sel){ctx.beginPath();ctx.arc(p.x,p.y,sel?6:graphViewMode==='3d'?2.2:4.6,0,Math.PI*2);ctx.fillStyle=sel?'#ffcd85':graphAccent();ctx.fill();if(sel){ctx.strokeStyle='#082032';ctx.lineWidth=2;ctx.stroke()}}
function drawMapGraph(){
 if(graphViewMode==='table')return;
 $('grid').hidden=true;$('graphStage').hidden=false;
 const map=graphModel();if(!map){$('graphStatus').textContent=tr('เลือกไฟล์รถและตารางก่อน','Choose vehicle and map first');return}
 const t=map.t;
 if(mode!=='current'&&(!stock||stock.byteLength!==bin.byteLength)){$('graphStatus').textContent=tr('ต้องมี BIN อ้างอิงขนาดตรงกัน','Reference BIN size mismatch');return}
 $('stat').textContent=t.r+' × '+t.c+' • '+tr('แก้ไขร่าง ','Draft edits ')+edits.size;
 const line=graphViewMode==='2d'||t.r===1||t.c===1,count=t.c>1?t.c:t.r;
 $('graphReset').hidden=line;$('graphRange').hidden=line;if(!line)updateGraphRange44(map);
 const editable3D=graphViewMode==='3d'&&mode==='current',active3D=editable3D&&graphEdit45;
 $('graphLower45').hidden=$('graphRaise45').hidden=!active3D;
 $('graphLower45').disabled=$('graphRaise45').disabled=!chosen.size;
 $('graphLower45').setAttribute('aria-label',tr('ลดค่าจุด','Lower selected'));$('graphRaise45').setAttribute('aria-label',tr('เพิ่มค่าจุด','Raise selected'));
 graphRow=Math.max(0,Math.min(t.r-1,graphRow));
 $('graphPrev').hidden=!line||t.c===1;$('graphNext').hidden=!line||t.c===1;
 $('graphRowLabel').textContent=line?(t.c===1?tr('เส้นโค้ง 2D','2D curve'):tr('แถว ','Row ')+(graphRow+1)+' / '+t.r+' • '+axisVal(t,1,graphRow,bin)):tr('พื้นผิว 3D','3D surface')+' • '+t.r+' × '+t.c;
 $('graphTip').textContent=active3D?tr('ลากกรอบเลือกจุด • 2 นิ้วซูม','Drag to select points • Pinch'):tr('ลากหมุน • 2 นิ้วซูม','Drag to rotate • Pinch to zoom');
 const {ctx,w,h}=graphCanvasContext(),span=Math.max(.000001,map.hi-map.lo);graphSpan=span;
 graphSurface46=null;graphPoints=[];ctx.save();ctx.translate(w/2,h/2);ctx.scale(graphZoom,graphZoom);ctx.translate(-w/2,-h/2);ctx.font='11px -apple-system,Roboto,sans-serif';ctx.textBaseline='middle';
 if(line){
  const left=58,right=22,top=26,bottom=42,bw=Math.max(10,w-left-right),bh=Math.max(10,h-top-bottom);
  const point=(k,v)=>({x:left+(count<2?.5:k/(count-1))*bw,y:top+(1-(v-map.lo)/span)*bh});
  ctx.strokeStyle='rgba(132,182,161,.18)';ctx.fillStyle='#bed8cf';ctx.lineWidth=1;ctx.textAlign='right';
  for(let j=0;j<5;j++){let y=top+bh*j/4;ctx.beginPath();ctx.moveTo(left,y);ctx.lineTo(w-right,y);ctx.stroke();ctx.fillText(fmt(map.hi-j*span/4),left-8,y)}
  for(let k=0;k<count;k++){const i=t.c>1?graphRow*t.c+k:k,v=map.vals[i];if(Number.isFinite(v))graphPoints.push({...point(k,v),i})}
  if(graphPoints.length){ctx.beginPath();graphPoints.forEach((p,k)=>{if(k)ctx.lineTo(p.x,p.y);else ctx.moveTo(p.x,p.y)});ctx.strokeStyle=graphAccent();ctx.lineWidth=2.8;ctx.stroke();
   ctx.globalAlpha=.10;ctx.lineTo(graphPoints.at(-1).x,top+bh);ctx.lineTo(graphPoints[0].x,top+bh);ctx.closePath();ctx.fillStyle=graphAccent();ctx.fill();ctx.globalAlpha=1;
  }
  ctx.fillStyle='#c3ded2';ctx.textAlign='center';const ticks=Math.min(6,count-1);
  for(let k=0;k<=ticks;k++){const ix=Math.round(k*Math.max(0,count-1)/Math.max(1,ticks)),x=left+(count<2?.5:ix/(count-1))*bw;ctx.fillText(axisVal(t,t.c>1?0:1,ix,bin),x,top+bh+17)}
  for(const p of graphPoints)graphDot(ctx,p,chosen.has(p.i));ctx.textAlign='left';ctx.fillText(mode==='delta'?'Δ%':'Z',8,12);
 }else{
  drawSurface43(ctx,w,h,map);
 }
 ctx.restore();
 graphPoints=graphPoints.map(p=>({...p,x:w/2+(p.x-w/2)*graphZoom,y:h/2+(p.y-h/2)*graphZoom}));

 if(graphDrag?.marquee&&graphDrag.moved){const {x,y,ex,ey}=graphDrag;ctx.fillStyle='rgba(94,186,245,.13)';ctx.strokeStyle='#80d5ff';ctx.lineWidth=1.2;ctx.setLineDash([4,3]);ctx.fillRect(Math.min(x,ex),Math.min(y,ey),Math.abs(ex-x),Math.abs(ey-y));ctx.strokeRect(Math.min(x,ex),Math.min(y,ey),Math.abs(ex-x),Math.abs(ey-y));ctx.setLineDash([])}
 $('graphStatus').textContent=chosen.size>1&&graphViewMode==='3d'?tr('เลือก ','Selected ')+chosen.size+tr(' จุด • กด + / − หรือเครื่องมือ',' points • use + / − or Tools'):chosen.size?graphStatusMessage(t,[...chosen].find(i=>i<t.r*t.c)):active3D?tr('ลากกรอบครอบจุดที่ต้องการ แล้วกด + / −','Drag a box around points, then use + / −'):line?tr('แตะจุดเพื่อปรับค่า','Tap a point to adjust'):tr('เลือกโหมดเลือกช่องเพื่อปรับค่า','Choose Select points to edit');
}
/* Original PhiLin filled surface: orthographic camera, actual XDF labels, depth-sorted mesh. */
function surfaceProjector(w,h,yaw,pitch,surface=null){
 const c=Math.cos(yaw),s=Math.sin(yaw),sp=Math.sin(pitch),cp=Math.cos(pitch);
 const project=(x,y,z)=>{const X=(x-.5)*1.50,Y=(y-.5),Z=z*.90,depth=X*s+Y*c;return{x:X*c-Y*s,y:depth*sp-Z*cp,depth:depth*cp+Z*sp}};
 const corners=surface?.length?surface.map(p=>project(p.x,p.y,p.z)):[];if(!corners.length)for(const x of [0,1])for(const y of [0,1])for(const z of [0,1])corners.push(project(x,y,z));
 const xs=corners.map(p=>p.x),ys=corners.map(p=>p.y),minX=Math.min(...xs),maxX=Math.max(...xs),minY=Math.min(...ys),maxY=Math.max(...ys);
 const k=Math.max(.001,Math.min(Math.max(1,w-32)/Math.max(.01,maxX-minX),Math.max(1,h-32)/Math.max(.01,maxY-minY)));
 return (x,y,z)=>{const p=project(x,y,z);return{x:w/2+(p.x-(minX+maxX)/2)*k,y:h/2+(p.y-(minY+maxY)/2)*k,depth:p.depth}};
}
function surfaceColor(z){return 'hsl('+Math.round(120-120*Math.max(0,Math.min(1,z)))+' 67% 53%)'}
function drawSurface43(ctx,w,h,map){
 const t=map.t,rows=t.r,cols=t.c,span=Math.max(1e-9,map.hi-map.lo),range=Math.max(1e-9,map.max-map.min);
 const normalized=map.vals.map((v,i)=>Number.isFinite(v)?{x:(i%cols)/(cols-1),y:Math.floor(i/cols)/(rows-1),z:Math.max(0,Math.min(1,(v-map.lo)/span)),i,v}:null);
 const P=surfaceProjector(w,h,graphYaw,graphPitch,normalized.filter(Boolean));
 const pts=normalized.map(p=>p?{...P(p.x,p.y,p.z),i:p.i,v:p.v}:null);
 const sr=graphEdit45?1:Math.max(1,Math.ceil(rows/65)),sc=graphEdit45?1:Math.max(1,Math.ceil(cols/65)),faces=[];
 for(let r=0;r<rows-1;r+=sr)for(let c=0;c<cols-1;c+=sc){let r1=Math.min(rows-1,r+sr),c1=Math.min(cols-1,c+sc),q=[pts[r*cols+c],pts[r*cols+c1],pts[r1*cols+c1],pts[r1*cols+c]];if(q.some(p=>!p))continue;faces.push({q,z:q.reduce((n,p)=>n+p.v,0)/4,d:q.reduce((n,p)=>n+p.depth,0)/4})}
 faces.sort((a,b)=>a.d-b.d);graphSurface46={faces,w,h,zoom:graphZoom};
 for(const face of faces){const q=face.q;ctx.beginPath();ctx.moveTo(q[0].x,q[0].y);q.slice(1).forEach(p=>ctx.lineTo(p.x,p.y));ctx.closePath();const color=surfaceColor((face.z-map.min)/range);ctx.fillStyle=color;ctx.fill();ctx.strokeStyle=color;ctx.lineWidth=.65;ctx.stroke();if(mode==='current'){ctx.strokeStyle='rgba(8,26,36,.48)';ctx.lineWidth=.55/Math.max(1,graphZoom);ctx.stroke()}}
 const step=graphEdit45?1:Math.max(1,Math.ceil(Math.sqrt(rows*cols/2500)));for(let r=0;r<rows;r+=step)for(let c=0;c<cols;c+=step){const p=pts[r*cols+c];if(p)graphPoints.push(p)}
 for(const idx of chosen){const p=pts[idx];if(p){if(!graphEdit45&&!graphPoints.some(x=>x.i===idx))graphPoints.push(p);ctx.beginPath();ctx.arc(p.x,p.y,(chosen.size===1?5:3.25)/graphZoom,0,Math.PI*2);ctx.fillStyle='#59c8ff';ctx.fill();ctx.strokeStyle='#102332';ctx.lineWidth=1.1/graphZoom;ctx.stroke()}}
}
function updateGraphRange44(map){
 const t=map.t,ref=mode==='reference'?stock:bin,range=$('graphRange');range.replaceChildren();
 for(const text of ['X '+axisVal(t,0,0,ref)+' → '+axisVal(t,0,t.c-1,ref),'Y '+axisVal(t,1,0,ref)+' → '+axisVal(t,1,t.r-1,ref),(mode==='delta'?'Δ%':'Z')+' '+fmt(map.min)+' → '+fmt(map.max)]){const s=document.createElement('span');s.textContent=text;range.append(s)}
}
function resetGraph44(){graphYaw=DEFAULT_YAW44;graphPitch=DEFAULT_PITCH44;graphZoom=1;scheduleGraphDraw()}
$('graphReset').onclick=resetGraph44;

function scheduleGraphDraw(){if(graphFrame)return;graphFrame=requestAnimationFrame(()=>{graphFrame=0;drawMapGraph()})}


/* Graph pointer controls: 3D marquee selection is read-only until +/- or tools; 2D drag editing retained. */
function graphPointFrom(e){const rect=graphCanvas.getBoundingClientRect();return{x:e.clientX-rect.left,y:e.clientY-rect.top}}
function graphClosest(x,y,points=graphPoints){let winner=null,best=25*25;for(const p of points){const distance=(p.x-x)**2+(p.y-y)**2;if(distance<best-.01||(winner&&Math.abs(distance-best)<.01&&(p.depth??0)>(winner.depth??0))){best=distance;winner=p}}return winner}
function nudgeGraph45(direction){
 const t=tables[Number($('tables').value)];if(!t||!bin||mode!=='current'||!graphEdit45||!Number.isFinite(t.ab?.[0])||!t.ab[0])return;
 const batch=[];for(const index of chosen){if(index<0||index>=t.r*t.c)continue;const original=value(t,bin,index),before=currentValue(t,index),next=graphQuantize(t,before+direction*Math.abs(t.ab[0]));if(!Number.isFinite(original)||!Number.isFinite(next)||Math.abs(next-before)<1e-9)continue;
 const key=editKey(t,index);batch.push([key,edits.get(key)]);if(Math.abs(next-original)<1e-9)edits.delete(key);else edits.set(key,{table:t.name,offset:t.a,bits:t.bits,row:Math.floor(index/t.c),column:index%t.c,index,original,value:next})}
 if(batch.length){history.push(batch);if(history.length>100)history.shift();scheduleGraphDraw()}
}
/* Use a screen-space rectangle and exclude points hidden by a nearer surface. */
function visibleGraphPoints46(points,surface){
 if(!surface?.faces.length)return points;
 const {faces,w,h,zoom}=surface,cell=32,bins=new Map(),key=(x,y)=>x+','+y;
 const screen=p=>({...p,x:w/2+(p.x-w/2)*zoom,y:h/2+(p.y-h/2)*zoom});
 for(const f of faces){const q=f.q.map(screen),xs=q.map(p=>p.x),ys=q.map(p=>p.y);
  const l=Math.max(0,Math.floor(Math.min(...xs)/cell)),r=Math.min(Math.floor(w/cell),Math.floor(Math.max(...xs)/cell)),t=Math.max(0,Math.floor(Math.min(...ys)/cell)),b=Math.min(Math.floor(h/cell),Math.floor(Math.max(...ys)/cell));
  for(let y=t;y<=b;y++)for(let x=l;x<=r;x++){const k=key(x,y);if(!bins.has(k))bins.set(k,[]);bins.get(k).push(q)}
 }
 function covers(p,a,b,c){
  const den=(b.y-c.y)*(a.x-c.x)+(c.x-b.x)*(a.y-c.y);if(Math.abs(den)<1e-6)return false;
  const u=((b.y-c.y)*(p.x-c.x)+(c.x-b.x)*(p.y-c.y))/den,v=((c.y-a.y)*(p.x-c.x)+(a.x-c.x)*(p.y-c.y))/den,z=1-u-v;
  return u>=-1e-6&&v>=-1e-6&&z>=-1e-6&&u*a.depth+v*b.depth+z*c.depth>p.depth+1e-5;
 }
 return points.filter(p=>p.x>=0&&p.x<=w&&p.y>=0&&p.y<=h&&!(bins.get(key(Math.floor(p.x/cell),Math.floor(p.y/cell)))||[]).some(q=>covers(p,q[0],q[1],q[2])||covers(p,q[0],q[2],q[3])));
}
function marqueePoints46(points,x,y,ex,ey){
 const dx=Math.max(0,6-Math.abs(ex-x))/2,dy=Math.max(0,6-Math.abs(ey-y))/2;
 const left=Math.min(x,ex)-dx,right=Math.max(x,ex)+dx,top=Math.min(y,ey)-dy,bottom=Math.max(y,ey)+dy;
 return new Set(points.filter(p=>p.x>=left&&p.x<=right&&p.y>=top&&p.y<=bottom).map(p=>p.i));
}
function updateMarquee46(drag,pos){
 drag.ex=pos.x;drag.ey=pos.y;drag.moved=drag.moved||Math.hypot(pos.x-drag.x,pos.y-drag.y)>5;
 if(drag.moved)chosen=marqueePoints46(drag.points,drag.x,drag.y,drag.ex,drag.ey);
 scheduleGraphDraw();
}
$('graphLower45').onclick=()=>nudgeGraph45(-1);$('graphRaise45').onclick=()=>nudgeGraph45(1);
function graphQuantize(t,v){if(!Number.isFinite(v)||!t?.ab||!Number.isFinite(t.ab[0])||t.ab[0]===0)return null;
 const signed=Boolean(t.f&1),bits=t.bits,low=signed?-(2**(bits-1)):0,high=signed?2**(bits-1)-1:2**bits-1;
 const raw=Math.max(low,Math.min(high,Math.round((v-t.ab[1])/t.ab[0])));
 return raw*t.ab[0]+t.ab[1];
}
const graphPointers43=new Map();let graphPinch43=null,graphMulti43=false,graphPriorSelection43=null;
graphCanvas.addEventListener('pointerdown',e=>{
 if(e.button!==0&&e.pointerType==='mouse')return;e.preventDefault();graphCanvas.setPointerCapture(e.pointerId);
 graphPointers43.set(e.pointerId,{x:e.clientX,y:e.clientY});
 if(graphPointers43.size===2){finishGraphDrag(true);if(graphPriorSelection43)chosen=graphPriorSelection43;graphMulti43=true;graphPinch43={d:pinchMetric43(graphPointers43).d,base:graphZoom};scheduleGraphDraw();return}
 if(graphPointers43.size!==1)return;graphMulti43=false;graphPriorSelection43=new Set(chosen);
 const pos=graphPointFrom(e),t=tables[Number($('tables').value)];if(!t)return;
 const points=graphViewMode==='3d'&&graphEdit45?visibleGraphPoints46(graphPoints,graphSurface46):graphPoints,p=graphClosest(pos.x,pos.y,points);
 if(graphViewMode==='3d'&&(!graphEdit45||mode!=='current')){graphDrag={rotation:true,x:pos.x,y:pos.y,yaw:graphYaw,pitch:graphPitch,pointer:e.pointerId};return}
 if(graphViewMode==='3d'&&graphEdit45&&mode==='current'){graphDrag={marquee:true,pointer:e.pointerId,x:pos.x,y:pos.y,ex:pos.x,ey:pos.y,moved:false,before:new Set(chosen),points:points.slice()};chosen=p?new Set([p.i]):new Set();scheduleGraphDraw();return}
 if(!p)return;chosen=new Set([p.i]);const key=editKey(t,p.i);graphDrag={rotation:false,index:p.i,startY:pos.y,startValue:currentValue(t,p.i),prior:edits.get(key),pointer:e.pointerId,changed:false,span:graphSpan,editable:mode==='current'&&(graphViewMode==='3d'?graphEdit45:gestureMode==='select')};scheduleGraphDraw();
});
graphCanvas.addEventListener('pointermove',e=>{
 if(!graphPointers43.has(e.pointerId))return;e.preventDefault();graphPointers43.set(e.pointerId,{x:e.clientX,y:e.clientY});
 if(graphPointers43.size===2&&graphPinch43){graphZoom=clampZoom43(graphPinch43.base*pinchMetric43(graphPointers43).d/graphPinch43.d,.55,3);scheduleGraphDraw();return}
 if(graphMulti43)return;const drag=graphDrag;if(!drag||drag.pointer!==e.pointerId)return;const pos=graphPointFrom(e);
 if(drag.rotation){graphYaw=drag.yaw+(pos.x-drag.x)*.009;graphPitch=clampZoom43(drag.pitch+(pos.y-drag.y)*.007,.17,1.25);scheduleGraphDraw();return}
 if(drag.marquee){updateMarquee46(drag,pos);return}
 if(!drag.editable||Math.abs(pos.y-drag.startY)<2&&!drag.changed)return;const t=tables[Number($('tables').value)],original=value(t,bin,drag.index);if(!Number.isFinite(original))return;
 const delta=(drag.startY-pos.y)*drag.span/Math.max(75,graphCanvas.clientHeight*.73*graphZoom),next=graphQuantize(t,drag.startValue+delta);if(!Number.isFinite(next))return;
 const key=editKey(t,drag.index);if(Math.abs(next-original)<1e-9)edits.delete(key);else edits.set(key,{table:t.name,offset:t.a,bits:t.bits,row:Math.floor(drag.index/t.c),column:drag.index%t.c,index:drag.index,original,value:next});drag.changed=drag.changed||Math.abs(next-drag.startValue)>1e-9;scheduleGraphDraw();
});
function finishGraphDrag(cancelled){
 const drag=graphDrag;if(!drag)return;graphDrag=null;
 if(drag.rotation)return;
 if(drag.marquee){if(cancelled)chosen=drag.before;scheduleGraphDraw();return}
 const t=tables[Number($('tables').value)];if(!t)return;
 const key=editKey(t,drag.index),after=edits.get(key);
 if(cancelled){if(drag.prior)edits.set(key,drag.prior);else edits.delete(key)}
 else if(drag.changed&&Math.abs((after?.value??value(t,bin,drag.index))-(drag.prior?.value??drag.startValue))>1e-9){
  history.push([[key,drag.prior]]);if(history.length>100)history.shift();
 }
 scheduleGraphDraw();
}
function endGraph43(e,cancel){if(!graphPointers43.has(e.pointerId))return;graphPointers43.delete(e.pointerId);if(!graphMulti43&&graphDrag?.pointer===e.pointerId){if(!cancel&&graphDrag.marquee)updateMarquee46(graphDrag,graphPointFrom(e));finishGraphDrag(cancel)}if(graphPointers43.size<2)graphPinch43=null;if(!graphPointers43.size){graphMulti43=false;graphPriorSelection43=null}}
graphCanvas.addEventListener('pointerup',e=>endGraph43(e,false));graphCanvas.addEventListener('pointercancel',e=>endGraph43(e,true));graphCanvas.addEventListener('lostpointercapture',e=>endGraph43(e,true));
graphCanvas.addEventListener('wheel',e=>{e.preventDefault();graphZoom=clampZoom43(graphZoom*Math.exp(-e.deltaY*.003),.55,3);scheduleGraphDraw()},{passive:false});
$('viewMode').onchange=()=>{
 graphViewMode=$('viewMode').value;graphZoom=1;if(graphViewMode==='3d'){graphYaw=DEFAULT_YAW44;graphPitch=DEFAULT_PITCH44;graphEdit45=false;setGesture('pan')}else setGesture(gestureMode);
 const t=tables[Number($('tables').value)];if(t&&chosen.size)graphRow=Math.floor([...chosen][0]/t.c);
 $('grid').hidden=graphViewMode!=='table';$('graphStage').hidden=graphViewMode==='table';render();
};
$('graphPrev').onclick=()=>{graphRow=Math.max(0,graphRow-1);drawMapGraph()};
$('graphNext').onclick=()=>{const t=tables[Number($('tables').value)];graphRow=Math.min((t?.r||1)-1,graphRow+1);drawMapGraph()};
new ResizeObserver(()=>{if(graphViewMode!=='table')scheduleGraphDraw()}).observe($('graphViewport'));

function render(){updateCompactTitle(tables[Number($('tables').value)]);if(graphViewMode!=='table'){$('grid').hidden=true;$('graphStage').hidden=false;['current','reference','delta'].forEach(k=>$(k).classList.toggle('active',k===mode));drawMapGraph();return;}$('grid').hidden=false;$('graphStage').hidden=true;let t=tables[Number($('tables').value)],g=$('grid'),sx=g.scrollLeft,sy=g.scrollTop;g.replaceChildren();$('detail').textContent='';$('draft').textContent='';['current','reference','delta'].forEach(k=>$(k).classList.toggle('active',k===mode));if(!t||!bin){g.textContent=tr('เปิดไฟล์ BIN และ XDF ด้านบนเพื่อแสดงตาราง','Open BIN and XDF above to display the map');return;}$('desc').textContent=t.desc||tr('นิยามจาก XDF ยังไม่ยืนยันหน้าที่','XDF definition; function not verified');if(t.a+t.r*t.c*t.bits/8>bin.byteLength){$('stat').textContent=tr('ตำแหน่งเกินขนาด BIN','Address outside BIN');return}let diff=0;for(let i=0;i<t.r*t.c;i++){let b=value(t,stock,i);if(b!==null&&b!==currentValue(t,i))diff++}$('stat').textContent=t.r+' × '+t.c+' • '+tr('แก้ไขร่าง ','Draft edits ')+edits.size+(stock?' • '+diff+' / '+t.r*t.c+' '+tr('ช่องต่าง','different cells'):'');if(mode!=='current'&&(!stock||stock.byteLength!==bin.byteLength)){$('grid').textContent=tr('เลือก BIN อ้างอิงขนาดเท่ากันก่อน','Choose an equal-size reference BIN first');return}updateCompactTitle(t);let tab=document.createElement('table');const visible=Array.from({length:t.r*t.c},(_,i)=>fmt(currentValue(t,i)));const maxDigits=Math.max(4,...visible.map(s=>s.length));const axisDigits=Math.max(4,...Array.from({length:t.r},(_,r)=>axisVal(t,1,r,bin).length));const cellBase=Math.min(82,Math.max(36,8+maxDigits*7));const axisBase=Math.min(110,Math.max(52,10+axisDigits*7));tab.dataset.cellBase=cellBase;tab.dataset.axisBase=axisBase;tab.dataset.cols=t.c;sizeGrid43(tab,scale);let vals=Array.from({length:t.r*t.c},(_,i)=>value(t,mode==='reference'?stock:bin,i)).filter(Number.isFinite),lo=vals.length?Math.min(...vals):0,hi=vals.length?Math.max(...vals):0;let head=tab.insertRow();for(let c=-1;c<t.c;c++){let q=document.createElement('th');q.textContent=c<0?'#':axisVal(t,0,c,mode==='reference'?stock:bin);head.append(q)}for(let r=0;r<t.r;r++){let row=tab.insertRow();row.insertCell().textContent=axisVal(t,1,r,mode==='reference'?stock:bin);for(let c=0;c<t.c;c++){let i=r*t.c+c,cell=row.insertCell(),a=currentValue(t,i),b=value(t,stock,i),d=b===null||b===0?null:(a-b)/Math.abs(b)*100;let x=mode==='reference'?b:a,ratio=hi===lo ? .5 : Math.max(0,Math.min(1,(x-lo)/(hi-lo)));cell.textContent=mode==='delta'?fmt(d)+(d===null?'':'%'):fmt(x);if(mode!=='delta'&&Number.isFinite(x))cell.style.backgroundColor='hsl('+Math.round(225-205*ratio)+' 72% '+(ratio>.65?30:26)+'%)';if(mode==='delta'&&b!==null&&a!==b)cell.classList.add(a>b?'up':'down');if(edits.has(editKey(t,i))&&mode!=='reference')cell.classList.add('draftEdit');if(chosen.has(i))cell.classList.add('selected');cell.dataset.i=i}}g.append(tab);g.scrollLeft=sx;g.scrollTop=sy}
function categoryKey(t){return t.cat||tr('อื่น ๆ','Other')}
function tableLabel(t){return String(t.name||'Table').replace(/^(?:น้ำมัน|Fuel|ไฟจุดระเบิด|Ignition|ปลดรอบ|Rev limiter)\s*[-–:]\s*/i,'')}
function updateCompactTitle(t){$('realtimeTitle').textContent=t?tableLabel(t):tr('จูนเรียลไทม์','Realtime Tune');$('realtimeTitle').title=t?.name||''}
function fillMapCategory(category,preferred){let select=$('tables');select.replaceChildren();tables.forEach((t,i)=>{if(categoryKey(t)!==category)return;let o=document.createElement('option');o.textContent=tableLabel(t);o.title=t.name;o.value=String(i);select.append(o)});if([...select.options].some(o=>o.value===String(preferred)))select.value=String(preferred)}
function options(){let old=$('tables').value,cat=$('categoryPick'),prev=cat.value;cat.replaceChildren();let groups=[...new Set(tables.map(categoryKey))];for(const group of groups){let o=document.createElement('option');o.value=group;o.textContent=group;cat.append(o)}if(groups.includes(prev))cat.value=prev;fillMapCategory(cat.value,old);chosen.clear();render();if(bin&&tables.length)requestAnimationFrame(fitWidth);msg(tr('อ่านตารางที่รองรับได้ ','Supported tables loaded: ')+tables.length)}
$('categoryPick').onchange=()=>{fillMapCategory($('categoryPick').value);chosen.clear();render();fitWidth()};

for(let id of ['bin','stock','xdf'])$(id).onchange=async()=>{let f=$(id).files[0];if(!f)return;if(id!=='stock'){activeModel=null;resetDraft();updateVehicleIdentity(null)}try{if(f.size>16*1024*1024)throw Error(tr('ไฟล์ใหญ่เกิน 16 MB','File exceeds 16 MB'));if(id==='xdf'){tables=parse(await f.text());options()}else{let b=await f.arrayBuffer();if(id==='bin'){bin=b;flashLoaded=null;}else stock=b;chosen.clear();render();msg(f.name+' • '+f.size+' B'+(stock&&bin&&stock.byteLength!==bin.byteLength?' • '+tr('ขนาด BIN ไม่ตรงกัน','BIN size mismatch'):''))}}catch(e){if(id==='xdf'){tables=[];options()}else{if(id==='bin')bin=null;else stock=null;render()}msg(e.message)}if(bin&&tables.length){$('filePanel').open=false;if(pickModel&&!(pickModel.pairs||[]).length&&tables.some(t=>t.a+t.r*t.c*t.bits/8<=bin.byteLength)){activeModel=pickModel;updateVehicleIdentity(pickModel,'local');pairIdentity=null;$('cloudModal').classList.add('hidden');$('offline').textContent=tr('เปิดไฟล์จากเครื่อง • ร่างเท่านั้น','Local files • Draft only')}}};
$('tables').onchange=()=>{chosen.clear();render();fitWidth()};for(let k of ['current','reference','delta'])$(k).onclick=()=>{mode=k;$('workspacePanel').hidden=true;render()};$('clear').onclick=()=>{chosen.clear();render()};$('preview').textContent=tr('ใช้ค่าร่าง %','Apply draft %');$('saveDraft').textContent=tr('บันทึกร่าง','Save draft');$('undoDraft').textContent=tr('ย้อนกลับ','Undo');$('saveDraft').onclick=()=>openSaveDialog('json');$('undoDraft').onclick=()=>{let batch=history.pop();if(batch){for(const [key,old] of batch){if(old)edits.set(key,old);else edits.delete(key)}render()}};$('preview').onclick=()=>changeDraft(Number($('pct').value));let gestureMode='select';function setGesture(v){const is3d=graphViewMode==='3d';if(is3d&&v==='zoom')v='pan';const pick=$('gesturePick');pick.querySelector('[value="pan"]').textContent=is3d?tr('หมุนกราฟ','Rotate'):tr('เลื่อน','Pan');pick.querySelector('[value="select"]').textContent=is3d?tr('เลือกจุด','Select points'):tr('เลือกช่อง','Select');pick.querySelector('[value="zoom"]').hidden=is3d;pick.querySelector('[value="zoom"]').disabled=is3d;gestureMode=v;graphEdit45=is3d&&v==='select';if(graphViewMode!=='table')scheduleGraphDraw();pan=v!=='select';$('gesturePick').value=v;for(const [id,k] of [['selectMode','select'],['panMode','pan'],['zoomMode','zoom']])$(id).classList.toggle('active',v===k);$('grid').classList.toggle('zooming',v==='zoom');$('grid').classList.toggle('selecting',v==='select')}
function sizeGrid43(tab,z){const c=Number(tab.dataset.cellBase),a=Number(tab.dataset.axisBase),n=Number(tab.dataset.cols);tab.style.fontSize=Math.max(7,Math.min(26,12*z))+'px';tab.style.setProperty('--cellw',c*z+'px');tab.style.setProperty('--axisw',a*z+'px');tab.style.setProperty('--cellh',19*z+'px');tab.style.width=((n*c+a)*z+n+1)+'px'}
function setZoom(v){if(graphViewMode!=='table'){graphZoom=clampZoom43(v,.55,3);scheduleGraphDraw();return}scale=clampZoom43(v,.30,3);$('zoomRange').value=Math.round(scale*100);$('zoomLabel').textContent=Math.round(scale*100)+'%';const tab=$('grid').querySelector('table');if(tab)sizeGrid43(tab,scale)}
$('zoomMode').textContent=tr('ซูม','Zoom');$('fitGrid').textContent=tr('พอดีจอ','Fit');$('modelPick').textContent=tr('เลือกรถ','Vehicle');$('modelPick').onclick=()=>openCloud();for(const [id,k] of [['selectMode','select'],['panMode','pan'],['zoomMode','zoom']])$(id).onclick=()=>setGesture(k);$('zoomRange').oninput=()=>setZoom(Number($('zoomRange').value)/100);$('resetGrid').onclick=()=>setZoom(1);let focusGrid=false, touchState=null, mouseState=null, pendingZoom=0, zoomRAF=0;
const g29=$('grid');
function focusMode(on){focusGrid=on;document.body.classList.toggle('focusGrid',on);$('fitGrid').textContent=on?tr('ออกเต็มจอ','Exit full screen'):tr('พอดีจอ','Fit');try{if(window.webkit?.messageHandlers?.tuneFocus)window.webkit.messageHandlers.tuneFocus.postMessage(on?'1':'0');else window.TuneCloud?.focus(on)}catch(e){}}
function fitWidth(){const t=tables[Number($('tables').value)];if(!t||!bin)return;if(graphViewMode!=='table'){resetGraph44();return}requestAnimationFrame(()=>{let g=$('grid'),tab=g.querySelector('table');if(!tab||!g.clientWidth||!tab.offsetWidth)return;setZoom(Math.max(.42,Math.min(1.2,scale*(g.clientWidth-3)/tab.offsetWidth)));g.scrollLeft=g.scrollTop=0})}
function fit29(){fitWidth()}
$('fitGrid').onclick=fitWidth;

function locate29(x,y){let t=document.elementFromPoint(x,y)?.closest('td[data-i]');return t&&g29.contains(t)?Number(t.dataset.i):null}
function select29(state,x,y){let t=tables[Number($('tables').value)],end=locate29(x,y);if(!t||state.start==null||end==null)return;let ar=Math.floor(state.start/t.c),ac=state.start%t.c,br=Math.floor(end/t.c),bc=end%t.c;chosen=new Set(state.before);for(let r=Math.min(ar,br);r<=Math.max(ar,br);r++)for(let c=Math.min(ac,bc);c<=Math.max(ac,bc);c++){let i=r*t.c+c;if(state.remove)chosen.delete(i);else chosen.add(i)}g29.querySelectorAll('td[data-i]').forEach(cell=>cell.classList.toggle('selected',chosen.has(Number(cell.dataset.i))));$('detail').textContent=tr('เลือก ','Selected ')+chosen.size;state.end=end}
function start29(x,y){let i=locate29(x,y);return {x,y,sx:g29.scrollLeft,sy:g29.scrollTop,start:i,before:new Set(chosen),remove:chosen.has(i),end:i,moved:false,pinch:false}}
function move29(s,x,y){if(Math.hypot(x-s.x,y-s.y)>4)s.moved=true;if(gestureMode==='select'){select29(s,x,y);if(s.moved){let b=g29.getBoundingClientRect();if(x>b.right-18)g29.scrollLeft+=12;if(x<b.left+18)g29.scrollLeft-=12;if(y>b.bottom-18)g29.scrollTop+=12;if(y<b.top+18)g29.scrollTop-=12}}else{g29.scrollLeft=s.sx+s.x-x;g29.scrollTop=s.sy+s.y-y}}
function clampZoom43(n,lo,hi){return Math.max(lo,Math.min(hi,Number.isFinite(n)?n:1))}
function pinchMetric43(points){const [a,b]=[...points.values()];return {d:Math.max(1,Math.hypot(a.x-b.x,a.y-b.y)),x:(a.x+b.x)/2,y:(a.y+b.y)/2}}
const gridPointers43=new Map();let gridPinch43=null,gridSingle43=null,gridMulti43=false;
g29.addEventListener('pointerdown',e=>{if(e.button!==0&&e.pointerType==='mouse')return;e.preventDefault();g29.setPointerCapture(e.pointerId);gridPointers43.set(e.pointerId,{x:e.clientX,y:e.clientY});
 if(gridPointers43.size===1){gridMulti43=false;gridSingle43=start29(e.clientX,e.clientY)}
 else if(gridPointers43.size===2){if(gridSingle43){chosen=gridSingle43.before;g29.querySelectorAll('td[data-i]').forEach(cell=>cell.classList.toggle('selected',chosen.has(Number(cell.dataset.i))))}gridMulti43=true;gridSingle43=null;const p=pinchMetric43(gridPointers43),r=g29.getBoundingClientRect();gridPinch43={d:p.d,base:scale,anchorX:g29.scrollLeft+p.x-r.left,anchorY:g29.scrollTop+p.y-r.top}}
});
g29.addEventListener('pointermove',e=>{if(!gridPointers43.has(e.pointerId))return;e.preventDefault();gridPointers43.set(e.pointerId,{x:e.clientX,y:e.clientY});
 if(gridPointers43.size===2&&gridPinch43){const p=pinchMetric43(gridPointers43),r=g29.getBoundingClientRect(),s=gridPinch43;setZoom(s.base*p.d/s.d);g29.scrollLeft=s.anchorX*scale/s.base-(p.x-r.left);g29.scrollTop=s.anchorY*scale/s.base-(p.y-r.top)}
 else if(!gridMulti43&&gridSingle43){move29(gridSingle43,e.clientX,e.clientY)}
});
function endGrid43(e,cancel){if(!gridPointers43.has(e.pointerId))return;gridPointers43.delete(e.pointerId);
 if(!gridMulti43&&gridSingle43){if(cancel){chosen=gridSingle43.before;render()}else if(gestureMode==='select'&&!gridSingle43.moved)select29(gridSingle43,e.clientX,e.clientY)}
 if(gridPointers43.size<2)gridPinch43=null;if(!gridPointers43.size){gridMulti43=false;gridSingle43=null}
}
g29.addEventListener('pointerup',e=>endGrid43(e,false));g29.addEventListener('pointercancel',e=>endGrid43(e,true));g29.addEventListener('lostpointercapture',e=>endGrid43(e,true));
g29.addEventListener('wheel',e=>{if(e.ctrlKey){e.preventDefault();setZoom(scale*Math.exp(-e.deltaY*.01))}},{passive:false});
document.addEventListener('dblclick',e=>e.preventDefault(),{passive:false});document.addEventListener('gesturestart',e=>e.preventDefault(),{passive:false});
$('gesturePick').onchange=()=>setGesture($('gesturePick').value);$('moreEdit').textContent=tr('เพิ่มเติม ▾','More ▾');$('moreEdit').onclick=()=>{const area=$('advancedEdit');area.hidden=!area.hidden;$('moreEdit').textContent=area.hidden?tr('เพิ่มเติม ▾','More ▾'):tr('ซ่อน ▴','Hide ▴')};for(const [id,tha,eng] of [['pan','เลื่อน','Pan'],['select','เลือกช่อง','Select'],['zoom','ซูม','Zoom']])$('gesturePick').querySelector('[value="'+id+'"]').textContent=tr(tha,eng);for(const [id,tha,eng] of [['table','ตาราง','Table'],['2d','กราฟ 2D','2D Graph'],['3d','กราฟ 3D','3D Graph']])$('viewMode').querySelector('[value="'+id+'"]').textContent=tr(tha,eng);setGesture('pan');for(const [id,step] of [['minusPct',-1],['plusPct',1]])$(id).onclick=()=>{$('pct').value=Math.max(-100,Math.min(100,Math.abs(Number($('pct').value)||0)*step));$('preview').click()};msg(tr('เลือก BIN และ XDF จากไฟล์ในเครื่อง','Select BIN and XDF from local files'));render();

const decode64=s=>new TextDecoder().decode(Uint8Array.from(atob(s),c=>c.charCodeAt(0)));
let modelCatalog=[];try{modelCatalog=JSON.parse(decode64('__MODELS_B64__'))}catch(e){}
function bundledVehiclePhoto(id){
    try{let key=window.philinPhotoMap?.[id],src=window.philinPhotoImages?.[key];if(typeof src==='string'&&src)return src;if(window.PhiLinPhotos)return window.PhiLinPhotos.photo(id)||''}catch(e){}
    return '';
}
let activeModel=null,pickModel=null,cloudFiles=[],cloudBusy=false,cloudCatalogBusy=false,photoMap={},vehiclePhotos={};
const ct={cloudTitle:tr('เลือกรุ่นรถ / รหัส ECU','Select vehicle / ECU'),cloudBack:tr('เลือกรุ่นอื่น','Other model'),cloudClose:tr('ปิด','Close'),configTitle:tr('ตั้งค่า Cloud','Cloud settings'),connectCloud:tr('เชื่อมต่อ','Connect'),refreshCloud:tr('รีเฟรช','Refresh'),openCloud:tr('เลือกรถ / คลัง Cloud','Vehicle / Cloud library'),activeModel:tr('ยังไม่ได้เลือกรถ','No vehicle selected'),binLabel:'BIN',xdfLabel:'XDF',stockLabel:tr('BIN อ้างอิง (ไม่บังคับ)','Reference BIN (optional)'),loadPair:tr('เปิดตาราง','Open map'),uploadTitle:tr('เพิ่มไฟล์ของรุ่นนี้ขึ้น Cloud','Upload file for this model'),uploadButton:tr('อัปโหลดไฟล์','Upload file'),archiveTitle:tr('นำเข้าคลังเดิม (ZIP)','Import existing archive (ZIP)'),archiveButton:tr('นำเข้าฐานข้อมูล','Import database'),archiveHint:tr('ใช้ ZIP ฐานข้อมูลหรือ ZIP รูปรถที่ได้รับอนุญาต • ไม่เขียนทับคลังเดิม','Authorized database or photo ZIP • No overwrite')};for(const k in ct)$(k).textContent=ct[k];
$('modelSearch').placeholder=tr('ค้นหาชื่อรถ / ปี / รหัส ECU','Search name / year / ECU');$('familyFilter').setAttribute('aria-label',tr('ตระกูลรถ','Vehicle family'));$('cloudKey').placeholder=tr('รหัส API ส่วนตัว','Private API key');
try{$('cloudBase').value=decode64('__BASE_B64__')||'https://philin-database.onrender.com';$('cloudKey').value=decode64('__KEY_B64__')}catch(e){}
function cs(s){$('cloudStatus').textContent=s}
function settings(){let u=new URL($('cloudBase').value.trim());if(u.protocol!=='https:'||u.username||u.password||u.search||u.hash)throw Error(tr('ระบุ HTTPS API URL ที่ถูกต้อง','Enter a valid HTTPS API URL'));let key=$('cloudKey').value.trim();if(!key)throw Error(tr('ใส่รหัส API ก่อน','Enter API key first'));return {base:u.href.replace(/\/+$/,''),key}}
function storeSettings(){let v=settings();try{if(window.webkit?.messageHandlers?.tuneCloud)window.webkit.messageHandlers.tuneCloud.postMessage(v);else if(!window.TuneCloud.save(v.base,v.key))storageError()}catch(e){storageError()}return v}
async function api(path,init={}){let v=settings();const controller=new AbortController(),timer=setTimeout(()=>controller.abort(),120000);try{let r=await fetch(v.base+path,{...init,headers:{Authorization:'Bearer '+v.key,...(init.headers||{})},redirect:'error',cache:'no-store',signal:controller.signal});if(!r.ok)throw Error(tr('Cloud ตอบกลับ ','Cloud returned ')+r.status);return r}finally{clearTimeout(timer)}}
async function readCloud(path){let base=($('cloudBase').value||'https://philin-database.onrender.com').trim().replace(/\/+$/,'');let url=new URL(path,base+'/');if(url.protocol!=='https:'||url.origin!==new URL(base).origin)throw Error('Invalid Cloud URL');let key=$('cloudKey').value.trim();let controller=new AbortController(),timer=setTimeout(()=>controller.abort(),12000);try{let r=await fetch(url.href,{headers:key?{Authorization:'Bearer '+key}:{},cache:'no-store',redirect:'error',signal:controller.signal});if(!r.ok)throw Error('HTTP '+r.status);return r}finally{clearTimeout(timer)}}
const qp=o=>new URLSearchParams(o).toString();
function setBusy(v){cloudBusy=v;for(const b of $('cloudModal').querySelectorAll('button'))b.disabled=v}

const collator=new Intl.Collator(th?'th':'en',{numeric:true,sensitivity:'base'});
function familyName(m){return (m.family||tr('อื่น ๆ','Other')).trim()}
function initial(f){let c=f.charAt(0).toUpperCase();return /^[A-Z]$/.test(c)?c:/^[0-9]$/.test(c)?'0–9':'#'}

/* Catalog lookup is not a live ECU read. Match exact normalized ECU codes only. */
function normECU(s){return String(s||'').toUpperCase().trim().replace(/[\s_]/g,'').replace(/[^A-Z0-9-]/g,'').replace(/-+/g,'-').replace(/^-|-$/g,'')}
function exactECU(s,m){const k=normECU(s),full=normECU(m.ecuCode),id=normECU(m.id);return Boolean(k&&(k===full||k===id))}
function ecuMatches(s){return normECU(s)?modelCatalog.filter(m=>exactECU(s,m)):[]}
function goodPairs(m){return (Array.isArray(m?.pairs)?m.pairs:[]).filter(p=>p.id?.startsWith(m.id+'|')&&/^[0-9a-f]{64}$/i.test(p.binSHA||'')&&/^[0-9a-f]{64}$/i.test(p.xdfSHA||'')&&p.binName&&p.xdfName)}
function ecuCodeInput(){return normECU($('ecuMatchInput').value)}
function showECUMatch(){
 const key=ecuCodeInput(),matches=ecuMatches(key),node=$('ecuMatchStatus');
 node.textContent=!key?tr('กรอกรหัสจากฉลาก ECU เพื่อจับคู่ในคลัง (ไม่ใช่การอ่าน ECU สด)','Enter the ECU label code to match bundled files (not live ECU data)'):
 matches.length===0?tr('ไม่พบรหัส ECU ตรงตัว • ไม่เลือกไฟล์ให้อัตโนมัติ','No exact ECU code • automatic selection disabled'):
 matches.length>1?tr('รหัสซ้ำใน ','Same ECU code appears on ')+matches.length+tr(' รายการ • ต้องเลือกรุ่นเอง',' entries • choose a vehicle'):
 matches[0].name+' • '+matches[0].ecuCode+' • BIN/XDF '+goodPairs(matches[0]).length+tr(' คู่',' pair(s)');
 node.style.color=matches.length===1&&goodPairs(matches[0]).length?'#6de1b5':'#f2c18b';
}
function matchECU(){
 const models=ecuMatches(ecuCodeInput());showECUMatch();
 $('modelSearch').value='';$('familyFilter').value='';drawModels();
 if(models.length===1&&goodPairs(models[0]).length)selectModel(models[0]);
}
$('ecuMatchLabel').textContent=tr('รหัส ECU','ECU code');$('ecuMatchBtn').textContent=tr('จับคู่ไฟล์','Match files');
$('ecuMatchInput').oninput=()=>{$('familyFilter').value='';$('modelSearch').value='';showECUMatch();drawModels()};
$('ecuMatchInput').onkeydown=e=>{if(e.key==='Enter'){e.preventDefault();matchECU()}};
$('ecuMatchBtn').onclick=matchECU;showECUMatch();

function drawModels(){
 const q=$('modelSearch').value.trim().toLowerCase(),list=$('modelList'),oldFamily=$('familyFilter').value;
 const families=[...new Set(modelCatalog.map(familyName))].sort((a,b)=>collator.compare(a,b));
 const filter=$('familyFilter');filter.replaceChildren();let all=document.createElement('option');all.value='';all.textContent=tr('ทุกตระกูล','All families');filter.append(all);
 for(const f of families){let o=document.createElement('option');o.value=f;o.textContent=f;filter.append(o)}
 if(families.includes(oldFamily))filter.value=oldFamily;
 const code=ecuCodeInput();const shown=modelCatalog.filter(m=>(!code||exactECU(code,m))&&(!filter.value||familyName(m)===filter.value)&&[m.id,m.name,m.family,m.ecuCode].join(' ').toLowerCase().includes(q)).sort((a,b)=>collator.compare(familyName(a),familyName(b))||collator.compare(a.name,b.name)||collator.compare(a.id,b.id));
 const grouped=new Map();for(const m of shown){let f=familyName(m);if(!grouped.has(f))grouped.set(f,[]);grouped.get(f).push(m)}
 list.replaceChildren();const anchors=new Map();$('modelCount').textContent=tr('พบ ','Found ')+shown.length+' / '+modelCatalog.length+' '+tr('รุ่น','models');
 for(const [f,ms] of grouped){
   let section=document.createElement('section');section.className='vehicleSection';let h=document.createElement('h3');h.textContent=f+' • '+ms.length;section.append(h);
   if(!anchors.has(initial(f)))anchors.set(initial(f),section);
   let cards=document.createElement('div');cards.className='vehicleCards';
   for(const m of ms){
     let b=document.createElement('button');b.className='vehicleCard';if(code&&exactECU(code,m))b.classList.add('exactMatch');b.disabled=cloudBusy;
     let src=bundledVehiclePhoto(m.id)||vehiclePhotos[photoMap[m.id]];
     if(typeof src==='string'&&/^data:image\/jpeg;base64,[A-Za-z0-9+/=]+$/.test(src)){let im=document.createElement('img');im.src=src;im.alt=m.name;im.decoding='async';im.onerror=()=>{let fallback=document.createElement('span');fallback.className='vehicleFallback';fallback.textContent='🏍';fallback.setAttribute('aria-label',tr('ไม่มีรูปประจำรุ่น','No model photo'));im.replaceWith(fallback)};b.append(im)}
     else{let icon=document.createElement('span');icon.className='vehicleFallback';icon.textContent='🏍';icon.setAttribute('aria-label',tr('ไม่มีรูปประจำรุ่น','No model photo'));b.append(icon)}
     let meta=document.createElement('span');meta.className='meta';let title=document.createElement('strong'),sub=document.createElement('small'),badges=document.createElement('span');
     title.textContent=m.name;sub.textContent=m.id+' • '+m.ecuCode;badges.className='badges';let pairCount=goodPairs(m).length;badges.textContent=pairCount?'BIN/XDF '+pairCount+tr(' คู่ในคลัง',' paired set(s)'):'BIN '+(m.hasBin?'✓':'—')+' XDF '+(m.hasXdf?'✓':'—')+' • '+tr('ยังไม่จับคู่','No verified pair');meta.append(title,sub,badges);b.append(meta);b.onclick=()=>selectModel(m);cards.append(b)
   }
   section.append(cards);list.append(section)
 }
 const az=$('azIndex');az.replaceChildren();for(const c of ['0–9',...'ABCDEFGHIJKLMNOPQRSTUVWXYZ','#']){let b=document.createElement('button');b.textContent=c;b.disabled=!anchors.has(c);b.onclick=()=>{let n=anchors.get(c);if(n)list.scrollTop=n.offsetTop-list.offsetTop};az.append(b)}
 if(!shown.length){let p=document.createElement('p');p.textContent=tr('ไม่พบรุ่นรถ','No vehicles found');list.append(p)}
}
async function refreshCatalog(){
 if(cloudCatalogBusy||!$('cloudBase').value)return;
 cloudCatalogBusy=true;try{let d=await(await readCloud('/v1/cloud/catalog')).json();
 if(Array.isArray(d.models)&&d.models.length){const byID=new Map(modelCatalog.map(m=>[m.id,m]));for(const m of d.models)if(m&&typeof m.id==='string'){let base=byID.get(m.id);if(base){if(normECU(base.ecuCode)!==normECU(m.ecuCode))continue;byID.set(m.id,{...base,...m,ecuCode:base.ecuCode,pairs:base.pairs,hasBin:base.hasBin,hasXdf:base.hasXdf})}else byID.set(m.id,{...m,pairs:Array.isArray(m.pairs)?m.pairs:[]})}modelCatalog=[...byID.values()]}
 $('offline').textContent=tr('Cloud เชื่อมแล้ว • จำลองเท่านั้น','Cloud online • Preview only');photoMap=d.image_map||{};vehiclePhotos=d.images||{};drawModels();
 }catch(e){$('offline').textContent=words.offline;if(/401|403/.test(e.message)){cs(tr('Cloud ต้องมีสิทธิ์เข้าถึง • ใช้คลังออฟไลน์เท่าที่มี','Cloud requires access • bundled files remain available'));return}if(!pickModel)cs(tr('ใช้รายการและรูปที่มีในแอป • Cloud ยังไม่พร้อม','Using bundled catalog and photos • Cloud unavailable'))}
 finally{cloudCatalogBusy=false}
}

function openCloud(){ $('cloudModal').classList.remove('hidden');showModels();refreshCatalog()}
function showModels(){pickModel=null;showECUMatch();$('modelFilters').classList.remove('hidden');$('modelCount').style.display='';$('modelList').classList.remove('hidden');$('modelDetail').classList.add('hidden');$('cloudBack').style.display='none';drawModels();cs(tr('เลือกรุ่นให้ตรงกับรหัสกล่อง ECU','Choose the exact ECU model'))}
function opts(el,files,optional=false){el.replaceChildren();let blank=document.createElement('option');blank.value='';blank.textContent=optional?tr('ไม่ใช้','None'):tr('เลือกไฟล์','Choose file');el.append(blank);for(let f of files){let o=document.createElement('option');o.value=String(cloudFiles.indexOf(f));o.textContent=f.name+' • '+f.size+' B';el.append(o)}if(!optional&&files.length===1)el.value=String(cloudFiles.indexOf(files[0]))}
async function offlineBytes(sha){if(!/^[a-f0-9]{64}$/.test(sha))throw Error('invalid hash');let packed=window.webkit?.messageHandlers?.offlinePair?await window.webkit.messageHandlers.offlinePair.postMessage(sha):window.PhiLinPhotos?.offline(sha);if(!packed)throw Error('missing bundled file');let buf=Uint8Array.from(atob(packed),c=>c.charCodeAt(0));let raw=await new Response(new Blob([buf]).stream().pipeThrough(new DecompressionStream('deflate'))).arrayBuffer();if(await sha256(raw)!==sha)throw Error('SHA-256 mismatch');return raw}
async function notifyPair(p){try{if(window.webkit?.messageHandlers?.selectPair)await window.webkit.messageHandlers.selectPair.postMessage(p.id);else window.TuneCloud?.selectPair(p.id)}catch(e){}}
async function openOffline(m,p){if(cloudBusy)return;if(!__BROWSE__&&__LIVE_CONNECTED__&&m.ecuCode!==decode64('__LIVE_CODE_B64__')){cs(tr('รุ่นนี้ไม่ตรงกับ ECU ที่เชื่อม','Model does not match connected ECU'));return}if(!goodPairs(m).some(x=>x.id===p.id)){cs(tr('คู่ไฟล์ไม่ตรงกับรหัสรุ่น','Pair not linked to selected model'));return}const code=ecuCodeInput();if(code&&!exactECU(code,m)){cs(tr('รหัส ECU ไม่ตรงกัน','ECU code mismatch'));return}setBusy(true);try{cs(tr('กำลังเปิดคู่ไฟล์…','Opening bundled pair…'));let [bb,xx]=await Promise.all([offlineBytes(p.binSHA),offlineBytes(p.xdfSHA)]);let parsed=parse(new TextDecoder().decode(xx));if(!parsed.length||!parsed.some(t=>t.a+t.r*t.c*t.bits/8<=bb.byteLength))throw Error('Invalid XDF');resetDraft();bin=bb;stock=bb;tables=parsed;mode='current';activeModel=m;updateVehicleIdentity(m,'offline');flashLoaded=null;pairIdentity={id:p.id,ecu:m.ecuCode,binSHA:p.binSHA,xdfSHA:p.xdfSHA};options();await notifyPair(p);$('cloudModal').classList.add('hidden');$('offline').textContent=tr('คลังออฟไลน์ • ร่างเท่านั้น','Offline catalog • Draft only')}catch(e){cs(tr('เปิดคู่ไฟล์ออฟไลน์ไม่ได้','Cannot open bundled pair')+' • '+e.message)}finally{setBusy(false)}}
async function selectModel(m,auto=true){
 if(cloudBusy)return;
 if(!__BROWSE__&&__LIVE_CONNECTED__&&m.ecuCode!==decode64('__LIVE_CODE_B64__')){cs(tr('รุ่นนี้ไม่ตรงกับ ECU ที่เชื่อม','Model does not match connected ECU'));return}
 const code=ecuCodeInput(),matches=ecuMatches(code);
 if(code&&!exactECU(code,m)){cs(tr('รหัส ECU ไม่ตรงกับรุ่นที่เลือก','ECU code does not match the selected model'));return}
 const pairs=goodPairs(m);if(!pairs.length)return selectCloudModel(m,auto);
 pickModel=m;$('modelFilters').classList.add('hidden');$('modelCount').style.display='none';$('modelList').classList.add('hidden');$('modelDetail').classList.remove('hidden');$('cloudBack').style.display='';
 $('modelName').textContent=m.name+' • '+m.ecuCode+' • '+tr('ยังไม่ตรวจสอบกับ ECU สด','Not verified against live ECU');
 $('fileChoices').hidden=true;$('pairChoices').replaceChildren();
 if(pairs.length===1){await openOffline(m,pairs[0]);return}
 cs(tr('มี XDF มากกว่าหนึ่งชุด ต้องเลือกเอง • ไม่เดาไฟล์','Multiple XDF options — choose explicitly, no guessing'));
 for(const p of pairs){let b=document.createElement('button');b.textContent='BIN: '+p.binName+'\nXDF: '+p.xdfName;b.onclick=()=>openOffline(m,p);$('pairChoices').append(b)}
}
async function selectCloudModel(m,auto=true){if(cloudBusy)return;pickModel=m;$('pairChoices').replaceChildren();$('fileChoices').hidden=true;$('modelFilters').classList.add('hidden');$('modelCount').style.display='none';$('modelList').classList.add('hidden');$('modelDetail').classList.remove('hidden');$('cloudBack').style.display='';$('modelName').textContent=m.name+' / '+m.ecuCode;cloudFiles=[];opts($('cloudBin'),[]);opts($('cloudXdf'),[]);opts($('cloudStock'),[],true);setBusy(true);let ready=false;try{cs(tr('กำลังค้นหาไฟล์บน Cloud…','Checking cloud files…'));let area=$('pairChoices');area.replaceChildren();for(const [id,title] of [['bin',tr('เลือก BIN จากเครื่อง','Choose local BIN')],['xdf',tr('เลือก XDF จากเครื่อง','Choose local XDF')]]){let b=document.createElement('button');b.textContent=title;b.onclick=()=>$(id).click();area.append(b)}let d=await (await readCloud('/v1/cloud/files?'+qp({model:m.id}))).json();cloudFiles=Array.isArray(d.files)?d.files:[];let b=cloudFiles.filter(f=>f.kind==='bin'),x=cloudFiles.filter(f=>f.kind==='xdf');opts($('cloudBin'),b);opts($('cloudXdf'),x);opts($('cloudStock'),b,true);ready=b.length===1&&x.length===1;$('fileChoices').hidden=!b.length||!x.length;cs(b.length&&x.length?tr('เลือกคู่ไฟล์ให้ตรงรุ่น • ยังไม่ยืนยันจาก ECU จริง','Review matching pair • ECU not verified'):tr('ยังไม่มีไฟล์ครบคู่บน Cloud • เพิ่มไฟล์ในเมนูด้านล่าง','Cloud pair incomplete • upload missing files below'))}catch(e){cs(tr('Cloud ยังเปิดไฟล์รุ่นนี้ไม่ได้ • เลือกจากโทรศัพท์ได้','Cloud files unavailable for this model • local files available')+' • '+e.message);let area=$('pairChoices');area.replaceChildren();for(const [id,label] of [['bin',tr('เลือก BIN จากเครื่อง','Choose local BIN')],['xdf',tr('เลือก XDF จากเครื่อง','Choose local XDF')]]){let button=document.createElement('button');button.textContent=label;button.onclick=()=>$(id).click();area.append(button)}}finally{setBusy(false)}if(ready&&auto)await loadPair()}
async function sha256(buf){if(globalThis.crypto?.subtle){let h=await crypto.subtle.digest('SHA-256',buf);return Array.from(new Uint8Array(h),x=>x.toString(16).padStart(2,'0')).join('')}let a=new Uint8Array(buf),len=a.length,padded=new Uint8Array(Math.ceil((len+9)/64)*64);padded.set(a);padded[len]=128;let dv=new DataView(padded.buffer);dv.setUint32(padded.length-4,len*8);let h=new Uint32Array([0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19]),k=new Uint32Array(64),p=2,n=0;while(n<64){let prime=true;for(let q=2;q*q<=p;q++)if(p%q===0){prime=false;break}if(prime)k[n++]=Math.floor((Math.cbrt(p)%1)*4294967296);p++}let w=new Uint32Array(64),R=(x,b)=>(x>>>b)|(x<<(32-b));for(let o=0;o<padded.length;o+=64){for(let t=0;t<16;t++)w[t]=dv.getUint32(o+t*4);for(let t=16;t<64;t++){let x=w[t-15],y=w[t-2];w[t]=(w[t-16]+(R(x,7)^R(x,18)^(x>>>3))+w[t-7]+(R(y,17)^R(y,19)^(y>>>10)))>>>0}let [a,b,c,d,e,f,g,z]=h;for(let t=0;t<64;t++){let t1=(z+(R(e,6)^R(e,11)^R(e,25))+((e&f)^(~e&g))+k[t]+w[t])>>>0,t2=((R(a,2)^R(a,13)^R(a,22))+((a&b)^(a&c)^(b&c)))>>>0;z=g;g=f;f=e;e=(d+t1)>>>0;d=c;c=b;b=a;a=(t1+t2)>>>0}for(const [i,v] of [a,b,c,d,e,f,g,z].entries())h[i]=(h[i]+v)>>>0}return Array.from(h,x=>x.toString(16).padStart(8,'0')).join('')}
async function downloadCloud(m,f){if(!f||!Number.isInteger(f.size)||f.size<1||f.size>16*1024*1024||!/^[a-f0-9]{64}$/.test(f.sha256))throw Error(tr('ข้อมูลไฟล์ไม่ถูกต้อง','Invalid file metadata'));let b=await(await readCloud('/v1/cloud/file?'+qp({model:m.id,kind:f.kind,sha:f.sha256,name:f.name,source:f.source}))).arrayBuffer();if(b.byteLength!==f.size||await sha256(b)!==f.sha256)throw Error(tr('ไฟล์ไม่ผ่านการตรวจสอบ SHA-256','File SHA-256 verification failed'));return b}
function picked(id){let v=$(id).value;return v===''?null:cloudFiles[Number(v)]}
async function loadPair(){if(cloudBusy||!pickModel)return;let m=pickModel,b=picked('cloudBin'),x=picked('cloudXdf'),ref=picked('cloudStock');if(!b||!x){cs(tr('กรุณาเลือก BIN และ XDF','Choose BIN and XDF'));return}setBusy(true);try{cs(tr('กำลังดาวน์โหลดและตรวจสอบไฟล์…','Downloading and verifying files…'));let [bb,xx,rr]=await Promise.all([downloadCloud(m,b),downloadCloud(m,x),ref?downloadCloud(m,ref):Promise.resolve(null)]);let parsed=parse(new TextDecoder().decode(xx));if(!parsed.length||!parsed.some(t=>t.a+t.r*t.c*t.bits/8<=bb.byteLength))throw Error(tr('XDF ไม่มีตารางที่รองรับหรือขนาด BIN ไม่ตรง','No supported XDF tables or BIN size mismatch'));if(rr&&rr.byteLength!==bb.byteLength)throw Error(tr('ขนาด BIN อ้างอิงไม่ตรง','Reference BIN size mismatch'));resetDraft();pairIdentity={ecu:m.ecuCode,binSHA:b.sha256,xdfSHA:x.sha256};bin=bb;stock=rr;flashLoaded={id:m.id,name:b.name,meta:b,bytes:bb,reference:rr};tables=parsed;mode='current';activeModel=m;updateVehicleIdentity(m,'cloud');options();$('activeModel').textContent=m.name+' • '+m.id;$('cloudModal').classList.add('hidden');cs(tr('เปิดไฟล์สำเร็จ','Files loaded'))}catch(e){cs(e.message)}finally{setBusy(false)}}
async function uploadCloud(archive=false){if(cloudBusy||(!archive&&!pickModel))return;let f=$(archive?'archiveFile':'uploadFile').files[0];if(!f){cs(tr('เลือกไฟล์ก่อน','Choose a file first'));return}let kind=f.name.split('.').pop().toLowerCase();if(f.size<1||f.size>16*1024*1024||!(archive?kind==='zip':['bin','xdf'].includes(kind))){cs(tr('ไฟล์ไม่ถูกต้องหรือเกิน 16 MB','Invalid file or exceeds 16 MB'));return}setBusy(true);let success=false;try{cs(tr('กำลังอัปโหลดขึ้น Cloud…','Uploading to cloud…'));let data=await f.arrayBuffer(),d=await(await api(archive?'/v1/cloud/import':'/v1/cloud/upload?'+qp({model:pickModel.id,kind,name:f.name}),{method:'POST',headers:{'Content-Type':'application/octet-stream'},body:data})).json();if(d.sha256!==await sha256(data))throw Error(tr('ผลตรวจสอบไฟล์ไม่ตรง','Upload hash mismatch'));success=true;$(archive?'archiveFile':'uploadFile').value='';cs(tr('อัปโหลดและตรวจสอบสำเร็จ','Uploaded and verified'))}catch(e){cs(e.message)}finally{setBusy(false)}if(success){await refreshCatalog();if(pickModel)await selectModel(pickModel,false)}}
$('openCloud').onclick=openCloud;$('activeModel').onclick=openCloud;$('cloudClose').onclick=()=>{if(cloudBusy)return;if(!bin||!tables.length){try{if(window.webkit?.messageHandlers?.tuneExit)window.webkit.messageHandlers.tuneExit.postMessage('home');else window.TuneCloud?.exitPicker()}catch(e){};return}$('cloudModal').classList.add('hidden')};$('cloudBack').onclick=showModels;$('modelSearch').oninput=drawModels;$('familyFilter').onchange=drawModels;$('refreshCloud').onclick=()=>{if(pickModel)selectModel(pickModel,false);else{drawModels();refreshCatalog()}};$('connectCloud').onclick=async()=>{if(cloudBusy)return;setBusy(true);let ok=false;try{let validated=settings();await api('/v1/cloud/status');if(validated.base!==settings().base||validated.key!==settings().key)return;storeSettings();$('cloudConfig').open=false;cs(tr('เชื่อมต่อ Cloud แล้ว','Cloud connected'));ok=true}catch(e){cs(e.message)}finally{setBusy(false)}if(ok){await refreshCatalog();if(pickModel)await selectModel(pickModel)}};$('loadPair').onclick=loadPair;$('uploadButton').onclick=()=>uploadCloud(false);$('archiveButton').onclick=()=>uploadCloud(true);
function storageError(){$('configTitle').textContent=tr('บันทึกหรือลบรหัสไม่ได้','Credential storage failed');$('cloudConfig').open=true}
$('forget').textContent=tr('ลืมรหัส','Forget key');
$('forget').onclick=()=>{
 let base='https://philin-database.onrender.com',key='';
 $('cloudKey').value='';$('offline').textContent=words.offline;cs(tr('กรอกรหัสเพื่อเชื่อมต่อใหม่','Enter key to reconnect'));
 try{if(window.webkit?.messageHandlers?.tuneCloud)window.webkit.messageHandlers.tuneCloud.postMessage({base,key});else if(!window.TuneCloud.save(base,key))storageError()}catch(e){storageError()}
};
$('cloudBase').oninput=()=>{$('cloudKey').value='';$('offline').textContent=words.offline};
$('configTitle').textContent=tr('ตั้งค่า Cloud • จำรหัสบนเครื่องเมื่อเชื่อมต่อสำเร็จ','Cloud settings • Remember key after connecting');
$('lambdaOpen').onclick=$('lambdaCloud').onclick=()=>{$('lambdaPanel').hidden=false};
$('lambdaClose').textContent=ct.cloudClose;$('lambdaClose').onclick=()=>{$('lambdaPanel').hidden=true};
$('lambdaHint').textContent=tr('กรอกค่าจาก Wideband เอง • ถ้าตั้งสเกลเบนซิน 14.7 ให้ใช้ 14.7 แม้เติม E20','Manual wideband reading • Use 14.7 for a 14.7 gasoline display even with E20');
$('lambdaLabel').textContent=tr('AFR บนเครื่องวัด','Displayed AFR');$('scaleLabel').textContent=tr('สเกลเครื่องวัดที่ λ = 1','Gauge AFR at λ = 1');
$('lambdaInfo').textContent=tr('เทียบกับจุดสมดุลเท่านั้น • ไม่ใช่ค่าเป้าหมายจูนหรือค่าที่อ่านจาก ECU','Relative to stoichiometric only • Not a tuning target or a live ECU reading');
function calcLambda(){
 const read=id=>{let s=$(id).value.trim().replace(',','.');return /^[0-9]+([.][0-9]+)?$/.test(s)?Number(s):NaN};
 let x=read('afrRead'),y=read('afrScale'),l=x/y;
 $('lambdaOut').textContent=x>0&&x<=100&&y>=1&&y<=50?'λ = '+l.toFixed(3)+' · '+(l<1?tr('หนา','Rich'):l>1?tr('บาง','Lean'):tr('สมดุล','Stoichiometric')):'λ = —';
}
$('afrRead').oninput=$('afrScale').oninput=calcLambda;calcLambda();

const flashProfiles=Object.freeze({
 'K0WL-T01':{size:393216,family:'Keihin',speed:false},
 'K0WM-TA1':{size:393216,family:'Keihin',speed:false}
});
function flashCode(value){return String(value||'').trim().toUpperCase().replace(/^30400-/,'')}
function flashProfile(model){let id=flashCode(model?.id),code=flashCode(model?.ecuCode);return id===code&&Object.hasOwnProperty.call(flashProfiles,id)?flashProfiles[id]:null}
let flashContext=null,flashSerial=0,flashBusy=false,flashLoaded=null;
function flashReset(){flashSerial++;flashBusy=false;$('flashCheck').disabled=false;$('flashResult').textContent=tr('ยังไม่ได้ตรวจสอบไฟล์','File not checked');}
function flashSourceChange(){flashReset();$('flashFileArea').hidden=$('flashSource').value!=='local'}
function flashOption(value,name){let o=document.createElement('option');o.value=value;o.textContent=name;$('flashSource').append(o)}
function flashOpenPanel(fromDetail=false){
 let m=fromDetail?pickModel:activeModel,p=flashProfile(m),f=fromDetail&&m?picked('cloudBin'):null;
 let loaded=flashLoaded&&m&&flashLoaded.id===m.id&&flashLoaded.bytes===bin?flashLoaded:null;
 flashContext={model:m,profile:p,cloud:f,loaded};
 $('flashPanel').hidden=false;$('flashECU').value='';$('flashFile').value='';$('flashSource').replaceChildren();
 if(loaded)flashOption('loaded',tr('BIN ที่เปิดแล้ว','Loaded BIN')+' • '+loaded.name);
 if(f)flashOption('cloud',tr('Cloud BIN ที่เลือก','Selected Cloud BIN')+' • '+f.name);
 flashOption('local',tr('ไฟล์ BIN บนเครื่อง','Local BIN file'));
 $('flashSource').value=loaded?'loaded':f?'cloud':'local';
 $('flashVehicle').textContent=m?m.name+' / '+m.ecuCode:tr('ยังไม่ได้เลือกรุ่นรถ • กลับไปเลือกในคลัง','No vehicle selected • Select a model in the library');
 $('flashProtocol').textContent=p?tr('โปรไฟล์คลัง 384 KiB\nขั้นตรวจไฟล์: เปิดใช้\nเขียนปกติ: รอทดสอบโปรโตคอลกับ ECU จริง\nSpeed Write: ยังไม่ยืนยันกับโปรไฟล์นี้\nRecovery และ ECU checksum: ยังไม่ยืนยัน','384 KiB catalog profile\nFile preflight: enabled\nNormal write: actual ECU protocol test pending\nSpeed Write: not verified for this profile\nRecovery and ECU checksum: unverified'):tr('ยังไม่มีโปรไฟล์ที่ตรวจสอบได้สำหรับรหัสนี้','No reviewed profile for this ECU ID');
 flashSourceChange();
}
async function flashInspect(){
 if(flashBusy)return;
 const ctx=flashContext,seq=++flashSerial,src=$('flashSource').value,manual=flashCode($('flashECU').value),local=$('flashFile').files[0];
 let result=[],status=(s)=>{if(seq===flashSerial)$('flashResult').textContent=s};
 flashBusy=true;$('flashCheck').disabled=true;status(tr('กำลังตรวจสอบ…','Checking…'));
 try{
  if(!ctx?.model||!ctx.profile)throw Error(tr('ยังไม่มีโปรไฟล์สำหรับ ECU นี้ • เลือกรุ่นให้ตรงก่อน','No reviewed profile • Select the exact ECU model first'));
  if(manual!==flashCode(ctx.model.ecuCode))throw Error(tr('รหัสที่กรอกไม่ตรงกับรุ่นที่เลือก','Entered ECU label does not match the selected model'));
  let data,name,meta=null,reference=null;
  if(src==='loaded'&&ctx.loaded&&ctx.loaded.bytes===bin){data=ctx.loaded.bytes;name=ctx.loaded.name;meta=ctx.loaded.meta;reference=ctx.loaded.reference;}
  else if(src==='cloud'&&ctx.cloud){meta=ctx.cloud;data=await downloadCloud(ctx.model,meta);name=meta.name;}
  else if(src==='local'&&local){if(!/\.bin$/i.test(local.name)||local.size!==ctx.profile.size)throw Error(tr('ต้องเป็น BIN ขนาด 393216 ไบต์','Expected a 393216-byte BIN file'));data=await local.arrayBuffer();name=local.name;reference=ctx.loaded?.reference||null;}
  else throw Error(tr('เลือกไฟล์ BIN ที่ต้องการตรวจ','Choose a BIN file to check'));
  if(seq!==flashSerial)return;
  if(data.byteLength!==ctx.profile.size)throw Error(tr('ขนาดไฟล์ไม่ตรงกับโปรไฟล์','BIN size does not match the profile')+' • '+data.byteLength+' / '+ctx.profile.size+' B');
  if(data.byteLength===0)throw Error(tr('ไฟล์ว่าง','Empty file'));
  const bytes=new Uint8Array(data),first=bytes[0];if(bytes.every(v=>v===first))throw Error(tr('ข้อมูลทั้งไฟล์เหมือนกันหมด • ไม่ใช่ภาพเฟิร์มแวร์ที่ใช้งานได้','Entire file contains the same byte • Not a usable firmware image'));
  let digest=await sha256(data);if(meta&&(meta.size!==data.byteLength||meta.sha256!==digest))throw Error(tr('ไฟล์ไม่ตรงกับข้อมูลบน Cloud','File does not match Cloud metadata'));
  if(seq!==flashSerial)return;
  result.push(tr('ผ่านการตรวจเบื้องต้น (ไม่ใช่การอนุญาตเขียน)','Preflight passed (not authorization to write)'),name,ctx.model.ecuCode+' • '+data.byteLength+' B','SHA-256: '+digest,meta?tr('ตรงกับ SHA-256 ในคลัง Cloud','Matches Cloud SHA-256'):tr('SHA-256 ที่คำนวณจากไฟล์บนเครื่อง • ไม่มีค่าอ้างอิงที่เชื่อถือได้','Local file SHA-256 • No trusted reference digest'));
  if(reference&&reference.byteLength===data.byteLength){let r=new Uint8Array(reference),diff=0;for(let i=0;i<bytes.length;i++)if(bytes[i]!==r[i])diff++;result.push(tr('จำนวนไบต์ที่ต่างจาก BIN อ้างอิงที่เลือก: ','Bytes different from selected reference BIN: ')+diff)}
  result.push(tr('รหัส ECU ตรงกับข้อความที่กรอกเองเท่านั้น • ยังไม่ได้อ่านจากกล่องจริง','ECU label matches manual input only • Not read from ECU'),tr('ยังไม่ตรวจ ECU checksum หรือตำแหน่งแผนที่ • ไม่ได้ส่งคำสั่งเขียน','ECU checksum and map offsets not verified • No write commands sent'));
  status(result.join('\n'));
 }catch(e){status(tr('ไม่ผ่าน / ยังไม่พร้อม: ','Not ready / failed: ')+e.message)}
 finally{if(seq===flashSerial){flashBusy=false;$('flashCheck').disabled=false}}
}
$('flashTitle').textContent=tr('เตรียมแฟลช / ตรวจไฟล์','Flash preparation / file check');
$('flashOpen').textContent=$('flashCloud').textContent=tr('เตรียมแฟลช','Flash prep');
$('flashClose').textContent=ct.cloudClose;
$('flashWarning').textContent=tr('โหมดตรวจสอบแบบออฟไลน์ • ปิดการเขียน ECU จริง','Offline inspection • ECU writing disabled');
$('flashECULabel').textContent=tr('กรอกรหัสที่อ่านจากสติกเกอร์กล่อง ECU (ตรวจด้วยตนเอง)','Enter the ECU label (manual cross-check)');
$('flashSourceLabel').textContent=tr('แหล่งไฟล์ BIN','BIN source');
$('flashFileLabel').textContent=tr('เลือกไฟล์เดิมหรือไฟล์รีแมพ','Select stock or remapped BIN');
$('flashHint').textContent=tr('รหัสและขนาดตรงกันยังไม่ได้ยืนยันว่าแฟลชได้ • ไฟล์บนเครื่องไม่ถูกอัปโหลด','Matching ID and size alone do not establish flash compatibility • Local files are not uploaded');
$('flashProtocolTitle').textContent=tr('สถานะโปรโตคอล','Protocol status');
$('flashCheck').textContent=tr('ตรวจสอบ BIN','Check BIN');
$('flashOpen').onclick=()=>flashOpenPanel(false);$('flashCloud').onclick=()=>flashOpenPanel(true);
$('flashClose').onclick=()=>{$('flashPanel').hidden=true;flashReset();flashContext=null};
$('flashECU').oninput=$('flashFile').onchange=flashReset;$('flashSource').onchange=flashSourceChange;$('flashCheck').onclick=flashInspect;

async function autoADV(){
  $('modelRow').hidden=true;$('modelPick').hidden=true;$('activeModel').disabled=true;$('flashOpen').hidden=true;
  $('offline').textContent=tr('SIM • ADV160 • ออฟไลน์','SIM • ADV160 • Offline');
  $('activeModel').textContent='ADV160 • 30400-K0WM-TA1';
  try{
    function bytes(kind){let data=window.advRef?.[kind]||'';if(!data&&window.PhiLinPhotos){for(let o=0;o<1000000;o+=24000){let v=window.PhiLinPhotos.adv(kind,o);if(!v)break;data+=v}}return Uint8Array.from(atob(data),c=>c.charCodeAt(0)).buffer}
    let bb=bytes('bin'),xx=bytes('xdf');
    if(bb.byteLength!==393216||xx.byteLength!==55721||await sha256(bb)!=="f1fa68aaa8320300594464cf8b8670eacb9145c0e7a1c8fa9086153f34e5a1d8"||await sha256(xx)!=="c0dad3491814a2296cfa7c4d451451aac489632a26dade33aa499a271e2c44b4")throw Error(tr('ไฟล์ ADV160 ไม่ผ่าน SHA-256','ADV160 file hash mismatch'));
    let parsed=parse(new TextDecoder().decode(xx));if(!parsed.length||!parsed.some(t=>t.a+t.r*t.c*t.bits/8<=bb.byteLength))throw Error(tr('เปิดตารางไม่ได้','Cannot parse supported tables'));
    resetDraft();pairIdentity={ecu:'30400-K0WM-TA1',binSHA:'f1fa68aaa8320300594464cf8b8670eacb9145c0e7a1c8fa9086153f34e5a1d8',xdfSHA:'c0dad3491814a2296cfa7c4d451451aac489632a26dade33aa499a271e2c44b4'};bin=bb;stock=bb;tables=parsed;mode='current';activeModel=modelCatalog.find(m=>m.id==='K0WM-TA1')||{id:'K0WM-TA1',name:'Honda ADV160',ecuCode:'30400-K0WM-TA1'};updateVehicleIdentity(activeModel,'sim');options();msg(tr('BIN/XDF ตรง SHA-256 • อ่านและจำลองเท่านั้น','BIN/XDF SHA-256 matched • Read and preview only'));
  }catch(e){$('grid').textContent=e.message;msg(e.message)}
}

/* Live language switching: do not reload the page or change map edits. */
function setTuneLanguage(next){
 const value=Boolean(next);if(value===th)return;
 th=value;document.documentElement.lang=th?'th':'en';setGesture(gestureMode);$('gesturePick').querySelector('[value=zoom]').textContent=tr('ซูม','Zoom');$('viewMode').querySelector('[value=table]').textContent=tr('ตาราง','Table');$('viewMode').querySelector('[value=2d]').textContent=tr('กราฟ 2D','2D Graph');$('viewMode').querySelector('[value=3d]').textContent=tr('กราฟ 3D','3D Graph');$('moreEdit').textContent=$('advancedEdit').hidden?tr('เพิ่มเติม ▾','More ▾'):tr('ซ่อน ▴','Hide ▴');compactLabels();
 const lex={
  modelPick:['เลือกรถ','Select vehicle'],openCloud:['เลือกรถ / คลัง Cloud','Vehicle / Cloud library'],
  current:['ปัจจุบัน','Current'],reference:['อ้างอิง','Reference'],delta:['ส่วนต่าง %','Delta %'],
  panMode:['เลื่อน','Pan'],zoomMode:['ซูม','Zoom'],selectMode:['เลือกช่อง','Select'],
  preview:['ใช้ค่าร่าง %','Apply draft %'],saveDraft:['บันทึกร่าง','Save draft'],
  undoDraft:['ย้อนกลับ','Undo'],clear:['ล้างการเลือก','Clear selection'],
  mapTools:['เครื่องมือ ▼','Tools ▼'],toolsTitle:['เครื่องมือปรับตาราง (ร่าง)','Map editing tools (draft)'],
  toolsClose:['ปิด','Close'],toolApply:['ใช้กับช่องที่เลือก','Apply to selected cells'],
  toolsHelp:['เลือกช่องในตารางก่อน • ทำกับร่างเท่านั้น • กดย้อนกลับเพื่อคืนค่า','Select cells in the map • Draft only • Use Undo to revert'],
  toolReferenceLabel:['BIN อ้างอิง','Reference BIN'],
  cloudTitle:['เลือกรุ่นรถ / รหัส ECU','Select vehicle / ECU'],
  cloudBack:['เลือกรุ่นอื่น','Other model'],cloudClose:['ปิด','Close'],refreshCloud:['รีเฟรช','Refresh'],
  loadPair:['เปิดตาราง','Open map'],connectCloud:['เชื่อมต่อ','Connect'],forget:['ลืมรหัส','Forget key'],
  flashTitle:['เตรียมแฟลช / ตรวจไฟล์','Flash preparation / file check'],
  flashClose:['ปิด','Close'],flashCheck:['ตรวจสอบ BIN','Check BIN'],
  lambdaClose:['ปิด','Close'],lambdaLabel:['AFR บนเครื่องวัด','Displayed AFR'],
  scaleLabel:['สเกลเครื่องวัดที่ λ = 1','Gauge AFR at λ = 1'],
  uploadButton:['อัปโหลดไฟล์','Upload file'],archiveButton:['นำเข้าฐานข้อมูล','Import database'],
  binLabel:['BIN','BIN'],xdfLabel:['XDF','XDF']
 };
 for(const [id,vals] of Object.entries(lex)){let el=$(id);if(el)el.textContent=vals[th?0:1]}
 $('ecuMatchLabel').textContent=tr('รหัส ECU','ECU code');$('ecuMatchBtn').textContent=tr('จับคู่ไฟล์','Match files');showECUMatch();
 const placeholders={modelSearch:['ค้นหาชื่อรถ / ปี / รหัส ECU','Search name / year / ECU'],cloudKey:['รหัส API ส่วนตัว','Private API key']};
 for(const [id,vals] of Object.entries(placeholders)){let el=$(id);if(el)el.placeholder=vals[th?0:1]}
 const wordChanges={
  l1:['BIN ที่ใช้งาน','Current BIN'],l2:['BIN อ้างอิง (ไม่บังคับ)','Reference BIN (optional)'],
  sub:['วิเคราะห์ตารางออฟไลน์ • รุ่นทดลอง','Offline calibration review • Preview'],
  files:['ไฟล์ BIN / XDF','BIN / XDF files']
 };
 for(const [id,vals] of Object.entries(wordChanges)){let el=$(id);if(el)el.textContent=vals[th?0:1]}
 const operation=$('toolOperation'),id=operation.value;operation.replaceChildren();
 for(const [key,tha,eng] of toolSpecs){let opt=document.createElement('option');opt.value=key;opt.textContent=tr(tha,eng);operation.append(opt)}
 operation.value=id;showToolDetails();
 $('fitGrid').textContent=focusGrid?tr('ออกเต็มจอ','Exit full screen'):tr('พอดีจอ','Fit');
 $('toolReferenceStatus').textContent=stock&&stock!==bin?tr('โหลด BIN อ้างอิงแล้ว','Reference BIN loaded'):tr('เลือก BIN อ้างอิงจากเครื่อง','Choose a reference BIN');
 updateVehicleIdentity(activeModel,activeIdentitySource);
 $('offline').textContent=bin?tr('คลังออฟไลน์ • ร่างเท่านั้น','Offline catalog • Draft only'):tr('ออฟไลน์ • จำลองเท่านั้น','OFFLINE • Preview only');
 if(!$('cloudModal').classList.contains('hidden')&&!pickModel)drawModels();
 if(bin&&tables.length){render();updateCompactTitle(tables[Number($('tables').value)])}
 else $('grid').textContent=tr('เลือกรถและตารางเพื่อเริ่มใช้งาน','Select a vehicle and map to begin');
 $('lock').textContent=tr('แก้ร่างเท่านั้น • ไม่แก้ BIN ไม่เขียน ECU • ยังไม่ยืนยัน Checksum หรือความถูกต้องของ XDF','Draft only • Do not flash unverified BIN');
}

function compactLabels(){
 $('tuneHome').setAttribute('aria-label',tr('หน้าหลัก','Home'));$('graphReset').textContent=tr('คืนมุมมอง','Reset view');

 $('saveBin').textContent=tr('บันทึก BIN','Save BIN');$('writeECU').textContent=tr('เขียน ECU','Write ECU');
 $('writeECU').title=tr('ตรวจไฟล์เท่านั้น • ยังไม่เปิดการเขียนจริง','File preflight only • ECU writing disabled');
 $('workspaceMore').setAttribute('aria-label',tr('เพิ่มเติม','More'));
 $('workspaceMenuTitle').textContent=tr('เมนูจูน','Tune menu');$('workspaceClose').textContent=tr('ปิด','Close');$('binCancel').textContent=tr('ยกเลิก','Cancel');$('binAccept').textContent=tr('บันทึกเพื่อตรวจสอบ','Save for inspection');$('binConfirmText').textContent=tr('บันทึก BIN สำหรับตรวจสอบเท่านั้น • เช็กซัมยังไม่ยืนยัน ห้ามแฟลช ECU','Export inspection-only BIN • ECU checksum is unverified. Do not flash.');
 $('categoryPick').setAttribute('aria-label',tr('หมวดตาราง','Map category'));
 $('tables').setAttribute('aria-label',tr('ตารางย่อย','Map'));
 $('fitGrid').textContent=tr('พอดีจอ','Fit');
 updateCompactTitle(tables[Number($('tables').value)]);
 if(!$('binConfirm').hidden)labelSaveDialog();
}
compactLabels();
$('tuneHome').onclick=()=>{try{if(window.webkit?.messageHandlers?.tuneExit)window.webkit.messageHandlers.tuneExit.postMessage('home');else window.TuneCloud?.exitPicker()}catch(e){}};
$('tuneLanguage').onclick=()=>{const next=!th;setTuneLanguage(next);try{if(window.webkit?.messageHandlers?.tuneLanguage)window.webkit.messageHandlers.tuneLanguage.postMessage(next?'1':'0');else window.TuneCloud?.setLanguage(next)}catch(e){}};
$('workspaceMore').onclick=()=>{$('workspacePanel').hidden=!$('workspacePanel').hidden};
$('workspaceClose').onclick=()=>{$('workspacePanel').hidden=true};
$('modelPick').onclick=()=>{$('workspacePanel').hidden=true;openCloud()};
$('writeECU').onclick=()=>{$('workspacePanel').hidden=true;flashOpenPanel(false)};
let exportKind='bin',exportBusy=false;
function fileStem(model,date){const p=n=>String(n).padStart(2,'0');const label=String(model||'PhiLin').normalize('NFC').replace(/[^\p{L}\p{M}\p{N} _-]/gu,'_').trim().replace(/\s+/g,'_').slice(0,60)||'PhiLin';return label+'_'+date.getFullYear()+'-'+p(date.getMonth()+1)+'-'+p(date.getDate())+'_'+p(date.getHours())+'-'+p(date.getMinutes())+'-'+p(date.getSeconds())}
function validExportName(stem,ext){const name=String(stem||'').trim().replace(new RegExp('\\.'+ext+'$','i'),'');return name.length>0&&name.length<=110&&/^[\p{L}\p{M}\p{N} _-]+$/u.test(name)?name+'.'+ext:null}
function labelSaveDialog(){const isBin=exportKind==='bin';$('binDialogTitle').textContent=isBin?tr('บันทึก BIN','Save BIN'):tr('บันทึกร่าง','Save draft');$('binNameLabel').textContent=tr('ชื่อไฟล์','File name');$('binFileExt').textContent='.'+exportKind;$('binAccept').textContent=tr('บันทึก','Save');$('binConfirmText').textContent=isBin?tr('ไฟล์สำหรับตรวจสอบเท่านั้น • เช็กซัมยังไม่ยืนยัน ห้ามแฟลช ECU','Inspection only • Unverified checksum. Do not flash ECU.') : tr('ไฟล์ร่างการแก้ตาราง ไม่ใช่ BIN','Draft edits only, not a BIN')}
function openSaveDialog(kind){if(exportBusy)return;if(!bin||!tables.length){$('draft').textContent=tr('ยังไม่มีคู่ BIN/XDF','No BIN/XDF pair loaded');return}if(kind==='json'&&(!edits.size||!pairIdentity)){$('draft').textContent=tr('ยังไม่มีค่าร่างที่บันทึกได้','No draft changes to save');return}if(kind==='bin'&&__AUTO_ADV__&&!__BROWSE__){$('draft').textContent=tr('ออก SIM ก่อนบันทึก BIN','Exit SIM before saving BIN');return}exportKind=kind;labelSaveDialog();$('binName').value=fileStem(activeModel?.name||activeModel?.id||pairIdentity?.ecu||'PhiLin',new Date());$('binNameError').textContent='';$('workspacePanel').hidden=true;$('binConfirm').hidden=false}
$('saveBin').onclick=()=>openSaveDialog('bin');$('binCancel').onclick=()=>{$('binConfirm').hidden=true};
$('binAccept').onclick=async()=>{if(exportBusy)return;const filename=validExportName($('binName').value,exportKind);if(!filename){$('binNameError').textContent=tr('ชื่อไฟล์ต้องมีตัวอักษร ตัวเลข เว้นวรรค ขีดกลาง หรือขีดล่าง','Use letters, digits, spaces, hyphens or underscores');return}exportBusy=true;$('binConfirm').hidden=true;try{if(exportKind==='bin')await exportCandidateBIN(filename);else await saveDraft(filename)}finally{exportBusy=false}};
$('binName').addEventListener('keydown',e=>{if(e.key==='Enter'){$('binAccept').click();e.preventDefault()}});
async function exportCandidateBIN(filename){
 if(!bin||!tables.length){$('draft').textContent=tr('ยังไม่มีคู่ BIN/XDF','No BIN/XDF pair loaded');return}
 if(__AUTO_ADV__&&!__BROWSE__){$('draft').textContent=tr('ออก SIM ก่อนบันทึก BIN','Exit SIM before saving BIN');return}
 try{
  const out=buildCandidateBIN(bin,tables,edits);
  let encoded='',bytes=new Uint8Array(out);for(let i=0;i<bytes.length;i+=16384)encoded+=String.fromCharCode(...bytes.subarray(i,i+16384));
  const payload=btoa(encoded);
  let ok=window.webkit?.messageHandlers?.tuneBin?await window.webkit.messageHandlers.tuneBin.postMessage(JSON.stringify({name:filename,data:payload})):window.TuneCloud?.saveBin(JSON.stringify({name:filename,data:payload}));
  if(!ok)throw Error('native save failed');
  $('draft').textContent=tr('เตรียมไฟล์ BIN สำหรับบันทึกแล้ว • ห้ามแฟลช','Inspection BIN ready to save • DO NOT FLASH');
 }catch(e){$('draft').textContent=tr('บันทึก BIN ไม่สำเร็จ: ','BIN export failed: ')+e.message}
}
function buildCandidateBIN(original,maps,changes){
 const out=original.slice(0),view=new DataView(out),src=new DataView(original),written=new Map();
 for(const [key,e] of changes){
  const candidates=maps.filter(t=>t.a===e.offset&&t.bits===e.bits&&t.name===e.table);
  if(candidates.length!==1)throw Error('ambiguous XDF table');
  const t=candidates[0],i=e.index,off=t.a+i*t.bits/8;
  if(key!==editKey(t,i)||!Number.isInteger(i)||i<0||i>=t.r*t.c||off<0||off+t.bits/8>out.byteLength||![8,16].includes(t.bits)||!validDraftValue(t,e.value))throw Error('invalid XDF cell');
  const old=t.bits===8?(t.f&1?src.getInt8(off):src.getUint8(off)):(t.f&1?src.getInt16(off,!!(t.f&2)):src.getUint16(off,!!(t.f&2)));
  if(Math.abs(old*t.ab[0]+t.ab[1]-e.original)>1e-7)throw Error('source cell mismatch');
  const raw=Math.round((e.value-t.ab[1])/t.ab[0]),buf=new ArrayBuffer(t.bits/8),v=new DataView(buf);
  if(t.bits===8){if(t.f&1)v.setInt8(0,raw);else v.setUint8(0,raw)}else{if(t.f&1)v.setInt16(0,raw,!!(t.f&2));else v.setUint16(0,raw,!!(t.f&2))}
  const bv=new Uint8Array(buf);for(let k=0;k<bv.length;k++){if(written.has(off+k)&&written.get(off+k)!==bv[k])throw Error('overlapping XDF edits');written.set(off+k,bv[k]);view.setUint8(off+k,bv[k])}
 }return out
}


/* Live ECU identity gates the automatic selection. File editing remains draft only. */
async function autoOpenRealTime(){
  const code=decode64('__LIVE_CODE_B64__'), connected=__LIVE_CONNECTED__, last=decode64('__PROFILE_B64__');
  const matches=code?modelCatalog.filter(m=>m.ecuCode===code):[];
  if(connected&&matches.length===1){
    const m=matches[0],pairs=goodPairs(m);
    $('ecuMatchInput').value=m.ecuCode;
    const p=pairs.find(p=>p.id===last);
    if(p){await openOffline(m,p);return}
    openCloud();await selectModel(m,false);return
  }
  if(!connected&&last){
    const m=modelCatalog.find(m=>goodPairs(m).some(p=>p.id===last));
    if(m){await openOffline(m,goodPairs(m).find(p=>p.id===last));return}
  }
  $('offline').textContent=connected?(code?tr('ไม่พบรุ่นในคลัง','ECU not found in catalog'):tr('รอรหัส ECU จากรถ','Waiting for ECU ID')):tr('ยังไม่เชื่อมต่อรถ','Vehicle disconnected');
  $('grid').textContent=connected?tr('ยังไม่มีคู่ไฟล์ตรง ECU • ไม่เลือกไฟล์แทน','No exact ECU pair • no substitute'):tr('เลือกไฟล์ในคลังเพื่อดูออฟไลน์','Choose files for offline review');
}

if(__AUTO_ADV__&&!__BROWSE__){autoADV()}
else if(!__BROWSE__){autoOpenRealTime()}
else{openCloud()}
</script></body></html>
"""#
}
