/// A claimed interface: the anchor of the transfer lifecycle.
library;

import 'dart:typed_data';

import 'descriptors.dart';
import 'endpoint.dart';
import 'transfer.dart';

/// A USB interface exclusively held by this process.
abstract class UsbInterface {
  const UsbInterface();

  int get interfaceNumber;

  /// Interface descriptor of the current alt setting (cached data).
  UsbInterfaceDescriptor get descriptor;

  /// Descriptors of all alternate settings of this interface.
  List<UsbInterfaceDescriptor> get altSettings;

  /// Queries the device-side current alt setting (issues IO).
  Future<int> queryAltSetting();

  /// Switches the alt setting. Fails with [UsbBusyException] as a
  /// Future error when transfers are in flight or an endpoint is
  /// "in hand" (any [endpoint] obtained on this interface object —
  /// switching alts invalidates old endpoint descriptors: a surviving
  /// endpoint number would silently target the new alt's endpoint, and
  /// a vanished one would only fail later with an ambiguous error, so
  /// this fails fast). In-hand status is sticky for the interface
  /// object's lifetime; clearing it requires [release] and a fresh
  /// claim (which returns a new object).
  Future<void> setAltSetting(int alternateSetting);

  /// Interface-level control transfer (IN). **On Windows this is the
  /// only form available** — device-level control transfers do not
  /// exist under WinUSB (see [UsbDeviceHandle.controlTransferIn]).
  /// [timeout] is required: on expiry the Future ends with
  /// `UsbControlTimeoutException` — on Windows an **absolute bound**
  /// (the timeout plus a short settle grace): a transfer accepted
  /// just before an unplug would otherwise never complete there. An
  /// explicit null means no deadline (release /
  /// [UsbDeviceHandle.close] then settles it with
  /// `UsbTransferCancelledException`; `Duration.zero` means an
  /// immediate timeout). After a delivered disconnect, new
  /// interface-level controls never reach the system — the Future
  /// ends with `UsbDisconnectedException` immediately. The full
  /// catch surface for failures is `UsbControlException`.
  Future<Uint8List> controlTransferIn(
    UsbControlRequest request,
    int length, {
    required Duration? timeout,
  });

  /// Interface-level control transfer (OUT): sends [data] (null = no
  /// data stage), returning the ACKed byte count. [timeout] semantics
  /// as in [controlTransferIn] (required; explicit null = no
  /// deadline). After a delivered disconnect the Future ends with
  /// `UsbDisconnectedException` immediately, as the IN form does.
  Future<int> controlTransferOut(
    UsbControlRequest request, {
    Uint8List? data,
    required Duration? timeout,
  });

  /// Releases the interface explicitly: cancels any outstanding
  /// transfers and waits for them to settle — active streams end with
  /// `UsbTransferCancelledException`, sink flushes fail the same way
  /// (mirroring `handle.close()`).
  ///
  /// - Calling release freezes the interface on the spot (dead from
  ///   the first call on): later submit-family calls (submit / read /
  ///   write / submitZlp on this interface's endpoints, new stream
  ///   subscriptions, live sink enqueues) never reach the system and
  ///   settle with `UsbTransferCancelledException`; any other use of
  ///   the interface or its endpoints throws `StateError`
  ///   synchronously. A fresh claim of the same number returns a new,
  ///   unaffected object. Calling release again is idempotent: it
  ///   returns an already-completed Future.
  /// - Release errors during disconnect are ignored silently (nothing
  ///   to clean up on a vanished device).
  /// - On Linux, an interface claimed with `detachKernelDriver: true`
  ///   re-binds the kernel driver on release (best effort, silently
  ///   on failure) — re-claiming it afterwards without detaching will
  ///   fail with `UsbBusyException` (same convention as libusb/nusb;
  ///   pass `detachKernelDriver: true` again to take it back).
  /// - Dart has no deterministic destruction: long-lived holders
  ///   should release explicitly; a finalizer makes a best-effort
  ///   synchronous cleanup when a forgotten interface is GC'd — it is
  ///   not guaranteed to run, never rely on it alone.
  Future<void> release();

  /// Opens an endpoint by address (top bit decides the direction),
  /// returning a [UsbInEndpoint] or [UsbOutEndpoint].
  ///
  /// - Endpoint objects are lightweight views: no system calls, no
  ///   exclusive resources, nothing to close.
  /// - Merely obtaining one marks it "in hand" — [setAltSetting] on
  ///   this interface fails with [UsbBusyException] from then on
  ///   (fail-fast; clearing = release and re-claim).
  /// - An address absent from the descriptors throws
  ///   [UsbNotFoundException]; a direction conflicting with the
  ///   descriptors is an argument error.
  UsbEndpoint endpoint(int endpointAddress);
}
