import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:image_cropper/image_cropper.dart';

import 'api.dart';
import 'confirm_dialog.dart';
import 'desktop/desktop_crop_dialog.dart';
import 'i18n.dart';

export 'desktop/desktop_crop_dialog.dart' show cleanupTempCropFile;

enum CropShape { circle, rect }

Future<String?> pickAndCrop(BuildContext context, {required CropShape shape, double aspectRatio = 1.0, int? maxWidth, int? maxHeight}) async {
  final res = await FilePicker.pickFiles(type: FileType.image);
  if (res.isEmpty) return null;
  final path = res.first.path;
  if (path == null) return null;

  if (!kIsWeb &&
      defaultTargetPlatform != TargetPlatform.android &&
      defaultTargetPlatform != TargetPlatform.iOS) {
    if (!context.mounted) return null;
    return showDesktopCropDialog(
      context,
      sourcePath: path,
      circle: shape == CropShape.circle,
      aspectRatio: aspectRatio,
      maxWidth: maxWidth ?? 512,
      maxHeight: maxHeight ?? 512,
    );
  }

  final cropper = ImageCropper();
  final cropped = await cropper.cropImage(
    sourcePath: path,
    aspectRatio: aspectRatio > 0
        ? CropAspectRatio(ratioX: aspectRatio, ratioY: 1)
        : null,
    maxWidth: maxWidth,
    maxHeight: maxHeight,
    compressFormat: ImageCompressFormat.jpg,
    compressQuality: 85,
    uiSettings: [
      AndroidUiSettings(
        toolbarTitle: shape == CropShape.circle ? tr('Обрезать аватар') : tr('Обрезать обложку'),
        toolbarColor: Colors.grey[900],
        toolbarWidgetColor: Colors.white,
        backgroundColor: Colors.black,
        dimmedLayerColor: Colors.black54,
        activeControlsWidgetColor: Colors.white,
        showCropGrid: false,
      ),
    ],
  );
  return cropped?.path;
}

Future<void> changeAvatar(BuildContext context) async {
  final m = ScaffoldMessenger.of(context);
  final hasAvatar = Api.instance.account.value?.avatarUrl != null;
  final choice = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
          leading: const Icon(Icons.photo_library_rounded),
          title: Text(tr('Выбрать фото')),
          onTap: () => Navigator.pop(ctx, 'pick'),
        ),
        if (hasAvatar)
          ListTile(
            leading: const Icon(Icons.delete_outline_rounded),
            title: Text(tr('Убрать фото')),
            onTap: () => Navigator.pop(ctx, 'remove'),
          ),
      ]),
    ),
  );
  // The new picture shows at once; the upload runs behind it and is rolled back
  // (with a snackbar) only if the server says no.
  VoidCallback? undo;
  try {
    if (choice == 'remove') {
      if (!context.mounted) return;
      if (!await showPolyConfirmDialog(
        context,
        title: tr('Убрать фото профиля?'),
        message: tr('Текущий аватар будет удалён.'),
      )) {
        return;
      }
      undo = Api.instance.showAvatarNow(null);
      await Api.instance.removeAvatar();
    } else if (choice == 'pick') {
      if (kIsWeb) {
        final res = await FilePicker.pickFiles(type: FileType.image);
        if (res.isEmpty) return;
        final bytes = await res.first.readAsBytes();
        await Api.instance.uploadAvatar(bytes);
      } else {
        if (!context.mounted) return;
        final croppedPath = await pickAndCrop(context, shape: CropShape.circle, maxWidth: 512, maxHeight: 512);
        if (croppedPath == null) return;
        try {
          final bytes = await File(croppedPath).readAsBytes();
          undo = Api.instance.showAvatarNow(Uri.file(croppedPath).toString());
          await Api.instance.uploadAvatar(bytes);
        } catch (_) {
          undo?.call();
          undo = null;
          rethrow;
        } finally {
          await cleanupTempCropFile(croppedPath);
        }
      }
    }
  } on ApiException catch (e) {
    undo?.call();
    try {
      m.showSnackBar(SnackBar(content: Text(e.message == 'network' ? tr('Не получилось — проверь интернет') : e.message)));
    } catch (_) {}
  } catch (_) {
    undo?.call();
    try {
      m.showSnackBar(SnackBar(content: Text(tr('Не получилось открыть картинку'))));
    } catch (_) {}
  }
}
