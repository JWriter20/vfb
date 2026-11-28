# The administrator half of `vfb setup` (windows/setup.go runs it elevated).
# Installs the Virtual Display Driver if it is not installed, writes the
# monitor count and the mode list setup.go worked out into its settings
# (keeping everything else in them), and restarts the driver's device when
# settings changed on an installed driver.
param(
    [Parameter(Mandatory)] [int] $Count,
    [Parameter(Mandatory)] [string] $Url,
    [Parameter(Mandatory)] [string] $Sha256,
    [Parameter(Mandatory)] [string] $Work,
    [string] $Modes = '',
    [string] $Owned = '',
    [string] $OwnedFile = 'vfb_modes.txt'
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$hwid = 'Root\MttVDD'
$device = Get-CimInstance Win32_PnPEntity | Where-Object { $_.HardwareID -contains $hwid } | Select-Object -First 1

$dir = 'C:\VirtualDisplayDriver'
$reg = Get-ItemProperty -ErrorAction SilentlyContinue 'HKLM:\SOFTWARE\MikeTheTech\VirtualDisplayDriver'
if ($reg -and $reg.VDDPATH) { $dir = $reg.VDDPATH }
$settings = Join-Path $dir 'vdd_settings.xml'

$inf = $null
if (-not $device) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $zip = Join-Path $Work 'vdd.zip'
    "downloading $Url"
    Invoke-WebRequest -UseBasicParsing $Url -OutFile $zip
    $got = (Get-FileHash -Algorithm SHA256 $zip).Hash.ToLower()
    if ($got -ne $Sha256) { throw "the driver download has sha256 $got, want $Sha256" }
    Expand-Archive -Force $zip (Join-Path $Work 'vdd')
    $inf = (Get-ChildItem -Recurse (Join-Path $Work 'vdd') -Filter MttVDD.inf).FullName
    if (-not (Test-Path $settings)) {
        # Start from the release's own settings when it carries them.
        $shipped = Get-ChildItem -Recurse (Join-Path $Work 'vdd') -Filter vdd_settings.xml | Select-Object -First 1
        New-Item -Force -ItemType Directory $dir | Out-Null
        if ($shipped) { Copy-Item $shipped.FullName $settings }
    }
}

# The count, and the whole mode list: each mode its own entry and no global
# rates, since the driver offers every size at each global rate and fails
# every monitor past 100 modes.
if (Test-Path $settings) {
    [xml] $x = Get-Content -Raw $settings
} else {
    New-Item -Force -ItemType Directory $dir | Out-Null
    [xml] $x = "<?xml version='1.0' encoding='utf-8'?><vdd_settings><monitors><count>1</count></monitors><gpu><friendlyname>default</friendlyname></gpu><global/><resolutions/></vdd_settings>"
}
$root = $x.vdd_settings
function Child($parent, $name) {
    $n = $parent.SelectSingleNode($name)
    if (-not $n) { $n = $parent.AppendChild($x.CreateElement($name)) }
    $n
}
$before = $x.OuterXml
$countNode = Child (Child $root 'monitors') 'count'
$countNode.InnerText = "$Count"
$global = Child $root 'global'
foreach ($n in @($global.SelectNodes('g_refresh_rate'))) { [void]$global.RemoveChild($n) }
$res = Child $root 'resolutions'
foreach ($n in @($res.SelectNodes('resolution'))) { [void]$res.RemoveChild($n) }
$total = 0
foreach ($m in ($Modes -split ',' | Where-Object { $_ })) {
    $size, $hz = $m -split '@'
    $w, $h = $size -split 'x'
    $n = $res.AppendChild($x.CreateElement('resolution'))
    foreach ($kv in @(@('width', $w), @('height', $h), @('refresh_rate', $hz))) {
        $e = $n.AppendChild($x.CreateElement($kv[0])); $e.InnerText = $kv[1]
    }
    $total++
}
$changed = $x.OuterXml -ne $before

if ($changed) {
    if (Test-Path $settings) {
        $backup = "$settings.bak-" + (Get-Date -Format 'yyyyMMdd-HHmmss')
        Copy-Item $settings $backup
        "kept the old settings as $backup"
    }
    $w = New-Object System.Xml.XmlWriterSettings
    $w.Indent = $true
    $w.Encoding = New-Object System.Text.UTF8Encoding $false
    $out = [System.Xml.XmlWriter]::Create($settings, $w)
    $x.Save($out); $out.Close()
    "settings: $Count monitors, $total modes"
}
# Which entries setup added, so a later setup may drop them to make room.
($Owned -split ',' | Where-Object { $_ }) -join "`r`n" | Set-Content -Encoding ASCII (Join-Path $dir $OwnedFile)

if ($inf) {
    # The package is signed by SignPath Foundation, not Microsoft, so Windows
    # asks before trusting the publisher. Trust it for this install only.
    $cat = Join-Path (Split-Path $inf) 'mttvdd.cat'
    $sig = Get-AuthenticodeSignature $cat
    if ($sig.Status -ne 'Valid') { throw "mttvdd.cat signature: $($sig.Status) $($sig.StatusMessage)" }
    $store = New-Object Security.Cryptography.X509Certificates.X509Store 'TrustedPublisher', 'LocalMachine'
    $store.Open('ReadWrite')
    $had = $store.Certificates.Contains($sig.SignerCertificate)
    if (-not $had) { $store.Add($sig.SignerCertificate) }

    # What `devcon install MttVDD.inf Root\MttVDD` does: make a root-enumerated
    # device with the driver's hardware id, then install the driver on it.
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class RootDevice {
    [StructLayout(LayoutKind.Sequential)]
    struct SP_DEVINFO_DATA { public int cbSize; public Guid ClassGuid; public int DevInst; public IntPtr Reserved; }
    [DllImport("setupapi.dll", SetLastError = true)]
    static extern IntPtr SetupDiCreateDeviceInfoList(ref Guid cls, IntPtr hwnd);
    [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool SetupDiCreateDeviceInfoW(IntPtr set, string name, ref Guid cls, string desc, IntPtr hwnd, int flags, ref SP_DEVINFO_DATA data);
    [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool SetupDiSetDeviceRegistryPropertyW(IntPtr set, ref SP_DEVINFO_DATA data, int prop, byte[] buf, int size);
    [DllImport("setupapi.dll", SetLastError = true)]
    static extern bool SetupDiCallClassInstaller(int fn, IntPtr set, ref SP_DEVINFO_DATA data);
    [DllImport("setupapi.dll", SetLastError = true)]
    static extern bool SetupDiDestroyDeviceInfoList(IntPtr set);
    [DllImport("newdev.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool UpdateDriverForPlugAndPlayDevicesW(IntPtr hwnd, string hwid, string inf, int flags, out bool reboot);

    public static void Install(string inf, string hwid) {
        Guid display = new Guid("4D36E968-E325-11CE-BFC1-08002BE10318");
        IntPtr set = SetupDiCreateDeviceInfoList(ref display, IntPtr.Zero);
        if (set == new IntPtr(-1)) throw new System.ComponentModel.Win32Exception();
        try {
            var data = new SP_DEVINFO_DATA { cbSize = Marshal.SizeOf(typeof(SP_DEVINFO_DATA)) };
            if (!SetupDiCreateDeviceInfoW(set, "Display", ref display, null, IntPtr.Zero, 1 /* DICD_GENERATE_ID */, ref data))
                throw new System.ComponentModel.Win32Exception();
            byte[] ids = System.Text.Encoding.Unicode.GetBytes(hwid + "\0\0");
            if (!SetupDiSetDeviceRegistryPropertyW(set, ref data, 1 /* SPDRP_HARDWAREID */, ids, ids.Length))
                throw new System.ComponentModel.Win32Exception();
            if (!SetupDiCallClassInstaller(0x19 /* DIF_REGISTERDEVICE */, set, ref data))
                throw new System.ComponentModel.Win32Exception();
        } finally { SetupDiDestroyDeviceInfoList(set); }
        bool reboot;
        if (!UpdateDriverForPlugAndPlayDevicesW(IntPtr.Zero, hwid, inf, 1 /* INSTALLFLAG_FORCE */, out reboot))
            throw new System.ComponentModel.Win32Exception();
        if (reboot) throw new Exception("the driver asks for a reboot");
    }
}
'@
    try {
        [RootDevice]::Install($inf, $hwid)
    } finally {
        if (-not $had) { $store.Remove($sig.SignerCertificate) }
        $store.Close()
    }
    "installed the Virtual Display Driver"
} elseif ($changed) {
    # The driver reads its settings only when its device starts.
    pnputil /restart-device "$($device.PNPDeviceID)" | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Disable-PnpDevice -Confirm:$false -InstanceId $device.PNPDeviceID
        Enable-PnpDevice -Confirm:$false -InstanceId $device.PNPDeviceID
    }
    "restarted the driver"
}
