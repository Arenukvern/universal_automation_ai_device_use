import 'dart:async';

import 'package:flutter/services.dart';

import 'lens_energy_policy.dart';
import 'lens_models.dart';

/// Dart face of the macOS lens plugin (ADR 0010).
///
/// The controller never sees frame bytes: [attach] returns a textureId the
/// host renders with a `Texture` widget; [burst] is the on-demand byte
/// plane (one-shot PNG for evidence thumbnails).
class LensController {
  /// Creates a controller bound to the plugin's method channel.
  LensController({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('universal_automation_lens') {
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  final MethodChannel _channel;

  final _windowGone = StreamController<int>.broadcast();
  final _status = StreamController<String>.broadcast();

  /// A watched window stopped sharing (closed, hidden, or capture denied
  /// mid-flight). Emits the windowId.
  Stream<int> get onWindowGone => _windowGone.stream;

  /// Unstructured plugin status lines (for debugging receipts).
  Stream<String> get onStatus => _status.stream;

  Future<Object?> _handleNativeCall(MethodCall call) async {
    switch (call.method) {
      case 'windowGone':
        final windowId =
            (call.arguments as Map<Object?, Object?>?)?['windowId'];
        if (windowId is num) _windowGone.add(windowId.toInt());
        return null;
      default:
        _status.add('${call.method}: ${call.arguments}');
        return null;
    }
  }

  /// Screen-recording consent state of the HOST app (cheap, no prompt).
  Future<bool> consentPreflight() async =>
      await _channel.invokeMethod<bool>('consentPreflight') ?? false;

  /// Explicitly triggers the system consent dialog. Never call implicitly.
  Future<bool> consentRequest() async =>
      await _channel.invokeMethod<bool>('consentRequest') ?? false;

  /// Layer-0 windows via CG metadata (works without consent for
  /// ids/bounds; titles need consent).
  Future<List<LensWindowInfo>> listWindows() async {
    final raw = await _channel.invokeMethod<Object?>('listWindows');
    final list = raw as List<Object?>? ?? const [];
    return [
      for (final item in list)
        if (item is Map) LensWindowInfo.fromJson(item.cast<Object?, Object?>()),
    ];
  }

  /// Attach to a window. One SCK stream per windowId in-process, shared by
  /// refcount (N lens widgets → one textureId).
  Future<LensAttachment> attach(
    int windowId, {
    LensEnergy energy = const LensEnergy(mode: LensEnergyMode.balanced),
  }) async {
    try {
      final raw = await _channel.invokeMethod<Object?>('attach', {
        'windowId': windowId,
        'energy': energy.toJson(),
      });
      return LensAttachment.fromJson((raw! as Map).cast<Object?, Object?>());
    } on PlatformException catch (e) {
      if (e.code == 'screenRecordingDenied') {
        throw LensConsentException(
          '${e.message ?? 'screen recording consent missing'} '
                  '${e.details ?? ''}'
              .trim(),
        );
      }
      rethrow;
    }
  }

  /// Reconfigure the energy policy mid-flight (fps/resolution switch).
  /// Returns null when nothing is attached to [windowId].
  Future<LensAttachment?> setEnergy(int windowId, LensEnergy energy) async {
    final raw = await _channel.invokeMethod<Object?>('setEnergy', {
      'windowId': windowId,
      'energy': energy.toJson(),
    });
    if (raw == null) return null;
    return LensAttachment.fromJson((raw as Map).cast<Object?, Object?>());
  }

  /// Drop one consumer reference. The last consumer stops the stream and
  /// unregisters the texture (no consumer → no stream — the absolute law).
  Future<int> detach(int windowId) async =>
      await _channel.invokeMethod<int>('detach', {'windowId': windowId}) ?? 0;

  /// On-demand byte plane: one full-resolution frame → PNG bytes, capped
  /// at [maxPx] on the long edge. The ONLY path that encodes pixels.
  Future<Uint8List?> burst(int windowId, {int maxPx = 1280}) => _channel
      .invokeMethod<Uint8List>('burst', {'windowId': windowId, 'maxPx': maxPx});

  /// Closes the controller's streams (streams stop delivering; attached
  /// windows stay attached until their LensViews detach).
  void dispose() {
    _windowGone.close();
    _status.close();
  }
}
