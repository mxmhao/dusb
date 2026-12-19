/// bmRequestType assembly for control-transfer SETUP packets, shared by
/// all three platform backends (a pure decision face: no IO). The
/// backends-know-nothing-about-each-other rule covers system API
/// adaptation, not shared pure functions.
library;

import '../transfer.dart';

/// Assembles bmRequestType (USB spec 9.3 bit fields: direction bit7 |
/// type bit5-6 | recipient bit0-4).
int assembleControlRequestType(
  UsbControlRequest request, {
  required bool isIn,
}) {
  const typeBits = {
    UsbRequestType.standard: 0x00,
    UsbRequestType.klass: 0x20,
    UsbRequestType.vendor: 0x40,
  };
  const recipientBits = {
    UsbRecipient.device: 0x00,
    UsbRecipient.interface: 0x01,
    UsbRecipient.endpoint: 0x02,
    UsbRecipient.other: 0x03,
  };
  return (isIn ? 0x80 : 0x00) |
      typeBits[request.type]! |
      recipientBits[request.recipient]!;
}
