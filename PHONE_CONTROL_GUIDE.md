# Phone control: the iPhone side

[crownos-phone-control](https://github.com/Crown-OS/crownos-phone-control) lets AI agents and the
CrownOS control page operate an iPhone or iPad over USB or Wi-Fi. On CrownOS for Apple Silicon Macs
it comes in the `crownos-phone-control` package, built by the Mac packages build
([crownos-mac-patches](https://github.com/Crown-OS/crownos-mac-patches/tree/main/crownos-mac-fixes)).

**Nothing is installed on the phone.** There is no app, no Apple ID and no signing: the computer
uses the phone's own accessibility service, HID and CoreDevice services. This repository has no
phone-control code; this page lists what you do on the phone.

## Requirements

- iOS 27 or later. An older phone is reported as "update the phone".
- A cable that carries data, for the first setup.
- The Developer Disk Image from your own copy of Xcode (see
  [docs/xcode-ddi.md](https://github.com/Crown-OS/crownos-phone-control/blob/main/docs/xcode-ddi.md)).
  **Please verify the Xcode license (EULA) for your specific use case.**

## On the phone

1. Connect the phone with the cable and unlock it. Run `iphone-control setup` on the computer.
2. When the phone asks **Trust This Computer?**, tap **Trust** and enter the passcode.
3. Turn on **Settings → Privacy & Security → Developer Mode**, restart, and tap **Turn On** after
   unlocking.
4. Optional, for Wi-Fi: keep the phone and the computer on the same network and run
   `iphone-control wifi on` while the cable is still connected.

After the phone restarts, unlock it by hand once.

## When the phone stops answering

If `iphone-control status` says the phone doesn't answer the developer services, unlock it first.
If that doesn't help, pair it again: run `iphone-control setup` (it offers to pair again) or
`idevicepair pair`, then tap **Trust** on the phone and enter the passcode.

## Seeing it from the phone

While the computer controls the phone, the Dynamic Island shows a computer icon, and the phone
doesn't auto-lock. This ends about two minutes after the last action.
