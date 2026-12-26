import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../domain/models/call_session.dart';
import '../presentation/state/app_providers.dart';

import '../presentation/screens/splash/splash_screen.dart';
import '../presentation/screens/onboarding/welcome_screen.dart';
import '../presentation/screens/onboarding/identity_creation_screen.dart';
import '../presentation/screens/onboarding/choose_nickname_screen.dart';
import '../presentation/screens/onboarding/recovery_setup_screen.dart';
import '../presentation/screens/onboarding/recovery_restore_screen.dart';
import '../presentation/screens/onboarding/app_lock_setup_screen.dart';
import '../presentation/screens/onboarding/pin_unlock_screen.dart';
import '../presentation/screens/chat_list/chat_list_screen.dart';
import '../presentation/screens/chat/chat_screen.dart';
import '../presentation/screens/desktop/windows_desktop_chat_shell.dart';
import '../presentation/screens/calls/voice_call_screen.dart';
import '../presentation/screens/calls/video_call_screen.dart';
import '../presentation/screens/calls/group_call_screen.dart';
import '../presentation/screens/settings/settings_screen.dart';
import '../presentation/screens/profile/profile_screen.dart';
import '../presentation/screens/groups/group_management_screen.dart';
import '../presentation/screens/groups/new_group_screen.dart';
import '../presentation/screens/security/security_center_screen.dart';
import '../presentation/screens/moderation/moderation_room_screen.dart';
import '../presentation/screens/moderation/broadcast_inbox_screen.dart';
import '../presentation/screens/share/share_target_screen.dart';
import '../core/sharing/shared_content_item.dart';

final appRouterProvider = Provider<GoRouter>((ref) {
  final router = GoRouter(
    initialLocation: '/splash',
    redirect: (context, state) {
      final path = state.uri.path;
      // A verified incoming call is the only route allowed while locked.
      // Never expose chats or settings, and never trust the URI alone:
      // the live authenticated offer must match the active session.
      if (path.startsWith('/call/') &&
          state.uri.queryParameters['incoming'] == '1') {
        final nickname = ref.read(localNicknameProvider);
        if (nickname != null && nickname.isNotEmpty) {
          final coordinator = ref.read(callCoordinatorProvider);
          final session = coordinator.activeSession;
          final offer = coordinator.incomingOffer;
          if (session != null &&
              session.state != CallState.ended &&
              session.state != CallState.failed &&
              offer?.type == 'offer' &&
              offer?.session.callId == session.callId) {
            final kind = session.kind == CallKind.video ? 'video' : 'voice';
            final allowedPath =
                '/call/$kind/${Uri.encodeComponent(session.localChatId)}';
            if (path == allowedPath) return null;
          }
        }
      }
      // Onboarding is not private content. In particular, recovery and
      // initial PIN creation must never be redirected to PIN unlock.
      if (path == '/splash') return null;
      final currentNickname = ref.read(localNicknameProvider);
      if (path == '/onboarding/restore' && currentNickname != null) {
        return ref.read(isUnlockedProvider) ? '/chats' : '/unlock';
      }
      if (path == '/onboarding/recovery' &&
          currentNickname != null &&
          !ref.read(pinSetupRequiredProvider) &&
          !ref.read(isUnlockedProvider)) {
        return '/unlock';
      }
      if (path == '/onboarding/app-lock' &&
          !ref.read(pinSetupRequiredProvider) &&
          ref.read(localNicknameProvider) != null &&
          !ref.read(isUnlockedProvider)) {
        return '/unlock';
      }
      if (path.startsWith('/onboarding/')) return null;

      // A newly registered account may have a nickname but no PIN yet.
      // Do not display an unlock prompt for a PIN that does not exist.
      if (ref.read(pinSetupRequiredProvider)) {
        return path == '/onboarding/app-lock' ? null : '/onboarding/app-lock';
      }

      if (ref.read(isUnlockedProvider)) return null;
      if (path == '/unlock') return null;
      if (path.startsWith('/call/')) {
        final nickname = ref.read(localNicknameProvider);
        if (nickname != null && nickname.isNotEmpty) {
          final session = ref.read(callCoordinatorProvider).activeSession;
          if (session != null && session.state != CallState.ended && session.state != CallState.failed &&
              state.uri.queryParameters['incoming'] == '1') {
            final kind = session.kind == CallKind.video ? 'video' : 'voice';
            final allowedPath = '/call/$kind/${Uri.encodeComponent(session.localChatId)}';
            if (path == allowedPath) return null;
          }
        }
      }
      return '/unlock';
    },
    routes: [
      GoRoute(path: '/splash', builder: (c, s) => const SplashScreen()),
      GoRoute(path: '/onboarding/welcome', builder: (c, s) => const WelcomeScreen()),
      GoRoute(path: '/onboarding/identity', builder: (c, s) => const IdentityCreationScreen()),
      GoRoute(path: '/onboarding/nickname', builder: (c, s) => const ChooseNicknameScreen()),
      GoRoute(path: '/onboarding/recovery', builder: (c, s) => const RecoverySetupScreen()),
      GoRoute(path: '/onboarding/restore', builder: (c, s) => const RecoveryRestoreScreen()),
      GoRoute(
        path: '/settings/recovery',
        builder: (c, s) => Platform.isWindows
            ? const WindowsDesktopChatShell(
                mainContent: RecoverySetupScreen(isOnboarding: false),
              )
            : const RecoverySetupScreen(isOnboarding: false),
      ),
      GoRoute(path: '/onboarding/app-lock', builder: (c, s) => const AppLockSetupScreen()),
      GoRoute(path: '/unlock', builder: (c, s) => const PinUnlockScreen()),
      GoRoute(
        path: '/chats',
        builder: (c, s) => Platform.isWindows
            ? const WindowsDesktopChatShell()
            : const ChatListScreen(),
      ),
      GoRoute(
        path: '/share',
        builder: (c, s) => ShareTargetScreen(
          items: s.extra is List<SharedContentItem>
              ? s.extra as List<SharedContentItem>
              : const <SharedContentItem>[],
        ),
      ),
      GoRoute(
        path: '/chat/:chatId',
        builder: (c, s) => Platform.isWindows
            ? WindowsDesktopChatShell(
                chatId: s.pathParameters['chatId'],
              )
            : ChatScreen(chatId: s.pathParameters['chatId']!),
      ),
      GoRoute(
        path: '/call/voice/:chatId',
        builder: (c, s) => VoiceCallScreen(
          chatId: s.pathParameters['chatId']!,
          incoming: s.uri.queryParameters['incoming'] == '1',
        ),
      ),
      GoRoute(
        path: '/call/video/:chatId',
        builder: (c, s) => VideoCallScreen(
          chatId: s.pathParameters['chatId']!,
          incoming: s.uri.queryParameters['incoming'] == '1',
        ),
      ),
      GoRoute(
        path: '/group/call/:chatId',
        builder: (c, s) => GroupCallScreen(
          chatId: s.pathParameters['chatId']!,
          incoming: s.uri.queryParameters['incoming'] == '1',
          video: s.uri.queryParameters['video'] == '1',
        ),
      ),
      GoRoute(
        path: '/settings',
        builder: (c, s) => Platform.isWindows
            ? const WindowsDesktopChatShell(
                mainContent: SettingsScreen(),
              )
            : const SettingsScreen(),
      ),
      GoRoute(
        path: '/profile/:userId',
        builder: (c, s) => Platform.isWindows
            ? WindowsDesktopChatShell(
                mainContent: ProfileScreen(
                  userId: s.pathParameters['userId']!,
                ),
              )
            : ProfileScreen(userId: s.pathParameters['userId']!),
      ),
      GoRoute(
        path: '/group/:chatId/manage',
        builder: (c, s) {
          final chatId = s.pathParameters['chatId']!;
          final screen = GroupManagementScreen(chatId: chatId);
          return Platform.isWindows
              ? WindowsDesktopChatShell(
                  chatId: chatId,
                  mainContent: screen,
                )
              : screen;
        },
      ),
      GoRoute(
        path: '/group/new',
        builder: (c, s) => Platform.isWindows
            ? const WindowsDesktopChatShell(mainContent: NewGroupScreen())
            : const NewGroupScreen(),
      ),
      GoRoute(
        path: '/security',
        builder: (c, s) {
          final screen = SecurityCenterScreen(
            openWanted: s.uri.queryParameters['wanted'] == '1',
            wantedChallengeId: s.uri.queryParameters['challengeId'],
          );
          return Platform.isWindows
              ? WindowsDesktopChatShell(mainContent: screen)
              : screen;
        },
      ),
      GoRoute(
        path: '/moderation',
        builder: (c, s) => Platform.isWindows
            ? const WindowsDesktopChatShell(
                mainContent: ModerationRoomScreen(),
              )
            : const ModerationRoomScreen(),
      ),
      GoRoute(
        path: '/broadcasts',
        builder: (c, s) => Platform.isWindows
            ? const WindowsDesktopChatShell(
                mainContent: BroadcastInboxScreen(),
              )
            : const BroadcastInboxScreen(),
      ),
    ],
  );
  ref.listen<bool>(isUnlockedProvider, (previous, next) => router.refresh());
  ref.onDispose(router.dispose);
  return router;
});
