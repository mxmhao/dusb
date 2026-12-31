/// In-memory fake backend with a scripted-completion DSL for driving the
/// private backend contract (`lib/src/backend.dart`) in tests.
///
/// Completion timing mirrors the real contract: completion callbacks are
/// always delivered asynchronously through the owning isolate's event loop
/// (never from the synchronous submit section), every outcome — including
/// simulated submit failures such as ENOMEM — surfaces from the completion
/// side, and the script order is the completion order: a step sequence that
/// differs from the submission order produces out-of-order arrivals. Each
/// step may carry a delay, an error class, a byte count, and partialData.
///
/// Non-injectable behaviors (known trade-offs of this fake):
/// - The listDevices snapshot leg is synchronous by default; constructing
///   the merge-mode race where it fails ahead of windowed events requires
///   the `asyncSnapshotLeg` knob to yield one event-loop turn first.
/// - `release` always succeeds, so backend errors during release after a
///   disconnect cannot be scripted (that surface belongs to real backends).
///
/// Buffers are supplied by the caller; the fake only mimics the OS reading
/// and writing that memory directly.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:dusb/src/backend.dart';
import 'package:dusb/src/buffer_pool.dart';
import 'package:dusb/src/backend/windows/windows_drivers.dart';
import 'package:dusb/src/descriptors.dart';
import 'package:dusb/src/device.dart';
import 'package:dusb/src/exceptions.dart';
import 'package:dusb/src/transfer.dart';

// ---------------------------------------------------------------------------
// Scripted steps
// ---------------------------------------------------------------------------

/// One script step: schedules a completion for the in-flight transfer with
/// the given transferId.
///
/// Steps own their boundary validation and completion-event construction
/// (subclass polymorphism) — the runner just consumes them in order.
sealed class FakeStep {
  const FakeStep(this.id, {this.delay = Duration.zero});

  /// Target transfer (the core registry's primary key, passed at submit).
  final int id;

  /// Delivery delay for this step (zero delay still delivers asynchronously —
  /// the event-loop turn is never skipped).
  final Duration delay;

  /// Boundary validation (invoked by the runner in the pump's synchronous
  /// section — orchestration errors throw straight to the test).
  void validateAgainst(FakeSubmission sub) {}

  /// Materializes the completion event; IN data / partial bytes are written
  /// into the submission buffer here (only inside the delivery Timer
  /// callback — zero writes in the synchronous section).
  BackendTransferCompletion buildCompletion(FakeSubmission sub);
}

/// Success step: [data] is written into the submission buffer (IN
/// direction); actualLength defaults to the byte count.
final class FakeCompleteStep extends FakeStep {
  const FakeCompleteStep(super.id, {this.data, this.actualLength, super.delay});

  final List<int>? data;
  final int? actualLength;

  @override
  void validateAgainst(FakeSubmission sub) {
    final d = data;
    if (d != null && d.length > sub.length) {
      throw ArgumentError(
        'fake script: complete($id) data ${d.length} bytes '
        '> submitted length ${sub.length}',
      );
    }
  }

  @override
  BackendTransferCompletion buildCompletion(FakeSubmission sub) {
    final d = data;
    if (d != null && d.isNotEmpty) {
      sub.buffer.asTypedList(sub.length).setRange(0, d.length, d);
    }
    return BackendTransferSucceeded(
      sub.transferId,
      actualLength: actualLength ?? (d?.length ?? 0),
    );
  }
}

/// Failure step: terminates with the [error] class; [partialData] is
/// written into the buffer first and becomes partialLength (bytes the OS
/// received before failing — the core always copies partialData out; the
/// fake only writes it into the buffer).
final class FakeFailStep extends FakeStep {
  const FakeFailStep(
    super.id,
    this.error, {
    this.partialData,
    this.platformCode,
    this.actualLength,
    super.delay,
  });

  final BackendTransferError error;
  final List<int>? partialData;
  final int? platformCode;

  /// Bytes already completed at failure time (overrides the
  /// partialData-length derivation): the OUT resumption-verification
  /// surface needs an injection point independent of partialData —
  /// "n bytes ACKed, no data copied back" cannot be expressed through
  /// partialData on OUT.
  final int? actualLength;

  @override
  void validateAgainst(FakeSubmission sub) {
    final partial = partialData;
    if (partial != null && partial.length > sub.length) {
      throw ArgumentError(
        'fake script: failWith($id) partialData ${partial.length} '
        'bytes > submitted length ${sub.length}',
      );
    }
    final len = actualLength;
    if (len != null && (len < 0 || len > sub.length)) {
      throw ArgumentError(
        'fake script: failWith($id) actualLength $len '
        'out of range 0..${sub.length}',
      );
    }
  }

  @override
  BackendTransferCompletion buildCompletion(FakeSubmission sub) {
    final partial = partialData;
    if (partial != null && partial.isNotEmpty) {
      sub.buffer.asTypedList(sub.length).setRange(0, partial.length, partial);
    }
    return BackendTransferFailed(
      sub.transferId,
      error: error,
      partialLength: actualLength ?? partial?.length ?? 0,
      platformCode: platformCode,
    );
  }
}

/// Script DSL: schedule a successful completion.
///
/// IN direction: [data] is written into the submission buffer and
/// actualLength = [actualLength] ?? the byte count (shorter than requested
/// = short read). OUT direction: [actualLength] = the device's ACKed byte
/// count (defaults to 0 — OUT completion byte counts are scripted
/// explicitly, never guessed). Omitting both [data] and [actualLength] =
/// zero-length success (ZLP / empty-read carrier).
FakeStep complete(
  int id, {
  List<int>? data,
  int? actualLength,
  Duration delay = Duration.zero,
}) =>
    FakeCompleteStep(id, data: data, actualLength: actualLength, delay: delay);

/// Script DSL: schedule a failure completion — error class, platform code,
/// and pre-failure partial bytes.
///
/// Named `failWith` rather than `fail` to avoid colliding with
/// `package:test`'s top-level `fail()` — every test file imports both, so
/// the clash would be a permanent landmine.
FakeStep failWith(
  int id,
  BackendTransferError error, {
  List<int>? partialData,
  int? platformCode,
  int? actualLength,
  Duration delay = Duration.zero,
}) => FakeFailStep(
  id,
  error,
  partialData: partialData,
  platformCode: platformCode,
  actualLength: actualLength,
  delay: delay,
);

// ---------------------------------------------------------------------------
// Device / interface specs
// ---------------------------------------------------------------------------

/// Claim outcomes (the two error paths plus the normal one).
enum FakeClaimBehavior { ok, busy, incompatibleDriver }

/// Per-interface programmable behavior.
class FakeInterfaceSpec {
  FakeInterfaceSpec({
    this.claim = FakeClaimBehavior.ok,
    this.incompatibleDriverName,
    this.incompatibleHints = const [],
    this.altSetting = 0,
  });

  final FakeClaimBehavior claim;

  /// The `driverName` / `hints` used when claim is
  /// [FakeClaimBehavior.incompatibleDriver] (raw registry driver name such
  /// as `USBSTOR`; null = simulate the driver-name query failure branch).
  final String? incompatibleDriverName;
  final List<UsbDriverRemediation> incompatibleHints;

  /// The value `queryAltSetting()` answers; `setAltSetting` records and
  /// writes back here.
  int altSetting;
}

/// A programmable device: enumeration view + descriptor source + interface
/// behaviors + string three-states.
class FakeDevice {
  FakeDevice({
    required this.info,
    Map<int, FakeInterfaceSpec>? interfaces,
    Map<(int, int), Uint8List> descriptors = const {},
    Map<int, String> strings = const {},
    this.activeConfiguration = 1,
    this.openDenied = false,
    this.holdControlTransfers = false,
  }) : interfaces = Map.of(interfaces ?? {0: FakeInterfaceSpec()}),
       _descriptors = Map.of(descriptors),
       _strings = Map.of(strings);

  final BackendDeviceInfo info;

  /// Interface registry: claiming an interface number not in the table →
  /// `UsbNotFoundException` (per the contract).
  final Map<int, FakeInterfaceSpec> interfaces;

  /// Raw descriptor bytes keyed by (bDescriptorType, index). Data source
  /// for `getDescriptorFor` / handle `getDescriptor`; type 3 (strings)
  /// defaults to [strings] — explicitly programming (3, index) overrides
  /// with raw bytes (the injection surface for malformed string / LANGID
  /// responses; the strings table only emits valid encodings, malformed
  /// vectors reach the code under test through this override).
  final Map<(int, int), Uint8List> _descriptors;

  /// String table (index → content). Hit → STRING descriptor; miss →
  /// STALL (the read-failure state; the "no string index" state is
  /// expressed by descriptor iXxx = 0, logic the core never queries).
  final Map<int, String> _strings;

  /// `openDevice` throws `UsbPermissionDeniedException` (permission path).
  final bool openDenied;

  /// The currently active configuration (the system's answer source for
  /// GET_CONFIGURATION; written back by `setConfiguration` on success).
  /// `0` = unconfigured (no interface surface).
  int activeConfiguration;

  /// GET_CONFIGURATION direct query answers with a STALL — orchestration
  /// switch for the open tolerance path (single-configuration devices fall
  /// back to the descriptor's bConfigurationValue; multi-configuration
  /// ones cache 0). Only takes effect on the direct-answer path: on a
  /// held device that query stays suspended (termination follows the
  /// timeout/teardown typing; the knob is not involved), and existing
  /// control-path STALL regressions keep their carrier.
  bool configurationQueryFails = false;

  /// Control transfers stay pending instead of auto-completing — for
  /// reset / close / disconnect teardown scripts (the in-flight
  /// control-transfer carrier). When false, control transfers
  /// auto-succeed on the next event-loop turn (IN = zero-filled to the
  /// requested length, except GET_CONFIGURATION which directly answers
  /// one byte of system state; OUT = full ACK). A held control transfer
  /// with a bounded timeout terminates with `UsbControlTimeoutException`
  /// when the deadline passes.
  final bool holdControlTransfers;

  /// Handles opened from this device (for bulk termination on unplug).
  final List<FakeDeviceHandle> openedHandles = [];

  bool _gone = false;
  bool get isGone => _gone;

  /// The device leaves (via fake.unplug): handles get dead IO; in-flight
  /// termination is each handle's own business.
  void markGone() => _gone = true;

  /// Configuration-number existence (the NotFound path of
  /// setConfiguration): with no configuration entries in the descriptor
  /// table nothing is validated (the "no table = no simulation" shape of
  /// bare demo devices); with a table, judged by bConfigurationValue
  /// (blob[5]). `0` (unconfigure) is always legal.
  bool hasConfigurationValue(int value) {
    if (value == 0) return true;
    final configs = [
      for (final key in _descriptors.keys)
        if (key.$1 == 2) _descriptors[key]!,
    ];
    if (configs.isEmpty) return true;
    return configs.any((blob) => blob.length > 5 && blob[5] == value);
  }

  /// Descriptor query three-states: hit → bytes; device unplugged →
  /// Disconnected; missing → STALL.
  Uint8List descriptorFor(int type, int index) {
    if (_gone) {
      throw UsbDisconnectedException('fake: device already unplugged');
    }
    if (type == 3) {
      // Raw-byte override wins (the malformed-response vector entry;
      // without programming, the LANGID special case / strings valid
      // encoding applies).
      final raw = _descriptors[(type, index)];
      if (raw != null) return raw;
      if (index == 0) return _langidDescriptor;
      final s = _strings[index];
      if (s == null) {
        throw UsbControlStallException(
          'fake: string index $index not provided',
        );
      }
      return _encodeString(s);
    }
    final blob = _descriptors[(type, index)];
    if (blob == null) {
      throw UsbControlStallException(
        'fake: descriptor (type $type, index $index) not provided',
      );
    }
    return blob;
  }

  static final Uint8List _langidDescriptor = Uint8List.fromList([
    0x04, 0x03, 0x09, 0x04, // bLength 4 / STRING / LANGID 0x0409
  ]);

  static Uint8List _encodeString(String s) {
    final units = s.codeUnits;
    final out = Uint8List(2 + units.length * 2)
      ..[0] = (2 + units.length * 2)
      ..[1] = 0x03;
    for (var i = 0; i < units.length; i++) {
      out[2 + i * 2] = units[i] & 0xff;
      out[3 + i * 2] = units[i] >> 8;
    }
    return out;
  }
}

// ---------------------------------------------------------------------------
// Fake backend core
// ---------------------------------------------------------------------------

/// Submission record (the fake's internal reconciliation surface).
class FakeSubmission {
  FakeSubmission({
    required this.owner,
    required this.transferId,
    required this.endpointAddress,
    required this.buffer,
    required this.length,
    required this.isIn,
    required this.onCompleted,
  });

  final FakeInterfaceHandle owner;
  final int transferId;
  final int endpointAddress;
  final Pointer<Uint8> buffer;
  final int length;
  final bool isIn;
  final void Function(BackendTransferCompletion) onCompleted;

  /// Already resolved (a script step / cancellation / disconnect /
  /// invalidation landed first); script steps arriving afterwards are
  /// dropped silently — race arbitration belongs to the fact established
  /// first.
  bool resolved = false;
}

/// The fake backend: implements the full backend contract surface;
/// behavior is orchestrated by constructor parameters + script steps.
class FakeUsbBackend implements UsbBackend {
  FakeUsbBackend({
    List<FakeDevice> devices = const [],
    List<BackendBusInfo> buses = const [],
    this.enumerationDenied = false,
    this.autoComplete = false,
    this.autoCompleteData,
  }) : _devices = List.of(devices),
       _buses = List.of(buses);

  final List<FakeDevice> _devices;

  /// Programmable return set of `listBuses()` (tests construct arbitrary
  /// platform sealed-subclass shapes; defaults to an empty list).
  final List<BackendBusInfo> _buses;

  /// `listDevices()` throws `UsbPermissionDeniedException` (the
  /// permission-denied path).
  final bool enumerationDenied;

  /// Submissions with no script step targeting them auto-succeed (next
  /// event-loop turn; IN = filled to the requested length). Off by
  /// default — unscripted transfers stay pending (held); the script is
  /// the whole truth.
  final bool autoComplete;

  /// The IN fill source for autoComplete; defaults to zero-fill.
  final Uint8List Function(int length)? autoCompleteData;

  /// Delivery delay for single-transfer cancellation (the cancelTransfer
  /// path) — a race-window construction knob (the interleaving where the
  /// convenience-layer timer fires first and cancellation lands while the
  /// completion has not arrived). Endpoint-level cancellation
  /// (cancelEndpoint) is not affected by this knob (snapshot semantics,
  /// immediate effect).
  Duration singleCancelDeliveryDelay = Duration.zero;

  /// Platform capability knob (the contract's
  /// `BackendDeviceHandle.interruptTimedExclusive`): true = simulate the
  /// macOS platform capability (timed convenience calls on interrupt
  /// endpoints get exclusivity enforcement); default false = the
  /// Windows/Linux shape (both single-transfer cancellation carriers
  /// present, no exclusivity).
  bool interruptTimedExclusive = false;

  /// Platform shape knob: true = simulate the macOS release whole-pipe
  /// cancellation shape — when this interface has an in-flight control
  /// transfer, `release()` batch-terminates **all** in-flight controls on
  /// the same handle (this interface + other interfaces + device-level
  /// origins) with `UsbTransferCancelledException` (the AbortPipeZero
  /// collateral-damage counterpart; trigger criterion = fires only when
  /// this interface has one in flight, zero collateral otherwise); default
  /// false = the Windows/Linux targeted shape (owner/origin-targeted, no
  /// collateral). Endpoint-transfer release termination is always
  /// interface-level targeted (no platform difference on the endpoint
  /// surface across the three platforms; the knob does not touch it).
  bool releaseCancelsAllControls = false;

  /// Platform capability knob (the contract's
  /// `BackendDeviceHandle.bufferDmaDirect`): the value source for
  /// `UsbBuffer.isZeroCopy`. Defaults to false (the DMA-direct platform
  /// difference is only covered by real backends; the fake holds a real
  /// pool but can stay false).
  bool bufferDmaDirect = false;

  /// Slot factory knob (an ENOMEM-fallback injection seam): non-null = the
  /// pool's first-rent allocation goes through the injected factory (set it
  /// to throw to rehearse the mmap-quota-exhausted shape end to end — the
  /// default channel borrows a slot and falls back to calloc internally,
  /// the convenience layer keeps working; a user-lease allocate still
  /// throws for real, unaffected). Default null = the calloc default path.
  PoolSlotFactory? slotFactoryOverride;

  /// Snapshot-leg timing knob (the construction surface for the
  /// merge-mode window): true = `listDevices()` yields one event-loop turn
  /// before returning/throwing (a microtask yield plus one Timer turn —
  /// both steps required, see the note inside listDevices), opening an
  /// injectable "snapshot in progress" window: during it, real merge-mode
  /// events enter the window buffer first, making the delivery-order
  /// criterion "snapshot leg fails → deliver first, then close the stream
  /// with an error" testable; default false = synchronous primitive (the
  /// snapshot data is fixed in the listen synchronous section — a property
  /// existing merge-mode tests depend on, must not change).
  bool asyncSnapshotLeg = false;

  /// Partial bytes carried with the completion when endpoint-level
  /// cancellation retires an IN submission (the partialData regression
  /// surface — simulating "the OS already received N bytes before the
  /// cancellation landed": an AbortPipe recall may hand back partial
  /// data). null = not carried (default). Applies uniformly to the
  /// in-flight set of the same endpoint.
  List<int>? endpointCancelPartialData;

  /// Submit-syscall failure knob (the acceptance-signal surface): when
  /// > 0, the next N submits fail acceptance — acceptance signal false +
  /// the completion arrives asynchronously with the
  /// [failNextSubmissionsError] class (default `other` = the ENOMEM
  /// shape: submit failure delivered from the completion side, taking no
  /// FIFO slot — an in-flight queue head on the same endpoint cannot hold
  /// back delivery of an unaccepted transfer; the class is switchable — an
  /// injection point for the Disconnected half of the submit-side
  /// disconnect-code classification).
  int failNextSubmissions = 0;

  /// Completion class for the [FakeUsbBackend.failNextSubmissions] knob
  /// (defaults to other).
  BackendTransferError failNextSubmissionsError = BackendTransferError.other;

  /// Backend-contract-breaching synchronous-throw knob (a guardian-test
  /// injection seam — the **destruction** surface of the backend-side
  /// contract): when true, the **next** submit (IN or OUT alike) throws
  /// `StateError` synchronously and the knob resets (consumed exactly
  /// once). Semantic boundary (a concept distinct from
  /// [failNextSubmissions]): acceptance failure = a **legal** contract
  /// path — acceptance signal false, the completion still arrives
  /// asynchronously through the completion callback (the ENOMEM shape);
  /// this knob = a **breach** — submit throws synchronously, there is no
  /// completion callback to await (real backends never do it, a
  /// well-formed fake never throws either; the sole injection point for
  /// the core's "simulate a completion with other as fallback" defensive
  /// path).
  bool throwOnNextSubmission = false;

  /// Platform shape knob (aligned with the Windows accept-success window):
  /// true = new submissions after the device is gone are **accepted and
  /// hang forever** (WinUsb_ReadPipe / WritePipe accept successfully
  /// inside the "disconnect event delivered, handle not yet closed"
  /// window → the IRP hangs, neither CancelIoEx nor AbortPipe can
  /// terminate it; the fake shape = accepted into the reconciliation
  /// table with no script targeting it → hangs forever; in the same
  /// shape, cancellation primitives on a gone device [cancelEndpoint /
  /// cancelTransfer] are ineffective — the AbortPipe→995 harvest targets
  /// the online-device stack, hung IRPs after the removal sequence
  /// completes cannot be terminated, and the wait surfaces orchestrated
  /// by close / release hang the same way). Fidelity-simplification
  /// note: in the real shape AbortPipe still harvests **pre-disconnect
  /// in-flight** IRPs with 995; the knob widens the ineffective surface
  /// to all gone in-flight under a single condition — current test paths
  /// (core-synthesized termination + post-disconnect new-submission hang)
  /// do not depend on that distinction; split the knob when a test does.
  /// Default false = the Linux / macOS shape (submit-side disconnect code
  /// → acceptance failure → completion-side Disconnected; cancellation
  /// primitives keep working). The knob only changes the submit-side
  /// acceptance / cancellation surface — disconnect batch termination
  /// (in-flight synthesis), markGone, and event delivery proceed as
  /// usual.
  bool disconnectSubmissionsAccepted = false;

  /// Platform shape knob (the control plane's Windows shape —
  /// the knob-twin of [disconnectSubmissionsAccepted] for control
  /// transfers): true = controls behave like the Windows backend around
  /// a gone device — (a) interface-level controls submitted after the
  /// device is gone are accepted and hang forever (the WinUSB
  /// acceptance window; the core's disconnect flag is the only
  /// rejection face); (b) the disconnect batch does **not** settle
  /// in-flight controls (the real disconnect batch never touches the
  /// control table — the core's device-op ledger settles the wrapper);
  /// (c) release on a gone device abandons this interface's in-flight
  /// controls instead of settling them (zombie bit + site record, the
  /// Future stays pending); (d) close settles
  /// leftovers Cancelled and records the abandonment site; (e) a held
  /// timed control does not settle at its deadline — the timer re-arms
  /// as a grace deadline and settles ControlTimeout + grace site (the
  /// disconnect leg's timeout backstop). Default false = the
  /// Linux/macOS shape (submit-side refusal / natural teardown).
  bool disconnectControlsAccepted = false;

  /// Control-plane abandonment site record (the fake counterpart
  /// of the Windows abandoned bit — the observation surface for
  /// "which companion face abandoned the zombie"): 'close' / 'release'
  /// / 'grace' appended exactly once per zombie at the moment of
  /// abandonment. The disconnect batch never appears here (the core's
  /// ledger settles the wrapper; the seam-assertion source that the
  /// bulk abandonTransfer face stays disjoint from control ids lives
  /// in [abandonedTransferIds]).
  final List<String> abandonedControls = [];

  /// clearHalt arrival record (the fake has no halt state; the record is
  /// the semantics): endpoint addresses appended per call, to assert "the
  /// core really forwarded clearHalt to the backend with the right
  /// address".
  final List<int> clearHaltCalls = [];

  /// abandonTransfer arrival record (the propagation observatory
  /// for backend in-flight-table abandonment): each abandonment
  /// call accompanying a synthesized settlement (convenience-layer
  /// timeout grace / disconnect batch) leaves a trace here — the
  /// assertion source for "the core really abandoned the backend
  /// in-flight entry of every synthesized-settled record (drain
  /// predicates unblocked)". Records all arrivals, regardless of
  /// which leg caused them.
  final List<int> abandonedTransferIds = [];

  List<FakeDevice> get devices => _devices;

  /// Submission-record snapshot (a test observation surface — the
  /// assertion source for lease-channel regressions on "the pointer /
  /// length / memory content actually delivered to the backend"). Includes
  /// resolved entries (distinguished by the resolved flag).
  List<FakeSubmission> get submissions => List.unmodifiable(_subs.values);

  // --- Script runtime ---
  final Queue<FakeStep> _queue = Queue<FakeStep>();
  final Map<int, FakeSubmission> _subs = {};
  int _scheduled =
      0; // Timers scheduled but not yet delivered (idle() polls this).
  bool _disposed = false;

  final List<_WatchRegistration> _watchers = [];

  /// Active watch registration count (the lazy-registration criterion — a
  /// `watchDevices()` return value that was never listened to must not
  /// register). stop only sets an inactive flag (the reachability
  /// criterion for in-flight deliveries); this counts active ones.
  int get watcherCount => _watchers.where((w) => w.active).length;

  // ----- UsbBackend -----

  @override
  Future<List<BackendDeviceInfo>> listDevices() async {
    if (asyncSnapshotLeg) {
      // Both steps are required: scheduling the delayed Timer directly
      // inside the listen synchronous section would make it expire before
      // the event-delivery Timers the test injects in that same
      // synchronous section (the plug/unplug Timers) — the snapshot-leg
      // failure would still land first and windowed events would be
      // dropped by _done (window still zero-width; the naive single-step
      // shape measured red, delivery order ['error']). Yielding a
      // microtask first moves the delayed Timer's creation after the
      // listen synchronous section, letting injected events enter the
      // window buffer first — the _windowOpen window semantics become
      // injectable this way.
      await Future<void>.value();
      await Future<void>.delayed(Duration.zero);
    }
    if (enumerationDenied) {
      throw UsbPermissionDeniedException(
        'fake: enumeration denied by script (simulated missing udev rules)',
      );
    }
    return [for (final d in _devices) d.info];
  }

  @override
  List<BackendBusInfo> listBuses() => List.of(_buses);

  @override
  Future<Uint8List> getDescriptorFor(
    BackendDeviceId id, {
    required int descriptorType,
    required int descriptorIndex,
    int language = 0,
    Duration? timeout,
  }) async => _deviceById(id).descriptorFor(descriptorType, descriptorIndex);

  @override
  Future<int> getActiveConfigurationValue(
    BackendDeviceId id, {
    Duration? timeout,
  }) async {
    // gone → Disconnected (same judgment as getDescriptorFor); the
    // GET_CONFIGURATION answer-failure knob still applies (the same
    // open tolerance-path switch — a passthrough carrier for the query
    // surface hitting that failure shape).
    final device = _deviceById(id);
    if (device.configurationQueryFails) {
      throw UsbControlStallException(
        'fake: GET_CONFIGURATION fails by script (tolerance path)',
      );
    }
    return device.activeConfiguration;
  }

  @override
  BackendWatchHandle watchDevices({
    required void Function(BackendHotplugEvent) onEvent,
  }) {
    final reg = _WatchRegistration(onEvent);
    _watchers.add(reg);
    return reg;
  }

  @override
  Future<BackendDeviceHandle> openDevice(BackendDeviceId id) async {
    // The backend seam's async signature (the open chain moved to the
    // control-plane helper isolate); the fake just follows the signature.
    if (_disposed) {
      throw StateError('fake: backend disposed');
    }
    final device = _deviceById(id);
    if (device.isGone) {
      throw UsbDisconnectedException('fake: device already unplugged');
    }
    if (device.openDenied) {
      throw UsbPermissionDeniedException('fake: open denied by script');
    }
    return FakeDeviceHandle._(this, device);
  }

  // ----- openFromFd injection seam (adoption semantics / speed snapshot /
  //       close fd-close observation surface) -----

  /// Adoption source (fd → device): when non-null, `openDeviceFromFd`
  /// adopts that device. null (default) = not scripted, rejected with a
  /// [StateError] (script-surface convention).
  FakeDevice? fromFdDevice;

  /// Speed snapshot returned by adoption (defaults to
  /// [UsbSpeed.unknown] — the injected shape of the GET_SPEED ENOTTY
  /// downgrade on old kernels).
  UsbSpeed fromFdSpeed = UsbSpeed.unknown;

  /// Adopted fd records (assertion surface for the adoption semantics:
  /// exactly one per adoption).
  final List<int> adoptedFds = [];

  /// Fd records closed at the adopted handle's close (assertion surface
  /// for "close closes the fd too"; an idempotent second close records
  /// nothing).
  final List<int> closedFds = [];

  @override
  Future<BackendFdAdoption> openDeviceFromFd(int fd) async {
    if (_disposed) {
      throw StateError('fake: backend disposed');
    }
    final device = fromFdDevice;
    if (device == null) {
      throw StateError(
        'fake: openFromFd not scripted (set fromFdDevice first)',
      );
    }
    if (device.isGone) {
      throw UsbDisconnectedException('fake: device already unplugged');
    }
    adoptedFds.add(fd);
    return (
      handle: FakeDeviceHandle._(this, device, adoptedFd: fd),
      // The synthetic identity mirrors the Linux backend shape (seam
      // contract: empty portChain + a negative nativeKey — structurally
      // disjoint from the positive enumeration-key domain). Disconnect
      // termination does not rely on id matching (the fake reaches each
      // handle directly through openedHandles); the shape alignment is
      // purely for contract fidelity.
      id: BackendDeviceId(portChain: const [], nativeKey: -fd),
      speed: fromFdSpeed,
    );
  }

  @override
  void dispose() {
    _disposed = true;
    _queue.clear();
    _watchers.clear();
  }

  // ----- Hotplug event injection -----

  /// Device arrived (the raw event is emitted as-is — same-shape events
  /// are not filtered here; normalization belongs to the core).
  void plug(FakeDevice device) {
    _devices.add(device);
    _emit(BackendDeviceArrived(device.info));
  }

  /// Device left: emits the raw event + batch-terminates every handle of
  /// that device (disconnect teardown).
  ///
  /// [backendSideFinalize] (knob, default true = the contract's original
  /// shape): false skips the backend-side batch termination (the
  /// `_deviceGone` family) — responsibility for terminating in-flight
  /// transfers and held control transfers is handed entirely to the core's
  /// `finalizeDisconnectedHandles` (the core-side wiring regression
  /// surface for the ordering guarantee: real backends give no ordering
  /// between the two signal sources, and the core's synchronous
  /// termination before event delivery is the last line of defense).
  /// markGone still runs — the submit-side classification of new submits
  /// after disconnect is not affected by the knob.
  void unplug(FakeDevice device, {bool backendSideFinalize = true}) {
    _devices.remove(device);
    device.markGone();
    if (backendSideFinalize) {
      for (final h in device.openedHandles) {
        h._deviceGone();
      }
    }
    _emit(BackendDeviceLeft(device.info.id));
  }

  /// The watch channel is invalidated (the Linux ENOBUFS full-reset
  /// signal) — events keep being delivered afterwards (each id's first
  /// event is treated as an orphan and let through; that classification
  /// belongs to the core state machine).
  void invalidateWatch() => _emit(const BackendWatchInvalidated());

  void _emit(BackendHotplugEvent event) {
    final targets = List.of(_watchers);
    _scheduled++;
    Timer(Duration.zero, () {
      _scheduled--;
      if (_disposed) return;
      for (final reg in targets) {
        if (reg.active) reg.onEvent(event);
      }
    });
  }

  // ----- Scripts -----

  /// Orchestrates a completion sequence. Step order is delivery order
  /// (FIFO under equal delays); a step whose target has not been submitted
  /// waits — steps advance only after their target's submit arrives (or
  /// are dropped once cancelled).
  void script(Iterable<FakeStep> steps) {
    _queue.addAll(steps);
    _pump();
  }

  /// Drops all unconsumed script steps (a teardown escape hatch; used to
  /// clean up before `checkDrained`).
  void cancelScript() => _queue.clear();

  /// Script exhaustion assertion: leftover unconsumed steps = an
  /// orchestration error (target never submitted / a step silently
  /// swallowed).
  void checkDrained() {
    if (_queue.isNotEmpty) {
      throw StateError(
        'fake: ${_queue.length} script step(s) never consumed '
        '(unsubmitted target id(s): ${_queue.map((s) => s.id).toSet().toList()})',
      );
    }
  }

  /// Waits for the script to go quiet: the queue drained and every
  /// scheduled delivery landed.
  ///
  /// Note: waiting on transfers held with "not script-targeted and
  /// autoComplete off" waits forever — such transfers are not idle's to
  /// reap.
  Future<void> idle() async {
    while (_queue.isNotEmpty || _scheduled > 0) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  void _pump() {
    while (_queue.isNotEmpty) {
      final step = _queue.first;
      final sub = _subs[step.id];
      if (sub == null) return; // Wait for that target's submit to arrive.
      _queue.removeFirst();
      if (sub.resolved) continue; // Facts established first are not rewritten.
      step.validateAgainst(sub);
      _scheduleDelivery(
        sub,
        step.delay,
        () => sub.onCompleted(step.buildCompletion(sub)),
      );
    }
  }

  void _scheduleDelivery(
    FakeSubmission sub,
    Duration delay,
    void Function() fn,
  ) {
    _scheduled++;
    Timer(delay, () {
      _scheduled--;
      if (_disposed || sub.resolved) return;
      sub.resolved = true;
      fn();
    });
  }

  // ----- Submit / cancel (FakeInterfaceHandle reconciles through here) -----

  /// Return value = acceptance signal (contract): true = entered the
  /// reconciliation table (accepted); false = the submit syscall failed
  /// (never entered the system — the completion is still delivered
  /// asynchronously with the class per the disconnect-code classification;
  /// the core therefore gives it no FIFO slot).
  bool _submit(
    FakeInterfaceHandle owner, {
    required int transferId,
    required int endpointAddress,
    required Pointer<Uint8> buffer,
    required int length,
    required bool isIn,
    required void Function(BackendTransferCompletion) onCompleted,
  }) {
    // submit never throws synchronously (the backend-side counterpart of
    // the core invariant): every failure (disconnect / invalidation /
    // closed) terminates asynchronously through the completion callback.
    // The single exception = the
    // [FakeUsbBackend.throwOnNextSubmission] breach-injection seam.
    if (throwOnNextSubmission) {
      throwOnNextSubmission =
          false; // The knob is consumed exactly once (single-shot).
      throw StateError(
        'fake: contract-break injection — submit throws synchronously (throwOnNextSubmission)',
      );
    }
    if (_subs.containsKey(transferId)) {
      throw StateError('fake: transferId $transferId already in flight');
    }
    final gone = owner.handle._device.isGone;
    // Windows accept-success shape: gone-device submits are accepted as
    // usual (no script targeting it → hangs forever, the CI construction
    // of the real-window shape); the default Linux/macOS shape fails
    // acceptance with the disconnect code.
    final deviceGone = gone && !disconnectSubmissionsAccepted;
    final invalidated = owner.handle._invalidated;
    final closed = owner.handle._disposed || owner._released;
    final submitFailed = failNextSubmissions > 0; // The ENOMEM shape.
    if (submitFailed && !deviceGone && !invalidated && !closed) {
      failNextSubmissions--; // Consume the knob only when the failure is genuinely knob-triggered.
    }
    if (deviceGone || invalidated || closed || submitFailed) {
      _scheduleDelivery(
        FakeSubmission(
          owner: owner,
          transferId: transferId,
          endpointAddress: endpointAddress,
          buffer: buffer,
          length: length,
          isIn: isIn,
          onCompleted: onCompleted,
        ),
        Duration.zero,
        () => onCompleted(
          BackendTransferFailed(
            transferId,
            error: deviceGone
                ? BackendTransferError.disconnected
                : invalidated
                ? BackendTransferError.invalidated
                : !closed
                ? failNextSubmissionsError // Knob class (default other = the ENOMEM shape).
                : BackendTransferError.cancelled,
          ),
        ),
      );
      return false; // Not accepted.
    }
    final sub = FakeSubmission(
      owner: owner,
      transferId: transferId,
      endpointAddress: endpointAddress,
      buffer: buffer,
      length: length,
      isIn: isIn,
      onCompleted: onCompleted,
    );
    _subs[transferId] = sub;
    if (autoComplete && !_queue.any((s) => s.id == transferId)) {
      final fill =
          autoCompleteData?.call(length) ??
          Uint8List(length); // Zero-fill by default.
      _scheduleDelivery(sub, Duration.zero, () {
        sub.buffer.asTypedList(sub.length).setAll(0, fill);
        sub.onCompleted(
          BackendTransferSucceeded(sub.transferId, actualLength: length),
        );
      });
    }
    _pump();
    return true; // Accepted.
  }

  /// Endpoint-level cancellation — snapshot semantics: terminates only
  /// the members in flight at call time; later submissions are
  /// unaffected.
  void _cancelEndpoint(FakeInterfaceHandle owner, int endpointAddress) {
    // Windows accept-success shape: AbortPipe on a gone device is
    // ineffective (the harvest targets the online-device stack — hung
    // IRPs after the removal sequence completes cannot be terminated; the
    // core's synthesized termination does not depend on this path).
    if (disconnectSubmissionsAccepted && owner.handle._device.isGone) return;
    for (final sub in List.of(_subs.values)) {
      if (!sub.resolved &&
          identical(sub.owner, owner) &&
          sub.endpointAddress == endpointAddress) {
        _cancelSubmission(
          sub,
          BackendTransferError.cancelled,
          partialData: endpointCancelPartialData,
        );
      }
    }
  }

  void _cancelTransfer(int transferId) {
    final sub = _subs[transferId];
    // Windows accept-success shape: single-transfer cancellation on a
    // gone device is ineffective (the CancelIoEx completion callback
    // never arrives — the convenience-layer timeout-dead shape; the
    // core's synthesized termination does not depend on this path).
    if (sub != null &&
        disconnectSubmissionsAccepted &&
        sub.owner.handle._device.isGone) {
      return;
    }
    if (sub != null && !sub.resolved) {
      _cancelSubmission(
        sub,
        BackendTransferError.cancelled,
        delay: singleCancelDeliveryDelay,
      );
    }
  }

  /// System-side cancellation / batch termination: **synchronous
  /// retirement** + asynchronous delivery (the `AbortPipe` / `DISCARDURB`
  /// semantics — a cancellation primitive retires the in-flight request
  /// in the driver synchronously; the callback arrives afterwards).
  /// Timing races against script steps are arbitrated by the retirement
  /// flag: a cancellation arriving inside a script step's Timer window
  /// establishes itself first and the scripted completion is dropped (the
  /// established fact is "the cancellation already retired this
  /// transfer").
  ///
  /// [partialData] (the endpoint-level path's
  /// [endpointCancelPartialData]): written into the submission buffer at
  /// retirement and carried as partialLength with the completion —
  /// simulating "the OS received bytes before the cancellation landed"
  /// (the core always copies partialData out; the fake only writes it
  /// into the buffer). IN submissions only (OUT partialData is always
  /// null; non-spec shapes are not simulated).
  void _cancelSubmission(
    FakeSubmission sub,
    BackendTransferError error, {
    Duration delay = Duration.zero,
    List<int>? partialData,
  }) {
    var partialLength = 0;
    if (partialData != null &&
        partialData.isNotEmpty &&
        sub.isIn &&
        sub.length > 0) {
      final n = partialData.length < sub.length
          ? partialData.length
          : sub.length;
      sub.buffer.asTypedList(sub.length).setRange(0, n, partialData);
      partialLength = n;
    }
    sub.resolved = true;
    _scheduled++;
    Timer(delay, () {
      _scheduled--;
      if (_disposed) return;
      sub.onCompleted(
        BackendTransferFailed(
          sub.transferId,
          error: error,
          partialLength: partialLength,
        ),
      );
    });
  }

  /// Handle-level batch termination (disconnect / reset / setConfiguration
  /// teardown) — handles only the in-flight entries under that handle;
  /// script steps get silently swallowed via the resolved flag. Non-null
  /// [only] = narrowed to that interface's in-flight entries (the
  /// release-teardown interface-level predicate, aligned with the real
  /// backends' release endpoint-termination granularity: macOS/Linux
  /// `finalizeIo(identical(owner, this))` / Windows closes only after the
  /// group is dismantled and touches nothing while it is intact;
  /// full-handle termination rides only the close / disconnect / reset
  /// paths).
  void _finalizeHandleTransfers(
    FakeDeviceHandle handle,
    BackendTransferError error, {
    FakeInterfaceHandle? only,
  }) {
    for (final sub in List.of(_subs.values)) {
      if (!sub.resolved &&
          identical(sub.owner.handle, handle) &&
          (only == null || identical(sub.owner, only))) {
        _cancelSubmission(sub, error);
      }
    }
  }

  FakeDevice _deviceById(BackendDeviceId id) {
    final matches = _devices.where((d) => d.info.id == id).toList();
    if (matches.isEmpty) {
      throw UsbDisconnectedException(
        'fake: no device with id $id (never present or already unplugged)',
      );
    }
    return matches.single;
  }
}

class _WatchRegistration implements BackendWatchHandle {
  _WatchRegistration(this.onEvent);

  final void Function(BackendHotplugEvent) onEvent;
  bool active = true;

  @override
  void stop() => active = false;
}

// ---------------------------------------------------------------------------
// Device handles
// ---------------------------------------------------------------------------

/// Teardown hook for an in-flight device-level control transfer (for
/// reset / close / disconnect batch termination).
class _PendingControl {
  _PendingControl(this.abort, this.origin);

  final void Function(UsbException) abort;

  /// Interface-level origin (null = device-level initiation) — the
  /// directional settle criterion for interface release teardown (the
  /// fake counterpart of the Windows owner- / Linux origin-directed
  /// cancellation bookkeeping).
  final FakeInterfaceHandle? origin;

  /// Zombie bit (the fake counterpart of the Windows abandoned
  /// bit — the record stays in the table): set when a
  /// companion face abandons the record. Release-on-gone abandons
  /// **without** settling (the Future hangs until close); close/grace
  /// abandon alongside their settlement. Guards
  /// the site record against double-entry (a settled zombie met again
  /// by a later pass records nothing).
  bool zombie = false;

  /// Settlement idempotence bit (the fake counterpart of the Windows
  /// settled flag): true once the Future has been delivered (abort /
  /// grace / close settlement). A late kernel-style completion on a
  /// settled record reaps it from the table without re-delivering —
  /// the zero-steal criterion of the late-callback seam
  /// ([FakeDeviceHandle.completeHeldControl]).
  bool settled = false;
}

/// Windows control-timeout grace — a copy of
/// `kWindowsControlTimeoutGrace` from windows_device_handle.dart
/// (importing the real home would drag winusb_c.dart's top-level
/// `DynamicLibrary.open('winusb.dll')` into every platform's test
/// run); drift is pinned by control_zombie_test's bounded assertions
/// (the grace must stay far below their 5s criteria).
const Duration _fakeControlTimeoutGrace = Duration(milliseconds: 250);

class FakeDeviceHandle implements BackendDeviceHandle {
  FakeDeviceHandle._(this._backend, this._device, {this.adoptedFd}) {
    _device.openedHandles.add(this);
  }

  final FakeUsbBackend _backend;
  final FakeDevice _device;

  /// The handed-over fd of an fromFd-adopted handle; null = the
  /// enumeration open path. Recorded into [FakeUsbBackend.closedFds] at
  /// dispose (the fd-adoption close observation surface).
  final int? adoptedFd;

  @override
  bool get interruptTimedExclusive => _backend.interruptTimedExclusive;

  @override
  bool get bufferDmaDirect => _backend.bufferDmaDirect;

  /// Slot factory (contract): forwards the backend knob — default null =
  /// the fake pool takes the default calloc path (the DMA-direct
  /// difference is only covered by real backends; the capability knob
  /// only flips `bufferDmaDirect`).
  @override
  PoolSlotFactory? get bufferSlotFactory => _backend.slotFactoryOverride;

  final List<FakeInterfaceHandle> _claims = [];
  final List<_PendingControl> _pendingControls = [];
  bool _invalidated = false; // reset / setConfiguration already took effect.
  bool _disposed = false;

  /// Disconnect teardown: device-level operations get Disconnected,
  /// in-flight transfers get disconnected, in-flight control transfers
  /// get UsbDisconnectedException — unless the Windows-shape knob
  /// ([FakeUsbBackend.disconnectControlsAccepted]) is on: the real
  /// disconnect batch never touches the control table (the core's
  /// device-op ledger settles the wrapper; the record stays as a
  /// zombie until release / close / grace abandons it).
  void _deviceGone() {
    _backend._finalizeHandleTransfers(this, BackendTransferError.disconnected);
    if (_backend.disconnectControlsAccepted) return;
    _settleControls(
      UsbDisconnectedException('fake: device unplugged during operation'),
    );
  }

  /// Settles in-flight control transfers (non-null [only] = settle only
  /// that interface's origins — the release-teardown directional
  /// cancellation; null = all — reset / close / disconnect batch
  /// termination). The plain paths settle and remove in the same pass
  /// (removeWhere) — the abort = completeError delivery is a microtask,
  /// there is no synchronous re-entry path, so a double-settle surface
  /// does not exist. Non-null [abandonSite] = the close companion face
  /// in the Windows b-form discipline: records **stay in the table**
  /// (only a late kernel-style completion
  /// [completeHeldControl] or handle teardown reaps them), each
  /// still-unsettled record abandoned **with** its settlement — site
  /// recorded once (the zombie bit guards re-entry), the settlement
  /// delivering the Future the release face left hanging.
  void _settleControls(
    UsbException error, {
    FakeInterfaceHandle? only,
    String? abandonSite,
  }) {
    if (abandonSite != null) {
      for (final c in _pendingControls) {
        if (c.settled) continue; // already delivered (grace / earlier pass)
        if (!c.zombie) {
          c.zombie = true;
          _backend.abandonedControls.add(abandonSite);
        }
        c.abort(error);
      }
      return;
    }
    _pendingControls.removeWhere((c) {
      if (only != null && !identical(c.origin, only)) return false;
      if (c.settled) return true; // already delivered — reap silently
      c.abort(error);
      return true;
    });
  }

  /// Whether an in-flight control transfer originates from the given
  /// interface (the fake counterpart of the macOS backend's
  /// `hasPendingControlFrom`: the trigger check for the release
  /// whole-pipe shape — "fires only when this interface has one in
  /// flight").
  bool hasPendingControlFrom(FakeInterfaceHandle origin) =>
      _pendingControls.any((c) => identical(c.origin, origin));

  void _guardOpen({bool acceptWhenGone = false}) {
    if (_disposed) {
      throw StateError('fake: handle already disposed');
    }
    if (_device.isGone &&
        !(acceptWhenGone && _backend.disconnectControlsAccepted)) {
      throw UsbDisconnectedException('fake: device unplugged');
    }
  }

  /// Guard for device-level operations after the handle's IO was
  /// invalidated (reset / setConfiguration already took effect).
  void _guardInvalidated() {
    if (_invalidated) {
      throw UsbHandleInvalidatedException(
        'fake: handle invalidated by reset/setConfiguration',
      );
    }
  }

  // ----- Device-level operations -----

  @override
  Future<void> setConfiguration(int configurationValue) async {
    _guardOpen();
    _guardInvalidated();
    if (_claims.isNotEmpty) {
      // System-level precondition (macOS: non-exclusive / already
      // claimed → Busy; the precondition-violation path).
      throw UsbBusyException(
        'fake: setConfiguration($configurationValue) with '
        '${_claims.length} claimed interface(s)',
      );
    }
    if (_device.openedHandles.length > 1) {
      // Non-exclusive: another open handle of the same device is present
      // (a system-level semantics domain — "any open from any process
      // counts; the calling handle itself is exempt, other handles of
      // the same device in the same process count"; the fake simulates
      // multi-handle in a single process, the real backends rely on the
      // lazy-reopen ExclusiveAccess completion code).
      throw UsbBusyException(
        'fake: setConfiguration($configurationValue) with '
        '${_device.openedHandles.length - 1} other open handle(s)',
      );
    }
    if (!_device.hasConfigurationValue(configurationValue)) {
      throw UsbNotFoundException(
        'fake: device has no configuration $configurationValue',
      );
    }
    _device.activeConfiguration =
        configurationValue; // System state write-back.
    _invalidate();
  }

  @override
  Future<void> reset() async {
    _guardOpen();
    _guardInvalidated();
    _invalidate();
  }

  /// Invalidated-IO takes effect: in-flight transfers get invalidated,
  /// in-flight control transfers get UsbTransferInvalidatedException
  /// (isomorphic to disconnect, but a distinct type).
  void _invalidate() {
    _invalidated =
        true; // Synchronous flag: submits arriving afterwards terminate as invalidated immediately.
    _backend._finalizeHandleTransfers(this, BackendTransferError.invalidated);
    _settleControls(
      UsbTransferInvalidatedException(
        'fake: control transfer aborted by reset/setConfiguration',
      ),
    );
  }

  /// Kernel-driver family call records (`('detach'|'attach', interface
  /// number)` pairs — the assertion carrier for the public surface's
  /// forwarding reaching the backend).
  final List<(String, int)> driverCalls = [];

  @override
  Future<void> detachKernelDriver(int interfaceNumber) async {
    _guardOpen();
    driverCalls.add(('detach', interfaceNumber));
    // No-op success on non-Linux platforms (per the contract).
  }

  @override
  Future<void> attachKernelDriver(int interfaceNumber) async {
    _guardOpen();
    driverCalls.add(('attach', interfaceNumber));
  }

  /// Shared control-transfer implementation (the device-level and
  /// interface-level surfaces share the same teardown semantics):
  /// IN = zero-filled to the requested length; OUT = full ACK; hold mode
  /// exists to give teardown scripts in-flight entries to work with.
  /// Non-null [origin] = the interface-level forwarding source (the
  /// release directional-settle criterion).
  ///
  /// The GET_CONFIGURATION special case sits **after** the hold check (on
  /// a held device it stays held like any other request — "in-flight ×
  /// reset/setConfiguration teardown" scripts become constructible, and
  /// the open chain takes its bounded-timeout single-configuration guess
  /// fallback on held devices); on a non-held device it answers the
  /// system state directly (the data source for the open chain's
  /// activeConfiguration query — content-equivalent to an instant answer,
  /// matching the real backends' "the query reads system state, zero
  /// control transfers" shape). The request shape is checked strictly
  /// (standard / device request 0x08 with wValue/wIndex both 0).
  Future<Uint8List> controlIn(
    int length, {
    UsbControlRequest? request,
    FakeInterfaceHandle? origin,
    Duration? timeout,
  }) async {
    // Windows acceptance window: interface-level controls on a
    // gone device are accepted (device-level ones keep refusing — the
    // real Windows backend has no device-level control face at all).
    _guardOpen(acceptWhenGone: origin != null);
    _guardInvalidated();
    if (_device.holdControlTransfers) {
      await _holdControl(origin: origin, timeout: timeout);
    }
    if (request != null &&
        request.request == 0x08 && // GET_CONFIGURATION
        request.type == UsbRequestType.standard &&
        request.recipient == UsbRecipient.device &&
        request.value == 0 &&
        request.index == 0) {
      if (_device.configurationQueryFails) {
        throw UsbControlStallException(
          'fake: GET_CONFIGURATION fails by script (tolerance path)',
        );
      }
      return Uint8List.fromList([_device.activeConfiguration]);
    }
    return Uint8List(length);
  }

  Future<int> controlOut(
    Uint8List? data, {
    FakeInterfaceHandle? origin,
    Duration? timeout,
  }) async {
    // The OUT twin of controlIn's acceptance window.
    _guardOpen(acceptWhenGone: origin != null);
    _guardInvalidated();
    if (_device.holdControlTransfers) {
      await _holdControl(origin: origin, timeout: timeout);
    }
    return data?.length ?? 0;
  }

  @override
  Future<Uint8List> controlTransferIn(
    UsbControlRequest request,
    int length, {
    Duration? timeout,
  }) => controlIn(length, request: request, timeout: timeout);

  @override
  Future<int> controlTransferOut(
    UsbControlRequest request, {
    Uint8List? data,
    Duration? timeout,
  }) => controlOut(data, timeout: timeout);

  /// Holds one control transfer. A bounded [timeout] terminates it with
  /// `UsbControlTimeoutException` when the deadline passes (the fake
  /// counterpart of the three real timeout carriers: macOS
  /// `kIOUSBTransactionTimeout` / Linux URB timeout / WinUSB SEM_TIMEOUT),
  /// which makes the open chain's bounded-timeout fallback on held
  /// devices testable. First-to-trigger types the outcome: if teardown
  /// (reset / close / disconnect / release) lands first the Timer is
  /// cancelled; if the timeout lands first the entry leaves the table —
  /// the two paths never rewrite each other.
  Future<void> _holdControl({FakeInterfaceHandle? origin, Duration? timeout}) {
    final done = Completer<void>();
    Timer? timeoutTimer;
    late final _PendingControl pending;
    void abort(UsbException error) {
      pending.settled = true;
      timeoutTimer?.cancel();
      done.completeError(error);
    }

    pending = _PendingControl(abort, origin);
    _pendingControls.add(pending);
    if (timeout != null) {
      timeoutTimer = Timer(timeout, () {
        if (_device.isGone && _backend.disconnectControlsAccepted) {
          // Windows shape: the timeout's cancellation is
          // ineffective on the unplugged device (the IRP never
          // completes) — re-arm as the grace deadline. The field
          // reassignment mirrors the real backend's rec.timer re-arm:
          // every settle face (close's settlement, release's abort)
          // cancels through the shared field, so a face racing the
          // grace cancels it here too; the isCompleted belt below is
          // the second guard.
          timeoutTimer = Timer(_fakeControlTimeoutGrace, () {
            if (done.isCompleted) return; // settled out from under us
            // b-form: settle + abandon **in place** — the record
            // leaves only via the late kernel-style completion seam
            // ([completeHeldControl]) or handle teardown.
            pending.settled = true;
            if (!pending.zombie) {
              pending.zombie = true;
              _backend.abandonedControls.add('grace');
            }
            done.completeError(
              UsbControlTimeoutException(
                'fake: control transfer timed out after $timeout '
                '(disconnect grace settlement)',
              ),
            );
          });
          return;
        }
        _pendingControls.remove(pending);
        abort(
          UsbControlTimeoutException(
            'fake: control transfer timed out after $timeout',
          ),
        );
      });
    }
    return done.future;
  }

  @override
  Future<Uint8List> getDescriptor({
    required int descriptorType,
    required int descriptorIndex,
    int language = 0,
    Duration? timeout,
  }) async {
    _guardOpen();
    _guardInvalidated();
    return _device.descriptorFor(descriptorType, descriptorIndex);
  }

  /// Late kernel-style completion seam for held controls (CI
  /// counterpart of the real callback arriving after CancelIoEx
  /// retirement): one record leaves the table per call. A settled
  /// record reaps with zero re-delivery (the zero-steal criterion —
  /// the late callback must not steal or duplicate the outcome a
  /// companion face already delivered); an abandoned-but-pending one
  /// (release-on-gone) delivers Cancelled — the live-device release
  /// shape, where the directed cancellation's IRP does complete; a
  /// plain held one delivers Cancelled as an aborted-IRP completion.
  void completeHeldControl() {
    if (_pendingControls.isEmpty) return;
    final c = _pendingControls.removeAt(0);
    if (c.settled) return; // late callback on a settled record: reap only
    c.abort(
      UsbTransferCancelledException(
        'fake: held control completed as aborted by the kernel',
      ),
    );
  }

  @override
  void cancelPendingControlTransfers() {
    if (_backend.disconnectControlsAccepted && _device.isGone) {
      // Windows shape: the directed CancelIoEx is ineffective on
      // the unplugged device (the IRPs never complete) — records stay
      // in the table as zombies; the close chain's interface-release
      // segment and dispose's synthetic settlement carry them (exactly
      // the real backend's ordering: release abandons, group close
      // settles).
      return;
    }
    _settleControls(
      UsbTransferCancelledException(
        'fake: control transfer cancelled by close/release finalization',
      ),
    );
  }

  @override
  Future<BackendInterfaceHandle> claimInterface(
    int interfaceNumber, {
    bool detachKernelDriver = false,
  }) async {
    // The backend seam's async signature (the claim chain moved to the
    // control-plane helper isolate); the fake just follows the signature.
    _guardOpen();
    // Re-claiming an interface this handle already holds is also Busy (no
    // distinction between "someone else holds it" and "self-held"): the
    // system-side interface open is exclusive (macOS
    // kIOReturnExclusiveAccess / Linux -EBUSY alike); re-claiming
    // requires release first.
    if (_claims.any((c) => c.interfaceNumber == interfaceNumber)) {
      throw UsbBusyException(
        'fake: interface $interfaceNumber already claimed by this handle',
      );
    }
    final spec = _device.interfaces[interfaceNumber];
    if (spec == null) {
      throw UsbNotFoundException(
        'fake: interface $interfaceNumber does not exist '
        '(registered: ${_device.interfaces.keys.toList()})',
      );
    }
    switch (spec.claim) {
      case FakeClaimBehavior.busy:
        throw UsbBusyException(
          'fake: interface $interfaceNumber already claimed',
        );
      case FakeClaimBehavior.incompatibleDriver:
        // Message and hints delegate to the shared constructors (a single
        // source of truth for the wording; the null-name branch = the
        // driver-name query failed). A non-empty hints knob overrides
        // (test dramatization).
        final name = spec.incompatibleDriverName;
        final canonical = name == null
            ? driverQueryFailed()
            : interfaceDriverIncompatible(name);
        final hints = spec.incompatibleHints;
        throw hints.isEmpty
            ? canonical
            : UsbIncompatibleDriverException(
                canonical.message,
                driverName: canonical.driverName,
                hints: hints,
              );
      case FakeClaimBehavior.ok:
        final iface = FakeInterfaceHandle._(this, interfaceNumber, spec);
        _claims.add(iface);
        return iface;
    }
  }

  @override
  Future<void> get nativeReleased => Future<void>.value(); // The fake releases synchronously.

  @override
  void dispose() {
    if (_disposed) return; // Idempotent (per the contract).
    _disposed = true;
    _device.openedHandles.remove(this);
    // fromFd close-out (fd adoption semantics): dispose closes the fd
    // (exactly once; an idempotent second dispose records nothing
    // again).
    final fd = adoptedFd;
    if (fd != null) _backend.closedFds.add(fd);
    // Defensive close-out teardown: the core should have already
    // cancelled endpoints and control transfers; leftovers terminate as
    // Cancelled (the close teardown ordering). Under the Windows-shape
    // knob the settlement is the close companion abandonment:
    // site recorded once, the Future hanging since release-on-gone
    // finally settles Cancelled (the real backend's synthetic 995
    // settlement).
    _backend._finalizeHandleTransfers(this, BackendTransferError.cancelled);
    _settleControls(
      UsbTransferCancelledException(
        'fake: control transfer cancelled by handle close',
      ),
      abandonSite: _backend.disconnectControlsAccepted ? 'close' : null,
    );
    for (final iface in _claims) {
      iface._released = true;
    }
  }
}

// ---------------------------------------------------------------------------
// Interface handles
// ---------------------------------------------------------------------------

class FakeInterfaceHandle implements BackendInterfaceHandle {
  FakeInterfaceHandle._(this.handle, this.interfaceNumber, this._spec);

  final FakeDeviceHandle handle;
  @override
  final int interfaceNumber;
  final FakeInterfaceSpec _spec;

  bool _released = false;

  /// Returned-guard (mirroring the three platforms' `_guardReleased()`
  /// call spectrum): the five members (queryAltSetting / setAltSetting /
  /// controlTransferIn / controlTransferOut / clearHalt) defensively
  /// throw when called after release (unreachable through the public API
  /// — the core freezes first; this is backend-seam foolproofing,
  /// isomorphic with the three platforms).
  void _guardReleased() {
    if (_released) {
      throw StateError(
        'dusb: interface $interfaceNumber already released (fake backend)',
      );
    }
  }

  @override
  Future<int> queryAltSetting() async {
    _guardReleased();
    handle._guardOpen();
    return _spec.altSetting;
  }

  @override
  Future<void> setAltSetting(int alternateSetting) async {
    _guardReleased();
    handle._guardOpen();
    _spec.altSetting = alternateSetting;
  }

  @override
  Future<Uint8List> controlTransferIn(
    UsbControlRequest request,
    int length, {
    Duration? timeout,
  }) {
    _guardReleased();
    return handle.controlIn(
      length,
      request: request,
      origin: this,
      timeout: timeout,
    );
  }

  @override
  Future<int> controlTransferOut(
    UsbControlRequest request, {
    Uint8List? data,
    Duration? timeout,
  }) {
    _guardReleased();
    return handle.controlOut(data, origin: this, timeout: timeout);
  }

  @override
  bool submitIn({
    required int transferId,
    required int endpointAddress,
    required UsbEndpointType endpointType,
    required Pointer<Uint8> buffer,
    required int length,
    Duration? timeout,
    required void Function(BackendTransferCompletion) onCompleted,
  }) {
    // endpointType is accepted and ignored (contract: the fake has no
    // kernel-typing surface — scripts do not distinguish).
    return handle._backend._submit(
      this,
      transferId: transferId,
      endpointAddress: endpointAddress,
      buffer: buffer,
      length: length,
      isIn: true,
      onCompleted: onCompleted,
    );
  }

  @override
  bool submitOut({
    required int transferId,
    required int endpointAddress,
    required UsbEndpointType endpointType,
    required Pointer<Uint8> buffer,
    required int length,
    Duration? timeout,
    required void Function(BackendTransferCompletion) onCompleted,
  }) {
    return handle._backend._submit(
      this,
      transferId: transferId,
      endpointAddress: endpointAddress,
      buffer: buffer,
      length: length,
      isIn: false,
      onCompleted: onCompleted,
    );
  }

  @override
  void cancelEndpoint(int endpointAddress) {
    handle._backend._cancelEndpoint(this, endpointAddress);
  }

  @override
  void cancelTransfer(int transferId) {
    handle._backend._cancelTransfer(transferId);
  }

  @override
  void abandonTransfer(int transferId) {
    // Contract no-op: fake completions are all deterministically
    // synthesized by scripts / shutdown paths (with
    // disconnectSubmissionsAccepted the gone device's "callback
    // never arrives" shape is modeled by _cancelTransfer itself),
    // so there is no real-backend shape of a driver-never-completes
    // IRP holding drain predicates hostage; late deliveries after
    // a core-side synthesized settlement are dropped by
    // registry.deliver, and the fake has no table to leave — the
    // arrival face just leaves a trace, funneled into
    // [FakeUsbBackend.abandonedTransferIds] (the propagation
    // assertion source).
    handle._backend.abandonedTransferIds.add(transferId);
  }

  @override
  Future<void> clearHalt(int endpointAddress) async {
    _guardReleased(); // Guard spectrum: one of the five guarded members.
    // The fake has no halt state — the record is the semantics (the
    // endpoint-address arrival surface, folded into
    // backend.clearHaltCalls).
    handle._backend.clearHaltCalls.add(endpointAddress);
  }

  @override
  Future<void> get nativeReleased => Future<void>.value(); // The fake releases synchronously.

  @override
  void release() {
    if (_released) {
      return; // Idempotent — safe for both the Finalizer and explicit release paths.
    }
    _released = true;
    handle._claims.remove(this);
    // Leftover submissions after release terminate as Cancelled
    // (defensive; the core freezes first). Interface-level predicate:
    // only this interface's in-flight entries — other interfaces of the
    // same handle are not collaterally hit, aligned with the real
    // backends (macOS/Linux finalizeIo(identical(owner, this)) /
    // Windows touches nothing while the group is intact); full-handle
    // termination rides only the close / disconnect / reset paths.
    // Endpoint-surface knobs are untouched: release endpoint
    // termination is always interface-level targeted on all three
    // platforms.
    handle._backend._finalizeHandleTransfers(
      handle,
      BackendTransferError.cancelled,
      only: this,
    );
    if (handle._backend.releaseCancelsAllControls &&
        handle.hasPendingControlFrom(this)) {
      // macOS platform shape: this interface has an in-flight control
      // transfer → whole-pipe cancellation (the AbortPipeZero
      // counterpart) — every in-flight control on the handle (this
      // interface + other interfaces + device-level origins)
      // batch-terminates as Cancelled; the trigger criterion = fires
      // only when this interface has one in flight, zero collateral
      // otherwise (the wording need not emulate macOS — the fake
      // records the semantics).
      handle._settleControls(
        UsbTransferCancelledException(
          'fake: control transfer cancelled by whole-pipe interface release '
          '(macOS platform form)',
        ),
      );
    } else if (handle._backend.disconnectControlsAccepted &&
        handle._device.isGone) {
      // Windows shape on a gone device: release
      // abandons this interface's in-flight controls — zombie bit +
      // 'release' site record, **no Future settlement, record stays in
      // the table** (the real directed CancelIoEx is ineffective on the
      // unplugged device; the abandoned bit releases the deferred-free
      // key so nativeReleased completes, while the Future hangs until
      // close's synthetic settlement). The zombie bit guards the site
      // record; close later settles the Future Cancelled without
      // re-recording.
      for (final c in handle._pendingControls) {
        if (!identical(c.origin, this) || c.zombie) continue;
        c.zombie = true;
        handle._backend.abandonedControls.add('release');
      }
    } else {
      // Directional Cancelled for in-flight control transfers
      // originating from this interface (the interface-level control
      // members of "cancel everything and wait for termination first";
      // the contract-layer counterpart of the Windows owner-directed /
      // Linux origin-directed real cancellations; the fake has no
      // kernel, so settling models the final state of a real
      // cancellation).
      handle._settleControls(
        UsbTransferCancelledException(
          'fake: control transfer cancelled by interface release',
        ),
        only: this,
      );
    }
  }
}

/// Helper building a Linux-variant device snapshot (the single home of
/// the dumb extras: changing platform-face fields touches only this
/// function's defaults, not every test construction site). Common-field
/// defaults follow the usual demoAnchor values, overridable per
/// parameter.
LinuxBackendDeviceInfo fakeLinuxInfo({
  required BackendDeviceId id,
  int deviceAddress = 2,
  required int vendorId,
  required int productId,
  int deviceClass = 0,
  int deviceSubclass = 0,
  int deviceProtocol = 0,
  int usbVersion = 0x0210,
  int deviceVersion = 0x0100,
  UsbSpeed speed = UsbSpeed.high,
  String? busId,
  String? driver,
  String? serialNumber,
  String? manufacturer,
  String? product,
  List<UsbInterfaceSummary> interfaces = const [],
  BackendDeviceLazySource? lazySource,
  String sysfsPath = '/sys/devices/usb20/20-1',
  int busnum = 1,
}) => LinuxBackendDeviceInfo(
  id: id,
  deviceAddress: deviceAddress,
  vendorId: vendorId,
  productId: productId,
  deviceClass: deviceClass,
  deviceSubclass: deviceSubclass,
  deviceProtocol: deviceProtocol,
  usbVersion: usbVersion,
  deviceVersion: deviceVersion,
  speed: speed,
  busId: busId,
  driver: driver,
  serialNumber: serialNumber,
  manufacturer: manufacturer,
  product: product,
  interfaces: interfaces,
  lazySource: lazySource,
  sysfsPath: sysfsPath,
  busnum: busnum,
);

// ---------------------------------------------------------------------------
// --demo anchor samples (the contract-layer counterparts of the anchor
// shapes in bin/dusb.dart; descriptor byte seeds live in
// test/fixtures/descriptors/ — here only the enumeration view + behavior
// defaults).
// ---------------------------------------------------------------------------

/// The USB-stick primary anchor shape (Kingston DataTraveler 3.0,
/// 0951:1666).
///
/// [nativeKey] defaults to 1 — multiple samples in one fake must each
/// get a distinct key (`BackendDeviceId` compares by nativeKey; a key
/// collision makes per-id device lookup ambiguous).
FakeDevice demoAnchor({int nativeKey = 1}) => FakeDevice(
  info: fakeLinuxInfo(
    id: BackendDeviceId(portChain: [20, 1], nativeKey: nativeKey),
    deviceAddress: 2,
    vendorId: 0x0951,
    productId: 0x1666,
    deviceClass: 0,
    deviceSubclass: 0,
    deviceProtocol: 0,
    usbVersion: 0x0210,
    deviceVersion: 0x0100,
    speed: UsbSpeed.high,
    serialNumber: 'E0D55EA57B7B5B16',
    manufacturer: 'Kingston',
    product: 'DataTraveler 3.0',
  ),
);

// ---------------------------------------------------------------------------
// Lazy-source injection (the fake implementation of
// BackendDeviceLazySource)
// ---------------------------------------------------------------------------

/// A programmable lazy source + call counters (the test observation
/// surface).
///
/// Return values are supplied as functions — script states like "() =>
/// null" / "return null once the device is gone" are expressed freely in
/// closures (the seam contract of a source that handles its own errors
/// is matched by [FakeLazySource]'s simplified "return the programmed
/// value as-is" face). The counters are the assertion source for
/// ordering / memoization: "a non-empty snapshot never touches the
/// source, first access exactly once (including no retry on null)" is
/// guaranteed by the core; this class only records the touches
/// faithfully.
class FakeLazySource implements BackendDeviceLazySource {
  FakeLazySource({this.manufacturer, this.serialNumber, this.interfaces});

  /// A null function = the field's source is permanently null (the
  /// equivalent of "direct read fails after unplug").
  final String? Function()? manufacturer;
  final String? Function()? serialNumber;
  final List<UsbInterfaceSummary> Function()? interfaces;

  int manufacturerCalls = 0;
  int serialNumberCalls = 0;
  int interfacesCalls = 0;

  @override
  String? readManufacturer() {
    manufacturerCalls++;
    return manufacturer?.call();
  }

  @override
  String? readSerialNumber() {
    serialNumberCalls++;
    return serialNumber?.call();
  }

  @override
  List<UsbInterfaceSummary>? readInterfaces() {
    interfacesCalls++;
    return interfaces?.call();
  }
}

/// A bare device with programmable snapshot three-fields (the
/// lazy-getter group carrier): serialNumber / manufacturer default to
/// null (the equivalent of "eager read failed during enumeration, fall
/// back to lazy"), [interfaces] defaults to an empty list (triggers the
/// lazy source); passing null for [lazySource] = the macOS/Linux shape
/// (the snapshot is authoritative, no source to fall back to).
FakeDevice lazyAnchor(
  FakeLazySource? lazySource, {
  int nativeKey = 1,
  String? serialNumber,
  String? manufacturer,
  List<UsbInterfaceSummary> interfaces = const [],
}) => FakeDevice(
  info: fakeLinuxInfo(
    id: BackendDeviceId(portChain: [20, 1], nativeKey: nativeKey),
    deviceAddress: 2,
    vendorId: 0x0951,
    productId: 0x1666,
    deviceClass: 0,
    deviceSubclass: 0,
    deviceProtocol: 0,
    usbVersion: 0x0210,
    deviceVersion: 0x0100,
    speed: UsbSpeed.high,
    serialNumber: serialNumber,
    manufacturer: manufacturer,
    product: 'Lazy Anchor',
    interfaces: interfaces,
    lazySource: lazySource,
  ),
);
