import 'package:universal_driver_macos/universal_driver_macos.dart';

/// What an activation cost, measured — a focus steal is the one action in
/// this toolkit with a price the user pays in attention, so the receipt
/// carries the price instead of only the fact.
///
/// A separate type (not a bare record) because the driver exposes it and the
/// toolkit reads it across a package boundary.
final class ActivationReceipt {
  const ActivationReceipt({required this.pid, required this.afterMs});

  /// The application that became frontmost.
  final int pid;

  /// How long the activation took, in milliseconds.
  final int afterMs;

  /// The receipt as a JSON-safe map (for tool payloads).
  Map<String, Object?> toJson() => {'pid': pid, 'afterMs': afterMs};

  @override
  String toString() => 'ActivationReceipt(pid: $pid, afterMs: $afterMs)';
}
