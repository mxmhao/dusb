/// Loader for raw-descriptor walker vectors (a separate schema: blob plus
/// a hand-computed expected-entry table).
///
/// Unlike [loadDescriptorVectors] (device/config/strings surface), walker
/// vectors carry no device metadata; the source of truth is
/// `test/fixtures/descriptors/walker/`. This loader only validates the
/// carrier (JSON shape, decodable hex, metadata fields present) and
/// cross-checks the hand-written expectations against the blob by slicing
/// prefixes at cumulative offsets — both sides are hand-written, so the
/// cross-check catches transcription slips without going through the code
/// under test. USB semantic assertions belong to the walker tests, not
/// here.
///
/// The whole family is synthetic (hand-computed — the walker is a pure
/// function with no hardware surface, so real-device capture vectors do
/// not apply).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// One expected walker entry (hand-computed truth; field names align with
/// the public API).
final class WalkerExpectItem {
  WalkerExpectItem._({
    required this.descriptorType,
    required this.length,
    required this.bytes,
  });

  final int descriptorType;
  final int length;
  final Uint8List bytes;
}

/// One walker vector (one JSON file).
final class WalkerVector {
  WalkerVector._({
    required this.name,
    required this.boundary,
    required this.origin,
    required this.blob,
    required this.expect,
  });

  /// The vector `name` (unique across the family — a stable anchor for
  /// test-name references).
  final String name;

  /// Boundary category (positive / zero-pad-tail / blength-one /
  /// blength-out-of-bounds / all-broken / stray-tail / empty).
  final String boundary;

  /// Human-readable provenance note (how the hand-computed construction is
  /// put together).
  final String origin;

  final Uint8List blob;

  /// The hand-computed expected entries (under lenient-stop semantics:
  /// every entry produced before iteration stops).
  final List<WalkerExpectItem> expect;
}

/// Loads all walker vectors and validates the carrier; [dir] defaults to
/// the in-package walker fixtures directory (a package-root-relative
/// path — `dart test` runs with the package root as working directory).
List<WalkerVector> loadWalkerVectors([String? dir]) {
  final base = dir ?? 'test/fixtures/descriptors/walker';
  final directory = Directory(base);
  if (!directory.existsSync()) {
    throw StateError('walker fixture directory missing: $base');
  }
  final vectors = <WalkerVector>[];
  final names = <String>{};
  for (final entry
      in directory.listSync().whereType<File>().toList()
        ..sort((a, b) => a.path.compareTo(b.path))) {
    if (!entry.path.endsWith('.json')) continue;
    final vector = _decode(entry);
    if (!names.add(vector.name)) {
      throw StateError('duplicate walker vector name: ${vector.name}');
    }
    vectors.add(vector);
  }
  if (vectors.isEmpty) {
    throw StateError('walker fixture directory empty: $base');
  }
  return vectors;
}

WalkerVector _decode(File file) {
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

  if (p('kind') != 'synthetic') {
    throw StateError(
      '${file.path}: the whole walker vector family is synthetic (a pure function with no hardware face), '
      'got ${provenance['kind']}',
    );
  }

  final blob = _hex(field('blob') as String, file, allowEmpty: true);

  final expect = <WalkerExpectItem>[];
  var offset = 0;
  for (final raw in (field('expect') as List<Object?>)) {
    final item = raw as Map<String, Object?>;
    final descriptorType = item['descriptorType'] as int?;
    final length = item['length'] as int?;
    final bytes = _hex(item['bytes'] as String? ?? '', file);
    if (descriptorType == null || length == null) {
      throw StateError(
        '${file.path}: expect entry missing descriptorType/length',
      );
    }
    // Cross-check the hand-written truth (not via the code under test):
    // each entry is self-consistent and byte-for-byte a blob prefix.
    if (length < 2) {
      throw StateError(
        '${file.path}: expect entry length $length < 2 (walker contract)',
      );
    }
    if (bytes.length != length) {
      throw StateError(
        '${file.path}: expect entry bytes ${bytes.length} != length $length',
      );
    }
    if (bytes[0] != length || bytes[1] != descriptorType) {
      throw StateError(
        '${file.path}: expect entry first two bytes inconsistent with length/descriptorType'
        ' (bLength=${bytes[0]} bType=${bytes[1]})',
      );
    }
    if (offset + length > blob.length) {
      throw StateError(
        '${file.path}: expect entry offset $offset length $length exceeds the blob bound '
        '${blob.length} — hand-written truth cross-check failed',
      );
    }
    for (var i = 0; i < length; i++) {
      if (blob[offset + i] != bytes[i]) {
        throw StateError(
          '${file.path}: expect.bytes[$i]=0x${bytes[i].toRadixString(16)} '
          'differs from blob offset ${offset + i}=0x${blob[offset + i].toRadixString(16)} '
          '— hand-written truth cross-check failed',
        );
      }
    }
    offset += length;
    expect.add(
      WalkerExpectItem._(
        descriptorType: descriptorType,
        length: length,
        bytes: bytes,
      ),
    );
  }

  return WalkerVector._(
    name: name,
    boundary: p('boundary'),
    origin: p('origin'),
    blob: blob,
    expect: expect,
  );
}

/// Hex string (whitespace-separated) to bytes; [allowEmpty] serves the
/// empty-blob vectors (the empty-table case).
Uint8List _hex(String s, File file, {bool allowEmpty = false}) {
  final cleaned = s.replaceAll(RegExp(r'\s'), '');
  if (cleaned.isEmpty && !allowEmpty) {
    throw StateError('${file.path}: hex blob empty');
  }
  if (cleaned.length.isOdd) {
    throw StateError('${file.path}: hex blob odd-length');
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
