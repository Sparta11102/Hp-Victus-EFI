# Test-Installer.ps1 - self-test for Installer.ps1 (the one-click installer).
# Run: .\Test-Installer.ps1    (no admin needed; it never touches a real disk)

$root  = Split-Path -Parent $MyInvocation.MyCommand.Path
$src   = [System.IO.File]::ReadAllText((Join-Path $root 'Installer.ps1'))
$fails = 0
function Assert-True { param($c, [string]$m) if ($c) { Write-Host "  PASS  $m" -ForegroundColor Green } else { Write-Host "  FAIL  $m" -ForegroundColor Red; $script:fails++ } }
function Assert-Throws { param([scriptblock]$b, [string]$m) $t = $false; try { & $b | Out-Null } catch { $t = $true }; Assert-True $t $m }

# Pull the real functions in, so the test cannot drift from the shipped code.
foreach ($n in @('Write-Log','Assert-SafeTarget','Update-Smbios','Set-WifiStack','Get-EspPartition')) {
    $m = [regex]::Match($src, "(?s)function $n \{.*?\r?\n\}\r?\n")
    if (-not $m.Success) { Write-Host "  FAIL  could not extract function $n" -ForegroundColor Red; exit 1 }
    . ([scriptblock]::Create($m.Value))
}
$tmpDir    = Join-Path ([System.IO.Path]::GetTempPath()) ("hpv-" + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
$LogPath   = Join-Path $tmpDir 'test.log'
$Force     = $false
$MacModel  = 'MacBookPro16,1'
$MacSer    = Join-Path $root 'tools\macserial\macserial.exe'
$OcvPath   = Join-Path $root 'tools\ocvalidate.exe'
$EfiSource = Join-Path $root 'EFI'

function Test-Safe { param($d) try { Assert-SafeTarget -Disk $d; $true } catch { $false } }
$win = [pscustomobject]@{ Number=0; Partitioned='GPT'; HasWindows=$true;  SystemDisk=$true  }
$usb = [pscustomobject]@{ Number=2; Partitioned='MBR'; HasWindows=$false; SystemDisk=$false }
$ssd = [pscustomobject]@{ Number=3; Partitioned='GPT'; HasWindows=$false; SystemDisk=$false }

Write-Host '-- the disk may not be the Windows disk' -ForegroundColor Cyan
Assert-Throws { Assert-SafeTarget -Disk $win } 'the Windows system disk is refused'
Assert-Throws { Assert-SafeTarget -Disk $win -IgnoreWindows } 'a stray -IgnoreWindows cannot bypass it'
Assert-True (Test-Path (Join-Path $root 'Installer.bak')) 'double-clickable .bak entry point ships with it'
Assert-True ((Get-Content (Join-Path $root 'Installer.bak') -Raw) -match 'Installer\.ps1') 'the .bak launches Installer.ps1'
Assert-True ((Get-Content (Join-Path $root 'Installer.bak') -Raw) -match 'powershell\.exe') 'the .bak falls back to Windows PowerShell 5.1'

Write-Host '-- the disk WILL be reformatted, so anything goes' -ForegroundColor Cyan
Assert-True (Test-Safe $usb) 'an MBR stick is accepted (it gets rebuilt as GPT)'
Assert-True (Test-Safe $ssd) 'a GPT external SSD is accepted'

Write-Host '-- -Force still decides for experts' -ForegroundColor Cyan
$Force = $true
Assert-True (Test-Safe $win) '-Force allows the Windows disk'
$Force = $false

Write-Host '-- SMBIOS is regenerated, not shipped' -ForegroundColor Cyan
$cfg = Join-Path $tmpDir 'cfg.plist'
Copy-Item (Join-Path $EfiSource 'OC\config.plist') $cfg -Force
$shipped = Get-Content $cfg -Raw
Assert-True (Update-Smbios -ConfigPath $cfg) 'Update-Smbios succeeds'
$after = Get-Content $cfg -Raw
Assert-True ($shipped -ne $after) 'the config actually changed'
Assert-True ($after -match '<key>SystemSerialNumber</key>') 'a serial is present'
$sn = [regex]::Match($after, '(?s)<key>SystemSerialNumber</key>\s*<string>([^<]+)</string>').Groups[1].Value
Assert-True ($sn -match '^[A-Z0-9]{10,14}$') "serial looks well-formed ($sn)"
if (Test-Path $OcvPath) {
    $v = & $OcvPath $cfg 2>&1 | Out-String
    Assert-True ($v -match 'No issues found') 'config is still schema-clean after the SMBIOS rewrite'
}

Write-Host '-- Wi-Fi stack matches the MediaTek MT7921' -ForegroundColor Cyan
Assert-True (Set-WifiStack -ConfigPath $cfg -Vendor 'mtk') 'Set-WifiStack mtk succeeds'
$py = @"
import plistlib, json
d = plistlib.load(open(r'$cfg','rb'))
en = [e['BundlePath'] for e in d['Kernel']['Add'] if e['Enabled']]
print(json.dumps({'mtk': [x for x in en if 'Mtk' in x], 'intel': [x for x in en if 'Itlwm' in x or 'Intel' in x or 'BlueTool' in x]}))
"@
$w = & python -c $py | ConvertFrom-Json
Assert-True (@($w.mtk).Count -eq 2) 'both MediaTek kexts are enabled'
Assert-True (@($w.intel).Count -eq 0) 'no Intel Wi-Fi/BT kext is left enabled'
Assert-True (Set-WifiStack -ConfigPath $cfg -Vendor 'mtk') 'running it twice is idempotent'
if (Test-Path $OcvPath) {
    $v = & $OcvPath $cfg 2>&1 | Out-String
    Assert-True ($v -match 'No issues found') 'config is still schema-clean after the Wi-Fi change'
}

Write-Host '-- payload' -ForegroundColor Cyan
Assert-True (Test-Path (Join-Path $EfiSource 'BOOT\BOOTx64.efi')) 'BOOTx64.efi present'
Assert-True (Test-Path (Join-Path $EfiSource 'OC\Tools\NullMothSafe.efi')) 'NullMothSafe.efi present'
Assert-True (Test-Path $MacSer) 'macserial bundled'

Remove-Item $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($fails -eq 0) { Write-Host 'INSTALLER SELF-TEST PASSED' -ForegroundColor Green; exit 0 }
Write-Host "$fails check(s) FAILED" -ForegroundColor Red; exit 1


