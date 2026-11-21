/// The lens — a native Flutter view of ANY surface agents act on (ADR 0010).
///
/// Texture plane: ScreenCaptureKit window streams register as Flutter
/// external textures (IOSurface-backed CVPixelBuffers wrapped by the
/// engine's Metal renderer) — zero Dart allocations per frame.
/// Event plane: tiny presence structs, fed by the host.
/// Byte plane: `LensController.burst` only — one-shot PNG evidence.
library;

export 'src/lens_controller.dart';
export 'src/lens_energy_policy.dart';
export 'src/lens_models.dart';
export 'src/lens_view.dart';
