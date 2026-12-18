import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:postq/src/rust/api/messenger.dart';
import 'package:postq/src/screens/chat_screen.dart';
import 'package:postq/src/screens/qr_scanner_screen.dart';
import 'package:postq/src/state/messenger_controller.dart';
import 'package:qr_flutter/qr_flutter.dart';

class ChatsScreen extends StatelessWidget {
  const ChatsScreen({super.key, required this.controller});

  final MessengerController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final contacts = controller.contacts;
        final theme = Theme.of(context);

        return Scaffold(
          appBar: AppBar(
            title: const Text(
              'PostQ',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
            actions: [
              IconButton(
                tooltip: 'Add friend',
                icon: const Icon(Icons.person_add_outlined),
                onPressed: () => _showAddFriendSheet(context),
              ),
            ],
          ),
          body: contacts.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 32),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.chat_bubble_outline_rounded,
                          size: 56,
                          color: theme.colorScheme.outline,
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'No conversations yet',
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'Share your invite or paste a friend’s invite to start a private chat.',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 24),
                        FilledButton.icon(
                          onPressed: () => _showAddFriendSheet(context),
                          icon: const Icon(Icons.qr_code_2_rounded),
                          label: const Text('Add Friend'),
                        ),
                      ],
                    ),
                  ),
                )
              : ListView.separated(
                  itemCount: contacts.length,
                  separatorBuilder: (_, _) => const Divider(
                    height: 1,
                    indent: 76,
                  ),
                  itemBuilder: (context, index) {
                    final contact = contacts[index];
                    final lastMsg = controller.lastMessageFor(contact.peerId);
                    return _ContactTile(
                      contact: contact,
                      lastMessage: lastMsg,
                      onTap: () {
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => ChatScreen(
                              controller: controller,
                              contact: contact,
                            ),
                          ),
                        );
                      },
                    );
                  },
                ),
          floatingActionButton: contacts.isEmpty
              ? null
              : FloatingActionButton(
                  onPressed: () => _showAddFriendSheet(context),
                  tooltip: 'Add friend',
                  child: const Icon(Icons.edit_outlined),
                ),
        );
      },
    );
  }

  void _showAddFriendSheet(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => _AddFriendSheet(controller: controller),
    );
  }
}

class _ContactTile extends StatelessWidget {
  const _ContactTile({
    required this.contact,
    required this.lastMessage,
    required this.onTap,
  });

  final UiContact contact;
  final UiMessage? lastMessage;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isNoteToSelf =
        contact.peerId == MessengerController.noteToSelfPeerId;
    final initial = contact.displayName.isNotEmpty
        ? contact.displayName[0].toUpperCase()
        : '?';

    Widget subtitle;
    if (lastMessage == null) {
      subtitle = Text(
        'Say hello',
        style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
      );
    } else if (lastMessage!.kind == 'voice') {
      subtitle = Row(
        children: [
          Icon(
            Icons.mic_none_rounded,
            size: 16,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              lastMessage!.text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
            ),
          ),
        ],
      );
    } else {
      subtitle = Text(
        lastMessage!.text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
      );
    }

    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: CircleAvatar(
        radius: 24,
        backgroundColor: theme.colorScheme.primaryContainer,
        foregroundColor: theme.colorScheme.onPrimaryContainer,
        child: isNoteToSelf
            ? const Icon(Icons.bookmark_outline_rounded, size: 22)
            : Text(
                initial,
                style:
                    const TextStyle(fontWeight: FontWeight.w600, fontSize: 18),
              ),
      ),
      title: Text(
        contact.displayName,
        style: const TextStyle(fontWeight: FontWeight.w600),
      ),
      subtitle: subtitle,
      trailing: lastMessage != null
          ? Text(
              _formatTime(lastMessage!.timestampMs.toInt()),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            )
          : null,
      onTap: onTap,
    );
  }

  String _formatTime(int timestampMs) {
    final dt = DateTime.fromMillisecondsSinceEpoch(timestampMs);
    final h = dt.hour.toString().padLeft(2, '0');
    final m = dt.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }
}

class _AddFriendSheet extends StatefulWidget {
  const _AddFriendSheet({required this.controller});

  final MessengerController controller;

  @override
  State<_AddFriendSheet> createState() => _AddFriendSheetState();
}

class _AddFriendSheetState extends State<_AddFriendSheet> {
  final _inviteController = TextEditingController();
  String? _myInviteCode;
  bool _loadingInvite = true;
  bool _connecting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadInvite();
  }

  Future<void> _loadInvite() async {
    try {
      final code = await widget.controller.createInviteCode();
      if (!mounted) return;
      setState(() {
        _myInviteCode = code;
        _loadingInvite = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loadingInvite = false;
      });
    }
  }

  Future<void> _connect() async {
    final code = _inviteController.text.trim();
    if (code.isEmpty) return;

    setState(() {
      _connecting = true;
      _error = null;
    });

    try {
      final contact = await widget.controller.acceptInvite(code);
      if (!mounted) return;
      Navigator.of(context).pop();
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ChatScreen(
            controller: widget.controller,
            contact: contact,
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Could not connect: $e';
        _connecting = false;
      });
    }
  }

  @override
  void dispose() {
    _inviteController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return DefaultTabController(
      length: 2,
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(20, 0, 20, 24 + bottomInset),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const TabBar(
              tabs: [
                Tab(text: 'My Invite'),
                Tab(text: 'Add Friend'),
              ],
            ),
            const SizedBox(height: 16),
            SizedBox(
              height: 320,
              child: TabBarView(
                children: [
                  // Tab 1: My QR + Copy Invite
                  Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (_loadingInvite)
                        const CircularProgressIndicator()
                      else if (_myInviteCode != null) ...[
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: QrImageView(
                            data: _myInviteCode!,
                            version: QrVersions.auto,
                            size: 185,
                            backgroundColor: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'Share this invite with a friend to connect directly.',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 12),
                        FilledButton.tonalIcon(
                          onPressed: () {
                            Clipboard.setData(
                              ClipboardData(text: _myInviteCode!),
                            );
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('Invite code copied'),
                              ),
                            );
                          },
                          icon: const Icon(Icons.copy_rounded, size: 18),
                          label: const Text('Copy Invite Code'),
                        ),
                      ] else
                        Text(
                          _error ?? 'Unable to generate invite',
                          style: TextStyle(color: theme.colorScheme.error),
                        ),
                    ],
                  ),
                  // Tab 2: Scan or Paste Friend's Invite
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) ...[
                        FilledButton.tonalIcon(
                          onPressed: _connecting
                              ? null
                              : () async {
                                  final scanned =
                                      await Navigator.of(context).push<String>(
                                    MaterialPageRoute<String>(
                                      builder: (_) => const QrScannerScreen(),
                                    ),
                                  );
                                  if (scanned != null && mounted) {
                                    _inviteController.text = scanned;
                                    await _connect();
                                  }
                                },
                          icon: const Icon(Icons.qr_code_scanner_rounded),
                          label: const Text('Scan QR Code'),
                        ),
                        const SizedBox(height: 12),
                      ],
                      Text(
                        'Or paste your friend’s invite code',
                        style: theme.textTheme.titleSmall,
                      ),
                      const SizedBox(height: 10),
                      TextField(
                        controller: _inviteController,
                        minLines: 3,
                        maxLines: 5,
                        decoration: InputDecoration(
                          hintText: 'postq1:...',
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                        ),
                      ),
                      if (_error != null) ...[
                        const SizedBox(height: 8),
                        Text(
                          _error!,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.error,
                          ),
                        ),
                      ],
                      const SizedBox(height: 16),
                      FilledButton(
                        onPressed: _connecting ? null : _connect,
                        child: _connecting
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Text('Connect'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
