import 'package:flutter/services.dart';

class DocumentPicker {
  DocumentPicker._();

  // Also used for library backups on desktop.
  static const _channel = MethodChannel('bilibeats/backup');

  static Future<bool> save(
    String path, {
    String? name,
    String? mimeType,
  }) async =>
      await _channel.invokeMethod<bool>('save', {
        'path': path,
        if (name != null) 'name': name,
        if (mimeType != null) 'mimeType': mimeType,
      }) ==
      true;

  static Future<bool> open(String path) async =>
      await _channel.invokeMethod<bool>('open', {'path': path}) == true;
}
