# PhiLinapp V1.8.39 — Real-time Tune / AFR map (experimental)

## User-facing behavior
- The menu is now **จูนเรียลไทม์ / Real-time Tune**, but editing stays **DRAFT ONLY**, with no ECU RAM or Flash writes.
- Opening Real-time Tune **does not force the car-selection dialog**. It opens the last user-selected offline BIN/XDF pair, if bundled and SHA-256 validated. If no pair has been selected, it tries **Honda ADV160 K0WM-TA1** default **Fuel 1** map from the offline catalog. If unavailable, the app asks to select a car instead of silently inventing a map.
- Catalog auto-selection is **not proof of physical ECU compatibility**. The ECU part number from catalog (e.g. `30400-K0WM-TA1`) is separate from the 5-byte ECM-ID actually read from the motorcycle.
- AFR table uses the same RPM/TPS axes as the selected fuel map (Fuel 1) and starts **blank** until valid AFR observations arrive.
- Record data with live/simulation status. After ending a run, an existing populated AFR report is exported automatically as CSV (in addition to the run log). No artificial AFR is written into an empty grid.
- Home screen shows **Seat version**, **ECM-ID from validated read response** where available from experimental Seat V2.11, otherwise **awaiting validated ECU reply**, and separately **catalog vehicle name/part code**.
- The new read-only metadata GATT characteristic is `6E400005-B5A3-F393-E0A9-E50E24DCCA9E`. Seat V2.10 does not provide it, so the app keeps operating with the old snapshot and displays ECM-ID pending.

## Boundaries / Safety
- Experimental Seat V2.11 attempts **one read-only 5-byte ECM-ID request** after validated Table 11 and known zero RPM. Its status is **unverified on the actual motorcycle**.
- ECM-ID bytes do not automatically establish ECU model or BIN compatibility; no automatic ECU write is allowed.
- Without a calibrated wideband/validated AFR source, cells will remain empty for live riding. Narrowband O2 raw voltage must not be relabeled as real AFR.
- Estimated correction is a research indication only; it must not cause live changes to fuel/ignition.
- No OTA, Smart Gauge, stored ECU file, or engine calibration is modified by this app update.

## Quality gates
- iOS and Android Tune Studio HTML/JavaScript are identical and their native UIs use the same offline catalog.
- Android APK is signed with the previous app certificate.
- iOS remains an unsigned IPA, requiring signing via Sideloadly.
- Build passing is not a phone-level or riding test.

## Test steps
1. Open the app in landscape and press Real-time Tune. Confirm the fuel map opens without the picker. Verify the header explicitly says catalog/unverified.
2. Open AFR Table. Verify its RPM/TPS axes equal Fuel 1, even when the grid has no AFR data.
3. Check Seat V2.10: version shows and ECM-ID stays pending. Do not infer a physical ECU ID.
4. Experimental Seat V2.11, engine OFF with ignition ON and repaired connector: verify real checksum-valid ECM-ID and app GATT read. This is a stationary experiment; not approved for riding.
5. If reliable wideband AFR exists, log synchronized samples and examine CSV cell means/coverage before suggesting any changes.
