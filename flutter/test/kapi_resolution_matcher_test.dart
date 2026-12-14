import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/common/kapi_resolution_matcher.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';

void main() {
  group('ViewStyle fill (proportional cover) vs adaptive', () {
    test('fill scales by max(s1, s2) so 16:9 remote covers 16:10 viewport without black bars',
        () {
      final fill = ViewStyle(
        style: kRemoteViewStyleFill,
        width: 1440,
        height: 900,
        displayWidth: 1920,
        displayHeight: 1080,
      );
      // s1 = 1440/1920 = 0.75, s2 = 900/1080 = 0.8333... -> max = 900/1080
      expect(fill.scale, closeTo(900 / 1080, 1e-6));
      expect(fill.displayHeight * fill.scale, closeTo(900, 1e-4));
      expect(fill.displayWidth * fill.scale, greaterThan(1440));
    });

    test('fill matches adaptive identically when aspect ratios match', () {
      final adaptive = ViewStyle(
        style: kRemoteViewStyleAdaptive,
        width: 1280,
        height: 720,
        displayWidth: 3840,
        displayHeight: 2160,
      );
      final fill = ViewStyle(
        style: kRemoteViewStyleFill,
        width: 1280,
        height: 720,
        displayWidth: 3840,
        displayHeight: 2160,
      );
      expect(fill.scale, closeTo(adaptive.scale, 1e-6));
    });

    test('fill covers wide 16:9 viewport with taller 16:10 remote display', () {
      final fill = ViewStyle(
        style: kRemoteViewStyleFill,
        width: 1920,
        height: 1080,
        displayWidth: 2560,
        displayHeight: 1600,
      );
      // s1 = 1920/2560 = 0.75, s2 = 1080/1600 = 0.675 -> max = 0.75
      expect(fill.scale, closeTo(0.75, 1e-6));
      expect(fill.displayWidth * fill.scale, closeTo(1920, 1e-4));
      expect(fill.displayHeight * fill.scale, closeTo(1200, 1e-4));
    });
  });

  group('KapiResolutionMatcher.pickBestFit', () {
    test('MacBook Pro 16" (3456x2234 @2x) -> Windows 4K/2K selects crisp 2560x1600 (16:10)',
        () {
      const local = KapiLocalDisplayMetrics(
        physicalWidth: 3456,
        physicalHeight: 2234,
        devicePixelRatio: 2.0,
      );
      final remoteModes = [
        Resolution(3840, 2160),
        Resolution(2560, 1600),
        Resolution(2560, 1440),
        Resolution(1920, 1200),
        Resolution(1920, 1080),
        Resolution(1280, 800),
      ];
      final best = KapiResolutionMatcher.pickBestFit(
        local: local,
        candidates: remoteModes,
        isVirtualDisplay: false,
        peerIsMacOS: false,
        hostScale: 1.0,
      );
      expect(best, isNotNull);
      expect(best!.width, 2560);
      expect(best.height, 1600);
    });

    test('MacBook Pro 16" -> Windows 16:9-only monitor returns null (no distortion/tiny fallback)',
        () {
      const local = KapiLocalDisplayMetrics(
        physicalWidth: 3456,
        physicalHeight: 2234,
        devicePixelRatio: 2.0,
      );
      final remoteModes = [
        Resolution(3840, 2160),
        Resolution(2560, 1440),
        Resolution(1920, 1080),
        Resolution(1600, 900),
        Resolution(1280, 720),
        Resolution(800, 500), // below comfortable desktop minimum
      ];
      final best = KapiResolutionMatcher.pickBestFit(
        local: local,
        candidates: remoteModes,
        isVirtualDisplay: false,
        peerIsMacOS: false,
        hostScale: 1.0,
      );
      expect(best, isNull);
    });

    test('Windows 1080p -> macOS Retina external 16:9 selects HiDPI logical 1920x1080',
        () {
      const local = KapiLocalDisplayMetrics(
        physicalWidth: 1920,
        physicalHeight: 1080,
        devicePixelRatio: 1.0,
      );
      final macHiDpiLogicalModes = [
        Resolution(2560, 1440),
        Resolution(1920, 1080),
        Resolution(1600, 900),
        Resolution(1280, 720),
      ];
      final best = KapiResolutionMatcher.pickBestFit(
        local: local,
        candidates: macHiDpiLogicalModes,
        isVirtualDisplay: false,
        peerIsMacOS: true,
        hostScale: 2.0,
      );
      expect(best, isNotNull);
      expect(best!.width, 1920);
      expect(best.height, 1080);
    });

    test('MacBook -> same-model MacBook detects already matched via hostScale == 2.0',
        () {
      const local = KapiLocalDisplayMetrics(
        physicalWidth: 3456,
        physicalHeight: 2234,
        devicePixelRatio: 2.0,
      );
      final macModes = [
        Resolution(2056, 1329),
        Resolution(1728, 1117),
        Resolution(1496, 967),
      ];
      final best = KapiResolutionMatcher.pickBestFit(
        local: local,
        candidates: macModes,
        isVirtualDisplay: false,
        peerIsMacOS: true,
        hostScale: 2.0,
      );
      expect(best, isNotNull);
      expect(best!.width, 1728);
      expect(best.height, 1117);
      expect(
        KapiResolutionMatcher.isDisplayAlreadyAtResolution(
          displayWidth: 3456,
          displayHeight: 2234,
          hostScale: 2.0,
          target: best,
        ),
        isTrue,
      );
    });

    test('Virtual display computes exact even capped resolution matching local aspect ratio',
        () {
      const local5k = KapiLocalDisplayMetrics(
        physicalWidth: 5120,
        physicalHeight: 2880,
        devicePixelRatio: 2.0,
      );
      final best5k = KapiResolutionMatcher.pickBestFit(
        local: local5k,
        candidates: const [],
        isVirtualDisplay: true,
        peerIsMacOS: false,
        hostScale: 1.0,
      );
      expect(best5k, isNotNull);
      expect(best5k!.width, 3840);
      expect(best5k.height, 2160);
      expect(best5k.width.isEven, isTrue);
      expect(best5k.height.isEven, isTrue);

      const localNotch = KapiLocalDisplayMetrics(
        physicalWidth: 3456,
        physicalHeight: 2234,
        devicePixelRatio: 2.0,
      );
      final bestNotch = KapiResolutionMatcher.pickBestFit(
        local: localNotch,
        candidates: const [],
        isVirtualDisplay: true,
        peerIsMacOS: false,
        hostScale: 1.0,
      );
      expect(bestNotch, isNotNull);
      expect(bestNotch!.width, lessThanOrEqualTo(3840));
      expect(bestNotch.height, lessThanOrEqualTo(2160));
      expect(bestNotch.width.isEven, isTrue);
      expect(bestNotch.height.isEven, isTrue);
      expect(
        (bestNotch.width / bestNotch.height - 3456 / 2234).abs(),
        lessThan(0.01),
      );
    });

    test('detectLocalDisplay parses mainDisplayJson fallback cleanly', () {
      final metrics = KapiResolutionMatcher.detectLocalDisplay(
        null,
        mainDisplayJson: '{"w":2560,"h":1600,"scaleFactor":2.0}',
      );
      expect(metrics, isNotNull);
      expect(metrics!.physicalWidth, 2560);
      expect(metrics.physicalHeight, 1600);
      expect(metrics.logicalWidth, 1280);
      expect(metrics.logicalHeight, 800);
    });

    test('detectLocalDisplay invokes lazy mainDisplayJsonProvider when context is null',
        () {
      int calls = 0;
      final metrics = KapiResolutionMatcher.detectLocalDisplay(
        null,
        mainDisplayJsonProvider: () {
          calls++;
          return '{"w":1920,"h":1080,"scaleFactor":1.0}';
        },
      );
      expect(calls, 1);
      expect(metrics, isNotNull);
      expect(metrics!.physicalWidth, 1920);
      expect(metrics.physicalHeight, 1080);
    });

    testWidgets(
        'detectLocalDisplay skips mainDisplayJsonProvider when FlutterView display is available',
        (tester) async {
      int providerCalls = 0;
      KapiLocalDisplayMetrics? detected;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Builder(
            builder: (context) {
              detected = KapiResolutionMatcher.detectLocalDisplay(
                context,
                mainDisplayJsonProvider: () {
                  providerCalls++;
                  return '{"w":1920,"h":1080}';
                },
              );
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(detected, isNotNull);
      expect(detected!.isValid, isTrue);
      expect(providerCalls, 0);
    });
  });
}
