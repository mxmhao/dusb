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
  group('mapControlTransferFailure（ep0 控制完成码，§5.1.1/§5.1.6）', () {
    test('STALL → UsbControlStallException（0154 控制子型、挂标记）', () {
      final e = mapControlTransferFailure(kIOUSBPipeStalled, 'X');
      expect(e, isA<UsbControlStallException>());
      expect(e, isA<UsbControlException>(), reason: '标记接口挂靠（0154）');
      expect(e, isA<UsbStallException>(), reason: '父型 catch 面不变');
      expect(e.osErrorCode, kIOUSBPipeStalled);
    });
    test('Timeout → UsbControlTimeoutException', () {
      final e = mapControlTransferFailure(kIOUSBTransactionTimeout, 'X');
      expect(e, isA<UsbControlTimeoutException>());
      expect(e.osErrorCode, kIOUSBTransactionTimeout);
    });
    test('断连双码：NoDevice / NotOpen → Disconnected', () {
      for (final kr in [kIOReturnNoDevice, kIOReturnNotOpen]) {
        expect(
          mapControlTransferFailure(kr, 'X'),
          isA<UsbDisconnectedException>(),
          reason: '0x${kr.toRadixString(16)}',
        );
      }
    });
    test('Aborted → TransferCancelled（AbortPipeZero 收尾）', () {
      expect(
        mapControlTransferFailure(kIOReturnAborted, 'X'),
        isA<UsbTransferCancelledException>(),
      );
    });
    test('Fault 双码：Overrun / NotResponding → UsbControlFaultException'
        '（0154 控制子型）', () {
      for (final kr in [kIOReturnOverrun, kIOReturnNotResponding]) {
        final e = mapControlTransferFailure(kr, 'X');
        expect(e, isA<UsbControlFaultException>());
        expect(e, isA<UsbControlException>(), reason: '标记挂靠（0154）');
        expect(e, isA<UsbFaultException>(), reason: '父型 catch 面不变');
      }
    });
    test('兜底 → Unknown 且文案含 IOReturn hex', () {
      final e = mapControlTransferFailure(-4242, 'GET_DESCRIPTOR');
      expect(e, isA<UsbUnknownException>());
      expect(e.osErrorCode, -4242);
      expect(
        (e as UsbUnknownException).message,
        contains('0x${(-4242).toRadixString(16)}'),
        reason: 'hex 渲染（负码按 Dart int 位形态）',
      );
    });
  });

  group('mapMacTransferCompletionError（pipe IO 完成侧，§5.1.1 macOS 列）', () {
    test('全表逐码', () {
      expect(
        mapMacTransferCompletionError(kIOUSBPipeStalled),
        BackendTransferError.stall,
      );
      for (final kr in [kIOReturnNoDevice, kIOReturnNotOpen]) {
        expect(
          mapMacTransferCompletionError(kr),
          BackendTransferError.disconnected,
          reason: '断连双码',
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
          reason: 'Fault 双码（09 号票偏离清单 3）',
        );
      }
      expect(
        mapMacTransferCompletionError(-4242),
        BackendTransferError.unknown,
      );
    });
  });

  group('mapMacSubmitError（pipe IO 提交侧，§5.1.3 表注）', () {
    test('断连集（双码 + Offline）→ Disconnected；其余 other', () {
      for (final kr in [kIOReturnNoDevice, kIOReturnNotOpen]) {
        expect(
          mapMacSubmitError(kr),
          BackendTransferError.disconnected,
          reason: '断连双码',
        );
      }
      // NotReady joins the disconnected set (a device-unavailable class,
      // observed on both real unplugs and ReEnumerate submits). Note
      // 0x2d8 is NotReady — it was once mislabeled Offline.
      expect(
        mapMacSubmitError(kIOReturnNotReady),
        BackendTransferError.disconnected,
        reason: 'NotReady（0xe00002d8）设备不可用归断连族（0164）',
      );
      expect(
        mapMacSubmitError(kIOReturnNoResources),
        BackendTransferError.other,
      );
      expect(mapMacSubmitError(-4242), BackendTransferError.other);
    });
  });
}
