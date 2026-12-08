// Strict validation for theme pack archives (theme.json + optional PNGs/fonts).

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:archive/archive_io.dart' show getCrc32;

import '../workshop/workshop_models.dart' show workshopLicenses;
import 'theme_pack.dart';

const themeJsonCap = 128 * 1024;
const themeImageByteCap = 8 * 1024 * 1024;
const themeFontByteCap = 16 * 1024 * 1024;
const themeTotalAssetByteCap = 32 * 1024 * 1024;
const themeArchiveByteCap = themeTotalAssetByteCap + themeJsonCap;
const themeImageSideCap = 4096;
const themeImageDecodedCap = 16 * 1024 * 1024;

class ThemeValidationException implements Exception {
  const ThemeValidationException(this.code, [this.detail]);

  final String code;
  final String? detail;

  @override
  String toString() => 'ThemeValidationException($code${detail == null ? '' : ': $detail'})';
}

void _need(bool condition, String code, [String? detail]) {
  if (!condition) throw ThemeValidationException(code, detail);
}

bool isValidThemeFontBytes(Uint8List bytes) {
  if (bytes.length < 12 || bytes.length > themeFontByteCap) return false;
  if (bytes[0] == 0x00 && bytes[1] == 0x01 && bytes[2] == 0x00 && bytes[3] == 0x00) {
    return true;
  }
  final tag = String.fromCharCodes(bytes.sublist(0, 4));
  return tag == 'OTTO' || tag == 'true';
}

bool _hasMagic(Uint8List bytes, String magic, [int offset = 0]) {
  if (bytes.length < offset + magic.length) return false;
  for (var i = 0; i < magic.length; i++) {
    if (bytes[offset + i] != magic.codeUnitAt(i)) return false;
  }
  return true;
}

bool _withinImageCaps(int w, int h) =>
    w >= 1 && h >= 1 && w <= themeImageSideCap && h <= themeImageSideCap && w * h * 4 <= themeImageDecodedCap;

/// The canvas a WebP or GIF decodes to (width, height), read from its header and, for a GIF,
/// its first frame; null when that is cut short, a GIF has no frame, or a WebP is not one of
/// the three layouts.
(int, int)? themeImageCanvas(Uint8List bytes) {
  int le16(int at) => bytes[at] | (bytes[at + 1] << 8);
  int le24(int at) => le16(at) | (bytes[at + 2] << 16);
  if (_hasMagic(bytes, 'GIF8')) {
    // The decoder grows the logical screen to hold a first frame that reaches past it.
    if (bytes.length < 13) return null;
    var at = 13 + (bytes[10] & 0x80 == 0 ? 0 : 3 << ((bytes[10] & 7) + 1));
    while (at + 9 < bytes.length) {
      if (bytes[at] == 0x2C) {
        final right = le16(at + 1) + le16(at + 5), bottom = le16(at + 3) + le16(at + 7);
        return (right > le16(6) ? right : le16(6), bottom > le16(8) ? bottom : le16(8));
      }
      if (bytes[at] != 0x21) return null;
      // An extension: its label, then sub-blocks up to an empty one.
      at += 2;
      while (at < bytes.length && bytes[at] != 0) {
        at += bytes[at] + 1;
      }
      at++;
    }
    return null;
  }
  if (!_hasMagic(bytes, 'RIFF') || !_hasMagic(bytes, 'WEBP', 8) || bytes.length < 30) return null;
  if (_hasMagic(bytes, 'VP8X', 12)) return (le24(24) + 1, le24(27) + 1);
  if (_hasMagic(bytes, 'VP8 ', 12)) return (le16(26) & 0x3FFF, le16(28) & 0x3FFF);
  if (_hasMagic(bytes, 'VP8L', 12)) {
    final bits = le16(21) | (le16(23) << 16);
    return ((bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1);
  }
  return null;
}

/// A PNG's declared canvas (width, height), or null when the header is not one.
(int, int)? pngSize(Uint8List bytes) {
  if (bytes.length < 24) return null;
  if (!_hasMagic(bytes, '\x89PNG\r\n\x1a\n') || !_hasMagic(bytes, 'IHDR', 12)) return null;
  final data = ByteData.sublistView(bytes);
  return (data.getUint32(16), data.getUint32(20));
}

/// Whether [bytes] are a whole PNG: every chunk present and in order with a
/// good CRC, and an IDAT that is compressed with zlib and inflates to the rows
/// the header declares. A small file can otherwise declare a canvas that takes
/// hundreds of MB to decode.
bool pngIntact(Uint8List bytes) {
  try {
    _checkPng(bytes);
    return true;
  } on Object {
    return false;
  }
}

void _checkPng(Uint8List bytes) {
  final size = pngSize(bytes);
  _need(size != null && bytes.length >= 33, 'png-header');
  final (w, h) = size!;
  _need(w > 0 && h > 0, 'png-header');
  final data = ByteData.sublistView(bytes);
  _need(data.getUint32(8) == 13, 'png-header');
  final depth = bytes[24], color = bytes[25], interlace = bytes[28];
  const depths = {
    0: [1, 2, 4, 8, 16],
    2: [8, 16],
    3: [1, 2, 4, 8],
    4: [8, 16],
    6: [8, 16],
  };
  const channels = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4};
  _need(depths[color]?.contains(depth) ?? false, 'png-format');
  _need(bytes[26] == 0 && bytes[27] == 0 && interlace <= 1, 'png-format');
  final idat = BytesBuilder(copy: false);
  var at = 8, paletteEntries = 0;
  var ended = false, sawIdat = false, idatEnded = false, sawTransparency = false;
  while (at < bytes.length) {
    _need(at + 12 <= bytes.length, 'png-chunk');
    final length = data.getUint32(at);
    _need(length <= bytes.length - at - 12, 'png-chunk');
    final kind = String.fromCharCodes(Uint8List.sublistView(bytes, at + 4, at + 8));
    _need(kind.codeUnits.every((c) => (c >= 65 && c <= 90) || (c >= 97 && c <= 122)), 'png-chunk-type');
    _need(
      getCrc32(Uint8List.sublistView(bytes, at + 4, at + 8 + length)) == data.getUint32(at + 8 + length),
      'png-crc',
    );
    _need(!const {'acTL', 'fcTL', 'fdAT'}.contains(kind), 'png-animated');
    _need(kind != 'IHDR' || at == 8, 'png-duplicate-header');
    _need(bytes[at + 4] & 32 != 0 || const {'IHDR', 'PLTE', 'IDAT', 'IEND'}.contains(kind), 'png-critical-chunk');
    if (kind == 'PLTE') {
      _need(
        !sawIdat &&
            !sawTransparency &&
            paletteEntries == 0 &&
            color != 0 &&
            color != 4 &&
            length > 0 &&
            length <= 768 &&
            length % 3 == 0,
        'png-palette',
      );
      paletteEntries = length ~/ 3;
      if (color == 3) _need(paletteEntries <= 1 << depth, 'png-palette');
    }
    if (kind == 'tRNS') {
      _need(
        !sawIdat &&
            !sawTransparency &&
            ((color == 0 && length == 2) ||
                (color == 2 && length == 6) ||
                (color == 3 && paletteEntries > 0 && length > 0 && length <= paletteEntries)),
        'png-transparency',
      );
      sawTransparency = true;
    }
    if (kind == 'IDAT') {
      _need(!idatEnded && (color != 3 || paletteEntries > 0), 'png-idat-order');
      sawIdat = true;
      idat.add(Uint8List.sublistView(bytes, at + 8, at + 8 + length));
    } else if (sawIdat) {
      idatEnded = true;
    }
    at += length + 12;
    if (kind == 'IEND') {
      _need(length == 0 && at == bytes.length, 'png-trailing');
      ended = true;
      break;
    }
  }
  _need(ended && sawIdat, 'png-truncated');
  final bitsPerPixel = channels[color]! * depth;
  final rows = <(int, int)>[]; // row byte count, pass height
  if (interlace == 0) {
    rows.add(((w * bitsPerPixel + 7) ~/ 8, h));
  } else {
    for (final (x, y, dx, dy) in const [
      (0, 0, 8, 8),
      (4, 0, 8, 8),
      (0, 4, 4, 8),
      (2, 0, 4, 4),
      (0, 2, 2, 4),
      (1, 0, 2, 2),
      (0, 1, 1, 2),
    ]) {
      final pw = w <= x ? 0 : (w - x + dx - 1) ~/ dx;
      final ph = h <= y ? 0 : (h - y + dy - 1) ~/ dy;
      if (pw > 0 && ph > 0) rows.add(((pw * bitsPerPixel + 7) ~/ 8, ph));
    }
  }
  final expected = rows.fold<int>(0, (sum, row) => sum + (row.$1 + 1) * row.$2);
  final inflated = ZLibDecoder().decodeBytes(idat.takeBytes());
  _need(inflated.length == expected, 'png-member-size');
  var rowStart = 0;
  for (final (stride, count) in rows) {
    for (var row = 0; row < count; row++) {
      _need(inflated[rowStart] <= 4, 'png-filter');
      rowStart += stride + 1;
    }
  }
}

/// Whether [bytes] open with the signature of the format that [name]'s
/// extension claims, so a renamed file cannot pass as another image type.
bool themeImageHeaderMatches(String name, Uint8List bytes) {
  final lower = name.toLowerCase();
  if (lower.endsWith('.png')) return _hasMagic(bytes, '\x89PNG\r\n\x1a\n');
  if (lower.endsWith('.webp')) return _hasMagic(bytes, 'RIFF') && _hasMagic(bytes, 'WEBP', 8);
  if (lower.endsWith('.gif')) return _hasMagic(bytes, 'GIF87a') || _hasMagic(bytes, 'GIF89a');
  return false;
}

/// A pack's assets are addressed by case-insensitive names, so two names that
/// normalize alike would shadow each other. Full-width ASCII folds to plain
/// ASCII first, so `Ａ.png` and `a.png` collide.
String _nameAlias(String name) {
  final folded = String.fromCharCodes([
    for (final unit in name.codeUnits)
      if (unit >= 0xFF01 && unit <= 0xFF5E) unit - 0xFEE0 else unit,
  ]);
  return folded.toLowerCase();
}

/// The files of a theme archive, read once and handed to [ThemePackValidator].
class ThemeArchive {
  ThemeArchive._(this._files);

  final Map<String, Uint8List> _files;

  static ThemeArchive read(Uint8List bytes) {
    _need(bytes.length <= themeArchiveByteCap, 'archive-size');
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes, verify: false);
    } on Object {
      throw const ThemeValidationException('not-a-zip');
    }
    final files = <String, Uint8List>{};
    for (final entry in archive) {
      if (!entry.isFile) continue;
      files[entry.name] = entry.content;
    }
    return ThemeArchive._(files);
  }

  Iterable<String> get fileNames => _files.keys;

  /// The files named [name], whatever folder the pack sits in.
  List<String> manifestPaths(String name) => [
    for (final path in _files.keys)
      if (path == name || path.endsWith('/$name')) path,
  ];

  Uint8List readFile(String name, {required int maxBytes}) {
    final data = _files[name];
    if (data == null) throw ThemeValidationException('archive-member-missing', name);
    _need(data.length <= maxBytes, 'archive-member-size', name);
    return data;
  }
}

Object? _decodeJson(Uint8List bytes) {
  final String text;
  try {
    text = utf8.decode(bytes);
  } on FormatException {
    throw const ThemeValidationException('json-utf8');
  }
  try {
    return jsonDecode(text);
  } on FormatException {
    throw const ThemeValidationException('json-syntax');
  }
}

class ValidatedThemePack {
  const ValidatedThemePack({required this.json, required this.pack, required this.assets});

  final Map<String, Object?> json;
  final ThemePack pack;
  final Map<String, Uint8List> assets;
}

class ThemePackValidator {
  ThemePackValidator._();

  static ValidatedThemePack validateArchive(Uint8List bytes, {bool market = false}) =>
      validateThemeArchive(ThemeArchive.read(bytes), market: market);

  static ValidatedThemePack validateThemeArchive(ThemeArchive archive, {bool market = false}) {
    final candidates = archive.manifestPaths('theme.json');
    _need(candidates.length == 1, 'archive-theme-count');
    final manifestPath = candidates.single;
    final prefix = manifestPath.substring(0, manifestPath.length - 'theme.json'.length);

    final decoded = _decodeJson(archive.readFile(manifestPath, maxBytes: themeJsonCap));
    _need(decoded is Map<String, Object?>, 'theme-json-object');
    final raw = decoded as Map<String, Object?>;

    final ThemePack pack;
    try {
      pack = ThemePack.parse(raw);
    } on FormatException catch (error) {
      throw ThemeValidationException('theme-schema', error.message);
    }

    final referenced = <String>{...pack.referencedImages, ...pack.referencedFonts};
    final aliases = <String>{};
    for (final asset in referenced) {
      _need(aliases.add(_nameAlias(asset)), 'theme-asset-alias', asset);
    }

    final assets = <String, Uint8List>{};
    var total = 0;
    for (final name in referenced) {
      final fullPath = '$prefix$name';
      _need(archive.fileNames.contains(fullPath), 'theme-asset-missing', name);
      final isImage = pack.referencedImages.contains(name);
      final cap = isImage ? themeImageByteCap : themeFontByteCap;
      final remaining = themeTotalAssetByteCap - total;
      final Uint8List data;
      try {
        data = archive.readFile(fullPath, maxBytes: cap < remaining ? cap : remaining);
      } on ThemeValidationException catch (error) {
        if (error.code != 'archive-member-size') rethrow;
        throw ThemeValidationException('theme-asset-too-large', name);
      }
      total += data.length;
      assets[name] = data;
    }

    return validateParts(raw, assets, market: market);
  }

  static ValidatedThemePack validateParts(
    Map<String, Object?> raw,
    Map<String, Uint8List> assets, {
    bool market = false,
  }) {
    final ThemePack pack;
    try {
      pack = ThemePack.parse(raw);
    } on FormatException catch (error) {
      throw ThemeValidationException('theme-schema', error.message);
    }

    if (market) {
      _need(
        pack.author != null && pack.license != null && workshopLicenses.contains(pack.license) && pack.source != null,
        'theme-metadata',
      );
    }

    final referencedImages = pack.referencedImages;
    final referencedFonts = pack.referencedFonts;
    final allReferenced = <String>{...referencedImages, ...referencedFonts};
    final aliases = <String>{};
    for (final name in allReferenced) {
      _need(aliases.add(_nameAlias(name)), 'theme-asset-alias', name);
    }

    final kept = <String, Uint8List>{};
    var total = 0;
    for (final name in referencedImages) {
      final bytes = assets[name];
      _need(bytes != null, 'theme-asset-missing', name);
      _need(bytes!.isNotEmpty && bytes.length <= themeImageByteCap, 'theme-asset-too-large', name);
      total += bytes.length;
      _need(total <= themeTotalAssetByteCap, 'theme-asset-total-size');
      // WebP and GIF are left to the engine's decoder; only PNG is read in full. Their canvas is
      // still held to the PNG limits: a small file can declare one that takes hundreds of MB to decode.
      if (!name.toLowerCase().endsWith('.png')) {
        _need(themeImageHeaderMatches(name, bytes), 'theme-image-header', name);
        final canvas = themeImageCanvas(bytes);
        _need(canvas != null && _withinImageCaps(canvas.$1, canvas.$2), 'theme-image-dimensions', name);
        kept[name] = bytes;
        continue;
      }
      final size = pngSize(bytes);
      _need(size != null, 'theme-png-header', name);
      final (w, h) = size!;
      _need(_withinImageCaps(w, h), 'theme-png-dimensions', name);
      _need(pngIntact(bytes), 'theme-png-corrupt', name);
      kept[name] = bytes;
    }

    for (final name in referencedFonts) {
      final bytes = assets[name];
      _need(bytes != null, 'theme-asset-missing', name);
      _need(bytes!.isNotEmpty && bytes.length <= themeFontByteCap, 'theme-asset-too-large', name);
      total += bytes.length;
      _need(total <= themeTotalAssetByteCap, 'theme-asset-total-size');
      _need(isValidThemeFontBytes(bytes), 'theme-font-invalid', name);
      kept[name] = bytes;
    }

    final normalized = pack.toJson();
    _need(utf8.encode(jsonEncode(normalized)).length <= themeJsonCap, 'theme-size');
    return ValidatedThemePack(json: normalized, pack: pack, assets: Map.unmodifiable(kept));
  }
}
