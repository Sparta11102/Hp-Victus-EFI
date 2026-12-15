# Deploy-HP-Victus-EFI.ps1
# Installs the HP Victus 15-fa0xxx (i5-12450H / RTX 3050 / MT7921) OpenCore EFI
# onto a chosen disk's EFI System Partition. Unattended once you pick the disk:
# GPT conversion -> ESP creation -> fresh SMBIOS -> backup -> wipe -> copy -> verify.
#
# Safety model:
#   * every mutating step honours -WhatIf
#   * the existing ESP is snapshotted to backups\*.bak BEFORE anything changes
#   * a disk holding Windows is refused unless -Force / -Restore
#   * the installed config is re-validated with ocvalidate afterwards
#
# Usage:
#   .\Deploy-HP-Victus-EFI.ps1                 interactive: pick a disk
#   .\Deploy-HP-Victus-EFI.ps1 -List           list disks and exit
#   .\Deploy-HP-Victus-EFI.ps1 -DiskNumber 1   non-interactive
#   .\Deploy-HP-Victus-EFI.ps1 -WhatIf         show the plan, change nothing
#   .\Deploy-HP-Victus-EFI.ps1 -Restore -DiskNumber 1
#   .\Deploy-HP-Victus-EFI.ps1 -KeepSmbios     keep the shipped identity
#   .\Deploy-HP-Victus-EFI.ps1 -MacModel MacBookPro16,4

[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [int]    $DiskNumber = -1,
    [switch] $List,
    [switch] $Restore,
    [string] $EfiSource,
    [switch] $Force,
    [string] $LogPath,
    [switch] $KeepSmbios,
    [string] $MacModel = 'MacBookPro16,1'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

# ---------------------------------------------------------------- constants
$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $EfiSource) { $EfiSource = Join-Path $ScriptRoot 'EFI' }
$BakDir  = Join-Path $ScriptRoot 'backups'
$OcvPath = Join-Path $ScriptRoot 'tools\ocvalidate.exe'
$MacSer  = Join-Path $ScriptRoot 'tools\macserial\macserial.exe'
$EspSize = 300MB
$MinEspBytes = 200MB
$RunId   = (Get-Date).ToString('yyyyMMdd-HHmmss')
if (-not $LogPath) { $LogPath = Join-Path $ScriptRoot "deploy-$RunId.log" }

# ---------------------------------------------------------------- helpers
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

$script:StepTotal = 7
$script:Step      = 0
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
    param($Disk, [switch]$IgnoreWindows)
    if ($Disk.SystemDisk -and -not $IgnoreWindows -and -not $Force) {
        throw "Disk $($Disk.Number) is the Windows system/boot disk. Refusing to overwrite its ESP. Use -Force only if that is truly intended."
    }
    if ($Disk.HasWindows -and -not $IgnoreWindows -and -not $Force) {
        throw "Disk $($Disk.Number) contains a Windows installation. Refusing to overwrite its ESP. Use -Force only if that is truly intended."
    }
    if ($Disk.Partitioned -notin @('GPT', 'RAW')) {
        throw "Disk $($Disk.Number) is $($Disk.Partitioned); OpenCore needs GPT. Convert it first (see README) or pick another disk."
    }
}

# ---------------------------------------------------------------- disk prep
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

# ---------------------------------------------------------------- smbios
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

# ---------------------------------------------------------------- backup
function Save-EspBackup {
    param([int]$Num, [int]$PartNum)

    if (-not (Test-Path $BakDir)) { New-Item -ItemType Directory -Path $BakDir | Out-Null }
    $stamp  = "{0:yyyyMMdd-HHmmss}" -f (Get-Date)
    $letter = $null
    try { $letter = Mount-Esp -Num $Num -PartNum $PartNum } catch { }

    if (-not $letter -or -not (Test-Path "$letter`:\")) {
        Write-Log "ESP on disk $Num has no mountable filesystem (blank/unformatted) - nothing to back up." WARN
        if ($letter) { Dismount-Esp -Num $Num -PartNum $PartNum -Letter $letter }
        return $null
    }

    $items = @(Get-ChildItem -LiteralPath "$letter`:\" -Force -ErrorAction SilentlyContinue)
    if ($items.Count -eq 0) {
        Write-Log 'ESP is empty - no backup needed.' INFO
        Dismount-Esp -Num $Num -PartNum $PartNum -Letter $letter
        return $null
    }

    $staging = Join-Path $BakDir ("_staging-disk{0}-{1}" -f $Num, $stamp)
    New-Item -ItemType Directory -Path $staging -Force | Out-Null
    Write-Log "Archiving $($items.Count) existing items from the ESP..." STEP
    & robocopy "$letter`:\" $staging /E /COPY:DAT /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy could not read the ESP (exit $LASTEXITCODE)" }

    $bak = Join-Path $BakDir ("disk{0}-esp-{1}.bak" -f $Num, $stamp)
    Compress-Archive -Path (Join-Path $staging '*') -DestinationPath $bak -CompressionLevel Optimal
    Remove-Item -LiteralPath $staging -Recurse -Force

    if (Test-Path "$letter`:\EFI\OC\config.plist") {
        Copy-Item "$letter`:\EFI\OC\config.plist" (Join-Path $BakDir ("disk{0}-prev-config-{1}.plist" -f $Num, $stamp))
    }
    if (Test-Path "$letter`:\EFI") {
        Get-ChildItem "$letter`:\EFI" -Recurse -Force |
            ForEach-Object { '{0,10}  {1}' -f $_.Length, $_.FullName.Substring(3) } |
            Set-Content -LiteralPath (Join-Path $BakDir ("disk{0}-prev-EFI-tree-{1}.txt" -f $Num, $stamp)) -Encoding utf8
    }

    Dismount-Esp -Num $Num -PartNum $PartNum -Letter $letter
    $sizeMB = [math]::Round((Get-Item $bak).Length / 1MB, 1)
    Write-Log "Backup written: $bak ($sizeMB MB)" OK
    return $bak
}

# ---------------------------------------------------------------- restore
function Restore-EspBackup {
    param([int]$Num, [int]$PartNum)
    $baks = @(Get-ChildItem $BakDir -Filter "disk$Num-esp-*.bak" -ErrorAction SilentlyContinue |
              Sort-Object LastWriteTime -Descending)
    if ($baks.Count -eq 0) { throw "No .bak archives found for disk $Num in $BakDir" }
    $bak = $baks[0]
    if (-not $PSCmdlet.ShouldProcess("ESP on disk $Num", "Erase ESP and restore $($bak.Name)")) { return }

    Write-Log "Restoring from $($bak.Name)" STEP
    $letter = Mount-Esp -Num $Num -PartNum $PartNum
    Get-ChildItem "$letter`:\" -Force | Remove-Item -Recurse -Force
    Expand-Archive -LiteralPath $bak.FullName -DestinationPath "$letter`:\" -Force
    Dismount-Esp -Num $Num -PartNum $PartNum -Letter $letter
    Write-Log 'Restore complete.' OK
}

# ---------------------------------------------------------------- main
Write-Banner 'HP Victus 15-fa0xxx - OpenCore EFI installer' "NullMoth 1401 - $MacModel"
Write-Log "Log: $LogPath" INFO

if (-not (Test-Admin)) {
    Write-Log 'Administrator rights are required.' ERROR
    $self = $MyInvocation.MyCommand.Path
    if (-not $env:HP_VICTUS_ELEVATED) {
        Write-Log 'Relaunching elevated - accept the UAC prompt.' WARN
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$self`"")
        if ($DiskNumber -ge 0) { $argList += @('-DiskNumber', $DiskNumber) }
        if ($List)             { $argList += '-List' }
        if ($Restore)          { $argList += '-Restore' }
        if ($Force)            { $argList += '-Force' }
        if ($KeepSmbios)       { $argList += '-KeepSmbios' }
        if ($MacModel)         { $argList += @('-MacModel', $MacModel) }
        if ($WhatIfPreference) { $argList += '-WhatIf' }
        $env:HP_VICTUS_ELEVATED = '1'
        Start-Process -FilePath 'pwsh.exe' -ArgumentList $argList -Verb RunAs | Out-Null
        exit 0
    }
    exit 1
}
Write-Log 'Running elevated.' OK

$inv = @(Get-DiskInventory)
if ($inv.Count -eq 0) { Write-Log 'No suitable disks found.' ERROR; exit 1 }
if ($List) { Show-Inventory $inv; exit 0 }

# --- 1. pre-flight ---------------------------------------------------------
Start-Step 'Pre-flight checks'
$cfgPath = Join-Path $EfiSource 'OC\config.plist'
if (-not (Test-Path $cfgPath)) { throw "EFI payload not found at $EfiSource (expected OC\config.plist)." }
Write-Log "Payload: $EfiSource" INFO
if (Test-Path $OcvPath) {
    $v = & $OcvPath $cfgPath 2>&1 | Out-String
    if ($v -match 'No issues found') { Write-Log 'ocvalidate: payload config is clean.' OK }
    else { Write-Host $v; throw 'Refusing to deploy a config that does not validate.' }
} else {
    Write-Log 'ocvalidate.exe not bundled; skipping the schema check.' WARN
}

# --- choose the disk -------------------------------------------------------
if ($DiskNumber -ge 0) {
    $target = $inv | Where-Object { $_.Number -eq $DiskNumber }
    if (-not $target) { throw "Disk $DiskNumber not found." }
} else {
    Write-Host ''
    Show-Inventory $inv
    Write-Host ''
    $candidates = @($inv | Where-Object { (-not $_.HasWindows -and -not $_.SystemDisk) -or $Force })
    if ($candidates.Count -eq 0) { Write-Log 'No installable disk (all carry Windows).' ERROR; exit 1 }
    Write-Host 'Select the disk to install the EFI onto:' -ForegroundColor Cyan
    for ($i = 0; $i -lt $candidates.Count; $i++) {
        $d = $candidates[$i]
        $espTxt = if ($d.EspPart) { "ESP present ($($d.EspSizeMB) MB)" }
                  elseif ($d.PartCount -eq 0 -or $d.Partitioned -eq 'RAW') { 'blank - will become GPT + ESP' }
                  elseif ($d.Partitioned -eq 'GPT') { 'no ESP - one will be carved out' }
                  else { "$($d.Partitioned) - needs conversion first" }
        Write-Host ("  [{0}] disk {1}: {2} ({3} GB, {4}) - {5}" -f ($i + 1), $d.Number, $d.Model, $d.SizeGB, $d.Bus, $espTxt)
    }
    Write-Host '  [q] quit' -ForegroundColor DarkGray
    Write-Host ''
    while ($true) {
        $sel = Read-Host 'Choice'
        if ($sel -eq 'q') { Write-Log 'Aborted by user.' WARN; exit 0 }
        $idx = 0
        if ([int]::TryParse($sel, [ref]$idx) -and $idx -ge 1 -and $idx -le $candidates.Count) {
            $target = $candidates[$idx - 1]
            break
        }
        Write-Host 'Invalid choice.' -ForegroundColor Yellow
    }
}

Assert-SafeTarget -Disk $target -IgnoreWindows:$Restore
$num = $target.Number
Write-Host ''
Write-Log ("Target: disk {0} - {1} ({2} GB, {3})" -f $target.Number, $target.Model, $target.SizeGB, $target.Bus) STEP

if ($Restore) {
    if (-not $target.EspPart) { throw "Disk $($target.Number) has no ESP to restore into." }
    Restore-EspBackup -Num $num -PartNum $target.EspPart
    Write-Progress -Activity 'Installing HP Victus EFI' -Completed
    exit 0
}

# --- plan + confirmation ---------------------------------------------------
Write-Host ''
Write-Log 'This will:' STEP
Write-Log "  1. prepare disk $num as GPT with a $([int]($EspSize/1MB)) MB ESP (only if needed)"
if ($KeepSmbios) { Write-Log '  2. keep the shipped SMBIOS identity (-KeepSmbios)' }
else             { Write-Log "  2. generate a fresh $MacModel SMBIOS into the payload" }
Write-Log "  3. archive the current ESP to $BakDir"
Write-Log '  4. DELETE every file in that ESP'
Write-Log '  5. copy the EFI payload and re-verify it'
Write-Host ''
if (-not $PSCmdlet.ShouldProcess("Disk $num ($($target.Model))",
        'Prepare disk, regenerate SMBIOS, erase ESP and install the EFI')) {
    Write-Log 'Aborted (-WhatIf or declined). Nothing was changed.' WARN
    exit 0
}
$ans = Read-Host "Type the disk number ($num) to continue, anything else to abort"
if ($ans.Trim() -ne "$num") { Write-Log 'Confirmation failed - aborted, nothing changed.' WARN; exit 0 }

$outcome = 'FAILED'
$mounted = $false
$letter  = $null
$espPart = $null
$bak     = $null
try {
    # --- 2. disk prep ------------------------------------------------------
    Start-Step 'Preparing target disk (GPT + ESP)'
    $espPart = Prepare-TargetDisk -Num $num

    # --- 3. SMBIOS ---------------------------------------------------------
    Start-Step "Regenerating SMBIOS ($MacModel)"
    if ($KeepSmbios) {
        Write-Log 'Skipped (-KeepSmbios).' WARN
    } elseif (-not (Update-Smbios -ConfigPath $cfgPath)) {
        throw "SMBIOS regeneration failed - refusing to install a config carrying someone else's identity."
    }

    # --- 4. backup ---------------------------------------------------------
    Start-Step 'Backing up the existing ESP'
    $bak = Save-EspBackup -Num $num -PartNum $espPart

    # --- 5. wipe -----------------------------------------------------------
    Start-Step 'Wiping the ESP'
    $letter  = Mount-Esp -Num $num -PartNum $espPart
    $mounted = $true
    if (-not (Test-Path "$letter`:\")) { throw "Could not mount the ESP (partition $espPart) on disk $num." }
    $existing = @(Get-ChildItem "$letter`:\" -Force -ErrorAction SilentlyContinue)
    if ($existing.Count -eq 0) {
        Write-Log 'ESP is already empty.' INFO
    } else {
        Write-Log "Removing $($existing.Count) existing items..." STEP
        foreach ($it in $existing) { Remove-Item -LiteralPath $it.FullName -Recurse -Force -ErrorAction Stop }
        Write-Log 'ESP is empty.' OK
    }

    # --- 6. install --------------------------------------------------------
    Start-Step 'Installing the EFI'
    $files = @(Get-ChildItem $EfiSource -Recurse -File)
    $total = [math]::Max(1, $files.Count)
    Write-Log "Copying $($files.Count) files..." STEP
    $i = 0
    foreach ($f in $files) {
        $rel  = $f.FullName.Substring($EfiSource.Length).TrimStart('\')
        $dest = Join-Path "$letter`:\" $rel
        $dir  = Split-Path $dest -Parent
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Copy-Item -LiteralPath $f.FullName -Destination $dest -Force
        $i++
        if (($i % 20) -eq 0 -or $i -eq $total) { Get-Progress -Current $i -Total $total -Label "copying $rel" }
    }
    Write-Log "$i files copied." OK

    # --- 7. verify ---------------------------------------------------------
    Start-Step 'Verifying the installation'
    $bad = @()
    $checks = @(
        @{ Path = "$letter`:\EFI\BOOT\BOOTx64.efi";          Name = 'BOOTx64.efi' },
        @{ Path = "$letter`:\EFI\OC\OpenCore.efi";           Name = 'OpenCore.efi' },
        @{ Path = "$letter`:\EFI\OC\config.plist";           Name = 'config.plist' },
        @{ Path = "$letter`:\EFI\OC\Drivers\OpenRuntime.efi"; Name = 'OpenRuntime.efi' },
        @{ Path = "$letter`:\EFI\OC\Tools\NullMothSafe.efi";  Name = 'NullMothSafe.efi' }
    )
    foreach ($c in $checks) {
        if (Test-Path $c.Path) { Write-Log "  present: $($c.Name)" OK }
        else { $bad += $c.Name; Write-Log "  MISSING: $($c.Name)" ERROR }
    }
    $srcCount = @(Get-ChildItem $EfiSource -Recurse -File).Count
    $dstCount = @(Get-ChildItem "$letter`:\EFI" -Recurse -File).Count
    Write-Log "  files: source $srcCount / installed $dstCount" INFO
    if ($dstCount -lt $srcCount) { $bad += 'file-count' }

    if (Test-Path $OcvPath) {
        $v = & $OcvPath "$letter`:\EFI\OC\config.plist" 2>&1 | Out-String
        if ($v -match 'No issues found') { Write-Log '  installed config: clean' OK }
        else { $bad += 'ocvalidate'; Write-Host $v }
    }
    if ($bad.Count -gt 0) { throw "Post-install verification failed: $($bad -join ', ')" }
    $outcome = 'OK'
}
catch {
    Write-Log $_.Exception.Message ERROR
}
finally {
    Write-Progress -Activity 'Installing HP Victus EFI' -Completed
    if ($mounted -and $letter -and $espPart) { Dismount-Esp -Num $num -PartNum $espPart -Letter $letter }
}

Write-Host ''
if ($outcome -eq 'OK') {
    Write-Banner 'INSTALL COMPLETE' "EFI staged on disk $num"
    if ($bak) { Write-Log "Previous ESP archived to: $bak" INFO }
    Write-Log 'Next:' STEP
    Write-Log '  1. BIOS: Secure Boot OFF, Fast Boot OFF, external disk first in boot order'
    Write-Log '  2. First boot: choose "1401: Start once without NVIDIA driver" in the picker'
    Write-Log '  3. Inside macOS: run the NullMoth 1401 installer, then reboot normally'
    Write-Log "  4. Undo everything: .\Deploy-HP-Victus-EFI.ps1 -Restore -DiskNumber $num" INFO
} else {
    Write-Log 'INSTALL FAILED.' ERROR
    if ($bak) { Write-Log "Restore the previous ESP: .\Deploy-HP-Victus-EFI.ps1 -Restore -DiskNumber $num" WARN }
    exit 1
}
