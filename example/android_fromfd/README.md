# android_fromfd — a full worked example of dusb's Android `fromFd` seam

On Android, dusb is a **fromFd subset**: device discovery and the
permission dialog belong to the app layer
(`android.hardware.usb.UsbManager` — the library embeds no JNI
permission bridge), and the library's entry point is
`UsbDeviceHandle.openFromFd(fd)`. This shell project demonstrates
the whole chain, doubles as a compile carrier, and carries a
built-in device probe.

The same seam also serves Linux desktop sandboxes (fds opened by
Flatpak / xdg-desktop-portal brokers).

## The full chain

```
Kotlin (MainActivity, app-layer bridge)             Dart (library side)
─────────────────────────────────                ─────────────────────────
UsbManager.deviceList → locate by VID/PID
UsbManager.requestPermission → system dialog
usbManager.openDevice(device)
UsbDeviceConnection.getFileDescriptor() ──fd──▶  UsbDeviceHandle.openFromFd(fd)
                                                 (fd takeover: passing it
                                                  in is a handover; close()
                                                  closes it synchronously)
                                                 claimInterface → control
                                                 transfers → bulk / stream
                                                 … the handle chain is
                                                 identical to the desktop
                                                 platforms
```

- Enumeration / `watchDevices` / `listBuses` are refused on Android
  (`UnsupportedError`) — use the shell's "list devices
  (UsbManager)" button instead;
- Disconnect detection does not rely on hotplug: in-flight transfers
  settle with `-ENODEV`-family completion codes
  (`UsbDisconnectedException`);
- `speed` is a construction-time `USBDEVFS_GET_SPEED` ioctl snapshot
  (kernel ≥ v6.3; older kernels' `ENOTTY` → `UsbSpeed.unknown`).

## Running

```bash
flutter pub get
flutter run    # on a device (adb connected, OTG + USB device attached)
```

Three buttons:

1. **List devices (UsbManager)** — app-layer enumeration (the
   counterpart of the library-side face that is refused here);
2. **Permission flow + openFromFd** — the minimal chain: dialog (if
   unauthorized) → fd handover → `openFromFd` → descriptor tree →
   `close()`;
3. **Run probe (incl. unplug)** — the built-in device probe: symbol
   resolution, claim (control-plane helper round trip), bulk IN/OUT,
   mmap DMA buffers (`isZeroCopy` / `bufferStats`), the permission
   flow itself, then a full lite pass — descriptor tree →
   GET_CONFIGURATION → LANGID + strings → bidirectional bulk →
   (manually unplug) `-ENODEV` → `close`. Probe output is prefixed
   `dusb-probe[android0140]` on both the `flutter run` console and
   the UI log.
