<#
.SYNOPSIS
    Restores network/PXE boot to the first position in UEFI boot order.

.DESCRIPTION
    After Windows installation, Windows Boot Manager hijacks the first position
    in the UEFI boot order, preventing PXE/network boot from working. This script
    fixes the boot order by moving the network boot entry back to position 0.

    Unlike bcdedit-based solutions, this script accesses UEFI NVRAM variables
    directly via Windows API (GetFirmwareEnvironmentVariable / SetFirmwareEnvironmentVariable),
    making it reliable across all Windows versions and locales.

    Strategy:
      1. If a network boot entry exists -> move it to position 0
      2. If no network entry found but Windows Boot Manager is first -> demote it to position 1

.PARAMETER DryRun
    Show current boot order without making changes.

.EXAMPLE
    # Fix boot order (requires Administrator privileges):
    .\Fix-UefiBootOrder.ps1

.EXAMPLE
    # View current boot order without changes:
    .\Fix-UefiBootOrder.ps1 -DryRun

.NOTES
    - Requires Administrator privileges (SeSystemEnvironmentPrivilege)
    - Only works on UEFI systems (not legacy BIOS)
    - Windows 10 / Server 2016 and later
    - No external dependencies (pure PowerShell + .NET P/Invoke)

.LINK
    https://github.com/DenisKoleda/windows-change-ipxe-bootloading
#>

param(
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"

# --- .NET P/Invoke for UEFI NVRAM access ---

if (-not ([System.Management.Automation.PSTypeName]'UefiFirmware').Type) {
Add-Type @"
using System;
using System.Runtime.InteropServices;
using System.ComponentModel;

public class UefiFirmware
{
    public const string EFI_GLOBAL_GUID = "{8BE4DF61-93CA-11D2-AA0D-00E098032B8C}";

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint GetFirmwareEnvironmentVariableW(
        [MarshalAs(UnmanagedType.LPWStr)] string lpName,
        [MarshalAs(UnmanagedType.LPWStr)] string lpGuid,
        byte[] pBuffer, uint nSize);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFirmwareEnvironmentVariableW(
        [MarshalAs(UnmanagedType.LPWStr)] string lpName,
        [MarshalAs(UnmanagedType.LPWStr)] string lpGuid,
        byte[] pValue, uint nSize);

    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool OpenProcessToken(IntPtr ProcessHandle, uint DesiredAccess, out IntPtr TokenHandle);

    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool LookupPrivilegeValue(string lpSystemName, string lpName, out long lpLuid);

    [StructLayout(LayoutKind.Sequential)]
    struct TOKEN_PRIVILEGES { public uint PrivilegeCount; public long Luid; public uint Attributes; }

    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool AdjustTokenPrivileges(IntPtr TokenHandle, bool DisableAllPrivileges,
        ref TOKEN_PRIVILEGES NewState, uint BufferLength, IntPtr PreviousState, IntPtr ReturnLength);

    [DllImport("kernel32.dll")]
    static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr hObject);

    const uint TOKEN_ADJUST_PRIVILEGES = 0x0020;
    const uint TOKEN_QUERY = 0x0008;
    const uint SE_PRIVILEGE_ENABLED = 0x00000002;

    public static void EnablePrivilege()
    {
        IntPtr token;
        if (!OpenProcessToken(GetCurrentProcess(), TOKEN_ADJUST_PRIVILEGES | TOKEN_QUERY, out token))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        try
        {
            long luid;
            if (!LookupPrivilegeValue(null, "SeSystemEnvironmentPrivilege", out luid))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            var tp = new TOKEN_PRIVILEGES { PrivilegeCount = 1, Luid = luid, Attributes = SE_PRIVILEGE_ENABLED };
            if (!AdjustTokenPrivileges(token, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero))
                throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        finally { CloseHandle(token); }
    }

    public static byte[] GetVariable(string name)
    {
        byte[] buf = new byte[4096];
        uint size = GetFirmwareEnvironmentVariableW(name, EFI_GLOBAL_GUID, buf, (uint)buf.Length);
        if (size == 0) throw new Win32Exception(Marshal.GetLastWin32Error());
        byte[] result = new byte[size];
        Array.Copy(buf, result, size);
        return result;
    }

    public static void SetVariable(string name, byte[] data)
    {
        if (!SetFirmwareEnvironmentVariableW(name, EFI_GLOBAL_GUID, data, (uint)data.Length))
            throw new Win32Exception(Marshal.GetLastWin32Error());
    }
}
"@
}

# --- Helper functions ---

function Get-BootOrder {
    $raw = [UefiFirmware]::GetVariable("BootOrder")
    $entries = @()
    for ($i = 0; $i -lt $raw.Length; $i += 2) {
        $entries += [BitConverter]::ToUInt16($raw, $i)
    }
    return $entries
}

function Set-BootOrder($entries) {
    $bytes = @()
    foreach ($e in $entries) {
        $bytes += [BitConverter]::GetBytes([UInt16]$e)
    }
    [UefiFirmware]::SetVariable("BootOrder", [byte[]]$bytes)
}

function Get-BootEntryDescription([UInt16]$num) {
    $name = "Boot{0:X4}" -f $num
    try {
        $raw = [UefiFirmware]::GetVariable($name)
    } catch {
        return "[read error]"
    }
    # EFI_LOAD_OPTION structure: UINT32 Attributes + UINT16 FilePathListLength + CHAR16[] Description
    if ($raw.Length -lt 6) { return "[too short]" }
    $desc = ""
    for ($i = 6; $i -lt ($raw.Length - 1); $i += 2) {
        $ch = [BitConverter]::ToUInt16($raw, $i)
        if ($ch -eq 0) { break }
        $desc += [char]$ch
    }
    return $desc
}

function Test-NetworkBootEntry([string]$desc) {
    # Covers all major NIC vendors and BIOS firmware naming conventions:
    # Intel, Realtek, Broadcom, Mellanox, QLogic, Marvell
    # Dell, HP/HPE, Lenovo, Supermicro, ASUS, AMI, InsydeH2O, Gigabyte
    $keywords = @(
        "PXE", "IP4", "IP6", "IPv4", "IPv6",
        "Network", "EFI Network", "UEFI: IP",
        "NIC", "Ethernet", "LAN", "IBA",
        "HTTP Boot", "UNDI",
        "Embedded NIC", "Integrated NIC",
        "PXE Device", "PXE Boot",
        "FlexibleLOM", "NetXtreme", "ConnectX",
        "Realtek PXE", "EFI PXE"
    )
    foreach ($kw in $keywords) {
        if ($desc -like "*$kw*") { return $true }
    }
    return $false
}

function Test-WindowsBootManager([string]$desc) {
    return ($desc -like "*Windows Boot Manager*")
}

# --- Main logic ---

Write-Host "=== Fix-UefiBootOrder ==="
Write-Host ""

# Acquire firmware environment privilege
Write-Host "Acquiring SeSystemEnvironmentPrivilege..."
[UefiFirmware]::EnablePrivilege()

# Read current boot order
$order = Get-BootOrder
Write-Host "Current boot order:"
for ($i = 0; $i -lt $order.Length; $i++) {
    $desc = Get-BootEntryDescription $order[$i]
    $marker = ""
    if (Test-NetworkBootEntry $desc) { $marker = " <-- NETWORK" }
    if (Test-WindowsBootManager $desc) { $marker = " <-- WINDOWS" }
    Write-Host ("  [{0}] Boot{1:X4}: {2}{3}" -f $i, $order[$i], $desc, $marker)
}

if ($DryRun) {
    Write-Host ""
    Write-Host "Dry run mode - no changes made."
    exit 0
}

# Find first network boot entry
$netIndex = -1
for ($i = 0; $i -lt $order.Length; $i++) {
    $desc = Get-BootEntryDescription $order[$i]
    if (Test-NetworkBootEntry $desc) {
        $netIndex = $i
        break
    }
}

# Strategy:
#   1) Network entry exists -> move it to position 0
#   2) No network entry, but Windows Boot Manager is first -> demote it to position 1
#      (not to the end - that could break booting if intermediate entries are invalid)

if ($netIndex -ge 0 -and $netIndex -eq 0) {
    Write-Host ""
    Write-Host "OK: Network boot is already first. Nothing to change."
    exit 0
}

if ($netIndex -gt 0) {
    $netEntry = $order[$netIndex]
    $netDesc = Get-BootEntryDescription $netEntry
    Write-Host ""
    Write-Host ("Moving Boot{0:X4} ({1}) from position {2} to position 0..." -f $netEntry, $netDesc, $netIndex)

    $newOrder = @($netEntry)
    for ($i = 0; $i -lt $order.Length; $i++) {
        if ($i -ne $netIndex) { $newOrder += $order[$i] }
    }
} else {
    # No network entry found - check if Windows Boot Manager needs demotion
    $winIndex = -1
    for ($i = 0; $i -lt $order.Length; $i++) {
        $desc = Get-BootEntryDescription $order[$i]
        if (Test-WindowsBootManager $desc) {
            $winIndex = $i
            break
        }
    }

    if ($winIndex -lt 0) {
        Write-Host ""
        Write-Host "WARNING: No network entry and no Windows Boot Manager found. Nothing to do."
        exit 0
    }

    if ($winIndex -ne 0) {
        Write-Host ""
        Write-Host "OK: No network entry found, but Windows Boot Manager is not first (position $winIndex). Nothing to change."
        exit 0
    }

    $winEntry = $order[$winIndex]
    $winDesc = Get-BootEntryDescription $winEntry
    Write-Host ""
    Write-Host "WARNING: No network boot entry found in boot order."
    Write-Host ("Demoting Boot{0:X4} ({1}) from position 0 to position 1..." -f $winEntry, $winDesc)

    $newOrder = @($order[1], $winEntry)
    for ($i = 2; $i -lt $order.Length; $i++) {
        $newOrder += $order[$i]
    }
}

Set-BootOrder $newOrder

# Verify the result
$verify = Get-BootOrder
Write-Host ""
Write-Host "New boot order:"
for ($i = 0; $i -lt $verify.Length; $i++) {
    $desc = Get-BootEntryDescription $verify[$i]
    $marker = ""
    if (Test-NetworkBootEntry $desc) { $marker = " <-- NETWORK" }
    if (Test-WindowsBootManager $desc) { $marker = " <-- WINDOWS" }
    Write-Host ("  [{0}] Boot{1:X4}: {2}{3}" -f $i, $verify[$i], $desc, $marker)
}

$firstDesc = Get-BootEntryDescription $verify[0]
if (Test-NetworkBootEntry $firstDesc) {
    Write-Host ""
    Write-Host "SUCCESS: Network boot is now first."
} elseif (-not (Test-WindowsBootManager $firstDesc)) {
    Write-Host ""
    Write-Host "SUCCESS: Windows Boot Manager demoted to position 1. First entry: $firstDesc"
} else {
    Write-Host ""
    Write-Host "ERROR: Windows Boot Manager is still first after reorder!"
    exit 1
}
