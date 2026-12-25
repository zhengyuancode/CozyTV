import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:xml/xml.dart';

import 'cloud_index.dart' show readCloudResponse;
import 'models.dart';

/// Only a direct media URL is shared. Never serialize playback headers,
/// account state, local files, or loopback addresses into a TV command.
bool canCastMedia(CozyPlayback media) {
  final uri = media.url;
  final ip = InternetAddress.tryParse(uri.host);
  return {'http', 'https'}.contains(uri.scheme) &&
      uri.userInfo.isEmpty &&
      uri.host.isNotEmpty &&
      uri.host != 'localhost' &&
      !uri.host.endsWith('.localhost') &&
      ip?.isLoopback != true &&
      ip?.isMulticast != true &&
      ip?.isLinkLocal != true &&
      uri.host != '0.0.0.0' &&
      uri.host != '::';
}

bool _local(Uri uri) {
  if (uri.scheme != 'http' ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment ||
      uri.port < 1 ||
      uri.port > 65535) {
    return false;
  }
  final ip = InternetAddress.tryParse(uri.host);
  if (ip == null || ip.type != InternetAddressType.IPv4) return false;
  final b = ip.rawAddress;
  return b[0] == 10 ||
      b[0] == 172 && b[1] >= 16 && b[1] <= 31 ||
      b[0] == 192 && b[1] == 168;
}

Uri? tvLocation(String response, String sender) {
  final lines = const LineSplitter().convert(response);
  if (lines.isEmpty || !RegExp(r'^HTTP/1\.[01] 200\b').hasMatch(lines.first)) {
    return null;
  }
  for (final line in lines.skip(1)) {
    final colon = line.indexOf(':');
    if (colon <= 0 ||
        line.substring(0, colon).trim().toLowerCase() != 'location') {
      continue;
    }
    final uri = Uri.tryParse(line.substring(colon + 1).trim());
    if (uri != null && uri.host == sender && _local(uri)) return uri;
  }
  return null;
}

XmlDocument _xml(List<int> data) {
  final text = utf8.decode(data).trim();
  if (text.contains('<!DOCTYPE') || text.contains('<!ENTITY')) {
    throw const FormatException();
  }
  return XmlDocument.parse(text);
}

String? _field(XmlNode node, String name) => node.childElements
    .where((e) => e.name.local == name)
    .firstOrNull
    ?.innerText
    .trim();

class TvRenderer {
  const TvRenderer(this.name, this.description, this.control, this.service);
  final String name;
  final Uri description;
  final Uri control;
  final String service;

  static TvRenderer? parse(Uri location, List<int> data) {
    if (!_local(location)) return null;
    final doc = _xml(data);
    final base = location.resolve(_field(doc.rootElement, 'URLBase') ?? '');
    for (final device in doc.descendantElements.where(
      (e) => e.name.local == 'device',
    )) {
      if (!(_field(device, 'deviceType') ?? '').contains(':MediaRenderer:')) {
        continue;
      }
      final services = device.childElements
          .where((e) => e.name.local == 'serviceList')
          .firstOrNull;
      if (services == null) continue;
      for (final node in services.childElements) {
        final type = _field(node, 'serviceType') ?? '';
        if (!RegExp(r'^urn:schemas-upnp-org:service:AVTransport:[1-9]\d*$')
            .hasMatch(type)) {
          continue;
        }
        final path = _field(node, 'controlURL');
        if (path == null || path.isEmpty) continue;
        final control = base.resolve(path);
        if (!_local(control) || control.host != location.host) continue;
        final name = _field(device, 'friendlyName');
        return TvRenderer(
          name == null || name.isEmpty ? '智能电视' : name,
          location,
          control,
          type,
        );
      }
    }
    return null;
  }
}

String tvTime(Duration position) => [
  position.inHours,
  position.inMinutes % 60,
  position.inSeconds % 60,
].map((n) => n.toString().padLeft(2, '0')).join(':');

class TvCastClient {
  // Keep local TV controls (which may include signed links) off HTTP proxies.
  TvCastClient({http.Client? client})
    : _client = client ?? IOClient(HttpClient()..findProxy = (_) => 'DIRECT');
  final http.Client _client;
  RawDatagramSocket? _socket;
  bool _closed = false;

  void close() {
    _closed = true;
    _socket?.close();
    _client.close();
  }

  Future<List<TvRenderer>> discover() async {
    final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    if (_closed) {
      socket.close();
      return [];
    }
    _socket = socket;
    final pending = <Uri, Future<TvRenderer?>>{};
    try {
      socket.multicastHops = 2;
      socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final packet = socket.receive();
        if (packet == null ||
            pending.length >= 24 ||
            packet.data.length > 8192) {
          return;
        }
        final location = tvLocation(
          latin1.decode(packet.data),
          packet.address.address,
        );
        if (location == null) return;
        pending.putIfAbsent(
          location,
          () => describe(location).catchError((Object _) => null),
        );
      }, onError: (Object _) {});
      for (final search in [
        'device:MediaRenderer:1',
        'service:AVTransport:1',
      ]) {
        final query =
            'M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\n'
            'MAN: "ssdp:discover"\r\nMX: 2\r\nST: urn:schemas-upnp-org:$search\r\n\r\n';
        socket.send(
          ascii.encode(query),
          InternetAddress('239.255.255.250'),
          1900,
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 2600));
    } finally {
      socket.close();
      _socket = null;
    }
    return (await Future.wait(pending.values)).whereType<TvRenderer>().toList();
  }

  Future<TvRenderer?> describe(Uri location) async {
    if (!_local(location)) return null;
    final (code, bytes) = await readCloudResponse(
      _client,
      'GET',
      location,
      timeout: const Duration(seconds: 3),
      limit: 128 * 1024,
    );
    return code == 200 ? TvRenderer.parse(location, bytes) : null;
  }

  Future<XmlDocument?> _command(
    TvRenderer tv,
    String action, [
    Map<String, String> args = const {},
  ]) async {
    if (!_local(tv.control) || tv.description.host != tv.control.host) {
      throw const FormatException();
    }
    final xml = XmlBuilder();
    xml.element(
      's:Envelope',
      attributes: {
        'xmlns:s': 'http://schemas.xmlsoap.org/soap/envelope/',
        's:encodingStyle': 'http://schemas.xmlsoap.org/soap/encoding/',
      },
      nest: () {
        xml.element(
          's:Body',
          nest: () {
            xml.element(
              'u:$action',
              attributes: {'xmlns:u': tv.service},
              nest: () {
                xml.element('InstanceID', nest: '0');
                for (final entry in args.entries) {
                  xml.element(entry.key, nest: entry.value);
                }
              },
            );
          },
        );
      },
    );
    final (code, bytes) = await readCloudResponse(
      _client,
      'POST',
      tv.control,
      headers: {
        'Content-Type': 'text/xml; charset="utf-8"',
        'SOAPAction': '"${tv.service}#$action"',
      },
      body: xml.buildDocument().toXmlString(),
      timeout: const Duration(seconds: 5),
      limit: 64 * 1024,
    );
    if (code < 200 || code >= 300) throw StateError('电视未接受指令');
    if (bytes.isEmpty) return null;
    final doc = _xml(bytes);
    if (doc.descendantElements.any((e) => e.name.local == 'Fault')) {
      throw StateError('电视未接受指令');
    }
    return doc;
  }

  Future<void> play(TvRenderer tv) async =>
      _command(tv, 'Play', {'Speed': '1'});
  Future<void> pause(TvRenderer tv) async => _command(tv, 'Pause');
  Future<void> stop(TvRenderer tv) async => _command(tv, 'Stop');
  Future<void> seek(TvRenderer tv, Duration time) async =>
      _command(tv, 'Seek', {'Unit': 'REL_TIME', 'Target': tvTime(time)});

  Future<Duration?> position(TvRenderer tv) async {
    final doc = await _command(tv, 'GetPositionInfo');
    final clock = doc?.descendantElements
        .where((e) => e.name.local == 'RelTime')
        .firstOrNull
        ?.innerText;
    if (clock == null ||
        !RegExp(r'^\d{1,4}:[0-5]\d:[0-5]\d(?:\.\d+)?$').hasMatch(clock)) {
      return null;
    }
    final parts = clock.split('.').first.split(':').map(int.parse).toList();
    return Duration(hours: parts[0], minutes: parts[1], seconds: parts[2]);
  }

  /// Returns false when the TV accepted playback but not the resume offset.
  Future<bool> start(TvRenderer tv, CozyPlayback media, Duration from) async {
    if (!canCastMedia(media)) throw const FormatException();
    await _command(tv, 'SetAVTransportURI', {
      'CurrentURI': media.url.toString(),
      'CurrentURIMetaData': '',
    });
    await play(tv);
    if (from.inSeconds < 1) return true;
    try {
      await seek(tv, from);
      return true;
    } catch (_) {
      return false;
    }
  }
}
