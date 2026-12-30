using System;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;
using System.Threading;

// Keeps a connection to "evnia-kvm-do watch" on the Mac. Both sides send one byte every few seconds,
// another one as a goodbye,
// and Windows asks the Mac to turn its display on. Nothing else is exchanged.
public sealed class Peer
{
    public const int Port = 52848;
    const string Greeting = "EVNIA-KVM 1\n";
    const byte Beat = (byte)'.', Goodbye = (byte)'X', WakeDisplay = (byte)'W';
    const int BeatMs = 3000, SilentMs = 30000;
    readonly string[] hosts; readonly Action<string> log;
    int contact, closed, networkLost; volatile bool paused; volatile TcpClient current;

    public Peer(string[] hosts, Action<string> log)
    {
        this.hosts = hosts; this.log = log;
        var t = new Thread(Run); t.IsBackground = true; t.Start();
    }

    // Each returns true once per event.
    public bool TakeContact() { return Interlocked.Exchange(ref contact, 0) != 0; }
    public bool TakeClosed() { return Interlocked.Exchange(ref closed, 0) != 0; }
    public bool TakeNetworkLost() { return Interlocked.Exchange(ref networkLost, 0) != 0; }
    public bool Paused { get { return paused; } }

    // Before sleep, shutdown or exit: say goodbye, so that the other computer does not mistake it for a crash.
    // An explicit byte, because the end of a connection does not always arrive (Windows can suppress a reset).
    public void Pause()
    {
        paused = true;
        var c = current;
        if (c == null) return;
        try { c.Client.Send(new[] { Goodbye }); c.Client.Shutdown(SocketShutdown.Send); } catch (Exception) { }
    }
    public void Resume() { paused = false; }

    // A closed Mac turns its display off when the monitor drops it for a moment, and then sends no picture.
    public void WakeOtherDisplay()
    {
        var c = current;
        if (c != null && !paused) try { c.Client.Send(new[] { WakeDisplay }); } catch (Exception) { }
    }

    void Run()
    {
        while (true)
        {
            foreach (string host in hosts)
                if (!paused)
                    try { Talk(host); } catch (Exception) { }
            CheckNetwork();
            Thread.Sleep(5000);
        }
    }

    void CheckNetwork() { if (!OwnNetworkWorks()) Interlocked.Exchange(ref networkLost, 1); }

    // The last event counts: something received clears an earlier goodbye.
    void Heard() { Interlocked.Exchange(ref closed, 0); Interlocked.Exchange(ref contact, 1); }
    void SignedOff() { Interlocked.Exchange(ref closed, 1); log("Other computer signed off"); }

    void Talk(string host)
    {
        using (var c = new TcpClient())
        {
            var connect = c.BeginConnect(host, Port, null, null);
            if (!connect.AsyncWaitHandle.WaitOne(3000)) return;
            c.EndConnect(connect);
            c.NoDelay = true;
            var s = c.GetStream();
            s.WriteTimeout = 3000; s.ReadTimeout = 1000;
            byte[] hello = Encoding.ASCII.GetBytes(Greeting), buffer = new byte[64];
            s.Write(hello, 0, hello.Length);
            current = c;
            bool greeted = false; string text = "";
            long lastSent = Now(), lastHeard = Now(), lastCheck = Now();
            try
            {
                while (!paused && Now() - lastHeard < SilentMs)
                {
                    if (Now() - lastHeard > 5000 && Now() - lastCheck > 5000) { CheckNetwork(); lastCheck = Now(); }
                    if (Now() - lastSent >= BeatMs) { s.WriteByte(Beat); lastSent = Now(); }
                    if (!c.Client.Poll(500000, SelectMode.SelectRead)) continue;
                    int n = c.Client.Receive(buffer);
                    if (n == 0) { if (greeted && !paused) SignedOff(); return; }
                    lastHeard = Now();
                    if (greeted && Array.IndexOf(buffer, Goodbye, 0, n) >= 0) { SignedOff(); return; }
                    if (!greeted)
                    {
                        text += Encoding.ASCII.GetString(buffer, 0, n);
                        if (text.Length < Greeting.Length) continue;
                        if (!text.StartsWith(Greeting, StringComparison.Ordinal)) return;
                        greeted = true;
                        log("Connected to " + host);
                    }
                    Heard();
                }
                if (greeted && !paused) log("Other computer is silent");
            }
            catch (Exception e)
            {
                // A reset can only come from a running computer, so it is a goodbye. Everything else is silence.
                var socket = (e as SocketException) ?? (e.InnerException as SocketException);
                if (greeted && !paused && socket != null && socket.SocketErrorCode == SocketError.ConnectionReset) SignedOff();
            }
            finally { current = null; }
        }
    }

    static long Now() { return System.Diagnostics.Stopwatch.GetTimestamp() / (System.Diagnostics.Stopwatch.Frequency / 1000); }

    // Without its own network this computer cannot tell whether the other one has crashed.
    public static bool OwnNetworkWorks()
    {
        try
        {
            foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (nic.OperationalStatus != OperationalStatus.Up || nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
                foreach (var g in nic.GetIPProperties().GatewayAddresses)
                    if (g.Address.AddressFamily == AddressFamily.InterNetwork && g.Address.ToString() != "0.0.0.0")
                        using (var ping = new Ping())
                            if (ping.Send(g.Address, 1000).Status == IPStatus.Success) return true;
            }
        }
        catch (Exception) { }
        return false;
    }
}
