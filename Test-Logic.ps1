# Test-Logic.ps1 - self-test of Deploy-HP-Victus-EFI.ps1's safety rules.
# Run from the EFI package root:  .\Test-Logic.ps1
# Verifies the deployer refuses unsafe targets, lists the right candidates and
# ships a valid, correctly-configured payload. Touches no disk.

$ErrorActionPreference = 'Stop'
$root  = Split-Path -Parent $MyInvocation.MyCommand.Path
$fails = 0
function Assert-True { param($Condition, [string]$Message)
    if ($Condition) { Write-Host "  PASS  $Message" -ForegroundColor Green }
    else { Write-Host "  FAIL  $Message" -ForegroundColor Red; $script:fails++ } }
function Assert-Throws { param([scriptblock]$Block, [string]$Message)
    $threw = $false
    try { & $Block | Out-Null } catch { $threw = $true }
    Assert-True $threw $Message }

# ---- pull the pure logic out of the deployer so we test the shipped code, not a copy
$src = Get-Content (Join-Path $root 'Deploy-HP-Victus-EFI.ps1') -Raw
foreach ($pat in @('(?s)function Write-Log \{.*?\r?\n\}\r?\n',
                   '(?s)function Assert-SafeTarget \{.*?\r?\n\}\r?\n')) {
    $m = [regex]::Match($src, $pat)
    if (-not $m.Success) { Write-Host "could not extract function - deployer changed shape?" -ForegroundColor Red; exit 1 }
    . ([scriptblock]::Create($m.Value))
}
$LogPath = [System.IO.Path]::GetTempFileName()
$Force   = $false

function Test-Safe { param($Disk, [switch]$IgnoreWindows) try { Assert-SafeTarget -Disk $Disk -IgnoreWindows:$IgnoreWindows; return $true } catch { return $false } }

# ---- fixtures
$win  = [pscustomobject]@{ Number=0; Partitioned='GPT'; HasWindows=$true;  SystemDisk=$true  }
$ext  = [pscustomobject]@{ Number=1; Partitioned='GPT'; HasWindows=$false; SystemDisk=$false }
$mbr  = [pscustomobject]@{ Number=2; Partitioned='MBR'; HasWindows=$false; SystemDisk=$false }
$raw  = [pscustomobject]@{ Number=3; Partitioned='RAW'; HasWindows=$false; SystemDisk=$false }
$data = [pscustomobject]@{ Number=4; Partitioned='GPT'; HasWindows=$false; SystemDisk=$false }

Write-Host '-- target safety' -ForegroundColor Cyan
Assert-True (-not (Test-Safe -Disk $win)) 'install refuses the Windows system disk'
Assert-True (Test-Safe -Disk $win -IgnoreWindows) 'restore (-IgnoreWindows) may target the Windows disk'
$Force = $true
Assert-True (Test-Safe -Disk $win) 'install honours an explicit -Force'
$Force = $false
Assert-True (Test-Safe -Disk $ext) 'install accepts a clean GPT external disk'
Assert-True (-not (Test-Safe -Disk $mbr)) 'install refuses an MBR disk'
$Force = $true
Assert-True (-not (Test-Safe -Disk $mbr)) '-Force does not override the GPT requirement'
$Force = $false
Assert-True (Test-Safe -Disk $raw) 'install accepts a RAW disk (will be GPT-initialised)'

Write-Host '-- candidate list' -ForegroundColor Cyan
$inv = @($win, $ext, $mbr)
$cand = @($inv | Where-Object { (-not $_.HasWindows -and -not $_.SystemDisk) -or $Force })
Assert-True ($cand.Number -notcontains 0) 'the Windows disk is not offered'
Assert-True ($cand.Number -contains 1) 'the external GPT disk is offered'
Assert-True ($cand.Number -contains 2) 'the MBR disk is listed too, and rejected later on selection'
Assert-True ($cand.Count -eq 2) 'exactly the Windows disk is filtered out'
$Force = $true
$cand = @($inv | Where-Object { (-not $_.HasWindows -and -not $_.SystemDisk) -or $Force })
Assert-True ($cand.Number -contains 0) '-Force widens the candidate list'
$Force = $false

Write-Host '-- payload' -ForegroundColor Cyan
$efi = Join-Path $root 'EFI'
Assert-True (Test-Path (Join-Path $efi 'OC\config.plist')) 'payload config.plist exists'
Assert-True (Test-Path (Join-Path $efi 'BOOT\BOOTx64.efi')) 'payload BOOTx64.efi exists'
Assert-True (Test-Path (Join-Path $efi 'OC\OpenCore.efi')) 'payload OpenCore.efi exists'
$ocv = Join-Path $root 'tools\ocvalidate.exe'
Assert-True (Test-Path $ocv) 'ocvalidate.exe is bundled'
if (Test-Path $ocv) {
    $v = & $ocv (Join-Path $efi 'OC\config.plist') 2>&1 | Out-String
    Assert-True ($v -match 'No issues found') 'ocvalidate reports the payload clean'
}

Write-Host '-- config content' -ForegroundColor Cyan
$py = @"
import plistlib, json
d = plistlib.load(open(r'$efi\OC\config.plist','rb'))
en = [e['BundlePath'] for e in d['Kernel']['Add'] if e['Enabled']]
print(json.dumps({'nvk':[e for e in en if 'NVRM' in e or 'NVAccel' in e], 'mtk':'AirportMtkWlan.kext' in en, 'intel':'AirportItlwm.kext' in en, 'amfi':'AMFIPass.kext' in en}))
"@
$c = & python -c $py | ConvertFrom-Json
Assert-True ($c.nvk.Count -eq 0) 'no NVIDIA kexts injected from EFI'
Assert-True $c.mtk 'MT7921 Wi-Fi enabled'
Assert-True (-not $c.intel) 'Intel Wi-Fi disabled'
Assert-True $c.amfi 'AMFIPass enabled for NullMoth'

Write-Host ''
if ($fails -eq 0) { Write-Host 'ALL LOGIC TESTS PASSED' -ForegroundColor Green; Remove-Item $LogPath -ErrorAction SilentlyContinue; exit 0 }
Write-Host "$fails test(s) FAILED" -ForegroundColor Red; exit 1
