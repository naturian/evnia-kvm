using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

// Scroll Lock, Scroll Lock, Enter: switch the Evnia's USB (KVM) first, then the picture. Never touches firmware.
static class Program
{
    static readonly byte[] Kvm = { 0xE2, 0xA0, 0x15 }, Input = { 0x60 };
    const byte KvmUsbC = 1, KvmUsbUp = 2, InputUsbC = 0x15;
    static byte usbUpInput = 0x0F; // DisplayPort; HDMI 1 = 11, HDMI 2 = 12

    delegate IntPtr HookProc(int code, IntPtr msg, IntPtr data);
    [DllImport("user32.dll", SetLastError = true)] static extern IntPtr SetWindowsHookExW(int id, HookProc proc, IntPtr module, uint thread);
    [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr msg, IntPtr data);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetModuleHandleW(string name);

    static bool dry, resent;
    static byte wantInput;
    static DateTime traceUntil;
    static readonly string LogFile = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "evnia-kvm.log");

    static void Log(string s)
    {
        try
        {
            if (File.Exists(LogFile) && new FileInfo(LogFile).Length > 500000) File.Delete(LogFile);
            File.AppendAllText(LogFile, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss.fff ") + (dry ? "[dry] " : "") + s + Environment.NewLine);
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    static void Write(EvniaDdc m, byte value, byte[] code, string what)
    {
        Log(what + " = " + value.ToString("X2"));
        if (!dry) { m.Set(value, code); Thread.Sleep(150); }
    }

    static void SetKvm(EvniaDdc m, byte value)
    {
        for (int i = 0; i < 3; i++)
        {
            Write(m, value, Kvm, "KVM");
            if (dry || m.Get(Kvm)[9] == value) return;
        }
        throw new InvalidOperationException("KVM did not accept the value; picture left unchanged");
    }

    static void Toggle()
    {
        try
        {
            var m = EvniaDdc.Open();
            byte kvm = m.Get(Kvm)[9];
            // Each computer may read its own input as active, so only the KVM value tells the direction.
            bool toUsbC = kvm != KvmUsbC;
            Log("Hotkey, KVM=" + kvm + ", target=" + (toUsbC ? "USB C" : "USB Up"));
            SetKvm(m, toUsbC ? KvmUsbC : KvmUsbUp);
            wantInput = toUsbC ? InputUsbC : usbUpInput;
            Write(m, wantInput, Input, "Input");
            resent = false; traceUntil = DateTime.UtcNow.AddSeconds(30);
        }
        catch (Exception e) { Log("Error: " + e.Message); System.Media.SystemSounds.Hand.Play(); }
    }

    // For 30 s after a hotkey: log the real monitor state and resend the input once if it did not change.
    static void Trace()
    {
        if (dry || DateTime.UtcNow > traceUntil) return;
        try
        {
            var m = EvniaDdc.Open();
            byte input = m.Get(Input)[9], kvm = m.Get(Kvm)[9];
            Log("After switch: input=" + input.ToString("X2") + " KVM=" + kvm);
            byte wantKvm = wantInput == InputUsbC ? KvmUsbC : KvmUsbUp;
            if (kvm != wantKvm) { traceUntil = DateTime.MinValue; return; } // changed elsewhere meanwhile
            if (input != wantInput && !resent) { resent = true; Write(m, wantInput, Input, "Input again"); }
        }
        catch (Exception e) { Log("After switch: " + e.Message); }
    }

    static readonly HotkeySequence sequence = new HotkeySequence();
    static readonly AutoResetEvent pressed = new AutoResetEvent(false);
    static readonly HookProc hook = OnKey; // keep alive for the native side

    // Must return fast: all DDC work happens on the worker thread. Keys are never stored or logged.
    static IntPtr OnKey(int code, IntPtr msg, IntPtr data)
    {
        if (code == 0)
        {
            int m = (int)msg, vk = Marshal.ReadInt32(data);
            bool hide = sequence.Key(vk, m == 0x0100 || m == 0x0104, Environment.TickCount & 0x7FFFFFFF);
            if (sequence.Fired) pressed.Set();
            if (hide) return (IntPtr)1;
        }
        return CallNextHookEx(IntPtr.Zero, code, msg, data);
    }

    static void Work()
    {
        while (true)
        {
            try { if (pressed.WaitOne(2000)) Toggle(); else Trace(); }
            catch (Exception e) { Log("Worker: " + e.Message); }
        }
    }

    [STAThread]
    static int Main(string[] args)
    {
        dry = Array.IndexOf(args, "--dry-run") >= 0;
        if (Array.IndexOf(args, "--hdmi1") >= 0) usbUpInput = 0x11;
        if (Array.IndexOf(args, "--hdmi2") >= 0) usbUpInput = 0x12;
        if (Array.IndexOf(args, "--status") >= 0)
        {
            try
            {
                var m = EvniaDdc.Open();
                Log("Status: KVM=" + m.Get(Kvm)[9] + " input=" + m.Get(Input)[9].ToString("X2"));
                return 0;
            }
            catch (Exception e) { Log("Status error: " + e.Message); return 1; }
        }
        if (Array.IndexOf(args, "--toggle") >= 0) { Toggle(); return 0; }
        bool first;
        using (new Mutex(true, "EvniaKvmHotkey", out first))
        {
            if (!first) return 2;
            if (SetWindowsHookExW(13, hook, GetModuleHandleW(null), 0) == IntPtr.Zero)
            { Log("Keyboard hook failed: " + Marshal.GetLastWin32Error()); return 3; }
            var t = new Thread(Work); t.IsBackground = true; t.Start();
            Log("Started, waiting for Scroll Lock, Scroll Lock, Enter");
            Application.Run();
        }
        return 0;
    }
}
