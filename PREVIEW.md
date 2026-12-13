# Let That Sync In 0.1.0

Private test build for Apple silicon Macs running macOS 15 or later. The app uses an ad hoc signature. It has not been notarized and macOS may block it.

Start with a disposable folder and a dedicated test destination. Connect the drive, add the folder and check the result in Finder. Edit a file, sync again and try restoring the earlier version from History. Keep your existing backups running. A fresh installation starts with an empty catalogue. Later launches reuse your settings and resume configured backups.

Use sample data only. Avoid removing originals or testing against a personal Photos library. Real-drive performance, Photos recovery and accessibility still need release testing.

Download both assets into the same folder. To check the download, open Terminal there and run the following command.

```sh
shasum -a 256 -c Let-That-Sync-In-0.1.0-macOS-arm64.zip.sha256
```
