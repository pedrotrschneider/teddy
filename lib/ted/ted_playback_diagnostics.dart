/// Native text is inspected locally, never copied into scoped diagnostics.
/// Only fixed categories cross the application/server logging boundary.
String? tedNativeWarning(String prefix, String text) {
  final value = text.toLowerCase();
  if (value.contains('error while decoding frame (hardware decoding)') ||
      value.contains('hardware accelerator failed') ||
      value.contains('videotoolbox') && (value.contains('failed') || value.contains('null'))) {
    return 'hardware_decode';
  }
  if (value.contains('beyond end of file') ||
      value.contains('corrupt file') ||
      value.contains('invalid ebml') ||
      value.contains('error parsing') && prefix.contains('mkv')) {
    return 'container_parse';
  }
  if (value.contains('invalid') &&
          (value.contains('nal unit') ||
              value.contains('nal-unit') ||
              value.contains('reference') ||
              value.contains('rps')) ||
      value.contains('could not find ref with poc') ||
      value.contains('error parsing nal') ||
      value.contains('no frame could be decoded')) {
    return 'video_bitstream';
  }
  if (value.contains('audio') &&
      (value.contains('timestamp reset') ||
          value.contains('timestamp jumped') ||
          value.contains('reset audio timestamp'))) {
    return 'audio_timestamp';
  }
  if (value.contains('a/v desynchronization') || value.contains('audio/video desynchronization')) return 'av_desync';
  return null;
}
