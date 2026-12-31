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
/// This settlement — and that ordering guarantee — is delivered by the
/// watch stream: it holds only while a watch subscription is active.
/// Without one, the library does not coordinate disconnect settlement;
/// transfers then settle only by their platform completion codes (on
/// Windows, untimed submits on an unplugged device can hang forever;
/// timed calls still settle via their timeout).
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
/// - Full-baseline options: the default two-leg model (watch first,
///   then `listDevices()`, deduplicating overlaps by [UsbDeviceId]);
///   or [includeExisting] = true — the library merges the snapshot
///   internally: real events arriving in the merge window win,
///   synthetic [UsbDeviceConnected] events only cover snapshot ids
///   with no window event (a window detach tombstones the id), and
///   snapshot-leg failure closes the stream after buffered events
///   (additive: the default `false` behaves exactly as before).
/// - Per-id attach/detach alternation is normalized: duplicate
///   Detached events are dropped; duplicate Connected pass through,
///   each with its own view (consume by replacement). Re-enumeration
///   pairs (macOS terminate+rematch, driver-rebind remove+arrive)
///   are never folded — the first Connected's view goes stale, so
///   re-`listDevices()`; a first-ever orphan Detached is not an
///   error. Coverage matches `listDevices()` (hubs in, roots out).
/// - Disconnect settlement rides on this stream: with an active
///   subscription, unplug batch-settles in-flight transfers before
///   the Disconnected event; without one, the library does not
///   coordinate disconnect settlement.
Stream<UsbHotplugEvent> watchDevices({bool includeExisting = false}) =>
    watchDevicesImpl(includeExisting: includeExisting);
