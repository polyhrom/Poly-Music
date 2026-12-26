import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'flow_surface.dart'
    show FlowPlasmaTarget, FlowSurfaceCanvas, FlowSurfaceMode;
import 'i18n.dart';
import 'responsive.dart';

const FlowPlasmaTarget _confirmDangerPlasma = FlowPlasmaTarget(
  centerX: 0.88,
  centerY: 0.22,
  spread: 0.72,
  intensity: 0.86,
  paletteMix: 0.0,
  safeLeftPx: 14.0,
  minSafeLeft: 0.06,
  maxSafeLeft: 0.14,
);

const FlowPlasmaTarget _confirmNeutralPlasma = FlowPlasmaTarget(
  centerX: 0.88,
  centerY: 0.22,
  spread: 0.72,
  intensity: 0.78,
  paletteMix: 1.0,
  safeLeftPx: 14.0,
  minSafeLeft: 0.06,
  maxSafeLeft: 0.14,
);

/// Unified Flow Surface «Да / Нет» confirmation dialog for sensitive,
/// destructive, or state-losing actions across Poly Music (Desktop & Mobile).
Future<bool> showPolyConfirmDialog(
  BuildContext context, {
  required String title,
  String message = '',
  bool isDanger = true,
  String yesLabel = 'Да',
  String noLabel = 'Нет',
}) async {
  final ok = await showDialog<bool>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.62),
    builder: (dialogCtx) {
      final isDark = Theme.of(dialogCtx).brightness == Brightness.dark;
      final layout = ScreenLayout.of(dialogCtx);
      final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
      final ink = isDark ? Colors.white : const Color(0xFF101012);
      final borderCol = isDark
          ? Colors.white.withValues(alpha: 0.13)
          : const Color(0xFF101012).withValues(alpha: 0.12);
      final kickerCol = isDanger
          ? (isDark ? const Color(0xFFF87171) : const Color(0xFFDC2626))
          : ink.withValues(alpha: 0.44);
      final yesBg = isDanger
          ? const Color(0xFFE5484D)
          : (isDark ? Colors.white : const Color(0xFF101012));
      final yesFg = isDanger
          ? Colors.white
          : (isDark ? Colors.black : Colors.white);
      final noBg = isDark
          ? Colors.white.withValues(alpha: 0.055)
          : const Color(0xFF101012).withValues(alpha: 0.05);
      final noBorder = isDark
          ? Colors.white.withValues(alpha: 0.10)
          : const Color(0xFF101012).withValues(alpha: 0.10);
      final trimmedMsg = message.trim();

      return Dialog(
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        insetPadding: EdgeInsets.symmetric(
          horizontal: layout.isFoldCover ? 16 : 24,
          vertical: 24,
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: layout.isFoldCover ? 340 : 412,
          ),
          child: Container(
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: borderCol, width: 1),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: isDark ? 0.68 : 0.16),
                  blurRadius: 36,
                  offset: const Offset(0, 16),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(17),
              child: Stack(
                children: [
                  Positioned(
                    top: 0,
                    right: 0,
                    width: 124,
                    height: 108,
                    child: IgnorePointer(
                      child: FlowSurfaceCanvas(
                        mode: FlowSurfaceMode.halftoneWave,
                        isLight: !isDark,
                        plasmaTarget: isDanger
                            ? _confirmDangerPlasma
                            : _confirmNeutralPlasma,
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(22, 20, 22, 18),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(right: 94),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                tr('Подтверждение').toUpperCase(),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontFamily: 'Onest',
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 1.2,
                                  color: kickerCol,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                title,
                                style: TextStyle(
                                  fontFamily: 'Onest',
                                  fontSize: 17,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.25,
                                  height: 1.24,
                                  color: ink,
                                ),
                              ),
                              if (trimmedMsg.isNotEmpty) ...[
                                const SizedBox(height: 8),
                                Text(
                                  trimmedMsg,
                                  style: TextStyle(
                                    fontFamily: 'Onest',
                                    fontSize: 13.2,
                                    height: 1.44,
                                    color: ink.withValues(alpha: 0.58),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        SizedBox(height: trimmedMsg.isEmpty ? 22 : 20),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            Flexible(
                              child: Material(
                                color: noBg,
                                shape: StadiumBorder(
                                  side: BorderSide(color: noBorder, width: 1),
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  onTap: () {
                                    HapticFeedback.selectionClick();
                                    Navigator.of(dialogCtx).pop(false);
                                  },
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 17,
                                      vertical: 9,
                                    ),
                                    child: Text(
                                      tr(noLabel),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontFamily: 'Onest',
                                        fontSize: 13.2,
                                        fontWeight: FontWeight.w500,
                                        color: ink.withValues(alpha: 0.84),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Material(
                                color: yesBg,
                                shape: const StadiumBorder(),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  onTap: () {
                                    HapticFeedback.lightImpact();
                                    Navigator.of(dialogCtx).pop(true);
                                  },
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 19,
                                      vertical: 9,
                                    ),
                                    child: Text(
                                      tr(yesLabel),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontFamily: 'Onest',
                                        fontSize: 13.2,
                                        fontWeight: FontWeight.w600,
                                        color: yesFg,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
  return ok == true;
}
