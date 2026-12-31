/// Loader for descriptor test vectors.
///
/// The source of truth is `test/fixtures/descriptors/*.json`; this loader
/// only validates the carrier (JSON shape, decodable hex, metadata fields
/// present) — USB semantic parsing (field layout, boundary rejection)
/// belongs to the descriptor parser and its tests, not here.
///
/// Both kinds must stay in the mix: `golden` (real-device shapes, the
/// bulk) plus `synthetic` (truncation, illegal lengths, zero-length
/// configs and other boundaries real devices never produce).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dusb/src/backend.dart';
import 'package:dusb/src/descriptors.dart';

import 'fake_backend.dart';

/// The two vector kinds.
enum VectorKind { golden, synthetic }

/// One descriptor vector (one JSON file).
final class DescriptorVector {
  DescriptorVector._({
    required this.name,
    required this.kind,
    required this.boundary,
    required this.origin,
    required this.vid,
    required this.pid,
    required this.platform,
    required this.deviceDescriptor,
    required this.configurations,
    required this.strings,
    required this.expectMalformed,
  });

  /// The vector `name` (unique across the library — a stable anchor for
  /// test-name references).
  final String name;

  final VectorKind kind;

  /// Boundary category for synthetic vectors (`truncated` /
  /// `illegal-length` / `zero-config`); null for golden ones.
  final String? boundary;

  /// Human-readable provenance note (golden vectors record the capture
  /// source).
  final String origin;

  /// Source VID / PID and capture platform.
  final String vid;
  final String pid;
  final String platform;

  final Uint8List deviceDescriptor;

  /// Sequence of (bConfigurationValue, raw bytes).
  final List<(int, Uint8List)> configurations;

  final Map<int, String> strings;

  bool get isGolden => kind == VectorKind.golden;
  bool get isSynthetic => kind == VectorKind.synthetic;

  /// Marks vectors the parser is expected to reject as malformed (true for
  /// synthetic boundary vectors, false for golden) so parser-test
  /// expectations stay encoded in the schema.
  final bool expectMalformed;
}

/// Loads all vectors and validates the carrier; [dir] defaults to the
/// in-package fixtures directory (a package-root-relative path — `dart
/// test` runs with the package root as working directory, and
/// `Platform.script` cannot serve as an anchor).
List<DescriptorVector> loadDescriptorVectors([String? dir]) {
  final base = dir ?? 'test/fixtures/descriptors';
  final directory = Directory(base);
  if (!directory.existsSync()) {
    throw StateError('descriptor fixture directory missing: $base');
  }
  final vectors = <DescriptorVector>[];
  final names = <String>{};
  for (final entry
      in directory.listSync().whereType<File>().toList()
        ..sort((a, b) => a.path.compareTo(b.path))) {
    if (!entry.path.endsWith('.json')) continue;
    final vector = _decode(entry);
    if (!names.add(vector.name)) {
      throw StateError('duplicate descriptor vector name: ${vector.name}');
    }
    vectors.add(vector);
  }
  if (vectors.isEmpty) {
    throw StateError('descriptor fixture directory empty: $base');
  }
  return vectors;
}

DescriptorVector _decode(File file) {
  final Map<String, Object?> json;
  try {
    json = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
  } on FormatException catch (e) {
    throw StateError('${file.path}: not valid JSON — $e');
  }

  Object? field(String key) {
    final v = json[key];
    if (v == null) throw StateError('${file.path}: missing "$key"');
    return v;
  }

  final name = field('name') as String;
  final provenance = field('provenance') as Map<String, Object?>;
  String p(String key) {
    final v = provenance[key];
    if (v is! String || v.isEmpty) {
      throw StateError('${file.path}: provenance.$key missing/empty');
    }
    return v;
  }

  final kind = switch (p('kind')) {
    'golden' => VectorKind.golden,
    'synthetic' => VectorKind.synthetic,
    final other => throw StateError(
      '${file.path}: provenance.kind must be golden|synthetic, got $other',
    ),
  };

  final deviceDescriptor = _hex(field('deviceDescriptor') as String, file);

  final configurations = <(int, Uint8List)>[];
  for (final raw in (json['configurations'] as List<Object?>? ?? const [])) {
    final cfg = raw as Map<String, Object?>;
    configurations.add((
      cfg['value'] as int,
      _hex(cfg['blob'] as String, file),
    ));
  }

  final strings = <int, String>{};
  final rawStrings = json['strings'] as Map<String, Object?>? ?? const {};
  for (final entry in rawStrings.entries) {
    strings[int.parse(entry.key)] = entry.value as String;
  }

  return DescriptorVector._(
    name: name,
    kind: kind,
    expectMalformed: json['expectMalformed'] as bool? ?? false,
    boundary: provenance['boundary'] as String?,
    origin: p('origin'),
    vid: p('vid'),
    pid: p('pid'),
    platform: p('platform'),
    deviceDescriptor: deviceDescriptor,
    configurations: configurations,
    strings: strings,
  );
}

Uint8List _hex(String s, File file) {
  final cleaned = s.replaceAll(RegExp(r'\s'), '');
  if (cleaned.isEmpty || cleaned.length.isOdd) {
    throw StateError('${file.path}: hex blob empty or odd-length');
  }
  final out = Uint8List(cleaned.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    final byte = int.tryParse(cleaned.substring(i * 2, i * 2 + 2), radix: 16);
    if (byte == null) {
      throw StateError('${file.path}: invalid hex at offset $i');
    }
    out[i] = byte;
  }
  return out;
}

/// Builds a fake device from a vector, wiring the descriptor bytes and
/// string table into the `getDescriptorFor` data source for enumeration /
/// descriptor-read scripts ([openDenied] passes the permission-denied
/// open path through).
FakeDevice fakeDeviceFromVector(
  DescriptorVector vector, {
  int nativeKey = 1,
  bool openDenied = false,
  bool holdControlTransfers = false,
  String? busId,
  UsbSpeed? speed,
}) {
  final vid = int.parse(vector.vid, radix: 16);
  final pid = int.parse(vector.pid, radix: 16);
  // bcdUSB derives from the vector bytes (offsets 2-3, little-endian) so
  // the enumeration view and the descriptor bytes stay consistent — never
  // hard-code it separately.
  final usbVersion =
      vector.deviceDescriptor[2] | (vector.deviceDescriptor[3] << 8);
  // Strings likewise resolve through the real descriptor indices
  // (iMfg/iProd/iSer at offsets 14/15/16) — index order is not always
  // 1/2/3 (real devices can ship 2/3/1 or 0/0/1), and positional lookup
  // would report the serial number as the manufacturer.
  final d = vector.deviceDescriptor;
  final descriptors = <(int, int), Uint8List>{
    (1, 0): vector.deviceDescriptor,
    for (final (i, cfg) in vector.configurations.indexed) (2, i): cfg.$2,
  };
  return FakeDevice(
    info: fakeLinuxInfo(
      id: BackendDeviceId(portChain: const [20, 1], nativeKey: nativeKey),
      deviceAddress: 2,
      vendorId: vid,
      productId: pid,
      deviceClass: 0,
      deviceSubclass: 0,
      deviceProtocol: 0,
      usbVersion: usbVersion,
      deviceVersion: 0x0100,
      speed: speed ?? UsbSpeed.high,
      busId: busId,
      serialNumber: vector.strings[d[16]],
      manufacturer: vector.strings[d[14]],
      product: vector.strings[d[15]],
    ),
    descriptors: descriptors,
    strings: vector.strings,
    openDenied: openDenied,
    holdControlTransfers: holdControlTransfers,
  );
}
