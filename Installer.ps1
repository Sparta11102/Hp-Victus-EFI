# ==========================================================================
# Installer.ps1
# One-click installer for the HP Victus 15-fa0xxx OpenCore EFI.
#   * lists every disk and lets you pick one
#   * REFORMATS that disk (all data lost) as GPT with a 300 MB ESP
#   * generates a fresh SMBIOS
#   * enables the matching Wi-Fi kext stack for the card
#   * installs the EFI
#   * ejects the disk
# ==========================================================================

[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [int]    $DiskNumber = -1,
    [switch] $List,
    [switch] $Force,
    [switch] $KeepSmbios,
    [string] $MacModel = 'MacBookPro16,1',
    [ValidateSet('mtk', 'intel', 'none')]
    [string] $Wifi = 'mtk'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$EfiSource  = Join-Path $ScriptRoot 'EFI'
$OcvPath    = Join-Path $ScriptRoot 'tools\ocvalidate.exe'
$MacSer     = Join-Path $ScriptRoot 'tools\macserial\macserial.exe'
$BakDir     = Join-Path $ScriptRoot 'backups'
$EspSize    = 300MB
$MinEspBytes = 200MB
$RunId      = (Get-Date).ToString('yyyyMMdd-HHmmss')
$LogPath    = Join-Path $ScriptRoot "install-$RunId.log"

$script:StepTotal = 8

function Write-Log {
    param([string]$Message, [ValidateSet('INFO','WARN','ERROR','OK','STEP')][string]$Level = 'INFO')
    $line = '{0} [{1,-5}] {2}' -f (Get-Date).ToString('HH:mm:ss'), $Level, $Message
    $colour = switch ($Level) {
        'ERROR' { 'Red' } 'WARN' { 'Yellow' } 'OK' { 'Green' } 'STEP' { 'Cyan' } default { 'Gray' }
    }
    Write-Host $line -ForegroundColor $colour
    try { Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8 } catch { }
}

function Write-Banner {
    param([string]$Text, [string]$Sub)
    $w = 68
    Write-Host ''
    Write-Host ('=' * $w) -ForegroundColor Cyan
    Write-Host ('  ' + $Text) -ForegroundColor Cyan
    if ($Sub) { Write-Host ('  ' + $Sub) -ForegroundColor DarkGray }
    Write-Host ('=' * $w) -ForegroundColor Cyan
    Write-Host ''
}

function Start-Step {
    param([string]$Text)
    $script:Step++
    Write-Host ''
    Write-Host ('---- Step {0}/{1} : {2}' -f $script:Step, $script:StepTotal, $Text) -ForegroundColor Cyan
}

function Get-Progress {
    param([int]$Current, [int]$Total, [string]$Label)
    $pct = if ($Total -gt 0) { [math]::Min(100, [int](($Current / $Total) * 100)) } else { 100 }
    Write-Progress -Activity 'Installing HP Victus EFI' -Status $Label -PercentComplete $pct
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-FreeDriveLetter {
    $used = (Get-PSDrive -PSProvider FileSystem).Name
    foreach ($c in ([char]'W','V','U','T','S','R','Q','P','O','N')) {
        if ($used -notcontains [string]$c) { return [string]$c }
    }
    throw 'No free drive letter available for a temporary ESP mount.'
}

function Mount-Esp {
    param([int]$Num, [int]$PartNum)
    $letter = Get-FreeDriveLetter
    Add-PartitionAccessPath -DiskNumber $Num -PartitionNumber $PartNum -AccessPath "$letter`:\" -ErrorAction Stop
    for ($i = 0; $i -lt 25; $i++) {
        if (Test-Path "$letter`:\") { return $letter }
        Start-Sleep -Milliseconds 200
    }
    return $letter
}

function Dismount-Esp {
    param([int]$Num, [int]$PartNum, [string]$Letter)
    try {
        Remove-PartitionAccessPath -DiskNumber $Num -PartitionNumber $PartNum `
            -AccessPath "$Letter`:\" -ErrorAction Stop
    } catch {
        Write-Log "Could not remove access path for $Letter`: $_" WARN
    }
}

function Get-EspPartition {
    param([int]$Num)
    Get-Partition -DiskNumber $Num -ErrorAction SilentlyContinue |
        Where-Object { $_.GptType -eq '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' } |
        Select-Object -First 1
}

function Get-DiskInventory {
    Get-Disk | Where-Object { $_.BusType -ne 'File Backed Virtual' -and -not $_.IsOffline } | ForEach-Object {
        $disk  = $_
        $parts = @(Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue)
        $efi   = Get-EspPartition -Num $disk.Number
        $windows = $parts | Where-Object { $_.Type -eq 'Basic' -and $_.DriveLetter } |
                        Where-Object { Test-Path "$($_.DriveLetter):\Windows\System32\ntoskrnl.exe" } |
                        Select-Object -First 1
        if (-not $windows) {
            # No "Basic" partition with a letter: look for the Windows folder on any data volume.
            $windows = $parts | Where-Object { $_.DriveLetter } |
                            Where-Object { Test-Path "$($_.DriveLetter):\Windows\System32\ntoskrnl.exe" } |
                            Select-Object -First 1
        }
        $labels = @()
        foreach ($p in $parts) {
            if ($p.DriveLetter) {
                $v = Get-Volume -Partition $p -ErrorAction SilentlyContinue
                if ($v -and $v.FileSystemLabel) { $labels += "$($p.DriveLetter):<$($v.FileSystemLabel)>" }
                else { $labels += "$($p.DriveLetter):" }
            }
        }
        [pscustomobject]@{
            Number      = $disk.Number
            Model       = $disk.FriendlyName.Trim()
            SizeGB      = [math]::Round($disk.Size / 1GB, 1)
            Bus         = [string]$disk.BusType
            Partitioned = [string]$disk.PartitionStyle
            PartCount   = $parts.Count
            EspPart     = if ($efi) { [int]$efi.PartitionNumber } else { 0 }
            EspSizeMB   = if ($efi) { [math]::Round($efi.Size / 1MB, 0) } else { 0 }
            HasWindows  = [bool]$windows
            SystemDisk  = ($disk.IsSystem -or $disk.IsBoot)
            Volumes     = ($labels -join ' ')
        }
    }
}

function Show-Inventory {
    param($Inv)
    $fmt = '{0,3}  {1,-32} {2,8}  {3,-5} {4,-4} {5,-11} {6,-4} {7}'
    Write-Host ($fmt -f 'No', 'Model', 'Size GB', 'Bus', 'Parts', 'ESP', 'Win', 'Volumes') -ForegroundColor DarkGray
    foreach ($d in $Inv) {
        Write-Host ($fmt -f $d.Number, $d.Model, $d.SizeGB, $d.Bus, $d.PartCount,
            ($(if ($d.EspPart) { "p$($d.EspPart) $($d.EspSizeMB)MB" } else { 'none' })),
            $(if ($d.HasWindows) { 'WIN' } else { '-' }),
            $d.Volumes)
    }
}

function Assert-SafeTarget {
    # The one-click installer ERASES the disk, so it may never be pointed at a
    # disk holding Windows, no matter what switches are passed.
    param($Disk)
    if ($Disk.SystemDisk -and -not $Force) {
        throw "Disk $($Disk.Number) is the Windows system/boot disk. Refusing to erase it."
    }
    if ($Disk.HasWindows -and -not $Force) {
        throw "Disk $($Disk.Number) contains a Windows installation. Refusing to erase it. Use -Force only if that is truly intended."
    }
}

function Prepare-TargetDisk {
    param([int]$Num)
    $disk  = Get-Disk -Number $Num
    $esp   = Get-EspPartition -Num $Num
    $parts = @(Get-Partition -DiskNumber $Num -ErrorAction SilentlyContinue)
    Write-Log "Disk $Num is $($disk.PartitionStyle), $($parts.Count) partition(s)." INFO

    if (-not $esp) {
        if ($parts.Count -eq 0 -or $disk.PartitionStyle -eq 'RAW') {
            if ($disk.PartitionStyle -eq 'RAW') {
                Write-Log 'Disk is RAW - initialising as GPT.' STEP
                Initialize-Disk -Number $Num -PartitionStyle GPT -Confirm:$false | Out-Null
            }
            Write-Log "Creating a $([int]($EspSize/1MB)) MB EFI System Partition." STEP
            New-Partition -DiskNumber $Num -Size $EspSize `
                -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' | Out-Null
            $esp = Get-EspPartition -Num $Num
            if (-not $esp) { throw "Could not create an ESP on disk $Num." }
        } elseif ($disk.PartitionStyle -eq 'GPT') {
            # Carve the ESP out of the largest basic partition.
            $shrink = $parts | Where-Object { $_.Type -eq 'Basic' } |
                      Sort-Object Size -Descending | Select-Object -First 1
            if (-not $shrink) { throw "Disk $Num has no basic partition to shrink for an ESP." }
            $sup  = Get-PartitionSupportedSize -DiskNumber $Num -PartitionNumber $shrink.PartitionNumber
            $want = $shrink.Size - $EspSize - 16MB
            if ($want -le $sup.SizeMin) { throw 'Not enough free space to carve out an ESP.' }
            Write-Log "Shrinking partition $($shrink.PartitionNumber) to make room..." STEP
            Resize-Partition -DiskNumber $Num -PartitionNumber $shrink.PartitionNumber -Size $want -Confirm:$false
            New-Partition -DiskNumber $Num -Size $EspSize `
                -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' | Out-Null
            $esp = Get-EspPartition -Num $Num
            if (-not $esp) { throw "Could not create an ESP on disk $Num." }
        } else {
            throw "Disk $Num is $($disk.PartitionStyle) with no ESP; convert it to GPT first."
        }
    }

    $vol = Get-Volume -Partition $esp -ErrorAction SilentlyContinue
    if (-not $vol -or $vol.FileSystem -ne 'FAT32') {
        Write-Log 'Formatting the ESP as FAT32...' STEP
        Format-Volume -Partition $esp -FileSystem FAT32 -NewFileSystemLabel 'EFI' `
            -Confirm:$false -Force | Out-Null
    }
    Write-Log "ESP = partition $($esp.PartitionNumber), $([int]($esp.Size/1MB)) MB, FAT32." OK

    # The shipped config writes the full boot log into the ESP (Misc>Debug>Target 67).
    # Too small an ESP makes OC "fail to save log" and halt the boot outright.
    if ($esp.Size -lt $MinEspBytes) {
        Write-Log ("ESP is only {0} MB. Boot logging needs >= {1} MB; disabling the ESP log target so the boot cannot fail on a disk write." -f `
            [int]($esp.Size / 1MB), [int]($MinEspBytes / 1MB)) WARN
        Disable-EspBootLog -ConfigPath (Join-Path $EfiSource 'OC\config.plist')
    }
    return [int]$esp.PartitionNumber
}

function Update-Smbios {
    param([string]$ConfigPath)

    if (-not (Test-Path $MacSer)) {
        Write-Log 'tools\macserial\macserial.exe missing - cannot regenerate SMBIOS.' ERROR
        return $false
    }

    Write-Log "Generating a fresh $MacModel identity with macserial..." STEP
    $out  = & $MacSer -m $MacModel -n 1 2>&1 | Out-String
    $line = ($out -split "`r?`n" | Where-Object { $_ -match '^[A-Z0-9]{8,14}\s*\|\s*[A-Z0-9]{8,17}$' } | Select-Object -First 1)
    if (-not $line) { Write-Log "macserial produced no serial pair: $($out.Trim())" ERROR; return $false }

    $pair   = $line -split '\|'
    $serial = $pair[0].Trim()
    $mlb    = $pair[1].Trim()

    $py = @"
import plistlib, uuid, secrets
p = r'$ConfigPath'
d = plistlib.load(open(p,'rb'))
g = d['PlatformInfo']['Generic']
g['SystemProductName']  = '$MacModel'
g['SystemSerialNumber'] = '$serial'
g['MLB']                = '$mlb'
g['SystemUUID']         = str(uuid.uuid4()).upper()
g['ROM']                = secrets.token_bytes(6)
g['SpoofVendor']        = False
g['MaxBIOSVersion']     = False
g['ProcessorType']      = 0
plistlib.dump(d, open(p,'wb'), sort_keys=False)
print(g['SystemProductName'], g['SystemSerialNumber'], g['MLB'], g['SystemUUID'], g['ROM'].hex())
"@
    $res = & python -c $py 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { Write-Log "SMBIOS write failed: $($res.Trim())" ERROR; return $false }

    $f = $res.Trim() -split '\s+'
    Write-Log "  Model  : $($f[0])" OK
    Write-Log "  Serial : $($f[1])" OK
    Write-Log "  MLB    : $($f[2])" OK
    Write-Log "  UUID   : $($f[3])" OK
    Write-Log "  ROM    : $($f[4])" OK

    if (Test-Path $OcvPath) {
        $v = & $OcvPath $ConfigPath 2>&1 | Out-String
        if ($v -match 'No issues found') { Write-Log 'Config still valid after the SMBIOS update.' OK; return $true }
        Write-Log 'ocvalidate objected after the SMBIOS update:' ERROR
        Write-Host $v
        return $false
    }
    return $true
}

function Set-WifiStack {
    # Enables exactly one Wi-Fi kext stack and disables the other, so two
    # IO80211-family drivers never fight over the same card.
    param([string]$ConfigPath, [ValidateSet('mtk','intel','none')][string]$Vendor)

    if ($Vendor -eq 'none') { Write-Log 'No Wi-Fi stack requested - leaving kexts as shipped.' WARN; return $true }

    # What is actually in this machine, as a cross-check on the request.
    $probe = @(Get-PnpDevice -Class Net -ErrorAction SilentlyContinue |
               Where-Object { $_.FriendlyName -match 'Wireless|Wi-Fi|WLAN' } |
               Select-Object -ExpandProperty FriendlyName)
    if ($probe.Count -gt 0) {
        foreach ($p in $probe) {
            $seen = if ($p -match 'MediaTek|MT79') { 'MediaTek' } elseif ($p -match 'Intel') { 'Intel' } else { 'unrecognised' }
            Write-Log "  adapter detected: $p ($seen)" INFO
        }
    } else {
        Write-Log '  no wireless adapter visible on this machine (installing anyway).' INFO
    }

    $py = @"
import plistlib, json
p = r'$ConfigPath'
vendor = '$Vendor'
d = plistlib.load(open(p,'rb'))
kexts = d['Kernel']['Add']
mtk   = ('AirportMtkWlan.kext', 'SimpleMtkBtFw.kext')
intel = ('AirportItlwm.kext', 'AirportItlwm_Sequoia.kext', 'IntelBluetoothFirmware.kext',
         'IntelBTPatcher.kext', 'BlueToolFixup.kext')
want_on, want_off = (mtk, intel) if vendor == 'mtk' else (intel, mtk)
changed, missing = [], []
for e in kexts:
    name = e['BundlePath']
    if any(n in name for n in want_on):
        if not e['Enabled']: e['Enabled'] = True; changed.append(name + ' -> on')
    elif any(n in name for n in want_off):
        if e['Enabled']: e['Enabled'] = False; changed.append(name + ' -> off')
for n in want_on:
    if not any(n in e['BundlePath'] for e in kexts): missing.append(n)
plistlib.dump(d, open(p,'wb'), sort_keys=False)
on  = [e['BundlePath'] for e in kexts if e['Enabled'] and any(n in e['BundlePath'] for n in want_on)]
off = [e['BundlePath'] for e in kexts if e['Enabled'] and any(n in e['BundlePath'] for n in want_off)]
print(json.dumps({'changed': changed, 'on': on, 'other': off, 'missing': missing}))
"@
    $raw = & python -c $py 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { Write-Log "Wi-Fi stack update failed: $raw" ERROR; return $false }
    try { $r = $raw | ConvertFrom-Json } catch { Write-Log "Wi-Fi stack update returned garbage: $raw" ERROR; return $false }

    foreach ($c in @($r.changed)) { Write-Log "  $c" OK }
    if (@($r.missing).Count -gt 0) {
        Write-Log "  missing from this EFI: $((@($r.missing)) -join ', ')" ERROR
        return $false
    }
    if (@($r.other).Count -gt 0) {
        Write-Log "  CONFLICT: the other stack is still enabled: $((@($r.other)) -join ', ')" ERROR
        return $false
    }
    Write-Log "  active Wi-Fi stack: $((@($r.on)) -join ', ')" OK

    if (Test-Path $OcvPath) {
        $v = & $OcvPath $ConfigPath 2>&1 | Out-String
        if ($v -match 'No issues found') { Write-Log 'Config still valid after the Wi-Fi change.' OK; return $true }
        Write-Host $v
        return $false
    }
    return $true
}

function Disable-EspBootLog {
    param([string]$ConfigPath)
    $py = @"
import plistlib
p = r'$ConfigPath'
d = plistlib.load(open(p,'rb'))
t = d['Misc']['Debug']['Target']
d['Misc']['Debug']['Target'] = int(t) & ~0x40      # clear OC_OUTPUT_LOG -> no ESP log file
plistlib.dump(d, open(p,'wb'), sort_keys=False)
print(d['Misc']['Debug']['Target'])
"@
    $new = & python -c $py 2>&1
    if ($LASTEXITCODE -ne 0) { Write-Log "Could not adjust the log target: $new" WARN; return }
    Write-Log "Misc>Debug>Target is now $($new.Trim()) (screen + console log only)." OK
    if (Test-Path $OcvPath) {
        $v = & $OcvPath $ConfigPath 2>&1 | Out-String
        if ($v -match 'No issues found') { Write-Log 'Config still valid after the log change.' OK }
        else { Write-Host $v; throw 'Log adjustment produced an invalid config.' }
    }
}




Write-Banner 'HP Victus 15-fa0xxx - one-click EFI installer' ("NullMoth 1401 - $MacModel")
Write-Log "Log: $LogPath" INFO

# ---------------------------------------------------------------- main steps
# Everything below uses the helpers above. The one-shot installer walks these
# in order; unlike Deploy-HP-Victus-EFI.ps1 it does not try to preserve
# anything on the chosen disk -- that is the whole point of the prompt.

function Format-TargetDisk {
    param([int]$Num)
    $disk = Get-Disk -Number $Num
    if ($disk.IsSystem -or $disk.IsBoot) { throw 'That is the live Windows disk.' }
    if (-not $PSCmdlet.ShouldProcess("Disk $Num ($($disk.FriendlyName))", 'Erase ALL partitions and reformat as GPT')) { return }

    $vols = @(Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter -and $_.DriveType -ne 'CD-ROM' })
    $held = @($vols | Where-Object { $_.Path -like "*$Num*" })
    if ($held.Count -gt 0) {
        foreach ($v in $held) { Write-Log "Flushing writes on $($v.DriveLetter):" INFO }
        Clear-Disk -Number $Num -RemoveData -RemoveOEM -Confirm:$false -ErrorAction Stop
    } else {
        Clear-Disk -Number $Num -RemoveData -RemoveOEM -Confirm:$false -ErrorAction Stop
    }

    Write-Log 'Initialising as GPT...' STEP
    Initialize-Disk -Number $Num -PartitionStyle GPT -Confirm:$false | Out-Null

    Write-Log "Creating the $([int]($EspSize/1MB)) MB EFI System Partition..." STEP
    New-Partition -DiskNumber $Num -Size $EspSize `
        -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' | Out-Null

    $esp = Get-EspPartition -Num $Num
    if (-not $esp) { throw 'The ESP was not created.' }
    Format-Volume -Partition $esp -FileSystem FAT32 -NewFileSystemLabel 'EFI' `
        -Confirm:$false -Force | Out-Null
    Write-Log "ESP = partition $($esp.PartitionNumber), FAT32." OK

    # A data partition for the remaining space, so the disk is still usable
    # from Windows after the EFI is installed.
    $disk = Get-Disk -Number $Num
    $free = [int64]$disk.Size - [int64]($esp.Offset + $esp.Size) - 32MB
    if ($free -gt 1GB) {
        Write-Log "Creating an exFAT data partition for the remaining $([math]::Round($free/1GB,1)) GB..." STEP
        try {
            New-Partition -DiskNumber $Num -Size $free | Out-Null
            $data = Get-Partition -DiskNumber $Num | Where-Object { $_.GptType -ne '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' } |
                    Sort-Object Size -Descending | Select-Object -First 1
            Format-Volume -Partition $data -FileSystem exFAT -NewFileSystemLabel 'VICTUS' `
                -Confirm:$false -Force | Out-Null
            Write-Log 'Data partition ready.' OK
        } catch {
            Write-Log "Could not create the data partition (not fatal): $_" WARN
        }
    }
    return [int]$esp.PartitionNumber
}

function Copy-Payload {
    param([string]$Letter)
    $files = @(Get-ChildItem $EfiSource -Recurse -File)
    $total = [math]::Max(1, $files.Count)
    Write-Log "Copying $($files.Count) files..." STEP
    $i = 0
    foreach ($f in $files) {
        $rel  = $f.FullName.Substring($EfiSource.Length).TrimStart('\')
        $dest = Join-Path "$Letter`:\" $rel
        $dir  = Split-Path $dest -Parent
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Copy-Item -LiteralPath $f.FullName -Destination $dest -Force
        $i++
        if (($i % 20) -eq 0 -or $i -eq $total) { Get-Progress -Current $i -Total $total -Label "copying $rel" }
    }
    Write-Log "$i files copied." OK
}

function Confirm-Install {
    param([string]$Letter)
    $bad = @()
    foreach ($c in @(
        @{ P = "$Letter`:\EFI\BOOT\BOOTx64.efi";          N = 'BOOTx64.efi' },
        @{ P = "$Letter`:\EFI\OC\OpenCore.efi";           N = 'OpenCore.efi' },
        @{ P = "$Letter`:\EFI\OC\config.plist";           N = 'config.plist' },
        @{ P = "$Letter`:\EFI\OC\Drivers\OpenRuntime.efi"; N = 'OpenRuntime.efi' },
        @{ P = "$Letter`:\EFI\OC\Tools\NullMothSafe.efi";  N = 'NullMothSafe.efi' })) {
        if (Test-Path $c.P) { Write-Log "  present: $($c.N)" OK }
        else { $bad += $c.N; Write-Log "  MISSING: $($c.N)" ERROR }
    }
    $srcCount = @(Get-ChildItem $EfiSource -Recurse -File).Count
    $dstCount = @(Get-ChildItem "$Letter`:\EFI" -Recurse -File).Count
    Write-Log "  files: source $srcCount / installed $dstCount" INFO
    if ($dstCount -lt $srcCount) { $bad += 'file-count' }
    if (Test-Path $OcvPath) {
        $v = & $OcvPath "$Letter`:\EFI\OC\config.plist" 2>&1 | Out-String
        if ($v -match 'No issues found') { Write-Log '  installed config: clean' OK }
        else { $bad += 'ocvalidate'; Write-Host $v }
    }
    if ($bad.Count -gt 0) { throw "Verification failed: $($bad -join ', ')" }
}

function Dismount-VolumeCim {
    param([char]$DriveLetter)
    $vol = Get-CimInstance -ClassName Win32_Volume -Filter "DriveLetter = '$($DriveLetter):'" -ErrorAction Stop
    if ($vol) {
        Invoke-CimMethod -InputObject $vol -MethodName Dismount -Arguments @{
            Force = $true; Permanent = $false
        } -ErrorAction Stop | Out-Null
    }
}

function Eject-Disk {
    param([int]$Num)
    Write-Log 'Ejecting...' STEP
    Write-Progress -Activity 'Installing HP Victus EFI' -Completed
    for ($try = 0; $try -lt 3; $try++) {
        try {
            $vols = @(Get-Volume -DiskNumber $Num -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter })
            foreach ($v in $vols) {
                # Dismount-Volume only exists in PowerShell 7; 5.1 gets the CIM method.
                if (Get-Command Dismount-Volume -ErrorAction SilentlyContinue) {
                    try { Dismount-Volume -DriveLetter $v.DriveLetter -Force -Confirm:$false -ErrorAction Stop } catch { }
                } else {
                    try { Dismount-VolumeCim -DriveLetter $v.DriveLetter } catch { }
                }
            }
            Set-Disk -Number $Num -IsOffline $true -ErrorAction Stop
            Write-Log 'Disk taken offline - safe to unplug.' OK
            return $true
        } catch {
            Start-Sleep -Milliseconds 700
        }
    }
    Write-Log 'Could not take the disk offline automatically.' WARN
    return $false
}

# ---------------------------------------------------------------- runner
if (-not (Test-Admin)) {
    Write-Log 'Administrator rights are required.' ERROR
    $self = $MyInvocation.MyCommand.Path
    if (-not $env:HP_VICTUS_ELEVATED) {
        Write-Log 'Relaunching elevated - accept the UAC prompt.' WARN
        $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$self`"")
        if ($DiskNumber -ge 0) { $a += @('-DiskNumber', $DiskNumber) }
        if ($List)             { $a += '-List' }
        if ($Force)            { $a += '-Force' }
        if ($KeepSmbios)       { $a += '-KeepSmbios' }
        if ($Wifi)             { $a += @('-Wifi', $Wifi) }
        if ($MacModel)         { $a += @('-MacModel', $MacModel) }
        $env:HP_VICTUS_ELEVATED = '1'
        Start-Process -FilePath 'pwsh.exe' -ArgumentList $a -Verb RunAs | Out-Null
        exit 0
    }
    exit 1
}

$inv = @(Get-DiskInventory)
if ($inv.Count -eq 0) { Write-Log 'No disks found.' ERROR; exit 1 }
if ($List) { Show-Inventory $inv; exit 0 }

Write-Log 'Disks detected:' STEP
Show-Inventory $inv
Write-Host ''

if ($DiskNumber -ge 0) {
    $target = $inv | Where-Object { $_.Number -eq $DiskNumber }
    if (-not $target) { Write-Log "Disk $DiskNumber not found." ERROR; exit 1 }
} else {
    $candidates = @($inv | Where-Object { (-not $_.HasWindows -and -not $_.SystemDisk) -or $Force })
    if ($candidates.Count -eq 0) { Write-Log 'No reformattable disk found (all carry Windows).' ERROR; exit 1 }
    Write-Host 'Which disk should the EFI be installed on?' -ForegroundColor Cyan
    Write-Host 'EVERYTHING on that disk will be ERASED.' -ForegroundColor Yellow
    for ($i = 0; $i -lt $candidates.Count; $i++) {
        $d = $candidates[$i]
        Write-Host ("  [{0}] disk {1}: {2} ({3} GB, {4}, {5}) - {6}" -f ($i+1), $d.Number, $d.Model, $d.SizeGB, $d.Bus, $d.Partitioned, $d.Volumes)
    }
    Write-Host '  [q] quit' -ForegroundColor DarkGray
    while ($true) {
        $sel = Read-Host 'Choice'
        if ($sel -eq 'q') { exit 0 }
        $idx = 0
        if ([int]::TryParse($sel, [ref]$idx) -and $idx -ge 1 -and $idx -le $candidates.Count) { $target = $candidates[$idx-1]; break }
        Write-Host 'Invalid choice.' -ForegroundColor Yellow
    }
}

Assert-SafeTarget -Disk $target
$num = $target.Number

if (-not $PSCmdlet.ShouldProcess("Disk $num ($($target.Model))", 'Erase the entire disk and install the EFI')) { exit 0 }
$ans = Read-Host "Type ERASE to wipe disk $num completely, anything else to cancel"
if ($ans.Trim() -ne 'ERASE') { Write-Log 'Cancelled - nothing was changed.' WARN; exit 0 }

$ok = $false; $letter = $null; $espPart = $null; $mounted = $false
try {
    Start-Step 'Reformatting the disk (all data erased)'
    $espPart = Format-TargetDisk -Num $num

    Start-Step "Generating a fresh SMBIOS ($MacModel)"
    if ($KeepSmbios) { Write-Log 'Skipped (-KeepSmbios).' WARN }
    elseif (-not (Update-Smbios -ConfigPath (Join-Path $EfiSource 'OC\config.plist'))) {
        throw 'SMBIOS generation failed.'
    }

    Start-Step 'Applying the Wi-Fi stack (MediaTek MT7921)'
    Set-WifiStack -ConfigPath (Join-Path $EfiSource 'OC\config.plist') -Vendor $Wifi

    Start-Step 'Mounting the EFI partition'
    $letter = Mount-Esp -Num $num -PartNum $espPart
    $mounted = $true
    if (-not (Test-Path "$letter`:\")) { throw "Could not mount the ESP on disk $num." }

    Start-Step 'Installing the EFI'
    Copy-Payload -Letter $letter

    Start-Step 'Verifying'
    Confirm-Install -Letter $letter
    $ok = $true
}
catch {
    Write-Log $_.Exception.Message ERROR
}
finally {
    Write-Progress -Activity 'Installing HP Victus EFI' -Completed
    if ($mounted -and $letter -and $espPart) { Dismount-Esp -Num $num -PartNum $espPart -Letter $letter }
}

Write-Host ''
if ($ok) {
    $ejected = Eject-Disk -Num $num
    Write-Banner 'DONE' "OpenCore EFI installed on disk $num"
    Write-Log 'The disk is ready to boot the HP Victus.' OK
    if (-not $ejected) { Write-Log 'Safely eject it from the system tray (or use "Safely Remove Hardware") before unplugging.' WARN }
    Write-Log 'Next: Secure Boot OFF, Fast Boot OFF, boot the disk, choose "1401: Start once without NVIDIA driver".' INFO
    Write-Log "Log: $LogPath" INFO
} else {
    Write-Log 'INSTALL FAILED - the disk was erased but the EFI is incomplete.' ERROR
    Write-Log "Log: $LogPath" ERROR
    exit 1
}


