import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../common.dart';
import '../models/file_model.dart';
import '../models/platform_model.dart';

/// v16: 文件列表缩略图
///
/// - 本地文件：直接读图（Image.file，带 cacheWidth 降采样，不占内存）
/// - 远程文件：静默借道文件传输下载到 app 缓存目录再显示。
///   关键点：actId 不登记进 jobTable，所以列表上看不到进度条，也不会打扰用户。
class FileThumbnail extends StatefulWidget {
  const FileThumbnail({
    super.key,
    required this.entry,
    required this.isLocal,
    required this.sessionId,
    this.size = 40,
  });

  final Entry entry;
  final bool isLocal;
  final SessionID sessionId;
  final double size;

  @override
  State<FileThumbnail> createState() => _FileThumbnailState();
}

class _FileThumbnailState extends State<FileThumbnail> {
  // 超过 32MB 的图不拉缩略图，避免为了一个小图标搬一整张大图
  static const _maxBytes = 32 * 1024 * 1024;
  // 远程缩略图并发上限，防止滚动列表时把带宽吃光
  static const _maxConcurrent = 4;
  static int _active = 0;
  static final _waiters = <Completer<void>>[];
  // 同一个文件只下载一次（列表重建/滚动时常见重复请求）
  static final _inflight = <String>{};

  String? _imagePath;
  bool _started = false;

  bool get _isImage => isImageFileName(widget.entry.name);

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant FileThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entry.path != widget.entry.path ||
        oldWidget.entry.size != widget.entry.size ||
        oldWidget.entry.modifiedTime != widget.entry.modifiedTime) {
      _imagePath = null;
      _started = false;
      _load();
    }
  }

  Future<void> _load() async {
    if (_started || !_isImage || !widget.entry.isFile) return;
    if (widget.entry.size > _maxBytes) return;
    _started = true;
    if (widget.isLocal) {
      final p = widget.entry.path;
      if (p.isNotEmpty && await File(p).exists()) {
        if (mounted) setState(() => _imagePath = p);
      }
      return;
    }
    await _acquire();
    try {
      final cached = await _cachedPath();
      if (cached != null) {
        if (mounted) setState(() => _imagePath = cached);
        return;
      }
      final p = await _downloadRemote();
      if (mounted && p != null) setState(() => _imagePath = p);
    } finally {
      _release();
    }
  }

  static Future<void> _acquire() async {
    if (_active < _maxConcurrent) {
      _active++;
      return;
    }
    final c = Completer<void>();
    _waiters.add(c);
    await c.future;
  }

  static void _release() {
    if (_waiters.isNotEmpty) {
      _waiters.removeAt(0).complete();
    } else if (_active > 0) {
      _active--;
    }
  }

  Future<String> _thumbDirPath() async {
    final base = await getTemporaryDirectory();
    final dir = Directory('${base.path}/rd_thumbs');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir.path;
  }

  String _cacheKey() {
    final s = '${widget.entry.path}|${widget.entry.size}|'
        '${widget.entry.modifiedTime}';
    return s.hashCode.toRadixString(16);
  }

  Future<String?> _cachedPath() async {
    final dir = await _thumbDirPath();
    final f = File('$dir/${_cacheKey()}.img');
    if (await f.exists() && await f.length() > 0) return f.path;
    return null;
  }

  Future<String?> _downloadRemote() async {
    final key = _cacheKey();
    if (_inflight.contains(key)) return null;
    _inflight.add(key);
    try {
      final dir = await _thumbDirPath();
      final dest = '$dir/$key.img';
      final f = File(dest);
      // 清掉上次失败留下的残文件：否则 RustDesk 会弹"覆盖确认"对话框惊扰用户
      if (await f.exists()) {
        try {
          await f.delete();
        } catch (_) {}
      }
      // 静默下载：actId 不进 jobTable，UI 不会出现进度条
      bind.sessionSendFiles(
        sessionId: widget.sessionId,
        actId: JobController.jobID.next(),
        path: widget.entry.path,
        to: dest,
        fileNum: 0,
        includeHidden: false,
        isRemote: true,
        isDir: false,
      );
      // 等文件落地且大小稳定（最多约 20 秒）
      var last = -1;
      for (var i = 0; i < 100; i++) {
        await Future.delayed(const Duration(milliseconds: 200));
        if (await f.exists()) {
          final len = await f.length();
          if (len > 0 && len == last) return dest;
          last = len;
        }
      }
      return last > 0 ? dest : null;
    } catch (e) {
      debugPrint('remote thumbnail failed: $e');
      return null;
    } finally {
      _inflight.remove(key);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_imagePath != null) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: Image.file(
          File(_imagePath!),
          width: widget.size,
          height: widget.size,
          fit: BoxFit.cover,
          cacheWidth: (widget.size * 3).toInt(),
          errorBuilder: (_, __, ___) => _icon(),
        ),
      );
    }
    return _icon();
  }

  Widget _icon() {
    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: Icon(
        widget.entry.isFile ? Icons.feed_outlined : Icons.folder,
        size: widget.size,
      ),
    );
  }
}

/// 常见图片扩展名判断（视频暂不抽帧，避免为了缩略图搬运整个视频）
bool isImageFileName(String name) {
  final n = name.toLowerCase();
  return n.endsWith('.jpg') ||
      n.endsWith('.jpeg') ||
      n.endsWith('.png') ||
      n.endsWith('.webp') ||
      n.endsWith('.gif') ||
      n.endsWith('.bmp') ||
      n.endsWith('.heic') ||
      n.endsWith('.avif');
}
