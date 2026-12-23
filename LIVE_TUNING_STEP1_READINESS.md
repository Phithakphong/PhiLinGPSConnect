# PhiLinapp — Live Tuning, Step 1 / การตรวจความพร้อมจูนสด

Status: **readiness-only / ยังไม่เปิดใช้จูนสด**
Platform parity: iOS and Android (Tune Studio shared HTML/JavaScript).
Vehicle under investigation: Honda ADV160, ECU `30400-K0WM-TA1`.

## What is verified / สิ่งที่ยืนยันได้
- The current PhiLin Seat K-Line bridge is read-only; do not send calibration writes.
- PhiLinapp can open BIN/XDF, edit a draft, show 2D/3D and export draft descriptions.
- The ECU part number is known from the car catalog **only**. A matching catalog ID is not proof that the physical motorcycle has that ECU/calibration.
- Existing logs reported `ecu=WAIT`, `valid02=0`, `table11=0` during K-Line connection trouble. A recessed connector pin was identified and must be repaired and verified.
- TunerPro RT supports RAM emulation only with compatible hardware or ECU-specific support. No verified K0WM-TA1 RAM table-write transport was found in the research.

## Step 1 code / สิ่งที่เพิ่ม
- Collapsible **Live Tune / Readiness** panel on Tune Studio, in Thai and English.
- Four gates: ECU identity, validated live ECU transport, RAM calibration support, real AFR measurement.
- **No button to write ECU RAM, ECU Flash or injector/ignition live values**.
- The existing draft editor is unchanged; BIN files and the actual motorcycle are not altered.
- No changes to Seat firmware, K-Line protocol, OTA or the installed apps on the users' devices.

## Hard gates before live-write implementation / เงื่อนไขก่อนเปิดจูนสด
1. Establish stable, verified K-Line replies using the repaired vehicle connector, with timestamps, CRC/checksum, successful table 11 and known identity where supported.
2. Verify the actual ECU ID against the read-only identification data and the selected BIN/XDF.
3. Obtain documented or independently reproducible ECU RAM write support, memory map and read-back verification for this exact ECU and firmware; **do not assume that K-Line diagnostic reads imply RAM write support**.
4. Define safe bounds, power loss recovery, rollback and a way to restore original values.
5. Have calibrated wideband O2 / lambda measurements before applying fuel or ignition changes to a running engine.
6. Test any live-write functionality on a bench ECU before considering an idling motorcycle. Do not road-test experimental write protocol.

## Next step / ขั้นต่อไป
With a safely repaired connector, collect and inspect a **read-only log** showing ECU identification, table 11 and relevant raw tables; compare the data against matching XDF. This is data inspection, not live tuning.
If no verified RAM write support is available, keep the K0WM-TA1 editor draft-only and evaluate supported emulator or external controller hardware separately.

## Reference information
- Official TunerPro: https://www.tunerpro.net/support.html
- TunerPro emulator FAQ: https://www.tunerpro.net/FAQEmulation.htm
- HDiag Pro list for stock ECU remapping: https://www.sooko.io/web.php/blog/hdiag-pro-remap-ecm-honda
- Separate example of live tuning using ECU RAM mapping: https://hondata.com/help/flashpro/live_tuning.htm (not evidence of Honda ADV160 support).
