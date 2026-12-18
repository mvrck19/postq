import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:postq/src/rust/api/messenger.dart' as rust;

enum WhisperModelSize {
  turbo(
    id: 'turbo',
    label: 'Whisper Large-v3 Turbo (Best Greek)',
    sizeLabel: '~547 MB',
    fileName: 'ggml-large-v3-turbo-q5_0.bin',
  ),
  small(
    id: 'small',
    label: 'Whisper Small (Good Greek)',
    sizeLabel: '~190 MB',
    fileName: 'ggml-small-q5_1.bin',
  ),
  base(
    id: 'base',
    label: 'Whisper Base (Fast, Light)',
    sizeLabel: '~60 MB',
    fileName: 'ggml-base-q5_1.bin',
  );

  const WhisperModelSize({
    required this.id,
    required this.label,
    required this.sizeLabel,
    required this.fileName,
  });

  final String id;
  final String label;
  final String sizeLabel;
  final String fileName;

  String get downloadUrl =>
      'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/$fileName';
}

/// Offline, on-device Whisper.cpp (GGML) speech-to-text running in our Rust core.
/// Audio never leaves the device.
class LocalSttService extends ChangeNotifier {
  WhisperModelSize _selectedModel = (!kIsWeb && (Platform.isAndroid || Platform.isIOS))
      ? WhisperModelSize.small
      : WhisperModelSize.turbo;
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

  Future<String> _resolveModelPath(WhisperModelSize model) async {
    final docs = await getApplicationDocumentsDirectory();
    final sep = Platform.pathSeparator;
    return '${docs.path}${sep}models${sep}whisper_ggml$sep${model.fileName}';
  }

  Future<bool> checkModelInstalled() async {
    final path = await _resolveModelPath(_selectedModel);
    final file = File(path);
    final ready = await file.exists() && await file.length() > 1024 * 1024;
    if (ready != _isModelReady) {
      _isModelReady = ready;
      notifyListeners();
    }
    return ready;
  }

  /// Stream the single GGML model file directly to disk.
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
      final finalPath = await _resolveModelPath(model);
      final finalFile = File(finalPath);
      if (!await finalFile.parent.exists()) {
        await finalFile.parent.create(recursive: true);
      }

      final req = http.Request('GET', Uri.parse(model.downloadUrl));
      final resp = await client.send(req);
      if (resp.statusCode != 200) {
        throw Exception(
          'Failed to download ${model.fileName} (HTTP ${resp.statusCode})',
        );
      }

      final total = resp.contentLength ?? 0;
      final tmpFile = File('$finalPath.part');
      final sink = tmpFile.openWrite();
      var received = 0;

      try {
        await for (final chunk in resp.stream) {
          sink.add(chunk);
          received += chunk.length;
          if (total > 0) {
            _downloadProgress = (received / total).clamp(0.0, 0.99);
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

      if (await finalFile.exists()) await finalFile.delete();
      await tmpFile.rename(finalFile.path);

      final ok = await checkModelInstalled();
      if (!ok) {
        throw Exception('Model file was not found after download.');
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

  /// Transcribe 16-bit PCM WAV audio bytes locally via whisper.cpp in Rust.
  Future<String> transcribeWavBytes(
    Uint8List wavBytes, {
    required String lang,
  }) async {
    if (!await checkModelInstalled()) {
      throw StateError('Offline speech model is not downloaded yet.');
    }

    final modelPath = await _resolveModelPath(_selectedModel);
    return rust.transcribeWavBytes(
      modelPath: modelPath,
      wavBytes: wavBytes,
      lang: lang,
    );
  }
}
