# evnia-kvm

Control the built-in KVM and the split screen (PBP) of the Philips Evnia 49M2C8900 from the keyboard.

Press **Scroll Lock twice**, as on ATEN KVM switches, and then:

| Keys | Action |
|---|---|
| **Enter** | Switch to the other computer: USB first, then the picture. While the screen is split, only USB. |
| **U**, **Enter** | Switch only USB (keyboard, mouse and everything else on the monitor's hub) |
| **K**, **Enter** | Switch only mouse and keyboard. In split screen over the network, if [that is set up](#one-mouse-for-both-halves). Otherwise the same as U. |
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

3. Start `EvniaKvm.exe`. It runs in the background without a window. The keys toggle between "USB C" and "USB Up". To update, quit it in Task Manager, run `build.cmd` again and restart it.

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

There are two files. `evnia-kvm` listens for the keys and, if you set that up, shares mouse and keyboard over the network. It needs the permission. `evnia-kvm-do` talks to the monitor. To update, run `./install.sh` again: it replaces only `evnia-kvm-do`, so the permission stays valid. `FORCE=1 ./install.sh` replaces both, which new keys and the shared mouse need. Remove the old entry from the Accessibility list then and add the new file.

If you have a code signing certificate, `SIGN_ID="<its name>" ./install.sh` replaces both and signs `evnia-kvm` with it. macOS then ties the permission to the certificate instead of the exact file, so it stays valid when you update the same way. Changing to a certificate needs the permission once more.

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

## One mouse for both halves

In split screen, the mouse can move from one half to the other, and the keyboard goes with it. This works from either computer: the one that has USB sends its input to the other over the network. USB itself stays where it is, so nothing has to reconnect.

- Push the pointer against the edge between the halves, or press Scroll Lock twice, then **K**, **Enter**. The same way leads back.
- The computer on "USB Up" has to be the left half and the one on USB-C the right one, as this tool sets it up.
- Other devices on the hub, such as a headset or a drive, do not move along. Use **U**, **Enter** for them.
- If you end the split screen while the pointer is on the other half, that computer stays on the screen and gets USB.
- The clipboard is not shared, and files cannot be dragged across.

To set it up:

1. On Windows, create a key. It is written to `evnia-mouse.key` next to the program:

   ```powershell
   .\EvniaKvm.exe --new-key
   ```

2. Copy this file to `~/Applications/evnia-kvm/` on the Mac, over a connection you trust. Anyone who has it can control both computers, so do not keep other copies.
3. On the Mac, run `FORCE=1 ./install.sh`, or with `SIGN_ID` as above, and grant the Accessibility permission again if it was replaced.
4. On Windows, quit the running program in Task Manager first. Then start it with the name or address of the Mac, and add the same options to the shortcut in `shell:startup`. `--mouse` can be combined with `--watch`:

   ```powershell
   .\EvniaKvm.exe --mouse <Mac> --watch <Mac>
   ```

`evnia-kvm.log` then says "Mouse: connected".

The Mac listens on TCP port 52849. The connection is encrypted and authenticated with the key (AES-256-CTR and HMAC-SHA256, with new session keys for each connection). This is our own small protocol and has not been audited. There is no forward secrecy: whoever records the connection and gets the key later can read what was typed. Use it only in your own network, and do not make the port reachable from the internet.

Where it stops:

- **Windows with administrator rights:** While such a window is in front, or a UAC prompt or the lock screen is showing, the pointer does not change sides.
- **Password fields on the Mac:** macOS hides the keyboard from other programs while one is active, so you cannot leave for Windows then.
- **Keyboard layout:** Keys are sent by their position, and the computer you control applies its own layout. The Windows key becomes Cmd and the other way round.
- **Lost connection:** The pointer returns after about 1.5 seconds.

## If a computer crashes

Whoever switches to a crashed computer has no working keyboard to switch back. For this, both programs can watch each other over the home network. If the computer that has USB stops answering for about 30 seconds, the other one fetches USB, and in full screen also the picture.

- Shutting down, restarting, going to sleep or quitting the program does not count as a crash.
- It happens once. If you switch to the silent computer again, for example to restart it, you can stay there.
- The computers have to have been in contact once before. Without its own network, a computer does nothing.
- If the computer you work on loses its network for more than 30 seconds, the other one takes over. Switch back with the keys.

The Mac is set up for this by `install.sh`. On Windows, quit the running program, start `EvniaKvm.exe --watch <name or address of the Mac>` and add the option to the shortcut in `shell:startup`. The Mac listens on TCP port 52848. They exchange signs of life, and Windows asks the Mac to turn its display on after a switch. This connection has no encryption or password, so use it only in a trusted network.

## Good to know

- **Keyboard access:** To recognise the sequence, the tool sees all key presses. It compares them with the sequence and never stores or logs them. It sends them only if you set up the shared mouse, only to your other computer, and only while you control it. Security software may still flag this. On a work computer, ask your IT department first.
- **"Auto" is off afterwards:** The KVM stays on the port that was set last. You can choose "Auto" again in the monitor menu under Setup > USB Setting > KVM.
- **USB missing on the PC after a switch ("Unknown USB Device", Code 43):** We saw this several times, mostly when the hub came back from a sleeping Mac. It has not happened again since we disabled the USB drivers named below, but that was only tested briefly. To recover, wake the other computer, switch to it and back again. If that does not help, restart the PC.
- **Closed MacBooks fall asleep** as soon as they lose the picture, for example when you leave the split screen. On AC power, running `caffeinate -s` on the Mac kept it awake in our tests. Its display still turns off when the monitor drops it for a moment, which also happens when the screen is split, and its half then shows "no input". With `--watch` set up, the Mac turns its display on again by itself. Otherwise press a key on it.
- **USB capture and forwarding tools:** USBPcap, usbipd-win, VirtualBox and similar tools hook into the Windows USB drivers. If USB causes trouble, disable or remove them first. On our PC, Windows once stopped noticing any USB change until it was restarted, right after VirtualBox had taken over a USB device. With these drivers disabled, seven automatic round trips in a row worked, including one from a sleeping Mac. This is a strong hint, not proof.
- **Close Evnia Precision Center:** It talks to the monitor on the same channel, and the replies get mixed. The tool then sends nothing rather than something wrong.
- **Split screen:** Each half is 2560 x 1440. Windows may move your windows when the resolution changes. If a half stays or turns black, turn the split screen off and on again. We once saw this in the middle of work although Windows kept sending a picture, and do not know the cause. Windows normally turns the display off without input. While the screen is split and USB is on the other computer, the program prevents that.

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

`powershell -File tests\logic.ps1` checks the key sequences, the crash rules, the check of the input hooks and the encrypted connection. It needs no monitor and sends nothing.

## Related projects

- [manuel-alvarez-alvarez/mando](https://github.com/manuel-alvarez-alvarez/mando) controls all settings of the same monitor from a web page or the command line, on macOS and Linux. The PBP commands, their order and the pause after a KVM change come from its documentation.
- [marclloydjolly/evnia-mac](https://github.com/marclloydjolly/evnia-mac) switches the video input from the Mac menu bar and helped to confirm the input codes.

## License

[MIT](LICENSE). Use at your own risk.
