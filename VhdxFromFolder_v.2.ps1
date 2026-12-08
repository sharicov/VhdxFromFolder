<#
.SYNOPSIS
    Creates an NTFS-formatted VHDX sized to fit a source folder, mounts it, and copies the folder into it.

.DESCRIPTION
    Automates the manual diskpart workflow:
      1. Measures the folder's "Size on disk" (each file rounded up to the NTFS cluster size)
         and adds a safety margin for NTFS metadata, then rounds up to whole MB.
      2. Creates the VHDX (expandable by default, or fixed with -Fixed) via diskpart.
      3. Attaches it, creates a primary partition, formats NTFS, assigns a drive letter.
      4. Copies the folder with robocopy.
      5. Optionally detaches (ejects) the VHDX when done.

.PARAMETER SourceFolder
    Folder to package.

.PARAMETER VhdxPath
    Full path of the VHDX to create. Default: <parent of source>\<FolderName>.vhdx

.PARAMETER Label
    NTFS volume label (max 32 chars). Default: folder name.

.PARAMETER DriveLetter
    Drive letter to assign (e.g. V). Default: first free letter chosen by Windows.

.PARAMETER Fixed
    Create a preallocated (fixed) VHDX instead of expandable. Much slower to create.

.PARAMETER ExtraPercent
    Safety margin added on top of the computed size. Default 3.

.PARAMETER ExtraMB
    Extra fixed headroom in MB for NTFS metadata/journal. Default 128.

.PARAMETER ContentsOnly
    Copy the folder's contents to the root of the VHDX instead of copying the folder itself.

.PARAMETER Detach
    Detach (eject) the VHDX after copying.

.NOTES
    REQUIREMENTS
      * Run in Windows PowerShell "as administrator" (right-click Start > Terminal/PowerShell (Admin)).
        Creating and mounting a VHDX needs elevation. An elevated window starts in System32,
        so cd to the script's folder first or use full paths.
      * Windows blocks PowerShell scripts by default. To allow local scripts (once, for your user):
            Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
        If Windows still warns that the script came from the internet:
            Unblock-File -Path .\VhdxFromFolder_v.2.ps1
        One-off alternative without changing any policy:
            powershell.exe -ExecutionPolicy Bypass -File .\VhdxFromFolder_v.2.ps1 "D:\Some Folder"

.EXAMPLE
    .\VhdxFromFolder_v.2.ps1 -SourceFolder "D:\Games\Graveyard Keeper 2" -VhdxPath "E:\Graveyard.Keeper.2.vhdx" -DriveLetter V

.EXAMPLE
    .\VhdxFromFolder_v.2.ps1 "D:\Games\Graveyard Keeper 2" -ContentsOnly -Detach
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [string]$SourceFolder,

    [string]$VhdxPath,

    [ValidateLength(0, 32)]
    [string]$Label,

    [ValidatePattern('^[A-Za-z]:?$')]
    [string]$DriveLetter,

    [switch]$Fixed,

    [ValidateRange(0, 100)]
    [int]$ExtraPercent = 3,

    [ValidateRange(0, 100000)]
    [int]$ExtraMB = 128,

    [switch]$ContentsOnly,

    [switch]$Detach
)

$ErrorActionPreference = 'Stop'

# ---------- Administrator check (friendly notice instead of a #Requires error) ----------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $isAdmin) {
    $self = if ($PSCommandPath) { $PSCommandPath } else { '.\VhdxFromFolder_v.2.ps1' }
    Write-Host ''
    Write-Host '=====================================================================' -ForegroundColor Yellow
    Write-Host ' This script must be run in PowerShell AS ADMINISTRATOR' -ForegroundColor Yellow
    Write-Host '=====================================================================' -ForegroundColor Yellow
    Write-Host ''
    Write-Host 'How to run it:' -ForegroundColor Cyan
    Write-Host '  1. Right-click Start > "Terminal (Admin)" or "Windows PowerShell (Admin)"'
    Write-Host '     (or search "PowerShell", right-click > Run as administrator).'
    Write-Host '  2. Change to the script folder, because an admin window starts in System32:'
    Write-Host ('       cd "{0}"' -f (Split-Path $self -Parent))
    Write-Host '  3. Run the script again, e.g.:'
    Write-Host ('       .\{0} "D:\Games\Some Folder"' -f (Split-Path $self -Leaf))
    Write-Host ''
    Write-Host 'If Windows refuses to run PowerShell scripts at all:' -ForegroundColor Cyan
    Write-Host '  Allow local scripts for your user (one time, in the admin window):'
    Write-Host '       Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned'
    Write-Host '  Remove the "downloaded from the internet" warning for this file:'
    Write-Host ('       Unblock-File -Path "{0}"' -f $self)
    Write-Host '  Or run once without changing any policy:'
    Write-Host ('       powershell.exe -ExecutionPolicy Bypass -File "{0}" "D:\Games\Some Folder"' -f $self)
    Write-Host ''
    exit 1
}

# ---------- Validate input ----------
if (-not (Test-Path -LiteralPath $SourceFolder -PathType Container)) {
    throw "Source folder not found: $SourceFolder"
}
$src = (Resolve-Path -LiteralPath $SourceFolder).ProviderPath.TrimEnd('\')
$folderName = Split-Path $src -Leaf

if (-not $VhdxPath) {
    $VhdxPath = Join-Path (Split-Path $src -Parent) "$folderName.vhdx"
}
$VhdxPath = [System.IO.Path]::GetFullPath($VhdxPath)
if ([System.IO.Path]::GetExtension($VhdxPath) -ne '.vhdx') { $VhdxPath += '.vhdx' }

if (Test-Path -LiteralPath $VhdxPath) { throw "VHDX already exists: $VhdxPath" }
$vhdxDir = Split-Path $VhdxPath -Parent
if (-not (Test-Path -LiteralPath $vhdxDir)) { New-Item -ItemType Directory -Path $vhdxDir | Out-Null }

# Don't let the VHDX live inside the folder being copied
if ($VhdxPath.StartsWith($src + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "VHDX path must not be inside the source folder."
}

if (-not $Label) { $Label = $folderName }
if ($Label.Length -gt 32) { $Label = $Label.Substring(0, 32) }
$Label = $Label -replace '"', ''

if ($DriveLetter) {
    $DriveLetter = $DriveLetter.Substring(0, 1).ToUpper()
    if (Test-Path "${DriveLetter}:\") { throw "Drive letter ${DriveLetter}: is already in use." }
}

# ---------- Measure "size on disk" ----------
# The new VHDX is formatted with the default NTFS cluster size (4 KB), so round each file up to that.
$cluster = 4096
Write-Host "Scanning '$src' ..." -ForegroundColor Cyan

[long]$sizeOnDisk = 0
[long]$rawSize    = 0
[long]$fileCount  = 0
[long]$dirCount   = 0

Get-ChildItem -LiteralPath $src -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
    if ($_.PSIsContainer) {
        $dirCount++
    }
    else {
        $fileCount++
        $len = $_.Length
        $rawSize += $len
        $sizeOnDisk += [math]::Ceiling($len / $cluster) * $cluster
    }
}

# NTFS metadata: roughly 2 KB per file/folder entry (MFT + index), then percent margin + fixed headroom
$mftOverhead = ($fileCount + $dirCount) * 2048
$requiredBytes = ($sizeOnDisk + $mftOverhead) * (1 + $ExtraPercent / 100.0)
$sizeMB = [int][math]::Ceiling($requiredBytes / 1MB) + $ExtraMB
if ($sizeMB -lt 64) { $sizeMB = 64 }   # sane minimum for NTFS

Write-Host ("  Files: {0:N0}   Folders: {1:N0}" -f $fileCount, $dirCount)
Write-Host ("  Size:         {0:N0} bytes" -f $rawSize)
Write-Host ("  Size on disk: {0:N0} bytes" -f $sizeOnDisk)
Write-Host ("  VHDX maximum: {0:N0} MB ({1})" -f $sizeMB, $(if ($Fixed) { 'fixed' } else { 'expandable' })) -ForegroundColor Green

# ---------- Run diskpart helper ----------
function Invoke-DiskPart {
    param([string[]]$Commands)
    $tmp = Join-Path $env:TEMP ("dp_{0}.txt" -f [guid]::NewGuid().ToString('N'))
    try {
        Set-Content -LiteralPath $tmp -Value $Commands -Encoding ASCII
        $out = & diskpart.exe /s $tmp 2>&1
        $code = $LASTEXITCODE
        $out | ForEach-Object { Write-Verbose $_ }
        if ($code -ne 0) {
            $out | ForEach-Object { Write-Host $_ -ForegroundColor Yellow }
            throw "diskpart failed with exit code $code."
        }
        return $out
    }
    finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

# ---------- Create, attach, partition, format ----------
$type = if ($Fixed) { 'fixed' } else { 'expandable' }
$assign = if ($DriveLetter) { "assign letter=$DriveLetter" } else { 'assign' }

Write-Host "Creating VHDX: $VhdxPath" -ForegroundColor Cyan
$null = Invoke-DiskPart @(
    "create vdisk file=`"$VhdxPath`" maximum=$sizeMB type=$type",
    "select vdisk file=`"$VhdxPath`"",
    "attach vdisk",
    "create partition primary",
    "format fs=ntfs quick label=`"$Label`"",
    $assign,
    "exit"
)

# ---------- Find the mounted drive letter ----------
Start-Sleep -Seconds 2
$vol = Get-DiskImage -ImagePath $VhdxPath | Get-Disk | Get-Partition | Get-Volume |
       Where-Object DriveLetter | Select-Object -First 1
if (-not $vol) { throw "Could not determine the drive letter of the mounted VHDX." }
$dest = "$($vol.DriveLetter):\"
Write-Host "Mounted as $dest" -ForegroundColor Green

# ---------- Copy ----------
if ($ContentsOnly) {
    $target = $dest
} else {
    $target = Join-Path $dest $folderName
}

Write-Host "Copying to $target ..." -ForegroundColor Cyan
$roboArgs = @(
    $src, $target,
    '/E', '/COPY:DAT', '/DCOPY:DAT', '/XJ',
    '/R:2', '/W:2', '/MT:16',
    '/NP', '/NDL', '/NJH'
)
& robocopy.exe @roboArgs
$rc = $LASTEXITCODE
if ($rc -ge 8) {
    throw "Robocopy reported errors (exit code $rc). The VHDX may be too small or some files failed to copy."
}
Write-Host "Copy finished (robocopy exit code $rc)." -ForegroundColor Green

# ---------- Optional detach ----------
if ($Detach) {
    Write-Host "Detaching VHDX ..." -ForegroundColor Cyan
    $null = Invoke-DiskPart @(
        "select vdisk file=`"$VhdxPath`"",
        "detach vdisk",
        "exit"
    )
    Write-Host "Detached. Double-click the .vhdx in File Explorer to mount it again." -ForegroundColor Green
}
else {
    Write-Host "VHDX left mounted at $dest  (eject via File Explorer when finished)." -ForegroundColor Green
}

Write-Host "Done: $VhdxPath" -ForegroundColor Green
