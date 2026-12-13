# <picture><source media="(prefers-color-scheme: dark)" srcset=".github/brand/header-dark.svg"><img alt="ferry" src=".github/brand/header-light.svg"></picture>

An iPhone and iPad download manager for web links and torrents that keeps going when locked.

iOS suspends most apps seconds after you leave them, so a large download stalls when the phone locks.
Ferry asks iOS for background time to finish what you started, so web downloads keep going on their own; torrents and long queues need an opt-in setting that plays silent audio to keep it awake.
Staying off the App Store, on your own devices, is what allows BitTorrent.
[Install](#install) it with Xcode; [Limits](#limits) lists what is not built.

![Ferry's Queue on an iPhone simulator, fed by a local test server: one download failed, one running, three waiting](docs/images/queue.png)

- **Keeps downloading when locked**: 3.59 MiB/s on a locked iPhone 13 on battery, without the silent-audio setting.
- **Up to 16 connections per file**, resuming after the app is killed.
- **Torrents and magnet links on the phone**, choosing files.
- **Video pages**: pick a format up to 1080p, or audio only.
- **Paste a link, or share one** from any app.

## Requirements

- A Mac with Xcode 27.2 or later.
- An iPhone or iPad on iOS 26 or later, with Developer Mode on (Settings, Privacy & Security), which lets it run apps you build yourself.
- An Apple Developer account signed into Xcode under Settings, Accounts; with a free account the install expires after 7 days.

## Install

This builds two libraries once from exact, checksummed source releases: libtorrent, the BitTorrent engine (9 minutes on an Apple-silicon Mac here), and Python with yt-dlp, the open-source tool that reads video pages.
Then it builds the app and installs it on your phone.

```bash
git clone https://github.com/Abhijeet34/ferry.git && cd ferry
scripts/build-libtorrent.sh && scripts/build-python.sh
xcodebuild -project Ferry.xcodeproj -scheme Ferry -configuration Debug -derivedDataPath build \
  -destination 'id=<udid>' -allowProvisioningUpdates build
xcrun devicectl device install app --device <udid> build/Build/Products/Debug-iphoneos/Ferry.app
```

`xcrun devicectl list devices` prints your phone's `<udid>`; `-allowProvisioningUpdates` lets Xcode create the app ID, app group and profile on the first build.
The last line installs Ferry on the phone; open it from the Home Screen.
[Getting started](docs/getting-started.md) walks through each step and what it prints, in about 10 minutes the first time.

## Usage

On the phone, tap + and paste a web link, a magnet link or a video page, or share one to Ferry from another app.
Queue shows what is downloading and Finished what has arrived.
Web downloads carry on in iOS's background time after you leave the app.
For longer runs and for torrents, which pause while Ferry is off screen, turn on Settings, Keep going when iOS would stop; it is off by default and plays silent audio to keep Ferry awake.

### Run the engine tests on a Mac

The download, storage and torrent engines run without a phone; `swift test` runs two test sets, the torrent engine's and everything else's, and prints a total for each:

```bash
cd FerryKit && swift test
```

```text
✔ Test run with 28 tests in 3 suites passed after 179.683 seconds.
✔ Test run with 142 tests in 15 suites passed after 60.337 seconds.
```

## Limits

- Not on the App Store and never will be: you build and sign it yourself.
- Shortcuts, the Lock Screen progress (Live Activity) and remote control of aria2 on a Mac are planned, not built ([plan](PLAN.md)).
- On a locked phone, torrents and long queues keep going only with Keep going when iOS would stop turned on.
- Battery cost of background downloading has not been measured.
- Live streams and DRM-protected video cannot be saved.
- No on-device FTP.

## Documentation

- [Build Ferry and install it on your own iPhone](docs/getting-started.md), step by step.
- [What Ferry is meant to do and not do](docs/spec/download-manager.md): goals, non-goals and the design.
- [How the parts fit together](docs/architecture.md), and [what outside code depends on](docs/reference/app.md): identifiers and stored data.
- [Deploying, checking and rolling back a build](docs/operations.md).
- [What hostile input it expects and where that is stopped](docs/explanation/threat-model.md).
- [Measure background speed](docs/how-to/measure-background-throughput.md) and [run the locked-phone acceptance test](docs/how-to/run-the-background-acceptance-test.md) on a device.
- [Every measured decision, with its raw data](docs/decisions/), from the engines to video links.

## Contributing, security and support

[CONTRIBUTING.md](CONTRIBUTING.md) says how to propose a change, and [AGENTS.md](AGENTS.md) holds the build, check and sharp-edge rules; `scripts/check.sh` runs the checks.
[SECURITY.md](SECURITY.md) gives the private route for reporting a vulnerability; never open a public issue for one.
[SUPPORT.md](SUPPORT.md) says where a bug report, a feature request or a question goes, and [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) applies in every project space.

## Licence

Licensed under the Apache License 2.0; see [LICENSE](LICENSE) and [NOTICE](NOTICE).
The app ships these open-source parts, each under its own licence, with the full texts in `App/Licences/` and on its Open-source licences screen: GRDB (MIT), libtorrent (BSD-3-Clause), Boost (BSL-1.0), OpenSSL (Apache-2.0), CPython (PSF-2.0), yt-dlp (Unlicense), yt-dlp-ejs (Unlicense, MIT and ISC), certifi (MPL-2.0), libffi (MIT), bzip2 (its own BSD-style licence), XZ Utils (0BSD), mpdecimal (BSD-2-Clause) and Zstandard (BSD-3-Clause).
None of their source is in this repository; Swift Package Manager and the build scripts fetch it.
