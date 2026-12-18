import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

enum WhisperModelSize {
  turbo(
    id: 'turbo',
    label: 'Whisper Large-v3 Turbo (Best Greek)',
    sizeLabel: '~988 MB',
    repo: 'csukuangfj/sherpa-onnx-whisper-turbo',
    featureDim: 128,
  ),
  small(
    id: 'small',
    label: 'Whisper Small (Good Greek)',
    sizeLabel: '~357 MB',
    repo: 'csukuangfj/sherpa-onnx-whisper-small',
    featureDim: 80,
  ),
  base(
    id: 'base',
    label: 'Whisper Base (Balanced)',
    sizeLabel: '~152 MB',
    repo: 'csukuangfj/sherpa-onnx-whisper-base',
    featureDim: 80,
  ),
  tiny(
    id: 'tiny',
    label: 'Whisper Tiny (Fast, English)',
    sizeLabel: '~103 MB',
    repo: 'csukuangfj/sherpa-onnx-whisper-tiny',
    featureDim: 80,
  );

  const WhisperModelSize({
    required this.id,
    required this.label,
    required this.sizeLabel,
    required this.repo,
    required this.featureDim,
  });

  final String id;
  final String label;
  final String sizeLabel;
  final String repo;
  final int featureDim;

  String get folderName => 'sherpa-onnx-whisper-$id';
  String get encoderFile => '$id-encoder.int8.onnx';
  String get decoderFile => '$id-decoder.int8.onnx';
  String get tokensFile => '$id-tokens.txt';
}

/// Offline, on-device Whisper speech-to-text powered by sherpa_onnx.
/// Audio never leaves the device.
class LocalSttService extends ChangeNotifier {
  WhisperModelSize _selectedModel = WhisperModelSize.turbo;
  bool _isModelReady = false;
  bool _isDownloading = false;
  double _downloadProgress = 0.0;
  String? _statusMessage;

  WhisperModelSize get selectedModel => _selectedModel;
  bool get isModelReady => _isModelReady;
  bool get isDownloading => _isDownloading;
  double get downloadProgress => _downloadProgress;
  String? get statusMessage => _statusMessage;

  Future<void> setSelectedModel(WhisperModelSize size) async {
    if (_selectedModel == size || _isDownloading) return;
    _selectedModel = size;
    _statusMessage = null;
    notifyListeners();
    await checkModelInstalled();
  }

  Future<String> _resolveModelDir(WhisperModelSize model) async {
    final docs = await getApplicationDocumentsDirectory();
    final sep = Platform.pathSeparator;
    return '${docs.path}${sep}models$sep${model.folderName}';
  }

  Future<bool> checkModelInstalled() async {
    final model = _selectedModel;
    final dir = await _resolveModelDir(model);
    final sep = Platform.pathSeparator;
    final ready = await File('$dir$sep${model.encoderFile}').exists() &&
        await File('$dir$sep${model.decoderFile}').exists() &&
        await File('$dir$sep${model.tokensFile}').exists();
    if (ready != _isModelReady) {
      _isModelReady = ready;
      notifyListeners();
    }
    return ready;
  }

  /// Stream the 3 int8 ONNX model files directly to disk (low RAM, no archive spike).
  Future<void> downloadModel() async {
    if (_isDownloading) return;
    if (await checkModelInstalled()) return;

    final model = _selectedModel;
    _isDownloading = true;
    _downloadProgress = 0.0;
    _statusMessage = 'Downloading ${model.label}…';
    notifyListeners();

    final client = http.Client();
    try {
      final modelDir = await _resolveModelDir(model);
      final dir = Directory(modelDir);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }

      final files = [model.tokensFile, model.encoderFile, model.decoderFile];
      final sep = Platform.pathSeparator;

      for (var idx = 0; idx < files.length; idx++) {
        final fileName = files[idx];
        final url = 'https://huggingface.co/${model.repo}/resolve/main/$fileName';
        _statusMessage = 'Downloading $fileName (${idx + 1}/${files.length})…';
        notifyListeners();

        final req = http.Request('GET', Uri.parse(url));
        final resp = await client.send(req);
        if (resp.statusCode != 200) {
          throw Exception('Failed to download $fileName (HTTP ${resp.statusCode})');
        }

        final total = resp.contentLength ?? 0;
        final tmpFile = File('$modelDir$sep$fileName.part');
        final sink = tmpFile.openWrite();
        var received = 0;

        try {
          await for (final chunk in resp.stream) {
            sink.add(chunk);
            received += chunk.length;
            if (total > 0) {
              final fileFrac = (received / total).clamp(0.0, 1.0);
              _downloadProgress =
                  ((idx + fileFrac) / files.length).clamp(0.0, 0.99);
              notifyListeners();
            }
          }
          await sink.flush();
          await sink.close();
        } catch (e) {
          await sink.close();
          if (await tmpFile.exists()) await tmpFile.delete();
          rethrow;
        }

        final finalFile = File('$modelDir$sep$fileName');
        if (await finalFile.exists()) await finalFile.delete();
        await tmpFile.rename(finalFile.path);
      }

      final ok = await checkModelInstalled();
      if (!ok) {
        throw Exception('Model files were not found after download.');
      }
      _downloadProgress = 1.0;
      _statusMessage = '${model.label} ready';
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

    final model = _selectedModel;
    final dir = await _resolveModelDir(model);
    final sep = Platform.pathSeparator;
    final encoder = '$dir$sep${model.encoderFile}';
    final decoder = '$dir$sep${model.decoderFile}';
    final tokens = '$dir$sep${model.tokensFile}';

    final whisperLang = _toWhisperLang(lang);
    final decoded = _decodePcm16Wav(wavBytes);
    if (decoded.samples.isEmpty) {
      return '';
    }

    final featureDim = model.featureDim;
    return Isolate.run(() {
      sherpa.initBindings();
      final recognizer = sherpa.OfflineRecognizer(
        sherpa.OfflineRecognizerConfig(
          feat: sherpa.FeatureConfig(
            sampleRate: 16000,
            featureDim: featureDim,
          ),
          model: sherpa.OfflineModelConfig(
            whisper: sherpa.OfflineWhisperModelConfig(
              encoder: encoder,
              decoder: decoder,
              language: whisperLang,
              task: 'transcribe',
            ),
            tokens: tokens,
            modelType: 'whisper',
            numThreads: 4,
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
    if (lower.isEmpty || lower == 'auto') return '';
    if (lower.startsWith('el')) return 'el';
    if (lower.startsWith('en')) return 'en';
    final parts = lower.split(RegExp('[-_]'));
    return parts.isNotEmpty ? parts.first : '';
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
