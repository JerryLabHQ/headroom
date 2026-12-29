# Headroom

> [!WARNING]
> **Headroom removes files, and this is an early version that has only been tested on one Mac** (Apple silicon, macOS 26.2).
>
> - Have a backup before you clean anything.
> - Read the review list, then look through the Trash before you empty it.
> - Docker items and simulators skip the Trash and are deleted permanently. Deleting them has only been tested with stand-in commands, not with real Docker or Xcode.
> - Scanning with Full Disk Access turned on hasn't been tested either.

![Headroom's overview after scanning a sample folder](docs/overview.png)

A Mac app that shows what's using your disk space and helps you clear it safely. It's built for a Mac used to write code, so it knows about `node_modules`, virtual environments, package caches, Xcode data, simulators and Docker as well as ordinary caches, logs, old downloads and leftovers from removed apps.

## Build

Needs macOS 26 on Apple silicon and Apple's Command Line Tools (`xcode-select --install`). Xcode isn't needed.

```bash
git clone https://github.com/JerryLabHQ/headroom.git
cd headroom
./build.sh --open
```

That makes `dist/Headroom.app` and opens it. You can move it to Applications. To update, run `git pull` and build again.

Build it on each Mac you want it on. A copied `Headroom.app` is blocked, because it isn't signed by a registered developer.

## Permissions

The app works without any. On the first scan macOS may ask about Desktop, Documents and Downloads; the scan carries on without them if you don't answer, and the **Not scanned** page lists what it missed.

To let it see everything, turn on Full Disk Access: System Settings, Privacy & Security, Full Disk Access, then add Headroom. Quit and reopen it.

The app you build is signed for your own Mac only, without a developer certificate, so macOS treats each rebuild as a new app. After rebuilding, remove the old Headroom entry from the Full Disk Access list and add it again.

## What it will and won't do

- Scanning only reads. Nothing is removed until you confirm it on the review screen.
- Files go to the Trash. The space isn't freed until the Trash is emptied, which you can do for just that clean's items, or put them all back.
- **History** lists every clean: what went, when, and how much space it was. You can put things back days later, for as long as they're still in the Trash.
- Docker items and simulators can't go to the Trash. Their own tools delete them permanently, they're never preselected, and you have to tick a box that says so.
- Only things that can be rebuilt or downloaded again are preselected, and project files only once the project hasn't been edited, built or committed to for two months (you can change that in Settings). A project stays unselected if a scheduled job, your terminal's settings or a command on your path refers to it.
- Anything a running app is using can't be selected.
- Keychains, Mail, Messages, Photos, SSH and cloud keys, iCloud Drive and macOS itself are never offered, and are refused again at the last step even if something selected them.
- Each item is checked again right before it's moved. If it has been replaced, or is reached through a link, it's left alone.
- Nothing leaves your Mac. The app makes no network connections. The history is kept in `~/Library/Application Support/local.headroom.app`, and you can clear it from the History page.

## About the sizes

The **Folders** page and "takes up" match `du`. "Frees" can be lower: APFS copies and hard links share storage, so deleting one copy may free little until the last one goes. After a clean, "actually freed" is measured from the disk's free space. Local Time Machine snapshots can hold on to deleted files for up to a day; the app says so when there are any.

## Tests

```bash
./test.sh
```

They only delete things they make themselves, in a temporary folder and on a small temporary disk image.

To try cleaning by hand without risking real files, make a pretend home folder on its own disk image, then use **Scan a Folder…** and choose the folder it prints:

```bash
scripts/make-sample.sh create
```

```bash
scripts/make-sample.sh remove
```

There's also a read-only command line scan: `swift run -c release headroom-scan --top 20`.

## Code

| Folder | What's in it |
|---|---|
| `Sources/CDisk` | Fast directory reading and exact APFS sizes, in C |
| `Sources/HeadroomCore` | Scanning, rules, safety checks and cleaning. No interface |
| `Sources/Headroom` | The app |
| `Sources/HeadroomScan` | The read-only command line scan |
| `Tests` | The tests. A plain program, because the Command Line Tools don't include XCTest |

`Rules.swift` says what counts as clutter. `Safety.swift` is the final check before anything moves. `History.swift` remembers past cleans and puts things back.

`HEADROOM_DRIVER=1 ./build.sh` makes a separate "Headroom Test" copy that can be clicked through from a script (`Driver.swift`). The normal build has none of that code.

## Licence

[MIT](LICENSE). It comes with no warranty.
