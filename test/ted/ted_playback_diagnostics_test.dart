import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/ted/ted_playback_diagnostics.dart';
import 'package:plezy/ted/ted_download_diagnostics.dart';
import 'package:background_downloader/background_downloader.dart';

void main() {
  test('observed container and timestamp warnings get fixed categories without native text', () {
    expect(tedNativeWarning('mkv', 'Metadata extends beyond end of file'), 'container_parse');
    expect(tedNativeWarning('mkv', 'Corrupt file detected, trying to resync'), 'container_parse');
    expect(tedNativeWarning('ad', 'Reset audio timestamp from 275.6 to 285.9'), 'audio_timestamp');
    expect(tedNativeWarning('cplayer', 'A/V desynchronization detected!'), 'av_desync');
    expect(tedNativeWarning('ffmpeg/video', 'Error parsing NAL unit https://PRIVATE.invalid'), 'video_bitstream');
    expect(tedNativeWarning('http', 'Authorization: Bearer PRIVATE'), isNull);
  });

  test('native filesystem and connection descriptions expose only categories and numeric codes', () {
    final disk = TaskFileSystemException('PRIVATE /path: No space left on device, errno = 28');
    expect(tedDownloadErrorCategory(disk), 'filesystem');
    expect(tedDownloadErrorReason(disk), 'storage_full');
    expect(tedDownloadOsCode(disk), 28);
    final connection = TaskConnectionException('PRIVATE NSURLErrorDomain Code=-1005 connection was lost');
    expect(tedDownloadErrorReason(connection), 'connection_lost');
    expect(tedDownloadOsCode(connection), -1005);
  });
}
