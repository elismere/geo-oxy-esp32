# Geo-to-Oxy ESP32 BLE App

Pick **2 points** on Google Maps / Leaflet, convert their Geotag (`lat, lng`) coordinates into local Cartesian **`Oxy` coordinates (meters)** where **Point 1 = Origin $O(0,0)$** and **Point 2 = $P(x, y)$** (`+X` East, `+Y` North), and transmit the result to an **ESP32 over Bluetooth Low Energy (BLE)**.

## Project Structure

- `flutter_app/` — Complete Flutter Mobile App (Android & iOS) using `flutter_map` (Google Maps Roadmap/Hybrid/Satellite/Terrain tiles + OSM), `flutter_blue_plus`, and `geolocator`.
- `mobile_web_app/` — Instant-run Mobile-First Web App / PWA using Leaflet + Google Maps tiles + **Web Bluetooth API (`navigator.bluetooth`)** + built-in **ESP32 Simulator**.
- `esp32_firmware/esp32_oxy_ble/esp32_oxy_ble.ino` (synced with `C:\Users\ehrfds\Documents\Arduino\ble_LX7\ble_LX7.ino`) — ESP32 Nordic UART BLE bridge (`ESP32-RC-Receiver`) connecting Phone BLE ↔ STM32 `Serial1` (`TX=GPIO41`, `RX=GPIO42` @ `20000` baud) for both `!B...` RC commands and `Oxy` coordinates + live STM32 telemetry.
- `tests/test_oxy_math.py` — Unit tests verifying WGS84 ENU & Spherical forward/inverse math and BLE payload formatting.

---

## Coordinate System Definition (`Geotag -> Oxy`)

- **Point 1 (Origin $O$)**: $(\text{lat}_1, \text{lng}_1) \rightarrow (0, 0)$
- **Point 2 (Target $P$)**: $(\text{lat}_2, \text{lng}_2) \rightarrow (x, y)$ in meters
  - $+X$: **East** ($-X$: West)
  - $+Y$: **North** ($-Y$: South)
- **WGS84 Local Tangent Plane (ENU)**:
  - $\phi_m = \frac{\text{lat}_1 + \text{lat}_2}{2}$
  - $x = \Delta\lambda \cdot R_N(\phi_m) \cdot \cos(\phi_m)$
  - $y = \Delta\phi \cdot R_M(\phi_m)$
  - $d = \sqrt{x^2 + y^2}$, Compass Bearing $\theta = (\text{atan2}(x, y) \cdot \frac{180}{\pi} + 360^\circ) \bmod 360^\circ$

---

## BLE & STM32 Serial1 Protocol Specification (`ble_LX7.ino`)

- **Device Name**: `ESP32-RC-Receiver`
- **Service UUID (Nordic UART)**: `6E400001-B5A3-F393-E0A9-E50E24DCCA9E`
- **RX Characteristic (Phone → ESP32)**: `6E400002-B5A3-F393-E0A9-E50E24DCCA9E` (`WRITE | WRITE_NR`)
- **TX Characteristic (ESP32 → Phone)**: `6E400003-B5A3-F393-E0A9-E50E24DCCA9E` (`NOTIFY`)
- **STM32 UART (`Serial1`)**: `ESP_TX_PIN = 41` (to STM32 `PA1` RX), `ESP_RX_PIN = 42` (to STM32 `PA0` TX), `UART_BAUD = 20000`
- **Oxy Payloads**:
  - Phone → ESP32 (CSV): `OXY,<x>,<y>,<distance>,<bearing>,<lat1>,<lng1>,<lat2>,<lng2>\n`
  - Phone → ESP32 (JSON): `{"x":113.562,"y":91.573,"d":145.881,"brg":51.11,"lat1":10.762622,"lng1":106.660172,"lat2":10.76345,"lng2":106.66121}`
  - ESP32 → STM32 (`Serial1`): `OXY,<x>,<y>,<distance>,<bearing>\n`
  - ESP32 → Phone (`TX Notify`): `ACK:OXY,<x>,<y>,<distance>,<bearing>\n`
- **Bluefruit RC Control Pad (`!B`)**:
  - Phone → ESP32: `!B51` (`F`), `!B61` (`B`), `!B71` (`L`), `!B81` (`R`), `!B11` (`1`), `!B21` (`2`), release `!B<btn>0` or BLE disconnect → `'S'` sent to STM32 `Serial1`.
- **STM32 Telemetry**: Any bytes received by ESP32 on `Serial1` (`PA0`) are forwarded both to USB `Serial` (`115200`) and to the phone via `TX Notify`.

---

## Quick Start

### 1. Flash the ESP32 Firmware
1. Open `C:\Users\ehrfds\Documents\Arduino\ble_LX7\ble_LX7.ino` (or `esp32_firmware/esp32_oxy_ble/esp32_oxy_ble.ino`) in **Arduino IDE**.
2. Select your ESP32 board and COM port, then upload.
3. Open Serial Monitor at **115200 baud**. You should see `Waiting for Bluefruit / Geo2Oxy BLE connection...`.

### 2. Install & Run on Android 13 / MIUI 14 (Instant PWA over Wi-Fi)
From `C:\Users\ehrfds\.gemini\antigravity\scratch\geo-oxy-esp32\mobile_web_app`:
```powershell
python serve.py
```
`serve.py` binds `0.0.0.0:8765` (avoiding Windows excluded port `8080`) and prints both `http://localhost:8765` and your PC Wi-Fi URL (e.g., `http://192.148.0.2:8765`).

On your **Android 13 / MIUI 14** phone (on the same Wi-Fi network):
1. Open the printed Wi-Fi URL (`http://<your-pc-ip>:8765`) in **Google Chrome**.
2. Tap the **Install** button inside the app's top bar and follow the two MIUI 14 / Android 13 steps:
   - **Enable Web Bluetooth & PWA install on LAN HTTP**: Copy `chrome://flags/#unsafely-treat-insecure-origin-as-secure`, paste your `http://<your-pc-ip>:8765` origin, set it to **Enabled**, and tap **Relaunch**.
   - **MIUI 14 & Android 13 Permissions**:
     - *Settings → Apps → Manage apps → Chrome → Other permissions → Home screen shortcuts → Allow*
     - *Settings → Apps → Manage apps → Chrome → Permissions → Nearby devices & Location → Allow*
3. Tap **Install PWA Now** (or Chrome `⋮` menu → **Install app**).

### 3. Build a Standalone Native Android `.apk` (Flutter)
- **Cloud Build (No local Android SDK needed)**: Push this folder to GitHub and run the included workflow [build-apk.yml](.github/workflows/build-apk.yml) (`Actions → Build Android APK (Flutter)`) to download `app-release.apk`.
- **Local Build** (once Flutter & Android SDK are installed):
```powershell
cd flutter_app
flutter create . --platforms=android,ios
flutter pub get
flutter build apk --release
```
> Note: `flutter create .` generates native runner scaffolding around the existing `lib/`, `pubspec.yaml`, `AndroidManifest.xml`, and `Info.plist`.

### 4. Run Math Verification Tests
```powershell
python tests/test_oxy_math.py
```
