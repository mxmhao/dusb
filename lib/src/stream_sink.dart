/// Library core: the stream / sink pipeline assembly layer — the
/// third transfer layer (the Dart counterpart of nusb::io, push
/// shaped). stream (IN) keeps `numTransfers` in flight with
/// pause-driven backpressure; sink (OUT) batches optionally and
/// flushes at close. Pipeline death typing: a pipeline dies with the
/// settlement type of its transfers (cancelAll / release / close →
/// Cancelled; disconnect → Disconnected; reset / setConfiguration →
/// Invalidated), kills issued by the handle-side teardown
/// orchestration ([TransferPipeline.pipelineShutdown]). Only
/// [UsbStream] / [UsbStreamSink] enter the public export face; the
/// other public names serve cross-file collaboration inside the
/// library.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'exceptions.dart';
import 'transfer.dart';

/// Death-notification face for active pipelines (the kill entry —
/// invoked uniformly by the cancelAll / release / close / disconnect
/// / reset / setConfiguration teardown orchestration; idempotent:
/// a no-op on already-dead pipelines).
abstract interface class TransferPipeline {
  /// Pipeline death: a stream closes with [cause] as its error; a
  /// sink's `done` fails with [cause] and its internal queue is
  /// dropped.
  void pipelineShutdown(UsbTransferException cause);
}

/// Pipeline ↔ endpoint collaboration face (the shared section for
/// both directions).
abstract interface class EndpointPipelineHost {
  /// Registers an active pipeline (at stream subscription / sink
  /// creation; the precondition for the criterion visibility —
  /// register before submitting).
  void pipelineAttach(TransferPipeline pipeline);

  /// Unregisters (invoked uniformly on the death path — normal
  /// close, subscription cancel, kill).
  ///
  /// Host leniency contract: must tolerate unregistering a pipeline
  /// that was **never registered** (idempotent no-op) — in the
  /// born-dead shape a sink's creation is refused (its `_fail` runs
  /// before attach), yet that `_fail` death path still calls this
  /// face.
  void pipelineDetach(TransferPipeline pipeline);

  /// Whether a timed-exclusivity placeholder is currently held (the
  /// rejection criterion for stream subscription / sink creation:
  /// while a timed convenience call is in flight on an interrupt
  /// endpoint, new pipelines close with
  /// `UsbEndpointExclusiveException`).
  bool get pipelineTimedExclusiveHeld;

  /// Cancels all in-flight transfers of this pipeline and waits for
  /// settlement (subscription-cancel orchestration — touches only
  /// this pipeline's transfers; bare submits on the same endpoint
  /// are unaffected).
  Future<void> pipelineCancel(TransferPipeline pipeline);
}

/// Pipeline collaboration face of an IN endpoint (stream consumer).
abstract interface class InEndpointPipelineHost
    implements EndpointPipelineHost {
  /// Pipeline submission (an in-library channel: freezing and
  /// exclusivity refusals are transparent to the pipeline; errors
  /// from the completion side).
  Future<UsbTransferInResult> pipelineSubmitIn(
    int length,
    TransferPipeline pipeline,
  );
}

/// Pipeline collaboration face of an OUT endpoint (sink consumer).
abstract interface class OutEndpointPipelineHost
    implements EndpointPipelineHost {
  /// Pipeline submission (semantics as
  /// [InEndpointPipelineHost.pipelineSubmitIn]).
  Future<int> pipelineSubmitOut(Uint8List data, TransferPipeline pipeline);

  /// Pipeline ZLP submission (the carrier for the sink's
  /// `terminateWithZeroLengthPacket` at close — a zero-length bulk
  /// OUT write submitted after all in-flight writes).
  Future<void> pipelineSubmitZlp(TransferPipeline pipeline);
}

/// The pipeline-rejection message for the timed-exclusivity
/// direction (shared by stream subscription and sink creation;
/// program on the type, not the message).
UsbEndpointExclusiveException _pipelineExclusiveRejection(String what) =>
    UsbEndpointExclusiveException(
      'dusb: $what never reaches the system — timed convenience calls on '
      'macOS interrupt endpoints are mutually exclusive with concurrent '
      'transfers: a timed convenience call is in flight (a timing conflict '
      '— retrying after the in-flight settlement succeeds)',
    );

// ---------------------------------------------------------------------------
// stream (IN pipeline)
// ---------------------------------------------------------------------------

/// Everything the [UsbStream] wrapper needs from a pipeline: the
/// listen face and the depth knob. Two pipeline shapes share this
/// face — the live [_StreamPipeline] and the born-dead
/// [_FrozenStreamPipeline].
abstract interface class _StreamPipelineFace {
  /// The listen face (all of `listen`'s behavior lives here).
  Stream<Uint8List> get stream;

  /// The depth knob (always `StateError` when dead — both shapes).
  void setNumTransfers(int numTransfers);
}

/// Carrier for the early-exit path of `stream()` on a dead endpoint:
/// the frozen stream appears in [UsbStream] shape — listen behavior
/// is carried by the born-dead pipeline (an error stream of frozen
/// submits; death-type classification happens handle-side),
/// `setNumTransfers` always throws `StateError` (same as a dead live
/// pipeline).
UsbStream makeFrozenUsbStream(Stream<Uint8List> frozen) =>
    UsbStream._(_FrozenStreamPipeline(frozen));

/// The assembly implementation of stream(). The factory parameters
/// are the public API shape (domains already checked synchronously
/// at the endpoint entry — mps multiples / positive depth); the
/// pipeline's internal submission parameters are always legal.
UsbStream makeEndpointStream(
  InEndpointPipelineHost host, {
  required int transferSize,
  required int numTransfers,
  required bool splitOnShortPacket,
}) => UsbStream._(
  _StreamPipeline(
    host,
    transferSize: transferSize,
    numTransfers: numTransfers,
    splitOnShortPacket: splitOnShortPacket,
  ),
);

/// The public return type of `stream()`: the [Stream] face unchanged
/// (an additive narrowing — existing callers using it as a `Stream`
/// are unaffected) plus the runtime depth knob [setNumTransfers].
/// Since the wrapper-collapse refactor the wrapper knows exactly one
/// concept, "pipeline" (live and born-dead shapes share the
/// [_StreamPipelineFace]).
final class UsbStream extends Stream<Uint8List> {
  UsbStream._(this._pipeline);

  final _StreamPipelineFace _pipeline;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _pipeline.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  /// Adjusts the pipeline depth at runtime. **Deepening** submits up
  /// to the new depth immediately; **shallowing** merely stops
  /// replenishing — in-flight transfers wind down naturally
  /// (**nothing cancelled**). Orthogonal to subscription `pause()`
  /// (while paused only the target changes; `resume()` continues at
  /// the new depth). Before subscription it only sets the initial
  /// value. A dead pipeline throws `StateError`; [numTransfers] < 1
  /// throws `ArgumentError` — stopping has exactly two doors,
  /// `pause()` (temporary) and cancelling the subscription
  /// (terminal); no zero-value third shape.
  void setNumTransfers(int numTransfers) =>
      _pipeline.setNumTransfers(numTransfers);
}

/// The born-dead pipeline: no host, nothing in flight; the listen
/// face is the frozen error stream (listening closes it with the
/// death error — Cancelled / Invalidated typing happens handle-side
/// in `_frozenSubmit`), `setNumTransfers` always `StateError` (same
/// rule as a dead live pipeline).
final class _FrozenStreamPipeline implements _StreamPipelineFace {
  _FrozenStreamPipeline(this.stream);

  @override
  final Stream<Uint8List> stream;

  @override
  void setNumTransfers(int numTransfers) {
    throw StateError(
      'dusb: the stream pipeline is dead (a frozen stream on a dead '
      'endpoint — the subscription closes with Cancelled); depth can no '
      'longer be set',
    );
  }
}

final class _StreamPipeline implements TransferPipeline, _StreamPipelineFace {
  _StreamPipeline(
    this._host, {
    required int transferSize,
    required int numTransfers,
    required bool splitOnShortPacket,
  }) : _transferSize = transferSize, // ignore: prefer_initializing_formals
       _numTransfers = numTransfers, // ignore: prefer_initializing_formals
       _split = splitOnShortPacket;

  final InEndpointPipelineHost _host;
  final int _transferSize;

  /// Pipeline depth (initial value at subscription; adjustable at
  /// runtime via [setNumTransfers]).
  int _numTransfers;

  final bool _split;

  late final StreamController<Uint8List> _controller =
      StreamController<Uint8List>(
        onListen: _onListen,
        onPause: _onPaused,
        onResume: _onResumed,
        onCancel: _onCancel,
      );

  int _inFlight = 0;

  /// Subscription paused: stop replenishing in flight — once the
  /// current set is collected, no new submissions.
  bool _paused = false;

  /// Pipeline dead (subscription cancelled / transfer error / kill):
  /// no more replenishing; completion callbacks ignored.
  bool _dead = false;

  /// Subscribed: the precondition for setNumTransfers to trigger
  /// replenishment — before subscription it only sets the initial
  /// value (no submitting through the setter: register before
  /// submitting).
  bool _started = false;

  /// Cross-transfer accumulation in split mode (the flip side of
  /// "chunk boundaries carry no USB meaning": short-packet
  /// boundaries become message boundaries, and full transfers' data
  /// waits for the short packet before being cut out).
  final List<Uint8List> _carry = [];

  @override
  Stream<Uint8List> get stream => _controller.stream;

  /// Runtime depth adjustment (semantic home: the
  /// [UsbStream.setNumTransfers] dartdoc).
  @override
  void setNumTransfers(int numTransfers) {
    if (numTransfers < 1) {
      throw ArgumentError.value(
        numTransfers,
        'numTransfers',
        'pipeline depth must be positive (depth is the caller\'s '
            'responsibility; the library keeps at least 1; to stop the '
            'stream, pause or cancel the subscription)',
      );
    }
    if (_dead) {
      throw StateError(
        'dusb: the stream pipeline is dead (subscription cancelled / error '
        'close / killed by cancelAll·release·close); depth can no longer '
        'be set',
      );
    }
    _numTransfers = numTransfers;
    // While paused, no replenishment fires (the _fill loop condition
    // is self-guarding — depth and pause stay orthogonal); before
    // subscription, only the initial value changes (_onListen fills
    // to the new depth).
    if (_started) _fill();
  }

  void _onListen() {
    _started = true;
    // Timed exclusivity in flight: the subscription closes with the
    // same error (a simulated completion, nothing enters the
    // system). The criterion check shares the synchronous section
    // with attach (atomicity of the same spirit as the guard-then-
    // submit ordering).
    if (_host.pipelineTimedExclusiveHeld) {
      _dead = true;
      _controller.addError(_pipelineExclusiveRejection('stream subscription'));
      _controller.close();
      return;
    }
    _host.pipelineAttach(this);
    _fill();
  }

  void _onPaused() => _paused = true;

  void _onResumed() {
    _paused = false;
    _fill();
  }

  /// Subscription cancel: cancel this stream's whole in-flight set
  /// internally and wait for settlement (stop submitting first, then
  /// cancel — no new submits after); already-delivered chunks are
  /// not withdrawn (inherent Dart Stream semantics). The Future
  /// returned by onCancel *is* the "wait for settlement" — cancel()
  /// waits for it synchronously.
  Future<void> _onCancel() async {
    if (_dead) return;
    _dead = true;
    _host.pipelineDetach(this);
    await _host.pipelineCancel(this);
  }

  /// Replenishing loop: keep numTransfers in flight (initial value
  /// at subscription, adjustable at runtime; nothing replenished
  /// while paused or dead).
  void _fill() {
    while (!_dead && !_paused && _inFlight < _numTransfers) {
      _inFlight++;
      _host
          .pipelineSubmitIn(_transferSize, this)
          .then(_transferOk, onError: _transferError);
    }
  }

  void _transferOk(UsbTransferInResult r) {
    _inFlight--;
    if (_dead) return;
    if (_split) {
      _carry.add(r.data);
      if (r.actualLength < _transferSize) {
        // Short packet (zero-length included) = message boundary:
        // cut out the accumulation and deliver.
        if (_carry.length == 1) {
          _controller.add(_carry.single);
        } else {
          var total = 0;
          for (final c in _carry) {
            total += c.length;
          }
          final merged = Uint8List(total);
          var off = 0;
          for (final c in _carry) {
            merged.setRange(off, off + c.length, c);
            off += c.length;
          }
          _controller.add(merged);
        }
        _carry.clear();
      }
    } else {
      // Continuous-stream default: one chunk per transfer (chunk
      // boundaries are an implementation freedom — callers must not
      // rely on them).
      _controller.add(r.data);
    }
    _fill();
  }

  void _transferError(Object e) {
    _inFlight--;
    if (_dead) return;
    _dead = true;
    _host.pipelineDetach(this);
    // A transfer settling with UsbTransferException = the stream
    // closes with that error (external cancelAll → Cancelled,
    // disconnect → Disconnected, reset/setConfiguration →
    // Invalidated, STALL/Fault likewise — a pipeline dies with the
    // settlement type of its transfers). Non-transfer exceptions
    // (theoretically unreachable) pass through unchanged.
    _controller.addError(e);
    _controller.close();
  }

  @override
  void pipelineShutdown(UsbTransferException cause) {
    if (_dead) return;
    _dead = true;
    _host.pipelineDetach(this);
    _controller.addError(cause);
    _controller.close();
  }
}

// ---------------------------------------------------------------------------
// sink (OUT pipeline)
// ---------------------------------------------------------------------------

/// The assembly implementation of sink(). [zlpAllowed] = the endpoint
/// is bulk (the boundary of `terminateWithZeroLengthPacket` — ZLP is
/// a bulk termination semantic, unavailable on interrupt endpoints).
UsbStreamSink makeEndpointSink(
  OutEndpointPipelineHost host, {
  int? bufferSize,
  required bool terminateWithZeroLengthPacket,
  required bool zlpAllowed,
}) => UsbStreamSink._(
  _SinkPipeline(
    host,
    bufferSize: bufferSize,
    terminateWithZeroLengthPacket: terminateWithZeroLengthPacket,
    zlpAllowed: zlpAllowed,
  ),
);

/// The public return type of `sink()`: the [StreamSink] face
/// unchanged (an additive narrowing — custom sinks implementing
/// StreamSink keep working for callers) plus the runtime in-flight
/// cap knob [setNumTransfers].
final class UsbStreamSink implements StreamSink<Uint8List> {
  UsbStreamSink._(this._pipeline);

  final _SinkPipeline _pipeline;

  /// The sink's settlement Future: its outcome is raced by flush
  /// completion, pipeline kill (cancelAll·release·close·disconnect·
  /// reset·setConfiguration) and `addError` injection — **whichever
  /// settles first wins**; late arrivals (e.g. the ZLP's own outcome
  /// after the pipeline was killed inside the ZLP in-flight window)
  /// are silently dropped and produce no unhandled errors.
  @override
  Future<void> get done => _pipeline.done;

  @override
  void add(Uint8List data) => _pipeline.add(data);

  /// [error] is not forwarded to the device — it counts as a
  /// pipeline-error settlement: done fails with it (non-transfer
  /// errors wrapped in `UsbOtherException`), the internal queue is
  /// dropped, [stackTrace] passes through to done's error stack.
  /// After done has settled: a silent no-op (StreamSink convention).
  /// **After `close()` is initiated (flushing, the ZLP in-flight
  /// window included): synchronous `StateError`** (same law as [add]
  /// — a flushing-time injection could rewrite done's outcome).
  /// During `addStream`: deliberately no guard — the kill-injection
  /// path (the sink dies with the error; see [addStream]).
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _pipeline.addError(error, stackTrace);

  /// Enqueues the source stream's items one by one (internal delivery
  /// bypasses the "no direct add during addStream" guard); source
  /// completion completes the addStream Future (the sink stays open);
  /// a source error or an enqueue failure settles it with the same
  /// error and **cancels the source subscription**. When the sink
  /// dies mid-addStream (kill / transfer error / `addError`), the
  /// source subscription is cancelled and the Future settles with
  /// the sink's death error (same as done) — a stalled source (the
  /// real shape after a disconnect) no longer hangs the caller. A
  /// synchronous throw from the source's `listen` rethrows after
  /// resetting the in-progress flag (the sink is not bricked).
  @override
  Future<void> addStream(Stream<Uint8List> stream) =>
      _pipeline.addStream(stream);

  @override
  Future<void> close() => _pipeline.close();

  /// Adjusts the in-flight submission cap at runtime: at most
  /// [numTransfers] writes in flight at the OS; beyond the cap, new
  /// `add`s enter an internal queue, released FIFO as writes settle
  /// (**`add` stays void, unbounded and unobservable** — exceeding
  /// the cap manifests as memory queueing, not blocking).
  /// **Deepening** releases queued data immediately; **shallowing**
  /// only stops releasing (**nothing cancelled**, queued data not
  /// lost). No cap by default; once set there is no "back to
  /// uncapped" door. [numTransfers] < 1 throws `ArgumentError`;
  /// after `close()` is initiated or done has settled,
  /// `StateError`. Queued data is snapshotted at enqueue.
  void setNumTransfers(int numTransfers) =>
      _pipeline.setNumTransfers(numTransfers);
}

final class _SinkPipeline implements StreamSink<Uint8List>, TransferPipeline {
  _SinkPipeline(
    this._host, {
    int? bufferSize,
    required bool terminateWithZeroLengthPacket,
    required this._zlpAllowed,
  }) : _batchSize = bufferSize,
       _terminateZlp = terminateWithZeroLengthPacket {
    // A sink **created** while a timed convenience call holds
    // exclusivity on an interrupt endpoint closes with
    // UsbEndpointExclusiveException (its enqueues and internal
    // submissions are refused — a dead sink's add throws
    // StateError); an earlier-existing sink is part of the
    // exclusivity criterion instead (the timed call is refused) —
    // not this scenario.
    if (_host.pipelineTimedExclusiveHeld) {
      _fail(_pipelineExclusiveRejection('sink creation'));
      return;
    }
    // Interrupt endpoint + terminateWithZeroLengthPacket: an
    // argument-error shape — ZLP is a bulk termination semantic.
    // Creation is not blocked (the sink's remaining functionality is
    // identical); at close, the ZLP expression settles from the
    // completion side (done) with UsbInvalidTransferException
    // (_maybeFinishClose).
    // Created = active (criterion "created and not closed", flushing
    // included: the registration persists until done settles).
    _host.pipelineAttach(this);
    if (_batchSize != null) _batch = Uint8List(_batchSize);
  }

  final OutEndpointPipelineHost _host;
  final int? _batchSize;
  final bool _terminateZlp;
  final bool _zlpAllowed;

  final Completer<void> _done = Completer<void>();

  /// close() initiated (flushing — the active-pipeline registration
  /// persists until the flush completes).
  bool _closing = false;

  /// Pipeline dead (done settled): later adds throw StateError, the
  /// queue is dropped.
  bool get _dead => _done.isCompleted;

  /// Batching buffer (bufferSize mode; no batching by default — each
  /// add is one transfer immediately).
  Uint8List? _batch;
  int _batched = 0;

  /// In-flight transfer count (the close-flush wait face).
  int _active = 0;

  /// In-flight submission cap: null = uncapped by default (the
  /// behavior until first set); once set, a cap exists.
  int? _numTransfers;

  /// Cap queue: data entering here once in flight reaches the cap
  /// (**snapshotted at enqueue** — the same alias discipline as the
  /// synchronous-segment copy in submissions; a full batch is a view
  /// of `_batch`, reusing the buffer, so enqueuing must copy out of
  /// the alias), released FIFO after settlement. Empty while
  /// uncapped (never traversed).
  final Queue<Uint8List> _queued = Queue<Uint8List>();

  bool _inAddStream = false;

  /// In-flight addStream bookkeeping: used by `_fail`'s abortion —
  /// cancel the source subscription and settle the addStream Future
  /// with the same error. Non-null while `_inAddStream == true`
  /// (may be null at the moment the listen-throws path resets the
  /// flag — consumers guard the null).
  Completer<void>? _addStreamCompleter;
  StreamSubscription<Uint8List>? _addStreamSub;

  // ----- StreamSink -----

  @override
  Future<void> get done => _done.future;

  @override
  void add(Uint8List data) {
    if (_inAddStream) {
      throw StateError(
        'dusb: no direct add while addStream is in progress (StreamSink contract)',
      );
    }
    _addUnchecked(data);
  }

  /// The enqueue body of [add] (the post-guard section) —
  /// [addStream]'s internal delivery goes through here: the
  /// `_inAddStream` guard only intercepts **external** direct adds
  /// (the StreamSink contract); internal delivery is its authorized
  /// path (a test-review-era fix: the original addStream listen
  /// handler called `add(d)`, hit its own guard, and deadlocked —
  /// every addStream ended in StateError).
  void _addUnchecked(Uint8List data) {
    if (data.isEmpty) {
      // The enqueue-side counterpart of the zero-length-OUT
      // rejection philosophy: empty data is meaningless on the wire;
      // the argument domain throws synchronously (ZLP intent goes
      // to terminateWithZeroLengthPacket) — add is a synchronous
      // method with no transfer Future to hang a completion-side
      // error on, unlike write(empty)'s completion-side channel.
      throw ArgumentError.value(
        data,
        'data',
        'a zero-length add is meaningless (ZLP belongs to terminateWithZeroLengthPacket)',
      );
    }
    if (_dead) {
      throw StateError(
        'dusb: sink is closed (done already settled); no further add',
      );
    }
    if (_closing) {
      throw StateError(
        'dusb: sink close() is in flight (flushing); no further add (StreamSink contract)',
      );
    }
    final batch = _batch;
    final size = _batchSize;
    if (batch == null || size == null) {
      _submit(data);
      return;
    }
    // Batching: accumulate to bufferSize then send (sent length =
    // exactly one batch), the overflow stays in the buffer; copy
    // timing = add's synchronous segment (later modifications of
    // data have no effect).
    var off = 0;
    while (off < data.length) {
      final n = (data.length - off) < (size - _batched)
          ? (data.length - off)
          : (size - _batched);
      batch.setRange(_batched, _batched + n, data, off);
      _batched += n;
      off += n;
      if (_batched == size) {
        _submit(Uint8List.sublistView(batch, 0, size));
        _batched = 0;
      }
    }
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    // StreamSink contract: a sink does not forward upstream errors to
    // the device — this counts as a pipeline-error settlement (done
    // fails with the error, queue dropped; same shape as the transfer
    // error path).
    if (_dead) return;
    // Flushing-time guard: an error injected after close() is
    // initiated could rewrite done's outcome (the ZLP in-flight
    // window included) — same law as add, synchronous StateError;
    // no guard during addStream = the kill-injection path (the
    // deliberate asymmetry with add; [_fail] aborts an in-flight
    // addStream with the same error).
    if (_closing) {
      throw StateError(
        'dusb: sink close() is in flight (flushing); no further addError (same law as add)',
      );
    }
    _fail(error, stackTrace);
  }

  @override
  Future<void> addStream(Stream<Uint8List> stream) {
    if (_inAddStream) {
      throw StateError('dusb: an addStream is already in progress');
    }
    if (_dead) {
      throw StateError(
        'dusb: sink is closed (done already settled); no further addStream',
      );
    }
    _inAddStream = true;
    final completer = Completer<void>();
    late final StreamSubscription<Uint8List> sub;
    try {
      sub = stream.listen(
        (d) {
          try {
            _addUnchecked(d); // internal delivery path (guard bypassed)
          } catch (e, s) {
            _clearAddStream(); // reset (else the sink sticks in-progress)
            completer.completeError(e, s);
            sub.cancel();
          }
        },
        onError: (Object e, StackTrace s) {
          _clearAddStream(); // the error path resets too (no onDone coming)
          completer.completeError(e, s);
        },
        onDone: () {
          _clearAddStream();
          completer.complete();
        },
        cancelOnError: true,
      );
    } catch (e) {
      // listen threw synchronously (e.g. a unicast source already
      // subscribed): reset then rethrow — otherwise `_inAddStream`
      // sticks forever and every later add / addStream / close is
      // permanently refused. Only the flag is reset here, not the
      // two bookkeeping fields — their assignment happens after
      // listen returns (still null in this window).
      _inAddStream = false;
      rethrow;
    }
    _addStreamCompleter = completer;
    _addStreamSub = sub;
    return completer.future;
  }

  /// The clear-face for in-flight addStream bookkeeping: the shared
  /// wrap-up of the source's three settlement paths (enqueue failure
  /// / source error / source completion) — reset the flag and clear
  /// the two bookkeeping fields. [_fail]'s abortion path does not go
  /// through here (its error-settlement sequence carries its own
  /// equivalent cleanup; see the note inside).
  void _clearAddStream() {
    _inAddStream = false;
    _addStreamCompleter = null;
    _addStreamSub = null;
  }

  @override
  Future<void> close() {
    if (_inAddStream) {
      throw StateError(
        'dusb: no close while addStream is in progress (StreamSink contract)',
      );
    }
    if (_closing || _dead) return done;
    _closing = true;
    // Flush: sub-batch data goes out as one transfer (full batches
    // already left; the queue is always empty in no-batching mode).
    if (_batched > 0) {
      _submit(Uint8List.sublistView(_batch!, 0, _batched));
      _batched = 0;
    }
    _maybeFinishClose();
    return done;
  }

  // ----- Internal orchestration -----

  /// Runtime cap adjustment (semantic home: the
  /// [UsbStreamSink.setNumTransfers] dartdoc).
  void setNumTransfers(int numTransfers) {
    if (numTransfers < 1) {
      throw ArgumentError.value(
        numTransfers,
        'numTransfers',
        'the in-flight cap must be positive (nusb asserts the same on '
            'the write side; stopping the flow means no further add / '
            'close — no third form exists)',
      );
    }
    if (_closing || _dead) {
      throw StateError(
        'dusb: sink is closed (close in flight [flushing], or done '
        'already settled); the in-flight cap can no longer be set',
      );
    }
    _numTransfers = numTransfers;
    _drain();
  }

  /// Submission gate: at the cap, enqueue internally (a snapshot
  /// copy); otherwise submit immediately.
  void _submit(Uint8List data) {
    final cap = _numTransfers;
    if (cap != null && _active >= cap) {
      _queued.add(Uint8List.fromList(data));
      return;
    }
    _submitNow(data);
  }

  void _submitNow(Uint8List data) {
    _active++;
    _host
        .pipelineSubmitOut(data, this)
        .then(
          (_) => _settled(),
          onError: (Object e, StackTrace s) {
            // Any transfer failure: done reports the error, queue
            // dropped (same shape as the teardown paths — a pipeline
            // dies with the settlement type of its transfers). Stack
            // passes through.
            if (!_dead) _fail(e, s);
            _settled();
          },
        );
  }

  /// Queue release: while in flight is below the cap, release queue
  /// heads FIFO (the shared wrap-up of the settle / deepen /
  /// close-flush paths).
  void _drain() {
    final cap = _numTransfers;
    while (_queued.isNotEmpty && (cap == null || _active < cap)) {
      _submitNow(_queued.removeFirst());
    }
  }

  void _settled() {
    _active--;
    _drain();
    _maybeFinishClose();
  }

  /// The close-flush wrap-up: once the queue is drained and all
  /// in-flight transfers have settled — terminateZlp ? on bulk,
  /// submit the zero-length write (all writes before that expression
  /// point have completed — queued data included) / on interrupt,
  /// settle with UsbInvalidTransferException : complete directly.
  void _maybeFinishClose() {
    if (!_closing || _active > 0 || _queued.isNotEmpty || _done.isCompleted) {
      return;
    }
    if (_terminateZlp) {
      if (_zlpAllowed) {
        _host
            .pipelineSubmitZlp(this)
            .then(
              (_) {
                // Double-completion race guard: if the pipeline was
                // killed inside the ZLP in-flight window
                // (pipelineShutdown / addError already settled done
                // via _fail), a second completion here would let a
                // StateError escape into the discarded then-result
                // Future = an unhandled async error — first settled
                // wins (the error precedence is by design, not by
                // race). Skipping pipelineDetach on the early exit
                // is harmless: _fail detached first and host detach
                // is idempotent.
                if (_done.isCompleted) return;
                _host.pipelineDetach(this);
                _done.complete();
              },
              onError: (Object e, StackTrace s) {
                if (_done.isCompleted) return; // same guard, error branch
                _host.pipelineDetach(this);
                _done.completeError(e, s);
              },
            );
        return;
      }
      _host.pipelineDetach(this);
      _done.completeError(
        const UsbInvalidTransferException(
          'dusb: the sink-closing ZLP never reaches the system — '
          'terminateWithZeroLengthPacket is a bulk termination semantic, '
          'unavailable on interrupt endpoints (an argument-error shape — '
          'retrying is pointless)',
        ),
      );
      return;
    }
    _host.pipelineDetach(this);
    _done.complete();
  }

  /// The unified death entry: done fails with [error], the queue is
  /// dropped, the active registration is unregistered; an in-flight
  /// addStream aborts with the same error (source subscription
  /// cancelled — a stalled source leaves the caller a failure exit).
  /// Idempotent. [stackTrace] passes through to done's / addStream's
  /// error stack (default null = `StackTrace.empty`, same as the
  /// Completer default).
  void _fail(Object error, [StackTrace? stackTrace]) {
    if (_done.isCompleted) return;
    _host.pipelineDetach(this);
    _batched = 0; // queue dropped (pending data in the batching buffer)
    _queued.clear(); // cap queue dropped too (data never entered the system)
    final doneError = error is UsbTransferException
        ? error
        : UsbOtherException(
            'dusb: sink received a non-transfer-family error: $error',
          );
    // **Settle done before cancelling the source subscription**: the
    // source's onCancel may re-enter this method synchronously (e.g.
    // it calls addError) — settling done first dissolves the
    // re-entrant call through the idempotent early exit; the reverse
    // order (cancel first, settle after) lets the re-entrant call
    // completeError first, and the outer tail's second completion
    // would throw StateError **synchronously** into the killing call
    // chain (the synchronous section of the teardown orchestration
    // containing pipelineShutdown — same family as the ZLP-window
    // guard, different exit).
    _done.completeError(doneError, stackTrace);
    if (_inAddStream) {
      final sub = _addStreamSub;
      final addStreamCompleter = _addStreamCompleter;
      _clearAddStream();
      sub?.cancel();
      if (addStreamCompleter != null && !addStreamCompleter.isCompleted) {
        addStreamCompleter.completeError(doneError, stackTrace);
      }
    }
  }

  @override
  void pipelineShutdown(UsbTransferException cause) => _fail(cause);
}
