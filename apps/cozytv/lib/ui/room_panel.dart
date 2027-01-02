import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import '../engine/dev_log.dart';
import '../engine/room_link.dart';
import '../engine/room_source.dart';
import '../engine/watch_room.dart';
import 'room_playback.dart';

/// Only a canonical v2 invitation can prompt from another app. No network
/// operation or clipboard read occurs until the user chooses to connect.
Future<void> showWatchRoom(
  BuildContext context, {
  RoomPlayback? playback,
  RoomLookup? lookup,
  String? external,
}) async {
  if (watchRoom.panelOpen) return;
  AutoInvite? invitation;
  if (external != null) {
    if (watchRoom.active) return;
    try {
      invitation = AutoInvite.parse(external);
    } on FormatException {
      return;
    }
  }
  watchRoom.panelOpen = true;
  try {
    final open = await showDialog<VoidCallback>(
      context: context,
      builder: (_) => RoomPanel(
        playback: playback,
        lookup: lookup ?? playback?.lookup,
        incoming: invitation,
      ),
    );
    if (open != null) {
      if (playback != null && playback.player.state.playing) {
        await playback.player.pause();
      }
      open();
    }
  } finally {
    watchRoom.panelOpen = false;
  }
}

class RoomButton extends StatelessWidget {
  const RoomButton({
    super.key,
    this.playback,
    this.lookup,
    this.compact = false,
  });
  final RoomPlayback? playback;
  final RoomLookup? lookup;
  final bool compact;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: watchRoom,
    builder: (context, _) {
      final pending = watchRoom.phase == RoomPhase.approval;
      final label = pending
          ? '确认加入'
          : watchRoom.connected
          ? '房间设置'
          : watchRoom.active
          ? '等待连接'
          : '一起看';
      final icon = Badge(
        isLabelVisible: pending || watchRoom.unread > 0,
        child: Icon(
          watchRoom.connected
              ? Icons.manage_accounts_outlined
              : Icons.people_outline,
        ),
      );
      Future<void> open() =>
          showWatchRoom(context, playback: playback, lookup: lookup);

      if (compact ||
          MediaQuery.sizeOf(context).width < (playback == null ? 385 : 540)) {
        return IconButton(
          tooltip: label,
          onPressed: open,
          icon: icon,
          color: compact ? Colors.white : null,
        );
      }
      return TextButton.icon(icon: icon, label: Text(label), onPressed: open);
    },
  );
}

class RoomPanel extends StatefulWidget {
  const RoomPanel({super.key, this.playback, this.lookup, this.incoming});
  final AutoInvite? incoming;
  final RoomPlayback? playback;
  final RoomLookup? lookup;
  @override
  State<RoomPanel> createState() => _RoomPanelState();
}

class _RoomPanelState extends State<RoomPanel> {
  final input = TextEditingController();
  bool _matching = false;
  bool _wasConnected = false;
  late final room = widget.playback?.room ?? watchRoom;
  String? error;
  String? _autoMatched;
  bool copied = false;
  late AutoInvite? incoming = widget.incoming;

  @override
  void initState() {
    super.initState();
    _wasConnected = room.connected;
    room.addListener(_changed);
  }

  void _changed() {
    if (!room.active) {
      error = null;
      _matching = false;
      _autoMatched = null;
      input.clear();
      copied = false;
    }
    if (room.connected && !_wasConnected) {
      if (room.host) {
        scheduleMicrotask(() {
          if (mounted &&
              room.connected &&
              ModalRoute.isCurrentOf(context) == true) {
            Navigator.pop(context);
          }
        });
      }
    }
    _wasConnected = room.connected;
    if (!room.host && room.connected && !_matching) {
      final frame = room.remote;
      if (frame == null) {
        _autoMatched = null;
      } else if (room.viewer == null) {
        final key =
            '${room.generation}:${frame.revision}:${frame.target}';
        if (key != _autoMatched) {
          _autoMatched = key;
          unawaited(_match());
        }
      }
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    room.removeListener(_changed);
    input.dispose();
    super.dispose();
  }

  Future<void> _join() async {
    final RoomInvitation link;
    try {
      link = RoomInvitation.parse(input.text);
    } on FormatException catch (e) {
      setState(() => error = e.message);
      return;
    }
    final frame = widget.playback?.current;
    if (link.reverse && frame == null) {
      setState(() => error = '这是反向邀请。请先播放视频，再从播放页粘贴邀请');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(link.reverse ? '以房主身份连接？' : '加入好友房间？'),
        content: SingleChildScrollView(
          child: Text(
            [
              if (link.reverse)
                '你将控制播放并分享「${frame!.label}」的进度。'
              else
                '加入后自动匹配本机片源，并跟随房主的播放和弹幕进度。',
              '请仅接受可信好友的邀请。直连时双方能看到彼此的网络地址。',
              if (link is AutoInvite) '自动连接，必要时通过公共中继转发端到端加密的数据。',
              if (link is RoomInvite)
                '连接到 ${link.address.address}，端口 ${link.port}',
            ].join('\n\n'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('连接'),
          ),
        ],
      ),
    );
    if (!mounted || ok != true || room.active) return;
    await _connect(link);
  }

  Future<void> _connect(RoomInvitation link) async {
    if (room.active || (link.reverse && widget.playback?.current == null)) {
      return;
    }
    input.clear();
    incoming = null;
    error = null;
    await room.join(link, broadcaster: widget.playback);
  }

  Future<void> _match() async {
    final frame = room.remote;
    if (_matching || frame == null || room.host || room.viewer != null) return;
    final session = room.generation;
    bool active() =>
        mounted &&
        room.connected &&
        room.generation == session &&
        room.remote?.revision == frame.revision &&
        room.remote?.target == frame.target &&
        room.viewer == null &&
        ModalRoute.isCurrentOf(context) == true;
    if (!active()) return;
    setState(() {
      _matching = true;
      error = null;
    });
    final playback = widget.playback;
    try {
      if (frame.target != null &&
          playback != null &&
          playback.mismatch == null) {
        playback.follow();
        if (playback.following) {
          Navigator.pop(context);
          return;
        }
      }
      final lookup = widget.lookup;
      final open =
          lookup == null || frame.target == null || frame.title == '网盘视频'
          ? null
          : await lookup(frame, active).timeout(roomLookupTimeout);
      if (!mounted || !active()) return;
      if (open != null) {
        Navigator.pop(context, open);
        return;
      }
      error = roomMismatch;
      room.report(false, false, mismatch: true);
    } catch (_) {
      if (active()) {
        error = '片源检查失败，请检查网络后重新匹配';
        room.report(false, false, unavailable: true);
      }
    } finally {
      if (mounted && room.generation == session) {
        setState(() => _matching = false);
      }
    }
  }

  List<Widget> _idle() {
    if (incoming case final link?) {
      return [
        Text('加入好友房间？', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        const Text('请确认邀请来自可信好友。连接后请核对六位数字。自动匹配本机片源，跟随房主的播放和弹幕进度。'),
        const SizedBox(height: 8),
        const Text('自动选择直连或加密中继。对方可能看到你的网络地址。'),
        const SizedBox(height: 16),
        FilledButton(onPressed: () => _connect(link), child: const Text('连接')),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
      ];
    }
    return [
      if (room.notice != null)
        Text(
          room.notice!,
          style: TextStyle(color: Theme.of(context).colorScheme.primary),
        ),
      const Text('先创建房间并邀请好友加入，连接后再搜索和播放双方共有的片源。普通片源可用，网盘视频暂不支持一起看。'),
      const SizedBox(height: 12),
      FilledButton.icon(
        onPressed: () {
          if (room.active) return;
          error = null;
          unawaited(room.createAuto());
        },
        icon: const Icon(Icons.add),
        label: const Text('创建双人房间'),
      ),
      const Divider(height: 28),
      TextField(
        controller: input,
        onChanged: (value) {
          if (room.active || !value.trim().startsWith('cozytv://')) return;
          try {
            final link = RoomInvitation.parse(value);
            FocusScope.of(context).unfocus();
            // Legacy invitations contain a literal IP. Confirm that address
            // before dialing; automatic invitations use a fixed relay domain.
            unawaited(link is AutoInvite ? _connect(link) : _join());
          } on FormatException {
            // The invitation can still be partially typed.
          }
        },
        maxLines: 2,
        autocorrect: false,
        enableSuggestions: false,
        decoration: const InputDecoration(
          labelText: '粘贴好友的邀请',
          border: OutlineInputBorder(),
        ),
      ),
      const SizedBox(height: 10),
      FilledButton.tonal(onPressed: _join, child: const Text('使用邀请连接')),
      const SizedBox(height: 12),
      const Text('粘贴可信好友的自动邀请即连接，确认后自动匹配片源并跟随。直连时对方可能看到你的网络地址。'),
      // Debug builds only: hand the recent trail to whoever is debugging.
      if (devLogging) ...[
        const Divider(height: 28),
        TextButton(
          onPressed: () async {
            final tail = devLogTail();
            if (tail.isEmpty || !mounted) return;
            await Clipboard.setData(ClipboardData(text: tail));
            if (!mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('已复制最近日志')),
            );
          },
          child: const Text('复制最近日志'),
        ),
        Text(
          '开发版日志：${devLogFile?.path ?? ''}',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    ];
  }

  List<Widget> _connected() {
    final playback = widget.playback;
    final frame = room.remote;

    return [
      Row(
        children: [
          const Icon(Icons.lock_outline, size: 16),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              room.reconnecting
                  ? '连接中断，正在自动重连…'
                  : room.relayed
                  ? '端到端加密 · 中继连接'
                  : '端到端加密 · 直连',
            ),
          ),
        ],
      ),
      const SizedBox(height: 8),
      if (room.reconnecting)
        const Text('请双方回到前台，保持网络连接')
      else if (room.peerAway)
        Text(room.host ? '好友已切到后台，等待返回' : '房主已切到后台，等待返回')
      else if (room.host)
        Text(
          room.showAdNotice
              ? '正在跳过广告，请稍后…'
              : room.peerSlow
              ? '好友网络波动，正在缓冲…'
              : room.guestUnavailable
              ? '好友片源检查失败，无法进入当前片源，请换一个片源'
              : room.guestMismatch
              ? '好友片源不匹配，无法进入当前片源，请换一个片源'
              : room.guestBuffering
              ? '等待好友准备完成'
              : room.guestFollowing
              ? '好友正在跟随你'
              : '等待好友同步',
          style: room.peerSlow
              ? TextStyle(color: Theme.of(context).colorScheme.tertiary)
              : room.guestBlocked
              ? TextStyle(color: Theme.of(context).colorScheme.error)
              : null,
        ),
      if (playback != null && (playback.hosting || playback.following)) ...[
        if (playback.localWait case final wait?)
          Text('本机 · ${wait.label}'),
        if (room.host && room.guestWait != null)
          Text('好友 · ${room.guestWait!.label}'),
        if (playback.landingDetails case final details?)
          Text(details, style: Theme.of(context).textTheme.bodySmall),
      ],
      if (room.host && !room.peerSourcesReady)
        const Text('等待好友同步共同片源…（若长时间无响应，请双方更新 CozyTV）'),
      if (room.peerSourcesReady) ...[
        Text('双方共有 ${room.sharedSourceKeys.length} 个可用普通片源'),
        if (room.sharedSourceKeys.isEmpty)
          const Text('双方没有共同可用的普通片源，请双方启用相同片源后刷新'),
        if (room.host && room.peerSupportsSources)
          TextButton(
            onPressed: () {
              if (!room.requestRoomSources()) {
                setState(() => error = '好友尚未同步共同片源');
              }
            },
            child: const Text('刷新共同片源'),
          ),
      ],
      if (!room.host && frame == null)
        Text(room.hostSelecting ? '房主正在重新选择双方共有的片源…' : '等待房主选择双方共有的片源…'),
      if (!room.host && frame != null) ...[
        Text(
          '房主 · ${frame.label}',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        if (room.showAdNotice) const Text('正在跳过广告，请稍后…'),
        if (_matching) ...[
          const LinearProgressIndicator(),
          const Text('正在匹配本机片源和剧集…'),
        ] else if (playback != null && playback.following)
          TextButton(
            onPressed: () => setState(playback.unfollow),
            child: const Text('停止跟随'),
          )
        else if (room.viewer == null)
          FilledButton.tonal(onPressed: _match, child: const Text('重新匹配并跟随')),
      ],
      const SizedBox(height: 8),
      const Text('聊天仅在本次房间内保留，散房后清空。'),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final phase = room.phase;
    final approval = phase == RoomPhase.approval;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420, maxHeight: 590),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 18),
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    room.active ? (room.host ? '一起看 · 房主' : '一起看 · 好友') : '一起看',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
                IconButton(
                  tooltip: '收起',
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            if (phase == RoomPhase.idle)
              ..._idle()
            else if (phase == RoomPhase.starting ||
                phase == RoomPhase.checking) ...[
              const LinearProgressIndicator(),
              const Text('正在建立加密连接…'),
            ] else if (phase == RoomPhase.inviting) ...[
              const Text('一次性邀请，10 分钟内有效。仅私下发给好友。'),
              const SizedBox(height: 12),
              if (room.invite is RoomInvite)
                const Text('自动中继暂时不可用，已生成直连邀请。建议在同一 Wi-Fi 下使用，异地请稍后重新创建。')
              else
                Text(
                  widget.playback?.current == null
                      ? '等待好友加入房间。连接后返回首页搜索并选择双方共有的片源。'
                      : '已暂停播放，等待好友加入并准备好。',
                ),
              FilledButton.icon(
                onPressed: () async {
                  final invite = room.invite;
                  if (invite == null) return;
                  try {
                    await Clipboard.setData(ClipboardData(text: invite.link));
                    if (mounted && room.invite == invite) {
                      setState(() => copied = true);
                    }
                  } catch (_) {
                    if (mounted) setState(() => error = '复制失败，请稍后重试');
                  }
                },
                icon: const Icon(Icons.copy),
                label: Text(copied ? '已复制，等待好友连接' : '复制邀请'),
              ),
              const Text('好友可以点开邀请，或在 CozyTV「一起看」中粘贴邀请。'),
            ] else if (approval || phase == RoomPhase.waiting) ...[
              const Text('请通过你们已有的联系方式核对下方数字。两边一致且确认是本人后再加入。'),
              Center(
                child: Text(
                  room.code!,
                  style: Theme.of(context).textTheme.headlineLarge
                      ?.copyWith(letterSpacing: 6),
                ),
              ),
              const SizedBox(height: 8),
              if (room.peerAppVersion == null)
                const Text('正在核对对方版本…')
              else
                Text(
                  approval
                      ? (room.peerVersionMatches
                            ? '好友版本 ${room.peerVersionLabel}，与房主一致'
                            : '好友版本 ${room.peerVersionLabel}，房主版本 ${room.appLabel}，不一致')
                      : (room.peerVersionMatches
                            ? '房主版本 ${room.peerVersionLabel}，与好友一致'
                            : '房主版本 ${room.peerVersionLabel}，好友版本 ${room.appLabel}，不一致'),
                  style: room.peerVersionMatches
                      ? null
                      : TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              if (approval)
                FilledButton(
                  onPressed: room.peerVersionMatches ? room.approve : null,
                  child: Text(
                    room.peerVersionMatches ? '核对一致，允许加入' : '版本一致后才能加入',
                  ),
                )
              else
                const Center(child: Text('等待对方确认…')),
            ] else
              ..._connected(),
            if (error != null)
              Text(
                error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            if (room.active)
              TextButton(
                onPressed: () => room.end('房间已关闭，聊天已清空'),
                child: Text(
                  room.connected
                      ? (room.host ? '解散房间' : '退出房间')
                      : approval
                      ? '拒绝并关闭'
                      : '取消连接',
                ),
              ),
          ],
        ),
      ),
    );
  }
}
