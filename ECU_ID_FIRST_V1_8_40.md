# PhiLinapp 1.8.40 — ECU-first identity
- Seat V2.11 publishes 5-byte ECM-ID through the optional read-only characteristic. No module firmware change.
- Interoperability reference: 268 exact ECM-ID / ECU part-number associations observed in the supplied JameNoy Connect V2.51 lookup, cross-referenced against PhiLin's existing catalog. 53 IDs uniquely match existing part codes; 50 of those have supported paired axes. Reference data is not a physical ECU compatibility guarantee.
- Home shows the live ID and resolved model only while connected. Unknown IDs do not inherit ADV160 or the previous model. The SIM mode remains explicitly ADV160.
- Match exactly, never by ID prefix or similar part number. Automatically load a single available BIN/XDF file set (prefer Fuel 1); if multiple different file sets exist, choose one from the exact model. A chosen offline file is not an ECU read.
- Stop associating AFR cells with the old model when the ECU ID changes or the link drops. Real-time tuning remains analysis/draft-only. No RAM write, flashing, security bypass or recovery commands enabled.
- Reference workflow from JameNoy ECU Flash V13.1 user guide: identify ECU, match files, read live data, analyze AFR, review draft, validate checksum before any eventual flash. Byte-level write/erase, ECU-specific checksums and recovery are not established by this reference and require stationary bench captures and validation.
- Build and simulated UI selector tests are not a real motorcycle test. Record verified IDs and test with ignition on, engine off, safely stationary.
