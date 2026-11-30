import 'dart:convert';
import 'dart:io' show HttpClient, HttpHeaders;
import '../http_util.dart';
import '../../models/parsed_media.dart';
import '../parser_service.dart';

/// 微博解析器 v11（2026-11-30 实测重写）
///
/// ── 实测结论（本机 node 直连真实帖子，样本 4 帖 15 图）──────────────
/// 1. 图片档位真相（https://wx{1-3}.sinaimg.cn/<前缀>/<pid>.jpg 矩阵）：
///      large / original   4800x3200  6.5MB  → 有「微博 logo + @昵称」烧录水印
///      woriginal          4800x3200  1.8MB  → 有（与 large 像素级一致）
///      mw2000 / mw1024 / mw690 / orj1080(1620x1080) → 有
///      oslarge / osj1080  长边 690          → 干净，无任何水印
///      osoriginal / osmw2000 / osj2000 / orj2000 → 302 到占位 GIF（不存在）
///    ⇒ 微博"无水印"只存在于 os 旁路管线，平台硬上限 690px；
///      想要原分辨率，文件本身必然带水印，只能像素修补。
///    v10 把 large 排在候选链第一位 ⇒ 100% 下载带水印原图，
///    成败全押 native 修补 ⇒ 用户感知"去水印做不好"。
///
/// 2. 视频档位真相（免登录 m.weibo.cn/statuses/show）：
///      page_info.media_info.stream_url / stream_url_hd → template=852x480
///      page_info.urls.mp4_720p_mp4                    → template=1280x720
///      1080p 只在登录态 PC ajax 的 playback_list 里
///    v10 按固定键序取流（stream_url_hd 排在 urls.mp4_720p_mp4 之前）
///    ⇒ 永远下 480p。v11 按 URL 里 template=WxH 的真实像素面积排序。
///    直链实测：裸请求 403；带 Referer weibo.com / m.weibo.cn → 206。
///
/// 3. 实况图：pic.videoSrc = video.weibo.com/media/play?livephoto=<urlencoded .mov>
///    解包出的 .mov 裸请求 403；必须请求包装地址 → 302 签名直链 → 206。
///
/// 4. 转发帖媒体全在 retweeted_status 里，v10 完全没读 ⇒ 转发帖解析为空。
/// 5. 免登录 feed/container 接口已全面风控（ok:-100 跳登录页），
///    只有单帖 statuses/show 稳定 ⇒ 不要拿 feed 当数据源。
///
/// ── 取图策略 ──────────────────────────────────────────────────────
/// 默认：[WeiboSettings.hdOriginal] = false → os 干净档优先，
///       保存即无水印（零算法风险）；os 档缺失（302 占位）自动回落 large。
/// 打开 hdOriginal：large 原分辨率优先（画质最大，文件必带水印，靠 native 修补）。
class WeiboParser extends MediaParser {
  /// iPhone iOS 16.6 Safari UA（m.weibo.cn 只认移动端 UA）
  static const _ua =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) '
      'Version/16.6 Mobile/15E148 Safari/604.1';

  /// PC Chrome UA（weibo.com/ajax 用）
  static const _pcUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36';

  /// 无水印旁路管线（实测可用，长边 690）
  static const _cleanPrefixes = <String>['oslarge', 'osj1080'];

  /// 带烧录水印的高清档（large == original，最大）
  static const _hdPrefixes = <String>['large', 'original', 'mw2000'];

  @override
  Future<ParseResult> parse(String url) async {
    final id = await _resolveStatusId(url);
    if (id == null) {
      throw ParseException(
          '微博链接里没解析到帖子 ID。支持 weibo.com/{uid}/{bid}、'
          'm.weibo.cn/detail/{数字ID}、m.weibo.cn/status/{id}、t.cn 短链');
    }

    final data = await _fetchShow(id);

    final items = <ParsedMediaItem>[];
    final seen = <String>{};
    var cleanOnly = true;

    void addMedia(Map post) {
      final pics = post['pics'];
      final picList = <Map>[];
      if (pics is List) {
        for (final p in pics) {
          if (p is Map) picList.add(p);
        }
      }
      // pics 缺失时用 pic_ids 兜底（无实况/尺寸信息）
      if (picList.isEmpty && post['pic_ids'] is List) {
        for (final pid in post['pic_ids'] as List) {
          if (pid is String && pid.isNotEmpty) {
            picList.add(<String, dynamic>{
              'pid': pid,
              'url': 'https://wx1.sinaimg.cn/large/$pid.jpg',
            });
          }
        }
      }

      for (final pic in picList) {
        final largeMap = pic['large'];
        String? base;
        if (largeMap is Map && largeMap['url'] is String) {
          base = largeMap['url'] as String;
        } else if (pic['original'] is Map &&
            (pic['original'] as Map)['url'] is String) {
          base = (pic['original'] as Map)['url'] as String;
        } else if (pic['url'] is String) {
          base = pic['url'] as String;
        }
        if (base == null || base.isEmpty) continue;

        final pidRaw = pic['pid'];
        final pid = (pidRaw is String && pidRaw.isNotEmpty)
            ? pidRaw
            : _pidOf(base);
        if (pid == null || pid.isEmpty) continue;
        final ext = _extOf(base);

        final chain = _imageChain(pid, ext, base);
        // 只有主源真的落在 os* 干净档上，才能宣称"无水印原文件"
        if (!_isCleanUrl(chain.primary)) cleanOnly = false;
        if (!seen.add(chain.primary)) continue;

        final liveSrc = pic['videoSrc'] as String?;
        final isLive =
            pic['type'] == 'livephoto' && liveSrc != null && liveSrc.isNotEmpty;

        items.add(ParsedMediaItem(
          kind: isLive ? MediaKind.livePhoto : MediaKind.image,
          url: chain.primary,
          fallbackUrls: chain.fallbacks,
          companionUrl: isLive ? liveSrc : null,
          companionFallbackUrls:
              liveSrc == null ? const [] : _liveFallbacks(liveSrc),
          width: _geoOf(pic, 'width'),
          height: _geoOf(pic, 'height'),
          ext: ext,
        ));
      }
    }

    addMedia(data);
    // 转发帖：原帖媒体在 retweeted_status 里
    final rt = data['retweeted_status'];
    if (rt is Map) addMedia(rt.cast<String, dynamic>());

    // ── 视频：按真实像素面积降序 ──
    final videos = <String>[];
    final videoScore = <String, int>{};
    final m3u8 = <String>[];

    void addVideo(Object? raw, int rank) {
      if (raw is! String || raw.isEmpty) return;
      var u = raw.trim();
      if (u.startsWith('http://')) u = 'https://${u.substring(7)}';
      if (u.contains('.m3u8')) {
        if (!m3u8.contains(u)) m3u8.add(u);
        return;
      }
      if (videoScore.containsKey(u)) return;
      videos.add(u);
      videoScore[u] = _pxOf(u) * 100 + rank;
    }

    void scanVideo(Map post) {
      final pi = post['page_info'];
      if (pi is! Map) return;
      final media = pi['media_info'];
      if (media is Map) {
        addVideo(media['mp4_1080p_mp4'], 90);
        addVideo(media['mp4_720p_mp4'], 80);
        addVideo(media['mp4_hd_mp4'], 60);
        addVideo(media['stream_url_hd'], 55);
        addVideo(media['mp4_ld_mp4'], 40);
        addVideo(media['stream_url'], 30);
      }
      final urls = pi['urls'];
      if (urls is Map) {
        addVideo(urls['mp4_1080p_mp4'], 90);
        addVideo(urls['mp4_720p_mp4'], 80);
        addVideo(urls['mp4_hd_mp4'], 60);
        addVideo(urls['mp4_ld_mp4'], 40);
      }
      final pl = pi['playback_list'];
      if (pl is List) {
        for (final e in pl) {
          if (e is Map && e['play_info'] is Map) {
            addVideo((e['play_info'] as Map)['url'], 70);
          }
        }
      }
    }

    scanVideo(data);
    if (rt is Map) scanVideo(rt.cast<String, dynamic>());

    videos.sort((a, b) => (videoScore[b] ?? 0).compareTo(videoScore[a] ?? 0));
    final ordered = <String>[...videos, ...m3u8];

    if (ordered.isNotEmpty && items.isEmpty) {
      final pi = (data['page_info'] ??
          (rt is Map ? (rt as Map)['page_info'] : null)) as Map?;
      final best = videos.isNotEmpty ? videos.first : ordered.first;
      final dims = _dimsOf(best);
      items.add(ParsedMediaItem(
        kind: MediaKind.video,
        url: best,
        fallbackUrls: ordered.where((u) => u != best).toList(),
        coverUrl: _coverOf(pi),
        width: dims.$1,
        height: dims.$2,
        ext: 'mp4',
      ));
    }

    if (items.isEmpty) {
      throw ParseException('这条微博没有可下载的图片或视频（纯文字 / 已删除 / 权限可见）');
    }

    final text = _stripHtml('${data['text'] ?? ''}');
    final user = data['user'];
    final author = (user is Map ? '${user['screen_name'] ?? ''}' : '');
    final avatar = (user is Map ? '${user['profile_image_url'] ?? ''}' : '');

    return ParseResult(
      platform: ParsePlatform.weibo,
      sourceUrl: url,
      title: text,
      author: author,
      avatarUrl: avatar.isEmpty ? null : avatar,
      items: items,
      parsedAt: DateTime.now(),
      notice: cleanOnly
          ? '已取微博无水印原文件（os 旁路管线，长边 690px 为平台上限）'
          : '部分图片没有无水印档，已回退 large 原图（带水印，交给本地去水印）',
      complete: true,
    );
  }

  // ─────────────────────── 帖子 ID ───────────────────────

  Future<String?> _resolveStatusId(String rawUrl) async {
    final uri = Uri.tryParse(rawUrl);
    final host = (uri?.host ?? '').toLowerCase();
    // t.cn 短链 / weibo.cn 老域名 / 国际版：必须跟随 302 才能拿到帖子地址。
    // 实测 t.cn/A6xyzABC 的字面末段长得像 bid（6~16 位字母数字），
    // 直接拿它去 show 接口只会拿到 ok:0，所以先跟重定向。
    final isShort = host == 't.cn' ||
        host.endsWith('.t.cn') ||
        host == 'weibo.cn' ||
        host.contains('weibointl');
    if (!isShort) {
      final direct = _extractId(rawUrl);
      if (direct != null) return direct;
    }
    try {
      final (finalUrl, body) = await HttpUtil.getWithRedirects(rawUrl, ua: _ua);
      final fromUrl = _extractId(finalUrl);
      if (fromUrl != null) return fromUrl;
      final m = RegExp(r'(?:status|detail|weibo\.com/\d+)/([0-9A-Za-z]{6,22})')
          .firstMatch(body);
      if (m != null) return m.group(1);
    } catch (_) {}
    // 字面量兜底（部分短链本身就是 m.weibo.cn/xxxx 形态）
    return _extractId(rawUrl);
  }

  String? _extractId(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return null;

    for (final k in const ['id', 'mid']) {
      final v = uri.queryParametersAll[k];
      if (v != null && v.isNotEmpty && _looksLikeId(v.first)) return v.first;
    }

    final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    for (var i = 0; i + 1 < segs.length; i++) {
      if (segs[i] == 'status' || segs[i] == 'detail') {
        final v = segs[i + 1].split('.').first;
        if (_looksLikeId(v)) return v;
      }
    }
    if (segs.isEmpty) return null;
    final last = segs.last.split('.').first;
    return _looksLikeId(last) ? last : null;
  }

  /// 纯数字 mid（15~22 位）或 base62 bid（6~16 位且含字母）
  static bool _looksLikeId(String s) {
    if (RegExp(r'^\d{15,22}$').hasMatch(s)) return true;
    if (!RegExp(r'^[0-9A-Za-z]{6,16}$').hasMatch(s)) return false;
    return !RegExp(r'^\d+$').hasMatch(s);
  }

  // ─────────────────────── 图片候选链 ───────────────────────

  static _ImageChain _imageChain(String pid, String ext, String rawUrl) {
    const host = 'https://wx1.sinaimg.cn';
    final isAnim = ext == 'gif' || ext == 'webp';
    final clean = <String>[
      if (!isAnim)
        for (final pre in _cleanPrefixes) '$host/$pre/$pid.$ext',
    ];
    final hd = <String>[
      for (final pre in _hdPrefixes) '$host/$pre/$pid.$ext',
      rawUrl,
    ];

    final first = WeiboSettings.hdOriginal ? hd : clean;
    final second = WeiboSettings.hdOriginal ? clean : hd;
    final uniq = <String>[];
    for (final u in <String>[...first, ...second]) {
      if (!uniq.contains(u)) uniq.add(u);
    }
    if (uniq.isEmpty) uniq.add(rawUrl);
    return _ImageChain(primary: uniq.first, fallbacks: uniq.sublist(1));
  }

  /// 是否落在 os* 无水印旁路管线（oslarge / osj1080）
  static bool _isCleanUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.pathSegments.isEmpty) return false;
    final tier = uri.pathSegments.first;
    return tier == 'oslarge' || tier == 'osj1080';
  }

  static String? _pidOf(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.pathSegments.length < 2) return null;
    final f = uri.pathSegments.last;
    final dot = f.lastIndexOf('.');
    return dot > 0 ? f.substring(0, dot) : f;
  }

  static String _extOf(String url) {
    final m = RegExp(r'\.([0-9a-zA-Z]{2,4})(?:\?|#|$)').firstMatch(url);
    final e = (m?.group(1) ?? 'jpg').toLowerCase();
    return e == 'jpeg' ? 'jpg' : e;
  }

  static int? _geoOf(Map pic, String key) {
    final largeMap = pic['large'];
    if (largeMap is Map) {
      final geo = largeMap['geo'];
      if (geo is Map && geo[key] != null) return _intOf(geo[key]);
    }
    final geo2 = pic['geo'];
    if (geo2 is Map && geo2[key] != null) return _intOf(geo2[key]);
    return null;
  }

  // ─────────────────────── 视频工具 ───────────────────────

  static String? _queryOf(String url, String key) {
    final uri = Uri.tryParse(url);
    return uri?.queryParameters[key];
  }

  /// template=1280x720.25.0 → (1280, 720)
  static (int?, int?) _dimsOf(String url) {
    final t = _queryOf(url, 'template');
    if (t == null) return (null, null);
    final parts = t.split('x');
    if (parts.length < 2) return (null, null);
    final w = int.tryParse(parts[0].trim());
    final h = int.tryParse(parts[1].split('.').first.trim());
    return (w, h);
  }

  /// template=1280x720 → 像素面积；label=mp4_1080p → 估算
  static int _pxOf(String url) {
    final dims = _dimsOf(url);
    if (dims.$1 != null && dims.$2 != null && dims.$1! > 0 && dims.$2! > 0) {
      return dims.$1! * dims.$2!;
    }
    final l = RegExp(r'label=(?:mp4_)?(\d+)p').firstMatch(url);
    if (l != null) {
      final h = int.tryParse(l.group(1)!) ?? 0;
      if (h > 0) return h * (h * 16 ~/ 9);
    }
    if (url.contains('mp4_hd')) return 854 * 480;
    if (url.contains('mp4_ld')) return 640 * 360;
    return 0;
  }

  static String? _coverOf(Map? pageInfo) {
    final pic = pageInfo?['page_pic'];
    if (pic is Map && pic['url'] is String) return pic['url'] as String;
    if (pic is String) return pic;
    return null;
  }

  /// videoSrc 是包装地址，302 到签名直链；解包直链单裸请求 403，仅兜底
  static List<String> _liveFallbacks(String videoSrc) {
    final m = RegExp(r'[?&]livephoto=([^&]+)').firstMatch(videoSrc);
    if (m == null) return const [];
    try {
      final direct = Uri.decodeComponent(m.group(1)!);
      return direct == videoSrc ? const [] : <String>[direct];
    } catch (_) {
      return const [];
    }
  }

  // ─────────────────────── m.weibo.cn show ───────────────────────

  Future<Map<String, dynamic>> _fetchShow(String id) async {
    Object? lastErr;
    final attempts = <List<Object>>[
      <Object>[_ua, false],
      <Object>[_ua, true],
      <Object>[HttpUtil.androidUa, true],
    ];
    for (final attempt in attempts) {
      final ua = attempt[0] as String;
      final useGuest = attempt[1] as bool;
      try {
        final cookies = useGuest ? await _guestCookies(ua) : null;
        final res = await HttpUtil.getJson(
          'https://m.weibo.cn/statuses/show?id=$id',
          headers: <String, String>{
            'Referer': 'https://m.weibo.cn/',
            'X-Requested-With': 'XMLHttpRequest',
            'MWeibo-Pwa': '1',
            if (cookies != null)
              'Cookie':
                  cookies.entries.map((e) => '${e.key}=${e.value}').join('; '),
          },
          ua: ua,
        );
        final ok = res['ok'];
        if (ok == 1 && res['data'] is Map) {
          return (res['data'] as Map).cast<String, dynamic>();
        }
        if (ok == -100) {
          throw ParseException('微博要求登录才能查看这条内容（接口返回登录页）');
        }
        lastErr = 'ok=$ok msg=${res['msg'] ?? ''}';
      } on ParseException {
        rethrow;
      } catch (e) {
        lastErr = e;
      }
      if (useGuest) {
        await Future<void>.delayed(const Duration(milliseconds: 600));
      }
    }

    // 兜底：PC ajax（访客态多为 ok:-100，只有真拿到完整数据才用）
    try {
      final pc = await HttpUtil.getJson(
        'https://weibo.com/ajax/statuses/show?id=$id',
        headers: const <String, String>{
          'Referer': 'https://weibo.com/',
          'Accept': 'application/json, text/plain, */*',
          'X-Requested-With': 'XMLHttpRequest',
        },
        ua: _pcUa,
      );
      if (pc['ok'] == 1 && pc['id'] != null) {
        return <String, dynamic>{
          'id': pc['id'],
          'text': pc['text_raw'] ?? pc['text'],
          'user': pc['user'],
          'pics': pc['pics'],
          'pic_ids': pc['pic_ids'],
          'page_info': pc['page_info'],
          'retweeted_status': pc['retweeted_status'],
        };
      }
    } catch (_) {}

    throw ParseException('微博接口没返回内容（$lastErr），可能触发风控，稍后重试');
  }

  // ─────────────────────── 访客 Cookie（可选增强）───────────────────────

  Future<Map<String, String>?> _guestCookies(String ua) async {
    final client = HttpClient();
    client.userAgent = ua;
    try {
      final fp = jsonEncode(<String, String>{
        'os': '1',
        'browser': 'Chrome126,0,0,0',
        'fonts': 'undefined',
        'screenInfo': '1920*1080*24',
        'plugins': '',
      });
      final req1 = await client.postUrl(
          Uri.parse('https://passport.weibo.com/visitor/genvisitor'));
      req1.headers.set(
          HttpHeaders.contentTypeHeader, 'application/x-www-form-urlencoded');
      req1.write('cb=gen_callback&fp=${Uri.encodeComponent(fp)}');
      final resp1 = await req1.close().timeout(const Duration(seconds: 8));
      if (resp1.statusCode != 200) return null;
      final txt1 = await resp1.transform(utf8.decoder).join();

      final i = txt1.indexOf('(');
      final j = txt1.lastIndexOf(')');
      if (i < 0 || j <= i) return null;
      final data1 = (jsonDecode(txt1.substring(i + 1, j)) as Map)['data'];
      if (data1 is! Map || data1['tid'] == null) return null;
      final tid = data1['tid'] as String;
      final w = data1['new_tid'] == true ? 3 : 2;
      final c = data1['confidence'] is int ? data1['confidence'] as int : 100;

      final req2 = await client.getUrl(Uri.parse(
          'https://passport.weibo.com/visitor/visitor'
          '?a=incarnate&t=$tid&w=$w&c=${c.toString().padLeft(3, '0')}&gc='
          '&cb=cross_domain&from=weibo'
          '&_rand=${DateTime.now().millisecondsSinceEpoch}'));
      final resp2 = await req2.close().timeout(const Duration(seconds: 8));

      final cookies = <String, String>{};
      for (final value in resp2.headers['set-cookie'] ?? const <String>[]) {
        final pair = value.split(';').first;
        final eq = pair.indexOf('=');
        if (eq > 0) {
          cookies[pair.substring(0, eq).trim()] = pair.substring(eq + 1).trim();
        }
      }
      return cookies.containsKey('SUB') ? cookies : null;
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }

  // ─────────────────────── 工具 ───────────────────────

  static int? _intOf(Object? v) =>
      v is num ? v.toInt() : int.tryParse('${v ?? ''}');

  static String _stripHtml(String s) => s
      .replaceAll(RegExp(r'<br\s*/?>'), '\n')
      .replaceAll(RegExp(r'<[^>]+>'), '')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .trim();
}

class _ImageChain {
  final String primary;
  final List<String> fallbacks;
  const _ImageChain({required this.primary, required this.fallbacks});
}

/// 微博取图策略开关
///
/// false（默认）= os 无水印档优先，保存即无水印，零算法风险；
/// true          = large 原分辨率优先（画质最大，文件带烧录水印，
///                 依赖 native 去水印；修补失败会得到带水印原图）。
class WeiboSettings {
  static bool hdOriginal = false;
}
