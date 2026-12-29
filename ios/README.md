# MiniFile iOS (`ios`)

Self-contained, single-target SwiftUI Xcode project (Xcode 16+, Swift 5, iOS 17+) for **MiniFile**
("Files"). Zero Swift Package Manager or CocoaPods dependencies: all modules link only Apple system
frameworks.

## Architecture

### Layout

```
ios/
  Config/
    Info.plist                        # Bundle metadata, permissions, Bonjour, URL schemes
    MiniFile.xcconfig                 # Version, build number, bundle ID, deployment target
    Signing.local.xcconfig.example    # Local team / bundle ID override template (copy to Signing.local.xcconfig)
  MiniFile.xcodeproj/                 # Single-target Xcode project (objectVersion 77)
  MiniFile/
    App/                              # @main entry point (MiniFileMain.swift)
    Kit/
      App/                            # SwiftUI Browse, viewers, Transfer, Gallery, Settings, Keychain
      Core/                           # VFS, local/USB OTG, ZIP64, gallery core, ByteStream, diagnostics
      Drive/                          # Google Drive REST v3 VFS (OAuth PKCE & token)
      FTP/                            # RFC 959/2428/3659 FTP server & FTP client VFS
      HTTP/                           # Wi-Fi/AWDL HTTP server, web UI, peer & MFP1
      ICloud/                         # Unified iCloud Web API VFS (Drive RW, Photos + Shared Gallery RO)
      Media/                          # PhotoKit source, staged exporter, importer, light editors
      Transfer/                       # BLE HotspotLink, MFL2 L2CAP, QR codecs, HostDiscovery, PersonalHotspot
      TransferUI/                     # CoreBluetooth GATT, QR scan/gen, hotspot join UI
      VibeFeedbackKit/                # In-memory diagnostic log, secret redactor, Share Sheet / Mail presenter
    Resources/
      Assets.xcassets/                # Universal Any / Dark / Tinted AppIcon (33 slots)
      {en,ja,zh-Hans}.lproj/          # Localized InfoPlist.strings
  ExportOptions.plist                 # Default xcodebuild -exportArchive options
  scripts/build-ipa.sh                # Signed Release archive + IPA export script (macOS)
```

## Interop Notes

- **Same-LAN auto-discovery (iOS ↔ Android & iOS ↔ iOS)**: `PeerDiscovery` runs both Bonjour
  `_minifile._tcp` and active UDP `MFP1` subnet-directed broadcast queries/beacons on
  `en0`/`bridge100` (`prohibitedInterfaceTypes = [.cellular]`).
- **Zero-router iOS ↔ iOS Nearby**: `HttpFileServer` and `PeerDiscovery` enable
  `includePeerToPeer = true` over Apple Peer-to-Peer Wi-Fi (`awdl0`).
- **Zero-router iOS ↔ Android**: Passive BLE advertisements (`MF:<id6>:<name>` and Android
  `0xFFFF`), GATT negotiation (`4D465031-0001..0004-...`), `MFL2` BLE L2CAP CoC transfer (up to
  50 MB), and Hotspot Direct / QR Scan fallback.
- **Personal Hotspot Wi-Fi QR (host)**: Stores the user-supplied hotspot password in Keychain
  (`ThisDeviceOnly`), and allows rate-limited `POST /api/peer/announce` from `bridge100`.
- **Zero extra entitlements**: `Info.plist` uses only standard privacy usage descriptions.

## Building

### Xcode (macOS, Xcode 16+)

```bash
cp ios/Config/Signing.local.xcconfig.example ios/Config/Signing.local.xcconfig
# Edit Signing.local.xcconfig and set DEVELOPMENT_TEAM (and optionally PRODUCT_BUNDLE_IDENTIFIER).
open ios/MiniFile.xcodeproj
```

Select the `MiniFile` scheme and run on a simulator/device, or use **Product > Archive**.

### Command-line IPA export

```bash
APPLE_TEAM_ID=ABCDE12345 ios/scripts/build-ipa.sh development   # or: ad-hoc
```

Outputs the exported `.ipa` to `ios/output/`.

## Contributor Contract

This source tree is also consumed by external multi-module build systems that compile
`MiniFile/Kit` as a library module and `MiniFile/App` as the entry module. Keep these invariants
intact:

1. **Apple SDK imports only**: never import project modules from Swift files in `ios/MiniFile/`.
2. **Unique Swift basenames**: no two `.swift` files under `MiniFile/` may share a filename.
3. **Clean resource folder**: `ios/MiniFile/` is a synchronized root group—only place `.swift`
   files, `*.lproj/*.strings`, and `Assets.xcassets` inside it (no READMEs or `.gitkeep` files).
4. **Version single source of truth**: keep `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in
   `Config/MiniFile.xcconfig` only (never hardcode them in `project.pbxproj`).
5. **Swift 5 mode**: keep `SWIFT_VERSION = 5.0` (do not enable strict default actor isolation).

## Version Bumps

iOS versions move independently of Android and are tagged `ios-vX.Y.Z`. Update
`MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `ios/Config/MiniFile.xcconfig`.
