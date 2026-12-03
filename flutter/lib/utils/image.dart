import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import 'package:flutter_hbb/common.dart';

Future<ui.Image?> decodeImageFromPixels(
  Uint8List pixels,
  int width,
  int height,
  ui.PixelFormat format, {
  int? rowBytes,
  int? targetWidth,
  int? targetHeight,
  bool allowUpscaling = true,
}) async {
  if (targetWidth != null) {
    assert(allowUpscaling || targetWidth <= width);
    if (!(allowUpscaling || targetWidth <= width)) {
      print("not allow upscaling but targetWidth > width");
      return null;
    }
  }
  if (targetHeight != null) {
    assert(allowUpscaling || targetHeight <= height);
    if (!(allowUpscaling || targetHeight <= height)) {
      print("not allow upscaling but targetHeight > height");
      return null;
    }
  }

  final ui.ImmutableBuffer buffer;
  try {
    buffer = await ui.ImmutableBuffer.fromUint8List(pixels);
  } catch (e) {
    return null;
  }

  final ui.ImageDescriptor descriptor;
  try {
    descriptor = ui.ImageDescriptor.raw(
      buffer,
      width: width,
      height: height,
      rowBytes: rowBytes,
      pixelFormat: format,
    );
    if (!allowUpscaling) {
      if (targetWidth != null && targetWidth > descriptor.width) {
        targetWidth = descriptor.width;
      }
      if (targetHeight != null && targetHeight > descriptor.height) {
        targetHeight = descriptor.height;
      }
    }
  } catch (e) {
    print("ImageDescriptor.raw failed: $e");
    buffer.dispose();
    return null;
  }

  final ui.Codec codec;
  try {
    codec = await descriptor.instantiateCodec(
      targetWidth: targetWidth,
      targetHeight: targetHeight,
    );
  } catch (e) {
    print("instantiateCodec failed: $e");
    buffer.dispose();
    descriptor.dispose();
    return null;
  }

  final ui.FrameInfo frameInfo;
  try {
    frameInfo = await codec.getNextFrame();
  } catch (e) {
    print("getNextFrame failed: $e");
    codec.dispose();
    buffer.dispose();
    descriptor.dispose();
    return null;
  }

  codec.dispose();
  buffer.dispose();
  descriptor.dispose();
  return frameInfo.image;
}

/// Chooses the optimal [FilterQuality] for painting remote desktop frames.
///
/// Accounts for [devicePixelRatio] so 1:1 physical-pixel viewing on HiDPI /
/// Retina mobile displays (`scale * dpr == 1.0`) uses [FilterQuality.none]
/// instead of blurring text through mipmaps. On mobile, scaled rendering uses
/// [FilterQuality.low] (bilinear) so every newly uploaded `ui.Image` avoids
/// regenerating a full GPU mipmap pyramid each frame.
FilterQuality resolveRemoteImageFilterQuality({
  required double scale,
  double devicePixelRatio = 1.0,
  bool isMobilePlatform = false,
  bool isWebPlatform = false,
}) {
  if (isWebPlatform) {
    return FilterQuality.high;
  }
  final physicalScale = scale * devicePixelRatio;
  if ((physicalScale - 1.0).abs() <= 0.001) {
    return FilterQuality.none;
  }
  if (isMobilePlatform) {
    return FilterQuality.low;
  }
  if (scale > 10.0) {
    return FilterQuality.high;
  }
  return FilterQuality.medium;
}

class ImagePainter extends CustomPainter {
  ImagePainter({
    required this.image,
    required this.x,
    required this.y,
    required this.scale,
    this.devicePixelRatio = 1.0,
  });

  ui.Image? image;
  double x;
  double y;
  double scale;
  double devicePixelRatio;

  @override
  void paint(Canvas canvas, Size size) {
    if (image == null) return;
    if (x.isNaN || y.isNaN) return;
    canvas.scale(scale, scale);
    // https://github.com/flutter/flutter/issues/76187#issuecomment-784628161
    // https://api.flutter-io.cn/flutter/dart-ui/FilterQuality.html
    final paint = Paint()
      ..filterQuality = resolveRemoteImageFilterQuality(
        scale: scale,
        devicePixelRatio: devicePixelRatio,
        isMobilePlatform: isMobile,
        isWebPlatform: isWeb,
      );
    canvas.drawImage(
        image!, Offset(x.toInt().toDouble(), y.toInt().toDouble()), paint);
  }

  @override
  bool shouldRepaint(covariant ImagePainter oldDelegate) {
    return oldDelegate.image != image ||
        oldDelegate.x != x ||
        oldDelegate.y != y ||
        oldDelegate.scale != scale ||
        oldDelegate.devicePixelRatio != devicePixelRatio;
  }
}
