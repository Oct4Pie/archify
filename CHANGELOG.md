# Changelog

## 2.0.0 (build 36)

- Every list in Cleanup has a Select All box. Items that may hold documents are left out of it, with a button to add them.
- Moving to the Trash and deleting from it show which item Archify is on, how many are done and for how long. You can pause or cancel a move in Cleanup.
- After Archify moves items to the Trash, it says that they are there and still use space, with a button that opens the Trash.
- Delete These Now deletes what Archify just moved to the Trash, and nothing else in it. It asks first, because this can't be undone. Items that changed, are locked or need an administrator stay in the Trash, and so do apps that are open.
- Apps and files downloaded with some browsers were skipped with "A file changed while it was being prepared", though nothing had changed. This affected Optimize Apps, merging and compression. Their download tag is now kept exactly as it was.
- While apps are optimized, Archify shows which app it is on, what it is doing and for how long. The bar counts large apps for more.
- After you choose Pause or Cancel in Overview, it says which app will be finished first.

## 2.0.0

### Overview

- Archify opens with Overview. One scan checks apps, caches and possible leftovers. With Full Disk Access it also checks for identical and large files. You choose what to change.
- The big number estimates what Free Up can free with what you picked. If nothing is picked, it shows what the scan found. Files that share space free less.
- What to free up, uninstall or move to the Trash is chosen on a full page instead of a small pop-up. You can search the items to free up, leave out single ones and show them in Finder. One button frees everything you picked, and Archify remembers your choices until the next scan.
- Every page has a new look, and the app has a new icon.

### Free space without deleting

- Merge Duplicates lets identical files share one place on the disk. Every file stays where it is, and changing one doesn't change the others.
- Keep Only One is there if you'd rather have a single file. You choose which one stays, and review the others before they go to the Trash. Each is compared again right before it moves. Files in projects or websites aren't selected for you.
- Compress Folders has macOS keep files you haven't changed for 30 days compressed. Apps open them as usual, though very large ones open a little slower.
- Files are compared byte by byte before they are replaced. Files that are open, or that changed since the scan, are left alone, and so are folders Archify can tell are synced.

### See and undo

- Undo can put files back from the Trash and reverse merges and compression. If work stops partway through, Archify checks for unfinished changes when it reopens. It skips files it finds have changed.
- If Archify couldn't note a move to the Trash, it isn't in Undo. Look in the Trash in Finder before you empty it. To get back code or languages taken out of an app, reinstall the app.
- Storage now shows one folder at a time as bubbles instead of blocks. The bigger the bubble, the more space it takes. Click one to look inside.
- What Grew in Storage compares scans and names the app behind a folder when Archify can identify it.
- System Data estimates how much space macOS, apps and other files use. It points out what to leave alone.
- Safety Check lists what starts by itself or is running, who signed it, and whether the protections in macOS are on. It isn't an antivirus.

### Cleanup and Optimize Apps

- Cleanup has a new Caches and Logs tab. It flags possible offline data and leaves those folders out of the recommended selection. Review what you choose, especially logs you may need later.
- Space Savings is now part of Optimize Apps, under Measure Other Apps.
- Archify no longer removes code from an app whose parts need different kinds, such as an Intel helper in an app for Apple silicon, or an arm64 library beside an arm64e one. It could break them. Those apps are still compressed.
- Optimize Apps warns you if Archify detects an unfinished repair. It names the app when it can read the record.
- The Optimize Apps list stays in place while apps are optimized, and updates when the run ends.
- Languages checks the app again before removal. After an interruption, Archify tries to put back moved languages and keeps the original folder if another has taken its place.
- An app with a program running in the background is left alone, not only one you can see.
- Optimizing skips files that share their storage with a copy, as that would use more space. Chrome, for example, can leave such copies of itself behind. Point at an app's name to see if this is why it saves less.
- An app is optimized only if it is still the one you were shown. One that updated in the meantime is left alone.
- Uninstalling moves the app first. If the app can't be moved, its data stays too, unless you say otherwise.

### Optimize a Copy

- Archify prepares the copy in a hidden folder. If a program in the copy stays open, Archify leaves it there and tries to clean up when you reopen Archify.
- Replacing an app moves the old one to the Trash only once the new copy is ready.
- Re-signing covers every app and tool inside the copy, and names the permissions a local signature can't keep.

### Everywhere

- Long lists respond faster when you open them, search or select items.
- Moving folders with synced or cloud-only files to the Trash asks again, because it can remove them from your other devices too.
- Large scans say when some folders couldn't be read, instead of leaving them out silently.
- What Grew compares only scans of the same disk, and leaves out folders that one of the scans couldn't read.
- Licenses are in the Help menu.

### Command-line tool

- The tool cleans up unfinished copies when it can. If a copy opened with `--launch` may still be running, the tool tells you where it left it. Copies finished earlier in the run stay in place.
- An app given twice, such as by a link to it, counts once. Apps with the same name are refused before anything is copied.
- It no longer opens the copy unless you ask with `--launch`.
- It no longer writes `process_log.txt`. Use `-L` to keep a log.
- It keeps extended attributes, resource forks and access lists when it removes code.
- It tells you when the original app's signature was already missing or not valid.
- With `--log_file`, a dry run says that it wrote the log.
- `-arch` accepts only kinds of code Macs can run, and `-cs` no longer needs `ldid`.

## 1.7.0

### Storage

- A new Storage page shows what fills your disk, your home folder, or any folder as a map: the bigger the block, the more space it takes. Click a block to go inside. Colors tell your own files from apps, their data, and macOS.
- List shows the same items with their size, share, and when they were last changed and opened. It sorts by any column and works from the keyboard, as in Finder.
- Forgotten Files finds files of 50 MB or more that you haven't opened, changed, or added in six months, one year, or two years.
- You can move your own files and folders to the Trash from there. Apps, app data, and parts of macOS are shown but can't be removed on this page. Archify checks what is in a folder first, and leaves it alone if it holds a photo or media library or something Archify can't list. It asks again before moving things that are easy to regret, such as virtual machines, Dropbox folders, and code projects.

### Optimizing

- Optimizing no longer needs Xcode or Apple's Command Line Tools. Without them, apps failed with "Failed to thin one or more binaries".
- Archify Helper no longer runs any developer tool as an administrator.
- An app that contains a universal static library can be optimized; the library is left as it is and no longer counted as space to save.
- The command-line tool no longer needs `lipo` either.
- Optimize App is now called Optimize a Copy, so it isn't mistaken for Optimize Apps.

### Everywhere

- The sidebar is a standard Mac list that you can use from the keyboard.
- No page can move a folder your Mac relies on, such as Documents, Library, or your home folder, to the Trash.

## 1.6.1

- Optimizing with Preserve signature no longer leaves apps such as Microsoft Edge and Google Chrome "damaged and can't be opened" after they have updated themselves. Signed files are left alone unless the signature stays exactly as valid as before.
- Languages no longer removes a language folder that another one links to, such as French for Canadian French in apps that use Sparkle, which made macOS reject apps like iTerm and Telegram.
- Optimized copies are no longer stopped by read-only files or folders, which some apps ship with. Leftover folders from a failed copy are removed.
- The command-line tool keeps signatures the same way.

## 1.6.0

### Applications

- A new Applications page, replacing Installed Apps, shows how much space each app takes on your Mac, including its data, caches, and background items. It points out unused, Intel-only, and duplicate apps, and marks optimized apps and older copies. Items several apps share are listed as shared and counted once.
- Uninstall and Reset open a review of exactly what will move to the Trash. Only items that belong to the app alone are selected, and items that may hold your documents are marked.
- Apps, daemons, and helper tools in system folders, including App Store apps, can be removed with an administrator password.

### Cleanup

- A new Cleanup page finds data left behind by apps you removed, old disk images and installer packages in Downloads and on the Desktop, and files developer tools such as Xcode, the simulator, Homebrew, npm, and pip can make again.
- Data that changed recently, comes from the same developer as an installed app, or may belong to a command-line tool is listed but not selected. Archify checks again that an app is still gone just before moving its data.
- Leftovers you want to keep can be ignored, and you can list them again under Settings.
- Everything moves to the Trash, so you can put it back.

### Optimizing

- Apps that thinning can't shrink, such as those built for one architecture, are stored with macOS transparent compression instead.
- A speed slider sets how many cores optimizing uses.
- Apps can be excluded from Optimize Apps and Languages.
- Archify can optimize apps that have updated themselves again automatically when it opens. This is off by default.
- Select apps in Finder and choose Services → Optimize with Archify to open them in Optimize Apps.
- Each change is recorded on disk before files are swapped, so an app is put back as it was if Archify or the Mac stops in the middle.
- Archify keeps a running total of the space it has saved.

### Fixes

- The main window keeps its size and position again.
- When macOS can't start the helper, Archify registers it again instead of waiting.

## 1.5.1

- Optimize Apps points out apps that have updated themselves since you optimized them, which usually puts back the code for other Macs, and optimizes them again in one step. It scans on opening once you have optimized apps. Apps optimized with 1.5.0 are recognized after their next optimization.
- The window opens where you left it, at the size you left it (#16).
- The command-line tool has a dry run, `-n` or `--dry_run`, that lists the binaries it would thin and the space that would free, without copying or changing anything (#2).

## 1.5.0

### Security

- Every change to an app in /Applications now requires administrator approval, which the helper verifies before acting.
- The helper accepts connections only from Archify signed by the same developer. On macOS 12 the check uses the connecting process's audit token instead of its process ID.
- The helper can only optimize apps and remove language folders. Its older file operations that accepted any path are gone.
- Helper paths are checked without following symbolic links, and requests outside the app being changed are refused.
- The helper prepares changes in a folder only the system can modify and reads app files without following links, so other programs cannot redirect what it writes.
- The helper only reads ordinary files, so a file swapped for a special one cannot stall it.
- The helper exits when idle, so no root process lingers and an updated helper is used from the next operation.
- The Archify 1.4 helper is replaced automatically, with no restart or logout.

### Safer optimization

- Optimization is transactional: each app is changed with an atomic swap and rolled back on any failure. If macOS blocks a change, nothing is changed.
- Thinned binaries are stored with macOS transparent compression (LZFSE). They read back byte-for-byte unchanged, so signatures stay valid, and they take far less disk space. Previously, apps that macOS had already compressed could use more space after optimizing.
- Sizes and savings now show actual space on disk.
- Files sealed by an app's signature are left alone, so optimized apps keep a valid signature and stay notarized.
- Open apps are detected before changes. Archify offers to quit them, or skips them.
- Optimize Apps, Languages, scans and size calculations can be paused, resumed or canceled.
- Optimize App never overwrites an existing app. It offers Keep Both or Replace (which moves the old copy to the Trash). The copy is made in a private folder and moved into place only if nothing has appeared there in the meantime. Destination folders that other users can change are refused.

### Permissions

- Full Disk Access is no longer required at launch. It is requested only when macOS protects an app from changes, with step-by-step guidance and a direct link to the setting. This fixes repeated Full Disk Access prompts on some Macs (#15).
- Helper approval opens Login Items and continues on its own once you approve it. On macOS 13 and later the helper is listed under Archify's name (#13).

### Languages

- A redesigned Languages screen: pick languages, review the affected apps, and see how much space each choice frees.
- Your preferred languages and each app's development language are always kept. Language folders that an app's signature requires are never removed.
- If a language folder can only be partly removed, Archify says so instead of reporting that nothing changed.

### Apps and architectures

- A redesigned interface with Optimize App, Optimize Apps, Space Savings, Languages and Installed Apps.
- More accurate architecture detection, including apps with nonstandard layouts, arm64e and x86_64h (#12).
- Detects the real Mac architecture when running under Rosetta.
- Faster scanning.
- Universal build for Apple Silicon and Intel, macOS 12 or later.
- Remembers the window's size and position.

### Updates

- Automatic updates through Sparkle, with signed archives and a signed update feed (#14). Updating from 1.4 requires one manual install of 1.5.

### Command-line tool

- Transactional optimization that keeps sealed files, the same as the app.
- Never overwrites an existing app at the destination, even one that appears while copying, and refuses output folders that other users can change.
- Refuses to run as root or with `sudo`, which it never needs, and never writes its log through a link.
- Thinned binaries are stored compressed, the same as the app. Use `--no_compress` to turn this off.
- Apps without entitlements are no longer reported as signing failures.

### Removed

- The bundled LDID source. LDID signing now uses an `ldid` you install, for example with `brew install ldid`.

## 1.4.0

- Signed with a Developer ID certificate, fixing an XPC vulnerability in the helper.
- Helper stability improvements.
- Full Disk Access checks.
- Optimizations and bug fixes.

## 1.3.1

- Fixed a Full Disk Access bug (#4).

## 1.3.0

- Performance improvements.
- Full Disk Access fixes.
- Helper versioning and app view improvements.

## 1.2.0

- Language cleaner.
- Batch processing.
- Privileged helper.
- Universal apps view.

## 1.1.0

- App processing, architecture size calculation, signing and entitlement options in the app.
- Architecture calculations, ad-hoc signing and entitlement options in the command-line tool.

## 1.0.0

- Initial command-line release.
