/// The seam that reports what a capture actually IS, not just its bytes.
///
/// A screenshot is the only artifact in this toolkit that can be silently
/// wrong in a way no error reports: an app whose window is not on screen
/// keeps rendering nothing, so the engine hands back its last frame. Two
/// captures then look identical while the app has moved on — measured
/// 2026-11-26, after a tab switch the picture still showed the previous pane
/// while the semantic tree already read the new one.
///
/// A driver that can describe its capture implements this; the toolkit
/// merges the facts into the receipt. Additive by design: a driver without
/// the face keeps today's behaviour exactly.
abstract interface class CaptureProvenance {
  /// Facts about the most recent capture, when it had any.
  ///
  /// `null` means "nothing is known about this frame". Implementations clear
  /// it before every capture, so a fact can never describe a previous frame.
  Map<String, Object?>? get lastCaptureFacts;
}
