import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' hide Curve;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../../core/crypto/contact_code.dart';
import '../../../core/crypto/directory_signal_adapter.dart';
import '../../../core/storage/contact_trust.dart';
import '../../../core/storage/providers.dart';
import '../../../core/theme/stellar_theme.dart';
import '../../../domain/models/chat.dart';
import '../../../l10n/stellar_translations.dart';
import '../../state/app_providers.dart';
import 'contact_qr_scanner.dart';

Future<void> verifyContact(BuildContext context, String peer,
        {int device = 1, bool allowCamera = true}) =>
    Navigator.of(context).push<void>(MaterialPageRoute(
        builder: (_) => ContactVerificationScreen(
            peer: peer.trim().toLowerCase(),
            device: device,
            allowCamera: allowCamera)));

class VerifyContacts extends ConsumerWidget {
  const VerifyContacts({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Scaffold(
      appBar: AppBar(title: Text(stellarText(context, 'Verify contact'))),
      body: ref.watch(chatListProvider).when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (_, __) =>
                Center(child: Text(stellarFriendlyError(context))),
            data: (all) {
              final chats = all
                  .where((c) =>
                      c.chatType == ChatType.direct &&
                      (c.peerName?.trim().isNotEmpty ?? false))
                  .toList();
              if (chats.isEmpty) {
                return Center(
                    child: Text(stellarText(context, 'No direct chats yet')));
              }
              return ListView.builder(
                  itemCount: chats.length,
                  itemBuilder: (context, i) {
                    final chat = chats[i];
                    return ListTile(
                      leading: const Icon(Icons.qr_code_2),
                      title: Text(chat.displayName),
                      subtitle: Text('@${chat.peerName}'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => verifyContact(context, chat.peerName!,
                          device: chat.peerDeviceId ?? 1),
                    );
                  });
            },
          ),
    );
  }
}

// Read from SQLCipher while the chat is open. The background engine can
// record a key-change event on a different connection.
final _changed = StreamProvider.autoDispose
    .family<bool, (String, int)>((ref, address) async* {
  final db = ref.watch(databaseProvider);
  // Yield on every tick so autoDispose can cancel even without a change.
  while (true) {
    yield db.contactTrust.read(address.$1, address.$2)?.changed ?? false;
    await Future<void>.delayed(const Duration(seconds: 3));
  }
});

class ContactKeyWarning extends ConsumerWidget {
  const ContactKeyWarning(this.peer, this.device, {super.key});
  final String peer;
  final int device;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final addr = (peer.trim().toLowerCase(), device);
    if (ref.watch(_changed(addr)).asData?.value != true) {
      return const SizedBox.shrink();
    }
    return ListTile(
      tileColor: StellarColors.danger.withValues(alpha: 0.15),
      leading: const Icon(Icons.warning_amber, color: StellarColors.danger),
      title: Text(stellarText(context,
          'The key changed. Sending is paused until you verify again.')),
      trailing: const Icon(Icons.chevron_right),
      onTap: () async {
        await verifyContact(context, addr.$1, device: device);
        if (context.mounted) ref.invalidate(_changed(addr));
      },
    );
  }
}

typedef _Review = ({
  int generation,
  String localName,
  Uint8List localKey,
  ContactTrustSnapshot peer,
  ContactCode code
});

class ContactVerificationScreen extends ConsumerStatefulWidget {
  const ContactVerificationScreen(
      {super.key,
      required this.peer,
      required this.device,
      required this.allowCamera});
  final String peer;
  final int device;
  final bool allowCamera;
  @override
  ConsumerState<ContactVerificationScreen> createState() =>
      _VerificationState();
}

class _VerificationState extends ConsumerState<ContactVerificationScreen>
    with WidgetsBindingObserver {
  late Future<_Review?> _review;
  bool _busy = false;
  int _generation = 0;
  ContactTrustSnapshot? _observed;
  Timer? _poll;
  StreamSubscription<void>? _writes;
  Route<dynamic>? _prompt;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _watchTrust();
    _review = _load(++_generation)..ignore();
  }

  void _watchTrust() {
    _writes?.cancel();
    _writes = ref
        .read(databaseProvider)
        .contactTrust
        .changes
        .listen((_) => _refreshIfChanged());
    // SQLCipher update hooks cover this connection only. Android's
    // background engine can also change trust while this screen is open.
    _poll ??=
        Timer.periodic(const Duration(seconds: 2), (_) => _refreshIfChanged());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    _writes?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refreshIfChanged();
  }

  @override
  void didUpdateWidget(ContactVerificationScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.peer != widget.peer || oldWidget.device != widget.device) {
      _reload();
    }
  }

  bool _unchanged(ContactTrustSnapshot? shown) {
    final current = ref
        .read(databaseProvider)
        .contactTrust
        .read(widget.peer, widget.device);
    return shown?.name == current?.name &&
        shown?.deviceId == current?.deviceId &&
        listEquals(shown?.pinned, current?.pinned) &&
        listEquals(shown?.candidate, current?.candidate) &&
        listEquals(shown?.verifiedLocal, current?.verifiedLocal);
  }

  void _refreshIfChanged() {
    if (!mounted || !ref.read(isUnlockedProvider)) return;
    try {
      if (_unchanged(_observed)) return;
    } catch (_) {
      // Stop displaying a verified result when its backing state is unavailable.
    }
    _reload();
  }

  Future<_Review?> _load(int generation, {bool checkDirectory = false}) async {
    if (!ref.read(isUnlockedProvider)) return null;
    final name = ref.read(localNicknameProvider)?.trim().toLowerCase() ?? '';
    final trust = ref.read(databaseProvider).contactTrust;
    final identity = ref.read(identityKeyStoreProvider);
    if (checkDirectory) {
      // User-initiated only. A signed directory bundle is not proof of a
      // person's identity, and can never silently replace a pinned key.
      final remote =
          await ref.read(directoryClientProvider).lookupBundle(widget.peer);
      final bundle = const DirectorySignalAdapter().toPreKeyBundle(remote);
      final prekey = bundle.getSignedPreKey();
      if (remote.nickname.trim().toLowerCase() != widget.peer ||
          remote.deviceId != widget.device ||
          prekey == null ||
          !Curve.verifySignature(bundle.getIdentityKey().publicKey,
              prekey.serialize(), bundle.getSignedPreKeySignature())) {
        throw const FormatException('Invalid contact key');
      }
      if (!mounted ||
          generation != _generation ||
          !ref.read(isUnlockedProvider) ||
          !identical(ref.read(identityKeyStoreProvider), identity)) {
        return null;
      }
      trust.recordDirectoryKey(
          widget.peer, widget.device, bundle.getIdentityKey().serialize());
    }
    final peer = _observed = trust.read(widget.peer, widget.device);
    if (peer == null) return null;
    final localKey =
        (await identity.getIdentityKeyPair()).getPublicKey().serialize();
    // Only public material crosses the isolate boundary.
    final code = await compute(
        _generate, (name, localKey, peer.name, peer.displayed, peer.deviceId));
    if (!mounted || generation != _generation) return null;
    // A different connection can commit between starting and finishing compute.
    if (!_unchanged(peer)) {
      _reload();
      return null;
    }
    return (
      generation: generation,
      localName: name,
      localKey: localKey,
      peer: peer,
      code: code
    );
  }

  static ContactCode _generate(
          (String, Uint8List, String, Uint8List, int) data) =>
      ContactCode.create(
          localName: data.$1,
          localKey: data.$2,
          peerName: data.$3,
          peerKey: data.$4,
          peerDevice: data.$5);

  void _reload({bool online = false}) {
    // Invalidate callbacks immediately, including a dialog or a QR scan
    // still waiting for input. Never dismiss an unrelated route.
    final prompt = _prompt;
    if (prompt != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && prompt.isCurrent) prompt.navigator?.pop();
      });
    }
    setState(() {
      _review = _load(++_generation, checkDirectory: online)..ignore();
    });
  }

  Future<void> _verify(_Review review, {required bool scan}) async {
    if (_busy || review.generation != _generation) return;
    _refreshIfChanged();
    if (review.generation != _generation) return;
    setState(() => _busy = true);
    String t(String source) => stellarText(context, source);
    try {
      if (scan) {
        final value = await Navigator.of(context)
            .push<String>(MaterialPageRoute(builder: (ctx) {
          _prompt = ModalRoute.of(ctx);
          return const ContactQrScanner();
        }));
        if (!mounted || value == null || review.generation != _generation) {
          return;
        }
        if (!review.code.matches(value)) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text(t(
                  'Numbers do not match. Check the contact and try again.'))));
          return;
        }
      } else {
        final confirmed = await showDialog<bool>(
            context: context,
            builder: (ctx) {
              _prompt = ModalRoute.of(ctx);
              return AlertDialog(
                title: Text(t('Confirm verification')),
                content: Text(t('I compared all 60 digits and they match.')),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: Text(t('Cancel'))),
                  FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: Text(t('Confirm verification'))),
                ],
              );
            });
        if (confirmed != true || !mounted) return;
      }
      final manager = ref.read(sessionManagerProvider);
      final ok = await manager.confirmContact(
          review.peer,
          review.localKey,
          () =>
              mounted &&
              review.generation == _generation &&
              ref.read(isUnlockedProvider) &&
              identical(manager, ref.read(sessionManagerProvider)) &&
              ref.read(localNicknameProvider)?.trim().toLowerCase() ==
                  review.localName);
      if (!mounted) return;
      ref.invalidate(_changed((widget.peer, widget.device)));
      // A pin replacement also retires any pending direct messages.
      if (ok && review.peer.changed) ref.invalidate(chatMessagesProvider);
      // Only the live view should report success. A transient success
      // snackbar could outlive a subsequent change of identity.
      if (!ok && ref.read(isUnlockedProvider)) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(t('The keys changed. Compare the new code.'))));
      }
      if (review.generation == _generation) _reload();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(stellarFriendlyError(context))));
      }
    } finally {
      _prompt = null;
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    String t(String source) => stellarText(context, source);
    ref.listen(databaseProvider, (_, __) => _watchTrust());
    ref.listen(identityKeyStoreProvider, (_, __) => _reload());
    ref.listen(localNicknameProvider, (_, __) => _reload());
    ref.listen(isUnlockedProvider, (_, __) => _reload());
    if (!ref.watch(isUnlockedProvider)) return const SizedBox.shrink();
    return Scaffold(
      appBar: AppBar(title: Text(t('Verify contact'))),
      body: FutureBuilder<_Review?>(
          future: _review,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const Center(child: CircularProgressIndicator());
            }
            final review = snapshot.data;
            final verified =
                review != null && review.peer.verifiedFor(review.localKey);
            return Center(
                child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: ListView(padding: const EdgeInsets.all(20), children: [
                Text('@${widget.peer}',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 12),
                if (review == null)
                  Text(
                      snapshot.hasError
                          ? stellarFriendlyError(context)
                          : t('Exchange an encrypted message first.'),
                      textAlign: TextAlign.center)
                else ...[
                  if (review.peer.changed)
                    Text(
                        t('The key changed. Sending is paused until you verify again.'),
                        style: const TextStyle(color: StellarColors.danger)),
                  if (verified)
                    Text(t('Verified on this device'),
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: StellarColors.success)),
                  const SizedBox(height: 12),
                  Center(
                      child: QrImageView(
                          data: review.code.qr,
                          size: 222,
                          backgroundColor: Colors.white,
                          padding: const EdgeInsets.all(18))),
                  const SizedBox(height: 16),
                  SelectableText(
                      [
                        for (var i = 0; i < 60; i += 20)
                          review.code.grouped
                              .split(' ')
                              .skip(i ~/ 5)
                              .take(4)
                              .join(' ')
                      ].join('\n'),
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                          fontFamily: 'monospace', fontSize: 18, height: 1.45)),
                  const SizedBox(height: 12),
                  Text(
                      t('Compare all 60 digits in person or over a separate trusted channel.'),
                      textAlign: TextAlign.center),
                  const SizedBox(height: 12),
                  if (widget.allowCamera && ContactQrScanner.supported)
                    FilledButton.icon(
                        onPressed:
                            _busy ? null : () => _verify(review, scan: true),
                        icon: const Icon(Icons.qr_code_scanner),
                        label: Text(t('Scan contact QR'))),
                  if (!verified)
                    OutlinedButton.icon(
                        onPressed:
                            _busy ? null : () => _verify(review, scan: false),
                        icon: const Icon(Icons.verified_user_outlined),
                        label: Text(t('Both numbers match'))),
                ],
                TextButton.icon(
                    onPressed: _busy ? null : () => _reload(online: true),
                    icon: const Icon(Icons.sync),
                    label: Text(t('Check the current key'))),
              ]),
            ));
          }),
    );
  }
}
