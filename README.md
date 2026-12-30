# evnia-kvm

Switch the built-in KVM of the Philips Evnia 49M2C8900 from the keyboard, USB first, then the picture.

**Press Scroll Lock, Scroll Lock, Enter**, as on ATEN KVM switches.

Unofficial project, not affiliated with Philips, TPV or MMD.

## The problem

With the KVM set to "Auto", the monitor only moves USB to the other computer once that computer sends a picture. A sleeping computer sends no picture, so it never gets the keyboard and mouse that could wake it.

If the KVM is set to a fixed port, the sleeping computer does wake up. This tool does exactly that: it sets the KVM port over DDC/CI (the control channel in the video cable), waits for the monitor to confirm it, and then changes the video input. It only uses settings that are also in the monitor menu. It does not touch the firmware.

## What works

| Computer | Folder | Status |
|---|---|---|
| Windows, NVIDIA graphics | `windows-nvidia` | Tested with DisplayPort and "USB Up" |
| Mac, Apple Silicon | `macos` | Tested on an M1 Pro over USB-C |
| Windows, AMD graphics | `windows-amd` | **Not yet tested on AMD hardware** |
| Windows, Intel graphics | – | Not supported |

- Only the 49M2C8900 with firmware V1.05 was tested. Other models are not recognised or not tested.
- HDMI 1 and HDMI 2 use the standard input codes, but have not been tested.
- The monitor has two USB paths: "USB C" for the USB-C input and "USB Up" for HDMI 1, HDMI 2 and DisplayPort. The tool switches between these two.

Set up each computer from which you want to switch away.

## Windows with NVIDIA graphics

No download of a compiler is needed, Windows includes one.

1. Run `windows-nvidia\build.cmd`. It creates `EvniaKvm.exe`.
2. Check the connection. The result is written to `evnia-kvm.log` next to the program:

   ```powershell
   .\EvniaKvm.exe --status
   ```

3. Start `EvniaKvm.exe`. It runs in the background without a window. The key sequence toggles between "USB C" and "USB Up".

If the computer on "USB Up" uses HDMI, add `--hdmi1` or `--hdmi2`. `--toggle` switches once without the key sequence, `--dry-run --toggle` only logs what would be sent.

To start it at login, press Win+R, open `shell:startup` and put a shortcut to `EvniaKvm.exe` there.

## Windows with AMD graphics

A single PowerShell 5.1 script, no executable and no administrator rights needed.

```powershell
.\Switch-Evnia.ps1                        # show the current state, changes nothing
.\Switch-Evnia.ps1 -To UsbUp              # switch once
.\Switch-Evnia.ps1 -Listen -To UsbUp      # wait for the key sequence
```

Use `-To UsbC` for the other direction, and `-UsbUpInput Hdmi1` or `Hdmi2` if the computer on "USB Up" uses HDMI. With `-Listen` the window has to stay open.

Please report whether it works for you, together with the output of the first command.

## Mac with Apple Silicon

Requires the Xcode Command Line Tools (`xcode-select --install`).

```bash
cd macos
./install.sh          # or: ./install.sh hdmi1 / hdmi2
```

This builds the tool, installs it to `~/Applications/evnia-kvm` and starts it at login. Then allow `evnia-kvm` under **System Settings > Privacy & Security > Accessibility**. After a rebuild macOS may ask for this permission again.

On a Mac, Scroll Lock arrives as F14, which may be assigned to "Decrease display brightness". If so, turn that shortcut off under **System Settings > Keyboard > Keyboard Shortcuts > Display**.

Manual use: `evnia-kvm status`, `evnia-kvm usbup`, `evnia-kvm usbc`.

To uninstall:

```bash
launchctl bootout gui/$(id -u)/io.github.naturian.evnia-kvm
rm ~/Library/LaunchAgents/io.github.naturian.evnia-kvm.plist
rm -r ~/Applications/evnia-kvm
```

## Good to know

- **Keyboard access:** To recognise the sequence, the tool sees all key presses. It only compares them with the sequence and never stores, logs or sends them. Security software may still flag this. On a work computer, ask your IT department first.
- **"Auto" is off afterwards:** The KVM stays on the port that was set last. You can choose "Auto" again in the monitor menu under Setup > USB Setting > KVM.
- **Give USB time:** After a switch it can take more than 10 seconds until all devices are back. Do not switch back and forth quickly. In our tests this left Windows with "Unknown USB Device (Device Descriptor Request Failed)", Code 43, until the PC was restarted.
- **Devices missing after a switch:** Set the KVM to "USB C" and back to "USB Up" in the monitor menu. If that does not help, restart the PC.

## DDC/CI commands

| Setting | Code | Values |
|---|---|---|
| KVM (manufacturer-specific) | `E2 A0 15` | `00` Auto, `01` USB C, `02` USB Up |
| Video input (VCP `60`) | `60` | `0F` DisplayPort, `11` HDMI 1, `12` HDMI 2, `15` USB-C |

The KVM code is three bytes long, so tools that only support one-byte VCP codes cannot send it. This includes the standard Windows function `SetVCPFeature`. Messages to address `0x37`, with the checksum over the whole message including `6E 51`:

```text
Read KVM           6E 51 84 01 E2 A0 15 ED
Set KVM to USB Up  6E 51 86 03 E2 A0 15 00 02 EF
```

## Related project

[marclloydjolly/evnia-mac](https://github.com/marclloydjolly/evnia-mac) is another KVM switcher for Apple Silicon Macs and helped to confirm the input codes.

## License

[MIT](LICENSE). Use at your own risk.
