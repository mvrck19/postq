import 'package:flutter/material.dart';
import 'package:postq/src/rust/api/messenger.dart';
import 'package:postq/src/screens/contact_info_screen.dart';
import 'package:postq/src/services/voice_audio_service.dart';
import 'package:postq/src/state/messenger_controller.dart';

class ChatScreen extends StatefulWidget {
  const ChatScreen({
    super.key,
    required this.controller,
    required this.contact,
  });

  final MessengerController controller;
  final UiContact contact;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _textController = TextEditingController();
  final _transcriptController = TextEditingController();
  final _scrollController = ScrollController();

  bool _hasText = false;
  bool _sending = false;
  bool _transcribing = false;
  RecordedVoiceNote? _pendingVoice;

  @override
  void initState() {
    super.initState();
    _textController.addListener(() {
      final has = _textController.text.trim().isNotEmpty;
      if (has != _hasText) {
        setState(() => _hasText = has);
      }
    });
    widget.controller.loadMessages(widget.contact.peerId);
    widget.controller.stt.checkModelInstalled();
  }

  Future<void> _handleSendText() async {
    final text = _textController.text.trim();
    if (text.isEmpty || _sending) return;

    setState(() => _sending = true);
    _textController.clear();
    try {
      await widget.controller.sendText(widget.contact.peerId, text);
      _scrollToBottom();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not send: $e')),
      );
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _startRecording() async {
    try {
      setState(() => _pendingVoice = null);
      if (widget.controller.nativeSpeech.isSupported) {
        final started = await widget.controller.nativeSpeech.startListening(
          lang: widget.controller.transcriptionLang,
        );
        if (started) return;
      }
      await widget.controller.audio.startRecording();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Mic unavailable: $e')),
      );
    }
  }

  Future<void> _stopNativeSpeech() async {
    final text = await widget.controller.nativeSpeech.stopListening();
    if (!mounted || text.isEmpty) return;
    _textController.text = text;
    _textController.selection = TextSelection.fromPosition(
      TextPosition(offset: text.length),
    );
  }

  Future<void> _stopAndTranscribe() async {
    final recorded = await widget.controller.audio.stopRecording();
    if (recorded == null || !mounted) return;

    setState(() {
      _pendingVoice = recorded;
      _transcriptController.text = '';
    });

    final ready = await widget.controller.stt.checkModelInstalled();
    if (!ready || !mounted) return;

    await _runLocalTranscription(recorded);
  }

  Future<void> _runLocalTranscription(RecordedVoiceNote note) async {
    setState(() => _transcribing = true);
    try {
      final text = await widget.controller.stt.transcribeWavBytes(
        note.wavBytes,
        lang: widget.controller.transcriptionLang,
      );
      if (!mounted) return;
      _transcriptController.text = text;
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Transcription failed: $e')),
      );
    } finally {
      if (mounted) setState(() => _transcribing = false);
    }
  }

  Future<void> _sendPendingVoice() async {
    final note = _pendingVoice;
    if (note == null || _sending) return;

    setState(() => _sending = true);
    final transcript = _transcriptController.text.trim().isEmpty
        ? 'Voice message'
        : _transcriptController.text.trim();

    try {
      await widget.controller.sendVoice(
        peerId: widget.contact.peerId,
        transcript: transcript,
        lang: widget.controller.transcriptionLang,
        durationMs: note.durationMs,
        audioMime: 'audio/wav',
        audioBytes: note.wavBytes,
      );
      if (!mounted) return;
      setState(() {
        _pendingVoice = null;
        _transcriptController.clear();
      });
      _scrollToBottom();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not send voice note: $e')),
      );
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    });
  }

  @override
  void dispose() {
    widget.controller.audio.stopPlayback();
    _textController.dispose();
    _transcriptController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final initial = widget.contact.displayName.isNotEmpty
        ? widget.contact.displayName[0].toUpperCase()
        : '?';

    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => _openContactInfo(context),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
            child: Row(
              children: [
                CircleAvatar(
                  radius: 18,
                  backgroundColor: theme.colorScheme.primaryContainer,
                  foregroundColor: theme.colorScheme.onPrimaryContainer,
                  child: Text(
                    initial,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    widget.contact.displayName,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          IconButton(
            tooltip: 'Contact info',
            icon: const Icon(Icons.info_outline_rounded),
            onPressed: () => _openContactInfo(context),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: ListenableBuilder(
              listenable: Listenable.merge([
                widget.controller,
                widget.controller.audio,
              ]),
              builder: (context, _) {
                final messages =
                    widget.controller.messagesFor(widget.contact.peerId);
                if (messages.isEmpty) {
                  return Center(
                    child: Text(
                      'Messages are end-to-end encrypted.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  );
                }

                return ListView.builder(
                  controller: _scrollController,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
                  itemCount: messages.length,
                  itemBuilder: (context, index) {
                    final msg = messages[index];
                    final isPlaying =
                        widget.controller.audio.playingMessageId == msg.id;
                    return _MessageBubble(
                      message: msg,
                      isPlaying: isPlaying,
                      playbackProgress: isPlaying
                          ? widget.controller.audio.playbackProgress
                          : 0.0,
                      isTranscribing:
                          widget.controller.isTranscribingMessage(msg.id),
                      onPlayToggle: msg.audioBytes == null
                          ? null
                          : () {
                              widget.controller.audio.togglePlayback(
                                messageId: msg.id,
                                audioBytes: msg.audioBytes!,
                                mimeType: msg.audioMime,
                              );
                            },
                      onTranscribe: msg.audioBytes == null
                          ? null
                          : () async {
                              final messenger = ScaffoldMessenger.of(context);
                              try {
                                await widget.controller.transcribeMessage(msg);
                              } catch (e) {
                                if (!mounted) return;
                                messenger.showSnackBar(
                                  SnackBar(
                                    content: Text('Transcription failed: $e'),
                                  ),
                                );
                              }
                            },
                    );
                  },
                );
              },
            ),
          ),
          if (_pendingVoice != null)
            _PendingVoicePreview(
              note: _pendingVoice!,
              transcriptController: _transcriptController,
              transcribing: _transcribing,
              sending: _sending,
              controller: widget.controller,
              onDownloadAndTranscribe: () async {
                final messenger = ScaffoldMessenger.of(context);
                try {
                  await widget.controller.stt.downloadModel();
                  if (mounted && _pendingVoice != null) {
                    await _runLocalTranscription(_pendingVoice!);
                  }
                } catch (e) {
                  if (!mounted) return;
                  messenger.showSnackBar(
                    SnackBar(content: Text('Model download failed: $e')),
                  );
                }
              },
              onDiscard: () {
                setState(() {
                  _pendingVoice = null;
                  _transcriptController.clear();
                });
              },
              onSend: _sendPendingVoice,
            ),
          ListenableBuilder(
            listenable: Listenable.merge([
              widget.controller.audio,
              widget.controller.nativeSpeech,
            ]),
            builder: (context, _) {
              if (widget.controller.nativeSpeech.isListening) {
                return _NativeListeningBar(
                  liveText: widget.controller.nativeSpeech.liveText,
                  onCancel: widget.controller.nativeSpeech.cancel,
                  onDone: _stopNativeSpeech,
                );
              }
              if (widget.controller.audio.isRecording) {
                return _RecordingBar(
                  elapsedMs: widget.controller.audio.elapsedMs,
                  bars: widget.controller.audio.liveBars,
                  onCancel: widget.controller.audio.cancelRecording,
                  onStop: _stopAndTranscribe,
                );
              }
              return _ComposerBar(
                controller: _textController,
                hasText: _hasText,
                sending: _sending,
                onSend: _handleSendText,
                onMicTap: _startRecording,
              );
            },
          ),
        ],
      ),
    );
  }

  void _openContactInfo(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ContactInfoScreen(
          controller: widget.controller,
          contact: widget.contact,
        ),
      ),
    );
  }
}

class _PendingVoicePreview extends StatelessWidget {
  const _PendingVoicePreview({
    required this.note,
    required this.transcriptController,
    required this.transcribing,
    required this.sending,
    required this.controller,
    required this.onDownloadAndTranscribe,
    required this.onDiscard,
    required this.onSend,
  });

  final RecordedVoiceNote note;
  final TextEditingController transcriptController;
  final bool transcribing;
  final bool sending;
  final MessengerController controller;
  final VoidCallback onDownloadAndTranscribe;
  final VoidCallback onDiscard;
  final VoidCallback onSend;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final secs = (note.durationMs / 1000).round().clamp(1, 3600);
    final durLabel =
        '${secs ~/ 60}:${(secs % 60).toString().padLeft(2, '0')}';

    return ListenableBuilder(
      listenable: controller.stt,
      builder: (context, _) {
        final stt = controller.stt;
        return Container(
          margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: theme.colorScheme.outlineVariant,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.mic_rounded,
                    size: 18,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    'Voice note · $durLabel',
                    style: theme.textTheme.labelLarge,
                  ),
                  const Spacer(),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: 'Discard',
                    icon: const Icon(Icons.close_rounded, size: 18),
                    onPressed: sending ? null : onDiscard,
                  ),
                ],
              ),
              if (stt.isDownloading) ...[
                const SizedBox(height: 6),
                LinearProgressIndicator(value: stt.downloadProgress),
                const SizedBox(height: 4),
                Text(
                  stt.statusMessage ?? 'Downloading speech model…',
                  style: theme.textTheme.bodySmall,
                ),
              ] else if (transcribing) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    const RepaintBoundary(
                      child: SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'Transcribing on-device…',
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ),
              ] else ...[
                if (!stt.isModelReady) ...[
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: onDownloadAndTranscribe,
                      icon: const Icon(Icons.download_rounded, size: 18),
                      label: Text(
                        'Enable ${stt.selectedModel.label} (${stt.selectedModel.sizeLabel})',
                      ),
                    ),
                  ),
                ],
                TextField(
                  controller: transcriptController,
                  minLines: 1,
                  maxLines: 3,
                  decoration: const InputDecoration(
                    hintText: 'Transcript (editable before sending)',
                    isDense: true,
                    border: InputBorder.none,
                  ),
                ),
              ],
              const SizedBox(height: 6),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton.icon(
                  onPressed: (sending || transcribing) ? null : onSend,
                  icon: const Icon(Icons.arrow_upward_rounded, size: 18),
                  label: const Text('Send Voice'),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _NativeListeningBar extends StatelessWidget {
  const _NativeListeningBar({
    required this.liveText,
    required this.onCancel,
    required this.onDone,
  });

  final String liveText;
  final VoidCallback onCancel;
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
        child: Container(
          constraints: const BoxConstraints(minHeight: 48),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: BoxDecoration(
            color: theme.colorScheme.primaryContainer.withValues(alpha: 0.6),
            borderRadius: BorderRadius.circular(24),
          ),
          child: Row(
            children: [
              IconButton(
                tooltip: 'Cancel',
                icon: const Icon(Icons.delete_outline_rounded),
                onPressed: onCancel,
              ),
              Expanded(
                child: Text(
                  liveText.isEmpty ? 'Listening…' : liveText,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: theme.colorScheme.onPrimaryContainer,
                    fontStyle:
                        liveText.isEmpty ? FontStyle.italic : FontStyle.normal,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filled(
                tooltip: 'Done',
                onPressed: onDone,
                icon: const Icon(Icons.check_rounded),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RecordingBar extends StatelessWidget {
  const _RecordingBar({
    required this.elapsedMs,
    required this.bars,
    required this.onCancel,
    required this.onStop,
  });

  final int elapsedMs;
  final List<double> bars;
  final VoidCallback onCancel;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final secs = elapsedMs ~/ 1000;
    final label = '${secs ~/ 60}:${(secs % 60).toString().padLeft(2, '0')}';

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
        child: Container(
          height: 48,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: theme.colorScheme.errorContainer.withValues(alpha: 0.45),
            borderRadius: BorderRadius.circular(24),
          ),
          child: Row(
            children: [
              IconButton(
                tooltip: 'Cancel',
                icon: const Icon(Icons.delete_outline_rounded),
                onPressed: onCancel,
              ),
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: theme.colorScheme.error,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                label,
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: theme.colorScheme.error,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    for (final v in bars)
                      Container(
                        width: 3,
                        height: 6 + (v * 20),
                        margin: const EdgeInsets.symmetric(horizontal: 1.5),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.error,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filled(
                tooltip: 'Stop & transcribe',
                onPressed: onStop,
                icon: const Icon(Icons.check_rounded),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({
    required this.message,
    required this.isPlaying,
    required this.playbackProgress,
    required this.isTranscribing,
    required this.onPlayToggle,
    required this.onTranscribe,
  });

  final UiMessage message;
  final bool isPlaying;
  final double playbackProgress;
  final bool isTranscribing;
  final VoidCallback? onPlayToggle;
  final VoidCallback? onTranscribe;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isOutgoing = message.isOutgoing;

    final bubbleColor = isOutgoing
        ? theme.colorScheme.primary
        : theme.colorScheme.surfaceContainerHighest;
    final textColor = isOutgoing
        ? theme.colorScheme.onPrimary
        : theme.colorScheme.onSurface;
    final metaColor = isOutgoing
        ? theme.colorScheme.onPrimary.withValues(alpha: 0.72)
        : theme.colorScheme.onSurfaceVariant;

    final isVoice = message.kind == 'voice';
    final hasTranscript =
        message.text.trim().isNotEmpty && message.text != 'Voice message';

    return Align(
      alignment: isOutgoing ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.76,
        ),
        decoration: BoxDecoration(
          color: bubbleColor,
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(18),
            topRight: const Radius.circular(18),
            bottomLeft: Radius.circular(isOutgoing ? 18 : 4),
            bottomRight: Radius.circular(isOutgoing ? 4 : 18),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (isVoice) ...[
              _VoiceWaveformRow(
                durationMs: message.durationMs ?? 0,
                textColor: textColor,
                isPlaying: isPlaying,
                progress: playbackProgress,
                onTap: onPlayToggle,
              ),
              const SizedBox(height: 8),
              Divider(
                height: 1,
                color: textColor.withValues(alpha: 0.18),
              ),
              const SizedBox(height: 8),
              if (isTranscribing)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 13,
                      height: 13,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: textColor,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'Transcribing locally…',
                      style: TextStyle(color: metaColor, fontSize: 13),
                    ),
                  ],
                )
              else if (hasTranscript)
                Text(
                  message.text,
                  style: TextStyle(color: textColor, fontSize: 15, height: 1.35),
                )
              else if (onTranscribe != null)
                InkWell(
                  onTap: onTranscribe,
                  borderRadius: BorderRadius.circular(12),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.subtitles_outlined,
                          size: 16,
                          color: textColor.withValues(alpha: 0.9),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          'Transcribe locally',
                          style: TextStyle(
                            color: textColor.withValues(alpha: 0.95),
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ] else
              Text(
                message.text,
                style: TextStyle(color: textColor, fontSize: 15, height: 1.35),
              ),
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.bottomRight,
              child: Text(
                _formatTime(message.timestampMs.toInt()),
                style: TextStyle(color: metaColor, fontSize: 11),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _formatTime(int timestampMs) {
    final dt = DateTime.fromMillisecondsSinceEpoch(timestampMs);
    final h = dt.hour.toString().padLeft(2, '0');
    final m = dt.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }
}

class _VoiceWaveformRow extends StatelessWidget {
  const _VoiceWaveformRow({
    required this.durationMs,
    required this.textColor,
    required this.isPlaying,
    required this.progress,
    required this.onTap,
  });

  final int durationMs;
  final Color textColor;
  final bool isPlaying;
  final double progress;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final secs = (durationMs / 1000).round().clamp(1, 3600);
    final mins = secs ~/ 60;
    final rem = (secs % 60).toString().padLeft(2, '0');
    const barCount = 18;
    final activeBars = (progress * barCount).round();

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkWell(
          onTap: onTap,
          customBorder: const CircleBorder(),
          child: CircleAvatar(
            radius: 16,
            backgroundColor: textColor.withValues(alpha: 0.2),
            foregroundColor: textColor,
            child: Icon(
              isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
              size: 20,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: List.generate(barCount, (i) {
              final h = 6.0 + ((i * 7 + 5) % 16);
              final active = isPlaying && i <= activeBars;
              return Container(
                width: 3,
                height: h,
                decoration: BoxDecoration(
                  color: textColor.withValues(alpha: active ? 1.0 : 0.45),
                  borderRadius: BorderRadius.circular(2),
                ),
              );
            }),
          ),
        ),
        const SizedBox(width: 10),
        Text(
          '$mins:$rem',
          style: TextStyle(
            color: textColor.withValues(alpha: 0.85),
            fontSize: 12,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }
}

class _ComposerBar extends StatelessWidget {
  const _ComposerBar({
    required this.controller,
    required this.hasText,
    required this.sending,
    required this.onSend,
    required this.onMicTap,
  });

  final TextEditingController controller;
  final bool hasText;
  final bool sending;
  final VoidCallback onSend;
  final VoidCallback onMicTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
        child: Row(
          children: [
            Expanded(
              child: TextField(
                controller: controller,
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => onSend(),
                minLines: 1,
                maxLines: 4,
                decoration: InputDecoration(
                  hintText: 'Message',
                  filled: true,
                  fillColor: theme.colorScheme.surfaceContainerHighest,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 11,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 44,
              height: 44,
              child: IconButton.filled(
                onPressed: sending ? null : (hasText ? onSend : onMicTap),
                icon: Icon(
                  hasText ? Icons.arrow_upward_rounded : Icons.mic_none_rounded,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
