using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

// Never touches firmware. After pressing Scroll Lock twice:
//   Enter     switch USB (KVM) first, then the picture; while the screen is split, only USB
//   K, Enter  switch only USB
//   P, Enter  split the screen (PBP) or show one picture again
static class Program
{
    static readonly byte[] Kvm = { 0xE2, 0xA0, 0x15 }, Input = { 0x60 };
    // Order, values and pauses for PBP follow Philips' own program, as documented by the project "mando".
    static readonly byte[] Mode = { 0xA5 }, SizePlace = { 0xEC }, Apply = { 0xA4 };
    const int KvmUsbC = 1, KvmUsbUp = 2, InputUsbC = 0x15;
    const int ModeOff = 0, ModePbp = 0x200, FirstSizePlace = 0x0101, ApplyValue = 0xFFFF;
    const int StepMs = 150, AfterKvmMs = 600; // the monitor ignores commands shortly after a KVM change
    static int usbUpInput = 0x0F; // DisplayPort; HDMI 1 = 11, HDMI 2 = 12

    delegate IntPtr HookProc(int code, IntPtr msg, IntPtr data);
    [DllImport("user32.dll", SetLastError = true)] static extern IntPtr SetWindowsHookExW(int id, HookProc proc, IntPtr module, uint thread);
    [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr msg, IntPtr data);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetModuleHandleW(string name);

    static bool dry, resent;
    static Peer peer;
    static int wantMode, wantKvm, wantInput; // the wanted value of Input; only its low byte counts with one picture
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

    static void Write(EvniaDdc m, int value, byte[] code, string what)
    {
        Log(what + " = " + value.ToString("X2"));
        if (!dry) { m.Set(value, code); Thread.Sleep(StepMs); }
    }

    // Another program on the same channel (such as Evnia Precision Center) can mix its replies into ours,
    // and all manufacturer codes answer as "E2". So accept only a plausible value that is read twice in a row.
    static int ReadKvm(EvniaDdc m)
    {
        int last = -1;
        for (int i = 0; i < 12; i++)
        {
            int value = -1;
            try
            {
                var reply = m.Get(Kvm);
                int max = reply[6] << 8 | reply[7], current = reply[8] << 8 | reply[9];
                if (max == KvmUsbUp && current <= KvmUsbUp) value = current;
            }
            catch (InvalidOperationException) { }
            if (value >= 0 && value == last) return value;
            last = value;
            Thread.Sleep(120);
        }
        throw new InvalidOperationException("KVM value could not be read reliably. Is Evnia Precision Center running?");
    }

    static void SetKvm(EvniaDdc m, int value)
    {
        for (int i = 0; i < 2; i++)
        {
            Write(m, value, Kvm, "KVM");
            if (dry) return;
            Thread.Sleep(AfterKvmMs);
            if (ReadKvm(m) == value) return;
        }
        throw new InvalidOperationException("KVM did not accept the value; picture left unchanged");
    }

    // The same input has another number when it is the second picture.
    static int AsSecond(int input) { return input == 0x11 || input == 0x12 ? input + 0x10 : input + 0x20; }

    static void WriteLayout(EvniaDdc m, int mode, int input)
    {
        Write(m, mode, Mode, "Mode");
        Write(m, FirstSizePlace, SizePlace, "Size and place");
        Write(m, input, Input, "Input");
        Write(m, ApplyValue, Apply, "Apply");
    }

    static void Expect(int mode, int input, int kvm)
    {
        wantMode = mode; wantInput = input; wantKvm = kvm;
        resent = false; traceUntil = DateTime.UtcNow.AddSeconds(30);
    }

    static void Run(HotkeyAction action)
    {
        try
        {
            var m = EvniaDdc.Open();
            int kvm = ReadKvm(m), mode = m.Value(Mode);
            Log("Hotkey " + action + ", KVM=" + kvm + ", mode=" + mode.ToString("X3"));
            traceUntil = DateTime.MinValue;
            if (action == HotkeyAction.Split)
            {
                if (mode == ModeOff)
                {
                    // Main picture: the computer on "USB Up", second picture: USB-C. USB stays where it is.
                    int both = usbUpInput | AsSecond(InputUsbC) << 8;
                    if ((m.Value(Input) & 0xFF) != usbUpInput)
                    {
                        // Splitting while USB-C fills the screen can leave this half black, so show the main picture first.
                        Write(m, both, Input, "Input");
                        Write(m, ApplyValue, Apply, "Apply");
                        if (!dry) { Thread.Sleep(2500); m = EvniaDdc.Open(); }
                    }
                    WriteLayout(m, ModePbp, both);
                    Expect(ModePbp, both, kvm);
                }
                else
                {
                    // Keep the computer that has keyboard and mouse.
                    int one = kvm == KvmUsbC ? InputUsbC | AsSecond(usbUpInput) << 8 : usbUpInput | AsSecond(InputUsbC) << 8;
                    WriteLayout(m, ModeOff, one);
                    Expect(ModeOff, one, kvm);
                }
                return;
            }
            // Each computer may read its own input as active, so only the KVM value tells the direction.
            bool toUsbC = kvm != KvmUsbC;
            SetKvm(m, toUsbC ? KvmUsbC : KvmUsbUp);
            if (action == HotkeyAction.UsbOnly || mode != ModeOff) return;
            int input = toUsbC ? InputUsbC : usbUpInput;
            Write(m, input, Input, "Input");
            Expect(ModeOff, input, toUsbC ? KvmUsbC : KvmUsbUp);
        }
        catch (Exception e) { Log("Error: " + e.Message); System.Media.SystemSounds.Hand.Play(); }
    }

    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)] static extern int CM_Get_Device_ID_List_SizeW(out int length, string filter, uint flags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)] static extern int CM_Get_Device_ID_ListW(string filter, char[] buffer, int length, uint flags);

    // The Ambiglow controller sits behind the monitor's hub, so it is present exactly where USB is.
    static bool UsbHere()
    {
        const uint presentUsb = 0x101; // CM_GETIDLIST_FILTER_PRESENT | CM_GETIDLIST_FILTER_ENUMERATOR
        int length;
        if (CM_Get_Device_ID_List_SizeW(out length, "USB", presentUsb) != 0 || length == 0) return true; // unknown: do nothing
        var buffer = new char[length];
        if (CM_Get_Device_ID_ListW("USB", buffer, length, presentUsb) != 0) return true;
        return new string(buffer).IndexOf(@"USB\VID_0CF2&PID_B201", StringComparison.OrdinalIgnoreCase) >= 0;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct DisplayMode
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Device;
        public ushort SpecVersion, DriverVersion, Size, DriverExtra;
        public uint Fields;
        public int X, Y;
        public uint Orientation, FixedOutput;
        public short Color, Duplex, YResolution, TTOption, Collate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Form;
        public ushort LogPixels;
        public uint Bits, Width, Height, Flags, Frequency, IcmMethod, IcmIntent, Media, Dither, Reserved1, Reserved2, PanningWidth, PanningHeight;
    }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplaySettingsW(string device, int mode, ref DisplayMode result);
    [DllImport("user32.dll")] static extern void mouse_event(uint flags, int x, int y, uint data, UIntPtr extra);
    [DllImport("kernel32.dll")] static extern uint SetThreadExecutionState(uint state);
    static bool keepingAwake;

    // Windows turns the display off without input. In split screen that makes this half black while somebody works on the
    // other one. So keep it on as long as the screen is split and USB is away. Must always run on the same thread.
    static void KeepHalfVisible()
    {
        const uint continuous = 0x80000000, displayRequired = 2;
        var mode = new DisplayMode(); mode.Size = (ushort)Marshal.SizeOf(typeof(DisplayMode));
        // In split screen the monitor offers only 2560 x 1440. This check needs no monitor access.
        bool split = EnumDisplaySettingsW(null, -1, ref mode) && mode.Width == 2560 && mode.Height == 1440;
        bool wanted = split && !UsbHere();
        if (wanted == keepingAwake) return;
        keepingAwake = wanted;
        SetThreadExecutionState(wanted ? continuous | displayRequired : continuous);
        if (!wanted) return;
        // The display may be off already, and only input turns it on again.
        mouse_event(1, 1, 0, 0, UIntPtr.Zero);
        mouse_event(1, -1, 0, 0, UIntPtr.Zero);
    }

    static readonly Watchdog watchdog = new Watchdog();

    static long lastWatch, pausedSince, lastLook;
    static bool lookedHere = true;

    // Windows can miss that the hub was switched away and keep showing the devices. That is good enough while the other
    // computer answers. Once it is silent, ask the monitor instead.
    static bool UsbReallyHere(long now)
    {
        long silence = watchdog.Silence(now);
        if (silence == 0) { lastLook = 0; return lookedHere = UsbHere(); }
        if (lastLook != 0 && now - lastLook < (silence < 120000 ? 5000 : 30000)) return lookedHere;
        lastLook = now;
        try { lookedHere = ReadKvm(EvniaDdc.Open()) != KvmUsbC; } catch (InvalidOperationException) { }
        return lookedHere;
    }
    static int failures;

    static void Watch()
    {
        if (peer == null) return;
        long now = System.Diagnostics.Stopwatch.GetTimestamp() / (System.Diagnostics.Stopwatch.Frequency / 1000);
        // Windows does not report every wake-up, but a gap shows it. A shutdown can also be cancelled.
        if (!peer.Paused) pausedSince = now;
        else if ((lastWatch != 0 && now - lastWatch > 15000) || now - pausedSince > 120000) peer.Resume();
        lastWatch = now;
        if (peer.Paused) return;
        bool contact = peer.TakeContact();
        if (contact) failures = 0;
        if (peer.TakeNetworkLost() && watchdog.Counting(now)) watchdog.Restart(now);
        if (!watchdog.Tick(now, contact, peer.TakeClosed(), UsbReallyHere(now))) return;
        if (!Peer.OwnNetworkWorks()) { watchdog.Undo(now); return; }
        try
        {
            var m = EvniaDdc.Open();
            if (ReadKvm(m) != KvmUsbC) return; // USB is assigned to this computer already
            Log("Other computer has been silent for 30 s, fetching USB and picture");
            int mode = m.Value(Mode), input = usbUpInput;
            if (mode == ModeOff) Expect(ModeOff, input, KvmUsbUp); // lets Trace() repeat a picture change that got lost
            SetKvm(m, KvmUsbUp);
            if (mode == ModeOff) Write(m, input, Input, "Input");
        }
        catch (Exception e)
        {
            Log("Fetching back failed: " + e.Message);
            if (++failures < 5) watchdog.Undo(now);
        }
    }

    // After a change of the picture: check that it arrived, and send it once more if not.
    // Stops for good once it was right, or when USB was switched meanwhile: then the user has moved on.
    static void Trace()
    {
        if (dry || DateTime.UtcNow > traceUntil) return;
        try
        {
            var m = EvniaDdc.Open();
            int kvm = ReadKvm(m), input = m.Value(Input), mode = m.Value(Mode);
            Log("After change: input=" + input.ToString("X4") + " mode=" + mode.ToString("X3") + " KVM=" + kvm);
            if (kvm != wantKvm) { traceUntil = DateTime.MinValue; return; }
            bool inputOk = wantMode == ModeOff ? (input & 0xFF) == (wantInput & 0xFF) : input == wantInput;
            if ((inputOk && mode == wantMode) || resent)
            {
                traceUntil = DateTime.MinValue;
                if (peer != null && (mode == ModePbp || (input & 0xFF) == InputUsbC)) peer.WakeOtherDisplay();
                return;
            }
            resent = true;
            Log("Not as wanted, sending once more");
            if (mode != wantMode || wantMode != ModeOff) WriteLayout(m, wantMode, wantInput);
            else Write(m, wantInput, Input, "Input");
        }
        catch (Exception e) { Log("After change: " + e.Message); }
    }

    static readonly HotkeySequence sequence = new HotkeySequence();
    static readonly AutoResetEvent pressed = new AutoResetEvent(false);
    static volatile HotkeyAction requested;
    static readonly HookProc hook = OnKey; // keep alive for the native side

    // Must return fast: all DDC work happens on the worker thread. Keys are never stored or logged.
    static IntPtr OnKey(int code, IntPtr msg, IntPtr data)
    {
        if (code == 0)
        {
            int m = (int)msg, vk = Marshal.ReadInt32(data);
            bool hide = sequence.Key(vk, m == 0x0100 || m == 0x0104, Environment.TickCount & 0x7FFFFFFF);
            if (sequence.Fired != HotkeyAction.None) { requested = sequence.Fired; pressed.Set(); }
            if (hide) return (IntPtr)1;
        }
        return CallNextHookEx(IntPtr.Zero, code, msg, data);
    }

    static void Work()
    {
        while (true)
        {
            try { if (pressed.WaitOne(2000)) Run(requested); else { Trace(); Watch(); KeepHalfVisible(); } }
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
                Log("Status: KVM=" + ReadKvm(m) + " input=" + m.Value(Input).ToString("X4") + " mode=" + m.Value(Mode).ToString("X3"));
                return 0;
            }
            catch (Exception e) { Log("Status error: " + e.Message); return 1; }
        }
        if (Array.IndexOf(args, "--toggle") >= 0) { Run(HotkeyAction.Switch); return 0; }
        if (Array.IndexOf(args, "--usb") >= 0) { Run(HotkeyAction.UsbOnly); return 0; }
        if (Array.IndexOf(args, "--split") >= 0) { Run(HotkeyAction.Split); return 0; }
        bool first;
        using (new Mutex(true, "EvniaKvmHotkey", out first))
        {
            if (!first) return 2;
            if (SetWindowsHookExW(13, hook, GetModuleHandleW(null), 0) == IntPtr.Zero)
            { Log("Keyboard hook failed: " + Marshal.GetLastWin32Error()); return 3; }
            int p = Array.IndexOf(args, "--watch");
            if (p >= 0 && p + 1 < args.Length)
            {
                peer = new Peer(args[p + 1].Split(','), Log);
                Microsoft.Win32.SystemEvents.PowerModeChanged += delegate(object o, Microsoft.Win32.PowerModeChangedEventArgs e)
                {
                    if (e.Mode == Microsoft.Win32.PowerModes.Suspend) peer.Pause();
                    if (e.Mode == Microsoft.Win32.PowerModes.Resume) peer.Resume();
                };
                Microsoft.Win32.SystemEvents.SessionEnding += delegate { peer.Pause(); };
            }
            var t = new Thread(Work); t.IsBackground = true; t.Start();
            Log("Started, waiting for Scroll Lock, Scroll Lock, then Enter, K Enter or P Enter");
            Application.Run();
        }
        return 0;
    }
}
