# ferry

A native iOS and iPadOS download manager for personal devices: segmented HTTP, BitTorrent through libtorrent, and downloads that keep going in the background and on a locked phone.

It is built for iOS rather than ported from a desktop app: desktop download managers run a helper process such as aria2, which iOS forbids, so the engine here is native Swift on `URLSession`, with libtorrent for torrents.
It is for my own devices only and is never submitted to the App Store, which is what makes on-device BitTorrent and the opt-in background keep-alive possible.
[docs/spec/download-manager.md](docs/spec/download-manager.md) owns the goals and the design.

## Requirements

- macOS with Xcode 27.2 or later and Swift 6.4.
- An iPhone or iPad on iOS 26 or later, with Developer Mode on.
- A paid Apple Developer Program membership signed into Xcode (Settings, Accounts); a free account works but the install expires after 7 days.

## Install

```bash
git clone https://github.com/Abhijeet34/ferry.git
cd ferry
xcrun devicectl list devices      # note the iPhone's UDID
xcodebuild -project Ferry.xcodeproj -scheme Ferry -configuration Release \
  -destination 'id=<udid>' -allowProvisioningUpdates build
```

`-allowProvisioningUpdates` lets Xcode create the app ID, the `group.com.halderworks.ferry` app group and the profile on the first build.
[docs/getting-started.md](docs/getting-started.md) walks through installing the build on the phone.

## Usage

The engine and its tests run on the Mac without a phone:

```bash
cd FerryKit && swift test
```

```text
✔ Test run with 19 tests in 2 suites passed after 21.0 seconds.
```

On the phone, Ferry lists the downloads in its store; adding them from the app, the Share sheet and Shortcuts arrives in later phases of `docs/PLAN.md`.

## Contributing and security

[CONTRIBUTING.md](CONTRIBUTING.md) says how a change is proposed and [SECURITY.md](SECURITY.md) how to report a vulnerability privately.

## Licence

Proprietary, all rights reserved; `LICENSE` sets the terms.
