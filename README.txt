PhiLin GPS Connect 1.2 / Navigation prototype
Replace all five files in existing GitHub repository, build using existing Codemagic workflow.
Flash matching PhiLin V1.9 firmware first. Landscape only (0 or 180 degrees). PSRAM required.
Start GPS, search destination explicitly, choose result, start navigation. Keep app foreground and screen unlocked. Internet and local Wi-Fi must both work.
Public OSM tiles, Nominatim and OSRM are low-volume test services, no offline prefetch. OSRM driving profile is car-oriented, NOT motorcycle validated; do not rely on this for road safety. Route guidance is approximate, not production navigation. Location/search is sent to online services. No API key. No guaranteed service availability.
Map frames use multipart RGB565 307200 bytes; ESP32 returns to dashboard after 5 seconds without frame. GPS endpoint unchanged.
Not compiled or tested on hardware. Test parked first. Keep original firmware and IPA for rollback.

V1.4: Apple MapKit + Nominatim search, up to 10 results sorted by straight-line distance from a recent GPS fix. Enter lat,lon for direct coordinates. No GPS: provider order, no distance. Existing navigation transport unchanged.

V1.5: independent foreground GPS, search fix up to 30s old and 200m accuracy, local search bias ~10km, live distance sorting. Search waits for a valid fix; retry when ready. No ESP32 change.

V1.6.6: display up to 30 unique search results, sorted by straight-line distance when GPS is available. Existing V1.6.3 navigation and firmware protocol unchanged. Use with PhiLin V1.9.5.

V1.6.6: Smooth night palette to preserve raster text edges; 30 search results unchanged.

V1.6.6: Valhalla motorcycle routing, hard exclusions requested; rejects response warnings and never falls back to car routing. Public server may reject/ignore unsupported options; road data may be incomplete. Obey signs. Duration hours/minutes. Night monotonic luminance transform.

V1.6.8: No app-level trip distance cap. On Valhalla error 154, recursively split at geographic midpoint, join snapped sections within 2m, sum distance/time. Midpoints may be unsuitable; failures are shown, not replaced with car routes. Existing hard exclusions retained; unsupported exclusions still fail closed. No live server or Xcode test.

V1.6.8: Interactive Apple MapKit phone preview, A/B, overview, zoom, recenter, North/Heading Up. Gauge frame unchanged. Route warnings visible; verify motorcycle restrictions. Not device tested.

PhiLinapp 1.8.3 — ECU Library
Native ECU catalog: 107 entries, search, family filter, favorites, recent, per-file details.
Cloud settings: enter your HTTPS Render base URL and PHILIN_API_KEY (key is session-only). Uses GET /v1/file/<sha256>, checks size and SHA-256, saves privately to ECUCache.
Offline catalog is metadata only; firmware files are not bundled. No ECU auto-detection, no automatic pair loading, no flashing or tuning. Compatibility remains unverified. Vehicle photos are not bundled; use authorized images later. Existing app color palette and native dashboard/navigation remain unchanged.
Source only: iOS syntax parsed, no Xcode or Android SDK build/device test performed.
