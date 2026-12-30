using System;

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
