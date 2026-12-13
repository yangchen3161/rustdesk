import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';

void main() {
  group('Desktop high-DPI adaptive view & scroll defaults', () {
    test('adaptive view style fits 4K remote desktop inside 1280x800 window',
        () {
      final viewStyle = ViewStyle(
        style: kRemoteViewStyleAdaptive,
        width: 1280,
        height: 800,
        displayWidth: 3840,
        displayHeight: 2160,
      );

      expect(viewStyle.scale, closeTo(1280 / 3840, 1e-6));
      expect(viewStyle.displayWidth * viewStyle.scale, lessThanOrEqualTo(1280.01));
      expect(viewStyle.displayHeight * viewStyle.scale, lessThanOrEqualTo(800.01));
    });

    test('adaptive view style fits Retina Mac display inside smaller window',
        () {
      final viewStyle = ViewStyle(
        style: kRemoteViewStyleAdaptive,
        width: 1200,
        height: 750,
        displayWidth: 3456,
        displayHeight: 2234,
      );

      final expectedScale = 750 / 2234;
      expect(viewStyle.scale, closeTo(expectedScale, 1e-6));
      expect(viewStyle.displayWidth * viewStyle.scale, lessThanOrEqualTo(1200.01));
      expect(viewStyle.displayHeight * viewStyle.scale, lessThanOrEqualTo(750.01));
    });

    test('original view style keeps 1.0 scale', () {
      final viewStyle = ViewStyle(
        style: kRemoteViewStyleOriginal,
        width: 1280,
        height: 800,
        displayWidth: 3840,
        displayHeight: 2160,
      );

      expect(viewStyle.scale, equals(1.0));
    });

    test('ScrollStyle.fromString respects scrollbar fallback for unknown values',
        () {
      expect(
        ScrollStyle.fromString(kRemoteScrollStyleBar, ScrollStyle.scrollbar),
        equals(ScrollStyle.scrollbar),
      );
      expect(
        ScrollStyle.fromString('', ScrollStyle.scrollbar),
        equals(ScrollStyle.scrollbar),
      );
      expect(
        ScrollStyle.fromString('invalid', ScrollStyle.scrollbar),
        equals(ScrollStyle.scrollbar),
      );
    });
  });
}
