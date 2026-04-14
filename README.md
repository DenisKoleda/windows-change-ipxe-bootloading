# Fix UEFI Boot Order (PXE/Network First)

A PowerShell script that restores network/PXE boot to the first position in the UEFI boot order after Windows installation.

## The Problem

When Windows is installed on a UEFI system, it places **Windows Boot Manager** at position 0 in the UEFI boot order, overriding any previous configuration. This breaks PXE/network boot workflows — the machine boots straight into Windows instead of attempting network boot first.

This is a common issue in:
- **Bare-metal provisioning** (MAAS, Foreman, Cobbler, Ironic)
- **PXE imaging labs** where machines need to network-boot by default
- **Diskless workstations** that should prefer network boot
- **Any environment** where UEFI network boot priority must survive OS installation

## The Solution

`Fix-UefiBootOrder.ps1` reads the UEFI `BootOrder` variable directly via Windows API and moves the network boot entry to position 0.

### Strategy

| Scenario | Action |
|----------|--------|
| Network entry exists, not first | Move it to position 0 |
| Network entry already first | No changes |
| No network entry, Windows Boot Manager first | Demote Windows Boot Manager to position 1 |
| No network entry, Windows Boot Manager not first | No changes |

### Why not bcdedit?

The commonly suggested `bcdedit /enum "{fwbootmgr}"` approach has significant reliability issues:

- **Undocumented** — modifying `{fwbootmgr}` is not officially supported
- **Locale-dependent** — output format varies across Windows languages
- **Fragile parsing** — regex-based extraction of boot entry IDs breaks across versions
- **Indirect** — adds an abstraction layer over a simple NVRAM variable

This script bypasses bcdedit entirely and uses `GetFirmwareEnvironmentVariable` / `SetFirmwareEnvironmentVariable` Windows API calls to read and write UEFI NVRAM variables directly.

## Usage

### Basic usage

Run from an **elevated PowerShell prompt** (Administrator):

```powershell
.\Fix-UefiBootOrder.ps1
```

### Dry run (view boot order only)

```powershell
.\Fix-UefiBootOrder.ps1 -DryRun
```

### Example output

```
=== Fix-UefiBootOrder ===

Acquiring SeSystemEnvironmentPrivilege...
Current boot order:
  [0] Boot0001: Windows Boot Manager <-- WINDOWS
  [1] Boot0006: UEFI: IP4 Realtek PCIe GBE Family Controller <-- NETWORK
  [2] Boot0003: Hard Drive
  [3] Boot0000: ubuntu

Moving Boot0006 (UEFI: IP4 Realtek PCIe GBE Family Controller) from position 1 to position 0...

New boot order:
  [0] Boot0006: UEFI: IP4 Realtek PCIe GBE Family Controller <-- NETWORK
  [1] Boot0001: Windows Boot Manager <-- WINDOWS
  [2] Boot0003: Hard Drive
  [3] Boot0000: ubuntu

SUCCESS: Network boot is now first.
```

### Run remotely via WinRM

```powershell
Invoke-Command -ComputerName 192.168.1.100 -Credential (Get-Credential) -FilePath .\Fix-UefiBootOrder.ps1
```

### Run as a post-deployment task

Add to your deployment pipeline (e.g., Sysprep, MDT, SCCM, cloud-init, Cloudbase-init):

```powershell
powershell.exe -ExecutionPolicy Bypass -File C:\Scripts\Fix-UefiBootOrder.ps1
```

## Supported NIC Vendors

The script identifies network boot entries by matching against known keywords in UEFI boot entry descriptions. Tested and covers:

| Vendor | Example boot entry description |
|--------|-------------------------------|
| **Intel** | `UEFI: IP4 Intel(R) I350 Gigabit Network Connection` |
| **Realtek** | `UEFI: IP4 Realtek PCIe GBE Family Controller` |
| **Broadcom** | `IBA GE Slot 00C8 v1553`, `UEFI: IP4 Broadcom NetXtreme` |
| **Mellanox** | `UEFI: IP4 Mellanox ConnectX-5` |
| **QLogic** | `UEFI: IP4 QLogic FastLinQ` |
| **Dell** | `Embedded NIC 1`, `Integrated NIC 1 Port 1` |
| **HP/HPE** | `Embedded FlexibleLOM`, `Port 1 - HPE Ethernet 1Gb` |
| **Lenovo** | `PXE Boot`, `IBA GE Slot` |
| **Supermicro** | `UEFI: PXE IP4 Intel` |
| **Generic** | `EFI Network`, `PXE Device`, `HTTP Boot` |

### Full keyword list

```
PXE, IP4, IP6, IPv4, IPv6, Network, EFI Network, UEFI: IP,
NIC, Ethernet, LAN, IBA, HTTP Boot, UNDI, Embedded NIC,
Integrated NIC, PXE Device, PXE Boot, FlexibleLOM,
NetXtreme, ConnectX, Realtek PXE, EFI PXE
```

If your NIC is not detected, please [open an issue](https://github.com/DenisKoleda/windows-change-ipxe-bootloading/issues) with the output of `.\Fix-UefiBootOrder.ps1 -DryRun`.

## Requirements

- **Windows 10 / Server 2016** or later
- **UEFI firmware** (not legacy BIOS)
- **Administrator privileges** (the script acquires `SeSystemEnvironmentPrivilege`)
- **PowerShell 5.1+** (built-in on all supported Windows versions)

## How It Works

1. Loads a C# class via `Add-Type` that wraps `GetFirmwareEnvironmentVariableW` and `SetFirmwareEnvironmentVariableW` (kernel32.dll)
2. Acquires `SeSystemEnvironmentPrivilege` to access UEFI NVRAM
3. Reads the `BootOrder` UEFI variable — an array of `UINT16` boot option numbers
4. Reads each `Boot####` variable and parses the `EFI_LOAD_OPTION` structure to extract the human-readable description
5. Identifies network boot entries by keyword matching against the description
6. Reorders the `BootOrder` array and writes it back to NVRAM
7. Verifies the change by re-reading `BootOrder`

### UEFI Variables Used

| Variable | GUID | Description |
|----------|------|-------------|
| `BootOrder` | `{8BE4DF61-93CA-11D2-AA0D-00E098032B8C}` | Array of UINT16 — ordered list of boot options |
| `Boot0000`..`BootFFFF` | Same | Individual boot entries (EFI_LOAD_OPTION) |

## License

MIT License. See [LICENSE](LICENSE) for details.
