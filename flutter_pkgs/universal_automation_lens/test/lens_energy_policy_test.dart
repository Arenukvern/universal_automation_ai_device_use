import 'package:flutter_test/flutter_test.dart';
import 'package:universal_automation_lens/universal_automation_lens.dart';

void main() {
  group('LensEnergy defaults', () {
    test('performance: 60 fps, native resolution', () {
      const energy = LensEnergy(mode: LensEnergyMode.performance);
      expect(energy.effectiveFps, 60);
      expect(energy.effectiveMaxSide, isNull);
    });

    test('balanced: 30 fps, 1440 px cap', () {
      const energy = LensEnergy(mode: LensEnergyMode.balanced);
      expect(energy.effectiveFps, 30);
      expect(energy.effectiveMaxSide, 1440);
    });

    test('saver: 10 fps, 720 px cap', () {
      const energy = LensEnergy(mode: LensEnergyMode.saver);
      expect(energy.effectiveFps, 10);
      expect(energy.effectiveMaxSide, 720);
    });

    test('explicit overrides win; maxSide 0 means native', () {
      const energy = LensEnergy(mode: LensEnergyMode.saver, fps: 4, maxSide: 0);
      expect(energy.effectiveFps, 4);
      expect(energy.effectiveMaxSide, isNull);
    });
  });

  group('LensEnergy JSON round trip', () {
    test('preserves mode and overrides', () {
      const energy = LensEnergy(
        mode: LensEnergyMode.saver,
        fps: 5,
        maxSide: 960,
      );
      final restored = LensEnergy.fromJson(
        energy.toJson().cast<Object?, Object?>(),
      );
      expect(restored, energy);
    });

    test('falls back to balanced on unknown mode', () {
      final restored = LensEnergy.fromJson(const {'mode': 'turbo'});
      expect(restored.mode, LensEnergyMode.balanced);
    });

    test('no overrides → mode defaults on restore', () {
      final restored = LensEnergy.fromJson(
        const LensEnergy(mode: LensEnergyMode.performance)
            .toJson()
            .cast<Object?, Object?>(),
      );
      expect(restored.effectiveFps, 60);
      expect(restored.effectiveMaxSide, isNull);
    });
  });

  group('LensWindowInfo / LensAttachment decode', () {
    test('window info decodes CG metadata shape', () {
      final info = LensWindowInfo.fromJson(const {
        'windowId': 42,
        'appName': 'Safari',
        'title': 'pub.dev — Admin',
        'x': 10,
        'y': 20,
        'width': 1440.5,
        'height': 900,
      });
      expect(info.windowId, 42);
      expect(info.appName, 'Safari');
      expect(info.width, 1440.5);
    });

    test('attachment decodes and tolerates missing dims', () {
      final attachment = LensAttachment.fromJson(const {
        'textureId': 7,
        'width': 1440,
        'height': 900,
        'fps': 30,
        'refCount': 2,
      });
      expect(attachment.textureId, 7);
      expect(attachment.refCount, 2);
      final bare = LensAttachment.fromJson(const {'textureId': 1});
      expect(bare.width, 16);
      expect(bare.height, 9);
      expect(bare.fps, 0);
    });
  });
}
