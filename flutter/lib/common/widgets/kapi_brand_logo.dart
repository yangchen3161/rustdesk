import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

/// Vector path matching `assets/icon.svg`, iOS `AppIcon`, Android `ic_launcher`,
/// and macOS `AppIcon.icns`, with an inline gradient (avoiding `xlink:href`
/// compatibility issues in `flutter_svg`).
const String _kKapiMobileRingLogoSvg = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="66.993 897.484 26 26">
  <defs>
    <linearGradient id="kapiRing" x1="15%" y1="85%" x2="85%" y2="15%">
      <stop offset="0%" stop-color="#0071FF"/>
      <stop offset="100%" stop-color="#00BFE1"/>
    </linearGradient>
  </defs>
  <path fill="url(#kapiRing)" d="m89.318 903.552-2.135 2.122c-.376.337-.558.879-.347 1.337 1.422 2.976.882 6.524-1.452 8.856-2.335 2.331-5.887 2.87-8.866 1.449-.439-.197-.954-.03-1.292.312l-2.17 2.167a1.154 1.154 0 0 0 .208 1.81 13.005 13.005 0 0 0 15.91-1.912 12.97 12.97 0 0 0 1.956-15.887 1.154 1.154 0 0 0-1.812-.254zm-18.467-2.305a12.969 12.969 0 0 0-2.02 15.885 1.154 1.154 0 0 0 1.812.254l2.124-2.11c.385-.336.572-.884.359-1.348-1.423-2.976-.884-6.524 1.451-8.856 2.334-2.332 5.887-2.871 8.866-1.45.434.194.942.033 1.281-.3l2.182-2.18a1.152 1.152 0 0 0-.208-1.81 13.009 13.009 0 0 0-15.893 1.973z"/>
</svg>
''';

bool _isDefaultKapiBrand(String brandName) {
  final normalized = brandName.trim().toLowerCase();
  return normalized.isEmpty ||
      normalized == 'kapidesk' ||
      normalized == 'rustdesk';
}

/// Mobile-aligned KapiDesk brand logo tile (white rounded square with the
/// cyan-to-blue dual-arc ring mark). Falls back to an initial badge only for
/// third-party custom brand names.
class KapiBrandLogo extends StatelessWidget {
  final String brandName;
  final double size;
  final double? borderRadius;
  final bool showShadow;

  const KapiBrandLogo({
    Key? key,
    this.brandName = 'KapiDesk',
    this.size = 26,
    this.borderRadius,
    this.showShadow = false,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final radius = borderRadius ?? (size * 0.27);
    if (_isDefaultKapiBrand(brandName)) {
      final isDark = Theme.of(context).brightness == Brightness.dark;
      final pad = (size * 0.145).clamp(2.5, 8.0);
      return Container(
        key: const Key('kapi_brand_logo_tile'),
        width: size,
        height: size,
        padding: EdgeInsets.all(pad),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(radius),
          border: Border.all(
            color: isDark
                ? Colors.white.withOpacity(0.16)
                : const Color(0x140F172A),
            width: 0.8,
          ),
          boxShadow: [
            if (showShadow)
              BoxShadow(
                color: const Color(0xFF0F172A)
                    .withOpacity(isDark ? 0.36 : 0.12),
                blurRadius: 14,
                offset: const Offset(0, 5),
              )
            else
              BoxShadow(
                color: const Color(0xFF0F172A)
                    .withOpacity(isDark ? 0.28 : 0.08),
                blurRadius: 3,
                offset: const Offset(0, 1),
              ),
          ],
        ),
        child: SvgPicture.string(
          _kKapiMobileRingLogoSvg,
          key: const Key('kapi_brand_logo_svg'),
          fit: BoxFit.contain,
        ),
      );
    }

    final letter = brandName.trim().characters.first.toUpperCase();
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF3B82F6), Color(0xFF1D4ED8)],
        ),
        boxShadow: showShadow
            ? [
                BoxShadow(
                  color: const Color(0xFF2563EB).withOpacity(0.28),
                  blurRadius: 16,
                  offset: const Offset(0, 6),
                ),
              ]
            : null,
      ),
      alignment: Alignment.center,
      child: Text(
        letter,
        style: TextStyle(
          color: Colors.white,
          fontSize: size * 0.48,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}
