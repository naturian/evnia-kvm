# Checks the key sequences, the crash rules, the check of the input hooks and the encrypted connection. Needs no monitor and sends nothing.
$ErrorActionPreference = 'Stop'
$source = Join-Path $PSScriptRoot '..\windows-nvidia'
Add-Type -Path (Join-Path $source 'HotkeySequence.cs')
Add-Type -Path (Join-Path $source 'Watchdog.cs')
Add-Type -Path (Join-Path $source 'HookCheck.cs')
$script:failed = 0
function Confirm-Result($name, $actual, $expected) {
    if ($actual -ceq $expected) { "ok    $name" } else { $script:failed++; "FAIL  $name`: got [$actual], expected [$expected]" }
}

# Keys: S = Scroll Lock, E = Enter, "u" = released, then the time in ms. Result: action, then the hidden keys.
$codes = @{ S = 0x91; E = 0x0D; K = 0x4B; U = 0x55; P = 0x50; A = 0x41 }
function Test-Keys($name, $keys, $expected) {
    $sequence = New-Object HotkeySequence; $fired = @(); $hidden = ''
    foreach ($entry in $keys -split ' ') {
        $key, $time = $entry -split '@'
        if ($sequence.Key($codes[$key.Substring(0, 1)], -not $key.EndsWith('u'), [long]$time)) { $hidden += $key }
        if ($sequence.Fired -ne 'None') { $fired += [string]$sequence.Fired }
    }
    Confirm-Result $name "$($fired -join ',') $hidden" $expected
}
$twice = 'S@0 Su@50 S@200 Su@250'
Test-Keys 'Enter switches' "$twice E@600 Eu@650" 'Switch EEu'
Test-Keys 'P splits' "$twice P@500 Pu@550 E@800 Eu@850" 'Split PPuEEu'
Test-Keys 'K moves mouse and keyboard' "$twice K@500 Ku@550 E@800 Eu@850" 'Input KKuEEu'
Test-Keys 'U moves USB' "$twice U@500 Uu@550 E@800 Eu@850" 'UsbOnly UUuEEu'
Test-Keys 'P held down' "$twice P@500 P@530 E@800 Eu@850 Pu@900" 'Split PPEEuPu'
Test-Keys 'other key in between' "$twice A@300 Au@350 E@600 Eu@650" ' '
Test-Keys 'P too late' "$twice P@2500 Pu@2550 E@2700 Eu@2750" ' '
Test-Keys 'Scroll Lock only once' 'S@0 Su@50 P@200 Pu@250 E@400 Eu@450' ' '
Test-Keys 'Scroll Lock too slow' 'S@0 Su@50 S@900 Su@950 E@1000 Eu@1050' ' '
Test-Keys 'normal typing' 'P@0 Pu@50 K@100 Ku@150 E@200 Eu@250' ' '

# Crash rules: one tick per second. The script returns contact, goodbye, USB here; $null means this computer slept.
# Result: the seconds at which USB is fetched.
function Test-Crash($name, $seconds, $script, $expected) {
    $watchdog = New-Object Watchdog; $fetched = @()
    foreach ($t in 0..$seconds) {
        $state = & $script $t
        if ($null -ne $state -and $watchdog.Tick([long]$t * 1000, [bool]$state[0], [bool]$state[1], [bool]$state[2])) { $fetched += $t }
    }
    Confirm-Result $name ($fetched -join ',') $expected
}
function Test-Beat($t) { $t % 3 -eq 0 }
Test-Crash 'healthy' 200 { param($t) , @((Test-Beat $t), $false, $false) } ''
Test-Crash 'crash while in use' 200 { param($t) , @(($t -le 60 -and (Test-Beat $t)), $false, ($t -lt 20)) } '90'
Test-Crash 'never heard of it' 200 { param($t) , @($false, $false, ($t -lt 100)) } ''
Test-Crash 'second visit may stay' 400 { param($t) , @(($t -le 60 -and (Test-Beat $t)), $false, ($t -lt 100 -or ($t -gt 130 -and $t -lt 200))) } '130'
Test-Crash 'restart is no crash' 300 { param($t) , @(($t -le 60 -and (Test-Beat $t)), ($t -eq 61), ($t -lt 20)) } ''
Test-Crash 'goodbye with the last beat' 300 { param($t) , @(($t -le 60 -and (Test-Beat $t)), ($t -eq 60), ($t -lt 20)) } ''
Test-Crash 'visit after a goodbye' 300 { param($t) , @(($t -le 60 -and (Test-Beat $t)), ($t -eq 61), ($t -lt 150)) } ''
Test-Crash 'back again, then crash' 400 { param($t) , @((($t -le 60 -or ($t -ge 120 -and $t -le 180)) -and (Test-Beat $t)), ($t -eq 61), ($t -lt 20)) } '210'
Test-Crash 'network gone for 25 s' 200 { param($t) , @((($t -le 60 -or $t -ge 85) -and (Test-Beat $t)), $false, ($t -lt 20)) } ''
Test-Crash 'USB is here anyway' 300 { param($t) , @(($t -le 60 -and (Test-Beat $t)), $false, $true) } ''
Test-Crash 'this computer slept' 200 { param($t) if ($t -gt 60 -and $t -lt 150) { $null } else { , @(($t -le 60 -and (Test-Beat $t)), $false, $false) } } ''

# Lost input hook: one check every 3 s. Each entry: pointer moved, last input, last call of a hook, input hidden.
function Test-Hook($name, $checks, $expected) {
    $check = New-Object HookCheck
    Confirm-Result $name (($checks | ForEach-Object { [int]$check.Lost($_[0], $_[1], $_[2], $_[3]) }) -join '') $expected
}
Test-Hook 'mouse in use' @(@($true, 3000, 3000, $false), @($true, 6000, 6000, $false), @($true, 9000, 9000, $false)) '000'
Test-Hook 'pointer moved by a program' @(@($true, 100, 100, $false), @($true, 100, 100, $false), @($true, 100, 100, $false)) '000'
Test-Hook 'hook removed' @(@($true, 3000, 100, $false), @($true, 6000, 100, $false), @($true, 9000, 9000, $false)) '010'
Test-Hook 'input missed only once' @(@($true, 3000, 100, $false), @($true, 6000, 6000, $false), @($true, 9000, 6100, $false)) '000'
Test-Hook 'one missed input, then a program' @(@($true, 3000, 100, $false), @($false, 3000, 100, $false), @($true, 3000, 100, $false)) '000'
Test-Hook 'administrator window' @(@($true, 3000, 100, $true), @($true, 6000, 100, $true), @($true, 9000, 100, $false)) '000'
Test-Hook 'clock wraps around' @(@($true, -2147483000, 2147483000, $false), @($true, -2147480000, 2147483000, $false)) '01'

# The encrypted connection between the two computers, here over the loopback address.
Add-Type -ReferencedAssemblies System -TypeDefinition ([IO.File]::ReadAllText((Join-Path $source 'SecureLink.cs')) + @'
public static class LinkTest
{
    // Sends one record each way. change: byte of the first record to change on the way, or -1. repeat: send it twice.
    public static string Run(string clientKey, string serverKey, int change, bool repeat)
    {
        var listener = new TcpListener(System.Net.IPAddress.Loopback, 0); listener.Start();
        using (var a = new TcpClient()) 
        {
            a.Connect((System.Net.IPEndPoint)listener.LocalEndpoint);
            using (var b = listener.AcceptTcpClient())
            {
                listener.Stop();
                a.ReceiveTimeout = b.ReceiveTimeout = 5000;
                var wire = new Wire(a.GetStream(), change, repeat);
                SecureLink server = null;
                var other = new System.Threading.Thread(() => server = new SecureLink(b.GetStream(), Key(serverKey), false));
                other.Start();
                var client = new SecureLink(wire, Key(clientKey), true);
                other.Join();
                wire.Active = true;
                client.Send(Encoding.ASCII.GetBytes("to the server"));
                wire.Active = false;
                try
                {
                    string result = Encoding.ASCII.GetString(server.Receive());
                    if (repeat) server.Receive();
                    server.Send(Encoding.ASCII.GetBytes("to the client"));
                    return result + ", " + Encoding.ASCII.GetString(client.Receive()) + (wire.Readable ? ", readable" : "");
                }
                catch (IOException e) { return e.Message.StartsWith("Record refused") ? "refused" : e.Message; }
            }
        }
    }

    static byte[] Key(string text) { using (var h = SHA256.Create()) return h.ComputeHash(Encoding.ASCII.GetBytes(text)); }

    sealed class Wire : Stream
    {
        readonly Stream inner; readonly int change; readonly bool repeat; public bool Active, Readable;
        public Wire(Stream inner, int change, bool repeat) { this.inner = inner; this.change = change; this.repeat = repeat; }
        public override int Read(byte[] b, int o, int c) { return inner.Read(b, o, c); }
        public override void Write(byte[] b, int o, int c)
        {
            var copy = new byte[c]; Array.Copy(b, o, copy, 0, c);
            if (Active && Encoding.ASCII.GetString(copy).Contains("server")) Readable = true;
            if (Active && change >= 0) copy[change] ^= 1;
            inner.Write(copy, 0, c);
            if (Active && repeat) inner.Write(copy, 0, c);
        }
        public override void Flush() { }
        public override bool CanRead { get { return true; } }
        public override bool CanWrite { get { return true; } }
        public override bool CanSeek { get { return false; } }
        public override long Length { get { throw new NotSupportedException(); } }
        public override long Position { get { throw new NotSupportedException(); } set { throw new NotSupportedException(); } }
        public override long Seek(long o, SeekOrigin s) { throw new NotSupportedException(); }
        public override void SetLength(long v) { throw new NotSupportedException(); }
    }
}
'@)
Confirm-Result 'link in both directions' ([LinkTest]::Run('a', 'a', -1, $false)) 'to the server, to the client'
Confirm-Result 'link with a wrong key' ([LinkTest]::Run('a', 'b', -1, $false)) 'refused'
Confirm-Result 'link with changed data' ([LinkTest]::Run('a', 'a', 5, $false)) 'refused'
Confirm-Result 'link with a changed tag' ([LinkTest]::Run('a', 'a', 20, $false)) 'refused'
Confirm-Result 'link with a repeated record' ([LinkTest]::Run('a', 'a', -1, $true)) 'refused'
Confirm-Result 'new keys have 64 digits' ([SecureLink]::NewKey() -match '^[0-9a-f]{64}$') $true

if ($script:failed) { "$($script:failed) failed"; exit 1 }
'All passed'
