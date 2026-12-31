import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class NasException implements Exception {
  const NasException(this.message, [this.status, this.code]);
  final String message;
  final int? status;
  final String? code;
  @override
  String toString() => message;
}

class Account {
  Account.fromJson(Map<String, dynamic> data)
    : id = data['user_id'] as String? ?? data['username'] as String,
      name = data['display_name'] as String,
      username = data['username'] as String,
      csrf = data['csrf_token'] as String;
  final String name;
  final String id;
  final String username;
  final String csrf;
}

class NasEntry {
  const NasEntry(
    this.id,
    this.name,
    this.directory, {
    this.bytes,
    this.access,
    this.version,
  });
  factory NasEntry.fromJson(Map<String, dynamic> data) => NasEntry(
    data['root_node_id'] as String? ?? data['id'] as String,
    (data['display_name'] ?? data['name']) as String,
    data.containsKey('root_node_id') || data['kind'] == 'directory',
    bytes: data['size_bytes'] as int?,
    access: data['status'] as String?,
    version: data['current_version_id'] as String?,
  );
  final String id;
  final String name;
  final bool directory;
  final int? bytes;
  final String? access;
  final String? version;
}

class NasPage {
  NasPage.fromJson(Map<String, dynamic> json)
    : items = (json['items'] as List<dynamic>)
          .cast<Map<String, dynamic>>()
          .map(NasEntry.fromJson)
          .toList(),
      cursor = json['next_cursor'] as String?;
  final List<NasEntry> items;
  final String? cursor;
}

Uri parseServer(String input) {
  final text = input.trim();
  final uri = Uri.tryParse(text.contains('://') ? text : 'https://$text');
  if (uri == null ||
      !const ['https', 'http'].contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.authority.contains('@') ||
      uri.hasQuery ||
      uri.hasFragment ||
      !const ['', '/'].contains(uri.path) ||
      uri.port < 1 ||
      uri.port > 65535) {
    throw const NasException('请输入 NAS 地址，例如 https://nas.example.com');
  }
  return uri.replace(path: '');
}

class NasApi {
  NasApi(this.server);
  final Uri server;
  static const _sessionName = '__Host-nas-session';
  static const _timeout = Duration(seconds: 12);
  final _http = HttpClient()..connectionTimeout = _timeout;
  String? _session;
  Account? account;

  NasApi transferSession() => NasApi(server)
    ..account = account
    .._session = _session;

  Map<String, String> _headers() => {
    if (_session case final session?) 'Cookie': '$_sessionName=$session',
    if (account case final user?) 'X-CSRF-Token': user.csrf,
  };

  Future<HttpClientResponse> _response(
    String path, {
    String method = 'GET',
    Map<String, Object?>? body,
    List<int>? bytes,
    Map<String, String> extraHeaders = const {},
    Duration timeout = _timeout,
    Map<String, String>? query,
    String? range,
  }) async {
    final uri = server.replace(path: path, queryParameters: query);
    final request = await _http.openUrl(method, uri).timeout(_timeout);
    request.followRedirects = false;
    _headers().forEach(request.headers.set);
    extraHeaders.forEach(request.headers.set);
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    if (bytes != null) {
      request.headers.contentType = ContentType.binary;
      request.contentLength = bytes.length;
      request.add(bytes);
    }
    final response = await request.close().timeout(
      timeout,
      onTimeout: () {
        request.abort();
        throw TimeoutException('NAS 请求超时');
      },
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      var message = 'NAS 请求失败（${response.statusCode}）';
      String? code;
      try {
        final error = jsonDecode(await _text(response));
        if (error is Map && error['message'] is String) {
          message = error['message'] as String;
          code = error['code'] as String?;
        }
      } on FormatException {
        // A proxy may respond with a plain text or HTML error.
      }
      throw NasException(message, response.statusCode, code);
    }
    return response;
  }

  Future<String> _text(HttpClientResponse response) =>
      utf8.decoder.bind(response.timeout(_timeout)).join();

  Future<dynamic> _json(String path, {Map<String, String>? query}) async =>
      jsonDecode(await _text(await _response('/api/v1$path', query: query)));

  Future<void> check() async {
    final response = await _response('/health/ready');
    final value = jsonDecode(await _text(response));
    if (value is! Map || value['status'] != 'ok') {
      throw const NasException('这个地址没有返回 NAS 就绪状态。');
    }
  }

  Future<Account> signIn(
    String username,
    String password, {
    String? name,
    String? invitation,
  }) async {
    final registering = invitation != null;
    final response = await _response(
      registering ? '/api/v1/auth/register' : '/api/v1/auth/login',
      method: 'POST',
      body: {
        'username': username,
        'password': password,
        if (name != null) 'display_name': name,
        if (registering) 'invitation_token': invitation,
      },
    );
    final user = Account.fromJson(jsonDecode(await _text(response)));
    for (final cookie in response.cookies) {
      if (cookie.name == _sessionName && cookie.value.isNotEmpty) {
        _session = cookie.value;
        return account = user;
      }
    }
    throw const NasException('NAS 没有返回有效会话。');
  }

  Future<void> signOut() async {
    final sessions = await _json('/auth/sessions') as List<dynamic>;
    for (final session in sessions) {
      if (session['current'] == true) {
        final id = Uri.encodeComponent(session['id'] as String);
        final response = await _response(
          '/api/v1/auth/sessions/$id',
          method: 'DELETE',
        );
        await response.drain<void>();
        break;
      }
    }
  }

  void forgetAccount() {
    _session = null;
    account = null;
  }

  Future<bool> sessionIsCurrent() async {
    try {
      await _json('/auth/me');
      return true;
    } on NasException catch (error) {
      if (error.status == 401) return false;
      rethrow;
    }
  }

  Future<NasPage> list(String? folder, bool shared, String? cursor) async {
    final path = folder != null
        ? '/nodes/${Uri.encodeComponent(folder)}/children'
        : (shared ? '/shared-with-me' : '/spaces');
    return NasPage.fromJson(
      await _json(
        path,
        query: {'limit': '50', if (cursor != null) 'cursor': cursor},
      ),
    );
  }

  Future<bool> wechatLinked() async {
    final identities = await _json('/auth/identities') as List<dynamic>;
    return identities.any((identity) => identity['provider'] == 'wechat');
  }

  Future<Uri> wechatAuthorization() async {
    final response = await _response(
      '/api/v1/auth/oauth/wechat/authorize',
      method: 'POST',
    );
    final data = jsonDecode(await _text(response));
    final uri = Uri.parse(data['authorization_url'] as String);
    if (uri.scheme != 'https' ||
        uri.host != server.host ||
        uri.port != server.port ||
        uri.userInfo.isNotEmpty ||
        uri.path != '/api/v1/auth/oauth/wechat/launch') {
      throw const NasException('微信授权地址与当前 NAS 的 HTTPS 地址不一致。');
    }
    return uri;
  }

  Future<void> download(NasEntry item, File target) async {
    final response = await _response(
      '/api/v1/nodes/${Uri.encodeComponent(item.id)}/content',
    );
    await response.timeout(_timeout).pipe(target.openWrite());
  }

  Future<(NasEntry, String)> node(String id) async {
    final response = await _response('/api/v1/nodes/$id');
    return (
      NasEntry.fromJson(jsonDecode(await _text(response))),
      response.headers.value('etag')!,
    );
  }

  Future<bool> writable(String id) async {
    final response = await _response(
      '/api/v1/nodes/${Uri.encodeComponent(id)}',
    );
    await response.drain<void>();
    return response.headers.value('X-Node-Writable') == 'true';
  }

  Future<NasEntry?> childNamed(String parent, String name) async {
    String? cursor;
    do {
      final page = await list(parent, false, cursor);
      for (final child in page.items) {
        if (child.name == name) return child;
      }
      cursor = page.cursor;
    } while (cursor != null);
    return null;
  }

  Future<String> ensureDirectory(String parent, String name) async {
    final existing = await childNamed(parent, name);
    if (existing == null) {
      try {
        final response = await _response(
          '/api/v1/nodes/$parent/children',
          method: 'POST',
          body: {'name': name},
        );
        return jsonDecode(await _text(response))['id'] as String;
      } on NasException catch (e) {
        if (e.status != 409) rethrow;
      }
    }
    final child = existing ?? await childNamed(parent, name);
    if (child == null || !child.directory) {
      throw const NasException('同名条目不是目录。', 409);
    }
    return child.id;
  }

  Future<Map<String, dynamic>> beginUpload(
    String target,
    String? name,
    int size,
    String digest,
    String key,
    String? etag,
  ) async {
    final response = await _response(
      '/api/v1/nodes/$target/uploads',
      method: 'POST',
      extraHeaders: {
        'Idempotency-Key': key,
        if (etag != null) 'If-Match': etag,
      },
      body: {
        if (name != null) 'name': name,
        'size_bytes': size,
        'sha256': digest,
      },
    );
    return jsonDecode(await _text(response));
  }

  Future<Map<String, dynamic>> uploadStatus(String id) async =>
      await _json('/uploads/$id');

  Future<int> appendChunk(String id, int offset, List<int> data) async {
    final response = await _response(
      '/api/v1/uploads/$id',
      method: 'PATCH',
      bytes: data,
      extraHeaders: {'Upload-Offset': '$offset'},
      timeout: const Duration(minutes: 2),
    );
    return jsonDecode(await _text(response))['offset'] as int;
  }

  Future<(NasEntry, String)> finishUpload(String id) async {
    final response = await _response(
      '/api/v1/uploads/$id/complete',
      method: 'POST',
      timeout: const Duration(minutes: 15),
    );
    return (
      NasEntry.fromJson(jsonDecode(await _text(response))),
      response.headers.value('etag')!,
    );
  }

  Future<void> abandonUpload(String id) async {
    final response = await _response('/api/v1/uploads/$id', method: 'DELETE');
    await response.drain<void>();
  }

  Future<HttpClientResponse> mediaResponse(
    NasEntry item, {
    bool proxy = false,
    String? range,
    String method = 'GET',
  }) => _response(
    '/api/v1/nodes/${Uri.encodeComponent(item.id)}/${proxy ? 'preview' : 'content'}',
    query: {
      if (item.version case final version?) 'version_id': version,
      if (proxy) 'kind': 'proxy',
    },
    range: range,
    method: method,
  );

  Future<Uint8List> imageBytes(NasEntry item) async {
    const maxBytes = 40 * 1024 * 1024;
    const tooLarge = NasException('图片超过 40 MB，请下载原文件查看。');
    if ((item.bytes ?? 0) > maxBytes) throw tooLarge;
    final response = await mediaResponse(item);
    if (response.contentLength > maxBytes) {
      await response.listen(null).cancel();
      throw tooLarge;
    }
    final data = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(_timeout)) {
      if (data.length + chunk.length > maxBytes) throw tooLarge;
      data.add(chunk);
    }
    return data.takeBytes();
  }

  Future<WebSocket> liveSocket() => WebSocket.connect(
    server
        .replace(
          scheme: server.scheme == 'https' ? 'wss' : 'ws',
          path: '/api/v1/live',
        )
        .toString(),
    headers: _headers(),
    customClient: _http,
  );

  void close() => _http.close(force: true);
}

String showError(Object error) {
  if (error is NasException) return error.message;
  if (error is HandshakeException) return '无法验证 NAS 的 HTTPS 证书。';
  if (error is SocketException ||
      error is TimeoutException ||
      error is HttpException) {
    return '无法访问 NAS，请检查地址和局域网连接。';
  }
  if (error is FileSystemException) return '无法写入文件，请检查保存位置和剩余空间。';
  return 'NAS 返回异常，请重试。';
}
