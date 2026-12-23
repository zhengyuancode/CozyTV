part of 'quark_share.dart';

/// One open-ended read by the player. A seek gets a new queue. Neither the
/// client nor any of its unrelated API requests belongs to this queue.
class _OriginalRead {
  _OriginalRead(this.client, this.url, this.headers, this.size, this.width);
  final http.Client client;
  final Uri url;
  final Map<String, String> headers;
  final int size;
  final int width;
  final _queue = <_OriginalPart>[];
  bool _cancelled = false;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final part in _queue) {
      part.abort();
    }
  }

  Future<void> serve(HttpResponse out, int start) async {
    unawaited(out.done.then<void>((_) => cancel(), onError: (_) => cancel()));
    var next = start;
    // Keep the previous 2 MiB serial strategy for the read-only comparison.
    final block = width == 1 ? 2 << 20 : 512 << 10;
    void fill(int limit) {
      while (!_cancelled && next < size && _queue.length < limit) {
        final last = min(size - 1, next + block - 1);
        final part = _OriginalPart();
        _queue.add(part);
        unawaited(_fetch(part, next, last));
        next = last + 1;
      }
    }

    fill(1);
    var offset = start;
    while (!_cancelled && _queue.isNotEmpty) {
      final part = _queue.first;
      await for (final chunk in part.data.stream) {
        if (_cancelled) return;
        if (offset == start) {
          out.statusCode = 206;
          out.headers.set('Content-Type', 'application/octet-stream');
          out.headers.set('Accept-Ranges', 'bytes');
          out.headers.set('Content-Range', 'bytes $start-${size - 1}/$size');
          out.contentLength = size - start;
        }
        out.add(chunk);
        await out.flush();
        offset += chunk.length;
        // Do not prefetch for a short file-header probe or failed response.
        if (_queue.length < width && offset - start >= 65536) fill(width);
      }
      if (_cancelled) return;
      if (part.failure != null) {
        if (offset == start) out.statusCode = part.failure!;
        return; // A short response forces the player to reopen at the gap.
      }
      _queue.removeAt(0);
      fill(width);
    }
  }

  // Each producer can only enqueue its own bounded range. Later responses
  // may complete first but only the head of the queue reaches the player.
  Future<void> _fetch(_OriginalPart part, int offset, int last) async {
    var retries = 0;
    try {
      while (!_cancelled && offset <= last) {
        final stop = part.stop = Completer<void>();
        final request =
            http.AbortableRequest('GET', url, abortTrigger: stop.future)
              ..followRedirects = false
              ..headers.addAll({...headers, 'Range': 'bytes=$offset-$last'});
        try {
          final response = await client
              .send(request)
              .timeout(const Duration(seconds: 18));
          final range = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$')
              .firstMatch(response.headers['content-range'] ?? '');
          final end = int.tryParse(range?[2] ?? '') ?? -1;
          if (_cancelled ||
              response.statusCode != 206 ||
              range?[1] != '$offset' ||
              end < offset ||
              end > last ||
              range?[3] != '$size' ||
              (response.contentLength != null &&
                  response.contentLength != end - offset + 1)) {
            await response.stream.listen((_) {}).cancel();
            part.failure =
                const {
                  401,
                  403,
                  404,
                  412,
                  416,
                  429,
                }.contains(response.statusCode)
                ? response.statusCode
                : 502;
            return;
          }
          await for (final chunk in response.stream.timeout(
            const Duration(seconds: 15),
          )) {
            if (_cancelled) return;
            if (offset + chunk.length > end + 1) {
              throw const FormatException('分段超出请求范围');
            }
            if (chunk.isEmpty) continue;
            part.data.add(chunk);
            offset += chunk.length;
          }
          if (offset == end + 1) {
            retries = 0;
            continue;
          }
        } on http.ClientException {
          // Retry only the missing bytes, never replay bytes already queued.
        } on TimeoutException {
          part.abort();
        }
        if (++retries > 2) {
          part.failure = 502;
          return;
        }
      }
    } catch (_) {
      part.failure = 502;
    } finally {
      unawaited(part.data.close());
    }
  }
}

class _OriginalPart {
  final data = StreamController<List<int>>();
  Completer<void>? stop;
  int? failure;

  void abort() {
    final signal = stop;
    if (signal != null && !signal.isCompleted) signal.complete();
  }
}
