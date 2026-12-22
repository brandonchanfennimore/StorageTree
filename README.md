<img src="docs/images/icon.png" width="128" alt="StorageTree icon: an orange tree growing from a storage drive">

# StorageTree

**See what is filling up your Mac.** StorageTree scans your startup disk, sorts every byte into plain categories, and lets you click down to the exact folder or file, as a circle or as bars. It is read-only, has no dependencies, and nothing leaves your Mac.

![StorageTree showing a 995 GB disk as a circle, with a matching list of categories](docs/images/app-circle.png)

*All images in this README use made-up demo data.*

## Two views

Switch with the **Circle / Bars** control at the top of the window. Both views show the same items in the same colors, and your choice is remembered.

### Circle

Best for seeing each item's **share of the whole**. The middle shows the total, or the details of the slice under the pointer. Click a slice to open it, and click the middle to go back.

### Bars

Best for **comparing items with each other**. Bars start from the same line and are scaled to the largest item, so close sizes are easy to tell apart. Click a bar to open it.

![The same disk shown as horizontal bars, largest first](docs/images/app-bars.png)

Opening an item shows what is inside it. The largest seven get their own color and the rest are grouped as "smaller items", which you can open too.

![Bars view inside the App data category](docs/images/app-bars-folder.png)

Dark mode follows the system setting.

![Bars view in dark mode](docs/images/app-bars-dark.png)

## Two ways to run it

| | Mac app | Web page |
|---|---|---|
| Files | `main.swift`, `build.sh` | `storagetree.py`, `index.html` |
| Needs | macOS 14 or later, plus Xcode or its command line tools to build | macOS and Python 3 |
| Best for | Everyday use; faster scan | Trying it without building anything |

### Mac app

```bash
git clone https://github.com/brandonchanfennimore/StorageTree.git
cd StorageTree
./build.sh
open ~/Applications/StorageTree.app
```

`build.sh` puts the app in `~/Applications`, replacing any earlier build there.

### Web page

```bash
python3 storagetree.py
```

This opens <http://127.0.0.1:8765>. Press Control-C in the terminal to stop it. Add `--no-open` to start it without opening a browser.

![The web page in Bars view, with a tooltip on the bar under the pointer](docs/images/web-bars.png)

## Full Disk Access

macOS protects some folders, such as Mail and Messages. To measure them:

1. Open **System Settings > Privacy & Security > Full Disk Access**.
2. Turn on **StorageTree**, or your terminal app if you use the web page.
3. Reopen that app and scan again.

Without it the scan still works, but some folders cannot be read. The app lists them, and the overview shows their space as "Could not be read". A few system folders stay locked either way.

If `build.sh` finds no Apple signing identity, it signs the app ad hoc, and macOS will ask for Full Disk Access again after each rebuild.

## Using the app

| Action | How |
|---|---|
| Open a category or folder | Click its slice, bar or row, or select a row and press Return |
| Go back | **Back**, a step in the path at the top, or Command-[ |
| Circle view / Bars view | Command-1 / Command-2 |
| Scan again | Command-R |
| Show in Finder, Copy Path | Right-click a row |

On the web page, the browser's Back button goes up a level.

## What the categories mean

| Category | What is in it |
|---|---|
| Applications | `/Applications`, `~/Applications` |
| Files and folders | Everything else in your home folder: Desktop, Documents, Downloads and more |
| Photos, video and music | `~/Pictures`, `~/Movies`, `~/Music` |
| Developer tools | Hidden items in your home folder (except the Trash), `~/go`, `~/Library/Developer`, `/Library/Developer`, `/opt`, `/usr/local` |
| App data | The rest of `~/Library` |
| macOS and system | macOS itself, swap, startup files, the rest of `/Library`, `/private` |
| Other users | Other folders in `/Users` |
| Could not be read | Space in use that the scan could not see, such as protected folders and snapshots |
| Free space | Available on this disk |

## How sizes are measured

- Sizes are space used on disk, in the decimal units Finder uses (1 GB = 1,000,000,000 bytes).
- iCloud files that are not downloaded count as zero, and scanning does not download them.
- A file with several hard links is counted once.
- Copies made with Duplicate in Finder share space until one changes, but each shows its full size. Folders with many copies can look larger than the space you would get back.
- External and network disks are skipped.

## Privacy and safety

- StorageTree never deletes, moves or changes your files.
- It makes no network connections. The web version listens only on `127.0.0.1` and rejects requests addressed to any other host name.
- Results are kept in memory and are gone when you quit. Only your view choice and the window position are saved.

## Development

There are no packages to install. Each version has a built-in self-check:

```bash
python3 storagetree.py --test
~/Applications/StorageTree.app/Contents/MacOS/StorageTree --test
```

To print the category sizes as text instead of opening a window:

```bash
~/Applications/StorageTree.app/Contents/MacOS/StorageTree --scan
```

| File | Purpose |
|---|---|
| `main.swift` | The Mac app: scanner, categories, both charts and self-check |
| `build.sh` | Compiles, signs and installs the app |
| `AppIcon.svg`, `AppIcon.icns` | The app icon: drawing, and the file the app uses |
| `storagetree.py` | Scanner and local server for the web page |
| `index.html` | The web page, with both charts |
| `docs/images/` | Screenshots for this README |
