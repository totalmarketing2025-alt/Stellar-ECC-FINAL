import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import '../../widgets/user_safety.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:go_router/go_router.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/theme/stellar_theme.dart';
import '../../../core/security/reputation_service.dart';
import '../../../l10n/stellar_translations.dart';
import '../../../l10n/app_localizations.dart';
import 'stellar_security_screen.dart';
import 'stellar_guard_screen.dart';
import 'windows_startup_tile.dart';
import '../../state/app_providers.dart';
import '../../../core/storage/providers.dart';
import '../../state/security_providers.dart';
import '../../state/app_lock_controller.dart';
import '../../widgets/ttl_picker_sheet.dart';
import '../../../domain/models/chat.dart';

class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen>
    with WidgetsBindingObserver {
  int _defaultTtl = TtlPreset.oneHour;
  String _notificationPreviewLevel = 'name-only';
  static const _edgeLightingChannel =
      MethodChannel('ecc.stellar.app/edge_lighting');
  bool _edgeSupported = false;
  bool _edgePermissionGranted = false;
  bool _edgeEnabled = false;
  bool _edgeLoading = false;
  bool _edgePendingEnable = false;
  bool _accountDeletionInProgress = false;
  bool _incomingCallUiAccessReady = false;
  bool _incomingCallUiAccessLoading = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refreshEdgeLighting());
    unawaited(_refreshIncomingCallUiAccess());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refreshEdgeLighting());
      unawaited(_refreshIncomingCallUiAccess());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _refreshIncomingCallUiAccess() async {
    if (!Platform.isAndroid) return;
    try {
      final state = await ref
          .read(callPlatformBridgeProvider)
          .getIncomingCallUiAccessState();
      if (!mounted) return;
      setState(() {
        _incomingCallUiAccessReady = state['ready'] == true;
        _incomingCallUiAccessLoading = false;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _incomingCallUiAccessReady = false;
          _incomingCallUiAccessLoading = false;
        });
      }
    }
  }

  Future<void> _openIncomingCallUiAccessSettings() async {
    final opened = await ref
        .read(callPlatformBridgeProvider)
        .openIncomingCallUiAccessSettings();
    if (!mounted) return;
    if (!opened) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            stellarText(context, 'Could not open Android call settings'),
          ),
        ),
      );
      return;
    }
    await _refreshIncomingCallUiAccess();
  }

  Future<void> _refreshEdgeLighting() async {
    if (!Platform.isAndroid) return;
    try {
      final state = await _edgeLightingChannel
          .invokeMapMethod<String, dynamic>('getState');
      if (!mounted) return;
      final supported = state?['supported'] == true;
      final granted = state?['permissionGranted'] == true;
      var enabled = state?['enabled'] == true;
      if (_edgePendingEnable && granted && supported) {
        enabled = await _edgeLightingChannel.invokeMethod<bool>(
              'setEnabled', {'enabled': true}) == true;
      }
      if (!mounted) return;
      setState(() {
        _edgeSupported = supported;
        _edgePermissionGranted = granted;
        _edgeEnabled = enabled && granted;
        _edgePendingEnable = false;
      });
    } on PlatformException {
      if (mounted) setState(() => _edgePendingEnable = false);
    } on MissingPluginException {
      if (mounted) setState(() => _edgeSupported = false);
    }
  }

  Future<bool?> _confirmCurrentPin() async {
    final pinController = TextEditingController();
    var verifyingPin = false;
    String? pinError;

    Future<void> verifyAndClose(
      BuildContext dialogContext,
      StateSetter setDialogState,
    ) async {
      if (verifyingPin) return;
      setDialogState(() {
        verifyingPin = true;
        pinError = null;
      });

      try {
        final valid = await ref
            .read(platformKeyStoreProvider)
            .verifyPin(pinController.text);
        if (!dialogContext.mounted) return;
        if (valid) {
          Navigator.of(dialogContext).pop(true);
        } else {
          setDialogState(() {
            verifyingPin = false;
            pinError = stellarText(context, "Incorrect app PIN.");
          });
        }
      } catch (_) {
        if (!dialogContext.mounted) return;
        setDialogState(() {
          verifyingPin = false;
          pinError = stellarText(context, "Could not verify app PIN.");
        });
      }
    }

    try {
      return await showDialog<bool>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (dialogContext, setDialogState) => AlertDialog(
            title: Text(stellarText(context, "Confirm current PIN")),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: pinController,
                  autofocus: true,
                  obscureText: true,
                  keyboardType: TextInputType.number,
                  maxLength: 6,
                  decoration: InputDecoration(
                    labelText: stellarText(context, "App PIN"),
                    counterText: '',
                  ),
                  onSubmitted: (_) =>
                      verifyAndClose(dialogContext, setDialogState),
                ),
                if (verifyingPin) const LinearProgressIndicator(),
                if (pinError != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      pinError!,
                      style: const TextStyle(color: StellarColors.danger),
                    ),
                  ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: verifyingPin
                    ? null
                    : () => Navigator.of(dialogContext).pop(null),
                child: Text(stellarText(context, "Cancel")),
              ),
              FilledButton(
                onPressed: verifyingPin
                    ? null
                    : () => verifyAndClose(dialogContext, setDialogState),
                child: verifyingPin
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text(stellarText(context, "Confirm")),
              ),
            ],
          ),
        ),
      );
    } finally {
      pinController.dispose();
    }
  }

  Future<void> _setPinRequirement(bool required) async {
    if (!required) {
      final verified = await _confirmCurrentPin();
      if (!mounted || verified == null) return;
      if (!verified) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(stellarText(context, "Incorrect app PIN.")),
          ),
        );
        return;
      }
    }

    try {
      await ref
          .read(appLockControllerProvider)
          .setPinRequiredOnOpen(required);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            stellarText(
              context,
              required ? "PIN on launch enabled." : "PIN on launch disabled.",
            ),
          ),
        ),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(stellarText(context, "Could not update PIN setting.")),
        ),
      );
    }
  }

  Future<void> _toggleEdgeLighting(bool desired) async {
    if (_edgeLoading || !_edgeSupported) return;
    setState(() => _edgeLoading = true);
    try {
      if (desired && !_edgePermissionGranted) {
        _edgePendingEnable = true;
        final opened = await _edgeLightingChannel.invokeMethod<bool>(
          'openPermissionSettings');
        if (opened != true) {
          _edgePendingEnable = false;
          await _refreshEdgeLighting();
        }
        // Keep the pending choice until lifecycle resume after the user
        // returns from Android special-access settings.
      } else {
        await _edgeLightingChannel.invokeMethod<bool>(
          'setEnabled', {'enabled': desired});
        await _refreshEdgeLighting();
      }
    } on PlatformException {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(stellarText(context, "Android could not open edge lighting settings.")),
        ));
      }
    } finally {
      if (mounted) setState(() => _edgeLoading = false);
    }
  }

  Future<void> _openPrivacyPolicy() async {
    final uri = Uri.parse('https://stellarecc.com/privacy.html');
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication) && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(stellarText(context, "Could not open the privacy policy."))),
      );
    }
  }

  Future<void> _confirmDeleteAccount(BuildContext context, String nickname) async {
    if (_accountDeletionInProgress) return;
    final confirmation = TextEditingController();
    final action = await showDialog<String>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          backgroundColor: StellarColors.bgElevated,
          title: Text(stellarText(context, "Delete your Stellar account?")),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(stellarText(context, "This permanently removes your Directory profile, profile photo, push registrations, queued messages, Stories and local account data.")),
                const SizedBox(height: 12),
                Text(stellarText(context, "Messages already delivered to other people cannot be removed from their devices. Security and moderation records may be retained as described in the Privacy Policy.")),
                const SizedBox(height: 16),
                Text(stellarText(context, "Type your nickname to confirm")),
                TextField(
                  controller: confirmation,
                  autofocus: true,
                  autocorrect: false,
                  decoration: InputDecoration(hintText: nickname),
                  onChanged: (_) => setDialogState(() {}),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(stellarText(context, "Cancel")),
            ),
            TextButton(
              onPressed: confirmation.text.trim().toLowerCase() == nickname.toLowerCase()
                  ? () => Navigator.pop(dialogContext, 'website')
                  : null,
              child: Text(stellarText(context, "Get website code")),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: StellarColors.danger),
              onPressed: confirmation.text.trim().toLowerCase() == nickname.toLowerCase()
                  ? () => Navigator.pop(dialogContext, 'delete')
                  : null,
              child: Text(stellarText(context, "Delete account")),
            ),
          ],
        ),
      ),
    );
    confirmation.dispose();
    if (!mounted || action == null) return;

    final hasPin = await ref.read(platformKeyStoreProvider).hasPin();
    if (hasPin) {
      final verified = await _confirmCurrentPin();
      if (!mounted || verified != true) return;
    }

    if (action == 'website') {
      try {
        final code = await ref
            .read(accountDeletionServiceProvider)
            .createWebsiteCode(nickname);
        if (!mounted) return;
        await showDialog<void>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            backgroundColor: StellarColors.bgElevated,
            title: Text(stellarText(context, "Website deletion code")),
            content: SelectableText(
              '${stellarText(context, "Request ID")}: ${code.requestId}\n'
              '${stellarText(context, "One-time code")}: ${code.code}\n\n'
              '${stellarText(context, "Use this code at stellarecc.com/delete-account.html within 15 minutes. It can be used once." )}',
            ),
            actions: [
              TextButton(
                onPressed: () async {
                  await launchUrl(
                    Uri.parse('https://stellarecc.com/delete-account.html'),
                    mode: LaunchMode.externalApplication,
                  );
                },
                child: Text(stellarText(context, "Open deletion page")),
              ),
              TextButton(
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(
                    text: '${code.requestId}\n${code.code}',
                  ));
                  if (dialogContext.mounted) Navigator.pop(dialogContext);
                },
                child: Text(stellarText(context, "Copy code")),
              ),
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: Text(stellarText(context, "Close")),
              ),
            ],
          ),
        );
      } catch (_) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(stellarText(context, "Could not create a deletion code. Your account has not been deleted."))),
        );
      }
      return;
    }

    setState(() => _accountDeletionInProgress = true);
    var serverDeletionComplete = false;
    try {
      await ref.read(accountDeletionServiceProvider).deleteAccount(nickname);
      serverDeletionComplete = true;
      final keyStore = ref.read(platformKeyStoreProvider);
      await keyStore.markAccountDeletionWipePending();
      await ReputationService.instance.clearForIdentityReset();
      ref.read(isUnlockedProvider.notifier).state = false;
      try {
        await FirebaseMessaging.instance.deleteToken();
      } catch (_) {
        // Directory has already removed every token associated with this account.
      }

      final db = ref.read(databaseProvider);
      await ref.read(localNicknameProvider.notifier).clear();
      await db.clearAllLocalData();

      final support = await getApplicationSupportDirectory();
      for (final name in <String>['media', 'profile_photos']) {
        final directory = Directory('${support.path}/$name');
        if (await directory.exists()) await directory.delete(recursive: true);
      }

      await keyStore.wipeAllExceptDatabaseKeyAndAccountDeletionMarker();
      await keyStore.clearAccountDeletionWipeMarker();
      ref.invalidate(chatRepositoryProvider);
      ref.invalidate(groupCryptoProvider);
      ref.invalidate(sessionManagerProvider);
      ref.invalidate(identityKeyStoreProvider);
      ref.invalidate(profilePhotoSyncServiceProvider);
      ref.invalidate(profilePhotoServiceProvider);
      ref.invalidate(mediaAttachmentServiceProvider);
      ref.read(isUnlockedProvider.notifier).state = false;
      if (context.mounted) context.go('/onboarding/welcome');
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(stellarText(
            context,
            serverDeletionComplete
                ? "Server deletion finished, but local cleanup did not complete. Restart Stellar and contact support if data remains."
                : "Account deletion did not finish. Your local data was kept so you can retry.",
          ))),
        );
      }
    } finally {
      if (mounted) setState(() => _accountDeletionInProgress = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final nickname = ref.watch(localNicknameProvider) ?? '—';
    final screenshotBlockEnabled = ref.watch(screenshotBlockEnabledProvider);
    final screenPrivacyMode = ref.watch(screenPrivacyModeEnabledProvider);
    final biometricLockEnabled = ref.watch(biometricLockEnabledProvider);

    return Scaffold(
      appBar: AppBar(title: Text(l10n.settingsTitle)),
      body: ListView(
        children: [
          _SectionHeader(stellarText(context, "General")),
          if (Platform.isWindows) const WindowsStartupTile(),
          ListTile(
            leading: const Icon(Icons.language, color: StellarColors.accentBlue),
            title: Text(l10n.language),
            subtitle: Text(
              '${l10n.followsDeviceLanguage}: ${_languageName(
                Localizations.localeOf(context).languageCode,
                l10n,
              )}',
            ),
          ),
          if (Platform.isAndroid) ...[
            _SectionHeader(stellarText(context, "Calls")),
            ListTile(
              leading: const Icon(
                Icons.phone_in_talk_outlined,
                color: StellarColors.accentBlue,
              ),
              title: Text(stellarText(context, "Lock-screen call screen")),
              subtitle: Text(stellarText(
                context,
                _incomingCallUiAccessLoading
                    ? "Checking incoming-call access…"
                    : _incomingCallUiAccessReady
                        ? "Allowed — calls can open on the lock screen"
                        : "Tap to allow lock-screen call alerts",
              )),
              trailing: Icon(
                _incomingCallUiAccessReady
                    ? Icons.check_circle_outline
                    : Icons.chevron_right,
                color: _incomingCallUiAccessReady
                    ? StellarColors.accentBlue
                    : StellarColors.textSecondary,
              ),
              onTap: _openIncomingCallUiAccessSettings,
            ),
          ],
          _SectionHeader(l10n.accountSection),
          ListTile(
            leading: const Icon(Icons.alternate_email, color: StellarColors.accentBlue),
            title: Text(stellarText(context, "Nickname")),
            subtitle: Text(nickname),
          ),
          ListTile(
            leading: const Icon(Icons.account_circle_outlined, color: StellarColors.accentBlue),
            title: Text(stellarText(context, "My Profile")),
            subtitle: Text(stellarText(context, "View or change your profile photo")),
            trailing: const Icon(Icons.chevron_right, color: StellarColors.textSecondary),
            onTap: () {
              if (nickname == '—' || nickname.trim().isEmpty) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      stellarText(context, 'Your profile is not ready yet.'),
                    ),
                  ),
                );
                return;
              }
              context.push('/profile/${Uri.encodeComponent(nickname.trim())}');
            },
          ),
          ListTile(
            leading: const Icon(Icons.qr_code, color: StellarColors.accentBlue),
            title: Text(stellarText(context, "Safety number / QR")),
            onTap: () => context.push('/security'),
          ),
          ListTile(
            leading: _accountDeletionInProgress
                ? const SizedBox(
                    width: 24,
                    height: 24,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.delete_forever_outlined, color: StellarColors.danger),
            title: Text(
              stellarText(context, _accountDeletionInProgress
                  ? "Requesting account deletion..."
                  : "Delete account"),
              style: const TextStyle(color: StellarColors.danger),
            ),
            subtitle: Text(stellarText(context, "Permanently delete your Stellar account and associated server data")),
            onTap: _accountDeletionInProgress || nickname == '—' || nickname.trim().isEmpty
                ? null
                : () => _confirmDeleteAccount(context, nickname.trim()),
          ),

          _SectionHeader(stellarText(context, "Security")),
          ListTile(
            leading: const Icon(Icons.shield_outlined, color: StellarColors.accentBlue),
            title: Text(stellarText(context, "Security Center")),
            subtitle: Text(
              '${stellarText(context, 'Score')}: ${ref.watch(securityScoreProvider)}/100',
            ),
            trailing: const Icon(Icons.chevron_right, color: StellarColors.textSecondary),
            onTap: () => context.push('/security'),
          ),
          const Divider(color: StellarColors.bgElevated),
          ListTile(
            leading: const Icon(
              Icons.shield_moon_outlined,
              color: StellarColors.accentBlue,
            ),
            title: Text(stellarText(context, "Stellar Security")),
            subtitle: Text(stellarText(context, "Learn how Stellar protects you")),
            trailing: const Icon(
              Icons.chevron_right,
              color: StellarColors.textSecondary,
            ),
            onTap: () {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => const StellarSecurityScreen(),
                ),
              );
            },
          ),
          const Divider(color: StellarColors.bgElevated),

          ListTile(
            leading: const Icon(
              Icons.shield_moon_outlined,
              color: StellarColors.accentPurple,
            ),
            title: Text(stellarText(context, "Stellar GUARD")),
            subtitle: Text(stellarText(context, "Report accounts; a matching theft report can revoke an account automatically.")),
            trailing: const Icon(
              Icons.chevron_right,
              color: StellarColors.textSecondary,
            ),
            onTap: () {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => const StellarGuardScreen(),
                ),
              );
            },
          ),

          ListTile(
            leading: const Icon(Icons.warning_amber_rounded, color: StellarColors.danger),
            title: Text(stellarText(context, "Reset Identity"), style: TextStyle(color: StellarColors.danger)),
            subtitle: Text(stellarText(context, "Invalidates all sessions — contacts must re-verify you")),
            onTap: () => _confirmResetIdentity(context),
          ),
          ListTile(
            leading: const Icon(Icons.key_outlined, color: StellarColors.accentPurple),
            title: Text(stellarText(context, 'Account and Story recovery')),
            subtitle: Text(stellarText(context, 'Create or replace an encrypted recovery file')),
            trailing: const Icon(Icons.chevron_right, color: StellarColors.textSecondary),
            onTap: () => context.push('/settings/recovery'),
          ),
          _SectionHeader(l10n.privacySection),
          ListTile(
            leading: const Icon(Icons.block),
            title: Text(stellarText(context, 'Blocked users')),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => const BlockedUsersScreen(),
            )),
          ),
          ListTile(
            leading: const Icon(Icons.policy_outlined, color: StellarColors.accentBlue),
            title: Text(stellarText(context, "Privacy Policy")),
            subtitle: Text(stellarText(context, "Read how Stellar handles account and device data")),
            trailing: const Icon(Icons.open_in_new, color: StellarColors.textSecondary),
            onTap: _openPrivacyPolicy,
          ),
          SwitchListTile(
            activeColor: StellarColors.accentBlue,
            title: Text(stellarText(context, "Block screenshots")),
            subtitle: Text(stellarText(context, "Android: fully blocked. iOS: detected + disclosed (no OS-level prevention exists)")),
            value: screenshotBlockEnabled,
            onChanged: (v) => ref.read(screenshotBlockEnabledProvider.notifier).state = v,
          ),
          SwitchListTile(
            activeColor: StellarColors.accentBlue,
            title: Text(stellarText(context, "Screen privacy mode")),
            subtitle: Text(stellarText(context, "Blur content when app is backgrounded")),
            value: screenPrivacyMode,
            onChanged: (v) => ref.read(screenPrivacyModeEnabledProvider.notifier).state = v,
          ),
          ListTile(
            leading: const Icon(Icons.cloud_off, color: StellarColors.textSecondary),
            title: Text(stellarText(context, "Cloud backups")),
            subtitle: Text(stellarText(context, "Off — app data is excluded from device backups by design")),
          ),


          _SectionHeader(l10n.chatsSection),
          ListTile(
            leading: const Icon(Icons.timer_outlined, color: StellarColors.accentPurple),
            title: Text(stellarText(context, "Default disappearing timer")),
            subtitle: Text(TtlPreset.label(_defaultTtl)),
            onTap: () async {
              final selected = await showModalBottomSheet<int>(
                context: context,
                backgroundColor: StellarColors.bgElevated,
                builder: (_) => TtlPickerSheet(current: _defaultTtl, title: stellarText(context, "Default disappearing timer")),
              );
              if (selected != null) setState(() => _defaultTtl = selected);
            },
          ),

          _SectionHeader(l10n.appLockSection),
          SwitchListTile(
            activeColor: StellarColors.accentBlue,
            secondary: const Icon(Icons.lock_outline,
                color: StellarColors.accentBlue),
            title: Text(stellarText(context, "Require PIN on launch")),
            subtitle: Text(stellarText(
                context,
                "Controls the PIN gate. Biometric lock remains active separately and may use the PIN as fallback.",
              )),
            value: ref.watch(pinRequiredOnOpenProvider),
            onChanged: (value) => _setPinRequirement(value),
          ),
          SwitchListTile(
            activeColor: StellarColors.accentBlue,
            title: Text(stellarText(context, "Biometric / PIN lock")),
            value: biometricLockEnabled,
            onChanged: (v) async {
              final controller = ref.read(appLockControllerProvider);

              if (v) {
                final enabled = await controller.enableBiometricLock();

                if (!mounted) return;

                if (enabled) {
                  ref.read(biometricLockEnabledProvider.notifier).state = true;
                } else {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(stellarText(context, "Biometric authentication was not enabled.")),
                    ),
                  );
                }
              } else {
                final authenticated = await controller.authenticate();

                if (!mounted) return;

                if (!authenticated) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        'Biometric authentication required to disable the lock.',
                      ),
                    ),
                  );
                  return;
                }

                await controller.disableBiometricLock();

                if (!mounted) return;

                ref.read(biometricLockEnabledProvider.notifier).state = false;
              }
            },
          ),

          _SectionHeader(l10n.notificationsSection),
          if (Platform.isAndroid && _edgeSupported)
            SwitchListTile(
              activeColor: StellarColors.accentPurple,
              secondary: const Icon(Icons.auto_awesome,
                  color: StellarColors.accentPurple),
              title: Text(stellarText(context, "Purple edge lighting")),
              subtitle: Text(!_edgeSupported
                  ? 'Requires Android 8 or later'
                  : !_edgePermissionGranted
                      ? 'Optional: grant Display over other apps to flash '
                        'the edges for background/locked-screen messages'
                      : 'Two gentle purple pulses; lock-screen display '
                        'depends on Android and device settings'),
              value: _edgeEnabled,
              onChanged: _edgeSupported && !_edgeLoading
                  ? _toggleEdgeLighting : null,
            ),
          ListTile(
            leading: const Icon(
              Icons.campaign_outlined,
              color: StellarColors.accentPurple,
            ),
            title: Text(stellarText(context, "Broadcasts")),
            subtitle: Text(stellarText(context, "Announcements and attached files")),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => context.push('/broadcasts'),
          ),
          ListTile(
            leading: const Icon(Icons.notifications_outlined, color: StellarColors.accentPurple),
            title: Text(stellarText(context, "Preview level")),
            subtitle: Text(_notificationPreviewLevelLabel(_notificationPreviewLevel)),
            onTap: () => _showPreviewLevelPicker(context),
          ),


        ],
      ),
    );
  }

  String _notificationPreviewLevelLabel(String level) {
    switch (level) {
      case 'full':
        return 'Full preview';
      case 'name-only':
        return 'Sender name only';
      default:
        return 'Silent (no preview)';
    }
  }

  void _showPreviewLevelPicker(BuildContext context) {
    showModalBottomSheet(
      context: context,
      backgroundColor: StellarColors.bgElevated,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: ['full', 'name-only', 'silent']
              .map((level) => RadioListTile<String>(
                    value: level,
                    groupValue: _notificationPreviewLevel,
                    activeColor: StellarColors.accentBlue,
                    title: Text(_notificationPreviewLevelLabel(level)),
                    onChanged: (v) {
                      setState(() => _notificationPreviewLevel = v!);
                      Navigator.pop(sheetContext);
                    },
                  ))
              .toList(),
        ),
      ),
    );
  }

  Future<void> _confirmResetIdentity(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: StellarColors.bgElevated,
        title: Text(stellarText(context, "Reset Identity?")),
        content: const Text(
          'This removes local messages, sessions, identity data, PIN settings, '
          'and local media. Your contacts will need to verify your new identity. '
          'This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(stellarText(context, "Cancel")),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text(
              'Reset',
              style: TextStyle(color: StellarColors.danger),
            ),
          ),
        ],
      ),
    );

    if (confirmed != true || !context.mounted) return;

    try {
      final db = ref.read(databaseProvider);
      final keyStore = ref.read(platformKeyStoreProvider);

      await ReputationService.instance.clearForIdentityReset();
      await ref.read(localNicknameProvider.notifier).clear();
      await db.clearAllLocalData();

      final support = await getApplicationSupportDirectory();
      for (final name in <String>['media', 'profile_photos']) {
        final directory = Directory('${support.path}/$name');
        if (await directory.exists()) {
          await directory.delete(recursive: true);
        }
      }

      await keyStore.wipeAllExceptDatabaseKey();

      ref.invalidate(chatRepositoryProvider);
      ref.invalidate(groupCryptoProvider);
      ref.invalidate(sessionManagerProvider);
      ref.invalidate(identityKeyStoreProvider);
      ref.invalidate(profilePhotoSyncServiceProvider);
      ref.invalidate(profilePhotoServiceProvider);
      ref.invalidate(mediaAttachmentServiceProvider);
      ref.read(isUnlockedProvider.notifier).state = false;

      if (context.mounted) context.go('/onboarding/welcome');
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(stellarFriendlyError(context))),
        );
      }
    } finally {
      if (mounted) {
        ref.read(isUnlockedProvider.notifier).state = false;
      }
    }
  }
}

String _languageName(String code, AppLocalizations l10n) {
  switch (code) {
    case 'mk':
      return l10n.languageMacedonian;
    case 'sq':
      return l10n.languageAlbanian;
    case 'ru':
      return l10n.languageRussian;
    default:
      return l10n.languageEnglish;
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader(this.title);
  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
      child: Text(
        title.toUpperCase(),
        style: const TextStyle(fontSize: 12, color: StellarColors.textSecondary, letterSpacing: 1.0),
      ),
    );
  }
}
