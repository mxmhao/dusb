// Control-transfer pure-function regressions: the bmRequestType bit-field
// assembly matrix — USB spec 9.3 (direction bit7 | type bit5-6 |
// recipient bit0-4). Pure Dart layer (no dylib touched), runnable in CI
// on all platforms. The unit under test is the cross-platform
// control_request_type.dart.
import 'package:dusb/src/backend/control_request_type.dart';
import 'package:dusb/src/transfer.dart';
import 'package:test/test.dart';

UsbControlRequest _req(UsbRequestType type, UsbRecipient recipient) =>
    UsbControlRequest(type: type, recipient: recipient, request: 0);

void main() {
  test(
    'direction × type × recipient matrix (8 combinations per USB spec 9.3)',
    () {
      // IN (bit7 = 1).
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.standard, UsbRecipient.device),
          isIn: true,
        ),
        0x80,
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.standard, UsbRecipient.interface),
          isIn: true,
        ),
        0x81, // GET_INTERFACE / GET_STATUS(interface) shape
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.klass, UsbRecipient.endpoint),
          isIn: true,
        ),
        0xa2,
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.vendor, UsbRecipient.other),
          isIn: true,
        ),
        0xc3,
      );
      // OUT (bit7 = 0).
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.standard, UsbRecipient.device),
          isIn: false,
        ),
        0x00, // SET_ADDRESS / SET_CONFIGURATION shape
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.standard, UsbRecipient.interface),
          isIn: false,
        ),
        0x01, // SET_INTERFACE shape
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.klass, UsbRecipient.endpoint),
          isIn: false,
        ),
        0x22, // class variant of CLEAR_FEATURE(endpoint)
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.vendor, UsbRecipient.device),
          isIn: false,
        ),
        0x40, // vendor OUT shape like SET_REPORT
      );
    },
  );

  test('GET_DESCRIPTOR recheck: 0x80, the same as the string-read path', () {
    // The descriptor path hardcodes bmRequestType: 0x80 (IN | Standard |
    // Device) — the general assembly function must produce the same value
    // for the same shape (the convergence point of the two paths).
    expect(
      assembleControlRequestType(
        _req(UsbRequestType.standard, UsbRecipient.device),
        isIn: true,
      ),
      0x80,
    );
  });
}
