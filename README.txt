PhiLin GPS Connect 1.0 — SwiftUI + Core Location
รองรับ iOS 16 ขึ้นไป / PhiLin V1.8.6

วิธี Build บน Mac: ติดตั้ง Xcode และ XcodeGen (brew install xcodegen)
เปิด Terminal ในโฟลเดอร์นี้ แล้วรัน xcodegen generate
เปิด PhiLinGPSConnect.xcodeproj ใน Xcode เลือก Signing & Capabilities > Team
เลือก Apple ID (Personal Team สำหรับทดสอบฟรี หากรองรับ) และเปลี่ยน Bundle ID ให้ไม่ซ้ำ
ต่อ iPhone เปิด Developer Mode หากระบบร้องขอ เลือกเครื่องแล้วกด Run
Windows ไม่สามารถรัน Xcode ได้ ต้องใช้ Mac หรือบริการ macOS Cloud ที่รองรับ signing
ไฟล์นี้เป็น source ไม่ใช่ IPA และยังไม่ได้ build/test บน iOS SDK

การใช้งาน: เชื่อม Wi-Fi PhiLin เปิดหน้า GPS บนจอ เปิดแอป กด START GPS
อนุญาตตำแหน่งแบบแม่นยำและ Local Network แล้วตรวจข้อมูลที่จอ
เริ่มขณะรถจอด ล้างค่าจำลองก่อนบันทึกการวิ่งจริง
ส่ง POST แบบ form ไปที่ http://192.168.4.1/api/gps ประมาณไม่เกิน 1.25 ครั้ง/วินาทีตาม GPS update
speed เป็น m/s, acc และ alt เป็นเมตร, heading เป็น course (ทิศทางเคลื่อนที่)
ไม่ส่งค่าความเร็ว/ความสูง/ทิศทางที่ไม่ valid; ไม่สร้างค่าจำลอง
Background location ตั้งค่าไว้แล้ว แต่ต้องทดสอบบนเครื่องจริง การล็อกจอหรือระบบพักแอปอาจขัดจังหวะ
HTTP ภายใน Wi-Fi ไม่เข้ารหัส ใช้เฉพาะเครือข่าย PhiLin ที่ไว้ใจได้
