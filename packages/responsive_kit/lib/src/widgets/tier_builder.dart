import '../context.dart';
import '../tier.dart';

import 'package:flutter/widgets.dart';

/// 按 [DeviceTier] 重建子树的 builder。
class TierBuilder extends StatelessWidget {
  const TierBuilder({super.key, required this.builder});

  final Widget Function(BuildContext context, DeviceTier tier) builder;

  @override
  Widget build(BuildContext context) => builder(context, context.tier);
}
