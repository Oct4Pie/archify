<p align="center"><picture>
<source media="(max-width: 600px) and (prefers-color-scheme: light)" srcset="docs/banner-phone-light.webp">
<source media="(max-width: 600px)" srcset="docs/banner-phone.webp">
<source media="(prefers-color-scheme: light)" srcset="docs/banner-light.webp">
<img width="946" alt="Archify. Free up gigabytes before you delete a file. A pyramid shows what one scan found: 12.22 GB from smaller apps, 9.8 GB of identical files, 37.5 GB of forgotten files, 9.04 GB of caches and builds, and 1.05 GB of leftovers." src="docs/banner.webp">
</picture></p>

<h1 align="center">Archify for Mac</h1>

<p align="center">Shrink and compress your apps, merge identical files, map your whole disk, uninstall apps and clear what they leave behind.<br>One native Mac app, free and open source, with no account, ads or subscription.</p>

<p align="center">
<a href="https://github.com/Oct4Pie/archify/releases/latest"><img src="https://img.shields.io/github/v/release/Oct4Pie/archify" alt="Latest release"></a>
<a href="LICENSE"><img src="https://img.shields.io/badge/License-GPL%20v3-blue.svg" alt="License: GPLv3"></a>
<img src="https://img.shields.io/github/stars/Oct4Pie/archify" alt="GitHub stars">
</p>

<p align="center"><a href="https://github.com/Oct4Pie/archify/releases/latest"><b>Download for Mac</b></a> · <a href="https://oct4pie.github.io/archify/">Website</a> · <a href="#is-it-safe">Is it safe?</a> · <a href="CHANGELOG.md">What's new</a></p>

## Your apps carry code your Mac never runs

Many Mac apps ship twice in one: once for Apple silicon and once for Intel. Archify takes out the code your Mac doesn't need. The code it keeps is unchanged, byte for byte, so the developer's signature still matches.

<p align="center"><picture>
<source media="(max-width: 600px) and (prefers-color-scheme: light)" srcset="docs/shrink-phone-light.webp">
<source media="(max-width: 600px)" srcset="docs/shrink-phone.webp">
<source media="(prefers-color-scheme: light)" srcset="docs/shrink-light.webp">
<img width="760" alt="Firefox 154 takes 528 MB as it comes and 307 MB without the code for Intel Macs" src="docs/shrink.webp">
</picture></p>

## Then it compresses what's left

Removing extra code helps only the apps that have some. Compression can shrink the others too. Archify stores an app's files compressed, the same way macOS stores its own apps, and macOS unpacks them as the app reads them. You open and use the app as before.

On the Mac below, Visual Studio Code had no extra code to remove. Archify estimates that compression alone could save 555 MB of its 1.06 GB. Across 64 apps, both steps together could save up to 12.22 GB. Light blue is what compression saves.

<p align="center"><picture>
<source media="(prefers-color-scheme: light)" srcset="docs/archify-light.webp">
<img width="946" alt="Optimize Apps listing how much space each app can save by removing code for other Macs and by compressing" src="docs/archify.webp">
</picture></p>

## Three ways to free space without deleting your files

- **Make apps smaller.** Remove the code your Mac can't use, compress what stays, and take out translations you don't read.
- **Merge identical files.** Every copy stays where it is, but the contents are stored once. Change one and the others stay as they were.
- **Compress folders you rarely change.** macOS unpacks the files as an app reads them, so they open as usual.

## See where the space went, then clear it

Storage draws your disk or any folder as bubbles. The bigger the bubble, the more space it takes. Click one to look inside, all the way down to a single file.

<p align="center"><picture>
<source media="(prefers-color-scheme: light)" srcset="docs/storage-light.webp">
<img width="946" alt="Storage showing a home folder as colored bubbles sized by the space they take" src="docs/storage.webp">
</picture></p>

Cleanup gathers caches, logs, developer files, old installers and possible leftovers from apps you removed. You choose what goes.

## Every tool in Archify

**Overview** estimates how much space you could free in apps, caches and possible leftovers. With Full Disk Access, it also looks for identical and large files. Before you confirm, you can leave out anything on the list.

### Clean

- **Storage** maps your disk or any folder, down to a single file. **Forgotten Files** finds big files with no sign of recent use, and **What Grew** compares a scan with an earlier one.
- **Cleanup** lists possible leftovers, old installers, developer files, caches and logs. Review the files first. Archives and logs may be your only copies.
- **System Data** breaks down space used by macOS, apps and other files. Its totals can differ from System Settings.

### Shrink

- **Merge Duplicates** lets identical files share their storage. No file is deleted. To keep a single file instead, choose which one stays and move the others to the Trash.
- **Compress Folders** compresses files you haven't changed for 30 days. They open as usual, though very large ones open a little slower.

### Apps

- **Applications** shows the space each app takes, including its data and caches, and helps you uninstall or reset it.
- **Optimize Apps** shows how much each app can save and makes the ones you choose smaller. When an app updates itself, its new files come back at full size, and Archify points it out so you can optimize it again.
- **Optimize a Copy** makes a smaller copy of one app and never changes the original.
- **Languages** removes translations you select. Your preferred languages and each app's main language are kept. If you chose another language for a single app, check for it before you confirm.

### Safety

- **Safety Check** lists startup items, running apps, their signatures and the status of macOS protections. It doesn't scan for malware.
- **Undo** can put files back from the Trash and make merged or compressed files full size again.

### Extras

- **Optimize from Finder.** Select apps in Finder and choose **Services → Optimize with Archify**.
- **Leave apps out.** Exclude any app you don't want optimized.
- **Work from Terminal.** The [command-line tool](#for-advanced-users) makes smaller copies of apps, with a dry run that changes nothing.

<p align="center"><picture>
<source media="(prefers-color-scheme: light)" srcset="docs/overview-light.webp">
<img width="946" alt="Overview showing how much space can be freed, split into apps, identical files, large files, caches, and leftovers" src="docs/overview.webp">
</picture></p>

<p align="center"><em>Overview adds it up in one scan. Real apps, with example files.</em></p>

## Install

1. Download Archify from [Releases](https://github.com/Oct4Pie/archify/releases/latest). If there is more than one ZIP, take the one named under Install.
2. Unzip it and move **Archify** to your Applications folder.
3. Open Archify.

Archify runs on macOS 12 Monterey or later, on Apple silicon and Intel. The developer signs releases and Apple notarizes them. Archify 1.5 and later can update itself. If you have 1.4 or earlier, install the latest version by hand once.

## Is it safe?

- **Archify checks each step.** Removing code and compressing are separate steps. Archify prepares and checks new files before swapping them in. If a change fails, it tries to restore the app. After an interruption, reopen Archify with the disk connected and check Optimize Apps for unfinished repairs.
- **Archify checks signatures again.** If a change breaks a previously valid signature, Archify tries to undo that step. Optimizing an app does not fix an invalid signature.
- **Apps that need different kinds of code keep all of it.** Some have a helper, library or plug-in made only for Intel or only for Apple silicon, or for another kind of Apple silicon code. Archify compresses those apps and removes no code.
- **Open apps are left alone.** Archify offers to quit an app first, or skips it. It also skips an app with a program running in the background.
- **Your files are compared byte by byte** before they are merged or compressed. Files that are open, or that changed since the scan, are left alone. So are folders Archify can tell are synced, such as iCloud Drive, Dropbox, and Nextcloud. It can't recognize every sync service.
- **Files and apps you remove go to the Trash**, so you can usually put them back while they are there. Code and languages taken out of an app don't, so reinstall the app to get them back. Storage only removes your own files and folders. It leaves app data, macOS, folders such as Documents, and photo and media libraries alone, and asks again before moving things like virtual machines and synced folders.

Undo keeps up to 60 entries. Connect the disk first. You may need free space to undo a merge or compression. If Archify couldn't save a move, look in the Trash in Finder before you empty it. To restore an optimized app or a removed language, reinstall the app.

Some apps check their own files, use copy protection, or have their own updaters, and may object to being changed even though macOS accepts them. If you're unsure, try **Optimize a Copy** first, which works on a copy.

Found an app that breaks? Please [open an issue](https://github.com/Oct4Pie/archify/issues/new/choose).

## Permissions

Archify uses a helper for changes that need administrator access.

- **Helper.** On macOS 13 and later, macOS may ask you to allow Archify in the background. Archify opens **System Settings → General → Login Items** for you. Optimizing and removing languages continue once you approve. To move an app to the Trash, try again after you approve.
- **On macOS 12**, macOS asks for an administrator password to install the helper instead, and again when an update of Archify brings a new one.
- **Administrator password.** The helper asks for approval before making changes. It can reuse that approval for five minutes.
- **Full Disk Access (macOS 13 and later).** macOS may block changes to an app you've opened. Archify links to Full Disk Access in System Settings if you need it. This also lets Archify read more of your files.

Apps in your own Applications folder usually need no helper.

macOS may ask before Archify reads folders such as Documents. Some folders can stay out of reach even with Full Disk Access.

The helper can optimize apps in /Applications, remove languages inside them, and move selected apps and related files in /Library to your Trash. It also handles interrupted changes. The helper only takes requests from a copy of Archify signed by its developer.

## Privacy

Archify has no account, ads or analytics. It checks online for updates unless you turn off automatic checks in Settings. During Safety Check, macOS may ask Apple whether a developer's certificate is still valid.

To compare scans and to undo changes, it keeps the names and sizes of folders from up to 24 scans per location, and the paths of files you merged, compressed, or moved to the Trash. To tell you when an app you optimized has updated, it keeps that app's path, identifier, version, and build number. It also counts the space you saved. All of this stays on your Mac. You can remove earlier scans under **What Grew**, each change on the **Undo** page, the list of optimized apps in **Settings → Updates**, and the count at the bottom of the sidebar.

Messages from Archify and its helper can include file paths in local logs. The Terminal tool can also save messages to a file if you use `-L`. Check logs for private names and paths before sharing them.

## How it works

Universal binaries hold one slice of code per architecture, and each slice carries its own signature. Archify keeps the slice your Mac needs, byte for byte, so that signature still matches.

The files that remain are stored with macOS's own compression where that saves space. Apps read the same contents. Sizes shown before a change are estimates. Files that share space with a copy free less.

Merged files are APFS clones, the same thing Finder makes when you duplicate a file. Both files use the same blocks on disk until one of them changes. A copy on another disk takes its full size.

## For advanced users

<details>
<summary><b>Options for Optimize a Copy</b></summary>

Optimize a Copy needs room for a second app. It prepares the copy in a hidden folder. If the copy is still running, quit it and reopen Archify so it can clean up. The following options are under **Advanced**.

- **Open the copied app once before optimizing** lets the copy finish its first-launch setup. If the copy doesn't quit afterwards, Archify stops and tells you.
- **Use arm64e target** keeps the arm64e code instead of arm64. Use it only when the app contains an arm64e slice.
- **Signature handling** is **Preserve signature** by default. **Re-sign locally** (ad-hoc) and **Use LDID** are for an app that will not open after optimizing. Re-signing changes the app's identity and can affect Keychain access, updates, or copy protection, so use them only when needed. **Use LDID** needs [`ldid`](https://formulae.brew.sh/formula/ldid), for example from `brew install ldid`.

</details>

<details>
<summary><b>Command-line tool</b></summary>

`archify.py` optimizes copies from Terminal. It leaves existing apps in place. If one app fails, any copies already finished stay in the output folder. Run it as your own user. It refuses to run as root or with `sudo`. Choose an output folder other users can't change, such as a folder in your home folder.

    python3 archify.py -app APP [APP ...] [-o OUTPUT_DIR] [-arch ARCH]
                       [-ld LDID] [-Ns] [-Ne] [-cs] [--launch | -l]
                       [-L LOG_FILE] [-n] [-Nc]

| Option | Meaning |
| --- | --- |
| `-app`, `--app_dir` | One or more apps to copy and optimize |
| `-o`, `--output_dir` | Existing folder for the copies. Defaults to the current folder |
| `-arch`, `--arch` | Architecture to keep (default: this Mac's, even under Rosetta) |
| `-ld`, `--ldid` | Path to an `ldid` executable |
| `-Ns`, `--no_sign` | Don't sign with `ldid` |
| `-Ne`, `--no_entitlements` | Don't reuse entitlements when signing, with `ldid` or `codesign` |
| `-cs`, `--codesign` | Ad-hoc sign the copy with `codesign` instead of `ldid` |
| `--launch` | Open the copy for about 10 seconds before optimizing, then send SIGTERM. Don't work in the copy. It may close without asking you to save. If it may still be open, the tool stops work on that copy and tells you where it is |
| `-l`, `--no_launch` | Don't open the copy before optimizing (the default) |
| `-L`, `--log_file` | Also save the messages to a new file. They can include private paths (default: no log) |
| `-n`, `--dry_run` | List which binaries would change and estimate the space saved by removing code. No app is copied or changed |
| `-Nc`, `--no_compress` | Don't compress the binaries |

If the original app's signature is missing, not valid or can't be checked, `archify.py` says so and still makes the copy. Open the copy before you delete the original.

This example saves a copy of Example.app in a folder on your Desktop.

    mkdir -p "$HOME/Desktop/Archified"
    python3 archify.py -app "/Applications/Example.app" -o "$HOME/Desktop/Archified" -Ns

</details>

<details>
<summary><b>Building from source</b></summary>

Open `archify.xcodeproj` in Xcode, or build and test from Terminal:

    xcodebuild -project archify.xcodeproj -scheme archify -configuration Debug build
    xcodebuild -project archify.xcodeproj -scheme archifyTests test
    python3 -m unittest discover -s tests -p 'test_*.py'

Debug builds use ad-hoc signing by default. The release helper only accepts apps signed by the release team. To test the helper with your own Apple team, use `ARCHIFY_DEBUG_TEAM_ID=<team id> scripts/build-privileged-debug.sh`. For release builds, run `scripts/build-release.sh`. Each build gets a new folder in `dist`. With `--generate-appcast`, the script puts the new feed next to the build. Copy it to the published feed after you upload the release.

</details>

See [CHANGELOG.md](CHANGELOG.md) for what's new, and [SECURITY.md](SECURITY.md) to report a vulnerability.

## License

Archify is licensed under the [GPLv3](LICENSE). Third-party notices are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
