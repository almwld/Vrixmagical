import 'dart:convert';
import 'dart:io';
import 'package:path_provider/path_provider.dart';

class VrixSettingsStore {
  static Future<void> _writeQueue = Future<void>.value();
  static Future<File> _file() async {
    final directory = await getApplicationSupportDirectory();
    await directory.create(recursive: true);
    return File('${directory.path}/vrix_settings.json');
  }
  static Future<Map<String, Object?>> load() async {
    final file = await _file();
    if (!await file.exists()) return <String, Object?>{};
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map) return <String, Object?>{};
    return Map<String, Object?>.from(decoded);
  }
  /// Merge a screen's changed keys instead of replacing settings owned by
  /// other screens. Serialize writes so rapid switch/slider changes cannot race.
  static Future<void> save(Map<String, Object?> values) {
    final operation = _writeQueue.then((_) async {
      final current = await load();
      current.addAll(values);
      final file = await _file();
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsString(jsonEncode(current), flush: true);
      await temporary.rename(file.path);
    });
    _writeQueue = operation.catchError((Object _) {});
    return operation;
  }
}
