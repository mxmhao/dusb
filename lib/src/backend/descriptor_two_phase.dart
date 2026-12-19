/// Head-length decisions for the two-phase ep0 descriptor read, shared
/// by the macOS and Linux backends (pure decision face, no IO). Two-phase
/// shape (as in libusb): read a small head to learn the declared total,
/// then read the full length (a blind 255-byte read is rejected by some
/// devices). Two families of declared length:
/// - **bLength family** (strings / non-zero-index device / vendor): the
///   first byte is the total length;
/// - **wTotalLength family** (BOS): in the 5-byte header (kernel
///   `USB_DT_BOS_SIZE`) the true total is `wTotalLength` (bytes 2-3,
///   little-endian) — truncating BOS by bLength would clip it to 5 bytes.
///
/// Carriers: macOS = async submit, Linux = `USBDEVFS_CONTROL` ioctl;
/// Windows does a full blind read then truncates (a different shape).
library;

import 'dart:typed_data';

import '../descriptors.dart';

/// First-phase wLength: BOS = 5-byte header; everything else = 2 bytes
/// (to fetch bLength).
int twoPhaseReadHeadLength(int type) => type == usbDescriptorTypeBos ? 5 : 2;

/// Second-phase length decision: positive = second-phase wLength;
/// **0 = give up on the second phase and hand the head to the caller
/// as-is** (short/illegal declaration — malformed typing belongs to the
/// parser/caller side; this layer never invents data).
///
/// - BOS: the head must cover the 5-byte header; `wTotalLength < 5` → 0
///   (a softened form of the kernel's `total_len < bLength` rejection —
///   return the head instead of throwing);
/// - others: the head must cover 2 bytes and `bLength > 2`.
int twoPhaseReadFullLength(int type, Uint8List head) {
  if (type == usbDescriptorTypeBos) {
    if (head.length < 5) return 0;
    final total = head[2] | head[3] << 8;
    return total >= 5 ? total : 0;
  }
  if (head.length < 2 || head[0] <= 2) return 0;
  return head[0];
}
