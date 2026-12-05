import 'dart:io';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:file_picker/file_picker.dart';

import '../../core/theme/stellar_theme.dart';
import '../../l10n/stellar_translations.dart';

enum AttachmentKind { camera, gallery, file, voice }

class AttachmentPickerSheet extends StatelessWidget {
  const AttachmentPickerSheet({super.key});

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Wrap(
        children: [
          if (!Platform.isWindows)
            _AttachmentOption(
              icon: Icons.camera_alt_outlined,
              label: stellarText(context, "Camera"),
              color: StellarColors.accentBlue,
              onTap: () async {
                final picker = ImagePicker();
                final file = await picker.pickImage(
                  source: ImageSource.camera,
                  maxWidth: 2048,
                  maxHeight: 2048,
                  imageQuality: 75,
                  requestFullMetadata: false,
                );
                if (context.mounted) Navigator.pop(context, file?.path);
              },
            ),
          _AttachmentOption(
            icon: Icons.photo_outlined,
            label: stellarText(context, "Gallery"),
            color: StellarColors.accentPurple,
            onTap: () async {
              final picker = ImagePicker();
              final file = await picker.pickImage(
                source: ImageSource.gallery,
                maxWidth: 2048,
                maxHeight: 2048,
                imageQuality: 75,
                requestFullMetadata: false,
              );
              if (context.mounted) Navigator.pop(context, file?.path);
            },
          ),
          _AttachmentOption(
            icon: Icons.insert_drive_file_outlined,
            label: stellarText(context, "File"),
            color: StellarColors.success,
            onTap: () async {
              final result = await FilePicker.platform.pickFiles();
              if (context.mounted) Navigator.pop(context, result?.files.single.path);
            },
          ),
          _AttachmentOption(
            icon: Icons.timer_outlined,
            label: stellarText(context, "Message timer"),
            color: StellarColors.accentPurple,
            onTap: () {
              Navigator.pop(context, 'ttl');
            },
          ),
        ],
      ),
    );
  }
}

class _AttachmentOption extends StatelessWidget {
  const _AttachmentOption({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: CircleAvatar(backgroundColor: color.withOpacity(0.2), child: Icon(icon, color: color)),
      title: Text(label),
      onTap: onTap,
    );
  }
}
