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

  /// Full filesystem-style path for display, derived from a SAF tree URI.
  ///
  /// Android's external storage provider uses document ids such as
  /// `primary:Download` or `1234-ABCD:Folder`; map those back to
  /// `/storage/emulated/0/Download` and `/storage/1234-ABCD/Folder`.
  static String formatTreeUriForFullPath(String uri) {
    final parsed = Uri.tryParse(uri);
    if (parsed != null) {
      final segments = parsed.pathSegments;
      final treeIndex = segments.indexOf('tree');
      if (treeIndex >= 0) {
        String? documentId;
        if (treeIndex + 3 < segments.length &&
            segments[treeIndex + 2] == 'document') {
          documentId = segments[treeIndex + 3];
        } else if (treeIndex + 1 < segments.length) {
          documentId = segments[treeIndex + 1];
        }
        if (documentId != null) {
          final fullPath = _fullPathForDocumentId(documentId);
          if (fullPath != null) {
            return fullPath;
          }
        }
      }
    }
    return formatTreeUriForDisplay(uri);
  }

  static String? _fullPathForDocumentId(String documentId) {
    if (documentId == 'downloads') {
      return '/storage/emulated/0/Download';
    }
    if (documentId.startsWith('primary:')) {
      final relative = documentId.substring('primary:'.length);
      return relative.isEmpty
          ? '/storage/emulated/0'
          : '/storage/emulated/0/$relative';
    }
    if (documentId.startsWith('home:')) {
      final relative = documentId.substring('home:'.length);
      return relative.isEmpty
          ? '/storage/emulated/0'
          : '/storage/emulated/0/$relative';
    }
    if (documentId.startsWith('raw:')) {
      return documentId.substring('raw:'.length);
    }
    final colon = documentId.indexOf(':');
    if (colon > 0) {
      final volume = documentId.substring(0, colon);
      final relative = documentId.substring(colon + 1);
      if (volume.isNotEmpty) {
        return relative.isEmpty
            ? '/storage/$volume'
            : '/storage/$volume/$relative';
      }
    }
    return null;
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
