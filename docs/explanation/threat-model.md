# Threat model

Ferry fetches bytes from servers and peers it does not control and writes them to the owner's device, so every input is hostile until checked.
This page names the inputs, what each could do, and the code that stands in the way: `Store.add(url:)` in `FerryKit/Sources/FerryKit/Store.swift`, the range and validator checks in `FerryKit/Sources/FerryKit/SegmentedDownload.swift`, and the store's schema constraints.

| Input | Threat | Defence today |
|---|---|---|
| A link from Share, a deep link or the clipboard | Opening `file://`, `javascript:` or a custom scheme | `Store.add(url:)` accepts only `http(s)` with a host and `magnet`; `addRefusesAnythingElse` tests six hostile forms |
| An HTTP server | Answering a ranged request with the wrong bytes, or a changed file mid-download | `Content-Range` must start at the requested offset; `If-Range` pinned to the probe's validator turns a changed file into a refusal, not a splice (`fileChangedSinceProbeIsRefusedNotSpliced`) |
| A filename from `Content-Disposition` | Path traversal, hidden or reserved names, or a bidirectional override disguising the extension | `FileName.sanitize` in `FerryKit/Sources/FerryKit/FileName.swift` keeps the last path component, drops control, `:` and bidi-override characters and leading dots, and caps the name at 255 bytes; `hostileNamesCannotLeaveTheFolder` tests nine hostile forms |
| Torrent peers | Malformed messages against libtorrent's parser | libtorrent's own validation; the C shim converts every C++ exception to an error code so none crosses into Swift |
| The shared store | A second process (an extension) writing a corrupt row | `CHECK` keeps a segment's flushed offset inside its range; a database from a newer build is refused rather than written with an old schema |

## Known limits

- The torrent engine accepts any peer; there is no IP blocklist.
- No HTTPS trackers (decision 0001), so tracker traffic is plain HTTP or UDP and visible on the network.

## Working on this code

- Widening `Store.add(url:)` is a security change: add the scheme with a test that proves the old hostile forms are still refused.
- Never let a server-supplied string become a path without sanitizing it; test with `../`, an absolute path and a 300-character name.
