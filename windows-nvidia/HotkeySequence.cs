using System;

public enum HotkeyAction { None, Switch, Input, UsbOnly, Split }

// ATEN-style sequences: Scroll Lock, Scroll Lock, then Enter, or K / U / P followed by Enter.
// Keeps no key history.
public sealed class HotkeySequence
{
    public const int Scroll = 0x91, Enter = 0x0D, InputKey = 0x4B, UsbOnlyKey = 0x55, SplitKey = 0x50; // K, U, P
    const int DoubleTapMs = 600, NextKeyMs = 2000;
    int taps, letter, swallowLetterUp; long last; bool scrollDown, swallowEnterUp;
    public HotkeyAction Fired { get; private set; }

    // Returns true when the key event must be hidden from other programs.
    public bool Key(int vk, bool down, long ms)
    {
        Fired = HotkeyAction.None;
        if (!down)
        {
            if (vk == Scroll) scrollDown = false;
            if (vk == Enter && swallowEnterUp) { swallowEnterUp = false; return true; }
            if (vk == swallowLetterUp && vk != 0) { swallowLetterUp = 0; return true; }
            return false;
        }
        // Auto-repeat of a consumed key
        if (vk == Enter && swallowEnterUp) return true;
        if (vk == swallowLetterUp && vk != 0) return true;
        if (vk == Scroll)
        {
            if (scrollDown) return false; // auto-repeat
            scrollDown = true;
            taps = taps == 1 && ms - last <= DoubleTapMs ? 2 : 1;
            letter = 0; last = ms;
            return false;
        }
        bool inTime = taps == 2 && ms - last <= NextKeyMs;
        if (inTime && letter == 0 && (vk == InputKey || vk == UsbOnlyKey || vk == SplitKey))
        {
            letter = swallowLetterUp = vk; last = ms;
            return true;
        }
        bool hit = inTime && vk == Enter;
        if (hit)
        {
            Fired = letter == InputKey ? HotkeyAction.Input : letter == UsbOnlyKey ? HotkeyAction.UsbOnly : letter == SplitKey ? HotkeyAction.Split : HotkeyAction.Switch;
            swallowEnterUp = true;
        }
        taps = 0; letter = 0;
        return hit;
    }
}
