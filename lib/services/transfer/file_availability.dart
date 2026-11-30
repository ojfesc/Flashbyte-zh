import 'dart:io';

import 'package:flashbyte/services/platform/android_document_service.dart';
import 'package:saf/saf.dart';

/// 统计 [locations] 中已经无法发送的文件数量。
///
/// [locations] 是本地路径或 Android 的 content:// 文档 URI。只检查文件是否
/// 还存在、可读元数据能否取到，不读取文件内容。
Future<int> countMissingFiles(Iterable<String> locations) async {
  var missing = 0;
  for (final location in locations) {
    if (location.startsWith('content://')) {
      if (!await _contentUriExists(location)) {
        missing++;
      }
      continue;
    }
    var exists = false;
    try {
      exists = await File(location).exists();
    } catch (_) {
      exists = false;
    }
    if (!exists) {
      missing++;
    }
  }
  return missing;
}

/// content:// 文档是否仍然可读。
///
/// 先走原生元数据查询，覆盖非 DocumentsProvider 的来源；查不到时再回退
/// SAF 元数据，和传输层打开发送来源的顺序保持一致。
Future<bool> _contentUriExists(String uri) async {
  final native = await AndroidDocumentService.instance.statDocument(uri);
  if (native != null) {
    return true;
  }
  try {
    return await Saf().stat(uri) != null;
  } catch (_) {
    return false;
  }
}
