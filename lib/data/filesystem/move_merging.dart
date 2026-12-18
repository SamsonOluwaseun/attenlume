// Moves run while the user waits on a dialog; keep them asynchronous.
// ignore_for_file: avoid_slow_async_io
import 'dart:io';

import 'package:path/path.dart' as p;

/// Moves [from] to [to] without ever overwriting anything [P1-64].
///
/// When [to] does not exist, [from] is renamed there in one step (its
/// parent folder is created). When both are folders, their entries are
/// moved one by one in the same way, so a folder that was recreated at [to]
/// meanwhile is merged rather than replaced. Anything whose place is taken
/// by something else stays where it is and is counted. Links are moved as
/// links, never followed. Returns the number of entries left behind; [from]
/// is removed when nothing was left behind.
Future<int> moveMerging(String from, String to) async {
  final fromType = await FileSystemEntity.type(from, followLinks: false);
  if (fromType == FileSystemEntityType.notFound) return 0;
  final toType = await FileSystemEntity.type(to, followLinks: false);
  if (toType == FileSystemEntityType.notFound) {
    await Directory(p.dirname(to)).create(recursive: true);
    await _entity(from, fromType).rename(to);
    return 0;
  }
  if (fromType == FileSystemEntityType.directory &&
      toType == FileSystemEntityType.directory) {
    var left = 0;
    final entries = await Directory(from).list(followLinks: false).toList();
    for (final entry in entries) {
      left += await moveMerging(entry.path, p.join(to, p.basename(entry.path)));
    }
    if (left == 0) await Directory(from).delete();
    return left;
  }
  return 1;
}

FileSystemEntity _entity(String path, FileSystemEntityType type) =>
    switch (type) {
      FileSystemEntityType.directory => Directory(path),
      FileSystemEntityType.link => Link(path),
      _ => File(path),
    };
