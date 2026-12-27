<div align="center">
  <img src="assets/drop.svg" alt="" width="72" height="72">
  <h1>Let That Sync In</h1>
  <p>Plug in a drive and your Mac backs up the folders you chose. Unplug it and the app remembers what’s waiting.</p>
</div>

![Let That Sync In copying and verifying sample folders on two fictional drives](assets/readme/overview.png)

*Overview with sample folders, drives and transfer speeds.*

## How it works

1. **Add a drive.** Open **Drives**, connect a writable external disk and choose **Add drive**. The first drive enables **Open at login**. Turn it off in the sidebar if you prefer to start the app yourself.
2. **Pick a folder.** Choose **Add folder**, select a folder on your Mac, then pick a dedicated destination on the drive. Repeat for a second drive if you want another copy.
3. **Check your copies.** Open **Files** to browse thumbnails by folder and see which drives hold each file. Click a file to preview it, or right-click to show it in Finder.

## What you get

| Feature | Details |
|---|---|
| Automatic backups | The menu bar app watches for changes and catches up when a registered drive returns. |
| One-way sync | Deleting a file on your Mac leaves the external copy in place. **History** lets you restore earlier versions to a folder you choose. |
| Fast checks | Unchanged files are recognized from their catalogue records, without reading them again, even after a drive is unplugged. Small files are copied in parallel. |
| Pause | **Pause** stops at the next chunk. **Resume** continues from there. |
| Prepare to eject | Stops copies, checks, cleanup and previews on every registered drive, then tells you when Finder can eject it. If another of your apps still has files open there, the app names it. Syncing picks up again when you reconnect the drive. |
| Verified transfers | The app compares SHA-256 checksums and checks file metadata. If a copy stops halfway through, it checks the saved chunks before resuming. |
| Photos | Quit Photos, then choose **Add Photos** on an APFS drive. Browse originals, Live Photo pairs and playable video exports in Finder. The app also keeps library recovery copies. |
| Free up storage | Choose which drives must hold a copy, then pick whole folders or single files. Opening the page compares every file with those drives, and nothing can be selected until its folder has been compared. Before each file is deleted, the app reads it in full from your Mac and from every chosen drive, and compares the two. A mismatch stays on your Mac. Delete permanently or move to Trash. |

## Install

Use disposable test files for this preview and keep your existing backups. The [Releases page](https://github.com/MattModeCode/let-that-sync-in/releases) lists available builds. The first preview targets **Apple silicon and macOS 15 or later**. The preview uses an ad hoc signature and has not been notarized. macOS may block a downloaded copy.

To build locally, install Xcode with a Swift 6 toolchain, open Terminal in the repository and run the following commands.

```sh
swift test
bash package.sh
```

Unzip the archive in `dist/`, drag **Let That Sync In.app** into Applications and open it. Grant access only to the folders and drives you plan to use. Photos export requires full Photos access. macOS protects some folders, such as Photo Booth Library, and only opens them to apps listed under **Full Disk Access** in Privacy & Security settings.

macOS forgets these permissions when an ad hoc signed app is replaced. If you have a signing certificate, build with it to keep them.

```sh
SIGN_IDENTITY="Apple Development" bash package.sh
```

## Before removing originals

Keep two verified copies on separate physical drives. Try restoring a file from **History** before relying on a backup. A disconnected drive’s status reflects the last check.

**Photos exports include hidden items and can contain location information.** Use an encrypted drive. Check that full-resolution originals are available locally and that files referenced outside the library are backed up separately. Removing items from Photos with iCloud Photos enabled also removes them from other synced devices.

**Delete permanently** can’t be undone on the Mac. The app never empties Trash or Recently Deleted, and never deletes copies from your drives. Old versions stay on the external drive and use space until you manage them.

<details>
<summary>Privacy and storage</summary>

No account or analytics service is required. The Mac stores folder paths, file names, drive identifiers, checksums and sync status locally. Your selected drive holds the files, version history, partial transfers and recovery data. Anyone with access to an unlocked drive can read the files.

Use sample files when reporting a problem. Keep your catalogue, drive identifiers, personal paths, Photos metadata and raw logs out of public issues.

</details>
