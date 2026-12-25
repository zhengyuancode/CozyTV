import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../engine/models.dart';
import '../engine/tv_cast.dart';

class TvCastButton extends StatelessWidget {
  const TvCastButton({super.key, required this.player, required this.media});
  final Player player;
  final CozyPlayback? media;

  @override
  Widget build(BuildContext context) {
    final current = media;
    if (current == null) return const SizedBox.shrink();
    return IconButton(
      tooltip: '投屏',
      icon: const Icon(Icons.cast, color: Colors.white),
      onPressed: () => showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => TvCastDialog(player: player, media: current),
      ),
    );
  }
}

class TvCastDialog extends StatefulWidget {
  const TvCastDialog({
    super.key,
    required this.player,
    required this.media,
    this.client,
  });
  final Player player;
  final CozyPlayback media;
  final TvCastClient? client;
  @override
  State<TvCastDialog> createState() => _TvCastDialogState();
}

class _TvCastDialogState extends State<TvCastDialog> {
  static const _channel = MethodChannel('cozytv/airplay');
  static const _savedKey = 'cozytv.lastRenderer';
  late final _client = widget.client ?? TvCastClient();
  final _address = TextEditingController();
  final _devices = <Uri, TvRenderer>{};
  TvRenderer? _active;
  bool _searching = false;
  bool _busy = false;
  bool _paused = false;
  bool _resume = false;
  String? _notice;
  bool get _apple => Platform.isIOS || Platform.isMacOS;
  bool get _discover => !Platform.isIOS;

  @override
  void initState() {
    super.initState();
    if (canCastMedia(widget.media)) unawaited(_scan());
  }

  Future<void> _scan() async {
    if (_searching) return;
    setState(() {
      _searching = true;
      _notice = null;
      _devices.clear();
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      final last = prefs.getString(_savedKey);
      if (last != null) {
        try {
          final tv = await _client.describe(Uri.parse(last));
          if (mounted && tv != null) setState(() => _devices[tv.control] = tv);
        } catch (_) {
          // A previously selected TV can be offline or on another network.
        }
      }
      if (mounted && _discover) {
        for (final tv in await _client.discover()) {
          _devices[tv.control] = tv;
        }
      }
    } catch (_) {
      if (mounted && _active == null) _notice = '未能搜索电视，请检查本地网络权限或手动添加。';
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  Future<void> _run(Future<void> Function() work) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      await work();
    } catch (_) {
      _notice = '投屏操作失败。请检查电视是否在线，或更换可直接播放的线路。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _add() async {
    final uri = Uri.tryParse(_address.text.trim());
    final tv = uri == null ? null : await _client.describe(uri);
    if (tv == null) {
      _notice = '未识别电视，请填写同一局域网内的 DLNA 设备描述地址。';
      return;
    }
    _devices[tv.control] = tv;
    _notice = '已找到 ${tv.name}，点击设备开始投屏';
  }

  Future<void> _airplay() async {
    final player = widget.player;
    final playing = player.state.playing;
    final start = player.state.position;
    await player.pause();
    try {
      if (!mounted) return;
      final millis = await _channel.invokeMethod<int>('present', {
        'url': widget.media.url.toString(),
        'position': start.inMilliseconds,
      });
      if (!mounted) return;
      if (millis != null &&
          millis >= 0 &&
          (millis - start.inMilliseconds).abs() > 1000) {
        await player.seek(Duration(milliseconds: millis));
      }
      if (mounted) Navigator.pop(context);
    } on PlatformException {
      _notice = '系统播放器无法播放此线路。可更换线路，或在控制中心使用屏幕镜像。';
    } finally {
      if (mounted && playing) await player.play();
    }
  }

  Future<void> _cast(TvRenderer tv) async {
    final player = widget.player;
    final resumed = await _client.start(
      tv,
      widget.media,
      player.state.position,
    );
    if (!mounted) return;
    _active = tv;
    _resume = player.state.playing;
    _paused = false;
    if (_resume) await player.pause();
    if (!resumed) _notice = '电视未接受进度跳转，可能从头开始播放。';
    if (!tv.description.hasQuery) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_savedKey, tv.description.toString());
      } catch (_) {
        // Persistence is optional for the current session.
      }
    }
  }

  Future<void> _finish(TvRenderer tv) async {
    Duration? at;
    try {
      at = await _client.position(tv);
    } catch (_) {
      // Some renderers do not expose playback position.
    }
    try {
      await _client.stop(tv);
    } catch (_) {
      _notice = '电视没有响应，请用遥控器停止播放。已返回本机。';
    }
    if (!mounted) return;
    _active = null;
    final player = widget.player;
    if (at != null && at > Duration.zero && at < player.state.duration) {
      await player.seek(at);
    }
    if (_resume && mounted) await player.play();
    if (_notice == null && mounted) Navigator.pop(context);
  }

  @override
  void dispose() {
    _address.dispose();
    _client.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tv = _active;
    return PopScope(
      canPop: !_busy && tv == null,
      child: AlertDialog(
        scrollable: true,
        title: Text(tv == null ? '投屏到电视' : '正在投屏 · ${tv.name}'),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (!canCastMedia(widget.media))
                const Text('这条线路使用本机文件，电视无法直接读取。请使用系统屏幕镜像或更换线路。')
              else if (tv != null) ...[
                const Text('请保持 CozyTV 打开，也可以使用电视遥控器控制播放。'),
                const SizedBox(height: 12),
                FilledButton.icon(
                  icon: Icon(_paused ? Icons.play_arrow : Icons.pause),
                  label: Text(_paused ? '继续播放' : '暂停播放'),
                  onPressed: _busy
                      ? null
                      : () => _run(() async {
                          if (_paused) {
                            await _client.play(tv);
                          } else {
                            await _client.pause(tv);
                          }
                          _paused = !_paused;
                        }),
                ),
              ] else ...[
                const Text('请连接同一 Wi-Fi，并打开电视上的投屏接收功能。'),
                if (_apple)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.airplay),
                    title: const Text('AirPlay'),
                    subtitle: const Text('在系统播放器中选择电视'),
                    onTap: _busy ? null : () => _run(_airplay),
                  ),
                const Divider(),
                Row(
                  children: [
                    const Expanded(child: Text('DLNA 电视')),
                    IconButton(
                      tooltip: '刷新电视',
                      onPressed: _busy || _searching ? null : _scan,
                      icon: const Icon(Icons.refresh),
                    ),
                  ],
                ),
                if (_searching) const LinearProgressIndicator(),
                for (final device in _devices.values)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.tv),
                    title: Text(
                      device.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(device.description.host),
                    trailing: IconButton(
                      tooltip: '复制设备描述地址',
                      icon: const Icon(Icons.copy, size: 20),
                      onPressed: () async {
                        await Clipboard.setData(
                          ClipboardData(text: device.description.toString()),
                        );
                        if (mounted) {
                          setState(() => _notice = '已复制，可在另一台设备手动添加');
                        }
                      },
                    ),
                    onTap: _busy ? null : () => _run(() => _cast(device)),
                  ),
                if (!_searching && _devices.isEmpty)
                  Text(
                    _discover
                        ? '未发现电视，请检查本地网络权限。'
                        : '侧载版可粘贴 Mac 端投屏列表中复制的设备地址。',
                  ),
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: const Text('手动添加电视'),
                  children: [
                    TextField(
                      controller: _address,
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      decoration: const InputDecoration(
                        labelText: 'DLNA 设备描述地址',
                        hintText: 'http://192.168.1.8:8000/device.xml',
                      ),
                    ),
                    TextButton(
                      onPressed: _busy ? null : () => _run(_add),
                      child: const Text('查找设备'),
                    ),
                  ],
                ),
                const Text(
                  '只选择可信设备。电视会收到当前视频链接，部分网盘或需要登录的线路可能无法直放。',
                  style: TextStyle(fontSize: 13),
                ),
              ],
              if (_busy) const LinearProgressIndicator(),
              if (_notice != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(_notice!),
                ),
            ],
          ),
        ),
        actions: [
          if (tv == null)
            TextButton(
              onPressed: _busy ? null : () => Navigator.pop(context),
              child: const Text('取消'),
            )
          else
            FilledButton(
              onPressed: _busy ? null : () => _run(() => _finish(tv)),
              child: const Text('结束投屏并返回本机'),
            ),
        ],
      ),
    );
  }
}
