using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

// Plays mouse and keyboard input from the Mac on Windows. The counterpart of glide.m.
public sealed class Replay
{
    // Marks our own events, so that our hooks leave them alone.
    public static readonly IntPtr Mark = (IntPtr)0x45564E49;

    [StructLayout(LayoutKind.Sequential)] struct Point { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] struct MouseInput { public int X, Y, Data; public uint Flags, Time; public IntPtr Extra; }
    [StructLayout(LayoutKind.Sequential)] struct KeyInput { public ushort Key, Scan; public uint Flags, Time; public IntPtr Extra; }
    [StructLayout(LayoutKind.Explicit)] struct Choice { [FieldOffset(0)] public MouseInput Mouse; [FieldOffset(0)] public KeyInput Key; }
    [StructLayout(LayoutKind.Sequential)] struct Input { public uint Type; public Choice Of; }
    [DllImport("user32.dll", SetLastError = true)] static extern uint SendInput(uint count, Input[] inputs, int size);
    [DllImport("user32.dll")] static extern bool GetCursorPos(out Point p);
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int index);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromPoint(Point p, uint flags);

    const int Push = 40;
    readonly HashSet<int> keys = new HashSet<int>();
    readonly HashSet<int> owedKeys = new HashSet<int>(); int owedButtons; // released, but Windows did not take it
    readonly object gate = new object();
    int buttons, pushed; Point at; long lastPost = -1000;
    public bool Inside { get; private set; }

    static long Now() { return System.Diagnostics.Stopwatch.GetTimestamp() / (System.Diagnostics.Stopwatch.Frequency / 1000); }

    [DllImport("user32.dll")] static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
    [DllImport("user32.dll")] static extern bool CloseDesktop(IntPtr desktop);

    // Windows ignores our input on the lock screen, at UAC prompts and for windows with administrator rights.
    public static bool Blocked()
    {
        IntPtr desktop = OpenInputDesktop(0, false, 0x0100);
        if (desktop == IntPtr.Zero) return true;
        CloseDesktop(desktop);
        return Glide.ElevatedWindow();
    }

    // Sends releases again that were ignored before, so that nothing stays pressed.
    // What is held on this computer itself is left alone, it gets its own release.
    public void Settle(int[] heldKeys, int heldButtons)
    {
        lock (gate)
        {
            if ((owedKeys.Count == 0 && owedButtons == 0) || Blocked()) return;
            owedKeys.ExceptWith(heldKeys); owedButtons &= ~heldButtons;
            foreach (int scan in owedKeys) SendKey(scan, false);
            for (int b = 0; b < 5; b++) if ((owedButtons & 1 << b) != 0) SendButton(b, false);
            owedKeys.Clear(); owedButtons = 0;
        }
    }

    // height: 0 to 32767
    public void Enter(int height)
    {
        ReleaseAll();
        Inside = true;
        at.X = GetSystemMetrics(0) - 3; at.Y = (int)(height * (long)(GetSystemMetrics(1) - 1) / 32767);
        Place();
    }

    void Place()
    {
        int left = GetSystemMetrics(76), top = GetSystemMetrics(77), width = GetSystemMetrics(78), height = GetSystemMetrics(79);
        at.X = Math.Max(left, Math.Min(at.X, left + width - 1)); at.Y = Math.Max(top, Math.Min(at.Y, top + height - 1));
        // Absolute, because the Mac has applied its own acceleration already. 65536 steps over all displays.
        Mouse((int)(((at.X - left) * 65536L + width - 1) / width), (int)(((at.Y - top) * 65536L + height - 1) / height), 0, 0x0001 | 0x8000 | 0x4000);
        lastPost = Now();
    }

    // Returns the height (0 to 32767) if the pointer was pushed over the right edge, else -1.
    public int Move(int dx, int dy)
    {
        if (Now() - lastPost > 100) GetCursorPos(out at);
        int right = GetSystemMetrics(0) - 1, to = at.X + dx;
        Point beyond; beyond.X = right + 1; beyond.Y = at.Y;
        if (buttons != 0) pushed = 0;
        else if (to > right && at.X <= right && MonitorFromPoint(beyond, 0) == IntPtr.Zero)
        {
            pushed += to - right;
            if (pushed >= Push) return (int)Math.Max(0, Math.Min(32767, at.Y * 32767L / GetSystemMetrics(1)));
            to = right;
        }
        else if (dx < 0) pushed = 0;
        at.X = to; at.Y += dy;
        Place();
        return -1;
    }

    // Buttons: 0 left, 1 right, 2 middle, 3 back, 4 forward.
    public void Button(int button, bool down)
    {
        int bit = 1 << button;
        lock (gate)
        {
            if (!down && (buttons & bit) == 0) return;
            if (down) { buttons |= bit; owedButtons &= ~bit; } else buttons &= ~bit;
            SendButton(button, down);
            if (!down && Blocked()) owedButtons |= bit;
        }
    }

    static void SendButton(int button, bool down)
    {
        uint[] flags = { 0x0002, 0x0008, 0x0020, 0x0080, 0x0080 };
        Mouse(0, 0, button < 3 ? 0 : button - 2, down ? flags[button] : flags[button] << 1);
    }

    public void Wheel(int vertical, int horizontal)
    {
        if (vertical != 0) Mouse(0, 0, vertical, 0x0800);
        if (horizontal != 0) Mouse(0, 0, horizontal, 0x1000);
    }

    // scan: scan code, with 0x100 for extended keys.
    public void Key(int scan, bool down)
    {
        lock (gate)
        {
            if (down) { keys.Add(scan); owedKeys.Remove(scan); } else if (!keys.Remove(scan)) return;
            SendKey(scan, down);
            if (!down && Blocked()) owedKeys.Add(scan);
        }
    }

    static void SendKey(int scan, bool down)
    {
        var i = new Input[1]; i[0].Type = 1;
        i[0].Of.Key.Scan = (ushort)(scan & 0xFF);
        i[0].Of.Key.Flags = 0x0008u | ((scan & 0x100) != 0 ? 1u : 0) | (down ? 0 : 2u);
        // Pause and Num Lock have other codes in the hooks than on the way in, so they go as virtual keys.
        if (scan == 0x45) { i[0].Of.Key.Scan = 0; i[0].Of.Key.Key = 0x13; i[0].Of.Key.Flags = down ? 0 : 2u; }
        if (scan == 0x145) { i[0].Of.Key.Scan = 0; i[0].Of.Key.Key = 0x90; i[0].Of.Key.Flags = 1u | (down ? 0 : 2u); }
        i[0].Of.Key.Extra = Mark;
        SendInput(1, i, Marshal.SizeOf(typeof(Input)));
    }

    public void ReleaseAll()
    {
        for (int b = 0; b < 5; b++) Button(b, false);
        foreach (int scan in new List<int>(keys)) Key(scan, false);
        Inside = false; pushed = 0;
    }

    static void Mouse(int x, int y, int data, uint flags)
    {
        var i = new Input[1];
        i[0].Of.Mouse.X = x; i[0].Of.Mouse.Y = y; i[0].Of.Mouse.Data = data; i[0].Of.Mouse.Flags = flags; i[0].Of.Mouse.Extra = Mark;
        SendInput(1, i, Marshal.SizeOf(typeof(Input)));
    }
}
