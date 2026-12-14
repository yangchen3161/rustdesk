import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_hbb/models/model.dart';

/// Physical & logical metrics of the local monitor currently hosting a remote session window.
class KapiLocalDisplayMetrics {
  final int physicalWidth;
  final int physicalHeight;
  final double devicePixelRatio;

  const KapiLocalDisplayMetrics({
    required this.physicalWidth,
    required this.physicalHeight,
    this.devicePixelRatio = 1.0,
  });

  bool get isValid => physicalWidth > 0 && physicalHeight > 0;

  double get safeDpr => devicePixelRatio > 0 ? devicePixelRatio : 1.0;

  int get logicalWidth => math.max(1, (physicalWidth / safeDpr).round());

  int get logicalHeight => math.max(1, (physicalHeight / safeDpr).round());

  double get aspectRatio =>
      physicalHeight > 0 ? physicalWidth / physicalHeight : 1.0;

  String get cacheKey => '${physicalWidth}x$physicalHeight@${safeDpr.toStringAsFixed(2)}';
}

/// Smart UU-style remote display resolution matcher that respects:
/// 1. Aspect ratio similarity first (5.5% tolerance bridges MacBook notched 16:10 vs standard 16:10
///    without cross-matching 16:9 <-> 16:10 into black bars or distortion).
/// 2. macOS HiDPI logical modes vs Windows/Linux physical pixel modes (`hostScale`).
/// 3. Minimum comfortable desktop resolution so we never downgrade a crisp display to tiny modes.
/// 4. Virtual display ("超级屏" / IDD) exact aspect-ratio sizing capped at 4K even dimensions.
class KapiResolutionMatcher {
  static const double kDefaultAspectTolerance = 0.055;
  static const double kAspectTieBucket = 0.015;
  static const int kMinComfortableWidth = 1024;
  static const int kMinComfortableHeight = 640;
  static const int kMaxVirtualWidth = 3840;
  static const int kMaxVirtualHeight = 2160;

  /// Converts a host Display's backing pixel size (`displayWidth x displayHeight`)
  /// into the host's resolution-mode coordinate space (logical points on HiDPI macOS,
  /// physical pixels on Windows/Linux).
  static Resolution currentDisplayModeSize({
    required int displayWidth,
    required int displayHeight,
    required double hostScale,
  }) {
    final safeScale = hostScale > 1.0 ? hostScale : 1.0;
    return Resolution(
      math.max(1, (displayWidth / safeScale).round()),
      math.max(1, (displayHeight / safeScale).round()),
    );
  }

  /// Returns true when the host display is already effectively operating at [target]
  /// (within 2px rounding tolerance after HiDPI scale normalization).
  static bool isDisplayAlreadyAtResolution({
    required int displayWidth,
    required int displayHeight,
    required double hostScale,
    required Resolution target,
  }) {
    final current = currentDisplayModeSize(
      displayWidth: displayWidth,
      displayHeight: displayHeight,
      hostScale: hostScale,
    );
    return (current.width - target.width).abs() <= 2 &&
        (current.height - target.height).abs() <= 2;
  }

  /// Detects the local monitor currently hosting [context]'s window (multi-monitor aware),
  /// lazily falling back to [mainDisplayJson] / [mainDisplayJsonProvider] (`bind.mainGetMainDisplay()`).
  static KapiLocalDisplayMetrics? detectLocalDisplay(
    BuildContext? context, {
    String? mainDisplayJson,
    String? Function()? mainDisplayJsonProvider,
    bool isWeb = false,
  }) {
    if (context != null) {
      final view = View.maybeOf(context);
      if (view != null) {
        final display = view.display;
        final size = display.size;
        if (size.width > 0 && size.height > 0) {
          return KapiLocalDisplayMetrics(
            physicalWidth: size.width.round(),
            physicalHeight: size.height.round(),
            devicePixelRatio:
                display.devicePixelRatio > 0 ? display.devicePixelRatio : 1.0,
          );
        }
      }
    }
    final resolvedJson = mainDisplayJson ?? mainDisplayJsonProvider?.call();
    if (resolvedJson != null && resolvedJson.isNotEmpty) {
      try {
        final decoded = json.decode(resolvedJson);
        if (decoded is Map) {
          final rawW = decoded['w'];
          final rawH = decoded['h'];
          if (rawW is num && rawH is num && rawW > 0 && rawH > 0) {
            final scaleFactor =
                decoded['scaleFactor'] is num && (decoded['scaleFactor'] as num) > 0
                    ? (decoded['scaleFactor'] as num).toDouble()
                    : 1.0;
            if (isWeb && scaleFactor > 1.0) {
              return KapiLocalDisplayMetrics(
                physicalWidth: (rawW / scaleFactor).round(),
                physicalHeight: (rawH / scaleFactor).round(),
                devicePixelRatio: 1.0,
              );
            }
            return KapiLocalDisplayMetrics(
              physicalWidth: rawW.round(),
              physicalHeight: rawH.round(),
              devicePixelRatio: scaleFactor,
            );
          }
        }
      } catch (_) {}
    }
    return null;
  }

  static int _roundEven(int v, int minVal, int maxVal) {
    final clamped = v.clamp(minVal, maxVal);
    return clamped.isEven ? clamped : (clamped - 1).clamp(minVal, maxVal);
  }

  static Resolution _computeVirtualDisplayTarget(KapiLocalDisplayMetrics local) {
    double w = local.physicalWidth.toDouble();
    double h = local.physicalHeight.toDouble();
    if (w > kMaxVirtualWidth || h > kMaxVirtualHeight) {
      final downscale = math.min(kMaxVirtualWidth / w, kMaxVirtualHeight / h);
      w *= downscale;
      h *= downscale;
    }
    return Resolution(
      _roundEven(w.round(), 800, kMaxVirtualWidth),
      _roundEven(h.round(), 600, kMaxVirtualHeight),
    );
  }

  static double aspectRatioError(Resolution candidate, double localAspect) {
    if (candidate.width <= 0 || candidate.height <= 0 || localAspect <= 0) {
      return double.infinity;
    }
    final candAspect = candidate.width / candidate.height;
    return (candAspect - localAspect).abs() / localAspect;
  }

  /// Picks the best remote resolution matching [local]'s aspect ratio & density.
  /// Returns `null` when the remote physical display exposes no compatible aspect ratio
  /// (so callers stay cleanly in adaptive view rather than forcing distorted/tiny modes).
  static Resolution? pickBestFit({
    required KapiLocalDisplayMetrics local,
    required List<Resolution> candidates,
    required bool isVirtualDisplay,
    required bool peerIsMacOS,
    double hostScale = 1.0,
    double maxAspectError = kDefaultAspectTolerance,
  }) {
    if (!local.isValid) {
      return null;
    }
    if (isVirtualDisplay) {
      return _computeVirtualDisplayTarget(local);
    }
    if (candidates.isEmpty) {
      return null;
    }

    // macOS HiDPI displays advertise logical point modes (e.g. 1728x1117 @2x),
    // while Windows/Linux advertise physical pixel modes (e.g. 2560x1600).
    final bool useLogicalTarget = peerIsMacOS && hostScale > 1.0;
    final int targetW = useLogicalTarget ? local.logicalWidth : local.physicalWidth;
    final int targetH = useLogicalTarget ? local.logicalHeight : local.physicalHeight;
    final double targetArea = math.max(1.0, targetW.toDouble() * targetH.toDouble());
    final double localAspect = local.aspectRatio;

    // 1. Exact mode match wins immediately.
    for (final r in candidates) {
      if (r.width == targetW && r.height == targetH) {
        return r;
      }
    }

    // 2. Filter by aspect-ratio tolerance and comfortable desktop dimensions.
    final valid = <Resolution>[];
    for (final r in candidates) {
      if (r.width < kMinComfortableWidth || r.height < kMinComfortableHeight) {
        continue;
      }
      if (aspectRatioError(r, localAspect) <= maxAspectError) {
        valid.add(r);
      }
    }
    if (valid.isEmpty) {
      return null;
    }

    // 3. Keep candidates within the tightest aspect-ratio bucket, then prefer the
    //    crispest resolution closest to our target density.
    double minErr = double.infinity;
    for (final r in valid) {
      final err = aspectRatioError(r, localAspect);
      if (err < minErr) {
        minErr = err;
      }
    }
    final topBucket = valid
        .where((r) => aspectRatioError(r, localAspect) <= minErr + kAspectTieBucket)
        .toList(growable: false);

    double scoreCandidate(Resolution r) {
      final area = math.max(1.0, r.width.toDouble() * r.height.toDouble());
      final areaRatio = area / targetArea;
      // Log-distance symmetrically measures closeness; gently prefer crisp resolutions
      // (>= 55% of target area) so 2560x1600 / 1920x1200 beats blurry 1280x800.
      double score = math.log(areaRatio).abs();
      if (areaRatio < 0.55) {
        score += 0.25;
      }
      // Small aspect-error tie breaker within the top bucket.
      score += aspectRatioError(r, localAspect) * 2.0;
      return score;
    }

    Resolution best = topBucket.first;
    double bestScore = scoreCandidate(best);
    for (int i = 1; i < topBucket.length; i++) {
      final r = topBucket[i];
      final s = scoreCandidate(r);
      if (s < bestScore - 1e-6 ||
          ((s - bestScore).abs() <= 1e-6 &&
              (r.width > best.width ||
                  (r.width == best.width && r.height > best.height)))) {
        best = r;
        bestScore = s;
      }
    }
    return best;
  }
}
