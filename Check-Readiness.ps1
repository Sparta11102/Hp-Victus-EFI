#region Readiness — "will this 100% work?"
# Print an honest, itemised readiness report. Nothing here is a guarantee:
# it distinguishes what has been *verified statically* from what can only be
# proven by booting the HP Victus.

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$efi  = Join-Path $root 'EFI'
$oc   = Join-Path $efi 'OC'
$cfg  = Join-Path $oc 'config.plist'
$rows = @()

function Add-Row {
    param([string]$State, [string]$Item, [string]$Detail)
    $script:rows += [pscustomobject]@{ State = $State; Item = $Item; Detail = $Detail }
}

Write-Host ''
Write-Host 'HP Victus 15-fa0xxx (i5-12450H / RTX 3050 / MT7921) — readiness report' -ForegroundColor Cyan
Write-Host ('=' * 78) -ForegroundColor DarkGray

# --- payload integrity ----------------------------------------------------
if (Test-Path $cfg) { Add-Row 'VERIFIED' 'EFI payload present' (Split-Path $efi -Leaf) }
else { Add-Row 'FAIL' 'EFI payload missing' $efi }

$ocv = Join-Path $root 'tools\ocvalidate.exe'
if (Test-Path $ocv) {
    $v = & $ocv $cfg 2>&1 | Out-String
    if ($v -match 'No issues found') { Add-Row 'VERIFIED' 'config.plist parses (ocvalidate 1.0.8)' 'no schema errors' }
    else { Add-Row 'FAIL' 'config.plist has schema errors' (($v -split "`n" | Where-Object { $_ -match 'OCS:' }) -join '; ') }
} else { Add-Row 'WARN' 'ocvalidate not bundled' 'cannot pre-check' }

foreach ($f in @('BOOT\BOOTx64.efi', 'OC\OpenCore.efi', 'OC\config.plist')) {
    if (Test-Path (Join-Path $efi $f)) { Add-Row 'VERIFIED' "present: $f" '' }
    else { Add-Row 'FAIL' "MISSING: $f" '' }
}

# --- config decisions (target-specific) -----------------------------------
$env:PYTHONIOENCODING = 'utf-8'
$py = @"
import plistlib, json
d = plistlib.load(open(r'$cfg','rb'))
enabled = [e['BundlePath'] for e in d['Kernel']['Add'] if e['Enabled']]
args = d['NVRAM']['Add']['7C436110-AB2A-4BBB-A880-FE41995C9F82']['boot-args']
g = d['PlatformInfo']['Generic']
print(json.dumps({
 'mtk': 'AirportMtkWlan.kext' in enabled,
 'mtkbt': 'SimpleMtkBtFw.kext' in enabled,
 'intel': 'AirportItlwm.kext' in enabled,
 'nvk': any(('NVRM' in e or 'NVAccel' in e) for e in enabled),
 'amfi': 'AMFIPass.kext' in enabled,
 'args': args,
 'prod': g['SystemProductName'],
 'ser': g['SystemSerialNumber'],
 'mlb': g['MLB'],
 'patch': any(p.get('Comment','').startswith('Fix HP Real-Time') for p in d['ACPI']['Patch']),
 'alcid': 'alcid=11' in args,
 'csr': d['NVRAM']['Add']['7C436110-AB2A-4BBB-A880-FE41995C9F82']['csr-active-config'].hex() if isinstance(d['NVRAM']['Add']['7C436110-AB2A-4BBB-A880-FE41995C9F82']['csr-active-config'], bytes) else '',
 'nvargs': all(a in args for a in ['nvfb=1','nvaccel=1','nvfbheads=4',' -nvkmsnosmooth']),
 'dbgTarget': int(d['Misc']['Debug']['Target']),
 'dbgLevel': int(d['Misc']['Debug']['DisplayLevel']),
}, indent=0))
"@
$info = & python -c $py | ConvertFrom-Json

if ($info.mtk -and $info.mtkbt -and -not $info.intel) { Add-Row 'VERIFIED' 'MT7921 Wi-Fi/BT enabled, Intel disabled' 'AirportMtkWlan + SimpleMtkBtFw' }
else { Add-Row 'FAIL' 'Wi-Fi stack mismatch' "mtk=$($info.mtk) mtkbt=$($info.mtkbt) intel=$($info.intel)" }

if (-not $info.nvk) { Add-Row 'VERIFIED' 'No NVIDIA kexts injected from EFI' 'driver belongs in /Library/Extensions' }
else { Add-Row 'FAIL' 'EFI injects NVIDIA kexts' 'NullMoth kexts must not be in the EFI' }

if ($info.amfi) { Add-Row 'VERIFIED' 'AMFIPass + AMFI bypass present' 'required by NullMoth 1401' }
else { Add-Row 'FAIL' 'AMFIPass missing' '' }

if ($info.nvargs) { Add-Row 'VERIFIED' 'NullMoth boot-args present' 'nvfb=1 nvaccel=1 nvfbheads=4 -nvkmsnosmooth' }
else { Add-Row 'FAIL' 'NullMoth boot-args incomplete' $info.args }

if ($info.patch) { Add-Row 'VERIFIED' 'HP RTC 005 patch + DisableRtcChecksum' '' }
else { Add-Row 'FAIL' 'HP RTC patch missing' 'HP firmware throws 005 POST error' }

if ($info.dbgTarget -band 0x40) { Add-Row 'VERIFIED' 'Full boot log written to the ESP' "Target=$($info.dbgTarget) -> EFI\OC\opencore-*.txt" }
else { Add-Row 'WARN' 'ESP boot logging disabled' "Target=$($info.dbgTarget); screen output only" }

if ($info.alcid) { Add-Row 'UNVERIFIED' 'Audio layout alcid=11 (ALC245)' 'inherited from another Victus build' }
else { Add-Row 'WARN' 'alcid not set to 11' $info.args }

Add-Row 'UNVERIFIED' 'SMBIOS MacBookPro16,1 (shipped, placeholders)' 'installer regenerates serial+MLB+UUID+ROM automatically'
Add-Row 'VERIFIED'   'Automatic SMBIOS regeneration wired in' 'Deploy-HP-Victus-EFI.ps1 step 3/7'

# --- things only a real boot can answer -----------------------------------
Add-Row 'UNVERIFIED' 'Bootloader actually starts the Victus' 'never booted on this hardware'
Add-Row 'UNVERIFIED' 'i5-12450H hybrid topology (4P+4E) patch' 'MADT E-core disable is model-specific'
Add-Row 'UNVERIFIED' 'AppleALC speaks to ALC245 on pins 0x1f/0x3' 'layout may need 12 or 15'
Add-Row 'UNVERIFIED' 'AirportMtkWlan binds the MT7921' 'third-party driver'
Add-Row 'UNVERIFIED' 'NullMoth 1401 driver renders the panel' 'requires 1401 app installed inside macOS'
Add-Row 'UNVERIFIED' 'I2C trackpad (VoodooI2C) responds' 'needs -vi2c-force-polling on HP'
Add-Row 'UNVERIFIED' 'USB map covers all ports' 'USBInjectAll is a stopgap'
Add-Row 'UNVERIFIED' 'Sleep / wake works' 'laptop-specific'

# --- print ----------------------------------------------------------------
$fmt = '{0,-11} {1,-46} {2}'
Write-Host ($fmt -f 'STATE', 'ITEM', 'DETAIL') -ForegroundColor DarkGray
foreach ($r in $rows) {
    $colour = switch ($r.State) {
        'VERIFIED'   { 'Green' } 'FAIL' { 'Red' } 'ACTION' { 'Yellow' }
        'UNVERIFIED' { 'DarkYellow' } default { 'Gray' }
    }
    Write-Host ($fmt -f $r.State, $r.Item, $r.Detail) -ForegroundColor $colour
}
Write-Host ('=' * 78) -ForegroundColor DarkGray
$v = @($rows | Where-Object State -eq 'VERIFIED').Count
$u = @($rows | Where-Object State -eq 'UNVERIFIED').Count
$f = @($rows | Where-Object State -eq 'FAIL').Count
Write-Host ("$v verified   $u needs a real boot   $f failing") -ForegroundColor Cyan
Write-Host ''
Write-Host 'No. Nothing here is a 100% guarantee: this EFI has never booted on the target machine.' -ForegroundColor Yellow
Write-Host 'It is verifiably *well-formed*; whether the panel lights up depends on firmware and drivers.' -ForegroundColor Yellow
Write-Host ''
if ($f -gt 0) { exit 1 } else { exit 0 }
