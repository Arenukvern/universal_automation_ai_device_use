import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

/// Exit status when `serve --http` stops because physical footprint crossed
/// the cap. `EX_TEMPFAIL` (75): a supervisor may start a fresh process.
const exitFootprintCap = 75;

/// Default cap for [httpFootprintCapBytes]. Activity Monitor's memory
/// column is this same physical footprint, including swapped pages.
const defaultHttpFootprintCapBytes = 256 * 1024 * 1024;

/// A sample from [watchHttpFootprint] that is over the cap.
class FootprintCapExceeded implements Exception {
  /// Creates the exception.
  FootprintCapExceeded(this.footprintBytes, this.capBytes);

  /// Physical footprint of this process, in bytes.
  final int footprintBytes;

  /// The cap that [footprintBytes] crossed.
  final int capBytes;
}

/// Cap from `UA_HTTP_FOOTPRINT_CAP_MB`. Unset is 256 MiB. `0` disables
/// the watch. A non-integer or a negative value falls back to the default.
int httpFootprintCapBytes([Map<String, String>? environment]) {
  final raw = (environment ?? Platform.environment)['UA_HTTP_FOOTPRINT_CAP_MB'];
  if (raw == null || raw.isEmpty) return defaultHttpFootprintCapBytes;
  final mb = int.tryParse(raw);
  if (mb == null || mb < 0) return defaultHttpFootprintCapBytes;
  return mb * 1024 * 1024;
}

/// Waits until [readFootprintBytes] returns a value above [capBytes].
///
/// A cap of `0` waits forever, which is the historical `serve --http`
/// behavior. [wait] is the sleep between samples; tests pass a function
/// that returns immediately.
Future<void> watchHttpFootprint({
  required int capBytes,
  required int Function() readFootprintBytes,
  Duration interval = const Duration(seconds: 60),
  Future<void> Function(Duration duration) wait = Future<void>.delayed,
}) async {
  if (capBytes <= 0) {
    await Completer<void>().future;
    return;
  }
  while (true) {
    await wait(interval);
    final bytes = readFootprintBytes();
    if (bytes > capBytes) {
      throw FootprintCapExceeded(bytes, capBytes);
    }
  }
}

/// This process's physical footprint (`task_vm_info.phys_footprint`).
///
/// The SDK's `proc_taskinfo` has no footprint field. Activity Monitor
/// reads this Mach task field. Non-macOS returns 0 so a cap cannot trip.
int physicalFootprintBytes() {
  if (!Platform.isMacOS) return 0;
  final lib = DynamicLibrary.open('/usr/lib/libSystem.B.dylib');
  final taskInfo = lib.lookupFunction<
    Int32 Function(Uint32, Int32, Pointer<Uint8>, Pointer<Uint32>),
    int Function(int, int, Pointer<Uint8>, Pointer<Uint32>)
  >('task_info');
  final calloc = lib.lookupFunction<
    Pointer<Uint8> Function(IntPtr, IntPtr),
    Pointer<Uint8> Function(int, int)
  >('calloc');
  final free = lib.lookupFunction<
    Void Function(Pointer<Uint8>),
    void Function(Pointer<Uint8>)
  >('free');
  final self = lib.lookup<Uint32>('mach_task_self_').value;
  const countValue = 93;
  final info = calloc(countValue * 4, 1);
  final count = calloc(4, 1).cast<Uint32>();
  try {
    count.value = countValue;
    final kr = taskInfo(self, 22, info, count);
    if (kr != 0) {
      throw StateError('task_info(TASK_VM_INFO) failed: $kr');
    }
    final data = ByteData.sublistView(info.asTypedList(countValue * 4));
    return data.getUint64(144, Endian.host);
  } finally {
    free(info);
    free(count.cast<Uint8>());
  }
}

/// Absolute path of the `universal-automation` binary a LaunchAgent should
/// exec. A `dart` test process is not that binary, so the installed shim
/// wins when the resolved executable is the Dart VM.
String httpAgentExecutable() {
  final resolved = Platform.resolvedExecutable;
  final name = resolved.split(Platform.pathSeparator).last;
  if (name == 'universal-automation' || name == 'universal_automation') {
    return resolved;
  }
  final home = Platform.environment['HOME'];
  if (home != null) {
    final installed = File('$home/.local/bin/universal-automation');
    if (installed.existsSync()) return installed.path;
  }
  return resolved;
}

/// Test override for [writeHttpLaunchAgent]'s directory. Production leaves
/// this null so the CLI writes under `~/Library/LaunchAgents`.
Directory? debugHttpAgentDirectory;

/// Writes a user LaunchAgent plist for `serve --os --http [port]`.
///
/// Does not call `launchctl`. [directory] defaults to
/// [debugHttpAgentDirectory], then `UA_HTTP_AGENT_DIR`, then
/// `~/Library/LaunchAgents`.
File writeHttpLaunchAgent({
  required int port,
  String? executable,
  Directory? directory,
}) {
  if (port <= 0 || port > 65535) {
    throw ArgumentError.value(port, 'port', 'needs a fixed TCP port');
  }
  final dir = directory ??
      debugHttpAgentDirectory ??
      Directory(
        Platform.environment['UA_HTTP_AGENT_DIR'] ??
            '${Platform.environment['HOME']}/Library/LaunchAgents',
      );
  dir.createSync(recursive: true);
  final exe = executable ?? httpAgentExecutable();
  final label = 'com.xsoulspace.universal-automation.http.$port';
  final file = File('${dir.path}/$label.plist');
  file.writeAsStringSync(_plist(
    label: label,
    executable: exe,
    port: port,
  ));
  return file;
}

String _plist({
  required String label,
  required String executable,
  required int port,
}) {
  String xml(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
  return '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>${xml(label)}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${xml(executable)}</string>
        <string>serve</string>
        <string>--os</string>
        <string>--http</string>
        <string>$port</string>
    </array>
    <key>KeepAlive</key><true/>
    <key>ThrottleInterval</key><integer>10</integer>
    <key>RunAtLoad</key><true/>
</dict>
</plist>
''';
}
