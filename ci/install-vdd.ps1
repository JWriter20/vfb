# Installs the Virtual Display Driver on a fresh Windows machine without a
# prompt: CI runners, where nothing else uses the driver. Run as admin.
#
#   install-vdd.ps1 -Zip VirtualDisplayDriver-x86.Driver.Only.zip -Count 2
#
# It writes C:\VirtualDisplayDriver\vdd_settings.xml first, so do not run it
# on a machine whose settings someone chose by hand.
param(
    [Parameter(Mandatory)] [string] $Zip,
    [int] $Count = 2
)
$ErrorActionPreference = 'Stop'

$dir = Join-Path $env:RUNNER_TEMP 'vdd'
Expand-Archive -Force $Zip $dir
$inf = (Get-ChildItem -Recurse $dir -Filter MttVDD.inf).FullName
$cat = Join-Path (Split-Path $inf) 'mttvdd.cat'

# The driver reads its pool size and modes from here when it starts.
$modes = @('1280 800', '1440 900', '1920 1080') | ForEach-Object {
    $w, $h = $_ -split ' '
    "    <resolution><width>$w</width><height>$h</height><refresh_rate>60</refresh_rate></resolution>"
}
New-Item -Force -ItemType Directory C:\VirtualDisplayDriver | Out-Null
@"
<?xml version='1.0' encoding='utf-8'?>
<vdd_settings>
  <monitors><count>$Count</count></monitors>
  <gpu><friendlyname>default</friendlyname></gpu>
  <global><g_refresh_rate>60</g_refresh_rate></global>
  <resolutions>
$($modes -join "`n")
  </resolutions>
</vdd_settings>
"@ | Set-Content -Encoding utf8 C:\VirtualDisplayDriver\vdd_settings.xml

# The package is signed by SignPath Foundation, not by Microsoft, so Windows
# asks before trusting the publisher unless it is already trusted.
$sig = Get-AuthenticodeSignature $cat
if ($sig.Status -ne 'Valid') { throw "mttvdd.cat signature: $($sig.Status) $($sig.StatusMessage)" }
$store = New-Object Security.Cryptography.X509Certificates.X509Store 'TrustedPublisher', 'LocalMachine'
$store.Open('ReadWrite'); $store.Add($sig.SignerCertificate); $store.Close()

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
[RootDevice]::Install($inf, 'Root\MttVDD')

Get-PnpDevice -Class Display | Format-Table -AutoSize FriendlyName, Status, InstanceId
