import 'package:flutter/foundation.dart';

/// Configurable energy policy for lens streams (ADR 0010).
///
/// Owner decision: MacBooks live on battery — the policy is a DEFAULT the
/// host can override per attach, never a hard gate. Only the
/// cost-proportionality law is absolute: one stream per window,
/// reference-counted consumers.
enum LensEnergyMode {
  /// Native resolution, up to 60 fps — a focused window the user actively
  /// watches.
  performance,

  /// 30 fps capped at 1440 px on the long edge — the default lens pane.
  balanced,

  /// 10 fps capped at 720 px — background panes and battery saver.
  saver,
}

/// Energy profile applied to a window stream at create/reconfigure time.
@immutable
class LensEnergy {
  /// Creates an energy profile; explicit values override the mode defaults.
  const LensEnergy({required this.mode, this.fps, this.maxSide});

  /// Restores from [toJson]; unknown modes fall back to `balanced`.
  factory LensEnergy.fromJson(Map<Object?, Object?> json) {
    final modeName = json['mode'] as String?;
    final resolved = LensEnergyMode.values.firstWhere(
      (m) => m.name == modeName,
      orElse: () => LensEnergyMode.balanced,
    );
    return LensEnergy(
      mode: resolved,
      fps: (json['fps'] as num?)?.toInt(),
      maxSide: (json['maxSide'] as num?)?.toDouble(),
    );
  }

  /// Named policy preset.
  final LensEnergyMode mode;

  /// Frame-rate ceiling. Null = the mode default (60/30/10).
  final int? fps;

  /// Cap on the long edge in pixels. Null = the mode default
  /// (native/1440/720); 0 means native.
  final double? maxSide;

  /// The fps actually applied (override or mode default).
  int get effectiveFps =>
      fps ??
      switch (mode) {
        LensEnergyMode.performance => 60,
        LensEnergyMode.balanced => 30,
        LensEnergyMode.saver => 10,
      };

  /// The long-edge cap actually applied (override, mode default, or null
  /// for native resolution).
  double? get effectiveMaxSide => maxSide == null
      ? switch (mode) {
          LensEnergyMode.performance => null,
          LensEnergyMode.balanced => 1440,
          LensEnergyMode.saver => 720,
        }
      : maxSide == 0
      ? null
      : maxSide;

  /// Wire form sent to the native side.
  Map<String, Object?> toJson() => {
    'mode': mode.name,
    'fps': fps,
    'maxSide': maxSide,
  };

  @override
  bool operator ==(Object other) =>
      other is LensEnergy &&
      other.mode == mode &&
      other.fps == fps &&
      other.maxSide == maxSide;

  @override
  int get hashCode => Object.hash(mode, fps, maxSide);

  @override
  String toString() =>
      'LensEnergy(${mode.name}, fps: $effectiveFps, '
      'maxSide: $effectiveMaxSide)';
}
