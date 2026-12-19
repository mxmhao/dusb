/// Hotplug event stream types.
library;

import 'dart:async';

import 'device.dart';
import 'hotplug_core.dart' show watchDevicesImpl;

/// A hotplug event: device attached or detached.
sealed class UsbHotplugEvent {
  const UsbHotplugEvent();
}

/// A device was attached.
final class UsbDeviceConnected extends UsbHotplugEvent {
  const UsbDeviceConnected(this.device);

  /// Enumeration view of the new device (not opened). The view is
  /// readable, but `open()` is not guaranteed to succeed immediately —
  /// Windows composite interfaces may take 50–100ms to become ready,
  /// and Linux events can precede udev permission grants. Retry in
  /// timing-sensitive code.
  final UsbDevice device;
}

/// A device was detached. Carries only the id: cached lookups on the
/// old [UsbDevice] object keep working, but `open()` fails.
///
/// By the time this event's handler runs, every in-flight transfer and
/// device-level operation for that device has already been settled.
final class UsbDeviceDisconnected extends UsbHotplugEvent {
  const UsbDeviceDisconnected(this.id);

  final UsbDeviceId id;
}

/// Subscribes to device attach/detach events. A single-subscription
/// stream; by default incremental (no replay of existing devices),
/// or baseline-merging with [includeExisting] = true:
///
/// - System notification is registered only at `listen()` time (zero
///   cost while unsubscribed); registration failure is delivered as a
///   stream error and closes the stream; `cancel()` stops watching;
///   repeated calls yield independent subscriptions.
/// - Full-baseline options: the default watch-then-list two-leg model
///   (call `watchDevices()` first, then `listDevices()`, deduplicating
///   overlaps by [UsbDeviceId] yourself); or [includeExisting] =
///   true, where the library merges the snapshot internally — real
///   events arriving during the merge window are delivered as-is and
///   their views win; synthetic [UsbDeviceConnected] events are
///   emitted only for snapshot ids with no event in the window (a
///   window detach tombstones the id). Registration failure —
///   snapshot-leg failure included — closes the stream with that
///   error after delivering any buffered window events. Additive:
///   the default `false` behaves exactly as before.
/// - Per-id attach/detach alternation is normalized: duplicate
///   Detached events are dropped silently; duplicate Connected events
///   pass through, each carrying its own view (Windows re-arrivals
///   after driver installation carry fresh views — consume them
///   idempotently by replacement). Re-enumeration pairs
///   (terminate+rematch on macOS, remove+arrive on driver rebinding)
///   are delivered in full, never folded — the first Connected's view
///   goes stale, so re-`listDevices()` for a fresh one. The first
///   event for an id after subscribing passes either way (an orphan
///   Detached is not an error). Coverage matches `listDevices()`:
///   external hubs included, root hubs excluded on all platforms.
Stream<UsbHotplugEvent> watchDevices({bool includeExisting = false}) =>
    watchDevicesImpl(includeExisting: includeExisting);
