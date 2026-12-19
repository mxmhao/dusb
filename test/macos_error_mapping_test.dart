// macOS error-mapping pure-function regressions: the seven ep0 control
// completion-code branches plus the transfer-family completion/submit
// tables (the Linux/Windows counterparts already had per-code vectors;
// this file pins the macOS side). Pure Dart layer (no dylib touched —
// top-level bindings are lazily evaluated), runnable in CI on all
// platforms.
import 'package:dusb/src/backend.dart' show BackendTransferError;
import 'package:dusb/src/backend/macos/iokit_c.dart';
import 'package:dusb/src/backend/macos/macos_backend.dart';
import 'package:dusb/src/backend/macos/macos_device_handle.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:test/test.dart';

void main() {
  group('mapControlTransferFailure (ep0 control completion codes)', () {
    test(
      'STALL → UsbControlStallException (control subtype, marker attached)',
      () {
        final e = mapControlTransferFailure(kIOUSBPipeStalled, 'X');
        expect(e, isA<UsbControlStallException>());
        expect(
          e,
          isA<UsbControlException>(),
          reason: 'marker interface attached',
        );
        expect(
          e,
          isA<UsbStallException>(),
          reason: 'parent-type catch face unchanged',
        );
        expect(e.osErrorCode, kIOUSBPipeStalled);
      },
    );
    test('Timeout → UsbControlTimeoutException', () {
      final e = mapControlTransferFailure(kIOUSBTransactionTimeout, 'X');
      expect(e, isA<UsbControlTimeoutException>());
      expect(e.osErrorCode, kIOUSBTransactionTimeout);
    });
    test('disconnect code pair: NoDevice / NotOpen → Disconnected', () {
      for (final kr in [kIOReturnNoDevice, kIOReturnNotOpen]) {
        expect(
          mapControlTransferFailure(kr, 'X'),
          isA<UsbDisconnectedException>(),
          reason: '0x${kr.toRadixString(16)}',
        );
      }
    });
    test('Aborted → TransferCancelled (AbortPipeZero teardown)', () {
      expect(
        mapControlTransferFailure(kIOReturnAborted, 'X'),
        isA<UsbTransferCancelledException>(),
      );
    });
    test('Fault code pair: Overrun / NotResponding → UsbControlFaultException'
        ' (control subtype)', () {
      for (final kr in [kIOReturnOverrun, kIOReturnNotResponding]) {
        final e = mapControlTransferFailure(kr, 'X');
        expect(e, isA<UsbControlFaultException>());
        expect(e, isA<UsbControlException>(), reason: 'marker attached');
        expect(
          e,
          isA<UsbFaultException>(),
          reason: 'parent-type catch face unchanged',
        );
      }
    });
    test('fallback → Unknown with the IOReturn hex in the message', () {
      final e = mapControlTransferFailure(-4242, 'GET_DESCRIPTOR');
      expect(e, isA<UsbUnknownException>());
      expect(e.osErrorCode, -4242);
      expect(
        (e as UsbUnknownException).message,
        contains('0x${(-4242).toRadixString(16)}'),
        reason: 'hex rendering (negative codes in Dart int bit form)',
      );
    });
  });

  group(
    'mapMacTransferCompletionError (pipe IO completion side, macOS column)',
    () {
      test('whole table, code by code', () {
        expect(
          mapMacTransferCompletionError(kIOUSBPipeStalled),
          BackendTransferError.stall,
        );
        for (final kr in [kIOReturnNoDevice, kIOReturnNotOpen]) {
          expect(
            mapMacTransferCompletionError(kr),
            BackendTransferError.disconnected,
            reason: 'disconnect code pair',
          );
        }
        expect(
          mapMacTransferCompletionError(kIOReturnAborted),
          BackendTransferError.cancelled,
        );
        expect(
          mapMacTransferCompletionError(kIOUSBTransactionTimeout),
          BackendTransferError.timedOut,
        );
        for (final kr in [kIOReturnOverrun, kIOReturnNotResponding]) {
          expect(
            mapMacTransferCompletionError(kr),
            BackendTransferError.fault,
            reason: 'Fault code pair',
          );
        }
        expect(
          mapMacTransferCompletionError(-4242),
          BackendTransferError.unknown,
        );
      });
    },
  );

  group('mapMacSubmitError (pipe IO submit side)', () {
    test(
      'disconnected set (code pair + Offline) → Disconnected; the rest other',
      () {
        for (final kr in [kIOReturnNoDevice, kIOReturnNotOpen]) {
          expect(
            mapMacSubmitError(kr),
            BackendTransferError.disconnected,
            reason: 'disconnect code pair',
          );
        }
        // NotReady joins the disconnected set (a device-unavailable class,
        // observed on both real unplugs and ReEnumerate submits). Note
        // 0x2d8 is NotReady — it was once mislabeled Offline.
        expect(
          mapMacSubmitError(kIOReturnNotReady),
          BackendTransferError.disconnected,
          reason:
              'NotReady (0xe00002d8) device-unavailable classed into the disconnect family',
        );
        expect(
          mapMacSubmitError(kIOReturnNoResources),
          BackendTransferError.other,
        );
        expect(mapMacSubmitError(-4242), BackendTransferError.other);
      },
    );
  });
}
