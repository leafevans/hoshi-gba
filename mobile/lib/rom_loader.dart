import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';

/// Reads the bundled self-authored ROM, so the app always has something to run.
Future<Uint8List> loadBundledRom() async {
  final data = await rootBundle.load('assets/mode0_obj.gba');
  return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
}

/// Asks the system picker for a `.gba` file. Returns null when the user cancels.
Future<Uint8List?> pickRom() async {
  const type = XTypeGroup(label: 'GBA ROM', extensions: <String>['gba']);
  final file = await openFile(acceptedTypeGroups: <XTypeGroup>[type]);
  if (file == null) return null;
  return file.readAsBytes();
}
