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
scripts/build-libtorrent.sh       # libtorrent and Boost from pinned sources, about 3 minutes, once
xcrun devicectl list devices      # note the iPhone's UDID
xcodebuild -project Ferry.xcodeproj -scheme Ferry -configuration Release \
  -destination 'id=<udid>' -allowProvisioningUpdates build
```

`-allowProvisioningUpdates` lets Xcode create the app ID, the `group.com.halderworks.ferry` app group and the profile on the first build.
[docs/getting-started.md](docs/getting-started.md) walks through installing the build on the phone.

## Usage

The engines and their tests run on the Mac without a phone:

```bash
cd FerryKit && swift test
```

```text
✔ Test run with 5 tests in 2 suites passed after 17.896 seconds.
✔ Test run with 129 tests in 12 suites passed after 60.472 seconds.
```

On the phone, tap + and paste a web or magnet link, or share one to Ferry; the Queue shows what is downloading and Finished what has arrived.
Shortcuts and the Live Activity arrive in later phases of `PLAN.md`.

## Contributing, security and support

- [CONTRIBUTING.md](CONTRIBUTING.md) says how to propose a change, and [AGENTS.md](AGENTS.md) holds this project's own build, check and sharp-edge rules; `scripts/check.sh` runs the checks.
- [SECURITY.md](SECURITY.md) gives the private route for reporting a vulnerability, never an issue.
- [SUPPORT.md](SUPPORT.md) says where a bug report, a feature request or a question goes, and [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) applies in every project space.

## Licence

Licensed under the Apache License 2.0; see `LICENSE` and `NOTICE`.
libtorrent (BSD 3-Clause), Boost (Boost Software License 1.0) and GRDB (MIT) keep their own licences; `scripts/build-libtorrent.sh` fetches the first two at build time, and none of their source is in this repository.
