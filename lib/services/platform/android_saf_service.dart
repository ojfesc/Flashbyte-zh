import 'dart:io';

import 'package:saf/saf.dart';

class AndroidSafService {
  AndroidSafService._();

  /// 判断当前系统语言是否为中文。
  static bool get _isZh =>
      Platform.localeName.toLowerCase().startsWith('zh');

  static bool isTreeUri(String value) => value.startsWith('content://');

  static String formatTreeUriForDisplay(String uri) {
    // A tree-scoped child document keeps the child name after /document/.
    final parsed = Uri.tryParse(uri);
    if (parsed != null) {
      final segments = parsed.pathSegments;
      final treeIndex = segments.indexOf('tree');
      if (treeIndex >= 0 &&
          treeIndex + 3 < segments.length &&
          segments[treeIndex + 2] == 'document') {
        final documentId = segments[treeIndex + 3];
        if (documentId.startsWith('primary:')) {
          return documentId.substring('primary:'.length);
        }
        return documentId.replaceAll(':', ':/');
      }
    }

    final treeMatch = RegExp(r'tree/([^/?]+)').firstMatch(uri);
    if (treeMatch == null) {
      return uri;
    }

    final decoded = Uri.decodeComponent(treeMatch.group(1)!);
    if (decoded == 'primary:') {
      return _isZh ? '内部存储' : 'Internal storage';
    }
    if (decoded.startsWith('primary:')) {
      return decoded.replaceFirst('primary:', '');
    }
    return decoded.replaceAll(':', ':/');
  }

  static String trimPathForDisplay(String path) {
    if (isTreeUri(path)) {
      return formatTreeUriForDisplay(path);
    }

    if (path.startsWith('/storage/emulated/0/')) {
      return path.substring('/storage/emulated/0/'.length);
    }

    final homeMatch = RegExp(r'^/home/[^/]+/').firstMatch(path);
    if (homeMatch != null) {
      return path.substring(homeMatch.end);
    }

    return path;
  }

  static Future<SafDocumentFile?> pickDirectory({
    String? initialUri,
    bool writePermission = true,
  }) {
    final saf = Saf();
    return saf.pickDirectory(
      initialUri: initialUri,
      writePermission: writePermission,
      persistablePermission: true,
    );
  }

  /// Ensures the selected folder has a dedicated `Flashbyte` child folder.
  ///
  /// Selecting Download creates Download/Flashbyte; selecting Flashbyte itself
  /// keeps it. The returned URI is a tree-scoped document URI and can be used
  /// as a SAF directory target.
  static Future<String> ensureFlashbyteDirectory(String treeUri) async {
    final saf = Saf();
    final picked = await saf.stat(treeUri);
    if (picked == null || !picked.isDir) {
      throw Exception('Selected folder is no longer available.');
    }
    if (picked.name.toLowerCase() == 'flashbyte') {
      return picked.uri;
    }
    final child = await saf.mkdirp(picked.uri, ['Flashbyte']);
    return child.uri;
  }

  /// 递归列出 SAF 目录树下的所有文件。
  ///
  /// 返回 (显示名, content:// 文档 URI)：SAF 目录没有文件系统路径，
  /// 调用方需把 uri 交给传输层，由 SAF 打开文件描述符读取内容。
  static Future<List<({String name, String uri})>> listFilesUnder(
    String treeUri,
  ) async {
    final files = <({String name, String uri})>[];
    await for (final entry in Saf().walk(treeUri)) {
      if (!entry.file.isDir) {
        files.add((name: entry.file.name, uri: entry.file.uri));
      }
    }
    return files;
  }
}
