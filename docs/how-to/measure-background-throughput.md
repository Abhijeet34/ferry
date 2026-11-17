# Measure background throughput on a device

Use this when a change to iOS, the engine or the background strategy needs the numbers in `docs/decisions/0002-background-execution.md` measured again.

## Before you start

- Getting started is done once, so Xcode can sign for your team.
- The phone is on Wi-Fi, Low Power Mode is off, and Auto-Lock is Never for an unlocked run or 30 seconds for a locked run.
- Nobody uses the phone during a run; a call takes over the audio session and spoils the `audio` mode.

## Steps

1. Build and install the spike app:
   `xcodebuild -project spikes/bgthroughput/BGSpike.xcodeproj -scheme BGSpike -configuration Release -destination 'id=<udid>' -allowProvisioningUpdates build`, then `xcrun devicectl device install app --device <udid> <path to BGSpike.app>`.
1. Run the unlocked pass, about 45 minutes: `cd spikes/bgthroughput && DEVICE=<udid> zsh tools/measure.sh`.
1. For the locked pass, set Auto-Lock to 30 seconds and run `DEVICE=<udid> MODES="continued audio bgsession" zsh tools/locked.sh`, unlocking the phone each time it prints `NEED_UNLOCK`.
1. Summarise: `python3 tools/analyze.py runs/unlocked/*.csv runs/locked/*.csv`.

## Check it worked

Each run's row shows `background_s` near 584 and a `bg_MiBps` value; a `continued` row near the foreground speed and with no `continued-expired` event repeats the 2026-11-17 result.

## If it did not work

- `background_s` far below 584 and an `enter-foreground` event mid-run: something brought the app forward; keep Safari, not Settings, as the backgrounding app.
- `launch attempt 1 failed`: `devicectl` reported `CoreDeviceError 10004`; the scripts retry three times.
- `refresh tasks=` far above 8 in a `bgsession` run: stale tasks from an older build; the current build cancels them at start.
