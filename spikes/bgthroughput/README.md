# BGSpike: background throughput measurement

Phase 0 spike behind [decision 0002](../../docs/decisions/0002-background-execution.md).
It answers one question: how many bytes does each background strategy move after the user leaves the app?

## Modes

| Mode | What keeps the transfer going |
|---|---|
| `plain` | Nothing; the baseline |
| `bgsession` | 8 ranged background `URLSession` download tasks in nsurlsessiond |
| `continued` | `BGContinuedProcessingTask` over the FerryKit segmented engine |
| `audio` | The silent-audio background mode over the FerryKit segmented engine |

Each launch runs one mode for a wall-clock window and writes `Documents/run-<mode>-<time>.csv`, one row a second while the process is alive.
A gap in the rows is time the system suspended the app.

## Run it

Build and install from Xcode, or with `xcodebuild -allowProvisioningUpdates` and `xcrun devicectl device install app`.
Both need a signed-in Xcode account for the team in the project, and both run outside the agent sandbox.

```bash
DEVICE=<udid> zsh tools/measure.sh            # unlocked: plain, bgsession, continued, audio
DEVICE=<udid> MODES="continued" zsh tools/locked.sh   # locked: needs Auto-Lock at 30 s and an unlock per mode
python3 tools/analyze.py runs/unlocked/*.csv
```

`measure.sh` backgrounds the app by opening Safari, not Settings: with Settings in front, the app returned to the foreground after 20 to 40 s and spoiled two runs.
`devicectl` launches fail intermittently with `CoreDeviceError 10004`; both scripts retry three times.
