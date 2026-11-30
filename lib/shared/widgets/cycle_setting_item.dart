import 'package:flutter/material.dart';

import '../ui/tokens.dart';
import 'settings_item.dart';

/// 「点击即切换」的设置项。
///
/// 用于**选项不超过 3 个**的设置：点一下就切到下一个值并在末尾循环，
/// 省掉「点击 → 弹层 → 再点一次选项」这两步，桌面端也不必弹底部 sheet。
///
/// 发现性处理：尾部图标用 [Icons.change_circle_outlined]（循环换向），
/// 而不是 `chevron_right`——箭头暗示“点开有下一层”，这个图标暗示“点一下换一个”。
/// 副标题继续显示当前值，用户在点击前就知道当前处于哪一档。
///
/// 用法：
/// ```dart
/// CycleSettingItem<TlsPolicy>(
///   icon: Icons.verified_user_outlined,
///   title: '证书校验',
///   values: TlsPolicy.values,
///   current: policy,
///   labelOf: (v) => v.label,
///   onChanged: (v) => ref.read(tlsPolicyProvider.notifier).set(v),
/// )
/// ```
class CycleSettingItem<T> extends StatelessWidget {
  const CycleSettingItem({
    super.key,
    required this.icon,
    required this.title,
    required this.values,
    required this.current,
    required this.labelOf,
    required this.onChanged,
    this.subtitleOf,
  });

  final IconData icon;
  final String title;

  /// 可选值（顺序即轮询顺序）。
  final List<T> values;

  /// 当前值；不在 [values] 里时按第一项处理。
  final T current;

  /// 值的显示文案（放在副标题上）。
  final String Function(T value) labelOf;

  /// 可选的补充说明（如当前档位的解释），会拼在 labelOf 之后。
  final String Function(T value)? subtitleOf;

  final ValueChanged<T> onChanged;

  /// 下一个值（末尾回到开头）。
  T get _next {
    final index = values.indexOf(current);
    final nextIndex = index < 0 ? 0 : (index + 1) % values.length;
    return values[nextIndex];
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final extra = subtitleOf?.call(current);
    final subtitle = (extra == null || extra.isEmpty)
        ? labelOf(current)
        : '${labelOf(current)} · $extra';
    return SettingsItem(
      icon: icon,
      title: title,
      subtitle: subtitle,
      // 点击即切换，不弹层。
      onTap: values.length < 2 ? null : () => onChanged(_next),
      trailing: Icon(
        Icons.change_circle_outlined,
        size: 20,
        // 只有一个值时没有可切换的，弱化显示。
        color: values.length < 2
            ? scheme.onSurfaceVariant.withValues(alpha: 0.3)
            : scheme.primary,
      ),
    );
  }
}

/// [CycleSettingItem] 的英文/数字排版辅助：把若干文本拼成副标题。
String cycleSubtitle(Iterable<String> parts) =>
    parts.where((p) => p.trim().isNotEmpty).join(' · ');

/// 供设置项统一使用的行间距常量，避免各处硬编码。
const double cycleItemGap = AppSpacing.xs;
