using System;
using System.Collections.Generic;
using System.IO;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Threading;

// Moves the mouse over the middle of the split screen onto the Mac, and from there back again. Mouse and keyboard stay
// connected to the computer they are on, their input is sent over an encrypted connection. If they are on the Mac, it is
// the other way round and Replay plays their input here. Active only while the screen is split.
public sealed class Glide
{
    public const int Port = 52849;
    const int Push = 40;             // pixels to push against the edge, so that nobody crosses by accident
    const int SilentMs = 1500, BeatMs = 400;

    [StructLayout(LayoutKind.Sequential)] struct Point { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] struct Rect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] static extern bool GetCursorPos(out Point p);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern bool GetClipCursor(out Rect r);
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int index);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromPoint(Point p, uint flags);
    [DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint ms);
    [DllImport("winmm.dll")] static extern uint timeEndPeriod(uint ms);

    readonly string[] hosts; readonly byte[] key; readonly Action<string> log;
    readonly object gate = new object();
    readonly AutoResetEvent wake = new AutoResetEvent(false);
    readonly List<byte> queue = new List<byte>();
    readonly HashSet<int> localKeys = new HashSet<int>(), remoteKeys = new HashSet<int>();
    int localButtons, remoteButtons; // bit masks
    int moveX, moveY, pushed; Point parked;
    bool remote; volatile bool splitScreen, ready; long lastHeard;
    readonly Replay replay = new Replay(); // used only by the receiving thread
    volatile bool visited;               // the Mac controls this computer
    volatile bool ownInput;              // mouse or keyboard of this computer were used meanwhile
    readonly Timer settle;

    public Glide(string[] hosts, byte[] key, Action<string> log)
    {
        this.hosts = hosts; this.key = key; this.log = log;
        settle = new Timer(delegate { Settle(); }, null, 300, 300);
        var t = new Thread(Connect); t.IsBackground = true; t.Start();
    }

    public bool Remote { get { lock (gate) return remote; } }
    public bool Visited { get { return visited; } }
    public void OwnInput() { if (visited) ownInput = true; }

    // Called regularly by the worker thread.
    public void SetSplit(bool split) { splitScreen = split; if (!split) Leave(null); }

    static long Now() { return System.Diagnostics.Stopwatch.GetTimestamp() / (System.Diagnostics.Stopwatch.Frequency / 1000); }

    // ---- Input. Called from the hooks, so it must return fast. The result says whether Windows must not see the event.

    public bool MouseMove(int x, int y)
    {
        lock (gate)
        {
            if (remote)
            {
                if (Now() - lastHeard > SilentMs) { LeaveLocked(null); return false; }
                // The hook reports the position the cursor would get. As the move is hidden, it stays where it is.
                Point at; GetCursorPos(out at);
                moveX += x - at.X; moveY += y - at.Y;
                wake.Set();
                return true;
            }
            int right = GetSystemMetrics(0) - 1;
            if (x < right || !splitScreen) { pushed = 0; return false; }
            Point now; GetCursorPos(out now);
            pushed += Math.Max(0, x - Math.Max(now.X, right - 1));
            if (pushed < Push) return false;
            string obstacle = Obstacle() ?? (FreeEdge(right, y) ? null : "another display or a program keeps the pointer here");
            if (obstacle != null) { pushed = 0; Refused(obstacle); return false; }
            Enter(y);
            return true;
        }
    }

    // Changes sides without the edge. Returns false if that is not possible now.
    public bool Toggle()
    {
        lock (gate)
        {
            if (remote) { LeaveLocked(null); return true; }
            string obstacle = Obstacle();
            if (obstacle != null) { Refused(obstacle); return false; }
            Point now; GetCursorPos(out now);
            Enter(now.Y);
            return true;
        }
    }

    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int key);

    // Why the pointer cannot go to the Mac now, or null. Call with the lock held.
    string Obstacle()
    {
        if (!splitScreen) return "the screen is not split";
        if (!ready) return "the Mac is not connected or has no Accessibility permission";
        if (visited) return "the Mac is controlling this computer";
        if (localButtons != 0)
        {
            // A release can get lost, for example when USB is switched away or an administrator window comes to the front.
            bool held = false;
            foreach (int key in new[] { 1, 2, 4, 5, 6 }) held |= (GetAsyncKeyState(key) & 0x8000) != 0;
            if (held) return "a mouse button is pressed";
            localButtons = 0;
        }
        return ElevatedWindow() ? "a window with administrator rights is in front" : null;
    }

    string lastRefusal; long lastRefused;
    void Refused(string why)
    {
        if (why == lastRefusal && Now() - lastRefused < 10000) return;
        lastRefusal = why; lastRefused = Now();
        ThreadPool.QueueUserWorkItem(delegate { log("Mouse: stays here, " + why); }); // the hook has to return fast
    }

    void Enter(int y)
    {
        pushed = 0; remote = true; moveX = moveY = 0; remoteButtons = 0; remoteKeys.Clear();
        parked.X = GetSystemMetrics(0) - 1; parked.Y = Math.Max(0, Math.Min(y, GetSystemMetrics(1) - 1));
        SetCursorPos(parked.X, parked.Y);
        timeBeginPeriod(1);
        Add('E', (short)(parked.Y * 32767L / GetSystemMetrics(1)));
    }

    // No other display to the right, and no program (such as a game) that keeps the pointer in its window.
    static bool FreeEdge(int right, int y)
    {
        Point beyond; beyond.X = right + 1; beyond.Y = y;
        if (MonitorFromPoint(beyond, 0) != IntPtr.Zero) return false;
        Rect clip;
        return !GetClipCursor(out clip) || clip.Right > right;
    }

    // Buttons: 0 left, 1 right, 2 middle, 3 back, 4 forward.
    public bool MouseButton(int button, bool down)
    {
        int bit = 1 << button;
        lock (gate)
        {
            if (!remote)
            {
                if (down) { localButtons |= bit; remoteButtons &= ~bit; } else localButtons &= ~bit;
                if (!down && (remoteButtons & bit) != 0) { remoteButtons &= ~bit; return true; } // pressed on the Mac
                return false;
            }
            if (!down && (localButtons & bit) != 0) { localButtons &= ~bit; return false; }
            if (down) remoteButtons |= bit; else remoteButtons &= ~bit;
            FlushMove(); queue.Add((byte)'B'); queue.Add((byte)button); queue.Add((byte)(down ? 1 : 0));
            wake.Set();
            return true;
        }
    }

    public bool MouseWheel(int amount, bool horizontal)
    {
        lock (gate)
        {
            if (!remote) return false;
            FlushMove(); Add('W', (short)(horizontal ? 0 : amount), (short)(horizontal ? amount : 0));
            return true;
        }
    }

    // scan: scan code, with 0x100 for extended keys.
    public bool Key(int scan, bool down)
    {
        lock (gate)
        {
            if (!remote)
            {
                // Every press that Windows sees, even a repetition, needs its release there too.
                if (down) { remoteKeys.Remove(scan); localKeys.Add(scan); return false; }
                if (remoteKeys.Remove(scan)) return true; // pressed on the Mac, released here
                localKeys.Remove(scan);
                return false;
            }
            // Keys that were pressed before the change belong to Windows until they are released.
            if (localKeys.Contains(scan)) { if (!down) localKeys.Remove(scan); return false; }
            bool repeat = down && !remoteKeys.Add(scan);
            if (!down) remoteKeys.Remove(scan);
            FlushMove(); queue.Add((byte)'K'); queue.Add((byte)(scan >> 8)); queue.Add((byte)scan); queue.Add((byte)(down ? repeat ? 2 : 1 : 0));
            wake.Set();
            return true;
        }
    }

    // The extra left Ctrl that Windows adds to AltGr. The Mac never gets it.
    bool fakeCtrl;
    public bool FakeCtrl(bool down)
    {
        lock (gate)
        {
            if (!remote) { fakeCtrl = down; return false; }
            if (down || !fakeCtrl) return true;
            fakeCtrl = false;
            return false;
        }
    }

    // The hooks see nothing on the secure desktop (lock screen, UAC, Ctrl+Alt+Del), so forget what was held.
    public void Reset()
    {
        lock (gate)
        {
            LeaveLocked(null);
            localKeys.Clear(); remoteKeys.Clear(); localButtons = remoteButtons = 0; fakeCtrl = false;
        }
    }

    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
    [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint access, bool inherit, uint id);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    [DllImport("advapi32.dll")] static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
    [DllImport("advapi32.dll")] static extern bool GetTokenInformation(IntPtr token, int kind, out int value, int size, out int needed);

    static bool Elevated(IntPtr process)
    {
        IntPtr token; int value, needed;
        if (!OpenProcessToken(process, 8, out token)) return true; // access denied: it has more rights
        try { return GetTokenInformation(token, 20, out value, 4, out needed) && value != 0; } finally { CloseHandle(token); }
    }
    static readonly bool selfElevated = Elevated(GetCurrentProcess());

    // Windows does not show this program the input for windows with administrator rights.
    internal static bool ElevatedWindow()
    {
        if (selfElevated) return false;
        uint id; IntPtr window = GetForegroundWindow();
        if (window == IntPtr.Zero || GetWindowThreadProcessId(window, out id) == 0) return false;
        IntPtr process = OpenProcess(0x1000, false, id);
        if (process == IntPtr.Zero) return true;
        try { return Elevated(process); } finally { CloseHandle(process); }
    }

    void Settle()
    {
        int[] keys; int buttons;
        lock (gate) { keys = new int[localKeys.Count]; localKeys.CopyTo(keys); buttons = localButtons; }
        replay.Settle(keys, buttons);
    }

    // Back to Windows. y: position on the Mac from 0 to 32767, or null to stay.
    public void Leave(int? y) { lock (gate) LeaveLocked(y); }

    void LeaveLocked(int? y)
    {
        if (!remote) return;
        remote = false; moveX = moveY = 0;
        queue.Add((byte)'L'); // releases everything that is still pressed on the Mac
        timeEndPeriod(1);
        SetCursorPos(parked.X - 2, y.HasValue ? (int)(y.Value * (long)GetSystemMetrics(1) / 32767) : parked.Y);
        wake.Set();
    }

    void Add(char type, params short[] values)
    {
        queue.Add((byte)type);
        foreach (short v in values) { queue.Add((byte)(v >> 8)); queue.Add((byte)v); }
        wake.Set();
    }

    void FlushMove()
    {
        while (moveX != 0 || moveY != 0)
        {
            short x = (short)Math.Max(-32000, Math.Min(32000, moveX)), y = (short)Math.Max(-32000, Math.Min(32000, moveY));
            moveX -= x; moveY -= y;
            queue.Add((byte)'M'); queue.Add((byte)(x >> 8)); queue.Add((byte)x); queue.Add((byte)(y >> 8)); queue.Add((byte)y);
        }
    }

    // ---- Connection

    void Connect()
    {
        string lastError = "";
        while (true)
        {
            foreach (string host in hosts)
                try { Talk(host); }
                catch (Exception e) { if (e.Message != lastError && !(e is SocketException)) log("Mouse: " + e.Message); lastError = e.Message; }
            Thread.Sleep(3000);
        }
    }

    void Talk(string host)
    {
        using (var c = new TcpClient())
        {
            var connect = c.BeginConnect(host, Port, null, null);
            if (!connect.AsyncWaitHandle.WaitOne(2000)) return;
            c.EndConnect(connect);
            c.NoDelay = true;
            var s = c.GetStream(); s.WriteTimeout = 2000; s.ReadTimeout = 3000;
            var link = new SecureLink(s, key, true);
            link.Send(System.Text.Encoding.ASCII.GetBytes("N               "));
            bool alive = true, heard = false; Exception ended = null;
            var reader = new Thread(delegate()
            {
                try { while (alive) { byte[] got = link.Receive(); heard = true; Handle(got); } }
                catch (Exception e) { ended = e; }
                replay.ReleaseAll(); visited = false;
                alive = false; ready = false; wake.Set();
            });
            reader.IsBackground = true; reader.Start();
            try
            {
                long lastSent = 0, lastLook = 0;
                lock (gate) queue.Clear();
                while (alive)
                {
                    wake.WaitOne(BeatMs);
                    byte[] data;
                    bool fast;
                    lock (gate)
                    {
                        if (remote && Now() - lastHeard > SilentMs) LeaveLocked(null);
                        if (remote && Now() - lastLook > 300) { lastLook = Now(); if (ElevatedWindow()) LeaveLocked(null); }
                        FlushMove();
                        if (queue.Count == 0 && Now() - lastSent >= BeatMs) queue.Add((byte)(splitScreen && !remote && !Replay.Blocked() ? 'S' : 'N'));
                        int count = Math.Min(queue.Count, 2048);
                        data = Whole(count); fast = remote;
                    }
                    if (data.Length > 0)
                    {
                        // Filled up, so that the length does not show whether it was a key or a movement.
                        int used = data.Length;
                        Array.Resize(ref data, (used + 15) / 16 * 16);
                        for (int i = used; i < data.Length; i++) data[i] = (byte)' ';
                        link.Send(data);
                        lastSent = Now();
                    }
                    if (fast) Thread.Sleep(4); // collects small moves, about 200 packets per second at most
                }
            }
            finally { alive = false; ready = false; Leave(null); }
            if (!heard) throw new IOException("Connection refused. Do both computers have the same key?");
            if (ended != null && !(ended.InnerException is SocketException)) throw ended;
        }
    }

    static int Size(byte type) { return type == 'M' || type == 'W' ? 5 : type == 'K' ? 4 : type == 'B' || type == 'E' || type == 'R' ? 3 : 1; }

    // Takes whole messages from the queue, up to the given number of bytes.
    byte[] Whole(int limit)
    {
        int end = 0;
        while (end < queue.Count && end + Size(queue[end]) <= limit) end += Size(queue[end]);
        var data = new byte[end]; queue.CopyTo(0, data, 0, end); queue.RemoveRange(0, end);
        return data;
    }

    static short Number(byte[] d, int at) { return (short)(d[at] << 8 | d[at + 1]); }

    void Handle(byte[] d)
    {
        lock (gate) lastHeard = Now();
        if (ownInput)
        {
            // Mouse and keyboard have really moved here, for example with the monitor's menu.
            ownInput = false;
            if (visited) { replay.ReleaseAll(); visited = false; lock (gate) Add('N'); }
        }
        for (int i = 0; i < d.Length; i += Size(d[i]))
        {
            if (i + Size(d[i]) > d.Length) throw new IOException("Bad message");
            switch ((char)d[i])
            {
                case ' ': break;
                case '.': if (!ready) { ready = true; log("Mouse: connected, the pointer can change sides in split screen"); } break;
                case 'N': ready = false; Leave(null); break; // the Mac has no permission (any more)
                case 'R': Leave(d[i + 1] << 8 | d[i + 2]); break;
                case 'E': if (splitScreen && !Remote && !Replay.Blocked()) { ownInput = false; replay.Enter(Number(d, i + 1)); visited = true; }
                    else if (!Remote) lock (gate) Add('N'); // the Mac takes its pointer back
                    break;
                case 'L': replay.ReleaseAll(); visited = false; break;
                case 'M':
                    if (!replay.Inside) break;
                    int height = replay.Move(Number(d, i + 1), Number(d, i + 3));
                    if (height < 0) break;
                    replay.ReleaseAll(); visited = false;
                    lock (gate) Add('R', (short)height);
                    break;
                case 'B': if (replay.Inside && d[i + 1] < 5) replay.Button(d[i + 1], d[i + 2] != 0); break;
                case 'W': if (replay.Inside) replay.Wheel(Number(d, i + 1), Number(d, i + 3)); break;
                case 'K': if (replay.Inside) replay.Key(d[i + 1] << 8 | d[i + 2], d[i + 3] != 0); break;
                default: throw new IOException("Unknown message");
            }
        }
    }
}
