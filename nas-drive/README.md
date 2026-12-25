# NAS Drive

Makes a NAS share show up as a drive on a Mac, and reconnects it at login. Files
you open are kept in a local cache, so opening them again doesn't use the
connection.

| Style | In Finder | Can save to the NAS | Needs |
|---|---|---|---|
| `disk` | Attached drive | Your choice | macOS 15.4+ (26.4+ for view only), [macFUSE](https://macfuse.io) 5.5+ |
| `network` | Connected server | Yes | Nothing extra |

macFUSE's attached mode is new and marked experimental. Before allowing `disk`
style to save, turn on snapshots or another backup of the share.

## Set up

1. For `disk` style, install macFUSE, then turn it on in System Settings >
   General > Login Items & Extensions > File System Extensions. Don't approve a
   kernel extension or lower startup security. This tool never uses that part of
   macFUSE.
2. Have an address for the NAS that works wherever the Mac is, such as a
   Tailscale IP. Synology QuickConnect addresses don't work for file sharing.
3. In Terminal, run `bash nas-drive.sh install` from the folder holding the file.

Run `install` again at any time to change the answers or switch styles.

## Use

```
~/.nas-drive/nas-drive status      connection, waiting uploads, cache size
~/.nas-drive/nas-drive refresh     show changes made on the NAS right away
~/.nas-drive/nas-drive stop        disconnect
~/.nas-drive/nas-drive start       reconnect
~/.nas-drive/nas-drive uninstall   remove everything (never touches NAS files)
```

## Good to know

- The first time a file is opened, it loads at the speed of your connection.
- Changes made on the NAS by something else appear within 10 minutes.
- A saved file goes to the cache first and then uploads. It isn't on the NAS
  until `status` shows 0 waiting, even if the drive has been ejected. Run `start`
  to resume. Deleting a file deletes it from the NAS.
- With saving allowed, macOS may add hidden folders such as `.Trashes` and
  `.Spotlight-V100` to the share in `disk` style.
- macOS may index an attached disk, which reads files over your connection. To
  prevent that, add the drive under System Settings > Spotlight > Search Privacy.
- Backup apps may treat an attached disk as part of the Mac. Exclude it there.
- If it won't connect on your home network, check that `rclone` is allowed in
  System Settings > Privacy & Security > Local Network.

## How it works

A login item runs a pinned, checksum-verified copy of
[rclone](https://rclone.org), which talks to the NAS over SMB. The login is
stored in an encrypted file whose key is in the Keychain. `network` style mounts
through the NFS support built into macOS. `disk` style mounts through macFUSE's
user-space (FSKit) backend, and adds a small system job that creates the drive's
empty folder in `/Volumes`, because ordinary users can't.
