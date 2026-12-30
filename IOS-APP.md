# EKDNav — native iOS-app

SwiftUI-app til iPhone, der taler EKD01-BF-displayets BLE-protokol (se `PROTOCOL.md`)
via CoreBluetooth — og sender GPS-navigation (OSRM-routing) til displayet.

## Hvorfor native?

iOS Safari understøtter **ikke** Web Bluetooth (`navigator.bluetooth`), så web-versionen
kræver ekstra programmer (Bluefy, beacio) for at virke på iPhone. En native app med
CoreBluetooth virker direkte — ingen browser nødvendig.

## Funktioner (MVP)

- BLE-forbindelse til `EKD01*`-displays (NUS med omvendte roller, serialiserede writes,
  500 ms settle-tid, reconnect med backoff 1/2/4/8/16 s)
- Auth-handshake (AES-128-ECB challenge/response via CommonCrypto) + init-sekvens
  (lystatus-læsning på `0xE0` springes bevidst over iht. PROTOCOL.md rev 1.2)
- Telemetry: fart, assist-level, odometer, batteri (PARAM `0x01`/`0x09`)
- Kontrol: assist level 0–5, lys (inverterede payloads!), lysstyrke 1–5, km/t–mph
- Heartbeat hvert 15. sekund (pause under in-flight requests), død-link-genkendelse
  efter 3 fejlede heartbeats
- Navigation: destinationsøgningsfelt (MKLocalSearch), OSRM-routing, GPS-snap til rute,
  manøvre-frame-push hvert 2. sekund (§8.3), off-route-genkalkulation (3 misses / 30 s
  cooldown), ankomst-burst + auto-stop (§8.2), nav-stream-genskin efter reconnect (§8.6)
- BLE-log med hex-frames, delbar som txt-fil (god til fejlfinding mod `PROTOCOL.md` §12)

## Bygge i skyen (ingen Mac nødvendig)

Repoet har en GitHub Actions-workflow (`.github/workflows/ios-build.yml`) der:

1. Kører XcodeGen på en macOS-runner (`ios/project.yml` genererer Xcode-projektet)
2. Bygger uden signatur (`CODE_SIGNING_ALLOWED=NO`)
3. Pakker en `EKDNav-unsigned.ipa` som artifact

Sådan bygger du:

1. Push ændringer til `main` (eller kør workflowen manuelt: Actions → iOS Build → Run workflow)
2. Gå til workflow-kørslen → **Artifacts** → download `EKDNav-unsigned-ipa`

## Installere på iPhone fra Windows (sideloading)

En .ipa skal signeres, før den kan installeres. Med et **gratis Apple ID** kan du
signe og installere selv — ulempen er, at signaturen udløber efter 7 dage og appen
så skal installeres på ny:

1. På Windows: installer **Apple Devices**-appen (eller iTunes) til drivere, og
   **Sideloadly** (fra sideloadly.net)
2. Download `.ipa`-artifacten fra GitHub Actions
3. Tilslut iPhone via USB, træk `.ipa` ind i Sideloadly
4. Indtast dit Apple ID + password (brug 2-factor-koden hvis spurgt), tryk **Start**
5. På iPhone: Indstillinger → Almindelige → VPN og enhedsstyring → betro dig til profilen

Vil du slippe for 7-dages fornyelsen: brug **AltStore** (server på PC'en der fornyer
signaturen automatisk), eller et betalt Apple Developer-konto ($99/år) til
TestFlight/direkte install.

## Kendte begrænsninger (MVP)

- **Kun forgrund**: navigation pauseres når appen ligger i baggrunden. Ægte
  baggrunds-GPS kræver `UIBackgroundModes: location` + entitlement — ikke tilgængeligt
  med gratis signatur; kræver betalt developer-konto.
- **Routing**: bruger OSRM's offentlige demo-server (bil-profil, rate-limited). Til
  production: selvhostet OSRM/ORS — ORS har cykelprofiler og gratis API-nøgler.
  URL sættes i `RoutingService.baseURL`.
- **Manøvre-semantik**: OSRM's step-manøvrer behandles semantik-agnostisk —
  manøvre-afstande beregnes ved at projektere manøvre-koordinater ind i den deodede
  polyline (robust over for forskelle i OSRM/ORS-semantik).
- Telemetri-param `0x09`'s batterifelt er dokumenteret som upålideligt (§9.2).

## Projektstruktur

```
ios/
  project.yml              XcodeGen-spec (genererer EKDNav.xcodeproj)
  EKDNav/
    EKDNavApp.swift        App-entry + AppContainer (client + nav)
    BLE/
      BLEManager.swift     CoreBluetooth: scan, connect, serialiserede writes, reconnect
      ECD01Client.swift    Auth, init, request/response, telemetry, kontrol, heartbeat, nav-push
    Protocol/
      Frame.swift          Frame-envelope, checksum, RX-arbitration, manøvre-koder, frame-builders
      AESECB.swift         AES-128-ECB via CommonCrypto (handshake)
    Navigation/
      RoutingService.swift OSRM-kald + Google-polyline-decoder + geo-projektion
      RoutePlan.swift      Rute-plan: snap, manøvre-afstande, padding
      NavController.swift  GPS-loop, push-cadence, off-route, ankomst
    UI/
      RideTab.swift        Kort, destinationsøgning, instruktions-banner, forbindelsespanel
      ControlsTab.swift    Assist, lys, lysstyrke, enhed
      TelemetryTab.swift   Fart/odometer/batteri/status
      LogsTab.swift        BLE-log med hex + share
```

## Test uden hardware

Web-versionen (`bluetooth.js`) har en mock-mode (`window.__MOCK_BLUETOOTH__`). Den
native app har ingen mock endnu — verifikation sker mod rigtigt display; log-fanen
(→ Del) giver hex-frames der kan sammenlignes med `PROTOCOL.md` §12's regneeksempler.
