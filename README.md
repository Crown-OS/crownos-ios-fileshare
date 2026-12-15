# CrownLink for iOS: FFSPKit prototype

A Swift 5.9/6 + SwiftUI client for CrownOS's FFSP protocol. It is written to match fileshare-linux
byte for byte, including the link confirmation and receive checks in the
[FFSP consent fix](https://github.com/Crown-OS/crownos-mac-patches/tree/main/crownos-mac-fixes/ffsp-protocol): a new
computer is trusted only after the person compares the six-digit code, a remembered computer must
keep its key, an incoming file is taken only after the person accepts it, and a received file
never replaces one already on the phone.

| Path | What it is |
|---|---|
| `SPEC.md` | The wire spec extracted from the Rust code: frames, Noise XX, key schedule, nonces, control messages, chunk tree, acks, the ECF scheduler, discovery, and the protocol gaps an iOS client hits |
| `Sources/FFSPKit/` | The protocol library (Swift package, iOS 17 / macOS 14) |
| `App/CrownLink/` | SwiftUI app sources and the Info.plist keys to merge |
| `Tests/FFSPKitTests/` | XCTest against vectors printed by the real Rust crates (ffsp-protocol, blake3, snow) |
| `PHONE_CONTROL_GUIDE.md` | The iPhone side of [crownos-phone-control](https://github.com/Crown-OS/crownos-phone-control): nothing to install, trust, Developer Mode, pairing again |
| `LINUX_IPHETH_GUIDE.md` | Arch and Aurora setup for iPhone USB tethering (usbmuxd, ipheth, NetworkManager/networkd, firewall) |
| `interop/` | The sandbox checks: Rust vector and peer harness, Python mirror of FFSPKit, and the live test script |

## Status

* **Compiled.** The app builds for iOS in Xcode, and `swift test` passes on macOS (15 tests,
  including all Rust vectors).
* The **algorithms are verified**. `interop/pyref/ffsp_ref.py` mirrors FFSPKit function for
  function. It matches all 80 Rust vectors and snow's Noise transcript. Its phone peer completed
  two-lane transfers in both directions against the real Rust engine, with byte-identical files.
* Not tested on an iPhone. The parts that are inferred, not verified, are listed in the guide
  and in the comments of `Transport.swift`.

## FFSPKit files

| File | Contents |
|---|---|
| `Wire.swift` | 8-byte LE frame header, frame kinds, constants, `Medium`, `Capabilities` |
| `Control.swift` | All control opcodes, ResumeState bitmap, ChunkFrame, ChunkAck, KeepAlive, LaneReport |
| `BLAKE3.swift` | BLAKE3 with input offset, non-root finalize and subtree merge (CryptoKit has none) |
| `BLAKE2s.swift` | BLAKE2s-256 and HMAC for Noise |
| `Noise.swift` | Noise_XX_25519_ChaChaPoly_BLAKE2s, both roles, on CryptoKit Curve25519 + ChaChaPoly |
| `KeySchedule.swift` | Session and link secrets, per-direction lane keys, device id, 6-digit code |
| `LaneCipher.swift` | AES-256-GCM / ChaCha20-Poly1305 lanes, nonce `LE64(counter) ‖ 0000`, handshake frames |
| `ChunkTree.swift` | 1 MiB chunk CVs, tree fold to the root, per-chunk verification |
| `Scheduler.swift` | Earliest Completion First striping, in-flight caps, stalls, tail duplication |
| `Transport.swift` | NWConnection lanes: Wi-Fi pinned to `.wifi`, USB bound to the phone's Personal Hotspot address |
| `PeerEngine.swift` | The session actor: dial, handshake (responder), lane invites, send and receive, keepalive |
| `LocalNetworkBrowser.swift` | Finds `_crowncrate._tcp` records with `NWBrowser`: paired computers, and computers open to pairing |
| `Discovery.swift`, `BeaconScanner.swift` | 0xFCF1 beacon parsing, ephemeral ids, CoreBluetooth scanner (no GATT exists) |
| `PeerStore.swift` | Keychain identity and paired computers |

## Building the app

1. Open `CrownLink.xcodeproj`. The CrownLink app target links `FFSPKit` from this folder as a
   local package, and takes its usage keys (Local Network, Bonjour `_crowncrate._tcp`,
   Bluetooth) from `App/CrownLink/Info.plist`.
2. Under Signing & Capabilities, select your team. Change the bundle id
   (`org.crownos.CrownLink`) if your team cannot use it. Then run on an iPhone.
3. On the computer: `fileshare-linux --mediums wifi,usbnet receive` (see the guide). In the app,
   tap the computer under "On this network". If it is not in the list, enter its Wi-Fi address
   and tap Connect. The list needs a fileshare-linux that announces itself on the local network
   (its `mdns-discovery` branch).

The project is generated from `project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen).
After you add or move app files, run `xcodegen` to generate it again.

To build without signing, from the command line:

```sh
xcodebuild -project CrownLink.xcodeproj -scheme CrownLink -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

## Clipboard, camera and microphone (Link tab)

The Link tab runs the llts runtime of CrownOS, the same one as the Android app, through its C
surface. It talks to `crownlink-linux` on the computer:

* **Clipboard**: the Paste button sends the iPhone clipboard to the computer. While CrownLink is
  open, text that you copy on the computer comes to the iPhone clipboard.
* **Camera**: on the computer, run `crownlink-ctl camera` (or `crownlink-ctl camera front`). The
  iPhone sends its camera as H.264 (VideoToolbox, hardware encoder), and the computer shows it to
  every app as the "CrownLink Camera" device. `crownlink-ctl stop camera` ends it.
* **Microphone**: `crownlink-ctl mic`. The iPhone sends its microphone as Opus.

iOS lets these run only while CrownLink is on the screen, so the app keeps the screen on while
a stream runs.

To build it, first make the runtime library. On the Mac, with Xcode, rustup and cmake
(`brew install cmake`):

```sh
scripts/build-llts-xcframework.sh
```

It takes `llts-protocol` at the commit that the CrownOS workspace pins, applies the patch from
[crownos-mac-patches](https://github.com/Crown-OS/crownos-mac-patches/tree/main/crownos-mac-fixes/llts-protocol),
and writes `CrownLinkKit/Frameworks/LLTS.xcframework`. Then build the app as above.

To pair, open CrownOS Settings › Cross-device on the computer and start pairing, then scan the
QR code in the Link tab. On the computer, `crownlink-linux` must run (`systemctl --user status crownlink-linux`), and
for the camera the `v4l2loopback` module must be loaded (crownos-base does this; see the
crownos-iso patch in crownos-mac-patches).

| File | What it does |
|---|---|
| `CrownLinkKit/Sources/CrownLinkKit/LLTSRuntime.swift` | Swift wrapper over `llts.h`: start, events, pairing, features, pushes |
| `LLTSEvent.swift` | The JSON events, decoded |
| `LLTSBonjour.swift` | Finds and announces `_llts._udp` services (TXT `b` beacon, `p` port) |
| `CameraStreamer.swift`, `AnnexB.swift` | Camera capture, H.264 encoder, AVCC to Annex-B |
| `MicStreamer.swift` | Microphone to 48 kHz mono PCM |
| `App/CrownLink/LinkModel.swift`, `LinkView.swift`, `QRScannerView.swift` | The Link tab |

## Re-running the checks

```sh
cd interop/harness && cargo run --release --bin vectors > ../vectors.txt
cargo run --release --bin noise_check
python3 -I ../pyref/test_vectors.py ../vectors.txt ../pyref
cargo build --release && ../run/go.sh <file-from-linux> <file-from-phone> aes
```

`harness/Cargo.toml` builds against the consent fix branch of ffsp-protocol
(`Crown-OS/ffsp-protocol`, pending upstream integration), the same code as the
[Mac fixes bundle](https://github.com/Crown-OS/crownos-mac-patches/tree/main/crownos-mac-fixes/ffsp-protocol).
The Python mirror needs `cryptography`.
`PHONE_CONFIRM_DELAY=3 ../run/go.sh …` makes the phone confirm the link after Linux does, which
exercises the held control messages.
