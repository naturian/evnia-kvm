using System;

// Decides whether Windows has silently removed one of the input hooks. Pure logic, so it can be tested.
// The pointer alone proves nothing: programs and changes of the resolution move it too, without any input. So there also has
// to be new input that reached neither hook, at two checks. All times are from Environment.TickCount.
public sealed class HookCheck
{
    int suspicious, counted;

    // moved: the pointer is elsewhere than at the last check. lastInput: the last input that Windows knows of.
    // lastHook: the last call of one of the hooks. blocked: Windows hides input from this program at the moment.
    public bool Lost(bool moved, int lastInput, int lastHook, bool blocked)
    {
        // The difference also works when the clock wraps around. The margin is for the time until a hook is called.
        if (blocked || unchecked(lastInput - lastHook) <= 500) { suspicious = 0; return false; }
        if (!moved || (suspicious > 0 && lastInput == counted)) return false;
        counted = lastInput;
        if (++suspicious < 2) return false;
        suspicious = 0;
        return true;
    }
}
