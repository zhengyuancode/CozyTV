import 'package:material_ui/material_ui.dart';

import '../engine/watch_room.dart';

/// Both presentations use the same in-memory message list. Only the top
/// route may acknowledge messages (the inline player lives under fullscreen).
class RoomChat extends StatefulWidget {
  const RoomChat({
    super.key,
    required this.room,
    this.fullscreen = false,
    this.controlsVisible = false,
  });
  final bool controlsVisible;
  final WatchRoom room;
  final bool fullscreen;

  @override
  State<RoomChat> createState() => _RoomChatState();
}

class _RoomChatState extends State<RoomChat> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  bool _collapsed = false, _invalid = false, _editing = false;
  double _syncTurns = 0;

  static final _compact = IconButton.styleFrom(
    minimumSize: const Size.square(36),
    padding: const EdgeInsets.all(6),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );

  Widget _syncButton(bool overlay) {
    final room = widget.room;
    void request() {
      if (room.requestSync()) setState(() => _syncTurns++);
    }

    final sync = room.canSync ? request : null;
    final icon = AnimatedRotation(
      turns: _syncTurns,
      duration: const Duration(milliseconds: 450),
      curve: Curves.easeOut,
      child: Icon(
        Icons.sync,
        size: overlay ? 18 : 16,
        shadows: overlay ? const [Shadow(blurRadius: 3)] : null,
      ),
    );
    if (overlay) {
      return IconButton(
        tooltip: '一键同步',
        style: _compact,
        onPressed: sync,
        color: widget.controlsVisible ? Colors.white : Colors.white60,
        disabledColor: Colors.white30,
        icon: icon,
      );
    }
    return TextButton.icon(
      onPressed: sync,
      style: TextButton.styleFrom(
        visualDensity: VisualDensity.compact,
        padding: const EdgeInsets.symmetric(horizontal: 8),
      ),
      icon: icon,
      label: const Text('一键同步'),
    );
  }

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  String _blockedMessage(WatchRoom room) => room.guestUnavailable
      ? '好友片源检查失败，无法进入当前片源，请换一个片源'
      : '好友片源不匹配，无法进入当前片源，请换一个片源';

  void _switchSource(BuildContext context) {
    Navigator.of(context).popUntil((route) => route.isFirst);
  }

  Widget _blockedAlert(WatchRoom room, {required bool overlay}) {
    final colors = Theme.of(context).colorScheme;
    final text = _blockedMessage(room);
    if (overlay) {
      return Container(
        margin: const EdgeInsets.only(bottom: 5),
        padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
        decoration: BoxDecoration(
          color: const Color(0xCCB3261E),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.warning_amber_rounded, color: Colors.white, size: 17),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                text,
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
            ),
            TextButton(
              onPressed: () => _switchSource(context),
              style: TextButton.styleFrom(foregroundColor: Colors.white),
              child: const Text('换片源'),
            ),
          ],
        ),
      );
    }
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
      decoration: BoxDecoration(
        color: colors.errorContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Icon(Icons.warning_amber_rounded, color: colors.onErrorContainer, size: 18),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              style: TextStyle(color: colors.onErrorContainer),
            ),
          ),
          TextButton(
            onPressed: () => _switchSource(context),
            child: const Text('换片源'),
          ),
        ],
      ),
    );
  }

  void _send() {
    if (_input.text.trim().isEmpty) return;
    if (!widget.room.chat(_input.text)) {
      setState(() => _invalid = true);
      return;
    }
    _input.clear();
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() {
      _invalid = false;
      _collapsed = false;
    });
  }

  Widget _messages(bool overlay) {
    final room = widget.room;
    if (room.messages.isEmpty) {
      return overlay
          ? const SizedBox.shrink()
          : const Center(child: Text('和好友聊聊这部片吧'));
    }
    return ListView.builder(
      controller: _scroll,
      reverse: true,
      padding: const EdgeInsets.symmetric(vertical: 4),
      itemCount: room.messages.length,
      itemBuilder: (context, i) {
        final m = room.messages[room.messages.length - i - 1];
        final colors = Theme.of(context).colorScheme;
        if (overlay) {
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: m.mine
                        ? '我  '
                        : room.host
                        ? '好友  '
                        : '房主  ',
                    style: TextStyle(
                      color: m.mine
                          ? const Color(0xffb8df93)
                          : const Color(0xff9ddcff),
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  TextSpan(text: m.text),
                ],
              ),
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13,
                shadows: [Shadow(blurRadius: 3)],
              ),
            ),
          );
        }
        return Align(
          alignment: m.mine ? Alignment.centerRight : Alignment.centerLeft,
          child: FractionallySizedBox(
            widthFactor: .84,
            child: Align(
              alignment: m.mine ? Alignment.centerRight : Alignment.centerLeft,
              child: Container(
                margin: const EdgeInsets.symmetric(vertical: 3),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: m.mine
                      ? colors.primaryContainer
                      : colors.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Text(m.text),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _compose(bool overlay) => Row(
    children: [
      if (overlay)
        IconButton(
          tooltip: _collapsed ? '展开聊天' : '收起聊天',
          onPressed: () => setState(() => _collapsed = !_collapsed),
          style: _compact,
          color: _editing ? Colors.white : Colors.white60,
          icon: Badge(
            isLabelVisible: _collapsed && widget.room.unread > 0,
            backgroundColor: Colors.red,
            child: Icon(
              _collapsed
                  ? Icons.chat_bubble_outline
                  : Icons.keyboard_arrow_down,
              size: 17,
            ),
          ),
        ),
      Expanded(
        child: Focus(
          canRequestFocus: false,
          onFocusChange: overlay
              ? (focused) => setState(() => _editing = focused)
              : null,
          child: TextField(
            controller: _input,
            maxLength: 300,
            style: overlay
                ? const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    shadows: [Shadow(blurRadius: 2)],
                  )
                : null,
            autocorrect: false,
            enableSuggestions: false,
            onChanged: (_) {
              if (_invalid) setState(() => _invalid = false);
            },
            decoration: InputDecoration(
              hintText: '发送消息',
              counterText: '',
              isDense: true,
              hintStyle: overlay
                  ? const TextStyle(
                      color: Colors.white54,
                      fontSize: 12,
                      shadows: [Shadow(blurRadius: 2)],
                    )
                  : Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: Theme.of(context).colorScheme.onSurface
                          .withValues(alpha: .5),
                    ),
              filled: !overlay,
              fillColor: Theme.of(context).colorScheme.onSurface
                  .withValues(alpha: .05),
              border: overlay
                  ? InputBorder.none
                  : OutlineInputBorder(
                      borderSide: BorderSide.none,
                      borderRadius: BorderRadius.circular(18),
                    ),
              contentPadding: overlay
                  ? const EdgeInsets.symmetric(horizontal: 2, vertical: 6)
                  : const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            ),
            textInputAction: TextInputAction.send,
            onSubmitted: (_) => _send(),
            onTapOutside: (_) => FocusScope.of(context).unfocus(),
          ),
        ),
      ),
      IconButton(
        tooltip: _invalid ? '请稍后重新发送' : '发送',
        style: overlay ? _compact : null,
        icon: Icon(
          _invalid ? Icons.refresh : Icons.send_rounded,
          size: overlay ? 16 : 19,
        ),
        color: overlay
            ? (_editing ? Colors.white : Colors.white60)
            : Theme.of(context).colorScheme.onSurfaceVariant,
        onPressed: _send,
      ),
    ],
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.room,
    builder: (context, _) {
      final room = widget.room;
      if (!room.connected) return const SizedBox.shrink();
      final current = ModalRoute.isCurrentOf(context) ?? true;
      final keyboard = MediaQuery.viewInsetsOf(context).bottom;
      final showMessages = !widget.fullscreen || (!_collapsed && keyboard == 0);
      if (current && showMessages && room.unread > 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              !_collapsed &&
              (ModalRoute.isCurrentOf(context) ?? true)) {
            room.markRead();
          }
        });
      }
      if (!widget.fullscreen) {
        return SafeArea(
          top: false,
          child: Column(
            children: [
              if (room.host && room.guestBlocked)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: _blockedAlert(room, overlay: false),
                ),
              if (keyboard == 0)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(
                    children: [
                      Text(
                        '房间聊天',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          room.reconnecting
                              ? '正在自动重连…'
                              : room.peerAway
                              ? (room.host ? '好友已切到后台' : '房主已切到后台')
                              : room.host
                              ? room.showAdNotice
                                    ? '正在跳过广告，请稍后…'
                                    : room.peerSlow
                                    ? '好友网络波动，正在缓冲…'
                                    : room.guestUnavailable
                                    ? '好友片源检查失败'
                                    : room.guestMismatch
                                    ? '好友片源不匹配'
                                    : room.guestBuffering
                                    ? room.guestWait == null
                                          ? '等待好友准备'
                                          : '好友${room.guestWait!.label}'
                                    : room.guestFollowing
                                    ? '好友正在跟随'
                                    : '等待好友同步'
                              : room.showAdNotice
                              ? '正在跳过广告，请稍后…'
                              : room.peerSlow
                              ? '房主网络波动，正在缓冲…'
                              : room.remote?.buffering == true &&
                                    room.viewer != null
                              ? '等待双方准备'
                              : room.viewer != null
                              ? '正在跟随房主'
                              : '未跟随房主',
                          textAlign: TextAlign.end,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 4),
                      _syncButton(false),
                    ],
                  ),
                ),
              Expanded(child: _messages(false)),
              _compose(false),
            ],
          ),
        );
      }
      return SafeArea(
        child: LayoutBuilder(
          builder: (context, box) {
            final bottom =
                (keyboard > 0
                        ? keyboard
                        : widget.controlsVisible
                        ? 62.0
                        : 6.0)
                    .clamp(0.0, (box.maxHeight - 52).clamp(0.0, box.maxHeight));
            return AnimatedPadding(
              duration: Duration(milliseconds: keyboard > 0 ? 0 : 160),
              curve: Curves.easeOut,
              padding: EdgeInsets.only(left: 12, right: 12, bottom: bottom),
              child: Align(
                alignment: Alignment.bottomLeft,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: (box.maxWidth * .44).clamp(245.0, 360.0),
                  ),
                  child: Material(
                    color: Colors.transparent,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (room.host && room.guestBlocked)
                          Flexible(
                            child: _blockedAlert(room, overlay: true),
                          ),
                        if (showMessages && room.messages.isNotEmpty)
                          Flexible(
                            child: Container(
                              constraints: const BoxConstraints(maxHeight: 104),
                              margin: const EdgeInsets.only(bottom: 5),
                              decoration: BoxDecoration(
                                color: const Color(0x59000000),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: _messages(true),
                            ),
                          ),
                        // Keep the send and sync targets still during a pointer tap.
                        TextFieldTapRegion(
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                child: AnimatedContainer(
                                  key: const ValueKey('roomComposer'),
                                  duration: const Duration(milliseconds: 150),
                                  curve: Curves.easeOut,
                                  width: _editing ? 310 : 200,
                                  decoration: BoxDecoration(
                                    color: _editing
                                        ? const Color(0x85000000)
                                        : const Color(0x30000000),
                                    borderRadius: BorderRadius.circular(18),
                                  ),
                                  child: _compose(true),
                                ),
                              ),
                              const SizedBox(width: 4),
                              _syncButton(true),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      );
    },
  );
}

// media_kit mounts the bottom controls when shown and removes them at
// the end of its fade. Observe that lifecycle rather than guessing a timeout.
class RoomBarVisibility extends StatefulWidget {
  const RoomBarVisibility({
    super.key,
    required this.onChanged,
    required this.child,
  });
  final ValueChanged<bool> onChanged;
  final Widget child;
  @override
  State<RoomBarVisibility> createState() => _RoomBarVisibilityState();
}

class _RoomBarVisibilityState extends State<RoomBarVisibility> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onChanged(true);
    });
  }

  @override
  void dispose() {
    final notify = widget.onChanged;
    WidgetsBinding.instance.addPostFrameCallback((_) => notify(false));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
