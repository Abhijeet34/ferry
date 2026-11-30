# App reference

Everything outside the code that depends on the app's identifiers and stored data, as built; it changes with `FerryKit/Sources/FerryKit/Store.swift`, `Config/Ferry.entitlements` and `Ferry.xcodeproj/project.pbxproj`.

## Identifiers

| Name | Value | Set in |
|---|---|---|
| Bundle identifier | `com.halderworks.ferry` | `Ferry.xcodeproj/project.pbxproj` |
| App group | `group.com.halderworks.ferry` | `Config/Ferry.entitlements` |
| Minimum OS | iOS 26.0, iPhone and iPad | `Ferry.xcodeproj/project.pbxproj` |

## Accepted links

`Store.add(url:)` accepts `http` and `https` with a host, stored as kind `http`, and `magnet`, stored as kind `torrent`; it trims surrounding whitespace and refuses everything else with `StoreError.unsupportedURL`.
An optional `sha256` is trimmed and lowercased, and anything but 64 hexadecimal characters is refused with `StoreError.invalidChecksum`.

## Store schema

File: `Library/Application Support/ferry.sqlite` in the app group, WAL mode, migrations `v1` to `v10`, append-only (`Store.migrator`).

| Migration | Adds |
|---|---|
| `v1` | `download` and `segment` |
| `v2` | `download.sha256` |
| `v3` | `startedAt`, `finishedAt`, `attempts`, `host`, `serverReply`; index `download_state_finished` on `(state, finishedAt DESC, id DESC)`; FTS5 table `downloadSearch` |
| `v4` | `downloadSearch` rebuilt to index `url` too |
| `v5` | `retryAt`, `autoRetries` |
| `v6` | `folder`, `folderMissed` |
| `v7` | `startAfter`, `waitsForRoom` |
| `v8` | `activeSeconds` |
| `v9` | `infoHash`, `peers`, `uploadedBytes` |
| `v10` | `seedGoal`, `seedingSince` |

| Table | Column | Type | Default | Required |
|---|---|---|---|---|
| `download` | `id` | integer, primary key | auto | yes |
| `download` | `url` | text | | yes |
| `download` | `kind` | `http` or `torrent` | | yes |
| `download` | `state` | `queued`, `active`, `paused`, `completed`, `failed` | | yes |
| `download` | `fileName` | text | null | no |
| `download` | `totalBytes` | integer | null | no |
| `download` | `receivedBytes` | integer | 0 | yes |
| `download` | `validator` | text, ETag or Last-Modified | null | no |
| `download` | `priority` | integer, higher starts first | 0 | yes |
| `download` | `sha256` | text, 64 lowercase hex characters the finished file must match | null | no |
| `download` | `lastError` | text | null | no |
| `download` | `startedAt`, `finishedAt` | datetime | null | no |
| `download` | `attempts` | integer, runs started | 0 | yes |
| `download` | `host` | text, from the URL | null | no |
| `download` | `serverReply` | text, the last reply, capped at 4 KB | null | no |
| `download` | `retryAt` | datetime, the next automatic retry | null | no |
| `download` | `autoRetries` | integer, automatic retries in a row without progress | 0 | yes |
| `download` | `folder` | blob, bookmark of the owner's save folder | null | no |
| `download` | `folderMissed` | boolean, saved in Ferry's folder because the owner's was unavailable | false | yes |
| `download` | `startAfter` | datetime, not started before it | null | no |
| `download` | `waitsForRoom` | boolean, started only once it fits | false | yes |
| `download` | `activeSeconds` | double, time spent fetching | 0 | yes |
| `download` | `infoHash` | text, a torrent's info hash in hex | null | no |
| `download` | `peers` | integer, peers a torrent is connected to | 0 | yes |
| `download` | `uploadedBytes` | integer, bytes a torrent sent to peers | 0 | yes |
| `download` | `seedGoal` | double, a finished torrent still shared stops at this many times its size; 0 never | null | no |
| `download` | `seedingSince` | datetime, when the current sharing began | null | no |
| `download` | `createdAt`, `updatedAt` | datetime | | yes |
| `segment` | `downloadID` | integer, deleted with its download | | yes |
| `segment` | `start`, `end` | integer, end exclusive | | yes |
| `segment` | `flushed` | integer, `start <= flushed <= end` | | yes |

`Store.saveCheckpoint(_:for:)` replaces a download's `segment` rows and sets its `totalBytes`, `validator` and `receivedBytes` in one transaction; `Store.checkpoint(for:)` reads them back, and returns nothing until all three exist.
`Store.markOnDisk(_:_:for:)` records a range finished out of order by splitting the segment that holds it and merging finished neighbours, in one transaction.

## Files

| Path | What it is |
|---|---|
| `Library/Application Support/Partial/<id>` in the app's container | A download in progress, named by its `download.id`, outside the downloads directory so Files.app and other apps never see it |
| `Library/Application Support/Partial/t<id>/` | A torrent in progress, its files under the torrent's own name |
| `Library/Application Support/Partial/torrents/<infohash>.torrent` | A torrent's metadata, kept until the last row holding that info hash is removed |
| `Library/Application Support/Partial/resume/<id>.fastresume` | libtorrent's resume data, saved on stop, every 30 s and on leaving the app; unreadable data is deleted and the torrent checks its files again |
| `Library/Application Support/Partial/resume/<id>.files` | The files chosen in a torrent, a JSON array of booleans in the torrent's file order |
| `Library/Caches/extra-trackers.txt` in the app group | The extra tracker list, fetched at most once a day while Extra trackers is on |
| `<fileName>` | A finished download under its sanitized name; a clash becomes `<name> 2.<ext>`, `<name> 3.<ext>`, the name shortened to stay within 255 bytes |
