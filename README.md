# Dell HEVC patch for current Intel graphics drivers

Re-enables HEVC (H.265) hardware video on Dell laptops where the Intel GPU supports it but the Windows driver reports it as unavailable.

This is an updated version of [jimmytheshoebill/Dell_HEVC_Patch](https://github.com/jimmytheshoebill/Dell_HEVC_Patch), which no longer matches recent Intel drivers.

> **Warning:** this modifies Intel driver files in the Windows DriverStore. It is not supported by Dell, Intel or Microsoft. Create a restore point and save your BitLocker recovery key first. Use it at your own risk.

## Tested drivers

| Intel driver | Result |
|---|---|
| 32.0.101.9261 | Works on a Dell Pro 13 Premium (Core Ultra Series 2), Windows |
| 32.0.101.9150 | All six files recognised and patched as copies; not run on a laptop |

Other versions may work. The check below tells you without changing anything.

## Usage

Download `patch_hevc.ps1`, close browsers and video players, and open PowerShell **as Administrator** in that folder.

**1. Check.** Changes nothing:

```powershell
powershell -ExecutionPolicy Bypass -File .\patch_hevc.ps1
```

**2. Patch.** Only if the check says `Compatible`:

```powershell
powershell -ExecutionPolicy Bypass -File .\patch_hevc.ps1 -Apply
```

**3. Restart**, then look for HEVC under video decoding in `chrome://gpu`, or for `HEVC_VLD_Main` in [DXVA Checker](https://bluesky-soft.com/en/DXVAChecker.html).

**To undo**, run this and restart:

```powershell
powershell -ExecutionPolicy Bypass -File .\patch_hevc.ps1 -Restore
```

### Options

| Option | Effect |
|---|---|
| *(none)* | Check only |
| `-Apply` | Patch the active Intel driver |
| `-Restore` | Put Intel's original files back |
| `-Path <folder>` | Use this driver folder instead of the active one |
| `-OutDir <folder>` | With a check: write patched copies here and leave the driver alone |

## Things to know

- **Driver updates remove the patch.** Run the check again after each one.
- **Intel's signature on the patched files becomes invalid.** Smart App Control or antivirus software may block them, and DRM-protected streaming may lose quality or stop playing.
- **Secure Boot:** the original project required turning it off. This script changes only user-mode DLLs, not the kernel driver, so try with it on first.
- **Work laptops:** ask your IT department before using this.

## How it works

The driver clears its HEVC capability bits in two places:

1. **Dell check.** If the SMBIOS manufacturer is `Dell Inc.`, the driver reads an SMBIOS string of the form `Feature - X`. If the lowest bit of `X` is 0, HEVC is removed.
2. **Platform flag check** (found in 9261, not in 9150). If bit 8 of a flags value is set, the driver uses that value instead of the Dell check, and removes HEVC when bit 10 is not set. The value appears to come from the system firmware.

The script turns both conditional jumps into unconditional ones, so the code that clears the bits is skipped. It does this in `igd9dxva`, `igd11dxva` and `igd12dxva`, 32-bit and 64-bit.

The original script searched for one exact byte sequence, which broke when Intel moved the capability fields. This one finds the Dell check through its reference to the `Dell Inc.` string, and both checks by the shape of the code around them.

### Safeguards

- If any file does not look as expected, nothing is modified.
- Each original is kept next to the patched file as `*.hevc_backup`.
- If patching fails partway, the originals are put back.
- File and folder ownership and permissions are restored afterwards.

## Reporting a driver that doesn't work

Open an issue with the driver version, laptop model and full output of the check. Please don't attach Intel's DLLs: they are proprietary.

## Credits and license

Based on [Dell_HEVC_Patch](https://github.com/jimmytheshoebill/Dell_HEVC_Patch) by jimmytheshoebill, whose README states the MIT License. Released under the [MIT License](LICENSE).

Not affiliated with Dell or Intel.
