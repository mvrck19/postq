import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:speech_to_text/speech_to_text.dart';

/// Instant, hardware-accelerated OS speech recognition for Android & iOS.
/// Runs in real time (< 0.5s) with zero heavy model downloads or CPU spikes.
class NativeSpeechService extends ChangeNotifier {
  final SpeechToText _speech = SpeechToText();

  bool _initialized = false;
  bool _isListening = false;
  String _liveText = '';

  bool get isSupported => !kIsWeb && (Platform.isAndroid || Platform.isIOS);
  bool get isListening => _isListening;
  String get liveText => _liveText;

  Future<bool> startListening({required String lang}) async {
    if (!isSupported) return false;
    if (!_initialized) {
      _initialized = await _speech.initialize(
        onStatus: (status) {
          if (status == 'done' || status == 'notListening') {
            if (_isListening) {
              _isListening = false;
              notifyListeners();
            }
          }
        },
        onError: (_) {
          if (_isListening) {
            _isListening = false;
            notifyListeners();
          }
        },
      );
    }
    if (!_initialized) return false;

    _liveText = '';
    _isListening = true;
    notifyListeners();

    final localeId = _toLocaleId(lang);
    await _speech.listen(
      localeId: localeId,
      listenOptions: SpeechListenOptions(
        partialResults: true,
        cancelOnError: false,
        listenMode: ListenMode.dictation,
      ),
      onResult: (result) {
        _liveText = result.recognizedWords;
        notifyListeners();
      },
    );
    return true;
  }

  Future<String> stopListening() async {
    if (_isListening) {
      await _speech.stop();
      _isListening = false;
      notifyListeners();
    }
    return _liveText.trim();
  }

  Future<void> cancel() async {
    if (_isListening) {
      await _speech.cancel();
      _isListening = false;
    }
    _liveText = '';
    notifyListeners();
  }

  static String? _toLocaleId(String lang) {
    final lower = lang.toLowerCase();
    if (lower.isEmpty || lower == 'auto') return null;
    if (lower.startsWith('el')) return 'el_GR';
    if (lower.startsWith('en')) return 'en_US';
    return lang.replaceAll('-', '_');
  }

  @override
  void dispose() {
    _speech.cancel();
    super.dispose();
  }
}
