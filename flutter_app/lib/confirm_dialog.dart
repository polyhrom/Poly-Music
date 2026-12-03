import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'desktop/desktop_theme_tokens.dart' show DesktopNavScope, DesktopTokens;
import 'i18n.dart';
import 'responsive.dart';

/// Unified dark Material 3 / glassmorphic «Да / Нет» confirmation dialog for
/// sensitive, destructive, or state-losing actions across Poly Music.
Future<bool> showPolyConfirmDialog(
  BuildContext context, {
  required String title,
  String message = '',
  bool isDanger = true,
  String yesLabel = 'Да',
  String noLabel = 'Нет',
}) async {
  final isDesktop = DesktopNavScope.peek(context) != null ||
      (!kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.windows ||
              defaultTargetPlatform == TargetPlatform.linux ||
              defaultTargetPlatform == TargetPlatform.macOS));
  final ok = await showDialog<bool>(
    context: context,
    builder: (dialogCtx) {
      final baseTheme = Theme.of(dialogCtx);
      final cs = baseTheme.colorScheme;
      final layout = ScreenLayout.of(dialogCtx);
      final bg = isDesktop
          ? DesktopTokens.dialogSurface(dialogCtx)
          : Color.alphaBlend(
              cs.surfaceContainerHigh.withValues(alpha: 0.94),
              cs.surface,
            );
      final borderColor = (isDanger ? cs.error : cs.outlineVariant).withValues(
        alpha: isDanger ? 0.30 : 0.35,
      );
      final accentBg = isDanger ? cs.error : cs.primary;
      final accentFg = isDanger ? cs.onError : cs.onPrimary;
      final badgeBg = isDesktop
          ? Color.alphaBlend(
              (isDanger ? cs.errorContainer : cs.primaryContainer)
                  .withValues(alpha: 0.55),
              bg,
            )
          : (isDanger ? cs.errorContainer : cs.primaryContainer)
              .withValues(alpha: 0.55);
      final badgeFg = isDanger ? cs.onErrorContainer : cs.onPrimaryContainer;
      final trimmedMsg = message.trim();
      final shape = isDesktop
          ? (isDanger
              ? RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(28),
                  side: BorderSide(color: borderColor, width: 1),
                )
              : DesktopTokens.dialogShape(dialogCtx))
          : RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(28),
              side: BorderSide(color: borderColor, width: 1),
            );

      final dialog = AlertDialog(
        scrollable: true,
        insetPadding: EdgeInsets.symmetric(
          horizontal: layout.isFoldCover ? 16 : 28,
          vertical: 24,
        ),
        backgroundColor: bg,
        surfaceTintColor: Colors.transparent,
        shape: shape,
        titlePadding: const EdgeInsets.fromLTRB(22, 22, 22, 0),
        contentPadding: const EdgeInsets.fromLTRB(22, 12, 22, 4),
        actionsPadding: EdgeInsets.fromLTRB(
          16,
          trimmedMsg.isEmpty ? 18 : 12,
          18,
          18,
        ),
        title: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: layout.dialogContentWidth),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: badgeBg,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  isDanger
                      ? Icons.warning_amber_rounded
                      : Icons.help_outline_rounded,
                  size: 20,
                  color: badgeFg,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    fontFamily: 'Onest',
                    fontSize: 18.5,
                    fontWeight: FontWeight.w800,
                    height: 1.22,
                  ),
                ),
              ),
            ],
          ),
        ),
        content: trimmedMsg.isEmpty
            ? null
            : ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: layout.dialogContentWidth,
                ),
                child: Text(
                  trimmedMsg,
                  style: TextStyle(
                    fontFamily: 'Onest',
                    fontSize: 14.5,
                    height: 1.38,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
        actions: [
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: cs.onSurfaceVariant,
              shape: const StadiumBorder(),
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
              textStyle: const TextStyle(
                fontFamily: 'Onest',
                fontWeight: FontWeight.w700,
                fontSize: 14.5,
              ),
            ),
            onPressed: () {
              HapticFeedback.selectionClick();
              Navigator.of(dialogCtx).pop(false);
            },
            child: Text(tr(noLabel)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: accentBg,
              foregroundColor: accentFg,
              shape: const StadiumBorder(),
              padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 10),
              textStyle: const TextStyle(
                fontFamily: 'Onest',
                fontWeight: FontWeight.w700,
                fontSize: 14.5,
              ),
            ),
            onPressed: () {
              HapticFeedback.lightImpact();
              Navigator.of(dialogCtx).pop(true);
            },
            child: Text(tr(yesLabel)),
          ),
        ],
      );
      if (!isDesktop) return dialog;
      return Theme(
        data: baseTheme.copyWith(
          colorScheme: cs.copyWith(
            surfaceContainerLowest: DesktopTokens.s1,
            surfaceContainerLow: DesktopTokens.s2,
            surfaceContainer: DesktopTokens.s3,
            surfaceContainerHigh: DesktopTokens.s4,
            surfaceContainerHighest: const Color(0xFF3E3B44),
            primaryContainer: cs.primaryContainer.withValues(alpha: 1.0),
            secondaryContainer: cs.secondaryContainer.withValues(alpha: 1.0),
            errorContainer: cs.errorContainer.withValues(alpha: 1.0),
            outlineVariant: cs.outlineVariant.withValues(alpha: 1.0),
          ),
          dialogTheme: baseTheme.dialogTheme.copyWith(
            backgroundColor: bg,
            surfaceTintColor: Colors.transparent,
          ),
        ),
        child: dialog,
      );
    },
  );
  return ok == true;
}
