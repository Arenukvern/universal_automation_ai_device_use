import 'package:universal_automation_interface/universal_automation_interface.dart';
import 'package:universal_driver_intents/universal_driver_intents.dart';

Future<void> main() async {
  final driver = IntentsDriver();
  final actions = await driver.actions();
  print('LIVE_CATALOG_COUNT=${actions.length}');
  print('FIRST_5=${actions.take(5).map((a) => a.name).join(' | ')}');
  try {
    await driver.perform(const InvokeAction('__uatk_no_such_shortcut__'));
    print('MISSING_RUN=no_error');
  } on Object catch (e) {
    print('MISSING_RUN=${e.runtimeType}: ${e.toString().split('\n').first}');
  }
  final bridge = IntentsCatalogBridge();
  final descriptors = bridge.project(actions.take(2).toList());
  print('BRIDGE_QUALIFIED=${descriptors.map((d) => d.qualifiedName).join(' | ')}');
}
