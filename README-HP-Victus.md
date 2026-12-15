# HP Victus 15-fa0xxx — OpenCore EFI for NullMoth 1401

Target: **HP Victus 15-fa0xxx**, i5-12450H (4P+4E), 16 GB DDR4, **RTX 3050 4 GB**, MediaTek MT7921 Wi-Fi/BT.
Base: preconfigured Redmi G 2022 EFI (same CPU + same GPU), repaired and re-targeted.

> **Read this first.** Nothing here is a guarantee. This EFI has never booted on a Victus.
> It is *verifiably well-formed* — schema-clean, all references resolve, correct stack for the
> hardware — but "boots and shows a panel" needs the real machine. Run `Check-Readiness.ps1`
> for the itemised breakdown of what is proven vs. what is still a hypothesis.

---

## 1. What was broken

`OCS: Couldn't parse serialized file!` / `OC: Failed to parse configuration!` is **not** corruption.

The shipped `OpenCore.efi` is byte-identical to official **OpenCore 1.0.8**
(SHA256 `9EF21F9D…B457B14D4`), and 1.0.8 requires schema keys the old config did not have.
A single missing required key aborts the whole config, so the picker never appears.

Keys added (all neutral defaults):

| Section | Keys |
|---|---|
| `Booter > Quirks` | `ClearTaskSwitchBit`, `FixupAppleEfiImages` |
| `Kernel > Quirks` | `DisableIoMapperMapping` |
| `Misc > Boot` | `InstanceIdentifier` |
| `UEFI > Drivers[*]` | `HideVerbose` (×5) |
| `UEFI > Output` | `ConsoleFont`, `GopBurstMode`, `InitialMode` (was an illegal value) |
| `UEFI > ProtocolOverrides` | `PciIo` |
| `UEFI > Quirks` | `ResizeUsePciRbIo`, `ShimRetainProtocol` |

Also removed the top-level `Unload` array (invalid at root in 1.0.8).

`ocvalidate` 1.0.8: **No issues found.** All 54 ACPI / kext / driver / tool references resolve.

---

## 2. HP Victus changes on top of the Redmi G config

| Item | Value | Why |
|---|---|---|
| ACPI patch | `Fix HP Real-Time Clock Power Loss (005) Post Error`<br>`RwFwAHAAAQg=` → `RwFwAHAAAQI=` | Without it HP firmware reports clock loss / 005 POST error |
| `Kernel > Quirks > DisableRtcChecksum` | `true` | HP RTC handling differs |
| Audio | `alcid=11` + `PciRoot(0x0)/Pci(0x1f,0x3)` `layout-id 11` | Victus uses ALC245; 15 was the Redmi G value |
| Boot args | `-vi2c-force-polling -nvrmnobootscreen keepsyms=1 debug=0x100` | HP I2C trackpad; NullMoth 1401 recommended flags |
| SMBIOS | `MacBookPro16,1` — **regenerate before daily use** | Shipped serials belonged to someone else's Mac |
| Wi-Fi/BT | MediaTek `AirportMtkWlan` + `SimpleMtkBtFw` **on**; all Intel Wi-Fi/BT kexts **off** | Confirmed MT7921 (`14c3:7961`) |
| DeviceProperties | model strings say MediaTek MT7921 | cosmetic, correct hardware naming |

NullMoth 1401 stack kept intact: `nvfb=1 nvaccel=1 nvfbheads=4 -nvkmsnosmooth`,
`amfi_get_out_of_my_way=0x1 amfi=0x80 ipc_control_port_options=0`, `AMFIPass.kext`,
`csr-active-config 0A43`, `SecureBootModel Disabled`, and two `NullMothSafe.efi` picker tools
("1401: Remove NVIDIA driver" / "1401: Start once without NVIDIA driver").

**The NVIDIA kexts (`NVRM`, `NVAccel`, `NVRMFB`, `NVRMAGCD`) are deliberately NOT in this EFI.**
They must be installed into `/Library/Extensions` (AuxKC) by the NullMoth 1401 app inside macOS.

---

## 3. What's in this folder

```
INSTALL-HP-VICTUS.bak     << DOUBLE-CLICK THIS. One-click: pick disk, erase, install, eject
Install-HP-Victus-EFI.ps1   what the .bak runs (also double-clickable via right-click > Run with PowerShell)
EFI/                        the bootloader payload
Deploy-HP-Victus-EFI.ps1    advanced installer: preserves the ESP, backs it up first, restorable
Check-Readiness.ps1         itemised "is it ready" report
Test-Installer.ps1          self-test of the one-click installer (16 checks)
Test-Logic.ps1              self-test of the advanced deployer (21 checks)
tools/ocvalidate.exe        OpenCore 1.0.8 schema validator
tools/macserial/macserial.exe   SMBIOS serial generator
README-HP-Victus.md         this file
```

## 3a. One-click install (what you asked for)

1. Unzip this folder anywhere.
2. **Double-click `INSTALL-HP-VICTUS.bak`** → accept the UAC prompt.
3. It lists the disks and asks which one. Type the number, press Enter.
4. Type `ERASE` to confirm.
5. Done. It reformats the disk as GPT (300 MB EFI partition + exFAT data partition),
   generates a fresh SMBIOS, installs the EFI, verifies it and takes the disk offline.
   The window says **DONE** and stays open so you can read it.

**Everything on the chosen disk is gone.** The Windows disk is refused automatically and cannot
be selected even with switches — the only override is an explicit `-Force` typed by hand.
It works on Windows PowerShell 5.1 as well as PowerShell 7, so nothing needs installing first.

Prefer to see it before it runs? Open a terminal and run
`.\Install-HP-Victus-EFI.ps1 -WhatIf` — it prints the plan and touches nothing.

---

## 4. Install

### Automatic (recommended)

Open **Terminal as Administrator**, then:

```powershell
cd <this folder>
.\Deploy-HP-Victus-EFI.ps1
```

You pick a disk by number and type its number once to confirm. Everything else is automatic,
in seven steps:

| Step | What happens |
|---|---|
| 1/7 | **Pre-flight** — `ocvalidate` on the payload; refuse to continue if it isn't clean |
| 2/7 | **Prepare the disk** — initialise GPT if RAW, create + FAT32-format a 300 MB ESP (or carve one out of the largest partition), detect and reuse an existing one |
| 3/7 | **Regenerate SMBIOS** — fresh `MacBookPro16,1` serial + MLB from `macserial`, new UUID, new 6-byte ROM, then re-validate |
| 4/7 | **Back up** — the old ESP is archived to `backups\disk<N>-esp-<stamp>.bak`, plus a readable `-prev-config-*.plist` and `-prev-EFI-tree-*.txt` |
| 5/7 | **Wipe** — every file in that ESP is deleted |
| 6/7 | **Install** — the payload is copied file by file with a progress bar |
| 7/7 | **Verify** — BOOTx64/OpenCore/config/OpenRuntime/NullMothSafe present, file count matches, `ocvalidate` on the *installed* config |

| Switch | Effect |
|---|---|
| `-List` | show disks and exit, touch nothing |
| `-DiskNumber 2` | skip the menu |
| `-WhatIf` | print the plan, change nothing |
| `-Restore -DiskNumber 2` | roll the ESP back from its newest `.bak` |
| `-KeepSmbios` | keep the shipped serial instead of generating one |
| `-MacModel MacBookPro16,4` | different SMBIOS model (default `MacBookPro16,1`) |
| `-Force` | allow the disk holding Windows (dangerous) |

It refuses the Windows system disk and any non-GPT disk, and it does **not** convert MBR→GPT
for you. Everything is logged to `deploy-<stamp>.log`.

### Manual

Copy `EFI` to the root of the ESP so you get `ESP:\EFI\BOOT\BOOTx64.efi` and `ESP:\EFI\OC\config.plist`.

### Then, either way

1. BIOS: **Secure Boot OFF**, **Fast Boot OFF**, external SSD first in boot order
   (or F9 boot menu → `EFI\BOOT\BOOTx64.efi`).
2. First boot: pick **"1401: Start once without NVIDIA driver"** from the tools row —
   the NullMoth kexts aren't installed yet.
3. In macOS run the **NullMoth 1401 app** (`install.sh`).
4. Reboot normally. Panel black afterwards? Boot **"1401: Remove NVIDIA driver"**, then
   `sudo nvram -d 7C436110-AB2A-4BBB-A880-FE41995C9F82:nullmoth-nv-starts`, or add `-nvoff`.

---

## 5. Boot logs — where to find them

Full logging is **on by default** in the shipped config:

| Setting | Value | Meaning |
|---|---|---|
| `Misc > Debug > Target` | `67` | `1` = log to the ESP, `2` = log to the OC console, `64` = write `opencore-<date>-<time>.txt` |
| `Misc > Debug > DisplayLevel` | `0x80000002` | verbose text + Apple panic output on screen |
| `Misc > Debug > AppleDebug` / `ApplePanic` | `true` / `true` | keep Apple's own debug + panic records |
| `Misc > Debug > LogModules` | `*` | log every module, not a subset |
| `boot-args` | contains `-v debug=0x100 keepsyms=1` | kernel verbose + symbols |

After any boot, the ESP contains:

```
ESP:\EFI\OC\opencore-2026-12-13-183000.txt     <- the full OpenCore log
```

Mount that partition from Windows (it has no drive letter — assign one in Disk Management,
or let the installer/Cleanup script do it) and read or attach that file. OpenCore also drops
panic records beside it when the kernel dies.

**The installer protects the boot:** OpenCore *halts* with
`Fail to save log` if it is told to write the log but the ESP is too small. So step 2/7 checks
the ESP size, and if it is under 200 MB it flips `Target` from `67` to `3` (screen + console, no
file) before installing. You lose the file, never the boot. There is no automatic log rotation
in OpenCore — once you have collected a log, move or delete it, and they will accumulate
otherwise (a few hundred KB per boot).

---

## 6. Readiness — what is proven, what is not

Run `.\Check-Readiness.ps1`. Current state: **11 verified, 0 failing, 10 that need a real boot.**

Proven:
- config parses on the actual shipped 1.0.8 binary
- every referenced file exists
- correct Wi-Fi stack for MT7921, Intel disabled
- no NVIDIA kexts leaking into the EFI
- AMFIPass + AMFI bypass + NullMoth boot-args present
- HP RTC patch and `DisableRtcChecksum` applied
- SMBIOS regeneration path (verified end-to-end on a copy: new serial/MLB/UUID/ROM, config still valid)
- live disk inventory + candidate filtering on a real machine
- deployer safety logic (`Test-Logic.ps1`, 21 checks against the shipped deployer's own functions)
- full boot logging enabled and the small-ESP failure mode handled

Not proven — and honest about it:
- that OpenCore starts at all on this firmware (secure boot keys, BIOS version)
- the i5-12450H hybrid-topology MADT patch (copied from a 12500H layout assumption)
- `alcid=11` for ALC245 (layouts 12 and 15 are the fallbacks)
- that the third-party `AirportMtkWlan` binds your MT7921
- that NullMoth 1401 renders the panel on a MUXless Victus
- I2C trackpad, USB port coverage, sleep/wake

If the first boot stops at the picker showing a kernel panic instead, that is *expected behaviour
for a laptop EFI that's never been tuned on this chassis* — send the verbose text (or better, the
`opencore-*.txt` from the ESP) and the fix is usually one or two ACPI/kext toggles, not a rebuild.

---

## 6. Before relying on it

- **SMBIOS is generated automatically** by the installer (step 3/7): a fresh `MacBookPro16,1`
  serial + MLB from `macserial`, a new UUID and a random 6-byte ROM are written into the payload
  before it is copied. Use `-KeepSmbios` to skip this and `-MacModel` to pick another model.
  The pair shipped in this zip was generated on a machine with a deterministic RNG — never
  reuse it, and never share a serial with anyone else.
- `csr-active-config` is `0A43`; required for AuxKC. Keep `SecureBootModel = Disabled`.
- Keep a copy of the ESP `.bak` off the target disk.
