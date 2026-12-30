using System;

// Decides when to fetch USB and picture back because the other computer has crashed.
// A crash is silence: a computer that shuts down or restarts closes the connection, a crashed one just stops answering.
// Pure logic without clock, network or monitor, so it can be tested. The Mac version follows the same rules.
public sealed class Watchdog
{
    public const long LimitMs = 30000;
    const long SleptMs = 15000;
    long lastTick = -1, quietSince, awaySince = -1;
    // "polite": the other computer signed off, or was not heard since this program started or this computer slept.
    // Only a new contact arms the watchdog again.
    bool polite = true, done, pardon;

    // Worth checking the own network now: the other computer has been quiet for a while and would soon count as crashed.
    public bool Counting(long now) { return awaySince >= 0 && !polite && !done && now - quietSince > 5000; }

    // How long the other computer has been quiet, or 0 if that is no reason for concern.
    public long Silence(long now) { return polite || lastTick < 0 || now - quietSince <= 5000 ? 0 : now - quietSince; }

    // now: milliseconds. contact: something was received since the last call. closed: the connection was closed properly
    // and nothing was received after that. usbHere: the monitor's USB hub is on this computer.
    // Returns true when USB and picture should be fetched.
    public bool Tick(long now, bool contact, bool closed, bool usbHere)
    {
        if (lastTick < 0) quietSince = now;
        else if (now - lastTick > SleptMs) { Restart(now); polite = true; }
        lastTick = now;
        if (contact) { quietSince = now; polite = false; pardon = false; done = false; }
        if (closed) polite = true;
        if (usbHere) { awaySince = -1; done = false; return false; }
        if (awaySince < 0) { awaySince = now; done = pardon; }
        if (polite || done || now - Math.Max(quietSince, awaySince) < LimitMs) return false;
        // Only once: whoever switches to a silent computer again (for example to log in) may stay there.
        done = pardon = true;
        return true;
    }

    // Start counting again, for example because this computer itself has no network.
    public void Restart(long now) { quietSince = now; if (awaySince >= 0) awaySince = now; }

    // The last decision was not carried out, so allow it again after another interval.
    public void Undo(long now) { done = pardon = false; Restart(now); }
}
