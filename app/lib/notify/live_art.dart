// The picture for the iOS live activity. The widget extension can read neither
// the app's assets nor its files, so the app draws it and hands it over; the
// native side keeps it where the extension can read it
// (CompanionWidget/LiveActivityShared.swift).
//
// It used to be the pet's still; the pet is gone, so a single plain mark (the
// Parable glyph on a transparent canvas) stands for every state. The picture is
// decoration: when it can't be drawn the card goes out without it.

import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

/// The longest side, in pixels: the lock screen's 60 pt at 3×, give or take.
const liveArtSide = 180;

@immutable
class LiveArt {
  const LiveArt({required this.key, required this.png, this.pixelArt = false});

  /// Names this exact picture; the colours are part of it, so another theme is
  /// another key.
  final String key;
  final Uint8List png;
  final bool pixelArt;
}

/// The plain mark for every live activity: a soft disc in [tint] with a solid
/// core, on a transparent canvas. [tint] comes from the theme; it only affects
/// the key, so a theme change redraws.
Future<LiveArt?> liveArtOf({int tint = 0xFF6F8FB3}) async {
  try {
    final side = liveArtSide.toDouble();
    final center = side / 2;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final color = ui.Color(tint);
    canvas.drawCircle(
      ui.Offset(center, center),
      side * 0.44,
      ui.Paint()..color = color.withValues(alpha: 0.22),
    );
    canvas.drawCircle(
      ui.Offset(center, center),
      side * 0.26,
      ui.Paint()..color = color,
    );
    final picture = recorder.endRecording();
    final image = await picture.toImage(liveArtSide, liveArtSide);
    picture.dispose();
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) return null;
      final png = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      final hex = tint.toRadixString(16).padLeft(8, '0');
      return LiveArt(key: 'parable/$hex/${_digest(png)}', png: png);
    } finally {
      image.dispose();
    }
  } on Object catch (error) {
    debugPrint('live activity: no still ($error)');
    return null;
  }
}

/// FNV-1a, 32 bits: tells one drawn picture from another.
String _digest(Uint8List bytes) {
  var hash = 0x811c9dc5;
  for (final byte in bytes) {
    hash = ((hash ^ byte) * 0x01000193) & 0xffffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}
