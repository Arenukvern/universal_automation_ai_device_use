import 'package:collection/collection.dart';
import 'package:material_ui/material_ui.dart';
import 'package:universal_automation_lens/universal_automation_lens.dart';

/// Standalone lens bench: pick a window, attach, watch it live.
/// The purpose is also the plugin's Swift compile gate (`flutter build macos`).
void main() => runApp(const _LensBenchApp());

class _LensBenchApp extends StatelessWidget {
  const _LensBenchApp();

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Lens bench',
      theme: ThemeData.dark(useMaterial3: true),
      home: const _PickerPage(),
    );
  }
}

class _PickerPage extends StatefulWidget {
  const _PickerPage();

  @override
  State<_PickerPage> createState() => _PickerPageState();
}

class _PickerPageState extends State<_PickerPage> {
  final controller = LensController();
  List<LensWindowInfo> windows = [];
  LensEnergyMode mode = LensEnergyMode.balanced;
  bool consent = false;
  int? attached;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    consent = await controller.consentPreflight();
    windows = consent ? await controller.listWindows() : [];
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final attachedWindow =
        attached == null ? null : windows.firstWhereOrNull((w) => w.windowId == attached);
    return Scaffold(
      appBar: AppBar(
        title: Text(
          'Lens bench${consent ? '' : ' — screen recording consent missing'}',
        ),
        actions: [
          IconButton(
            tooltip: 'Request consent (explicit only)',
            onPressed: consent
                ? null
                : () async {
                    await controller.consentRequest();
                    await _refresh();
                  },
            icon: const Icon(Icons.visibility_outlined),
          ),
          IconButton(
            tooltip: 'Refresh windows',
            onPressed: _refresh,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Column(
        children: [
          SegmentedButton<LensEnergyMode>(
            segments: const [
              ButtonSegment(value: LensEnergyMode.performance, label: Text('performance')),
              ButtonSegment(value: LensEnergyMode.balanced, label: Text('balanced')),
              ButtonSegment(value: LensEnergyMode.saver, label: Text('saver')),
            ],
            selected: {mode},
            onSelectionChanged: (modes) => setState(() => mode = modes.first),
          ),
          Expanded(
            child: attached == null
                ? ListView(
                    children: [
                      for (final window in windows)
                        ListTile(
                          leading: const Icon(Icons.crop_free),
                          title: Text(window.title.isEmpty
                              ? window.appName
                              : '${window.appName} — ${window.title}'),
                          subtitle: Text('windowId: ${window.windowId}'),
                          onTap: () => setState(() => attached = window.windowId),
                        ),
                      if (windows.isEmpty)
                        const Padding(
                          padding: EdgeInsets.all(16),
                          child: Text(
                            'No layer-0 windows listed. Grant consent above, '
                            'then refresh.',
                          ),
                        ),
                    ],
                  )
                : Column(
                    children: [
                      Expanded(
                        child: LensView(
                          controller: controller,
                          windowId: attached!,
                          energy: LensEnergy(mode: mode),
                          onStatus: (status) => debugPrint('lens status: $status'),
                        ),
                      ),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Padding(
                            padding: const EdgeInsets.all(8),
                            child: Text(
                              attachedWindow == null ? 'window $attached' : attachedWindow.appName,
                            ),
                          ),
                          TextButton(
                            onPressed: () => setState(() => attached = null),
                            child: const Text('Detach'),
                          ),
                        ],
                      ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}
