<img src="docs/images/icon.png" width="128" alt="StorageTree icon: an orange tree growing from a storage drive">

# StorageTree

**See what is filling up your Mac or PC.** StorageTree scans the disk your computer starts from, sorts every byte into plain categories, and lets you click down to the exact folder or file, as a circle or as bars. It is read-only, has no dependencies, and nothing about your files leaves your computer.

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

## Install

[Mac](#install-on-a-mac) · [Windows](#install-on-windows) · [Build it yourself](#build-it-yourself)

You don't need administrator rights on Windows, or any developer tools.

### Install on a Mac

You need macOS 14 or later, on Apple Silicon or Intel.

1. Download **[StorageTree.dmg](https://github.com/brandonchanfennimore/StorageTree/releases/latest/download/StorageTree.dmg)** and open it.
2. Drag **StorageTree** onto the **Applications** folder.
3. Open StorageTree from Applications. The first time, macOS blocks it, because the app is not signed with a paid Apple certificate. Click **Done**, open **System Settings > Privacy & Security**, scroll down, and click **Open Anyway** next to StorageTree.

**Or install it from Terminal**, which usually avoids that warning:

```bash
curl -fsSL https://raw.githubusercontent.com/brandonchanfennimore/StorageTree/main/install.sh | sh
```

This puts StorageTree in the `Applications` folder inside your home folder, unless it is already in the main one.

**To uninstall:** quit StorageTree, then drag it from Applications to the Trash.

### Install on Windows

You need 64-bit Windows 11, or Windows 10 version 1903 or later.

1. Download **[StorageTree-Setup.exe](https://github.com/brandonchanfennimore/StorageTree/releases/latest/download/StorageTree-Setup.exe)** and open it.
2. If Windows shows "Windows protected your PC", click **More info**, then **Run anyway**. It appears because the app is not signed with a paid certificate.
3. Follow the steps. StorageTree is then in the Start menu.

**Or install it from PowerShell**, which usually avoids that warning:

```powershell
irm https://raw.githubusercontent.com/brandonchanfennimore/StorageTree/main/install.ps1 | iex
```

**To uninstall:** close StorageTree, then open **Settings > Apps > Installed apps**, find StorageTree, and choose **Uninstall**.

### Updates

StorageTree looks for a new version each time it opens. If there is one, you can choose **Install and Restart** or **Skip for Now**. If you skip, it asks again the next time you open it.

To look at any other time, choose **StorageTree > Check for Updates…** on a Mac, or click **Check for Updates** at the bottom of the window on Windows.

After an update on a Mac, you may have to turn on [Full Disk Access](#full-disk-access) again, because the app is not signed with a paid Apple certificate.

### If something goes wrong

| Message or problem | What to do |
| --- | --- |
| `StorageTree is running` | Close StorageTree, then try again. |
| A security warning, or the app is blocked | Follow the step about it above, or use the Terminal or PowerShell line. Some work computers block unsigned apps either way. |
| StorageTree could not be updated | Your current version still works. Download the new one and install it over the old one. On a Mac, StorageTree must be in Applications, not opened from the `.dmg`. |

### Build it yourself

**On a Mac**, you need Xcode or its command line tools. If you have neither, run `xcode-select --install` first. This puts the app in `~/Applications`, replacing any earlier copy there.

```bash
git clone https://github.com/brandonchanfennimore/StorageTree.git
cd StorageTree
./build.sh
open ~/Applications/StorageTree.app
```

**On Windows**, you need Git to get the code. The compiler comes with Windows.

```powershell
git clone https://github.com/brandonchanfennimore/StorageTree.git
cd StorageTree
powershell -ExecutionPolicy Bypass -File windows\build.ps1
.\windows\StorageTree.exe
```

### Web page

There is also a version that runs in a browser, for macOS only. It needs Python 3 and the code from this repository.

```bash
python3 storagetree.py
```

This opens <http://127.0.0.1:8765>. Press Control-C in the terminal to stop it. Add `--no-open` to start it without opening a browser.

![The web page in Bars view, with a tooltip on the bar under the pointer](docs/images/web-bars.png)

## Full Disk Access

**On Windows**, there is nothing to set up. If some folders could not be read, click the button that says so at the bottom of the window. You can then reopen StorageTree as an administrator, which includes most of them.

**On a Mac**, macOS protects some folders, such as Mail and Messages. To measure them:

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

On Windows, use <kbd>Ctrl</kbd> instead of Command, <kbd>Backspace</kbd> to go back, and **Show in File Explorer** to find an item.

## What the categories mean

On a Mac:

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

On Windows:

| Category | What is in it |
|---|---|
| Applications | `Program Files`, `Program Files (x86)`, `AppData\Local\Programs` |
| Files and folders | Everything else in your user folder, and folders of your own at the top of the disk |
| Photos, video and music | `Pictures`, `Videos` and `Music` in your user folder |
| Developer tools | Items starting with a dot, `go` and `scoop` in your user folder |
| App data | The rest of `AppData`, `ProgramData` |
| Windows and system | `Windows`, the page file, the hibernation file, recovery files |
| Other users | Other folders in `Users` |
| Could not be read | Space in use that the scan could not see, such as protected folders and restore points |
| Free space | Available on this disk |

## How sizes are measured

- Sizes are space used on disk. The Mac app uses the decimal units Finder uses (1 GB = 1,000,000,000 bytes). The Windows app uses the units File Explorer uses (1 GB = 1,073,741,824 bytes).
- iCloud and OneDrive files that are not downloaded count as zero, and scanning does not download them.
- A file with several hard links is counted once.
- Copies made with Duplicate in Finder share space until one changes, but each shows its full size. Folders with many copies can look larger than the space you would get back.
- External and network disks are skipped. On Windows, only the disk Windows is on is scanned.

## Privacy and safety

- StorageTree never deletes, moves or changes your files.
- The apps contact only GitHub, to look for a new version when they open and to download it if you agree. GitHub sees your IP address, as with any download. Nothing about your files is sent.
- Each update is checked against the checksum GitHub publishes for it before it is installed.
- The web version makes no network connections. It listens only on `127.0.0.1` and rejects requests addressed to any other host name.
- Results are kept in memory and are gone when you quit. Only your view choice and the window position are saved (on Windows, only your view choice).

## Development

There are no packages to install. Each version has a built-in self-check:

```bash
python3 storagetree.py --test
~/Applications/StorageTree.app/Contents/MacOS/StorageTree --test
```

On Windows, `StorageTree.exe --test` and `StorageTree.exe --scan` do the same.

To publish a release, push a version tag. Both apps are built, tested and attached to it, and installed copies then offer it as an update. Use numbers only, such as `v1.1` or `v1.1.1`:

```bash
git tag v1.0 && git push origin v1.0
```

A copy built from source has version 0.0 and does not look for updates by itself.

To print the category sizes as text instead of opening a window:

```bash
~/Applications/StorageTree.app/Contents/MacOS/StorageTree --scan
```

| File | Purpose |
|---|---|
| `main.swift` | The Mac app: scanner, categories, both charts and self-check |
| `build.sh` | Compiles, signs and installs the Mac app |
| `package.sh` | Makes the Mac `.dmg` and `.zip` |
| `windows/` | The Windows app, its icon, its build script and its setup |
| `install.sh`, `install.ps1` | The install commands for Mac and Windows |
| `.github/workflows/build.yml` | Builds and tests both apps, and publishes releases |
| `AppIcon.svg`, `AppIcon.icns` | The app icon: drawing, and the file the app uses |
| `storagetree.py` | Scanner and local server for the web page |
| `index.html` | The web page, with both charts |
| `docs/images/` | Screenshots for this README |
