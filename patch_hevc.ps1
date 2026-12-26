<#
  Dell HEVC patch v2 - for current Intel graphics drivers.
  Based on jimmytheshoebill/Dell_HEVC_Patch (MIT License).

  .\patch_hevc.ps1             Check only. Changes nothing.
  .\patch_hevc.ps1 -Apply      Patch the active Intel driver (run as Administrator).
  .\patch_hevc.ps1 -Restore    Put Intel's original files back (run as Administrator).

  Optional:
    -Path <folder>     Use this driver folder instead of the active one.
    -OutDir <folder>   With a check: write patched copies here, leave the driver alone.

  What it changes, in igd9dxva / igd11dxva / igd12dxva (32 and 64 bit):
    1. "Dell Inc." check:  SMBIOS "Feature - X" says no HEVC -> capability bits cleared.
    2. BIOS flag check (newer drivers): flag bit 10 not set  -> same bits cleared.
  Both conditional jumps become unconditional, so the clearing code is skipped.
  If any file does not look exactly as expected, nothing is modified.
#>
param(
    [switch]$Apply,
    [switch]$Restore,
    [string]$Path,
    [string]$OutDir
)

$ErrorActionPreference = 'Stop'
$DllNames = 'igd11dxva64.dll','igd11dxva32.dll','igd12dxva64.dll','igd12dxva32.dll','igd9dxva64.dll','igd9dxva32.dll'
$Repo     = Join-Path $env:SystemRoot 'System32\DriverStore\FileRepository'
$Latin1   = [Text.Encoding]::GetEncoding(28591)     # 1 byte = 1 char, so regex works on binary
$RxOpt    = [Text.RegularExpressions.RegexOptions]'Singleline, CultureInvariant'

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-Tool([string]$Exe, [string[]]$Arguments) {
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $text = (& $Exe @Arguments 2>&1 | Out-String); $code = $LASTEXITCODE } finally { $ErrorActionPreference = $old }
    if ($code -ne 0) { throw "$Exe failed ($code): $text" }
}

function Get-Hash([string]$File) { (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash }

function Get-DllVersion([string]$File) {
    $v = [Diagnostics.FileVersionInfo]::GetVersionInfo($File)
    '{0}.{1}.{2}.{3}' -f $v.FileMajorPart, $v.FileMinorPart, $v.FileBuildPart, $v.FilePrivatePart
}

function Get-ActiveDriverFolder {
    $gpu = @(Get-CimInstance Win32_VideoController | Where-Object { $_.PNPDeviceID -like 'PCI\VEN_8086*' })
    if ($gpu.Count -eq 0) { throw 'No Intel graphics adapter found.' }
    $version = $gpu[0].DriverVersion
    Write-Host "Active Intel driver: $version"
    $found = @(Get-ChildItem -LiteralPath $Repo -Directory -Filter 'iigd_*' | Where-Object {
        $dll = Join-Path $_.FullName 'igd11dxva64.dll'
        (Test-Path -LiteralPath $dll) -and ((Get-DllVersion $dll) -eq $version)
    })
    if ($found.Count -gt 1) {
        $loaded = [string]$gpu[0].InstalledDisplayDrivers
        $found = @($found | Where-Object { $loaded.IndexOf($_.Name, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
    }
    if ($found.Count -ne 1) { throw "Could not identify the folder of driver $version. Use -Path to name it." }
    $found[0].FullName
}

# Returns the list of byte edits a DLL needs, or throws if it is not understood.
function Get-PatchPlan([byte[]]$Bytes) {
    $text = $Latin1.GetString($Bytes)

    # --- PE header: needed to turn file offsets into addresses
    $pe = [BitConverter]::ToInt32($Bytes, 0x3C)
    if ($text.Substring($pe, 2) -ne 'PE') { throw 'not a PE file' }
    $sectionCount = [BitConverter]::ToUInt16($Bytes, $pe + 6)
    $table = $pe + 24 + [BitConverter]::ToUInt16($Bytes, $pe + 20)
    $is64 = ([BitConverter]::ToUInt16($Bytes, $pe + 24) -eq 0x20B)
    $sections = for ($i = 0; $i -lt $sectionCount; $i++) {
        $o = $table + 40 * $i
        [pscustomobject]@{
            Rva  = [int64][BitConverter]::ToUInt32($Bytes, $o + 12)
            Size = [int64][BitConverter]::ToUInt32($Bytes, $o + 16)
            Raw  = [int64][BitConverter]::ToUInt32($Bytes, $o + 20)
        }
    }
    $toRva = {
        param($off)
        foreach ($s in $sections) { if ($off -ge $s.Raw -and $off -lt ($s.Raw + $s.Size)) { return $off - $s.Raw + $s.Rva } }
        throw 'offset outside all sections'
    }

    $dell = $text.IndexOf("Dell Inc.`0", [StringComparison]::Ordinal)
    if ($dell -lt 0) { throw 'no "Dell Inc." check in this file' }
    $dellRva = & $toRva $dell
    $mask = "\xFF\xFF\xFF\x43"
    $edits = @()

    # --- 1. Dell check: TEST reg8,1 / JNZ over the masking code, close after a use of "Dell Inc."
    if ($is64) {
        $gate = "(?:\xA8\x01|\x41?\xF6[\xC0-\xC7]\x01)([\x75\xEB])[\x20-\x7F](?=\x41?\x81.{1,6}$mask)"
    } else {
        $gate = "(?:\xA8\x01|\xF6[\xC0-\xC7]\x01)([\x75\xEB])[\x0A-\x7F](?=\x6A\x01\x6A\x01.{1,8}\xE8|\x81.{1,6}$mask)"
        $imageBase = [int64][BitConverter]::ToUInt32($Bytes, $pe + 52)
        $dellPush = $Latin1.GetString([BitConverter]::GetBytes([uint32]($imageBase + $dellRva)))
    }
    $hits = @(foreach ($m in [regex]::Matches($text, $gate, $RxOpt)) {
        $start = [Math]::Max(0, $m.Index - 0x300)
        $window = $text.Substring($start, $m.Index - $start)
        $isDell = $false
        if ($is64) {
            foreach ($lea in [regex]::Matches($window, "[\x48\x4C]\x8D[\x05\x0D\x15\x1D\x25\x2D\x35\x3D]", $RxOpt)) {
                $at = $start + $lea.Index
                if ($at + 7 -gt $m.Index) { continue }
                if (((& $toRva $at) + 7 + [BitConverter]::ToInt32($Bytes, $at + 3)) -eq $dellRva) { $isDell = $true }
            }
        } else {
            $isDell = $window.IndexOf($dellPush, [StringComparison]::Ordinal) -ge 0
        }
        if ($isDell) { $m.Groups[1].Index }
    })
    if ($hits.Count -ne 1) { throw "expected 1 Dell check, found $($hits.Count)" }
    $edits += [pscustomobject]@{ Name = 'Dell check'; Offset = $hits[0]; New = [byte[]](0xEB); Done = ($Bytes[$hits[0]] -eq 0xEB) }

    # --- 2. BIOS flag check (absent in older drivers): bit 8 = flags valid, bit 10 = HEVC allowed
    if ($is64) {
        $valid = "\x0F\xBA[\xE0-\xE7]\x08"
        $flag  = "\x0F\xBA[\xE0-\xE7]\x0A([\x72\xEB])[\x20-\x7F](?=\x41?\x81.{1,6}$mask)"
    } else {
        $valid = "\xA9\x00\x01\x00\x00"
        $flag  = "\xA9\x00\x04\x00\x00(\x0F\x85..\x00\x00|\xE9..\x00\x00\x90)(?=.{0,40}\x00\xF8\xFF\xFF.{0,12}\xFF\xFF\xFF\xFB)"
    }
    $hits = @(foreach ($m in [regex]::Matches($text, $flag, $RxOpt)) {
        $start = [Math]::Max(0, $m.Index - 0x100)
        if ([regex]::IsMatch($text.Substring($start, $m.Index - $start), $valid, $RxOpt)) { $m.Groups[1].Index }
    })
    if ($hits.Count -gt 1) { throw "expected at most 1 BIOS flag check, found $($hits.Count)" }
    if ($hits.Count -eq 1) {
        $o = $hits[0]
        if ($is64) {
            $edits += [pscustomobject]@{ Name = 'BIOS flag check'; Offset = $o; New = [byte[]](0xEB); Done = ($Bytes[$o] -eq 0xEB) }
        } else {
            $done = ($Bytes[$o] -eq 0xE9)
            $new = [byte[]]@()
            if (-not $done) {   # JNE rel32 (6 bytes) -> JMP rel32 (5 bytes) + NOP
                $new = [byte[]](@(0xE9) + [BitConverter]::GetBytes([int]([BitConverter]::ToInt32($Bytes, $o + 2) + 1)) + @(0x90))
            }
            $edits += [pscustomobject]@{ Name = 'BIOS flag check'; Offset = $o; New = $new; Done = $done }
        }
    }
    ,$edits
}

$AdminSid = '*S-1-5-32-544'

function Get-OwnerSid([string]$Item) {
    '*' + (Get-Acl -LiteralPath $Item).GetOwner([Security.Principal.SecurityIdentifier]).Value
}

# Permission backups (made by icacls /save) that a run left behind for this file or folder name, oldest first.
function Get-SavedAcl([string]$Name) {
    @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'hevc_acl_*.txt' | Sort-Object LastWriteTime | Where-Object {
        $text = [Text.Encoding]::Unicode.GetString([IO.File]::ReadAllBytes($_.FullName)).TrimStart([char]0xFEFF)
        ($text -split "`n")[0].Trim() -eq $Name
    } | ForEach-Object { $_.FullName })
}

# Gives Administrators write access to the driver folder, runs the work, then puts permissions back.
function Use-DriverFolder([string]$Folder, [scriptblock]$Work) {
    $parent = Split-Path $Folder -Parent
    $owner  = Get-OwnerSid $Folder
    if ($owner -eq $AdminSid) {      # left like this by an interrupted run: Intel's untouched .inf has the right owner
        $inf = Get-ChildItem -LiteralPath $Folder -Filter 'iigd*.inf' | Select-Object -First 1
        if ($inf) { $owner = Get-OwnerSid $inf.FullName }
    }
    $saved = @(Get-SavedAcl (Split-Path $Folder -Leaf))      # the oldest one holds the true original
    if ($saved.Count -eq 0) {
        $saved = @(Join-Path ([IO.Path]::GetTempPath()) ('hevc_acl_' + [guid]::NewGuid().ToString('N') + '.txt'))
        Invoke-Tool icacls @($Folder, '/save', $saved[0])
    }
    try {
        Invoke-Tool takeown @('/f', $Folder, '/a')
        Invoke-Tool icacls @($Folder, '/grant', "${AdminSid}:(F)")
        foreach ($n in $DllNames) {      # patched copies that were still in use last time
            foreach ($f in @(Get-ChildItem -LiteralPath $Folder -Filter "$n.hevc_*" | Where-Object { $_.Name -match '\.hevc_(old_[0-9a-f]{8}|new)$' })) {
                try { [IO.File]::Delete($f.FullName) } catch { }
            }
        }
        & $Work
    } finally {
        try {
            # Owner first: once the original permissions are back, Administrators may no longer change it.
            Invoke-Tool icacls @($Folder, '/setowner', $owner)
            Invoke-Tool icacls @($parent, '/restore', $saved[0])
            foreach ($f in $saved) { Remove-Item -LiteralPath $f -Force }
            Write-Host 'Folder permissions restored.'
        } catch { Write-Warning "Folder permissions were not fully restored: $_ (saved copy: $($saved[0]))" }
    }
}

# Swaps by renaming, because Windows allows renaming a DLL that is in use but not overwriting it.
function Restore-Dll([string]$Dll) {
    $aside = "$Dll.hevc_old_" + [guid]::NewGuid().ToString('N').Substring(0, 8)
    if (Test-Path -LiteralPath $Dll) { [IO.File]::Move($Dll, $aside) }
    try { [IO.File]::Move("$Dll.hevc_backup", $Dll) }
    catch { if (Test-Path -LiteralPath $aside) { [IO.File]::Move($aside, $Dll) }; throw }
    try { [IO.File]::Delete($aside) } catch { }      # still in use: harmless, removed by the next run
}

function Install-Dll([string]$Dll, [byte[]]$Data) {
    $new = "$Dll.hevc_new"; $backup = "$Dll.hevc_backup"; $folder = Split-Path $Dll -Parent
    $acl = Join-Path ([IO.Path]::GetTempPath()) ('hevc_acl_' + [guid]::NewGuid().ToString('N') + '.txt')
    $owner = Get-OwnerSid $Dll
    try {
        # Everything that can be prepared is done before Intel's file is touched.
        Invoke-Tool icacls @($Dll, '/save', $acl)
        [IO.File]::WriteAllBytes($new, $Data)
        Invoke-Tool icacls @($new, '/grant', "${AdminSid}:(F)")
        Invoke-Tool icacls @($new, '/setowner', $owner)
        [IO.File]::Move($Dll, $backup)
        try {
            [IO.File]::Move($new, $Dll)
            Invoke-Tool icacls @($folder, '/restore', $acl)      # same permissions as Intel's file, so sandboxed browsers can load it
        } catch { $err = $_; Restore-Dll $Dll; throw $err }
    } finally {
        foreach ($f in $new, $acl) { try { if (Test-Path -LiteralPath $f) { [IO.File]::Delete($f) } } catch { } }
    }
}

# ---------------------------------------------------------------- main
if ($Apply -and $Restore) { throw 'Use either -Apply or -Restore, not both.' }
if (($Apply -or $Restore) -and $OutDir) { throw '-OutDir is only for a check.' }
if (($Apply -or $Restore) -and -not (Test-Admin)) { throw 'Run PowerShell as Administrator.' }
if (-not $Path -and -not [Environment]::Is64BitProcess) { throw 'Use the normal 64-bit PowerShell, not the x86 one.' }

if ($Restore) {
    if ($Path) { $folders = @((Resolve-Path -LiteralPath $Path).ProviderPath) }
    else { $folders = @(Get-ChildItem -LiteralPath $Repo -Directory -Filter 'iigd_*' | ForEach-Object { $_.FullName }) }
    $count = 0
    foreach ($folder in $folders) {
        $todo = @($DllNames | ForEach-Object { Join-Path $folder $_ } | Where-Object { Test-Path -LiteralPath "$_.hevc_backup" })
        if ($todo.Count -eq 0) { continue }
        Use-DriverFolder $folder { foreach ($dll in $todo) { Restore-Dll $dll; Write-Host "Restored $dll" -ForegroundColor Green } }
        $count += $todo.Count
    }
    if ($count -eq 0) { Write-Host 'No backups found, nothing to restore.' -ForegroundColor Yellow }
    else { Write-Host "$count file(s) restored. Restart Windows." -ForegroundColor Green }
    return
}

if ($Path) { $folder = (Resolve-Path -LiteralPath $Path).ProviderPath } else { $folder = Get-ActiveDriverFolder }
Write-Host "Folder: $folder`n"

$jobs = @(); $problems = 0
foreach ($name in $DllNames) {
    $dll = Join-Path $folder $name
    if (-not (Test-Path -LiteralPath $dll)) { Write-Host "$name  not present, skipped" -ForegroundColor Gray; continue }
    try {
        $bytes = [IO.File]::ReadAllBytes($dll)
        $plan = Get-PatchPlan $bytes
    } catch {
        Write-Host "$name  NOT COMPATIBLE: $($_.Exception.Message)" -ForegroundColor Red
        $problems++; continue
    }
    foreach ($e in $plan) {
        if ($e.Done) { $state = 'already patched' } else { $state = 'needs patch' }
        Write-Host ('{0}  {1,-15}  0x{2:X}  {3}' -f $name, $e.Name, $e.Offset, $state)
    }
    $open = @($plan | Where-Object { -not $_.Done })
    if ($open.Count -eq 0) { continue }
    foreach ($e in $open) { [Array]::Copy($e.New, 0, $bytes, $e.Offset, $e.New.Length) }
    if (@((Get-PatchPlan $bytes) | Where-Object { -not $_.Done }).Count -ne 0) { throw "$name failed its self-check" }
    $jobs += [pscustomobject]@{ Name = $name; Dll = $dll; Data = $bytes }
}
Write-Host ''

if ($problems -gt 0) { Write-Host 'This driver differs from what the script knows. Nothing was changed.' -ForegroundColor Red; exit 1 }
if ($OutDir) {
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    foreach ($j in $jobs) { [IO.File]::WriteAllBytes((Join-Path (Resolve-Path -LiteralPath $OutDir).ProviderPath $j.Name), $j.Data) }
    Write-Host "Patched copies written to $OutDir. The driver was not changed."; return
}
if ($jobs.Count -eq 0) { Write-Host 'Nothing to patch.' -ForegroundColor Green; return }
if (-not $Apply) { Write-Host 'Compatible. Nothing was changed. Run again with -Apply to patch.' -ForegroundColor Green; return }

foreach ($j in $jobs) {
    if (Test-Path -LiteralPath "$($j.Dll).hevc_backup") { throw "A backup of $($j.Name) already exists. Run -Restore first." }
}
Use-DriverFolder $folder {
    $done = @()
    try {
        foreach ($j in $jobs) { Install-Dll $j.Dll $j.Data; $done += $j.Dll; Write-Host "Patched $($j.Name)" -ForegroundColor Green }
    } catch {
        $err = $_
        Write-Host 'Failed. Putting the original files back.' -ForegroundColor Red
        foreach ($d in $done) { Restore-Dll $d }
        throw $err
    }
}
foreach ($n in $DllNames) { foreach ($f in @(Get-SavedAcl $n)) { Remove-Item -LiteralPath $f -Force } }
Write-Host "`nDone. Restart Windows. To undo: .\patch_hevc.ps1 -Restore" -ForegroundColor Green
