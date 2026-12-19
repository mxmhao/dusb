/// Control-plane flight ledger shared by the macOS and Linux backends:
/// in-flight table + round-trip skeleton ([ControlFlightLedger.roundTrip])
/// + dispose sweep ([ControlFlightLedger.sweepCancelScope]) + waiting
/// ([ControlFlightLedger.awaitInFlight]) for the owning-side dispose
/// mutual-exclusion protocol. Injection surface: a channel closure (on
/// macOS a look-it-up-now closure of `_deviceControl.call` — the channel
/// reference must not be cached across idle periods) and a window
/// open/close hook pair for `invalidating` round trips (open in the
/// send-side synchronous segment, close in then/onError). The window
/// closes after the swept/else block in the then branch — draining must
/// run after state application (kill reaps post-mortem).
library;

import 'dart:async';

import '../exceptions.dart';

/// Invalidation in-flight window hook pair: [open] once in the send-side
/// synchronous segment, [close] in then/onError (only for `invalidating`
/// round trips). macOS = single flag set/clear; Linux = two flags +
/// `noteInvalidationInFlight` + deferred-reap draining.
typedef ControlInvalidationWindow = ({
  void Function() open,
  void Function() close,
});

/// In-flight control-plane request ledger: dispose mutual-exclusion
/// bookkeeping and round-trip skeleton for the macOS/Linux device handles.
/// Consumption surface is exactly three methods (closed encapsulation);
/// channel and window are constructor-injected, zero platform specifics
/// embedded.
final class ControlFlightLedger<Call, Result> {
  /// [channel]: control-plane channel closure (on macOS the reference
  /// must not be cached across idle periods); [invalidationWindow]:
  /// window hook pair, defaulting to a no-op pair — `invalidating: true`
  /// round trips on a real platform always carry real hooks.
  ControlFlightLedger(
    Future<Result> Function(Call call) channel, {
    ControlInvalidationWindow? invalidationWindow,
  }) : _channel = channel,
       _window = invalidationWindow ?? _noWindow;

  final Future<Result> Function(Call call) _channel;

  /// The invalidation window (real hooks or the default no-op pair).
  final ControlInvalidationWindow _window;

  static final ControlInvalidationWindow _noWindow = (
    open: () {},
    close: () {},
  );

  /// In-flight requests (close waits for settlement; cancel-scope
  /// members end Cancelled — see [roundTrip]).
  final List<_ControlFlight<dynamic>> _flights = [];

  /// Starts a control-plane round trip: the request runs through the
  /// channel closure (helper isolate); the reply is applied on the
  /// caller's side ([apply] — post-guard state work; a throw becomes
  /// the user-facing Future error).
  ///
  /// - [cancelScope]: cancel-scope member (non-ep0 transfer family; the
  ///   member set differs per platform — see the call sites). Dispose
  ///   completes it with `UsbTransferCancelledException` (first-wins);
  ///   a late real reply only runs [lateSideEffects];
  /// - [invalidating]: in-flight window for reset / setConfiguration
  ///   (open in the send-side synchronous segment, close at either
  ///   completion point);
  /// - [lateSideEffects]: internal application a late reply needs for
  ///   correct disposal after a synthetic sweep (a late
  ///   setConfiguration success still means the kernel reconfigured —
  ///   library state must follow). The user-facing Future is settled
  ///   and never rewritten.
  Future<T> roundTrip<T>(
    Call call, {
    required bool cancelScope,
    bool invalidating = false,
    required T Function(Result reply) apply,
    void Function(Result reply)? lateSideEffects,
  }) {
    if (invalidating) _window.open();
    final flight = _ControlFlight<T>(cancelScope: cancelScope);
    _flights.add(flight);
    _channel(call).then(
      (reply) {
        _flights.remove(flight);
        if (flight.swept) {
          // Swallow deliberately: an exception escaping lateSideEffects
          // would leave an unlistened future (zone-crash level) and skip
          // the window close and settled completion below (close would
          // hang). The user-facing Future is already synthetically
          // settled; current consumers have no throwing path.
          try {
            lateSideEffects?.call(reply);
          } on Object catch (_) {}
        } else {
          try {
            flight.completer.complete(apply(reply));
          } on Object catch (e, st) {
            flight.completer.completeError(e, st);
          }
        }
        if (invalidating) _window.close();
        flight.settled.complete();
      },
      onError: (Object e, StackTrace st) {
        _flights.remove(flight);
        if (invalidating) _window.close();
        if (!flight.swept) flight.completer.completeError(e, st);
        flight.settled.complete();
      },
    );
    return flight.completer.future;
  }

  /// Dispose sweep (cancel scope): in-flight control-class device-level
  /// operations are completed with Cancelled; the flight stays in the
  /// table until the real reply arrives (settled is what dispose waits
  /// on).
  void sweepCancelScope() {
    for (final flight in List.of(_flights)) {
      if (flight.cancelScope && !flight.swept) {
        flight.swept = true;
        flight.completeAsCancelled(
          const UsbTransferCancelledException(
            'dusb: handle closed — in-flight control-class device-level '
            'operations settle as Cancelled',
          ),
        );
      }
    }
  }

  /// Completion face for owning-side processing of in-flight requests
  /// (dispose waits on it; also covers completeness of owning-side state
  /// application). If the helper hangs, this never completes — close
  /// hangs with it while the event loop stays alive.
  Future<void> awaitInFlight() => Future.wait([
    for (final flight in List.of(_flights)) flight.settled.future,
  ]);
}

/// One in-flight control-plane request (reconciliation face of the
/// dispose mutual-exclusion protocol).
final class _ControlFlight<T> {
  _ControlFlight({required this.cancelScope});

  /// Cancel-scope member (dispose completes it with Cancelled,
  /// first-wins).
  final bool cancelScope;

  /// User-facing Future (apply result / failure / synthetic Cancelled).
  final Completer<T> completer = Completer<T>();

  /// Owning-side processing completion (dispose waits on it; a hung
  /// helper leaves it pending — see [ControlFlightLedger.awaitInFlight]).
  final Completer<void> settled = Completer<void>();

  /// Already synthetically completed by the dispose sweep (a late real
  /// reply only runs lateSideEffects).
  bool swept = false;

  void completeAsCancelled(Object error) {
    completer.completeError(error);
  }
}
