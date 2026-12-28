<p align="center">
<img src="archify/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" width="128" height="128" alt="">
</p>

<h1 align="center">Archify</h1>

<p align="center">Get your Mac's storage back: smaller apps, a map of what fills your disk, and a clean way to remove the rest.<br>Free and open source.</p>

<p align="center">
<a href="https://github.com/Oct4Pie/archify/releases/latest"><img src="https://img.shields.io/github/v/release/Oct4Pie/archify" alt="Latest release"></a>
<a href="LICENSE"><img src="https://img.shields.io/badge/License-GPL%20v3-yellow.svg" alt="License: GPLv3"></a>
<img src="https://img.shields.io/github/stars/Oct4Pie/archify" alt="GitHub stars">
</p>

<p align="center"><img width="946" alt="Optimize Apps listing how much space each app can save" src="docs/archify.png"></p>

<p align="center"><em>On this Mac, 72 apps could save up to 15.95 GB.</em></p>

Archify gets space back in three ways:

- **It makes apps smaller, and you keep using them.** Many apps contain two copies of their code, one for Apple silicon and one for Intel, and your Mac runs only one. Archify removes the other and stores the app's files compressed, using macOS's own compression. Compressing alone can save hundreds of megabytes per app, even in apps that have no extra code. The app's signature stays valid.
- **It shows what fills your disk.** Storage is a map of every folder, sized by the space it takes, that you can click through down to a single file. It also finds big files you haven't touched in years.
- **It cleans up what's left behind.** Uninstall apps together with their data, and remove leftovers, old installers, and developer caches.

<p align="center"><img width="946" alt="Storage showing a home folder as a map of colored blocks sized by the space they take" src="docs/storage.png"></p>

## Install

1. Download the latest `Archify-<version>.zip` from [Releases](https://github.com/Oct4Pie/archify/releases/latest).
2. Unzip it and move **Archify** to your Applications folder.
3. Open Archify.

It needs macOS 12 Monterey or later, on Apple silicon or Intel. Releases are signed and notarized by Apple, and Archify 1.5 and later can update itself. If you have 1.4 or earlier, install the latest version by hand once.

## What it does

- **Optimize Apps** shows how much each app can save, by removing code and by compressing, and makes the ones you choose smaller. If an app updates itself and puts the extra code back, Archify points it out.
- **Optimize a Copy** makes a smaller copy of one app and never changes the original.
- **Space Savings** estimates what you would free, without changing anything.
- **Languages** removes languages you don't read. Yours are always kept, along with any the app needs.
- **Storage** maps your disk or any folder. **List** adds each item's share and when it was last changed and opened, and **Forgotten Files** finds big files you no longer use.
- **Applications** shows the space each app takes, including its data and caches, and helps you uninstall or reset it.
- **Cleanup** finds data left by apps you removed, old installers, and files developer tools can make again.

You can exclude apps from optimizing, or select apps in Finder and choose **Services → Optimize with Archify**.

## Is it safe?

- **All or nothing.** New files are prepared and checked first, then swapped in. If anything fails, the app is put back exactly as it was.
- **Signatures stay valid.** Files an app's signature seals are left alone, and the signature is checked again after the change. If it no longer passes, the change is undone.
- **Open apps are left alone.** Archify offers to quit an app first, or skips it.
- **Uninstall, Reset, Cleanup and Storage use the Trash**, so you can put things back. Storage only removes your own files and folders. It leaves app data, macOS, folders such as Documents, and photo and media libraries alone, and asks again before moving things like virtual machines and synced folders.

Two things can't be undone in Archify. To get back a language, or the code for other Macs, reinstall the app.

Some apps check their own files, use copy protection, or have their own updaters, and may object to being changed even though macOS accepts them. If you're unsure, try **Optimize a Copy** first, which works on a copy.

Found an app that breaks? Please [open an issue](https://github.com/Oct4Pie/archify/issues/new/choose).

## Permissions

Apps in /Applications belong to the system, so Archify uses a small helper to change them:

- **Helper.** The first time you change an app in /Applications, macOS asks you to allow Archify in the background. Archify opens **System Settings → General → Login Items** for you and continues once you approve. The helper runs only while it has work to do.
- **Administrator password.** Every change in /Applications needs an administrator's approval, just as it would in Finder. The approval is reused for five minutes.
- **Full Disk Access (macOS 13 and later).** macOS protects apps that have been opened at least once. To change one of them, Archify needs Full Disk Access. Archify asks only when macOS actually blocks a change, and links straight to the right setting. App Management alone is not enough, because the helper acts for all users of the Mac.

Apps in ~/Applications belong to you and need none of these.

Storage needs no permission of its own, but macOS may ask before it looks in folders such as Documents. With Full Disk Access it doesn't ask, and the map is complete.

The helper can do only three things: optimize an app in /Applications, remove a language folder inside one, and move an app or its system files to the Trash of the user who asked. It never moves a part of macOS or Archify itself. It accepts requests only from Archify signed by the same developer, checks every path without following symbolic links, and never leaves the app it was asked to change.

## How it works

Universal binaries hold one slice of code per architecture, and each slice carries its own signature. Archify keeps the slice your Mac needs, byte for byte, so that signature still matches.

The files that remain are stored with macOS's transparent compression, the format Apple's own installers use. Apps read them unchanged; they only take less space on disk. Archify always shows sizes as space on disk.

## Advanced options

Under **Advanced** in Optimize a Copy:

- **Open the copied app once before optimizing** lets the copy finish its first-launch setup.
- **Use arm64e target** keeps the arm64e code instead of arm64. Use it only when the app contains an arm64e slice.
- **Signature handling** is **Preserve signature** by default. **Re-sign locally** (ad-hoc) and **Use LDID** are for an app that will not open after optimizing. Re-signing changes the app's identity and can affect Keychain access, updates, or copy protection, so use them only when needed. **Use LDID** needs [`ldid`](https://formulae.brew.sh/formula/ldid), for example from `brew install ldid`.

## Command-line tool

`archify.py` offers the same safe, transactional optimization from Terminal. It always works on a copy and never overwrites an existing app. Run it as your own user; it refuses to run as root or with `sudo`, which it never needs. The output folder must be one that other users can't change, such as a folder in your home folder.

    python3 archify.py -app APP [APP ...] [-o OUTPUT_DIR] [-arch ARCH]
                       [-ld LDID] [-Ns] [-Ne] [-cs] [-l] [-Nc]

| Option | Meaning |
| --- | --- |
| `-app`, `--app_dir` | One or more apps to copy and optimize |
| `-o`, `--output_dir` | Folder for the optimized copies |
| `-arch`, `--arch` | Architecture to keep (default: this Mac's, even under Rosetta) |
| `-ld`, `--ldid` | Path to an `ldid` executable |
| `-Ns`, `--no_sign` | Don't sign with `ldid` |
| `-Ne`, `--no_entitlements` | Don't reuse entitlements when signing |
| `-cs`, `--codesign` | Ad-hoc sign the copy with `codesign` |
| `-l`, `--no_launch` | Don't launch the copy before optimizing |
| `-n`, `--dry_run` | Only list the binaries that would be thinned and the space it would free; nothing is copied or changed |
| `-Nc`, `--no_compress` | Don't compress the thinned binaries |

Example:

    python3 archify.py -app "/Applications/Example.app" -o "$HOME/Desktop/Archified" -Ns -l

## Building from source

Open `archify.xcodeproj` in Xcode, or build and test from Terminal:

    xcodebuild -project archify.xcodeproj -scheme archify -configuration Debug build
    xcodebuild -project archify.xcodeproj -scheme archifyTests test
    python3 -m unittest discover -s tests -p 'test_*.py'

Debug builds are ad-hoc signed and do everything except install the privileged helper, which only trusts apps signed by the release team. To test the helper with your own Apple team, use `ARCHIFY_DEBUG_TEAM_ID=<team id> scripts/build-privileged-debug.sh`. Release builds are produced with `scripts/build-release.sh`.

See [CHANGELOG.md](CHANGELOG.md) for what's new, and [SECURITY.md](SECURITY.md) to report a vulnerability.

## License

Archify is licensed under the [GPLv3](LICENSE). Third-party notices are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
