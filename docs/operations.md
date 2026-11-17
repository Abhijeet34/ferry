# Operating Ferry

## What it runs on

The owner's iPhone and iPad, signed by their Apple Developer team.
App ID `com.halderworks.ferry`, app group `group.com.halderworks.ferry`, store `Library/Application Support/ferry.sqlite` inside the group container.
There is no server and no secret in this repository.

## Deploy

Build and install from the Mac, as in steps 2 and 3 of [getting-started.md](getting-started.md).
A new install keeps the app group container, so the store and its downloads survive.

## Check a deploy

Launch the app, then copy the store back and read it:

```bash
xcrun devicectl device copy from --device <udid> --domain-type appGroupDataContainer \
  --domain-identifier group.com.halderworks.ferry \
  --source "Library/Application Support/ferry.sqlite" --destination ferry.sqlite
sqlite3 ferry.sqlite 'select identifier from grdb_migrations;'
```

Healthy is every migration in `Store.migrator` listed; copy `ferry.sqlite-wal` too, or a fresh store's schema is still in the log.

## Roll back

Check out the last good commit, build and install it the same way.
A build older than the store's schema refuses to open it (`StoreError.databaseTooRecent`), so a rollback across a migration needs the newer build back or the app deleted, which deletes the store.

## When to stop and ask

- Anything that signs, registers or uses the owner's Apple account beyond `-allowProvisioningUpdates` on a build: new capabilities, entitlements or agreements.
- Deleting the app or its container on a device, which deletes every download record.
- Any change that would make a build App Store-bound.
