# Build OpenSSL into libtorrent, and leave HTTPS trackers' certificates unchecked

## Status

Accepted on 2026-11-30: the owner approved OpenSSL as a new dependency, and the builder chose how certificates are handled.

## Context

PLAN.md Phase 4 merges an extra tracker list into each torrent, and most public lists are HTTPS trackers.
libtorrent reaches HTTPS trackers only through OpenSSL; the build used CommonCrypto for its hashes and had no TLS at all ([0001](0001-phase-0-engines.md)).
iOS has no OpenSSL of its own and exposes no list of its root certificates to one, so an OpenSSL inside the app has nothing to check a tracker's certificate against.

## Options considered

| Option | Gives | Costs |
|---|---|---|
| No OpenSSL | No new dependency | Every HTTPS tracker fails |
| OpenSSL 3.5.9, certificates checked against a bundled root list | Checked TLS | A second dependency, the root list, to keep current |
| OpenSSL 3.5.9, certificates not checked (`validate_https_trackers` off) | HTTPS trackers work | An attacker on the path can answer for a tracker, as one can for every HTTP and UDP tracker already |

## Decision

OpenSSL 3.5.9, the long-term support series, is built from its SHA-256-pinned release into `FerryLT.xcframework` by `scripts/build-libtorrent.sh`, and libtorrent uses it for TLS and hashes.
Trackers' certificates are not checked.
A tracker only hands out peer addresses, and every piece a peer sends is checked against the torrent's own hashes, so a false tracker can waste time but cannot change a file.

## Consequences

- A full libtorrent build took 304 s on 2026-11-30, and each slice's static library is about 30 MB.
- `FERRY_LT_SHIM_ONLY=1 scripts/build-libtorrent.sh` recompiles only the shim against the last full build.
- OpenSSL's security releases are a reason to rebuild; the pin moves only to a release at least 7 days old.

## Confirmation

The build stops unless libtorrent's compile flags carry `TORRENT_USE_OPENSSL` for every slice.
The 12 torrent engine tests pass against the OpenSSL build.
