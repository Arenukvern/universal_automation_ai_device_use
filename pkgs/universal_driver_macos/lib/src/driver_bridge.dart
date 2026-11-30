import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:universal_automation_interface/universal_automation_interface.dart';

import 'accessibility_activation.dart';
import 'driver_bindings.dart';

/// Outcome of one bridge observation call: an error code plus the JSON
/// payload (empty when the code is non-zero).
typedef BridgeJsonResult = ({int code, String json});

/// Outcome of one bridge screenshot call.
typedef BridgeBytesResult = ({int code, Uint8List bytes});

/// CGEventFlags raw mask for the family's modifier names (shift
/// 0x020000, control 0x040000, alt/option 0x080000, meta/command
/// 0x100000); unknown names contribute 0.
int cgEventModifierMask(Iterable<String> modifiers) {
  var mask = 0;
  for (final modifier in modifiers) {
    mask |= switch (modifier) {
      'shift' => 0x020000,
      'control' => 0x040000,
      'alt' => 0x080000,
      'meta' => 0x100000,
      _ => 0,
    };
  }
  return mask;
}

/// The seam between [MacosDriver] and the native bridge.
///
/// Injectable so the driver's action logic is unit-testable without the
/// dylib (the `universal_driver_linux` FakeBus pattern); production code
/// uses [NativeAxDriverBridge].
abstract interface class AxDriverBridge {
  /// Bridge version string, e.g. `xs-ax-driver/1`.
  String version();

  /// Whether this process may read the accessibility tree. Never prompts.
  bool axTrusted();

  /// Raises the system Accessibility consent prompt when untrusted.
  bool requestTrust();

  /// Serializes the focused application's tree. See the Swift bridge for
  /// the error-code table.
  BridgeJsonResult snapshotJson({required int maxDepth, required int maxNodes});

  /// Serializes ANY application's tree by pid (7 = unknown pid).
  BridgeJsonResult snapshotAppJson({
    required int maxDepth,
    required int maxNodes,
    required int pid,
    int preferWebContent = 1,
  });

  /// Serializes the running regular applications as a JSON array.
  BridgeJsonResult appsJson();

  /// Serializes the frontmost application as a JSON object.
  BridgeJsonResult frontmostJson();

  /// Brings the application with [pid] to the front (7 unknown, 8 failed).
  int activateApp(int pid);

  /// Opens [url] in the default handler without activating it — the
  /// ADR 0064 no-focus navigate lowering (NSWorkspace, `activates:
  /// false`). True on success; false means the caller falls back to the
  /// portable shell path (`open -g`, which macOS 27.2 browsers ignore).
  bool openUrlBackground(Uri url);

  /// Launches (or activates) [bundleId]; returns its pid, negative on
  /// error (-7 unknown bundle id, -8 launch failed).
  int launchApp(String bundleId);

  /// Asks the application with [pid] to quit (7 unknown, 8 refused).
  int terminateApp(int pid);

  /// Hit-tests one element at top-left-origin screen coordinates.
  BridgeJsonResult elementAtPositionJson({
    required double x,
    required double y,
  });

  /// Performs AXPress on the cached element [handle].
  int press(int handle);

  /// Makes the cached element [handle] the focused control.
  int focus(int handle);

  /// Sets the cached element's value attribute (semantic write,
  /// ADR 0064). 0 ok · 5 unknown handle · 3 set refused.
  int setValue(int handle, String value);

  /// Performs the named advertised action on the cached element
  /// (ADR 0064). 0 ok · 5 unknown handle · 1 invalid · 3 refused.
  int performElementAction(int handle, String action);

  /// Types [text] into the focused control (single unicode CGEvent).
  int typeText(String text);

  /// Presses and releases one named key.
  int keyPress(String key);

  /// One scroll bundle in wheel lines (dy > 0 up, dx > 0 right).
  int scroll(double dx, double dy);

  /// Moves the pointer to top-left-origin screen coordinates; the native
  /// bridge posts a dragged event while a button is logically down.
  /// [modifiers] carries an active chord.
  int pointerMove({
    required double x,
    required double y,
    Iterable<String> modifiers = const [],
  });

  /// Presses or releases [button] (`left`/`right`/`middle`) at (x, y);
  /// [clickCount] feeds the host's multi-click recognition, [modifiers]
  /// holds the chord keys.
  int pointerButton({
    required double x,
    required double y,
    required String button,
    required bool down,
    int clickCount = 1,
    Iterable<String> modifiers = const [],
  });

  /// Presses (holds) one named key.
  int keyDown(String key);

  /// Releases one named key.
  int keyUp(String key);

  /// Types [text] into the process at [pid] without moving focus
  /// (ADR 0064 rung; fire-and-forget — the API reports nothing, so 0
  /// means posted, not delivered).
  int typeTextToPid(int pid, String text);

  /// Presses and releases one named key on the process at [pid].
  int keyPressToPid(int pid, String key);

  /// Presses (holds) one named key on the process at [pid].
  int keyDownToPid(int pid, String key);

  /// Releases one named key on the process at [pid].
  int keyUpToPid(int pid, String key);

  /// Moves the pointer to screen (x, y) on the process at [pid].
  int pointerMoveToPid(
    int pid, {
    required double x,
    required double y,
    Iterable<String> modifiers = const [],
  });

  /// Presses or releases [button] at screen (x, y) on the process at [pid].
  int pointerButtonToPid(
    int pid, {
    required double x,
    required double y,
    required String button,
    required bool down,
    int clickCount = 1,
    Iterable<String> modifiers = const [],
  });

  /// Scroll wheel lines on the process at [pid].
  int scrollToPid(int pid, {required double dx, required double dy});

  /// Drops cached element handles and scroll fractions.
  void releaseAll();

  /// One PNG frame of [displayId] (0 = main display); `maxPx` caps the
  /// long side (0/null = raw). Code 10 = Screen Recording consent.
  BridgeBytesResult screenshotPng({int displayId = 0, int maxPx = 0});

  /// One PNG frame of a single window. Code 10 = Screen Recording
  /// consent, 2 = unknown window.
  BridgeBytesResult screenshotWindowPng({required int windowId, int maxPx = 0});

  /// The on-screen windows owned by [pid] (0 = every regular app) as a
  /// JSON array.
  BridgeJsonResult windowsJson({int pid = 0});
}

/// Optional extension so custom bridges retain the original window-list ABI.
// A nominal capability permits custom bridges without adding required members
// to the original interface or coupling callers to a native top-level function.
// ignore: one_member_abstracts
abstract interface class AllWindowListingBridge {
  /// Lists normal-layer windows without requiring that they be on screen.
  BridgeJsonResult allWindowsJson({int pid = 0});
}

/// Optional extension for the background assistive kick (ADR 0012). Older
/// bridges simply lack it and the driver refuses by name — no focus steal.
// ignore: one_member_abstracts
abstract interface class AccessibilityKickBridge {
  /// Asks one app to expose its accessibility tree without activating it.
  /// 0 ok · non-zero is the native attribute-refusal code.
  BridgeJsonResult requestAccessibilityJson(int pid);
}

/// Optional extension so custom bridges retain the original capture ABI.
///
/// The JPEG path is a NEW native verb, not a re-encoding of the PNG
/// bytes: a bridge that predates it simply does not implement this
/// capability, and the driver refuses the lossy request loudly instead
/// of shipping PNG bytes under a JPEG contract.
abstract interface class EncodedCaptureBridge {
  /// One JPEG frame of [displayId] (0 = main display); [maxPx] caps the
  /// long side (0 = raw), [quality] is the 1..100 scale (0 = the tier
  /// default). Code 10 = Screen Recording consent.
  BridgeBytesResult screenshotJpeg({
    int displayId = 0,
    int maxPx = 0,
    int quality = 0,
  });

  /// One JPEG frame of a single window. Code 10 = Screen Recording
  /// consent, 2 = unknown window.
  BridgeBytesResult screenshotWindowJpeg({
    required int windowId,
    int maxPx = 0,
    int quality = 0,
  });
}

/// Optional extension so custom bridges retain the original consent ABI.
///
/// The Screen Recording grant is a SECOND TCC dialog, separate from
/// Accessibility: a bridge that cannot ask for it says so rather than
/// pretending the grant is absent.
abstract interface class ScreenCaptureConsentBridge {
  /// Whether the Screen Recording grant is currently held (never
  /// prompts).
  bool screenCaptureTrusted();

  /// Raises the system Screen Recording consent prompt; returns the
  /// resulting status.
  bool requestScreenCapture();
}

/// Native implementation of the driver and its optional capabilities.
final class NativeAxDriverBridge
    implements
        AxDriverBridge,
        AllWindowListingBridge,
        AccessibilityKickBridge,
        EncodedCaptureBridge,
        ScreenCaptureConsentBridge {
  @override
  String version() {
    final pointer = axdrvVersion();
    return pointer.toDartString();
  }

  @override
  bool axTrusted() => axdrvAxTrusted();

  @override
  bool requestTrust() => axdrvRequestTrust();

  @override
  BridgeJsonResult requestAccessibilityJson(int pid) {
    try {
      return (code: 0, json: jsonEncode(requestAppAccessibility(pid)));
    } on ProtocolException catch (error) {
      return (code: error.code ?? 1, json: '');
    }
  }

  @override
  bool screenCaptureTrusted() => axdrvScreenCaptureTrusted();

  @override
  bool requestScreenCapture() => axdrvRequestScreenCapture();

  @override
  BridgeJsonResult snapshotJson({
    required int maxDepth,
    required int maxNodes,
  }) {
    final out = calloc<Pointer<Utf8>>();
    try {
      final code = axdrvSnapshotJson(maxDepth, maxNodes, out);
      final json = code == 0 ? copyAndFreeCString(out.value) : '';
      return (code: code, json: json);
    } finally {
      calloc.free(out);
    }
  }

  @override
  BridgeJsonResult elementAtPositionJson({
    required double x,
    required double y,
  }) {
    final out = calloc<Pointer<Utf8>>();
    try {
      final code = axdrvElementAtPositionJson(x, y, out);
      final json = code == 0 ? copyAndFreeCString(out.value) : '';
      return (code: code, json: json);
    } finally {
      calloc.free(out);
    }
  }

  @override
  BridgeJsonResult snapshotAppJson({
    required int maxDepth,
    required int maxNodes,
    required int pid,
    int preferWebContent = 1,
  }) {
    final out = calloc<Pointer<Utf8>>();
    try {
      final code = axdrvSnapshotAppJson(maxDepth, maxNodes, pid, preferWebContent, out);
      final json = code == 0 ? copyAndFreeCString(out.value) : '';
      return (code: code, json: json);
    } finally {
      calloc.free(out);
    }
  }

  @override
  BridgeJsonResult appsJson() {
    final out = calloc<Pointer<Utf8>>();
    try {
      final code = axdrvAppsJson(out);
      final json = code == 0 ? copyAndFreeCString(out.value) : '';
      return (code: code, json: json);
    } finally {
      calloc.free(out);
    }
  }

  @override
  BridgeJsonResult frontmostJson() {
    final out = calloc<Pointer<Utf8>>();
    try {
      final code = axdrvFrontmostJson(out);
      final json = code == 0 ? copyAndFreeCString(out.value) : '';
      return (code: code, json: json);
    } finally {
      calloc.free(out);
    }
  }

  @override
  int activateApp(int pid) => axdrvActivateApp(pid);

  @override
  int launchApp(String bundleId) {
    final pointer = bundleId.toNativeUtf8();
    try {
      return axdrvLaunchApp(pointer);
    } finally {
      calloc.free(pointer);
    }
  }

  @override
  int terminateApp(int pid) => axdrvTerminateApp(pid);

  @override
  bool openUrlBackground(Uri url) {
    if (url.scheme != 'http' && url.scheme != 'https') return false;
    final pointer = url.toString().toNativeUtf8();
    try {
      return axdrvOpenUrlBackground(pointer) == 0;
    } on Object {
      // An older native bundle without the symbol: the caller falls
      // back to the portable shell path.
      return false;
    } finally {
      calloc.free(pointer);
    }
  }

  @override
  int press(int handle) => axdrvPress(handle);

  @override
  int focus(int handle) => axdrvFocus(handle);

  @override
  int setValue(int handle, String value) {
    final pointer = value.toNativeUtf8();
    try {
      return axdrvSetValue(handle, pointer);
    } finally {
      calloc.free(pointer);
    }
  }

  @override
  int performElementAction(int handle, String action) {
    final pointer = action.toNativeUtf8();
    try {
      return axdrvElementAction(handle, pointer);
    } finally {
      calloc.free(pointer);
    }
  }

  @override
  int typeText(String text) {
    final pointer = text.toNativeUtf8();
    try {
      return axdrvTypeText(pointer);
    } finally {
      calloc.free(pointer);
    }
  }

  @override
  int keyPress(String key) {
    final pointer = key.toNativeUtf8();
    try {
      return axdrvKeyPress(pointer);
    } finally {
      calloc.free(pointer);
    }
  }

  @override
  int scroll(double dx, double dy) => axdrvScroll(dx, dy);

  @override
  int pointerMove({
    required double x,
    required double y,
    Iterable<String> modifiers = const [],
  }) => axdrvPointerMove(x, y, cgEventModifierMask(modifiers));

  @override
  int pointerButton({
    required double x,
    required double y,
    required String button,
    required bool down,
    int clickCount = 1,
    Iterable<String> modifiers = const [],
  }) {
    final pointer = button.toNativeUtf8();
    try {
      return axdrvPointerButton(
        x,
        y,
        pointer,
        down,
        clickCount,
        cgEventModifierMask(modifiers),
      );
    } finally {
      calloc.free(pointer);
    }
  }

  @override
  int keyDown(String key) {
    final pointer = key.toNativeUtf8();
    try {
      return axdrvKeyDown(pointer);
    } finally {
      calloc.free(pointer);
    }
  }

  @override
  int typeTextToPid(int pid, String text) {
    final pointer = text.toNativeUtf8();
    try {
      return axdrvTypeTextPid(pid, pointer);
    } finally {
      calloc.free(pointer);
    }
  }

  @override
  int keyPressToPid(int pid, String key) {
    final pointer = key.toNativeUtf8();
    try {
      return axdrvKeyPressPid(pid, pointer);
    } finally {
      calloc.free(pointer);
    }
  }

  @override
  int keyDownToPid(int pid, String key) {
    final pointer = key.toNativeUtf8();
    try {
      return axdrvKeyDownPid(pid, pointer);
    } finally {
      calloc.free(pointer);
    }
  }

  @override
  int keyUpToPid(int pid, String key) {
    final pointer = key.toNativeUtf8();
    try {
      return axdrvKeyUpPid(pid, pointer);
    } finally {
      calloc.free(pointer);
    }
  }

  @override
  int pointerMoveToPid(
    int pid, {
    required double x,
    required double y,
    Iterable<String> modifiers = const [],
  }) => axdrvPointerMovePid(pid, x, y, cgEventModifierMask(modifiers));

  @override
  int pointerButtonToPid(
    int pid, {
    required double x,
    required double y,
    required String button,
    required bool down,
    int clickCount = 1,
    Iterable<String> modifiers = const [],
  }) {
    final pointer = button.toNativeUtf8();
    try {
      return axdrvPointerButtonPid(
        pid,
        x,
        y,
        pointer,
        down,
        clickCount,
        cgEventModifierMask(modifiers),
      );
    } finally {
      calloc.free(pointer);
    }
  }

  @override
  int scrollToPid(int pid, {required double dx, required double dy}) =>
      axdrvScrollPid(pid, dx, dy);

  @override
  int keyUp(String key) {
    final pointer = key.toNativeUtf8();
    try {
      return axdrvKeyUp(pointer);
    } finally {
      calloc.free(pointer);
    }
  }

  @override
  void releaseAll() => axdrvReleaseAll();

  @override
  BridgeBytesResult screenshotPng({int displayId = 0, int maxPx = 0}) =>
      _captureBytes(
        (outData, outLen) =>
            axdrvScreenshotPng(displayId, maxPx, outData, outLen),
      );

  @override
  BridgeBytesResult screenshotWindowPng({
    required int windowId,
    int maxPx = 0,
  }) => _captureBytes(
    (outData, outLen) =>
        axdrvScreenshotWindowPng(windowId, maxPx, outData, outLen),
  );

  @override
  BridgeBytesResult screenshotJpeg({
    int displayId = 0,
    int maxPx = 0,
    int quality = 0,
  }) => _captureBytes(
    (outData, outLen) =>
        axdrvScreenshotJpeg(displayId, maxPx, quality, outData, outLen),
  );

  @override
  BridgeBytesResult screenshotWindowJpeg({
    required int windowId,
    int maxPx = 0,
    int quality = 0,
  }) => _captureBytes(
    (outData, outLen) =>
        axdrvScreenshotWindowJpeg(windowId, maxPx, quality, outData, outLen),
  );

  @override
  BridgeJsonResult windowsJson({int pid = 0}) {
    final out = calloc<Pointer<Utf8>>();
    try {
      final code = axdrvWindowsJson(pid, out);
      final json = code == 0 ? copyAndFreeCString(out.value) : '';
      return (code: code, json: json);
    } finally {
      calloc.free(out);
    }
  }

  @override
  BridgeJsonResult allWindowsJson({int pid = 0}) {
    final out = calloc<Pointer<Utf8>>();
    try {
      final code = axdrvAllWindowsJson(pid, out);
      final json = code == 0 ? copyAndFreeCString(out.value) : '';
      return (code: code, json: json);
    } finally {
      calloc.free(out);
    }
  }

  BridgeBytesResult _captureBytes(
    int Function(Pointer<Pointer<Uint8>>, Pointer<IntPtr>) call,
  ) {
    final outData = calloc<Pointer<Uint8>>();
    final outLen = calloc<IntPtr>();
    try {
      final code = call(outData, outLen);
      final bytes = code == 0
          ? copyAndFreeBytes(outData.value, outLen.value)
          : Uint8List(0);
      return (code: code, bytes: bytes);
    } finally {
      calloc
        ..free(outData)
        ..free(outLen);
    }
  }
}
