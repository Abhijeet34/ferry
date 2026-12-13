# ferry

A native iOS and iPadOS download manager: segmented HTTP and BitTorrent, with downloads that continue on a locked phone.

It is built for iOS rather than ported from a desktop app: desktop download managers run a helper process such as aria2, which iOS forbids, so the engine here is native Swift on `URLSession`, with libtorrent for torrents.
It is for my own devices only and is never submitted to the App Store, which is what makes on-device BitTorrent and the opt-in background keep-alive possible.
Nothing is published to install, so you build it from source with Xcode and install it on your own iPhone or iPad.

## Requirements

- macOS with Xcode 27.2 or later and Swift 6.4.
- An iPhone or iPad on iOS 26 or later, with Developer Mode on.
- A paid Apple Developer Program membership signed into Xcode (Settings, Accounts); a free account works but the install expires after 7 days.

## Install

```bash
git clone https://github.com/Abhijeet34/ferry.git
cd ferry
scripts/build-libtorrent.sh       # libtorrent and Boost from pinned sources, about 3 minutes, once
scripts/build-python.sh           # CPython for iOS and yt-dlp from pinned sources, once
xcodebuild -project Ferry.xcodeproj -scheme Ferry -configuration Release \
  -destination 'id=<udid>' -allowProvisioningUpdates build
```

`xcrun devicectl list devices` prints the iPhone's UDID.
`-allowProvisioningUpdates` lets Xcode create the app ID, the `group.com.halderworks.ferry` app group and the profile on the first build.
[docs/getting-started.md](docs/getting-started.md) walks through installing the build on the phone.

## Usage

The engines and their tests run on the Mac without a phone:

```bash
cd FerryKit && swift test
```

```text
✔ Test run with 28 tests in 3 suites passed after 207.007 seconds.
✔ Test run with 142 tests in 15 suites passed after 76.074 seconds.
```

On the phone, tap + and paste a web or magnet link, or share one to Ferry; the Queue shows what is downloading and Finished what has arrived.
Shortcuts and the Live Activity arrive in later phases of `PLAN.md`.

## Documentation

- [Getting started](docs/getting-started.md): build Ferry, install it on your own iPhone and run it, in about 10 minutes the first time.
- [Download manager spec](docs/spec/download-manager.md): the goals, the non-goals and the design.
- [Architecture](docs/architecture.md): the parts as built and how a download flows through them.
- [App reference](docs/reference/app.md): the app's identifiers and stored data that anything outside the code depends on.
- [Operating Ferry](docs/operations.md): what it runs on, deploying, checking a deploy and rolling back.
- [Threat model](docs/explanation/threat-model.md): the hostile inputs and the code that stands in their way.
- [Measure background throughput](docs/how-to/measure-background-throughput.md) and [run the background acceptance test](docs/how-to/run-the-background-acceptance-test.md): proving background behaviour on a device.
- [Decision records](docs/decisions/): every measured choice with its raw data, from the engines to media links.

## Contributing, security and support

- [CONTRIBUTING.md](CONTRIBUTING.md) says how to propose a change, and [AGENTS.md](AGENTS.md) holds this project's own build, check and sharp-edge rules; `scripts/check.sh` runs the checks.
- [SECURITY.md](SECURITY.md) gives the private route for reporting a vulnerability, never an issue.
- [SUPPORT.md](SUPPORT.md) says where a bug report, a feature request or a question goes, and [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) applies in every project space.

## Licence

Licensed under the Apache License 2.0; see `LICENSE` and `NOTICE`.
libtorrent (BSD 3-Clause), Boost (Boost Software License 1.0) and GRDB (MIT) keep their own licences; `scripts/build-libtorrent.sh` fetches the first two at build time, and none of their source is in this repository.
