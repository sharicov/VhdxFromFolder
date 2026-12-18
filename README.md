# VHDX from Folder

Pack a folder into an NTFS‑formatted **VHDX** virtual disk, sized automatically to fit its contents. This is handy for storing game installs or other large folders as a single file that mounts in Windows with a double‑click.

There are two scripts that do the same job:

| Script | Runs on | Builds the disk with |
|---|---|---|
| `VhdxFromFolder_v.2.ps1` | Windows (PowerShell, admin) | `diskpart` + `robocopy` |
| `vhdx_from_folder.sh` | Linux / **Unraid** (root) | `qemu-img`, `sfdisk`, `mkntfs`, `ntfs-3g` + `rsync` |

Both produce the same result: a VHDX with an MBR partition table, one primary NTFS partition (4 KB clusters), and your folder copied inside.

---

## How the size is calculated

Both scripts use the same formula, so the disk is only as big as it needs to be:

1. **Size on disk**: every file is rounded up to the 4 KB NTFS cluster size.
2. **NTFS metadata**: about 2 KB per file and folder (MFT record and index).
3. **Safety margin**: `ExtraPercent` on top (default **3 %**).
4. **Headroom**: plus `ExtraMB` for the NTFS journal and other metadata (default **128 MB**).
5. Rounded up to whole MB, with a minimum of 64 MB.

By default the VHDX is **dynamic** (expandable), so the file only takes up as much space as the data in it. Use the fixed option if you want it preallocated.

---

## Windows: `VhdxFromFolder_v.2.ps1`

### Requirements
- Windows 10/11 with PowerShell 5.1 or later
- **Run as administrator.** Creating and mounting a VHDX needs elevation.

### First-time setup
Windows blocks PowerShell scripts by default. Allow local scripts once for your user, from an admin PowerShell window:

```powershell
Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
Unblock-File -Path .\VhdxFromFolder_v.2.ps1   # if downloaded from the internet
```

Or run it once without changing any policy:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\VhdxFromFolder_v.2.ps1 "D:\Some Folder"
```

> An elevated window starts in `C:\Windows\System32`, so `cd` to the script's folder first or use full paths.

### Usage

```powershell
.\VhdxFromFolder_v.2.ps1 -SourceFolder "D:\Games\Graveyard Keeper 2" -VhdxPath "E:\Graveyard.Keeper.2.vhdx" -DriveLetter V
.\VhdxFromFolder_v.2.ps1 "D:\Games\Graveyard Keeper 2" -ContentsOnly -Detach
```

### Parameters

| Parameter | Description | Default |
|---|---|---|
| `-SourceFolder` | Folder to package (positional, required) | – |
| `-VhdxPath` | Full path of the VHDX to create | `<parent of source>\<FolderName>.vhdx` |
| `-Label` | NTFS volume label (max 32 chars) | folder name |
| `-DriveLetter` | Drive letter to assign, e.g. `V` | first free letter |
| `-Fixed` | Create a preallocated (fixed) VHDX; much slower | dynamic |
| `-ExtraPercent` | Safety margin in percent (0–100) | `3` |
| `-ExtraMB` | Extra headroom in MB | `128` |
| `-ContentsOnly` | Copy the folder's *contents* to the VHDX root instead of the folder itself | off |
| `-Detach` | Eject the VHDX after copying | stays mounted |

### Notes
- Copies with `robocopy /E /COPY:DAT /DCOPY:DAT /XJ /MT:16`. Junction points are skipped.
- Robocopy exit codes 8 and above are treated as errors (e.g. the disk was too small).
- To mount later, double‑click the `.vhdx` in File Explorer. To unmount, right‑click the drive and choose **Eject**.

---

## Linux / Unraid: `vhdx_from_folder.sh`

### Requirements
- **root** (Unraid's SSH and console sessions run as root)
- `bash`, `find`, `awk`, `sfdisk`, `losetup`, `qemu-img`, `mkntfs`, plus `ntfs-3g` **or** the `ntfs3` kernel driver, and `rsync` (falls back to `cp`)

Stock Unraid includes all of these.

### Usage

```bash
bash vhdx_from_folder.sh "/mnt/user/Games/Graveyard Keeper 2" -o "/mnt/cache/vhdx/Graveyard.Keeper.2.vhdx"
bash vhdx_from_folder.sh "/mnt/user/Games/Graveyard Keeper 2" --contents-only -l "Graveyard Keeper 2"
```

> **Quote paths that contain spaces or brackets**, and leave a space before each option. If you write `"My Folder"-o out.vhdx` without the space, the `-o` becomes part of the folder name.

### Options

| Option | Description | Default |
|---|---|---|
| `SOURCE_FOLDER` | Folder to package (required) | – |
| `-o`, `--output PATH` | VHDX to create | `<parent of source>/<FolderName>.vhdx` |
| `-l`, `--label LABEL` | NTFS volume label (max 32 chars, longer names are cut) | folder name |
| `--fixed` | Create a preallocated (fixed) VHDX | dynamic |
| `--extra-percent N` | Safety margin in percent (0–100) | `3` |
| `--extra-mb N` | Extra headroom in MB | `128` |
| `--contents-only` | Copy the folder's *contents* to the VHDX root | off |
| `-b`, `--background` | Keep running after you close SSH; output goes to `<name>.log` next to the VHDX | asked at startup |
| `-f`, `--foreground` | Stay attached to the terminal, without asking | asked at startup |
| `--method M` | `auto`, `convert` or `nbd` (see below) | `auto` |
| `--temp-dir DIR` | Where the temporary raw image goes | same folder as the output |
| `--ntfs-driver D` | `auto`, `ntfs-3g` or `ntfs3` (kernel driver, usually faster) | `auto` (prefers ntfs-3g) |
| `-h`, `--help` | Show help | – |

### How it works
1. Creates a **sparse raw image**, then writes an MBR partition table and one NTFS partition (starting at 1 MiB, the same layout `diskpart` makes).
2. Formats the partition with `mkntfs`, mounts it through a loop device, and copies the folder with `rsync`.
3. Unmounts, showing a live status line while the remaining data is written (MB left, speed, ETA), and converts the image to `.vhdx` with `qemu-img convert`. The conversion has its own status line:
   ```
   Converting:  28.06%  12.7 / 45.1 GB  143.2 MB/s  ETA 00:03:51  elapsed 00:01:30
   ```

**Free space:** the temporary raw image needs about as much free space as the data. If the temp image and the VHDX are on the same drive, you need roughly **2× the folder size** free while the script runs. If there isn't enough room, the script stops before doing anything. Use `--temp-dir` to put the temporary image on another drive.

### Running in the background (survives closing SSH)

```bash
bash vhdx_from_folder.sh "/mnt/user/Games/Some Game" -o "/mnt/cache/vhdx/Some Game.vhdx" --background
```

Without `-b` or `-f`, the script asks at startup:

```
Run in the background, so it keeps going if SSH disconnects? [Y/n] (Yes in 10s)
```

Press **n** to stay in the foreground, or press Enter or just wait for background mode. If there's no terminal (for example the User Scripts plugin), it runs in the foreground without asking.

The script checks everything first, then detaches and prints its PID and log file:

```bash
tail -f "/mnt/cache/vhdx/Some Game.log"   # watch progress (Ctrl+C only stops watching)
ps -p <PID>                                 # still running?
kill -TERM -- -<PID>                        # cancel and delete the unfinished VHDX
```

Note the `-` in front of the PID in the cancel command. It sends the signal to the script *and* rsync together.

### Cancelling
In a normal (foreground) run, press **Ctrl+C once**. In background mode, use the `kill` command above. Because the unfinished VHDX gets deleted anyway, the script doesn't bother writing out pending data: it drops it, unmounts, deletes the partial file and releases the devices, usually within seconds. Don't press Ctrl+C again while the cleanup message is showing.

### Unraid tips
- Unraid's flash drive (`/boot`) can't run scripts directly. Use `bash /boot/scripts/vhdx_from_folder.sh ...`, or copy the script to a share and `chmod +x` it.
- For speed, write the output (and `--temp-dir`) to a disk or pool path such as `/mnt/cache/...` or `/mnt/disk1/...` rather than `/mnt/user/...`, which goes through Unraid's slower share layer.
- It works from the **User Scripts** plugin. Use *Run in background* for large folders.

### What's different from the Windows script
- There's no `-DriveLetter` option (Linux has no drive letters) and no `-Detach` option: the VHDX is always unmounted and ready to copy to Windows when the script finishes.
- Symlinks are skipped, like robocopy's `/XJ`. Linux owners and permissions aren't stored, since NTFS has no place for them. Timestamps are kept.

### ⚠️ About `--method nbd`
The `nbd` method writes straight into the VHDX through `qemu-nbd`, so it needs no temporary space. However, it is **very slow** (QEMU's VHDX driver flushes on every new block). Worse, if it's interrupted, the kernel's `nbd` device can **hang until the next reboot**: `sync`, `qemu-nbd -d` and array stop all get stuck in `D` state. It is only used when you ask for it explicitly. Prefer the default `convert` method.

If you ever end up in that state (`dmesg` shows `nbd0: Possible stuck request` and `qemu-nbd` shows as `<defunct>`):
1. Kill what can be killed and delete the file: `pkill -9 -f 'ntfs-3g.*vhdx_mnt'`, `umount -l /tmp/vhdx_mnt.*`, `rm -f <file>.vhdx`.
2. Stop Docker containers and VMs from the web UI. **Don't** press *Stop Array*, because it will hang.
3. Reboot. Unraid may force the shutdown after its timeout and then run a parity check. That's expected.

---

## Using the VHDX
- **Windows:** double‑click the `.vhdx` to mount it, and right‑click → **Eject** to unmount. To mount it automatically at startup, use *Disk Management → Attach VHD* together with a scheduled task, or `Mount-DiskImage` in PowerShell.
- The volume is ordinary NTFS, so you can add, change or delete files after mounting. The usable space is fixed at creation, though. To grow it, detach it and run `diskpart` → `select vdisk file="X:\path.vhdx"` → `expand vdisk maximum=<MB>`, then attach it and extend the volume in Disk Management.
