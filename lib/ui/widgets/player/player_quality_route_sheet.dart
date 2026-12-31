import 'package:material_ui/material_ui.dart';

import '../../theme/cupo_theme.dart';
import '../tv_focusable.dart';

class PlayerQualityRouteSheet extends StatelessWidget {
  const PlayerQualityRouteSheet({
    super.key,
    required this.variants,
    required this.routes,
    required this.selectedVariantIndex,
    required this.routeIndex,
    required this.onVariant,
    required this.onRoute,
  });

  final List<String> variants;
  final List<String> routes;
  final int selectedVariantIndex;
  final int routeIndex;
  final ValueChanged<int> onVariant;
  final ValueChanged<int> onRoute;

  @override
  Widget build(BuildContext ctx) {
    final hasVariants = variants.length > 1;
    final safeRouteIndex = routes.isEmpty
        ? 0
        : routeIndex.clamp(0, routes.length - 1);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
        child: SingleChildScrollView(
          child: FocusTraversalGroup(
            policy: OrderedTraversalPolicy(),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '清晰度与线路切换',
                  style: TextStyle(
                    color: CupoColors.textPrimary,
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (hasVariants) ...[
                  const SizedBox(height: 14),
                  const Text(
                    '清晰度（支持 8 路原画 / CDN 流畅秒切）',
                    style: TextStyle(
                      color: CupoColors.textSecondary,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (var i = 0; i < variants.length; i++)
                        CupoFocusPill(
                          key: ValueKey('player_variant_pill_$i'),
                          label: variants[i],
                          selected: i == selectedVariantIndex,
                          autofocus: i == selectedVariantIndex,
                          fontSize: 12.5,
                          borderRadius: 10,
                          backgroundColor: CupoColors.surfaceElevated,
                          onSelect: () {
                            Navigator.of(ctx).pop();
                            if (i != selectedVariantIndex) onVariant(i);
                          },
                        ),
                    ],
                  ),
                ],
                if (routes.length > 1) ...[
                  const SizedBox(height: 18),
                  const Text(
                    '播放线路',
                    style: TextStyle(
                      color: CupoColors.textSecondary,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (var i = 0; i < routes.length; i++)
                        CupoFocusPill(
                          key: ValueKey('player_route_pill_$i'),
                          label: routes[i],
                          selected: i == safeRouteIndex,
                          autofocus: !hasVariants && i == safeRouteIndex,
                          fontSize: 12.5,
                          borderRadius: 10,
                          backgroundColor: CupoColors.surfaceElevated,
                          onSelect: () {
                            Navigator.of(ctx).pop();
                            onRoute(i);
                          },
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
