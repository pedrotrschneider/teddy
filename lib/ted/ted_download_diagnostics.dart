import 'dart:async';
import 'dart:io';
import 'package:background_downloader/background_downloader.dart';

String tedDownloadErrorCategory(Object? error) => switch (error) {
  TaskFileSystemException() || FileSystemException() => 'filesystem',
  TaskConnectionException() || SocketException() => 'connection',
  TaskHttpException() || HttpException() => 'http',
  TaskResumeException() => 'resume',
  TaskUrlException() => 'url',
  TimeoutException() => 'timeout',
  TaskException() => 'native',
  null => 'none',
  _ => 'other',
};

int tedDownloadOsCode(Object? error) => switch (error) {
  FileSystemException(:final osError) || SocketException(:final osError) => osError?.errorCode ?? 0,
  TaskException(:final description) =>
    int.tryParse(
          RegExp(
                r'(?:errno\s*[=:]|NSURLErrorDomain\s+Code=)\s*(-?\d{1,9})',
                caseSensitive: false,
              ).firstMatch(description)?.group(1) ??
              '',
        ) ??
        0,
  _ => 0,
};

String tedDownloadErrorReason(Object? error) {
  final text = switch (error) {
    TaskException(:final description) => description.toLowerCase(),
    FileSystemException(:final osError) || SocketException(:final osError) => osError?.message.toLowerCase() ?? '',
    _ => '',
  };
  if (text.contains('no space left') || text.contains('disk full') || text.contains('not enough space')) {
    return 'storage_full';
  }
  if (text.contains('permission denied') || text.contains('operation not permitted')) return 'permission';
  if (text.contains('no such file') || text.contains('file not found')) return 'missing_file';
  if (text.contains('timed out') || text.contains('timeout')) return 'timeout';
  if (text.contains('certificate') || text.contains('handshake') || text.contains('ssl error')) return 'tls';
  if (text.contains('connection reset') || text.contains('connection was lost')) return 'connection_lost';
  return 'unknown';
}
