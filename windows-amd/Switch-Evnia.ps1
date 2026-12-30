<#
.SYNOPSIS
  Switches the KVM and the video input of a Philips Evnia 49M2C8900 from a
  computer with AMD graphics.

.DESCRIPTION
  Sends DDC/CI commands (the monitor control channel in the video cable)
  through the installed AMD display driver (atiadlxx.dll).
  USB is switched first, then the picture, so that a sleeping computer can be
  woken with mouse or keyboard.

  With -Listen the script keeps running and waits for the key sequence
  Scroll Lock, Scroll Lock, Enter (as on ATEN KVM switches). For this it uses a
  Windows keyboard hook. Keys are only compared with this sequence; they are
  never stored, logged or sent anywhere. Without -Listen there is no hook.

  The script does not use the network and does not need administrator rights.

.EXAMPLE
  .\Switch-Evnia.ps1                 Only shows the current state (default).
.EXAMPLE
  .\Switch-Evnia.ps1 -To UsbUp       USB to "USB Up", picture to DisplayPort.
.EXAMPLE
  .\Switch-Evnia.ps1 -To UsbC        USB to "USB C", picture to USB-C.
.EXAMPLE
  .\Switch-Evnia.ps1 -Listen -To UsbUp
  Waits for the key sequence and then switches to "USB Up" / DisplayPort.
.EXAMPLE
  .\Switch-Evnia.ps1 -To UsbUp -UsbUpInput Hdmi1
  For a computer that uses HDMI 1 for the picture.
#>
[CmdletBinding()]
param(
    [ValidateSet('Status', 'UsbUp', 'UsbC')]
    [string]$To = 'Status',
    [switch]$Listen,

    # Video input of the computer on "USB Up".
    [ValidateSet('DisplayPort', 'Hdmi1', 'Hdmi2')]
    [string]$UsbUpInput = 'DisplayPort'
)

$ErrorActionPreference = 'Stop'

$source = @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;

public sealed class EvniaAmd : IDisposable
{
    const string Dll = "atiadlxx.dll";
    delegate IntPtr Alloc(int size);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
    struct DisplayInfo
    {
        public int LogicalIndex, PhysicalIndex, LogicalAdapter, PhysicalAdapter;
        public int ControllerIndex;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string Name;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string Manufacturer;
        public int Type, OutputType, Connector, InfoMask, InfoValue;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct EdidData
    {
        public int Size, Flag, EdidSize, BlockIndex;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 256)] public byte[] Data;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 4)] public int[] Reserved;
    }

    [DllImport(Dll)] static extern int ADL2_Main_Control_Create(Alloc alloc, int connectedOnly, out IntPtr context);
    [DllImport(Dll)] static extern int ADL2_Main_Control_Destroy(IntPtr context);
    [DllImport(Dll)] static extern int ADL2_Adapter_NumberOfAdapters_Get(IntPtr context, out int count);
    [DllImport(Dll)] static extern int ADL2_Display_DisplayInfo_Get(IntPtr context, int adapter, out int count, out IntPtr info, int forceDetect);
    [DllImport(Dll)] static extern int ADL2_Display_EdidData_Get(IntPtr context, int adapter, int display, ref EdidData edid);
    [DllImport(Dll)] static extern int ADL2_Display_DDCBlockAccess_Get(IntPtr context, int adapter, int display, int option, int command,
        int sendLength, byte[] send, ref int receiveLength, byte[] receive);

    static readonly Alloc Allocator = delegate(int size) { return Marshal.AllocHGlobal(size); };

    IntPtr context;
    int adapter, display;

    public static EvniaAmd Open()
    {
        EvniaAmd m = new EvniaAmd();
        int result = ADL2_Main_Control_Create(Allocator, 1, out m.context);
        if (result != 0) throw new InvalidOperationException("AMD driver interface could not be opened, code " + result);
        try
        {
            if (m.Find()) return m;
            throw new InvalidOperationException("Evnia 49M2C8900 not found on the AMD graphics adapter");
        }
        catch { m.Dispose(); throw; }
    }

    bool Find()
    {
        int adapters;
        if (ADL2_Adapter_NumberOfAdapters_Get(context, out adapters) != 0) return false;
        for (int a = 0; a < adapters; a++)
        {
            int count; IntPtr list;
            if (ADL2_Display_DisplayInfo_Get(context, a, out count, out list, 0) != 0 || list == IntPtr.Zero) continue;
            try
            {
                for (int i = 0; i < count; i++)
                {
                    IntPtr item = new IntPtr(list.ToInt64() + (long)i * Marshal.SizeOf(typeof(DisplayInfo)));
                    DisplayInfo d = (DisplayInfo)Marshal.PtrToStructure(item, typeof(DisplayInfo));
                    if (d.LogicalAdapter != a || (d.InfoValue & 1) == 0) continue;
                    if (!IsEvnia(a, d.LogicalIndex)) continue;
                    adapter = a; display = d.LogicalIndex;
                    return true;
                }
            }
            finally { Marshal.FreeHGlobal(list); }
        }
        return false;
    }

    bool IsEvnia(int a, int d)
    {
        EdidData e = new EdidData();
        e.Data = new byte[256]; e.Reserved = new int[4];
        e.Size = Marshal.SizeOf(typeof(EdidData));
        if (ADL2_Display_EdidData_Get(context, a, d, ref e) != 0) return false;
        // EDID manufacturer PHL, product C310
        return e.Data[8] == 0x41 && e.Data[9] == 0x0C && e.Data[10] == 0x10 && e.Data[11] == 0xC3;
    }

    // Host-to-monitor message: address, source, length, payload, checksum.
    public static byte[] Frame(byte[] payload)
    {
        byte[] f = new byte[payload.Length + 4];
        f[0] = 0x6E; f[1] = 0x51; f[2] = (byte)(0x80 | payload.Length);
        Array.Copy(payload, 0, f, 3, payload.Length);
        byte sum = 0;
        for (int i = 0; i < f.Length - 1; i++) sum ^= f[i];
        f[f.Length - 1] = sum;
        return f;
    }

    public static byte[] GetFrame(byte[] code)
    {
        byte[] p = new byte[code.Length + 1];
        p[0] = 0x01; Array.Copy(code, 0, p, 1, code.Length);
        return Frame(p);
    }

    public static byte[] SetFrame(byte[] code, byte value)
    {
        byte[] p = new byte[code.Length + 3];
        p[0] = 0x03; Array.Copy(code, 0, p, 1, code.Length);
        p[p.Length - 1] = value;
        return Frame(p);
    }

    public static bool IsValidReply(byte[] r, byte[] code)
    {
        if (r.Length != 11 || r[0] != 0x6E || r[1] != 0x88 || r[2] != 0x02 || r[3] != 0x00 || r[4] != code[0]) return false;
        byte sum = 0x50;
        foreach (byte b in r) sum ^= b;
        return sum == 0;
    }

    public byte Get(byte[] code)
    {
        string last = "";
        for (int attempt = 0; attempt < 4; attempt++)
        {
            int none = 0;
            byte[] request = GetFrame(code);
            int result = ADL2_Display_DDCBlockAccess_Get(context, adapter, display, 0, 0, request.Length, request, ref none, null);
            Thread.Sleep(60);
            byte[] reply = new byte[11];
            int length = reply.Length;
            if (result == 0)
                result = ADL2_Display_DDCBlockAccess_Get(context, adapter, display, 0, 0, 1, new byte[] { 0x6F }, ref length, reply);
            if (result == 0 && IsValidReply(reply, code)) return reply[9];
            last = "code " + result + ", reply " + BitConverter.ToString(reply);
            Thread.Sleep(150);
        }
        throw new InvalidOperationException("No valid answer from the monitor: " + last);
    }

    public void Set(byte[] code, byte value)
    {
        int none = 0;
        byte[] message = SetFrame(code, value);
        int result = ADL2_Display_DDCBlockAccess_Get(context, adapter, display, 0, 0, message.Length, message, ref none, null);
        if (result != 0) throw new InvalidOperationException("Command was not accepted by the AMD driver, code " + result);
        Thread.Sleep(120);
    }

    // USB first. The picture only follows once the monitor confirms the KVM port.
    public void SwitchTo(byte kvm, byte input)
    {
        byte[] kvmCode = { 0xE2, 0xA0, 0x15 }, inputCode = { 0x60 };
        for (int attempt = 0; attempt < 3; attempt++)
        {
            Set(kvmCode, kvm);
            if (Get(kvmCode) == kvm) { Set(inputCode, input); return; }
        }
        throw new InvalidOperationException("The monitor did not confirm the KVM port. The picture was not switched.");
    }

    public void Dispose()
    {
        if (context != IntPtr.Zero) { ADL2_Main_Control_Destroy(context); context = IntPtr.Zero; }
    }
}

// ATEN-style sequence: Scroll Lock, Scroll Lock, Enter. Keeps no key history.
public sealed class HotkeySequence
{
    public const int Scroll = 0x91, Enter = 0x0D;
    const int DoubleTapMs = 600, EnterMs = 2000;
    int taps; long last; bool scrollDown, swallowUp;
    public bool Fired { get; private set; }
    public bool Armed { get { return taps == 2; } }

    // Returns true when the key event must be hidden from other programs.
    public bool Key(int vk, bool down, long ms)
    {
        Fired = false;
        if (!down)
        {
            if (vk == Scroll) scrollDown = false;
            if (vk == Enter && swallowUp) { swallowUp = false; return true; }
            return false;
        }
        if (vk == Enter && swallowUp) return true; // auto-repeat of the consumed Enter
        if (vk == Scroll)
        {
            if (scrollDown) return false; // auto-repeat
            scrollDown = true;
            taps = taps == 1 && ms - last <= DoubleTapMs ? 2 : 1;
            last = ms;
            return false;
        }
        bool hit = vk == Enter && taps == 2 && ms - last <= EnterMs;
        taps = 0;
        if (hit) { Fired = true; swallowUp = true; }
        return hit;
    }
}

// Waits for the key sequence. The hook only feeds HotkeySequence, which keeps no key history.
public static class EvniaListener
{
    delegate IntPtr HookProc(int code, IntPtr msg, IntPtr data);
    [StructLayout(LayoutKind.Sequential)]
    struct Msg { public IntPtr Window; public uint Id; public IntPtr W, L; public uint Time; public int X, Y; public uint Private; }

    [DllImport("user32.dll", SetLastError = true)] static extern IntPtr SetWindowsHookExW(int id, HookProc proc, IntPtr module, uint thread);
    [DllImport("user32.dll")] static extern bool UnhookWindowsHookEx(IntPtr hook);
    [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr msg, IntPtr data);
    [DllImport("user32.dll")] static extern int GetMessageW(out Msg msg, IntPtr window, uint min, uint max);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetModuleHandleW(string name);

    static readonly HotkeySequence sequence = new HotkeySequence();
    static readonly AutoResetEvent pressed = new AutoResetEvent(false);
    static readonly HookProc hook = OnKey; // keep alive for the native side
    static byte kvm, input;
    static string logFile;

    static void Log(string text)
    {
        try
        {
            if (File.Exists(logFile) && new FileInfo(logFile).Length > 200000) File.Delete(logFile);
            File.AppendAllText(logFile, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss ") + text + Environment.NewLine);
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    // Must return fast: the monitor is addressed on the worker thread.
    static IntPtr OnKey(int code, IntPtr msg, IntPtr data)
    {
        if (code == 0)
        {
            int m = (int)msg;
            bool hide = sequence.Key(Marshal.ReadInt32(data), m == 0x0100 || m == 0x0104, Environment.TickCount & 0x7FFFFFFF);
            if (sequence.Fired) pressed.Set();
            if (hide) return (IntPtr)1;
        }
        return CallNextHookEx(IntPtr.Zero, code, msg, data);
    }

    static void Work()
    {
        while (true)
        {
            pressed.WaitOne();
            try
            {
                using (EvniaAmd monitor = EvniaAmd.Open()) monitor.SwitchTo(kvm, input);
                Log("Switched: KVM " + kvm + ", input " + input.ToString("X2"));
            }
            catch (Exception e) { Log("Error: " + e.Message); }
        }
    }

    public static void Run(byte targetKvm, byte targetInput, string log)
    {
        kvm = targetKvm; input = targetInput; logFile = log;
        bool first;
        using (new Mutex(true, "EvniaKvmListener", out first))
        {
            if (!first) throw new InvalidOperationException("The listener is already running.");
            IntPtr handle = SetWindowsHookExW(13, hook, GetModuleHandleW(null), 0);
            if (handle == IntPtr.Zero) throw new InvalidOperationException("Keyboard hook failed, code " + Marshal.GetLastWin32Error());
            try
            {
                Thread worker = new Thread(Work); worker.IsBackground = true; worker.Start();
                Log("Started, waiting for Scroll Lock, Scroll Lock, Enter");
                Msg message;
                while (GetMessageW(out message, IntPtr.Zero, 0, 0) > 0) { }
            }
            finally { UnhookWindowsHookEx(handle); }
        }
    }
}
'@

if (-not [Environment]::Is64BitProcess) { throw 'Please use the 64-bit PowerShell.' }
if (-not ('EvniaAmd' -as [type])) { Add-Type -TypeDefinition $source }

[byte[]]$kvmCode   = 0xE2, 0xA0, 0x15   # 0 = Auto, 1 = USB C, 2 = USB Up
[byte[]]$inputCode = , 0x60             # 0F = DisplayPort, 11/12 = HDMI 1/2, 15 = USB-C
$kvmNames = @{ 0 = 'Auto'; 1 = 'USB C'; 2 = 'USB Up' }

if (-not (Test-Path (Join-Path $env:SystemRoot 'System32\atiadlxx.dll'))) {
    throw 'AMD display driver (atiadlxx.dll) not found on this computer.'
}

if ($Listen -and $To -eq 'Status') { $To = 'UsbUp' }
if ($To -eq 'UsbC') { $kvm = 1; $videoInput = 0x15 } else {
    $kvm = 2
    $videoInput = @{ DisplayPort = 0x0F; Hdmi1 = 0x11; Hdmi2 = 0x12 }[$UsbUpInput]
}

if ($Listen) {
    [EvniaListener]::Run($kvm, $videoInput, (Join-Path $PSScriptRoot 'evnia-kvm.log'))
    return
}

$monitor = [EvniaAmd]::Open()
try {
    if ($To -eq 'Status') {
        $kvm = [int]$monitor.Get($kvmCode)
        'KVM:   {0} ({1})' -f $kvm, $kvmNames[$kvm]
        'Input: {0:X2}' -f $monitor.Get($inputCode)
        return
    }

    $monitor.SwitchTo($kvm, $videoInput)
    'Switched: KVM {0}, input {1:X2}' -f $kvmNames[$kvm], $videoInput
}
finally {
    $monitor.Dispose()
}
