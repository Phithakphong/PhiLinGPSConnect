PhiLin Direct BLE — V1.8.5 / Seat V2.0 (test source)

Install seat V2.0 by USB or existing gauge OTA only while stationary with stable power.
Gauge V8.8.18 retains the same protocol and does not require a change.
Open phone app, select Connect seat, grant Bluetooth permission, choose your own ADV_SEAT.
The read-only phone characteristic 6E400004-B5A3-F393-E0A9-E50E24DCCA9E is separate from the gauge notify characteristic.
Phone requests a 20-byte snapshot every 400 ms; data clears when ECU/connection is stale.
RPM and candidate values are experimental; AFR* is the prior experimental formula, not measured AFR or tuning advice.
Test phone only, gauge only, both connection orders, disconnect either peer, turn ECU off, reconnect.
No direct phone OTA, phone run-history recording, ECU ID auto-match or SD/cloud integration changes in this release. Existing gauge OTA, history and cloud library remain separate.
BLE peer admission is not authenticated in this test release. Do not expose to untrusted clients; existing OTA controls are unchanged.
No hardware build or Xcode/Android SDK build in this environment. Swift parser only.
