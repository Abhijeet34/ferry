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

File: `Library/Application Support/ferry.sqlite` in the app group, WAL mode, migrations `v1` and `v2` (`v2` adds `download.sha256`).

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
| `download` | `createdAt`, `updatedAt` | datetime | | yes |
| `segment` | `downloadID` | integer, deleted with its download | | yes |
| `segment` | `start`, `end` | integer, end exclusive | | yes |
| `segment` | `flushed` | integer, `start <= flushed <= end` | | yes |

`Store.saveCheckpoint(_:for:)` replaces a download's `segment` rows and sets its `totalBytes`, `validator` and `receivedBytes` in one transaction; `Store.checkpoint(for:)` reads them back, and returns nothing until all three exist.
`Store.markOnDisk(_:_:for:)` records a range finished out of order by splitting the segment that holds it and merging finished neighbours, in one transaction.

## Files

| Path, inside the downloads directory | What it is |
|---|---|
| `.partial/<id>` | A download in progress, named by its `download.id`; hidden from Files.app by the leading dot |
| `<fileName>` | A finished download under its sanitized name; a clash becomes `<name> 2.<ext>`, `<name> 3.<ext>`, the name shortened to stay within 255 bytes |
