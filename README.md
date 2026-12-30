<p align="center">
<img src="archify/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" width="128" height="128" alt="">
</p>

<h1 align="center">Archify</h1>

<p align="center">Get your Mac's storage back: smaller apps, merged duplicates, a map of what fills your disk, and a clean way to remove the rest.<br>Free and open source, with no account and no subscription.</p>

<p align="center">
<a href="https://github.com/Oct4Pie/archify/releases/latest"><img src="https://img.shields.io/github/v/release/Oct4Pie/archify" alt="Latest release"></a>
<a href="LICENSE"><img src="https://img.shields.io/badge/License-GPL%20v3-yellow.svg" alt="License: GPLv3"></a>
<img src="https://img.shields.io/github/stars/Oct4Pie/archify" alt="GitHub stars">
</p>

<p align="center"><img width="946" alt="Overview showing how much space can be freed, split into apps, identical files, large files, caches, and leftovers" src="docs/overview.webp"></p>

<p align="center"><em>Real apps, with example files.</em></p>

Most cleaners free space by deleting files. Archify can also free it without deleting any of yours:

- **Apps get smaller, and you keep using them.** Many apps contain two copies of their code, one for Apple silicon and one for Intel, and your Mac runs only one. Archify removes the other and compresses the app's files with macOS's own compression. The app's signature stays valid.
- **Identical files share one place on the disk.** Every file stays where it is, and changing one doesn't change the others.
- **Folders you rarely change take less room.** macOS keeps the files compressed and unpacks them as an app reads them.

It also shows what fills your disk and clears what you don't need: caches, leftovers from apps you removed, old installers, and big files you forgot about.

<p align="center"><img width="946" alt="Optimize Apps listing how much space each app can save by removing code for other Macs and by compressing" src="docs/archify.webp"></p>

<p align="center"><em>On this Mac, 68 apps could save up to 15.69 GB.</em></p>

## Install

1. Download the latest `Archify-<version>.zip` from [Releases](https://github.com/Oct4Pie/archify/releases/latest).
2. Unzip it and move **Archify** to your Applications folder.
3. Open Archify.

It needs macOS 12 Monterey or later, on Apple silicon or Intel. Releases are signed and notarized by Apple, and Archify 1.5 and later can update itself. If you have 1.4 or earlier, install the latest version by hand once.

## What it does

**Overview** checks your apps, identical files, large files, caches, and leftovers in one scan, and shows what each can free. Nothing changes until you confirm.

### Clean

- **Cleanup** finds data left by apps you removed, old installers, files developer tools can make again, and each app's caches and logs.
- **Storage** maps your disk or any folder, down to a single file. **Forgotten Files** finds big files you no longer use, and **What Grew** compares a scan with an earlier one.
- **System Data** explains what macOS counts as System Data, and what to leave alone.

<p align="center"><img width="946" alt="Storage showing a home folder as a map of colored blocks sized by the space they take" src="docs/storage.webp"></p>

### Shrink

- **Merge Duplicates** lets identical files share their storage. No file is deleted.
- **Compress Folders** compresses files you haven't changed for 30 days. They open as usual, though very large ones open a little slower.

### Apps

- **Optimize Apps** shows how much each app can save and makes the ones you choose smaller. If an app updates itself and puts the extra code back, Archify points it out.
- **Applications** shows the space each app takes, including its data and caches, and helps you uninstall or reset it.
- **Languages** removes languages you don't read. Yours are always kept, along with any the app needs.
- **Optimize a Copy** makes a smaller copy of one app and never changes the original.

### Safety

- **Safety Check** lists what starts by itself or is running, who signed it, and whether the protections in macOS are on. It isn't an antivirus: it doesn't look for known malware.
- **Undo** puts back what you moved to the Trash, and makes merged or compressed files full size again.

You can exclude apps from optimizing, or select apps in Finder and choose **Services → Optimize with Archify**.

## Is it safe?

- **Each step finishes or is taken back.** Removing code and compressing are separate steps. New files are prepared and checked first, then swapped in. If a step fails, the app goes back to how it was before that step, and stays in the list so you can try again. If your Mac turns off in the middle, Archify puts the app back the next time it opens, and tells you if it can't.
- **Signatures stay valid.** Files an app's signature seals are left alone, and the signature is checked again after the change. If it no longer passes, the change is undone.
- **Apps that need different kinds of code keep all of it.** Some have a helper, library or plug-in made only for Intel or only for Apple silicon, or for another kind of Apple silicon code. Archify compresses those apps and removes no code.
- **Open apps are left alone.** Archify offers to quit an app first, or skips it. It also skips an app with a program running in the background.
- **Your files are compared byte by byte** before they are merged or compressed. Files that are open, or that changed since the scan, are left alone. So are folders Archify can tell are synced, such as iCloud Drive, Dropbox, and Nextcloud. It can't recognize every sync service.
- **Removing means moving to the Trash**, so you can put things back until you empty it. Storage only removes your own files and folders. It leaves app data, macOS, folders such as Documents, and photo and media libraries alone, and asks again before moving things like virtual machines and synced folders.

Undo remembers your last 60 changes, and can only put back what is still in the Trash. What Optimize Apps and Languages change can't be undone there, and Archify says so before you start: to get back a language, the code for other Macs, or uncompressed app files, reinstall the app.

Some apps check their own files, use copy protection, or have their own updaters, and may object to being changed even though macOS accepts them. If you're unsure, try **Optimize a Copy** first, which works on a copy.

Found an app that breaks? Please [open an issue](https://github.com/Oct4Pie/archify/issues/new/choose).

## Permissions

Apps in /Applications belong to the system, so Archify uses a small helper to change them:

- **Helper.** The first time you change an app in /Applications, macOS asks you to allow Archify in the background. Archify opens **System Settings → General → Login Items** for you. Optimizing and removing languages continue once you approve. To move an app to the Trash, try again after you approve. The helper runs only while it has work to do.
- **On macOS 12**, macOS asks for an administrator password to install the helper instead, and again when an update of Archify brings a new one.
- **Administrator password.** Every change in /Applications needs an administrator's approval, just as it would in Finder. The approval is reused for five minutes.
- **Full Disk Access (macOS 13 and later).** macOS protects apps that have been opened at least once. To change one of them, Archify needs Full Disk Access. Archify asks only when macOS actually blocks a change, and links straight to the right setting. App Management alone is not enough, because the helper acts for all users of the Mac.

Apps in ~/Applications belong to you and need none of these.

Looking through your files needs no permission of its own, but macOS may ask before Archify opens folders such as Documents. With Full Disk Access it doesn't ask and sees more. Some folders of macOS stay closed to every app, and Archify says when it couldn't read something. Without Full Disk Access, Overview skips identical and large files.

The helper can do only three things: optimize an app in /Applications, remove a language folder inside one, and move an app or its system files to the Trash of the user who asked. It never moves a part of macOS or Archify itself. It accepts requests only from Archify signed by the same developer, checks every path without following symbolic links, and never leaves the app it was asked to change.

## Privacy

Archify has no account, no ads, and no analytics. It goes online for two things: to look for updates, which you can turn off in Settings, and in Safety Check, where macOS may ask Apple whether a developer's certificate is still valid.

To compare scans and to undo changes, it keeps the names and sizes of folders from up to 24 scans per location, and the paths of files you merged, compressed, or moved to the Trash. To tell you when an app you optimized has updated, it keeps that app's path, identifier, version, and build number. It also counts the space you saved. All of this stays on your Mac. You can remove earlier scans under **What Grew**, each change on the **Undo** page, the list of optimized apps in **Settings → Updates**, and the count at the bottom of the sidebar.

The helper notes what it did in the Mac's own log, which can include the path of an app.

## How it works

Universal binaries hold one slice of code per architecture, and each slice carries its own signature. Archify keeps the slice your Mac needs, byte for byte, so that signature still matches.

The files that remain are stored with macOS's transparent compression, the format Apple's own installers use. Apps read them unchanged; they only take less space on disk. Archify always shows sizes as space on disk.

Merged files are APFS clones, the same thing Finder makes when you duplicate a file. Both files use the same blocks on disk until one of them changes. A copy on another disk takes its full size.

## Advanced options

Optimize a Copy needs room for a second app. It prepares the copy in a hidden folder. If the copy is still running, quit it and reopen Archify so it can clean up. The following options are under **Advanced**.

- **Open the copied app once before optimizing** lets the copy finish its first-launch setup. If the copy doesn't quit afterwards, Archify stops and tells you.
- **Use arm64e target** keeps the arm64e code instead of arm64. Use it only when the app contains an arm64e slice.
- **Signature handling** is **Preserve signature** by default. **Re-sign locally** (ad-hoc) and **Use LDID** are for an app that will not open after optimizing. Re-signing changes the app's identity and can affect Keychain access, updates, or copy protection, so use them only when needed. **Use LDID** needs [`ldid`](https://formulae.brew.sh/formula/ldid), for example from `brew install ldid`.

## Command-line tool

`archify.py` optimizes copies from Terminal. It leaves existing apps in place. If one app fails, any copies already finished stay in the output folder. Run it as your own user. It refuses to run as root or with `sudo`. Choose an output folder other users can't change, such as a folder in your home folder.

    python3 archify.py -app APP [APP ...] [-o OUTPUT_DIR] [-arch ARCH]
                       [-ld LDID] [-Ns] [-Ne] [-cs] [--launch | -l]
                       [-L LOG_FILE] [-n] [-Nc]

| Option | Meaning |
| --- | --- |
| `-app`, `--app_dir` | One or more apps to copy and optimize |
| `-o`, `--output_dir` | Folder for the optimized copies |
| `-arch`, `--arch` | Architecture to keep (default: this Mac's, even under Rosetta) |
| `-ld`, `--ldid` | Path to an `ldid` executable |
| `-Ns`, `--no_sign` | Don't sign with `ldid` |
| `-Ne`, `--no_entitlements` | Don't reuse entitlements when signing, with `ldid` or `codesign` |
| `-cs`, `--codesign` | Ad-hoc sign the copy with `codesign` instead of `ldid` |
| `--launch` | Open the copy for about 10 seconds before optimizing, then end it. This is not a normal Quit, so don't work in it. Stops if it doesn't open or stays open, and then says which hidden folder the copy is in |
| `-l`, `--no_launch` | Don't open the copy before optimizing (the default) |
| `-L`, `--log_file` | Also write the messages to this new file, which only you can read (default: no log) |
| `-n`, `--dry_run` | Only list the binaries that would be thinned and the space it would free; no app is copied or changed |
| `-Nc`, `--no_compress` | Don't compress the binaries |

If the original app's signature is missing, not valid or can't be checked, `archify.py` says so and still makes the copy. Open the copy before you delete the original.

Example:

    python3 archify.py -app "/Applications/Example.app" -o "$HOME/Desktop/Archified" -Ns

## Building from source

Open `archify.xcodeproj` in Xcode, or build and test from Terminal:

    xcodebuild -project archify.xcodeproj -scheme archify -configuration Debug build
    xcodebuild -project archify.xcodeproj -scheme archifyTests test
    python3 -m unittest discover -s tests -p 'test_*.py'

Debug builds are ad-hoc signed and do everything except install the privileged helper, which only trusts apps signed by the release team. To test the helper with your own Apple team, use `ARCHIFY_DEBUG_TEAM_ID=<team id> scripts/build-privileged-debug.sh`. Release builds are produced with `scripts/build-release.sh`, each in its own new folder in `dist`. It never changes the published update feed: with `--generate-appcast`, the new feed is written next to the build, to copy in by hand once the release is uploaded.

See [CHANGELOG.md](CHANGELOG.md) for what's new, and [SECURITY.md](SECURITY.md) to report a vulnerability.

## License

Archify is licensed under the [GPLv3](LICENSE). Third-party notices are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
