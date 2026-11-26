/// The seam that hands an action's own result back to its caller.
///
/// `AutomationDriver.perform` returns `void`: an action's receipt has always
/// been "it happened". That is right for a click and wrong for `invoke` — an
/// app tool exists to ANSWER (a shell state projection, a document, a
/// refusal's details), and dropping the answer makes the tier write-only: a
/// caller could verify that something happened but could never read what.
///
/// A driver that can answer implements this; the toolkit reads it after the
/// action. Additive by design: no existing implementation changes, and a
/// driver without the face keeps today's behaviour exactly.
abstract interface class ToolResultSource {
  /// The result of the most recent action, when that action had one.
  ///
  /// `null` means "this action carried no result" — a click, a scroll, or an
  /// `invoke` the app answered with nothing. Implementations clear it before
  /// every action, so a stale answer can never be mistaken for the current
  /// one.
  Map<String, Object?>? get lastToolResult;
}
