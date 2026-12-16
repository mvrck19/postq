import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:postq/src/rust/api/messenger.dart';
import 'package:postq/src/services/local_stt_service.dart';
import 'package:postq/src/state/messenger_controller.dart';

class ContactInfoScreen extends StatelessWidget {
  const ContactInfoScreen({
    super.key,
    required this.controller,
    required this.contact,
  });

  final MessengerController controller;
  final UiContact contact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final initial = contact.displayName.isNotEmpty
        ? contact.displayName[0].toUpperCase()
        : '?';
    final blocks = contact.safetyNumber.split(' ');

    return Scaffold(
      appBar: AppBar(
        title: const Text('Contact Info'),
      ),
      body: ListenableBuilder(
        listenable: Listenable.merge([controller, controller.stt]),
        builder: (context, _) {
          return ListView(
            padding: const EdgeInsets.all(20),
            children: [
              Center(
                child: CircleAvatar(
                  radius: 38,
                  backgroundColor: theme.colorScheme.primaryContainer,
                  foregroundColor: theme.colorScheme.onPrimaryContainer,
                  child: Text(
                    initial,
                    style: const TextStyle(
                      fontSize: 30,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Center(
                child: Text(
                  contact.displayName,
                  style: theme.textTheme.headlineSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(height: 28),
              // Safety Number section
              Card(
                elevation: 0,
                color: theme.colorScheme.surfaceContainerLow,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.verified_user_outlined,
                            size: 20,
                            color: theme.colorScheme.primary,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            'Safety Number',
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const Spacer(),
                          IconButton(
                            tooltip: 'Copy safety number',
                            icon: const Icon(Icons.copy_rounded, size: 18),
                            onPressed: () {
                              Clipboard.setData(
                                ClipboardData(text: contact.safetyNumber),
                              );
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text('Safety number copied'),
                                ),
                              );
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'Compare these digits with ${contact.displayName} to verify your connection is end-to-end encrypted.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 16),
                      GridView.builder(
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        itemCount: blocks.length,
                        gridDelegate:
                            const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 3,
                          childAspectRatio: 2.8,
                          crossAxisSpacing: 8,
                          mainAxisSpacing: 8,
                        ),
                        itemBuilder: (_, idx) => Container(
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: theme.colorScheme.surface,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            blocks[idx],
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontWeight: FontWeight.w600,
                              letterSpacing: 1.1,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              // Voice Transcription Language & Offline Model
              Card(
                elevation: 0,
                color: theme.colorScheme.surfaceContainerLow,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Column(
                  children: [
                    ListTile(
                      leading: const Icon(Icons.translate_rounded),
                      title: const Text('Voice Language'),
                      trailing: DropdownButton<String>(
                        value: controller.transcriptionLang,
                        underline: const SizedBox.shrink(),
                        items: const [
                          DropdownMenuItem(
                            value: 'auto',
                            child: Text('Auto-detect'),
                          ),
                          DropdownMenuItem(
                            value: 'en-US',
                            child: Text('English'),
                          ),
                          DropdownMenuItem(
                            value: 'el-GR',
                            child: Text('Ελληνικά'),
                          ),
                        ],
                        onChanged: (val) {
                          if (val != null) {
                            controller.setTranscriptionLang(val);
                          }
                        },
                      ),
                    ),
                    const Divider(height: 1, indent: 56),
                    ListTile(
                      leading: const Icon(Icons.tune_rounded),
                      title: const Text('Speech Model'),
                      trailing: DropdownButton<WhisperModelSize>(
                        value: controller.stt.selectedModel,
                        underline: const SizedBox.shrink(),
                        items: WhisperModelSize.values
                            .map(
                              (m) => DropdownMenuItem(
                                value: m,
                                child: Text('${m.id.toUpperCase()} (${m.sizeLabel})'),
                              ),
                            )
                            .toList(),
                        onChanged: controller.stt.isDownloading
                            ? null
                            : (val) {
                                if (val != null) {
                                  controller.stt.setSelectedModel(val);
                                }
                              },
                      ),
                    ),
                    const Divider(height: 1, indent: 56),
                    ListTile(
                      leading: const Icon(Icons.memory_rounded),
                      title: Text(controller.stt.selectedModel.label),
                      subtitle: Text(
                        controller.stt.isDownloading
                            ? '${(controller.stt.downloadProgress * 100).round()}% · ${controller.stt.statusMessage ?? "Downloading…"}'
                            : controller.stt.isModelReady
                                ? 'Ready offline'
                                : 'Not downloaded (${controller.stt.selectedModel.sizeLabel})',
                      ),
                      trailing: controller.stt.isModelReady
                          ? Icon(
                              Icons.check_circle_rounded,
                              color: theme.colorScheme.primary,
                            )
                          : controller.stt.isDownloading
                              ? const SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : TextButton(
                                  onPressed: () {
                                    controller.stt.downloadModel().catchError(
                                      (Object e) {
                                        if (context.mounted) {
                                          ScaffoldMessenger.of(context)
                                              .showSnackBar(
                                            SnackBar(
                                              content: Text(
                                                'Download failed: $e',
                                              ),
                                            ),
                                          );
                                        }
                                      },
                                    );
                                  },
                                  child: const Text('Download'),
                                ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 24),
              Center(
                child: Text(
                  'End-to-end encrypted · Post-Quantum MLS · Peer-to-peer',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
