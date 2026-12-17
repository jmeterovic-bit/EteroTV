import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../platform/background.dart';
import '../platform/device.dart';
import '../platform/win_window.dart';
import '../player/own_player.dart';
import '../state/app_state.dart';
import '../sync/handoff.dart';
import 'i18n.dart';
import 'play.dart';

/// EteroTV is on the screen (Android: resumed, or in picture in picture).
bool onScreen() {
  final s = WidgetsBinding.instance.lifecycleState;
  return s == AppLifecycleState.resumed || s == AppLifecycleState.inactive;
}

/// «Seguir viendo en…» on the device that plays: lists the other devices
/// and, once the video plays on the one chosen, closes the player here
/// ([close]). Nothing changes here if it does not play there.
Future<void> sendHandoff(BuildContext context, VoidCallback close) async {
  final state = context.read<AppState>();
  final sent = await showDialog<bool>(
    context: context,
    builder: (_) => HandoffDialog(state: state),
  );
  if (sent == true) {
    state.markHandedOff();
    close();
  }
}

/// A video sent by another device: it plays here, in the profile it was
/// watched in when this device has it. Completes true once it moves.
Future<bool> receiveHandoff(AppState state, HandoffRequest r) async {
  final own = state.own;
  // Something already plays here: it gives way.
  if (own is OwnPlayer && own.isOpen) {
    state.markHandedOff();
    await own.stop();
    for (var i = 0; i < 30 && own.isOpen; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
  final profile = r.item['profile'] as String?;
  if (profile != null && state.hasProfile(profile) && (profile != state.profileId || !state.profileChosen)) {
    await state.selectProfile(profile);
  } else if (!state.profileChosen) {
    await state.selectProfile(state.profileId);
  }
  // Android in the background (2.6.1): EteroTV comes to the front first.
  if (Platform.isAndroid && !onScreen()) {
    await Background.toFront();
    for (var i = 0; i < 50 && !onScreen(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (!onScreen()) return false;
  }
  // Another profile can mean another language, and the app is built again.
  await WidgetsBinding.instance.endOfFrame;
  await WidgetsBinding.instance.endOfFrame;
  final context = navigatorKey.currentState?.overlay?.context;
  if (context == null || !context.mounted) return false;
  if (Platform.isWindows) {
    // The window comes up if it was behind others or minimized.
    WinWindow.bringToFront();
    Timer(const Duration(seconds: 1), WinWindow.release);
  }
  final started = Completer<bool>();
  void done(bool ok) {
    if (!started.isCompleted) started.complete(ok);
  }

  if (own is OwnPlayer && state.useOwnPlayer) {
    own.nextStarted = () => done(true);
  } else {
    // VLC and the other players do not say when the video moves: opening
    // them is enough.
    Timer(const Duration(seconds: 4), () => done(true));
  }
  unawaited(
    playWithChecks(context, (s) => s.playHandoff(r.item), checkConnections: false).whenComplete(() => done(false)),
  );
  return started.future.timeout(const Duration(seconds: 60), onTimeout: () => false);
}

enum _Step { searching, list, sending, failed }

class HandoffDialog extends StatefulWidget {
  const HandoffDialog({super.key, required this.state, this.find, this.send});
  final AppState state;

  /// For tests: what [HandoffClient.find] and [HandoffClient.send] do.
  final Future<List<HandoffDevice>> Function()? find;
  final Future<void> Function(HandoffDevice to)? send;

  @override
  State<HandoffDialog> createState() => _HandoffDialogState();
}

class _HandoffDialogState extends State<HandoffDialog> {
  _Step _step = _Step.searching;
  List<HandoffDevice> _found = [];
  HandoffDevice? _to;
  String _error = '';

  @override
  void initState() {
    super.initState();
    _search();
  }

  Future<void> _search() async {
    setState(() => _step = _Step.searching);
    List<HandoffDevice> found;
    try {
      found = await (widget.find ?? _find)();
    } catch (_) {
      found = [];
    }
    if (!mounted) return;
    setState(() {
      _found = found;
      _step = _Step.list;
    });
  }

  Future<List<HandoffDevice>> _find() async {
    final key = await widget.state.handoffSecret();
    if (key == null) return [];
    return HandoffClient.find(key, selfId: widget.state.deviceId);
  }

  Future<void> _send(HandoffDevice to) async {
    setState(() {
      _to = to;
      _step = _Step.sending;
    });
    try {
      await (widget.send ?? _sendNow)(to);
      if (mounted) Navigator.pop(context, true);
    } on HandoffException catch (e) {
      if (!mounted) return;
      setState(() {
        _step = _Step.failed;
        _error = switch (e.reason) {
          'refused' => tr('{0} no aceptó el video. ¿Tiene la misma cuenta IPTV?', [to.name]),
          'not_started' => tr('El video no empezó en {0}. Sigue aquí.', [to.name]),
          _ => tr('{0} no respondió a tiempo. Sigue aquí.', [to.name]),
        };
      });
    }
  }

  Future<void> _sendNow(HandoffDevice to) async {
    final item = widget.state.handoffItem();
    final key = await widget.state.handoffSecret();
    if (item == null || key == null) throw HandoffException('not_started');
    await HandoffClient.send(to, key, selfId: widget.state.deviceId, selfName: await deviceName(), item: item);
  }

  static IconData _icon(DeviceKind k) => switch (k) {
    DeviceKind.tv => Icons.tv,
    DeviceKind.phone => Icons.smartphone,
    DeviceKind.pc => Icons.computer,
  };

  @override
  Widget build(BuildContext context) {
    final cancel = TextButton(onPressed: () => Navigator.pop(context, false), child: Text(tr('Cancelar')));
    return switch (_step) {
      _Step.searching => AlertDialog(
        title: Text(tr('Seguir viendo en…')),
        content: Row(
          children: [
            const SizedBox.square(dimension: 24, child: CircularProgressIndicator(strokeWidth: 3)),
            const SizedBox(width: 16),
            Expanded(child: Text(tr('Buscando aparatos con EteroTV abierto…'))),
          ],
        ),
        actions: [cancel],
      ),
      _Step.list => AlertDialog(
        title: Text(tr('Seguir viendo en…')),
        content: _found.isEmpty
            ? Text(
                tr(
                  'No encontré otros aparatos. EteroTV tiene que estar abierto en el otro, con la misma cuenta IPTV y en la misma red de la casa.',
                ),
              )
            : SizedBox(
                width: 360,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final (i, d) in _found.indexed)
                      ListTile(
                        autofocus: i == 0,
                        leading: Icon(_icon(d.kind)),
                        title: Text(d.name),
                        onTap: () => _send(d),
                      ),
                  ],
                ),
              ),
        actions: [
          TextButton(autofocus: _found.isEmpty, onPressed: _search, child: Text(tr('Buscar de nuevo'))),
          cancel,
        ],
      ),
      _Step.sending => AlertDialog(
        title: Text(tr('Seguir viendo en…')),
        content: Row(
          children: [
            const SizedBox.square(dimension: 24, child: CircularProgressIndicator(strokeWidth: 3)),
            const SizedBox(width: 16),
            Expanded(
              child: Text(tr('Esperando a que empiece en {0}. Aquí se corta en cuanto empiece allá.', [_to!.name])),
            ),
          ],
        ),
        actions: [cancel],
      ),
      _Step.failed => AlertDialog(
        title: Text(tr('Seguir viendo en…')),
        content: Text(_error),
        actions: [
          TextButton(autofocus: true, onPressed: _search, child: Text(tr('Buscar de nuevo'))),
          cancel,
        ],
      ),
    };
  }
}
