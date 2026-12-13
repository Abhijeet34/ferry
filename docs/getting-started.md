# Getting started with Ferry

By the end you will have Ferry built, installed and running on your own iPhone, in about 10 minutes the first time.

## What you need

- A Mac with Xcode 27.2 or later: `xcodebuild -version` prints `Xcode 27.2` or newer.
- A paid Apple Developer account signed into Xcode, under Settings, Accounts: the team shows on the right.
- An iPhone on iOS 26 or later with Developer Mode on, connected and trusted: `xcrun devicectl list devices` lists it as `available (paired)`.

## 1. Run the engine tests

```bash
cd FerryKit && swift test
```

You see `Test run with 28 tests in 3 suites passed` for the torrent engine, then `Test run with 142 tests in 15 suites passed` for everything else, in about 4 minutes.

## 2. Build for the phone

```bash
cd ..
xcodebuild -project Ferry.xcodeproj -scheme Ferry -configuration Debug \
  -destination 'id=<udid>' -derivedDataPath build -allowProvisioningUpdates build
```

You see `Provisioning Profile: "iOS Team Provisioning Profile: com.halderworks.ferry"` and `** BUILD SUCCEEDED **`.
If it says the Program License Agreement needs accepting, accept it at developer.apple.com/account and build again.

## 3. Install and open it

```bash
xcrun devicectl device install app --device <udid> build/Build/Products/Debug-iphoneos/Ferry.app
xcrun devicectl device process launch --device <udid> com.halderworks.ferry
```

Ferry opens on the phone and shows "No downloads".

## Where to go next

- [docs/operations.md](operations.md) covers checking the store on the device and rolling back a build.
- [docs/how-to/measure-background-throughput.md](how-to/measure-background-throughput.md) re-runs the background measurements.
- [docs/architecture.md](architecture.md) explains the parts.
