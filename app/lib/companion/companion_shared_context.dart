// App-level shared context: notification decisions and screen observations
// that every conversation can use (spec §3.3, §4.1). One singleton, owned by
// no session and no visit. The plugin reads it back as context-snapshot.json.
//
// The snapshot file is the only channel between the app and the plugin
// (spec §1.2): the app writes it, the plugin's pre-step reads it.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:path_provider/path_provider.dart';

import 'companion_assistant_settings.dart';
import 'companion_notice_channel.dart';
import 'companion_notice_decision.dart';

/// One notification decision, as it goes into the feed and the snapshot.
/// [text] is the full notification body (the decision's `sourceText`);
/// [summary] is the model's short utterance, only present for say decisions.
class SharedNotice {
  const SharedNotice({
    required this.eventId,
    required this.pkg,
    required this.appName,
    required this.text,
    required this.summary,
    required this.atMs,
    required this.level,
    required this.action,
    required this.personId,
  });

  final String eventId, pkg, appName, text;
  final String? summary;
  final int atMs;
  final CompanionNoticeLevel level;
  final CompanionNoticeAction action;
  final String? personId;

  Map<String, Object?> toJson() => {
    'event_id': eventId,
    'pkg': pkg,
    'app': appName,
    'text': text,
    'at_ms': atMs,
    'level': level.name,
    'action': action.name,
    if (personId != null) 'person_id': personId,
  };
}

/// One screen observation. Only text is kept, never screenshot pixels.
/// [scene]/[mood]/[salience] are filled in after classification; until then
/// they are null, which also means "no visit alive to classify".
class SharedScreen {
  const SharedScreen({
    required this.text,
    required this.app,
    required this.windowTitle,
    required this.captureMethod,
    required this.observedAtMs,
    this.scene,
    this.mood,
    this.salience,
  });

  final String text, app;
  final String? windowTitle;
  final String captureMethod;
  final int observedAtMs;
  final String? scene, mood;
  final double? salience;

  SharedScreen withReading({required String scene, required String mood, required double salience}) => SharedScreen(
    text: text,
    app: app,
    windowTitle: windowTitle,
    captureMethod: captureMethod,
    observedAtMs: observedAtMs,
    scene: scene,
    mood: mood,
    salience: salience,
  );

  Map<String, Object?> toJson() => {
    'text': text,
    'app': app,
    'scene': scene,
    'mood': mood,
    'salience': salience,
    'observed_at_ms': observedAtMs,
    'capture_method': captureMethod,
  };
}

/// Stable dedup id for a screen observation: SHA-256 of the kind plus the
/// normalized first 200 runes of the text. This is a plain digest, not the
/// triage rate's keyed HMAC, on purpose: screen memory must be writable even
/// when the triage (and its rate DB) is stopped, and the id only has to be
/// stable per device. The 64-hex shape satisfies `_noticeIdentity`.
String screenEventId(String pkg, String text) {
  final normalized = text.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '');
  final head = String.fromCharCodes(normalized.runes.take(200));
  return sha256.convert(utf8.encode(jsonEncode(['screen/$pkg', head]))).toString();
}

/// Bigram Jaccard similarity between two screen texts, 0.0–1.0. The host
/// uses it to skip near-duplicate screen memories: scrolling a chat or one
/// new message must not mint a new memory row. Normalization matches
/// [screenEventId] (trim, lowercase, whitespace stripped), so the two gates
/// agree on what "the same text" means.
double screenTextSimilarity(String a, String b) {
  String normalize(String s) => s.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '');
  final na = normalize(a);
  final nb = normalize(b);
  if (na.isEmpty || nb.isEmpty) return na.isEmpty && nb.isEmpty ? 1.0 : 0.0;
  final ra = na.runes.toList();
  final rb = nb.runes.toList();
  if (ra.length < 2 || rb.length < 2) return na == nb ? 1.0 : 0.0;
  Set<int> bigrams(List<int> runes) {
    final out = <int>{};
    for (var i = 0; i + 1 < runes.length; i++) {
      out.add(runes[i] * 0x110000 + runes[i + 1]);
    }
    return out;
  }

  final sa = bigrams(ra);
  final sb = bigrams(rb);
  var shared = 0;
  for (final gram in sa) {
    if (sb.contains(gram)) shared++;
  }
  return shared / (sa.length + sb.length - shared);
}

/// One-line title for a stored screen text: the first non-empty line, cut
/// at the last sentence break inside the limit when there is one, else
/// truncated. A bare app name on the first line is joined with the next
/// line. Screen text is an accessibility dump, so the first line is usually
/// the app's own header or the first message. Derived at display time on
/// purpose: the full text stays the stored record, no migration needed.
String screenTitle(String text, {int maxRunes = 40}) {
  String? first;
  String? second;
  for (final rawLine in text.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    if (first == null) {
      first = line;
    } else {
      second = line;
      break;
    }
  }
  if (first == null) return '';
  var line = first;
  if (line.runes.length < 4 && second != null) line = '$line $second';
  if (line.runes.length <= maxRunes) return line;
  final runes = line.runes.toList();
  var cut = -1;
  for (var i = 0; i < maxRunes && i < runes.length; i++) {
    if ('。！？；，、,;!?'.contains(String.fromCharCode(runes[i]))) cut = i + 1;
  }
  // Cut at a sentence break needs no ellipsis; a hard cut does.
  if (cut > 0) return String.fromCharCodes(runes.take(cut));
  return '${String.fromCharCodes(runes.take(maxRunes))}…';
}

/// Display names for screen packages. Storage keeps the package name; only
/// the list shows the Chinese name. Unknown packages fall back to the
/// package name itself.
const Map<String, String> screenAppDisplayNames = {
  'com.tencent.mm': '微信',
  'com.tencent.mobileqq': 'QQ',
  'com.facebook.aura': 'Muse',
  'com.ss.android.ugc.aweme': '抖音',
  'com.xingin.xhs': '小红书',
  'com.smile.gifmaker': '快手',
  'com.sina.weibo': '微博',
  'tv.danmaku.bili': '哔哩哔哩',
  'com.zhihu.android': '知乎',
  'com.eg.android.AlipayGphone': '支付宝',
  'com.taobao.taobao': '淘宝',
  'com.jingdong.app.mall': '京东',
  'com.android.chrome': 'Chrome',
  'com.android.settings': '设置',
  'com.android.systemui': '系统界面',
  'com.miui.home': '小米桌面',
  'io.github.ccch1mneyyy.dsh_app': 'DSH Go',
  'io.github.ccch1mneyyy.dsh_app.test': 'DSH Go 测试',
};

String screenAppDisplayName(String packageName) => screenAppDisplayNames[packageName] ?? packageName;

/// Chinese label for a screen classification scene. Unknown scenes fall
/// back to the raw scene string.
String screenSceneLabel(String scene) => const {
  'chat': '聊天',
  'chatting': '聊天',
  'video': '看视频',
  'reading': '阅读',
  'gaming': '游戏',
  'idle': '闲置',
  'other': '其他',
  'shopping': '购物',
  'music': '听歌',
  'browsing': '浏览',
  'working': '工作',
  'social': '社交',
  'news': '看新闻',
}[scene] ?? scene;

/// One-line snapshot summary for the test log: how many notices (which
/// apps), which screen entry, and the byte size. Pure, so the log line can
/// be unit-tested; the host dedups on this text (identical summaries are
/// not logged twice).
String snapshotLogSummary({
  required List<SharedNotice> notices,
  required SharedScreen? screen,
  required int bytes,
}) {
  final apps = <String>{for (final n in notices) screenAppDisplayName(n.appName)};
  final noticePart = notices.isEmpty ? '无通知' : '${notices.length} 条通知（${apps.join('、')}）';
  final screenPart = screen == null
      ? '无屏幕'
      : '${screenAppDisplayName(screen.app)}${screen.scene == null ? '' : '（${screenSceneLabel(screen.scene!)}）'}';
  return '快照已写：$noticePart · 屏幕：$screenPart · $bytes 字节';
}

String _truncateRunes(String text, int maxRunes) {
  if (text.runes.length <= maxRunes) return text;
  return '${String.fromCharCodes(text.runes.take(maxRunes))}…';
}

/// The single shared feed. The host and the screen observer both write to it;
/// the host flushes it to `context-snapshot.json` (debounced).
class SharedContextFeed {
  SharedContextFeed._();

  static final SharedContextFeed instance = SharedContextFeed._();

  static const String snapshotName = 'context-snapshot.json';
  static const int maxNotices = 8;
  static const int maxScreenHistory = 20;
  static const int noticeMaxRunes = 2000;
  static const int screenMaxRunes = 4000;
  static const int noticeMaxAgeMs = 86400000;
  static const int screenMaxAgeMs = 1800000;
  static const int snapshotMaxBytes = 16384;

  final List<SharedNotice> _notices = [];
  final List<SharedScreen> _screenHistory = [];
  SharedScreen? _screen;
  int _revision = 0;
  final _revisions = StreamController<int>.broadcast();

  int get revision => _revision;

  /// Emits the new revision on every mutation. The host subscribes and
  /// debounces snapshot writes off this.
  Stream<int> get revisions => _revisions.stream;

  List<SharedNotice> get notices => List.unmodifiable(_notices);

  SharedScreen? get screen => _screen;

  List<SharedScreen> get screenHistory => List.unmodifiable(_screenHistory);

  void _bump() {
    _revision++;
    _revisions.add(_revision);
  }

  void _prune(int nowMs) {
    _notices.removeWhere((n) => nowMs - n.atMs >= noticeMaxAgeMs);
    _screenHistory.removeWhere((s) => nowMs - s.observedAtMs >= screenMaxAgeMs);
  }

  /// Adds a judged notification. Same eventId twice is one entry; over the
  /// cap the oldest goes. Seeing a notice in one conversation never removes
  /// it for the others — entries only age out.
  void recordNotice(SharedNotice notice) {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _prune(nowMs);
    if (_notices.any((n) => n.eventId == notice.eventId)) return;
    _notices.add(notice);
    _notices.sort((a, b) => a.atMs.compareTo(b.atMs));
    while (_notices.length > maxNotices) {
      _notices.removeAt(0);
    }
    _bump();
  }

  /// Records a sampled screen's text. No model call, no token cost — just the
  /// text that was already sampled. Gated by the screen-context toggle; off
  /// means nothing is recorded. Also appends to the bounded history used for
  /// the memory-write throttle.
  void recordScreen({
    required String text,
    required String app,
    required String? windowTitle,
    required String captureMethod,
    required int observedAtMs,
  }) {
    if (!PersonalAssistantSettings.instance.screenContext) return;
    if (text.trim().isEmpty) return;
    final entry = SharedScreen(
      text: text,
      app: app,
      windowTitle: windowTitle,
      captureMethod: captureMethod,
      observedAtMs: observedAtMs,
    );
    _screen = entry;
    _screenHistory.add(entry);
    while (_screenHistory.length > maxScreenHistory) {
      _screenHistory.removeAt(0);
    }
    _bump();
  }

  /// Fills the classification reading into the latest screen entry. Called
  /// by the observer after `classifyScreen`; never before it. Without a live
  /// visit there is no classification and the entry keeps nulls.
  void updateScreenReading({required String scene, required String mood, required double salience}) {
    final current = _screen;
    if (current == null) return;
    _screen = current.withReading(scene: scene, mood: mood, salience: salience);
    final index = _screenHistory.lastIndexWhere((s) => s.observedAtMs == current.observedAtMs && s.app == current.app);
    if (index >= 0) _screenHistory[index] = _screen!;
    _bump();
  }

  /// The snapshot document (spec §3.3.2). Fresh entries only, truncated,
  /// capped at 16 KB: when over, the oldest notices drop first.
  Map<String, Object?> snapshotJson({required int nowMs}) {
    _prune(nowMs);
    final notices = <Map<String, Object?>>[];
    for (final n in _notices) {
      if (nowMs - n.atMs >= noticeMaxAgeMs) continue;
      notices.add({...n.toJson(), 'text': _truncateRunes(n.text, noticeMaxRunes)});
    }
    Map<String, Object?>? screen;
    final s = _screen;
    if (s != null && nowMs - s.observedAtMs < screenMaxAgeMs) {
      screen = {...s.toJson(), 'text': _truncateRunes(s.text, screenMaxRunes)};
    }
    var doc = <String, Object?>{'version': 1, 'generated_at_ms': nowMs, 'notices': notices, if (screen != null) 'screen': screen};
    while (utf8.encode(jsonEncode(doc)).length > snapshotMaxBytes && notices.isNotEmpty) {
      notices.removeAt(0);
      doc = <String, Object?>{'version': 1, 'generated_at_ms': nowMs, 'notices': notices, if (screen != null) 'screen': screen};
    }
    return doc;
  }
}

/// host 侧 rootfs：<filesDir>/runtime/rootfs（RuntimeInstaller.kt 37-38 行）。
Future<String> guestRootHostPath() async {
  // path_provider 在 Android 上：getApplicationSupportDirectory() 就是 filesDir 本身
  //（自 2.0.13 起由 getFilesDir 提供，没有 /flutter 这一级），直接用，不取 parent。
  // 取完校验一次 rootfs 目录确实存在，不存在就报错走 fail-open。
  final support = await getApplicationSupportDirectory();
  final rootfs = Directory('${support.path}/runtime/rootfs');
  if (!await rootfs.exists()) throw StateError('runtime rootfs not installed');
  return await rootfs.resolveSymbolicLinks(); // 归一 /data/data 与 /data/user/0
}

/// guest 路径换算成 App 进程能直接写的 host 绝对路径。返回 null 表示这个 cwd 写不了（跳过）。
String? guestToHostPath(String guestCwd, String rootfsHost) {
  final cwd = guestCwd.trim();
  if (cwd.isEmpty || !cwd.startsWith('/')) return null;
  if (cwd.contains('\x00') || cwd.split('/').contains('..')) return null; // 拒绝穿越
  if (cwd == '/sdcard' || cwd.startsWith('/sdcard/')) {
    return '/storage/emulated/0${cwd.substring('/sdcard'.length)}'; // 绑定挂载，见替代文档 §3
  }
  if (cwd == '/storage' || cwd.startsWith('/storage/')) {
    return cwd; // 同路径绑定，host 与 guest 同路径
  }
  return '$rootfsHost$cwd'; // 主路线：guest /X = host <rootfs>/X
}

/// Writes a snapshot document into one session's workspace per distinct cwd,
/// with dart:io directly on the host path (alternative doc §4.3).
///
/// Replaces the old `uploadWorkspaceFile` path: on the phone's local
/// connection the carrier never implements `WorkspaceUploadCarrier`, so every
/// upload threw WORKSPACE_UPLOAD_UNSUPPORTED and nothing was written. The
/// engine guest root is the app's own `<filesDir>/runtime/rootfs`, so a guest
/// cwd maps to a host path by plain string join; the app and the engine share
/// one UID, and the file is the same inode on both sides.
///
/// Fail-open everywhere: a failure to resolve rootfs, list sessions, or write
/// one workspace is recorded in `errors` and skipped — never thrown, never
/// retried, never blocks triage or screen sampling.
class SnapshotWriter {
  const SnapshotWriter();

  /// Cached host rootfs, resolved once per process (it only changes on
  /// reinstall). Only a successful resolution is cached; a failure retries
  /// on the next flush.
  static String? _cachedRootfsHost;

  /// Writes [snapshot] as `context-snapshot.json` into every distinct
  /// session cwd. Returns how many workspaces were written and the
  /// per-workspace errors; never throws.
  Future<({int written, List<String> errors})> write(DshClient client, Map<String, Object?> snapshot) async {
    final String rootfsHost;
    try {
      rootfsHost = _cachedRootfsHost ??= await guestRootHostPath();
    } on Object catch (e) {
      return (written: 0, errors: ['rootfs: $e']);
    }
    final bytes = utf8.encode(jsonEncode(snapshot));
    final List<SessionSummary> sessions;
    try {
      sessions = await client.listSessions();
    } on Object catch (e) {
      return (written: 0, errors: ['listSessions: $e']);
    }
    final cwds = <String>{
      for (final s in sessions)
        if (s.cwd != null && s.cwd!.isNotEmpty) s.cwd!,
    };
    var written = 0;
    final errors = <String>[];
    for (final cwd in cwds) {
      final hostDir = guestToHostPath(cwd, rootfsHost);
      if (hostDir == null) continue;
      try {
        final dir = Directory(hostDir);
        if (!await dir.exists()) continue; // 目录不存在说明这个工作区在 host 侧还没建出来，跳过，不替它建目录
        final target = File('$hostDir/${SharedContextFeed.snapshotName}');
        final tmp = File('$hostDir/.context-snapshot.json.tmp');
        await tmp.writeAsBytes(bytes, flush: true);
        await tmp.rename(target.path); // 同目录 rename，原子替换
        written++;
      } on Object catch (e) {
        errors.add('$cwd: $e');
      }
    }
    return (written: written, errors: errors);
  }
}
