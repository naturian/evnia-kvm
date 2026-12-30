# evnia-kvm

Control the built-in KVM and the split screen (PBP) of the Philips Evnia 49M2C8900 from the keyboard.

Press **Scroll Lock twice**, as on ATEN KVM switches, and then:

| Keys | Action |
|---|---|
| **Enter** | Switch to the other computer: USB first, then the picture. While the screen is split, only USB. |
| **K**, **Enter** | Switch only USB (keyboard, mouse and everything else on the monitor's hub) |
| **P**, **Enter** | Split the screen, or show one picture again. The computer that has the keyboard stays on the screen. |

Unofficial project, not affiliated with Philips, TPV or MMD.

## The problem

With the KVM set to "Auto", the monitor only moves USB to the other computer once that computer sends a picture. A sleeping computer sends no picture, so it never gets the keyboard and mouse that could wake it.

If the KVM is set to a fixed port, the sleeping computer does wake up. This tool does exactly that: it sets the KVM port over DDC/CI (the control channel in the video cable), waits for the monitor to confirm it, and then changes the video input. It only uses settings that are also in the monitor menu. It does not touch the firmware.

## What works

| Computer | Folder | Status |
|---|---|---|
| Windows, NVIDIA graphics | `windows-nvidia` | Tested with DisplayPort and "USB Up" |
| Mac, Apple Silicon | `macos` | Tested on an M1 Pro over USB-C |
| Windows, AMD or Intel graphics | – | Not supported |

- Only the 49M2C8900 with firmware V1.05 was tested. Other models are not supported.
- HDMI 1 and HDMI 2 have options, but have not been tested.
- The monitor has two USB paths: "USB C" for the USB-C input and "USB Up" for HDMI 1, HDMI 2 and DisplayPort. The tool switches between these two. In split screen, the computer on "USB Up" is the main picture and the one on USB-C the second.

Set up each computer from which you want to switch away.

## Windows with NVIDIA graphics

No download of a compiler is needed, Windows includes one.

1. Run `windows-nvidia\build.cmd`. It creates `EvniaKvm.exe`.
2. Check the connection. The result is written to `evnia-kvm.log` next to the program:

   ```powershell
   .\EvniaKvm.exe --status
   ```

3. Start `EvniaKvm.exe`. It runs in the background without a window. The keys toggle between "USB C" and "USB Up".

If the computer on "USB Up" uses HDMI, add `--hdmi1` or `--hdmi2`. `--toggle`, `--usb` and `--split` do one action without the keys. With `--dry-run` in front, they only log what would be sent.

To start it at login, press Win+R, open `shell:startup` and put a shortcut to `EvniaKvm.exe` there.

## Mac with Apple Silicon

Requires the Xcode Command Line Tools (`xcode-select --install`).

```bash
cd macos
./install.sh          # or: ./install.sh hdmi1 / hdmi2
```

This builds the tool, installs it to `~/Applications/evnia-kvm` and starts it at login. Then add `evnia-kvm` under **System Settings > Privacy & Security > Accessibility** and turn it on. If the keys do not work afterwards, restart it once:

```bash
launchctl kickstart -k gui/$(id -u)/io.github.naturian.evnia-kvm
```

There are two files. `evnia-kvm` only listens for the keys and needs the permission. `evnia-kvm-do` talks to the monitor. To update, run `./install.sh` again: it replaces only `evnia-kvm-do`, so the permission stays valid. `FORCE=1 ./install.sh` replaces both; remove the old entry from the Accessibility list then and add the new file.

On a Mac, Scroll Lock arrives as F14, which may be assigned to "Decrease display brightness". If so, turn that shortcut off under **System Settings > Keyboard > Keyboard Shortcuts > Display**.

On the Mac, Enter always switches to the computer on "USB Up".

Manual use: `evnia-kvm-do status`, `usbup`, `usbc`, `usb` or `split`. Add `--dry-run` at the end to only print what would be sent.

To uninstall:

```bash
launchctl bootout gui/$(id -u)/io.github.naturian.evnia-kvm
launchctl bootout gui/$(id -u)/io.github.naturian.evnia-kvm-watch
rm ~/Library/LaunchAgents/io.github.naturian.evnia-kvm*.plist
rm -r ~/Applications/evnia-kvm
```

## If a computer crashes

Whoever switches to a crashed computer has no working keyboard to switch back. For this, both programs can watch each other over the home network. If the computer that has USB stops answering for about 30 seconds, the other one fetches USB, and in full screen also the picture.

- Shutting down, restarting, going to sleep or quitting the program does not count as a crash.
- It happens once. If you switch to the silent computer again, for example to restart it, you can stay there.
- The computers have to have been in contact once before. Without its own network, a computer does nothing.
- If the computer you work on loses its network for more than 30 seconds, the other one takes over. Switch back with the keys.

The Mac is set up for this by `install.sh`. On Windows, start `EvniaKvm.exe --watch <name or address of the Mac>`. The Mac listens on TCP port 52848. They exchange signs of life, and Windows asks the Mac to turn its display on after a switch. There is no encryption or password, so use it only in a trusted network.

## Good to know

- **Keyboard access:** To recognise the sequence, the tool sees all key presses. It only compares them with the sequence and never stores, logs or sends them. Security software may still flag this. On a work computer, ask your IT department first.
- **"Auto" is off afterwards:** The KVM stays on the port that was set last. You can choose "Auto" again in the monitor menu under Setup > USB Setting > KVM.
- **USB missing on the PC after a switch ("Unknown USB Device", Code 43):** We saw this several times, mostly when the hub came back from a sleeping Mac. It has not happened again since we disabled the USB drivers named below, but that was only tested briefly. To recover, wake the other computer, switch to it and back again. If that does not help, restart the PC.
- **Closed MacBooks fall asleep** as soon as they lose the picture, for example when you leave the split screen. On AC power, running `caffeinate -s` on the Mac kept it awake in our tests. Its display still turns off when the monitor drops it for a moment, which also happens when the screen is split, and its half then shows "no input". With `--watch` set up, the Mac turns its display on again by itself. Otherwise press a key on it.
- **USB capture and forwarding tools:** USBPcap, usbipd-win, VirtualBox and similar tools hook into the Windows USB drivers. If USB causes trouble, disable or remove them first. On our PC, Windows once stopped noticing any USB change until it was restarted, right after VirtualBox had taken over a USB device. With these drivers disabled, seven automatic round trips in a row worked, including one from a sleeping Mac. This is a strong hint, not proof.
- **Close Evnia Precision Center:** It talks to the monitor on the same channel, and the replies get mixed. The tool then sends nothing rather than something wrong.
- **Split screen:** Each half is 2560 x 1440. Windows may move your windows when the resolution changes. If a half stays black, turn the split screen off and on again. Windows normally turns the display off without input. While the screen is split and USB is on the other computer, the program prevents that.

## DDC/CI commands

| Setting | Code | Values |
|---|---|---|
| KVM (manufacturer-specific) | `E2 A0 15` | `00` Auto, `01` USB C, `02` USB Up |
| Video input, low byte | `60` | `0F` DisplayPort, `11` HDMI 1, `12` HDMI 2, `15` USB-C |
| Second picture, high byte | `60` | `2F` DisplayPort, `21` HDMI 1, `22` HDMI 2, `35` USB-C |
| Second picture mode | `A5` | `0000` off, `0100` PIP, `0200` PBP |
| Size and position (PIP) | `EC` | `0101` is sent with every change of the mode |
| Apply | `A4` | `FFFF` |

The KVM code is three bytes long, so tools that only support one-byte VCP codes cannot send it. This includes the standard Windows function `SetVCPFeature`. Messages to address `0x37`, with the checksum over the whole message including `6E 51`:

```text
Read KVM           6E 51 84 01 E2 A0 15 ED
Set KVM to USB Up  6E 51 86 03 E2 A0 15 00 02 EF
```

If the USB-C input fills the screen, show the other input first and wait about 2.5 seconds before splitting. Otherwise its half can stay black.

To split the screen, send `A5`, `EC`, `60` and `A4` in this order, with at least 100 ms between them. While the monitor rearranges the screen, it can miss the new input, so read it back and send it again if needed. After a KVM change, wait about 600 ms before the next command.

All manufacturer codes answer as `E2`, so a reply does not show which one it belongs to. Check the maximum value and read twice.

## Tests

`powershell -File tests\logic.ps1` checks the key sequences and the crash rules. It needs no monitor and sends nothing.

## Related projects

- [manuel-alvarez-alvarez/mando](https://github.com/manuel-alvarez-alvarez/mando) controls all settings of the same monitor from a web page or the command line, on macOS and Linux. The PBP commands, their order and the pause after a KVM change come from its documentation.
- [marclloydjolly/evnia-mac](https://github.com/marclloydjolly/evnia-mac) switches the video input from the Mac menu bar and helped to confirm the input codes.

## License

[MIT](LICENSE). Use at your own risk.
