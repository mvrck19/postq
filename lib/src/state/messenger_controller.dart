import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:postq/src/rust/api/messenger.dart' as rust;
import 'package:postq/src/services/local_stt_service.dart';
import 'package:postq/src/services/native_speech_service.dart';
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
  Future<void> updateMessageTranscript({
    required String messageId,
    required String transcript,
    required String lang,
  });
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
  Future<void> updateMessageTranscript({
    required String messageId,
    required String transcript,
    required String lang,
  }) =>
      rust.updateMessageTranscript(
        messageId: messageId,
        transcript: transcript,
        lang: lang,
      );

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
  static const String noteToSelfPeerId = '__note_to_self__';
  static const rust.UiContact noteToSelfContact = rust.UiContact(
    peerId: noteToSelfPeerId,
    displayName: 'Note to Self',
    safetyNumber: 'LOCAL DEVICE ONLY',
  );

  MessengerController({
    MessengerBackend? backend,
    VoiceAudioService? audioService,
    LocalSttService? sttService,
    NativeSpeechService? nativeSpeechService,
  })  : _backend = backend ?? RustMessengerBackend(),
        audio = audioService ?? VoiceAudioService(),
        stt = sttService ?? LocalSttService(),
        nativeSpeech = nativeSpeechService ?? NativeSpeechService();

  final MessengerBackend _backend;
  final VoiceAudioService audio;
  final LocalSttService stt;
  final NativeSpeechService nativeSpeech;

  bool _isReady = false;
  bool _isStarting = false;
  String? _error;
  String _displayName = '';
  String _myPeerId = '';
  String _transcriptionLang = 'auto';

  final List<rust.UiContact> _contacts = [];
  final Map<String, List<rust.UiMessage>> _messagesByPeer = {};
  final Set<String> _transcribingMessageIds = {};
  StreamSubscription<rust.UiEvent>? _eventSub;

  bool get isReady => _isReady;
  bool get isStarting => _isStarting;
  String? get error => _error;
  String get displayName => _displayName;
  String get myPeerId => _myPeerId;
  String get transcriptionLang => _transcriptionLang;
  List<rust.UiContact> get contacts =>
      List.unmodifiable([noteToSelfContact, ..._contacts]);

  bool isTranscribingMessage(String messageId) =>
      _transcribingMessageIds.contains(messageId);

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
    if (peerId == noteToSelfPeerId) {
      _messagesByPeer.putIfAbsent(peerId, () => []);
      notifyListeners();
      return;
    }
    final msgs = await _backend.getMessages(peerId: peerId);
    _messagesByPeer[peerId] = List.of(msgs);
    notifyListeners();
  }

  Future<void> sendText(String peerId, String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    if (peerId == noteToSelfPeerId) {
      _appendMessage(
        rust.UiMessage(
          id: 'note-${DateTime.now().microsecondsSinceEpoch}',
          peerId: peerId,
          isOutgoing: true,
          kind: 'text',
          text: trimmed,
          timestampMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      return;
    }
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
    if (peerId == noteToSelfPeerId) {
      _appendMessage(
        rust.UiMessage(
          id: 'note-v-${DateTime.now().microsecondsSinceEpoch}',
          peerId: peerId,
          isOutgoing: true,
          kind: 'voice',
          text: transcript,
          lang: lang,
          durationMs: durationMs,
          audioMime: audioMime,
          audioBytes: Uint8List.fromList(audioBytes),
          timestampMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      return;
    }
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

  Future<void> transcribeMessage(rust.UiMessage message) async {
    final bytes = message.audioBytes;
    if (bytes == null || bytes.isEmpty) return;
    if (_transcribingMessageIds.contains(message.id)) return;

    _transcribingMessageIds.add(message.id);
    notifyListeners();

    try {
      if (!await stt.checkModelInstalled()) {
        await stt.downloadModel();
      }
      final lang = _transcriptionLang;
      final transcript = await stt.transcribeWavBytes(bytes, lang: lang);
      final finalText = transcript.trim().isEmpty
          ? '(No speech detected)'
          : transcript.trim();

      if (message.peerId != noteToSelfPeerId) {
        await _backend.updateMessageTranscript(
          messageId: message.id,
          transcript: finalText,
          lang: lang,
        );
      }

      final list = _messagesByPeer[message.peerId];
      if (list != null) {
        final idx = list.indexWhere((m) => m.id == message.id);
        if (idx >= 0) {
          list[idx] = rust.UiMessage(
            id: message.id,
            peerId: message.peerId,
            isOutgoing: message.isOutgoing,
            kind: message.kind,
            text: finalText,
            lang: lang,
            durationMs: message.durationMs,
            audioMime: message.audioMime,
            audioBytes: message.audioBytes,
            timestampMs: message.timestampMs,
          );
        }
      }
    } finally {
      _transcribingMessageIds.remove(message.id);
      notifyListeners();
    }
  }

  void _handleEvent(rust.UiEvent event) {
    if (event.eventType == 'peer_paired' && event.contact != null) {
      _upsertContact(event.contact!);
    } else if (event.eventType == 'message_received' && event.message != null) {
      final msg = event.message!;
      _appendMessage(msg);
      if (msg.kind == 'voice' &&
          msg.audioBytes != null &&
          (msg.text.trim().isEmpty || msg.text == 'Voice message')) {
        unawaited(_autoTranscribeIfReady(msg));
      }
    }
  }

  Future<void> _autoTranscribeIfReady(rust.UiMessage msg) async {
    try {
      if (await stt.checkModelInstalled()) {
        await transcribeMessage(msg);
      }
    } catch (_) {}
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
    nativeSpeech.dispose();
    super.dispose();
  }
}
