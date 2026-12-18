import 'package:flutter/material.dart';

/// Compact 4-card UU-style gesture cheat sheet for mobile remote sessions.
Future<void> showMacGestureGuideSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (ctx) {
      final bottomInset = MediaQuery.paddingOf(ctx).bottom;
      return SafeArea(
        top: false,
        child: Container(
          key: const ValueKey('mac-gesture-guide-sheet'),
          margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          padding: EdgeInsets.fromLTRB(16, 14, 16, bottomInset > 0 ? bottomInset : 14),
          decoration: BoxDecoration(
            color: const Color(0xFF181B24),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: Colors.white.withOpacity(0.12),
              width: 0.9,
            ),
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(
                      Icons.touch_app_rounded,
                      color: Color(0xFF60A5FA),
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        '触控与手势指南',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    IconButton(
                      key: const ValueKey('mac-gesture-guide-close'),
                      onPressed: () => Navigator.of(ctx).pop(),
                      icon: Icon(
                        Icons.close_rounded,
                        color: Colors.white.withOpacity(0.7),
                        size: 20,
                      ),
                      visualDensity: VisualDensity.compact,
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                const _GuideRow(
                  icon: Icons.ads_click_rounded,
                  title: '轻点 / 长按右键',
                  detail: '单指轻点左键；长按停顿松手触发右键；双指轻点亦可快捷右键。',
                ),
                const SizedBox(height: 8),
                const _GuideRow(
                  icon: Icons.open_with_rounded,
                  title: '拖拽窗口 / 框选文字',
                  detail: '长按停顿后直接拖动（或快速双击并按住拖动）即可按住左键自由拖拽窗口与框选；如需长按放大镜定位，可在「更多设置」开启。',
                ),
                const SizedBox(height: 8),
                const _GuideRow(
                  icon: Icons.pinch_rounded,
                  title: '双指滚动与缩放',
                  detail: '双指同向滑动实现平滑惯性滚轮；双指捏合放大/缩小画面（可在「更多设置」开启双指同步缩放平移）。',
                ),
                const SizedBox(height: 8),
                const _GuideRow(
                  icon: Icons.screen_rotation_rounded,
                  title: '屏幕旋转 & 悬浮球',
                  detail: '默认跟随系统方向并遵守系统旋转锁定；点击工具栏「旋转」可随时手动切换横竖屏，横屏侧边悬浮球可上下拖动并贴边吸附。',
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

class _GuideRow extends StatelessWidget {
  final IconData icon;
  final String title;
  final String detail;

  const _GuideRow({
    required this.icon,
    required this.title,
    required this.detail,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: const Color(0xFF222633),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: const Color(0xFF3370FF).withOpacity(0.18),
              borderRadius: BorderRadius.circular(9),
            ),
            alignment: Alignment.center,
            child: Icon(icon, size: 17, color: const Color(0xFF60A5FA)),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  detail,
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.68),
                    fontSize: 11.5,
                    height: 1.38,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
