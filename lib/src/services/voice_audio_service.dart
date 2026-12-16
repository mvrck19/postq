import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:postq/src/rust/api/messenger.dart' as rust;

class RecordedVoiceNote {
  const RecordedVoiceNote({
    required this.wavBytes,
    required this.durationMs,
  });

  final Uint8List wavBytes;
  final int durationMs;
}

/// Handles pure-Rust in-memory 16kHz mono PCM WAV microphone recording
/// (via cpal + hound) and in-memory voice playback (via audioplayers).
class VoiceAudioService extends ChangeNotifier {
  VoiceAudioService() {
    _player.onPositionChanged.listen((pos) {
      if (_totalDuration.inMilliseconds > 0) {
        _playbackProgress =
            (pos.inMilliseconds / _totalDuration.inMilliseconds).clamp(0.0, 1.0);
        notifyListeners();
      }
    });
    _player.onDurationChanged.listen((dur) {
      _totalDuration = dur;
    });
    _player.onPlayerComplete.listen((_) {
      _playingMessageId = null;
      _playbackProgress = 0.0;
      notifyListeners();
    });
  }

  final AudioPlayer _player = AudioPlayer();

  bool _isRecording = false;
  DateTime? _recordingStartedAt;
  Timer? _tickTimer;
  int _elapsedMs = 0;
  final List<double> _liveBars = [];

  String? _playingMessageId;
  double _playbackProgress = 0.0;
  Duration _totalDuration = Duration.zero;

  bool get isRecording => _isRecording;
  int get elapsedMs => _elapsedMs;
  List<double> get liveBars => List.unmodifiable(_liveBars);
  String? get playingMessageId => _playingMessageId;
  double get playbackProgress => _playbackProgress;

  Future<bool> hasPermission() async {
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      final status = await Permission.microphone.request();
      return status.isGranted;
    }
    return true;
  }

  /// Start recording 16kHz mono 16-bit PCM WAV directly in memory via Rust cpal.
  Future<void> startRecording() async {
    if (_isRecording) return;
    await stopPlayback();

    final allowed = await hasPermission();
    if (!allowed) {
      throw Exception('Microphone permission is required to record voice notes.');
    }

    await rust.startVoiceRecording();

    _recordingStartedAt = DateTime.now();
    _elapsedMs = 0;
    _liveBars.clear();
    _isRecording = true;
    notifyListeners();

    _tickTimer?.cancel();
    _tickTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (!_isRecording || _recordingStartedAt == null) return;
      _elapsedMs =
          DateTime.now().difference(_recordingStartedAt!).inMilliseconds;
      final level = rust.getVoiceRecordingLevel().clamp(0.15, 1.0);
      _liveBars.add(level);
      if (_liveBars.length > 28) {
        _liveBars.removeAt(0);
      }
      notifyListeners();
    });
  }

  /// Stop recording and return 16kHz mono PCM WAV bytes from Rust memory.
  Future<RecordedVoiceNote?> stopRecording() async {
    if (!_isRecording) return null;
    _tickTimer?.cancel();
    _isRecording = false;
    notifyListeners();

    final rec = await rust.stopVoiceRecording();
    return RecordedVoiceNote(
      wavBytes: rec.wavBytes,
      durationMs: rec.durationMs,
    );
  }

  Future<void> cancelRecording() async {
    if (!_isRecording) return;
    _tickTimer?.cancel();
    _isRecording = false;
    notifyListeners();

    await rust.cancelVoiceRecording();
  }

  /// Play decrypted audio bytes directly from memory (no plaintext temp files).
  Future<void> togglePlayback({
    required String messageId,
    required Uint8List audioBytes,
    String? mimeType,
  }) async {
    if (_playingMessageId == messageId) {
      await stopPlayback();
      return;
    }

    await _player.stop();
    _playingMessageId = messageId;
    _playbackProgress = 0.0;
    notifyListeners();

    await _player.play(BytesSource(audioBytes, mimeType: mimeType));
  }

  Future<void> stopPlayback() async {
    if (_playingMessageId == null) return;
    await _player.stop();
    _playingMessageId = null;
    _playbackProgress = 0.0;
    notifyListeners();
  }

  @override
  void dispose() {
    _tickTimer?.cancel();
    if (_isRecording) {
      rust.cancelVoiceRecording();
    }
    _player.dispose();
    super.dispose();
  }
}
