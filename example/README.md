# Examples

- [`quickstart.dart`](quickstart.dart) — minimal end-to-end use: enumerate
  devices, pick one by VID/PID, then open → claim → bulk read/write.
  Kept equivalent to the Quickstart section of the top-level README.

  ```sh
  dart run example/quickstart.dart
  ```

- [`android_fromfd/`](android_fromfd/) — the Android `fromFd` subset: device
  discovery and permissions belong to the app layer (`UsbManager`), and the
  example hands the obtained file descriptor to `openFromFd(fd)`. A Flutter
  shell project; build steps are in its own
  [README](android_fromfd/README.md).
