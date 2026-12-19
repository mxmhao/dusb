/// Device selectors for `requestDevice` / `UsbDevice.matches`.
library;

/// Filters [UsbDevice] instances by "all non-null fields match" (the
/// matching entry point is `UsbDevice.matches`; the convenience
/// opener is the top-level `requestDevice`).
/// - [vendorId] / [productId] / [serialNumber]: equality against the
///   device view (serial best-effort; never matches a null getter).
/// - [klass] / [subclass] / [protocol]: the class triple. Non-null
///   fields must all hit on **one layer** — device level
///   (`UsbDevice.deviceClass` family) or any single interface level
///   (`UsbInterfaceSummary.interfaceClass` family); absent fields
///   leave the layer unconstrained; the two layers OR.
/// - Fields AND within one selector; OR across selectors via
///   `requestDevice`'s list parameter; all-null matches everything.
final class UsbDeviceSelector {
  const UsbDeviceSelector({
    this.vendorId,
    this.productId,
    this.serialNumber,
    this.klass,
    this.subclass,
    this.protocol,
  });

  /// USB vendor id.
  final int? vendorId;

  /// USB product id (usually given together with [vendorId]; alone is
  /// legal but an uncommon match surface).
  final int? productId;

  /// Serial number (best-effort getter semantics; see class doc).
  final String? serialNumber;

  /// Class code (bDeviceClass or bInterfaceClass — both-layer
  /// compatible, triple semantics in the class doc). Named `klass`
  /// (`class` is a Dart reserved word; precedent
  /// `UsbRequestType.klass`) because it serves the dual role,
  /// distinct from the single-layer `UsbDevice.deviceClass` /
  /// `UsbInterfaceSummary.interfaceClass`. Composite devices declare
  /// their class on an interface with device-level class 0 (mass
  /// storage, CDC serial — most modern devices), which is why this
  /// field matches both layers; for precision use the triple (e.g.
  /// CDC-ACM = `klass: 0x02, subclass: 0x02, protocol: 0x01`).
  final int? klass;

  /// Subclass code (bDeviceSubclass or bInterfaceSubclass — same-layer
  /// conjunction with [klass]; triple semantics in the class doc).
  final int? subclass;

  /// Protocol code (bDeviceProtocol or bInterfaceProtocol — same-layer
  /// conjunction with [klass]; triple semantics in the class doc).
  final int? protocol;
}
