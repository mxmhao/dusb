// Windows control-transfer pure-function regression: the bmRequestType
// bit-field assembly matrix, Windows counterpart of
// macos_control_assembly_test.dart. Pure Dart (no win32/winusb bindings),
// so it runs in CI on all platforms. The unit under test is the
// three-platform shared control_request_type.dart.
import 'package:dusb/src/backend/control_request_type.dart';
import 'package:dusb/src/transfer.dart';
import 'package:test/test.dart';

UsbControlRequest _req(UsbRequestType type, UsbRecipient recipient) =>
    UsbControlRequest(
      type: type,
      recipient: recipient,
      // Non-zero sentinels: the result must depend only on
      // type/recipient/isIn, pinning that bRequest/wValue/wIndex never
      // leak into bmRequestType (all matrix vectors share this shape).
      request: 0x5A,
      value: 0x1234,
      index: 0x0304,
    );

void main() {
  test(
    'direction × type × recipient full matrix (2×3×4=24 combinations per USB spec 9.3)',
    () {
      // Full 24-combination matrix as golden literals (never derived by a
      // loop sharing the implementation's own domain); a missing combination
      // turns explicitly red if the enum domain ever grows.
      // IN (bit7 = 1).
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.standard, UsbRecipient.device),
          isIn: true,
        ),
        0x80, // GET_DESCRIPTOR / GET_STATUS(device) shape
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.standard, UsbRecipient.interface),
          isIn: true,
        ),
        0x81, // GET_INTERFACE shape
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.standard, UsbRecipient.endpoint),
          isIn: true,
        ),
        0x82,
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.standard, UsbRecipient.other),
          isIn: true,
        ),
        0x83,
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.klass, UsbRecipient.device),
          isIn: true,
        ),
        0xa0,
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.klass, UsbRecipient.interface),
          isIn: true,
        ),
        0xa1, // GET_STATUS(interface) class-variant shape
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.klass, UsbRecipient.endpoint),
          isIn: true,
        ),
        0xa2, // GET_STATUS(endpoint) class-variant shape
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.klass, UsbRecipient.other),
          isIn: true,
        ),
        0xa3,
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.vendor, UsbRecipient.device),
          isIn: true,
        ),
        0xc0,
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.vendor, UsbRecipient.interface),
          isIn: true,
        ),
        0xc1,
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.vendor, UsbRecipient.endpoint),
          isIn: true,
        ),
        0xc2,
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
        0x00, // SET_CONFIGURATION shape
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
          _req(UsbRequestType.standard, UsbRecipient.endpoint),
          isIn: false,
        ),
        0x02,
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.standard, UsbRecipient.other),
          isIn: false,
        ),
        0x03,
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.klass, UsbRecipient.device),
          isIn: false,
        ),
        0x20,
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.klass, UsbRecipient.interface),
          isIn: false,
        ),
        0x21,
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.klass, UsbRecipient.endpoint),
          isIn: false,
        ),
        0x22, // CLEAR_FEATURE(endpoint) class-variant shape
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.klass, UsbRecipient.other),
          isIn: false,
        ),
        0x23,
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.vendor, UsbRecipient.device),
          isIn: false,
        ),
        0x40, // vendor OUT (SET_REPORT-like shape)
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.vendor, UsbRecipient.interface),
          isIn: false,
        ),
        0x41,
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.vendor, UsbRecipient.endpoint),
          isIn: false,
        ),
        0x42,
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.vendor, UsbRecipient.other),
          isIn: false,
        ),
        0x43,
      );
    },
  );

  test(
    'same values as the macOS counterpart (the two-sides-consistent implementation discipline)',
    () {
      // Cross-checks the same literals pinned by the macOS counterpart
      // (macos_control_assembly_test.dart): the two sides used to
      // implement this independently with identical golden literals, and
      // the vectors were kept after unification as an independent
      // cross-check. Three combinations remain here as deliberate
      // overlap with the full matrix above.
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.klass, UsbRecipient.interface),
          isIn: true,
        ),
        0xa1, // GET_STATUS(interface) class-variant shape
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.vendor, UsbRecipient.endpoint),
          isIn: false,
        ),
        0x42,
      );
      expect(
        assembleControlRequestType(
          _req(UsbRequestType.vendor, UsbRecipient.interface),
          isIn: true,
        ),
        0xc1,
      );
    },
  );
}
