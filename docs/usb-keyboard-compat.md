# USB keyboard compatibility — nano80 on Tang Nano 20k

The on-board USB-A host is an FPGA-bit-banged **low-speed-only (1.5
Mbps)** HID core from `nand2mario/usb_hid_host` (Apache-2.0),
vendored at `third_party/usb_hid_host_ls/`. No external USB
transceiver chip is on the breakout PCB — D+ and D− run directly to
FPGA pins through 24 Ω series resistors with 15 kΩ host pull-downs.

For users: **a standard single-interface USB HID boot keyboard at
low-speed (1.5 Mbps) will work**. Most basic wired keyboards and
some wireless receivers (especially older Logitech Unifying-style
ones) are LS; modern gaming and mechanical keyboards are usually
full-speed (12 Mbps) and **will not work** with this build. Check
your keyboard's speed with `lsusb` first — see below.

## How to tell if your keyboard will work

Run `lsusb -v` on a Linux box with the keyboard plugged in. Two
things matter:

**Speed** — look for `bcdUSB` and `MaxPower`/`bMaxPacketSize0`
hints, but the clearest signal is in the upstream `lsusb` line
itself (e.g. `Bus 001 Device 005: ID 099a:6330 ... Low Speed (1.5
Mbps)`) and in `dmesg | grep -i 'low-speed\|low speed\|low-speed USB'`
when the device is plugged in.

- Low Speed (1.5 Mbps) → likely works
- Full Speed (12 Mbps) → **not supported by this build**
- High Speed (480 Mbps) → not supported either

**Interface descriptor** — the first interface should be:

```
bInterfaceClass         3 Human Interface Device
bInterfaceSubClass      1 Boot Interface Subclass
bInterfaceProtocol      1 Keyboard
```

If interface 0 has those three values, the keyboard will enumerate.
If interface 0 is something else (composite device with the keyboard
on a later interface), the core picks the first interface and gets
the classification wrong; the keyboard won't type. The core has no
VID/PID override mechanism for this case — see "What we don't fix
in software" below.

If you see two interfaces and the extra one is
`bInterfaceClass=3, SubClass=0, Protocol=0` (generic HID, not boot
keyboard — usually media keys), it's harmless: the core uses
interface 0 only.

## On-record results

### Working

| Device | Speed | Notes |
|---|---|---|
| TK-FCP096 | LS | Verified 2026-05-29 on the nano80 build |
| Sanwa SKB-SL098K (Zippy Tech, 099a:6330) | LS | Re-test pending; was broken under the previously-used m1nl dual-speed core, expected to work on this core |
| IBM NetVista Full Width Keyboard | LS | Upstream-validated by nand2mario |
| Logitech Unifying Receiver (Y-R0012, K400r) | LS (receiver) | Upstream-validated by nand2mario |

### Known-incompatible

| Device | VID:PID | Speed | Failure mode |
|---|---|---|---|
| Logitech PRO X Gaming Keyboard | (FS device) | FS (12 Mbps) | Wrong speed — this build is LS-only |
| Keychron C3 Pro, Keychron K2 | (FS devices) | FS (12 Mbps) | Wrong speed — this build is LS-only |
| 8BitDo Retro Keyboard Receiver | 2dc8:5201 | FS | Wrong speed + dual-interface NKRO-only |
| 8BitDo Retro 87 Adapter X | 2dc8:202e | FS | Wrong speed + dual-interface NKRO-only |

### Why LS-only?

The previous build used the m1nl dual-speed fork of this core
(`third_party/usb_hid_host_dual/`). Its FS path worked but its LS
path was broken under Gowin synthesis — two LS keyboards in a row
(TK-FCP096 and Sanwa SKB-SL098K) failed to enumerate. The
nand2mario LS-only predecessor of that fork is the version that
ships in working form on multiple Tang Nano 20k retro-emulator
projects, so we swapped to it on 2026-05-29.

The m1nl fork is still vendored at `third_party/usb_hid_host_dual/`
as A/B-reference dead code but is not compiled in. If FS support
becomes important (e.g. a user-requested FS-only keyboard works
nowhere else), the path back is to debug m1nl's LS path or to
build a dual-core variant that picks LS-vs-FS at runtime — neither
is on the roadmap.

## What we don't fix in software

- **Full-speed devices.** Out of scope for this build. Use a USB-LS
  keyboard.
- **Composite devices where the keyboard isn't interface 0.** This
  core has no VID/PID override mechanism (the m1nl fork did, but
  it doesn't help if the LS protocol path itself can't enumerate).
- **Hub-attached keyboards.** The core doesn't enumerate USB hubs.
- **Full N-key rollover.** The underlying core does 4-key rollover;
  the LS shim pads to a 6-key facade with two slots tied to 0, so
  effectively 4 simultaneous keys. Sufficient for TRS-80 emulator
  use.

## If your keyboard doesn't work

1. **Check it's low-speed** — `lsusb` shows it on a Linux box.
   Full-speed and high-speed keyboards will not work here, full
   stop.
2. **Try a different LS keyboard.** Almost always faster than
   debugging. Older wired keyboards and Logitech Unifying-style
   receivers are good bets.
3. **If it's LS and still doesn't work**, capture `lsusb -v -s
   <bus>:<dev>` and add the device to the "Known-incompatible"
   table here with the symptom. The on-board diagnostic LEDs
   (LED2 = live D+, LED3 = live D−, LED4 = sticky "any report
   ever", LED5 = sticky "device classified") narrow down where
   the failure is — see `rtl/targets/tang_nano_20k/usb_hid_host_wrap.vhd`.
