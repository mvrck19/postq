import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

/// Offline, on-device Whisper speech-to-text powered by sherpa_onnx.
/// Audio never leaves the device.
class LocalSttService extends ChangeNotifier {
  static const String modelFolderName = 'sherpa-onnx-whisper-tiny';
  static const String modelArchiveUrl =
      'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-whisper-tiny.tar.bz2';

  static const String _encoderFile = 'tiny-encoder.int8.onnx';
  static const String _decoderFile = 'tiny-decoder.int8.onnx';
  static const String _tokensFile = 'tiny-tokens.txt';

  bool _isModelReady = false;
  bool _isDownloading = false;
  double _downloadProgress = 0.0;
  String? _statusMessage;
  String? _modelDirPath;

  bool get isModelReady => _isModelReady;
  bool get isDownloading => _isDownloading;
  double get downloadProgress => _downloadProgress;
  String? get statusMessage => _statusMessage;

  Future<String> _resolveModelDir() async {
    if (_modelDirPath != null) return _modelDirPath!;
    final docs = await getApplicationDocumentsDirectory();
    _modelDirPath =
        '${docs.path}${Platform.pathSeparator}models${Platform.pathSeparator}$modelFolderName';
    return _modelDirPath!;
  }

  Future<bool> checkModelInstalled() async {
    final dir = await _resolveModelDir();
    final sep = Platform.pathSeparator;
    final ready = await File('$dir$sep$_encoderFile').exists() &&
        await File('$dir$sep$_decoderFile').exists() &&
        await File('$dir$sep$_tokensFile').exists();
    if (ready != _isModelReady) {
      _isModelReady = ready;
      notifyListeners();
    }
    return ready;
  }

  /// Download and extract the multilingual Whisper-tiny int8 model once (~43 MB).
  Future<void> downloadModel() async {
    if (_isDownloading) return;
    if (await checkModelInstalled()) return;

    _isDownloading = true;
    _downloadProgress = 0.0;
    _statusMessage = 'Downloading offline speech model…';
    notifyListeners();

    final client = http.Client();
    try {
      final req = http.Request('GET', Uri.parse(modelArchiveUrl));
      final resp = await client.send(req);
      if (resp.statusCode != 200) {
        throw Exception('Model download failed (HTTP ${resp.statusCode})');
      }

      final total = resp.contentLength ?? 0;
      final chunks = <int>[];
      var received = 0;

      await for (final chunk in resp.stream) {
        chunks.addAll(chunk);
        received += chunk.length;
        if (total > 0) {
          _downloadProgress = (received / total).clamp(0.0, 0.9);
          notifyListeners();
        }
      }

      _statusMessage = 'Extracting model files…';
      _downloadProgress = 0.92;
      notifyListeners();

      final modelDir = await _resolveModelDir();
      final archiveBytes = Uint8List.fromList(chunks);

      // Decompress .tar.bz2 off the UI thread so the app stays responsive.
      await Isolate.run(() => _extractTarBz2(archiveBytes, modelDir));

      final ok = await checkModelInstalled();
      if (!ok) {
        throw Exception('Model files were not found after extraction.');
      }
      _downloadProgress = 1.0;
      _statusMessage = 'Offline speech model ready';
    } catch (e) {
      _statusMessage = 'Download failed: $e';
      rethrow;
    } finally {
      client.close();
      _isDownloading = false;
      notifyListeners();
    }
  }

  /// Transcribe 16-bit PCM WAV audio bytes locally in a background isolate.
  Future<String> transcribeWavBytes(
    Uint8List wavBytes, {
    required String lang,
  }) async {
    if (!await checkModelInstalled()) {
      throw StateError('Offline speech model is not downloaded yet.');
    }

    final dir = await _resolveModelDir();
    final sep = Platform.pathSeparator;
    final encoder = '$dir$sep$_encoderFile';
    final decoder = '$dir$sep$_decoderFile';
    final tokens = '$dir$sep$_tokensFile';

    final whisperLang = _toWhisperLang(lang);
    final decoded = _decodePcm16Wav(wavBytes);
    if (decoded.samples.isEmpty) {
      return '';
    }

    return Isolate.run(() {
      sherpa.initBindings();
      final recognizer = sherpa.OfflineRecognizer(
        sherpa.OfflineRecognizerConfig(
          model: sherpa.OfflineModelConfig(
            whisper: sherpa.OfflineWhisperModelConfig(
              encoder: encoder,
              decoder: decoder,
              language: whisperLang,
              task: 'transcribe',
            ),
            tokens: tokens,
            modelType: 'whisper',
            numThreads: 2,
          ),
        ),
      );
      try {
        final stream = recognizer.createStream();
        try {
          stream.acceptWaveform(
            samples: decoded.samples,
            sampleRate: decoded.sampleRate,
          );
          recognizer.decode(stream);
          return recognizer.getResult(stream).text.trim();
        } finally {
          stream.free();
        }
      } finally {
        recognizer.free();
      }
    });
  }

  static String _toWhisperLang(String locale) {
    final lower = locale.toLowerCase();
    if (lower.startsWith('el')) return 'el';
    if (lower.startsWith('en')) return 'en';
    final parts = lower.split(RegExp('[-_]'));
    return parts.isNotEmpty ? parts.first : 'en';
  }
}

void _extractTarBz2(Uint8List bz2Bytes, String targetDirPath) {
  final tarBytes = BZip2Decoder().decodeBytes(bz2Bytes);
  final archive = TarDecoder().decodeBytes(tarBytes);

  final targetDir = Directory(targetDirPath);
  if (!targetDir.existsSync()) {
    targetDir.createSync(recursive: true);
  }

  final sep = Platform.pathSeparator;
  for (final file in archive) {
    if (!file.isFile) continue;
    final baseName = file.name.split('/').last;
    if (baseName.isEmpty) continue;
    final outFile = File('$targetDirPath$sep$baseName');
    outFile.writeAsBytesSync(file.content as List<int>, flush: true);
  }
}

class _DecodedWav {
  const _DecodedWav({required this.sampleRate, required this.samples});
  final int sampleRate;
  final Float32List samples;
}

/// Parses a standard PCM-16 WAV buffer into normalized [-1.0, 1.0] Float32 samples.
_DecodedWav _decodePcm16Wav(Uint8List bytes) {
  if (bytes.length < 44) {
    return _DecodedWav(sampleRate: 16000, samples: Float32List(0));
  }
  final bd = ByteData.sublistView(bytes);
  var sampleRate = 16000;
  var channels = 1;
  var offset = 12; // skip "RIFF" + size + "WAVE"

  while (offset + 8 <= bytes.length) {
    final chunkId = String.fromCharCodes(bytes.sublist(offset, offset + 4));
    final chunkSize = bd.getUint32(offset + 4, Endian.little);
    final dataStart = offset + 8;

    if (chunkId == 'fmt ' && dataStart + 16 <= bytes.length) {
      channels = bd.getUint16(dataStart + 2, Endian.little);
      sampleRate = bd.getUint32(dataStart + 4, Endian.little);
    } else if (chunkId == 'data') {
      final dataEnd = (dataStart + chunkSize).clamp(dataStart, bytes.length);
      final frameBytes = 2 * channels;
      final frameCount = (dataEnd - dataStart) ~/ frameBytes;
      final out = Float32List(frameCount);
      for (var i = 0; i < frameCount; i++) {
        final sample = bd.getInt16(dataStart + i * frameBytes, Endian.little);
        out[i] = sample / 32768.0;
      }
      return _DecodedWav(sampleRate: sampleRate, samples: out);
    }

    offset = dataStart + chunkSize + (chunkSize.isOdd ? 1 : 0);
  }

  return _DecodedWav(sampleRate: sampleRate, samples: Float32List(0));
}
