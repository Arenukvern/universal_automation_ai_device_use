import 'dart:ui' show Color;

import 'package:flutter/foundation.dart';

/// A captureable window as reported by CG window metadata — universal
/// background awareness (numbers, titles, bounds) without accessibility
/// trees (ADR 0009 background matrix).
@immutable
class LensWindowInfo {
  /// Creates window info from CG metadata fields.
  const LensWindowInfo({
    required this.windowId,
    required this.appName,
    required this.title,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
  });

  /// Decodes a CG-metadata entry as delivered by `listWindows`.
  factory LensWindowInfo.fromJson(Map<Object?, Object?> json) => LensWindowInfo(
    windowId: (json['windowId'] as num?)!.toInt(),
    appName: json['appName'] as String? ?? '',
    title: json['title'] as String? ?? '',
    x: (json['x'] as num?)?.toDouble() ?? 0,
    y: (json['y'] as num?)?.toDouble() ?? 0,
    width: (json['width'] as num?)?.toDouble() ?? 0,
    height: (json['height'] as num?)?.toDouble() ?? 0,
  );

  /// CG window number — the stable id for `attach`.
  final int windowId;

  /// Owning application name.
  final String appName;

  /// Window title; empty when screen-recording consent is missing (CG
  /// hides titles of other apps' windows without it).
  final String title;

  /// Window origin x in global coordinates.
  final double x;

  /// Window origin y in global coordinates.
  final double y;

  /// Window width in points.
  final double width;

  /// Window height in points.
  final double height;

  @override
  String toString() => 'LensWindowInfo($windowId, $appName, "$title")';
}

/// Result of a successful `attach` — one texture per window, shared by
/// every lens widget watching the same window.
@immutable
class LensAttachment {
  /// Creates an attachment record.
  const LensAttachment({
    required this.textureId,
    required this.width,
    required this.height,
    required this.fps,
    required this.refCount,
  });

  /// Decodes the native attach/setEnergy payload.
  factory LensAttachment.fromJson(Map<Object?, Object?> json) => LensAttachment(
    textureId: (json['textureId'] as num?)!.toInt(),
    width: (json['width'] as num?)?.toDouble() ?? 16,
    height: (json['height'] as num?)?.toDouble() ?? 9,
    fps: (json['fps'] as num?)?.toInt() ?? 0,
    refCount: (json['refCount'] as num?)?.toInt() ?? 1,
  );

  /// Flutter external-texture id for the `Texture` widget.
  final int textureId;

  /// Source pixel width (aspect-ratio source for [LensView]).
  final double width;

  /// Source pixel height.
  final double height;

  /// Configured frame-rate ceiling of the stream.
  final int fps;

  /// Consumers sharing this stream right now.
  final int refCount;
}

/// One agent's pointer on the lens — the event plane (ADR 0010): tiny
/// structured data, never frame bytes. Coordinates are normalized to the
/// captured frame (0..1), so overlays survive resolution changes.
@immutable
class LensPresence {
  /// Creates a presence pointer.
  const LensPresence({
    required this.agentId,
    required this.label,
    required this.color,
    this.x = 0.5,
    this.y = 0.5,
    this.receipt,
  });

  /// Transport-independent agent name (MCP clientInfo, harness actor id,
  /// or a plain string for code callers).
  final String agentId;

  /// Short display label rendered next to the pointer.
  final String label;

  /// Pointer color; agents get distinct colors from the host.
  final Color color;

  /// Normalized pointer x (0..1) in captured-frame space.
  final double x;

  /// Normalized pointer y (0..1) in captured-frame space.
  final double y;

  /// Last receipt line (e.g. `click @ (123, 456)`).
  final String? receipt;

  @override
  bool operator ==(Object other) =>
      other is LensPresence &&
      other.agentId == agentId &&
      other.label == label &&
      other.color == color &&
      other.x == x &&
      other.y == y &&
      other.receipt == receipt;

  @override
  int get hashCode => Object.hash(agentId, label, color, x, y, receipt);
}

/// Thrown when the host app lacks screen-recording consent — loud and
/// typed, never a silent empty pane. Consent attaches to the HOST app.
class LensConsentException implements Exception {
  /// Creates the exception with the full remedy message.
  const LensConsentException(this.message);

  /// Human-readable message including the consent remedy.
  final String message;

  @override
  String toString() => 'LensConsentException: $message';
}
