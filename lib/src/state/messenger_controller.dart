import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:postq/src/rust/api/messenger.dart' as rust;
import 'package:postq/src/services/local_stt_service.dart';
import 'package:postq/src/services/voice_audio_service.dart';

/// Abstract backend so the UI can run against the live Rust core or a mock in widget tests.
abstract class MessengerBackend {
  Future<String> initNode({
    required String displayName,
    required String dbPath,
    required bool useRelays,
  });
  Future<String> getInviteCode();
  Future<rust.UiContact> acceptInvite({required String inviteCode});
  Future<List<rust.UiContact>> listContacts();
  Future<List<rust.UiMessage>> getMessages({required String peerId});
  Future<rust.UiMessage> sendTextMessage({
    required String peerId,
    required String text,
  });
  Future<rust.UiMessage> sendVoiceMessage({
    required String peerId,
    required String transcript,
    required String lang,
    required int durationMs,
    required String audioMime,
    required List<int> audioBytes,
  });
  Stream<rust.UiEvent> subscribeEvents();
}

class RustMessengerBackend implements MessengerBackend {
  @override
  Future<String> initNode({
    required String displayName,
    required String dbPath,
    required bool useRelays,
  }) =>
      rust.initNode(
        displayName: displayName,
        dbPath: dbPath,
        useRelays: useRelays,
      );

  @override
  Future<String> getInviteCode() => rust.getInviteCode();

  @override
  Future<rust.UiContact> acceptInvite({required String inviteCode}) =>
      rust.acceptInvite(inviteCode: inviteCode);

  @override
  Future<List<rust.UiContact>> listContacts() => rust.listContacts();

  @override
  Future<List<rust.UiMessage>> getMessages({required String peerId}) =>
      rust.getMessages(peerId: peerId);

  @override
  Future<rust.UiMessage> sendTextMessage({
    required String peerId,
    required String text,
  }) =>
      rust.sendTextMessage(peerId: peerId, text: text);

  @override
  Future<rust.UiMessage> sendVoiceMessage({
    required String peerId,
    required String transcript,
    required String lang,
    required int durationMs,
    required String audioMime,
    required List<int> audioBytes,
  }) =>
      rust.sendVoiceMessage(
        peerId: peerId,
        transcript: transcript,
        lang: lang,
        durationMs: durationMs,
        audioMime: audioMime,
        audioBytes: audioBytes,
      );

  @override
  Stream<rust.UiEvent> subscribeEvents() => rust.subscribeEvents();
}

class MessengerController extends ChangeNotifier {
  MessengerController({
    MessengerBackend? backend,
    VoiceAudioService? audioService,
    LocalSttService? sttService,
  })  : _backend = backend ?? RustMessengerBackend(),
        audio = audioService ?? VoiceAudioService(),
        stt = sttService ?? LocalSttService();

  final MessengerBackend _backend;
  final VoiceAudioService audio;
  final LocalSttService stt;

  bool _isReady = false;
  bool _isStarting = false;
  String? _error;
  String _displayName = '';
  String _myPeerId = '';
  String _transcriptionLang = 'en-US';

  final List<rust.UiContact> _contacts = [];
  final Map<String, List<rust.UiMessage>> _messagesByPeer = {};
  StreamSubscription<rust.UiEvent>? _eventSub;

  bool get isReady => _isReady;
  bool get isStarting => _isStarting;
  String? get error => _error;
  String get displayName => _displayName;
  String get myPeerId => _myPeerId;
  String get transcriptionLang => _transcriptionLang;
  List<rust.UiContact> get contacts => List.unmodifiable(_contacts);

  List<rust.UiMessage> messagesFor(String peerId) =>
      List.unmodifiable(_messagesByPeer[peerId] ?? const []);

  rust.UiMessage? lastMessageFor(String peerId) {
    final list = _messagesByPeer[peerId];
    if (list == null || list.isEmpty) return null;
    return list.last;
  }

  void setTranscriptionLang(String lang) {
    _transcriptionLang = lang;
    notifyListeners();
  }

  Future<void> start({
    required String displayName,
    String? customDbPath,
    bool useRelays = true,
  }) async {
    _isStarting = true;
    _error = null;
    notifyListeners();

    try {
      String dbPath;
      if (customDbPath != null) {
        dbPath = customDbPath;
      } else {
        final dir = await getApplicationDocumentsDirectory();
        dbPath = '${dir.path}${Platform.pathSeparator}postq.sqlite3';
      }

      _myPeerId = await _backend.initNode(
        displayName: displayName,
        dbPath: dbPath,
        useRelays: useRelays,
      );
      _displayName = displayName;

      final existing = await _backend.listContacts();
      _contacts
        ..clear()
        ..addAll(existing);
      for (final c in existing) {
        _messagesByPeer[c.peerId] =
            List.of(await _backend.getMessages(peerId: c.peerId));
      }

      await _eventSub?.cancel();
      _eventSub = _backend.subscribeEvents().listen(_handleEvent);

      _isReady = true;
    } catch (e) {
      _error = e.toString();
    } finally {
      _isStarting = false;
      notifyListeners();
    }
  }

  Future<String> createInviteCode() => _backend.getInviteCode();

  Future<rust.UiContact> acceptInvite(String inviteCode) async {
    final contact = await _backend.acceptInvite(inviteCode: inviteCode);
    _upsertContact(contact);
    return contact;
  }

  Future<void> loadMessages(String peerId) async {
    final msgs = await _backend.getMessages(peerId: peerId);
    _messagesByPeer[peerId] = List.of(msgs);
    notifyListeners();
  }

  Future<void> sendText(String peerId, String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final msg = await _backend.sendTextMessage(peerId: peerId, text: trimmed);
    _appendMessage(msg);
  }

  Future<void> sendVoice({
    required String peerId,
    required String transcript,
    required String lang,
    required int durationMs,
    required String audioMime,
    required List<int> audioBytes,
  }) async {
    final msg = await _backend.sendVoiceMessage(
      peerId: peerId,
      transcript: transcript,
      lang: lang,
      durationMs: durationMs,
      audioMime: audioMime,
      audioBytes: audioBytes,
    );
    _appendMessage(msg);
  }

  void _handleEvent(rust.UiEvent event) {
    if (event.eventType == 'peer_paired' && event.contact != null) {
      _upsertContact(event.contact!);
    } else if (event.eventType == 'message_received' && event.message != null) {
      _appendMessage(event.message!);
    }
  }

  void _upsertContact(rust.UiContact contact) {
    final idx = _contacts.indexWhere((c) => c.peerId == contact.peerId);
    if (idx >= 0) {
      _contacts[idx] = contact;
    } else {
      _contacts.add(contact);
    }
    _messagesByPeer.putIfAbsent(contact.peerId, () => []);
    notifyListeners();
  }

  void _appendMessage(rust.UiMessage message) {
    final list = _messagesByPeer.putIfAbsent(message.peerId, () => []);
    if (!list.any((m) => m.id == message.id)) {
      list.add(message);
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _eventSub?.cancel();
    audio.dispose();
    stt.dispose();
    super.dispose();
  }
}
