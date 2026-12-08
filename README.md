# VhdxFromFolder

A Windows PowerShell script that creates an NTFS-formatted `.vhdx` file sized to contain a source folder, mounts it, and copies the folder into it.

The resulting VHDX can be read or written while mounted and is suitable for moving folders that contain many files.

## Features

- Automatically calculates the required VHDX size from the source folder
- Creates expandable VHDX files by default
- Supports fixed/preallocated VHDX files
- Formats the virtual disk as NTFS
- Assigns a specific drive letter or automatically selects the first free letter
- Supports copying only folder contents or preserving the folder name
- Uses Robocopy for resilient copying
- Can leave the VHDX mounted or detach it automatically

## Requirements

- Windows with PowerShell
- Administrator privileges
- DiskPart and Robocopy (provided by Windows)
- NTFS support

The script must be run in an elevated PowerShell window. Creating and mounting VHDX files requires elevation.

## Download

```powershell
git clone https://github.com/sharicov/VhdxFromFolder.git
cd VhdxFromFolder
```

Alternatively, download `VhdxFromFolder_v.2.ps1` from this repository and save it locally.

## Execution Policy

Windows may block locally created or downloaded PowerShell scripts. To enable local scripts for the current user:

```powershell
Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
```

For a downloaded script, remove the downloaded-file warning:

```powershell
Unblock-File -Path .\VhdxFromFolder_v.2.ps1
```

You can also run the script once without changing the execution policy:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\VhdxFromFolder_v.2.ps1 "D:\Some Folder"
```

## Usage

Open PowerShell as administrator, change to the script directory, and run:

```powershell
.\VhdxFromFolder_v.2.ps1 -SourceFolder "D:\Path\To\Folder"
```

An elevated PowerShell prompt usually starts in `C:\Windows\System32`, so change to the script directory first:

```powershell
cd "C:\Path\To\VhdxFromFolder"
```

### Examples

Create a VHDX, mount it, and copy the folder while preserving the folder name:

```powershell
.\VhdxFromFolder_v.2.ps1 -SourceFolder "D:\Games\Graveyard Keeper 2" -VhdxPath "E:\Graveyard.Keeper.2.vhdx" -DriveLetter V
```

Copy only the contents of a folder and detach the VHDX when finished:

```powershell
.\VhdxFromFolder_v.2.ps1 "D:\Games\Graveyard Keeper 2" -ContentsOnly -Detach
```

Create a fixed, preallocated VHDX:

```powershell
.\VhdxFromFolder_v.2.ps1 -SourceFolder "D:\Data" -Fixed
```

## Parameters

| Parameter | Type | Default | Description |
|---|---|---|---|
| `SourceFolder` | String | Required | Folder to copy into the VHDX. This is the first positional parameter. |
| `VhdxPath` | String | `<source parent>\<folder name>.vhdx` | Full path of the VHDX file to create. |
| `Label` | String | Source folder name | NTFS volume label, up to 32 characters. |
| `DriveLetter` | String | First free drive letter | Drive letter to assign, such as `V`. |
| `Fixed` | Switch | Disabled | Creates a fixed/preallocated VHDX instead of an expandable VHDX. |
| `ExtraPercent` | Integer | `3` | Percentage of additional headroom added to the calculated size. Range: 0–100. |
| `ExtraMB` | Integer | `128` | Fixed additional headroom in MB for NTFS metadata and journaling. Range: 0–100000. |
| `ContentsOnly` | Switch | Disabled | Copies the source folder contents directly to the VHDX root instead of creating a folder named after the source. |
| `Detach` | Switch | Disabled | Detaches/ejects the VHDX after copying. Otherwise, the VHDX remains mounted. |

## How It Works

1. Validates that the script is running as administrator and that the source folder exists.
2. Determines the VHDX path and volume label.
3. Recursively scans the source folder to calculate:
   - Raw file size
   - Size on disk using 4 KB NTFS cluster rounding
   - Approximate NTFS metadata overhead
   - Configured percentage and fixed-size headroom
4. Creates and attaches the VHDX through DiskPart.
5. Creates a primary partition, quickly formats it as NTFS, and assigns a drive letter.
6. Copies the source using Robocopy.
7. Leaves the VHDX mounted or detaches it, depending on `-Detach`.

## Notes

- The VHDX file must not be located inside the source folder.
- The script refuses to overwrite an existing VHDX file.
- The requested drive letter must be free.
- The script uses a minimum VHDX size of 64 MB.
- Robocopy is called with `/E`, `/COPY:DAT`, `/DCOPY:DAT`, and junction exclusion.
- A Robocopy exit code of 8 or greater is treated as a copy failure.
- If `-Detach` is not used, eject the VHDX through File Explorer when it is no longer needed.
- Double-click the `.vhdx` file in File Explorer to mount a detached VHDX again.

## Troubleshooting

### Script requires administrator privileges

Run PowerShell or Windows Terminal by right-clicking it and selecting **Run as administrator**, then run the script again.

### PowerShell execution is disabled

Use:

```powershell
Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
```

Or execute it once with:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\VhdxFromFolder_v.2.ps1 "D:\Some Folder"
```

### The VHDX cannot be found or mounted

Check that DiskPart completed successfully and that a free drive letter was available. Test different drive-letter assignments with `-DriveLetter V` or another unused letter.

### Robocopy reports errors

The destination may be too small, a file may be locked, or the source may contain inaccessible files. Re-run the script with more headroom using `-ExtraPercent` or `-ExtraMB`.

### VHDX already exists

Rename or move the existing file, or choose a different `-VhdxPath`. The script intentionally refuses to overwrite existing VHDX files.
