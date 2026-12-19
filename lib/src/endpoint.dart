/// Endpoints and the three-layer transfer API:
///
/// 1. **Core `submit`**: one Future per transfer. Completions arrive in
///    submission order (FIFO); ignoring the Future does not cancel —
///    the transfer still runs and is reaped by its completion callback
///    (Dart Futures cannot be cancelled, which maps exactly onto
///    nusb's ABANDONED state).
/// 2. **Convenience `read` / `write`**: single-shot with timeout
///    (implemented as per-transfer timeouts, coexisting with
///    pipelines; only macOS interrupt endpoints retain exclusivity).
/// 3. **Pipelines `stream` / `sink`**: concurrent transfer pipelines.
///
/// Cancellation has a single granularity: `cancelAll()` (whole
/// endpoint, like nusb — no per-transfer cancel).
library;

import 'dart:async';
import 'dart:typed_data';

import 'descriptors.dart';
import 'stream_sink.dart';
import 'transfer.dart';

/// An endpoint: bulk or interrupt, direction fixed by its address.
sealed class UsbEndpoint {
  /// Endpoint address including the direction bit, e.g. `0x81`.
  int get endpointAddress;

  /// Bulk or interrupt.
  UsbEndpointType get endpointType;

  /// wMaxPacketSize — IN submission lengths must be multiples of it.
  int get maxPacketSize;

  /// Number of submitted, unsettled transfers.
  int get pending;

  /// Cancels **all** currently outstanding transfers on this endpoint
  /// (the in-flight set at call time — later submits are unaffected
  /// and deliver normally).
  ///
  /// Asynchronous and not immediate: cancelled transfers still wait
  /// for their real settlement; their Futures complete with
  /// UsbTransferCancelledException (possibly carrying partial data),
  /// and the returned Future completes once the whole cancelled set
  /// has settled.
  ///
  /// Active streams close with UsbTransferCancelledException, active
  /// sinks end the same way (done errors, internal queue dropped —
  /// same shape as release/close teardown; to interrupt in-flight
  /// work while keeping the pipeline, use subscription `pause()`).
  /// The endpoint itself stays usable (new submits, subscriptions and
  /// sinks work as usual afterwards).
  Future<void> cancelAll();

  /// Recovers the endpoint after a STALL. Prefer calling with nothing
  /// in flight — CLEAR_HALT interaction with pending transfers has no
  /// cross-platform-consistent semantics (advisory; the library does
  /// not enforce it).
  Future<void> clearHalt();

  /// Leases a buffer from the owning device's handle-level pool (the
  /// zero-copy channel). Allocation is comparatively expensive;
  /// allocate once and reuse in a loop, and return buffers with
  /// [UsbBuffer.release]. Buffers are usable across the device's
  /// endpoints; the canonical entry point is
  /// `UsbDeviceHandle.allocateBuffer` (the pool lives as long as the
  /// handle — this convenience entry dies with the interface).
  ///
  /// First allocations come from native memory (see
  /// [UsbBuffer.isZeroCopy] for per-platform DMA directness); released
  /// buffers may be reused internally (exact-fit or otherwise — the
  /// capacity ≡ requested-length invariant always holds).
  UsbBuffer allocateBuffer(int length);
}

/// An IN endpoint (device → host).
abstract base class UsbInEndpoint extends UsbEndpoint {
  /// Core submission: queues an IN transfer and returns the Future of
  /// **this** transfer.
  ///
  /// - [length] must be a multiple of maxPacketSize, else the Future
  ///   ends with UsbInvalidTransferException — the submission itself
  ///   never errors; errors are delivered uniformly from the
  ///   completion side (see [stream] for the short-read escape). A
  ///   zero [length] ends the same way (a zero-length IN has nothing
  ///   to receive and is meaningless on the wire).
  /// - Submitting with a [buffer] takes the lease channel: the OS
  ///     writes straight into pool memory and
  ///     [UsbTransferInResult.data] is the buffer view (zero copy;
  ///     aliasing rules on that class). Buffer misuse (dead / in
  ///     flight / foreign device / insufficient capacity) also ends
  ///     with UsbInvalidTransferException from the completion side,
  ///     leaving the buffer state unchanged.
  /// - Several submits at once form a concurrent pipeline (the only
  ///   exception: timed convenience calls on macOS interrupt endpoints
  ///   — see [read]; bulk endpoints have no such constraint);
  ///   completions deliver in submission order.
  /// - Disconnect / cancellation / STALL end with the corresponding
  ///   UsbTransferException subclass, possibly carrying partial data
  ///   (`partialData` is always an owned copy).
  Future<UsbTransferInResult> submit(int length, {UsbBuffer? buffer});

  /// Convenience single-shot: submit + await internally. [length] must
  /// be a multiple of maxPacketSize (as [submit], else completes with
  /// UsbInvalidTransferException); **the returned data is already
  /// truncated to actualLength** (shorter than requested when the
  /// transfer ends on a short packet — the everyday path for
  /// message-style devices, not an error). Zero [length] completes
  /// with UsbInvalidTransferException (as [submit]).
  ///
  /// Timeouts are implemented per transfer and coexist safely with
  /// concurrent submits / streams / sinks; only **macOS interrupt
  /// endpoints** lack a per-transfer timeout carrier — there, a
  /// [timeout] requires the endpoint to have **no active pipeline**
  /// (a live stream subscription — paused ones included — or an
  /// unclosed sink, flushing ones included) **and no in-flight
  /// transfers**; the exclusivity is enforced in both directions, and
  /// violations settle with UsbEndpointExclusiveException **from the
  /// completion side** (a timing conflict: retrying after the blocking
  /// convenience call settles succeeds — distinct from an argument
  /// error). `timeout: null` arms no timer, never cancels, and
  /// requires no exclusivity on any endpoint type.
  ///
  /// On [timeout] expiry the Future completes with
  /// UsbTimeoutException (null = wait indefinitely; `Duration.zero` =
  /// immediate timeout); partial data received before expiry is
  /// delivered as the exception's `partialData` (always an owned
  /// copy).
  Future<Uint8List> read(int length, {Duration? timeout});

  /// Pipeline read: keeps [numTransfers] transfers in flight,
  /// delivering a chunk each time one fills.
  ///
  /// - [transferSize] defaults to min(maxPacketSize × 16, 64 KiB) (a
  ///   deterministic value — regressions and goldens may rely on it).
  /// - By default the data is treated as one continuous stream (chunk
  ///   boundaries carry no USB meaning); [splitOnShortPacket] = true
  ///   splits on short-packet boundaries (for message-style
  ///   protocols).
  /// - **Runtime depth control**: the returned [UsbStream] adds
  ///   `setNumTransfers` on top of the [Stream] face — deepening
  ///   submits immediately, shallowing merely stops replenishing
  ///   (in-flight transfers wind down naturally, nothing cancelled);
  ///   orthogonal to subscription `pause()`.
  /// - **Cancelling the subscription** runs `cancelAll()` on the
  ///   stream's in-flight transfers internally and waits for
  ///   settlement; already-delivered chunks are not withdrawn.
  /// - **Slow consumers**: `pause()` stops replenishing the in-flight
  ///   set (once the current [numTransfers] are collected, no new
  ///   submissions) and `resume()` continues — the natural Dart
  ///   Stream backpressure hookup.
  /// - Subscribing while a timed convenience call holds exclusivity
  ///   on a **macOS interrupt endpoint** closes the stream with
  ///   UsbEndpointExclusiveException (bulk endpoints have no
  ///   exclusivity and coexist with timed calls).
  UsbStream stream({
    int? transferSize,
    int numTransfers = 2,
    bool splitOnShortPacket = false,
  });
}

/// An OUT endpoint (host → device).
abstract base class UsbOutEndpoint extends UsbEndpoint {
  /// Core submission: sends [data], returning the byte count the
  /// device ACKed on completion. Symmetric with
  /// [UsbInEndpoint.submit]: never throws at submission, FIFO
  /// ordering, errors from the completion side.
  ///
  /// Sent-length rules when [buffer] is given ([length] takes
  /// precedence):
  /// - [length] given (buffer path only; bounded by the **capacity**
  ///   on the identical path, by `data.length` on the copy-in path):
  ///   an **explicit length** — the first [length] bytes of the pool
  ///   slot are sent; beyond capacity ends with
  ///   UsbInvalidTransferException. Variable-length frames can
  ///   allocate once at the maximum, then setAll + explicit length
  ///   to send the prefix (pure-OUT use needs no resetLength ritual).
  ///   Giving [length] without a buffer is misuse, same settlement.
  /// - `identical(data, buffer.bytes)` with no [length]: **zero
  ///   copy** — sent straight from pool memory, length = the current
  ///   view length (after an IN truncation, restore the view with
  ///   `UsbBuffer.resetLength` first).
  /// - Not identical and no [length]: [data] is copied into the
  ///   buffer and sent from there (reusing the allocation, not
  ///   saving the copy), length = `data.length`.
  /// - Zero-length sends (both channels): end with
  ///   UsbInvalidTransferException — express ZLP intent explicitly
  ///   via [submitZlp] (per message) or the sink's
  ///   `terminateWithZeroLengthPacket` (at close).
  ///
  /// Copy timing: [data] has already been copied by the time the
  /// call returns (both channels — later modifications don't affect
  /// this transfer).
  Future<int> submit(Uint8List data, {UsbBuffer? buffer, int? length});

  /// Explicit ZLP: queues a zero-length packet after all writes
  /// already submitted on this endpoint (endpoint FIFO guarantees
  /// the on-wire order; a zero-length write *is* the terminator).
  ///
  /// This is the mid-session expression point for per-message ZLP
  /// protocols (each message = a whole multiple of maxPacketSize,
  /// terminated by a ZLP); the sink's
  /// `terminateWithZeroLengthPacket` is the one-shot equivalent at
  /// close.
  ///
  /// Boundaries: bulk endpoints only — on interrupt endpoints it
  /// settles with UsbInvalidTransferException from the completion
  /// side (ZLP is a bulk termination semantic). While a sink is
  /// active on the same endpoint, the relative on-wire order of this
  /// call and sink-enqueued data is not guaranteed — prefer owning
  /// one submission surface per endpoint. During a timed convenience
  /// call's exclusivity on a **macOS interrupt endpoint**, it settles
  /// with UsbEndpointExclusiveException (bulk endpoints: no
  /// exclusivity). After close/release is initiated:
  /// UsbTransferCancelledException; after disconnect:
  /// UsbTransferDisconnectedException (same as the submit family).
  Future<void> submitZlp();

  /// Convenience single-shot: submit + await internally. Constraints
  /// mirror [UsbInEndpoint.read]: per-transfer timeout coexisting
  /// with pipelines (only macOS interrupt endpoints take exclusivity
  /// with a [timeout] — pipeline-level criterion: an active stream
  /// (paused included), a sink (flushing included), or in-flight
  /// transfers; enforced both directions, violations settling with
  /// UsbEndpointExclusiveException; `timeout: null` requires no
  /// exclusivity on any endpoint type). On [timeout] expiry,
  /// completes with UsbTimeoutException (`Duration.zero` = immediate
  /// timeout). The OUT direction's `partialData` is always null;
  /// `actualLength` keeps the ACKed byte count (the resume point for
  /// retries). Empty [data] completes with
  /// UsbInvalidTransferException (as [submit]; ZLP belongs to
  /// [submitZlp] / [sink]).
  Future<int> write(Uint8List data, {Duration? timeout});

  /// Pipeline write: data added to this sink is batched into
  /// transfers.
  /// - [bufferSize] is the batching upper bound; the default null =
  ///   no batching — each `add` goes out immediately as one transfer.
  ///   A full batch flushes on reaching [bufferSize]; a partial one
  ///   flushes only at `close()` — no idle or timer trigger, so
  ///   batching suits one-way throughput streams only (interactive /
  ///   request-response protocols get unbounded latency otherwise).
  /// - **Runtime in-flight cap control**: the returned
  ///   [UsbStreamSink] adds `setNumTransfers` on top of the
  ///   [StreamSink] face — once the cap is reached, new `add`s enter
  ///   an internal queue, released FIFO as in-flight writes settle
  ///   (`add` stays void, unbounded and unobservable).
  /// - `add` **queues without bound and exposes no queue depth**
  ///   (the endpoint's `pending` counts in-flight transfers, not the
  ///   sink's queue) — if production persistently outruns the
  ///   device, memory grows without warning; pace yourself.
  /// - `close()` flushes the remainder; mixing bare submits on the
  ///   same endpoint gives no on-wire ordering guarantee against
  ///   sink-enqueued data — prefer one submission surface.
  /// - [terminateWithZeroLengthPacket]: appends a zero-length packet
  ///   at close to terminate the message (a zero-length bulk OUT
  ///   write after all in-flight writes; unavailable on interrupt
  ///   endpoints — a bulk termination semantic).
  /// - A sink **created** while a timed convenience call holds
  ///   exclusivity on a **macOS interrupt endpoint** closes with
  ///   UsbEndpointExclusiveException as a stream error (an
  ///   earlier-existing sink is part of the exclusivity criterion —
  ///   the timed call is refused instead; bulk endpoints: no
  ///   exclusivity).
  UsbStreamSink sink({
    int? bufferSize,
    bool terminateWithZeroLengthPacket = false,
  });
}
