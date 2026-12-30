# ekd01navigation

This project provides Bluetooth communication functionality for EKD01 navigation displays.

## Getting Started on iPhone 13

> **Important:** iOS Safari does **not** support the Web Bluetooth API (`navigator.bluetooth`).
> The web version of this app cannot connect to the display in Safari.
> Use one of the options below.

### Option 1: Native iOS app (Recommended)

A native SwiftUI app lives in [`ios/`](ios/) — it talks to the display via
CoreBluetooth, no browser needed. It is built in the cloud via GitHub Actions and can be
sideloaded to your iPhone from Windows (see [IOS-APP.md](IOS-APP.md)).

### Option 2: Web app via a Web Bluetooth browser

The web version works in browsers that implement Web Bluetooth on iOS:

1. Install **Bluefy** (Web Bluetooth browser) from the App Store, or the **beacio**
   Safari extension
2. Open https://parkeringsplads.github.io/ekd01navigation/
3. Tap **Connect** (Web Bluetooth requires a user gesture — the page will not connect automatically)
4. Select your EKD01 display from the device list

### Option 3: Local development (desktop/Android)

1. Clone or download this repository
2. Start a local server (e.g., `python -m http.server 8000`)
3. Open the site in Chrome/Edge (desktop or Android) — Web Bluetooth requires HTTPS or localhost
4. Tap **Connect** and select your EKD01 display

## Source Code Location

The source code for this project is available at: https://drive.google.com/drive/folders/124e5u3RbHZQ26_Ac_Ff3tyavlDngUT4t

This implementation was inspired by and based on discussions from: https://www.reddit.com/r/ebikes/comments/1heegcy/apps_similar_to_bikego_app/

## Requirements

- iPhone 13 (native app) **or** a Web Bluetooth-capable browser (Bluefy/beacio on iOS, Chrome/Edge on desktop/Android)
- EKD01 navigation display powered on and in range (not paired in the system Bluetooth settings — Web Bluetooth connects directly)

## Files

- `bluetooth.js` - Bluetooth connection management
- `protocol.js` - Communication protocol implementation
- `init-client.js` - Initialization sequence for the display
- `nav-state.js` - Last nav-frame state for replay on reconnect
- `pairing.js` - QR/MAC pairing (not wired into `index.html`; see notes below)
- `index.html` - Main web interface
- `ios/` - Native iOS app (SwiftUI + CoreBluetooth), see [IOS-APP.md](ios/IOS-APP.md)

## Important Notes for iOS

- Web Bluetooth is **not** available in iOS Safari — use Bluefy or beacio (Option 2), or the native app (Option 1)
- Web Bluetooth requires HTTPS or localhost
- The display must not be paired in iOS Settings; connect from within the app/browser

## Known web-version issues

- `pairing.js` (QR-code MAC pairing) references DOM elements that are not present in `index.html`
  (`qr-video`, `qr-canvas`, `qr-result`, `qr-status`, `btn-retry-camera`) — it is currently unused by the page
- Battery telemetry (PARAM `0x09`) is flagged as unreliable in `PROTOCOL.md` §9.2
