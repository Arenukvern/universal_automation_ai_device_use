import 'package:intentcall_core/intentcall_core.dart';
import 'package:meta/meta.dart';
import 'package:universal_automation_interface/universal_automation_interface.dart';

/// The intentcall composition bridge (ADR 0011): projects the OS-intents
/// catalog (Shortcuts actions as [SurfaceActionDescriptor]s) into
/// intentcall's [AgentIntentDescriptor]s — the declarer/projector side
/// consumes these; UA stays the executor.
///
/// Shortcut names are human strings with spaces ("High Power"); intent
/// names must be bare identifiers, so the projection slugifies and
/// carries the REAL name forward twice: in the description and in the
/// automation hint's `locator['name']` (intentcall's custom-hint rule),
/// so a published intent still routes to the exact `shortcuts run`
/// argument.
final class IntentsCatalogBridge {
  /// Creates a bridge projecting into [namespace].
  const IntentsCatalogBridge({this.namespace = 'shortcuts'});

  /// The intentcall namespace for the OS-intents tier.
  final String namespace;

  /// Projects one surface-action catalog into intent descriptors.
  List<AgentIntentDescriptor> project(List<SurfaceActionDescriptor> actions) =>
      [
        for (final action in actions)
          AgentIntentDescriptor(
            namespace: namespace,
            name: slugify(action.name),
            description: action.description.isEmpty
                ? action.name
                : '${action.name} — ${action.description}',
            kind: AgentIntentKind.tool,
            inputSchema: _schemaFor(action),
            automation: IntentAutomationHint(
              driver: 'osIntents',
              action: IntentAutomationAction.custom,
              locator: {'name': action.name},
            ),
          ),
      ];

  /// The shortcuts input contract: optional free-form text on stdin.
  Map<String, Object?> _schemaFor(SurfaceActionDescriptor action) {
    final declared = action.inputSchema;
    if (declared != null) return declared;
    return <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'input': <String, Object?>{
          'type': 'string',
          'description': 'Optional stdin text the shortcut consumes.',
        },
      },
    };
  }

  /// Lowercase, ASCII-alphanumeric + underscore identifier. Shortcut
  /// names that collapse to the same slug are a real collision (the
  /// registry would reject the duplicate) — surfaced by the caller.
  @visibleForTesting
  static String slugify(String name) => name
      .trim()
      .toLowerCase()
      .replaceAll(RegExp('[^a-z0-9]+'), '_')
      .replaceAll(RegExp(r'^_+|_+$'), '');
}
