// Subprocess probe for the pump's netlink uevent socket: recvfrom on an
// empty queue must return EAGAIN immediately (the socket is non-blocking,
// so the pump drain loop reaches its exit instead of parking in a blocking
// recvfrom).
//
// Run out-of-process by the parent test: on a blocking-socket regression
// this thread parks in FFI forever (uncancellable), so the parent
// enforces a deadline and kills the process. Exit code 0 = EAGAIN
// returned, 2 = any other outcome.
import 'dart:ffi';
import 'dart:io';

import 'package:dusb/src/backend/linux/linux_usbfs.dart';
import 'package:ffi/ffi.dart';

void main() {
  final fd = netlinkUeventSocket();
  final buf = calloc<Uint8>(64);
  final src = calloc<SockaddrNl>();
  final srcLen = calloc<Uint32>()..value = sizeOf<SockaddrNl>();
  // Drain any group-1 uevent from another subsystem that happened to arrive
  // between bind and the read, then require the empty-queue read to return
  // EAGAIN. On a blocking socket the loop parks on the read that finds the
  // queue empty, so the parent's deadline still catches the regression.
  var n = 0;
  var errno = 0;
  for (var reads = 0; reads < 64; reads++) {
    n = netlinkRecvfrom(fd, buf, 64, src, srcLen);
    if (n < 0) {
      errno = currentErrno();
      break;
    }
  }
  stdout.writeln('recvfrom=$n errno=$errno');
  exit(n < 0 && errno == eagain ? 0 : 2);
}
