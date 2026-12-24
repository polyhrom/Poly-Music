import 'package:flutter/widgets.dart';

import 'anim_settings.dart';
import 'src/rust/api/core.dart' show Track;

const _duration = Duration(milliseconds: 240);
const _curve = Cubic(0.16, 1, 0.3, 1);

bool _disabled(BuildContext context) =>
    isAnimationsOff || MediaQuery.disableAnimationsOf(context);

Widget favoriteShelfSize(BuildContext context, Widget child) {
  if (_disabled(context) || isReducedMotion) return child;
  return AnimatedSize(
    alignment: Alignment.topLeft,
    duration: _duration,
    curve: _curve,
    child: child,
  );
}

// Keep the slot stable while its track changes. Playback and metadata updates
// for the same track should never replay the transition.
class HomeFavoriteTransition extends StatelessWidget {
  const HomeFavoriteTransition({
    super.key,
    required this.track,
    required this.child,
    this.horizontal = false,
  });

  final Track track;
  final Widget child;
  final bool horizontal;

  @override
  Widget build(BuildContext context) {
    final current = KeyedSubtree(
      key: ValueKey((track.source, track.id)),
      child: child,
    );
    if (_disabled(context)) return current;
    final reduced = isReducedMotion;
    return AnimatedSwitcher(
      duration: _duration,
      reverseDuration: const Duration(milliseconds: 150),
      switchInCurve: _curve,
      switchOutCurve: Curves.linear,
      transitionBuilder: (child, animation) {
        final fade = FadeTransition(opacity: animation, child: child);
        if (reduced) return fade;
        return SlideTransition(
          position: Tween<Offset>(
            begin: horizontal ? const Offset(-0.06, 0) : const Offset(0, -0.14),
            end: Offset.zero,
          ).animate(animation),
          child: fade,
        );
      },
      layoutBuilder: (current, previous) => Stack(
        alignment: Alignment.topLeft,
        children: [
          for (final old in previous)
            Positioned.fill(
              child: IgnorePointer(child: ExcludeSemantics(child: old)),
            ),
          ?current,
        ],
      ),
      child: current,
    );
  }
}
