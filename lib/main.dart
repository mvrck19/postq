import 'package:flutter/material.dart';
import 'package:postq/src/rust/frb_generated.dart';
import 'package:postq/src/screens/chats_screen.dart';
import 'package:postq/src/state/messenger_controller.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await RustLib.init();
  runApp(const PostQApp());
}

class PostQApp extends StatefulWidget {
  const PostQApp({super.key, this.controller});

  final MessengerController? controller;

  @override
  State<PostQApp> createState() => _PostQAppState();
}

class _PostQAppState extends State<PostQApp> {
  late final MessengerController _controller;
  late final bool _ownsController;

  @override
  void initState() {
    super.initState();
    if (widget.controller != null) {
      _controller = widget.controller!;
      _ownsController = false;
    } else {
      _controller = MessengerController();
      _ownsController = true;
    }
  }

  @override
  void dispose() {
    if (_ownsController) {
      _controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const seed = Color(0xFF2C6BED);
    return MaterialApp(
      title: 'PostQ',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: seed,
          brightness: Brightness.light,
        ),
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: seed,
          brightness: Brightness.dark,
        ),
      ),
      home: ListenableBuilder(
        listenable: _controller,
        builder: (context, _) {
          if (_controller.isReady) {
            return ChatsScreen(controller: _controller);
          }
          return _SetupNameScreen(controller: _controller);
        },
      ),
    );
  }
}

class _SetupNameScreen extends StatefulWidget {
  const _SetupNameScreen({required this.controller});

  final MessengerController controller;

  @override
  State<_SetupNameScreen> createState() => _SetupNameScreenState();
}

class _SetupNameScreenState extends State<_SetupNameScreen> {
  final _nameController = TextEditingController();

  void _start() {
    final name = _nameController.text.trim();
    if (name.isEmpty) return;
    widget.controller.start(displayName: name);
  }

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 360),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Icon(
                    Icons.lock_outline_rounded,
                    size: 48,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'PostQ',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.headlineMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Private, peer-to-peer messaging.',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 32),
                  TextField(
                    controller: _nameController,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _start(),
                    decoration: InputDecoration(
                      labelText: 'Your name',
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                  ),
                  if (widget.controller.error != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      widget.controller.error!,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                  ],
                  const SizedBox(height: 16),
                  FilledButton(
                    onPressed: widget.controller.isStarting ? null : _start,
                    child: widget.controller.isStarting
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('Continue'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
