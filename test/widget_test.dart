import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:postq/main.dart';
import 'package:postq/src/rust/api/messenger.dart';
import 'package:postq/src/services/local_stt_service.dart';
import 'package:postq/src/services/voice_audio_service.dart';
import 'package:postq/src/state/messenger_controller.dart';

class _FakeBackend implements MessengerBackend {
  final _events = StreamController<UiEvent>.broadcast();
  final List<UiContact> _contacts = [];
  final Map<String, List<UiMessage>> _messages = {};

  @override
  Future<String> initNode({
    required String displayName,
    required String dbPath,
    required bool useRelays,
  }) async =>
      'peer-self';

  @override
  Future<String> getInviteCode() async => 'postq1:FAKE_INVITE_CODE';

  @override
  Future<UiContact> acceptInvite({required String inviteCode}) async {
    const contact = UiContact(
      peerId: 'peer-friend',
      displayName: 'Alex',
      safetyNumber: '12345 67890 11111 22222 33333 44444 '
          '55555 66666 77777 88888 99999 00000',
    );
    _contacts.add(contact);
    _messages[contact.peerId] = [];
    return contact;
  }

  @override
  Future<List<UiContact>> listContacts() async => _contacts;

  @override
  Future<List<UiMessage>> getMessages({required String peerId}) async =>
      _messages[peerId] ?? [];

  @override
  Future<void> updateMessageTranscript({
    required String messageId,
    required String transcript,
    required String lang,
  }) async {}

  @override
  Future<UiMessage> sendTextMessage({
    required String peerId,
    required String text,
  }) async {
    final msg = UiMessage(
      id: 'm-${DateTime.now().microsecondsSinceEpoch}',
      peerId: peerId,
      isOutgoing: true,
      kind: 'text',
      text: text,
      timestampMs: DateTime.now().millisecondsSinceEpoch,
    );
    _messages.putIfAbsent(peerId, () => []).add(msg);
    return msg;
  }

  @override
  Future<UiMessage> sendVoiceMessage({
    required String peerId,
    required String transcript,
    required String lang,
    required int durationMs,
    required String audioMime,
    required List<int> audioBytes,
  }) async {
    final msg = UiMessage(
      id: 'v-${DateTime.now().microsecondsSinceEpoch}',
      peerId: peerId,
      isOutgoing: true,
      kind: 'voice',
      text: transcript,
      lang: lang,
      durationMs: durationMs,
      audioMime: audioMime,
      audioBytes: Uint8List.fromList(audioBytes),
      timestampMs: DateTime.now().millisecondsSinceEpoch,
    );
    _messages.putIfAbsent(peerId, () => []).add(msg);
    return msg;
  }

  @override
  Stream<UiEvent> subscribeEvents() => _events.stream;
}

class _FakeVoiceAudioService extends ChangeNotifier
    implements VoiceAudioService {
  bool _recording = false;

  @override
  bool get isRecording => _recording;
  @override
  int get elapsedMs => 2400;
  @override
  List<double> get liveBars => const [0.4, 0.7, 0.5];
  @override
  String? get playingMessageId => null;
  @override
  double get playbackProgress => 0.0;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<void> startRecording() async {
    _recording = true;
    notifyListeners();
  }

  @override
  Future<RecordedVoiceNote?> stopRecording() async {
    _recording = false;
    notifyListeners();
    return RecordedVoiceNote(
      wavBytes: Uint8List.fromList([0, 1, 2, 3]),
      durationMs: 2400,
    );
  }

  @override
  Future<void> cancelRecording() async {
    _recording = false;
    notifyListeners();
  }

  @override
  Future<void> togglePlayback({
    required String messageId,
    required Uint8List audioBytes,
    String? mimeType,
  }) async {}

  @override
  Future<void> stopPlayback() async {}
}

class _FakeLocalSttService extends ChangeNotifier implements LocalSttService {
  @override
  WhisperModelSize get selectedModel => WhisperModelSize.small;
  @override
  bool get isModelReady => true;
  @override
  bool get isDownloading => false;
  @override
  double get downloadProgress => 1.0;
  @override
  String? get statusMessage => 'Ready';

  @override
  Future<void> setSelectedModel(WhisperModelSize size) async {}

  @override
  Future<bool> checkModelInstalled() async => true;

  @override
  Future<void> downloadModel() async {}

  @override
  Future<String> transcribeWavBytes(
    Uint8List wavBytes, {
    required String lang,
  }) async =>
      'Hello from offline Whisper!';
}

void main() {
  testWidgets(
      'Full PostQ flow: pair, send text, record & transcribe voice, view safety number',
      (WidgetTester tester) async {
    final controller = MessengerController(
      backend: _FakeBackend(),
      audioService: _FakeVoiceAudioService(),
      sttService: _FakeLocalSttService(),
    );
    await controller.start(
      displayName: 'Sam',
      customDbPath: ':memory:',
      useRelays: false,
    );

    await tester.pumpWidget(PostQApp(controller: controller));
    await tester.pumpAndSettle();

    // 1. Chats screen shows Note to Self out of the box
    expect(find.text('PostQ'), findsOneWidget);
    expect(find.text('Note to Self'), findsOneWidget);

    // 2. Pair a friend via Add Friend sheet
    await tester.tap(find.byIcon(Icons.person_add_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add Friend'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'postq1:FRIEND');
    await tester.tap(find.text('Connect'));
    await tester.pumpAndSettle();

    // 3. Send a text message
    expect(find.text('Alex'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Hey Alex!');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pumpAndSettle();
    expect(find.text('Hey Alex!'), findsOneWidget);

    // 4. Record a voice note -> auto-transcribes offline -> send voice bubble
    await tester.tap(find.byIcon(Icons.mic_none_rounded));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.check_rounded));
    await tester.pumpAndSettle();
    expect(find.text('Hello from offline Whisper!'), findsOneWidget);

    await tester.tap(find.text('Send Voice'));
    await tester.pumpAndSettle();
    expect(find.text('Hello from offline Whisper!'), findsOneWidget);

    // 5. Open Contact Info and verify Safety Number + Offline Model status
    await tester.tap(find.byIcon(Icons.info_outline_rounded));
    await tester.pumpAndSettle();
    expect(find.text('Safety Number'), findsOneWidget);
    expect(find.text('12345'), findsOneWidget);
    await tester.drag(find.byType(ListView), const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(find.text('Ready offline'), findsOneWidget);
  });
}
