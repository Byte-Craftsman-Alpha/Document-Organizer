import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:vaulty/features/transfer/domain/safe_filename.dart';

void main() {
  test('SafeFilename blocks path traversal and Windows reserved names', () {
    expect(SafeFilename.sanitize('../../etc/passwd'), 'passwd');
    expect(SafeFilename.sanitize(r'C:\Windows\System32\CON.txt'), '_CON.txt');
    expect(SafeFilename.sanitize('NUL'), '_NUL');
    expect(SafeFilename.sanitize('report:2026?.pdf'), 'report_2026_.pdf');
    expect(SafeFilename.sanitize('..'), 'vaulty_received_file');
    expect(SafeFilename.sanitize('   '), 'vaulty_received_file');
  });

  test('SafeFilename uniqueFile avoids silent overwrites', () async {
    final dir = await Directory.systemTemp.createTemp('vaulty-safe-');
    try {
      final f1 = await SafeFilename.uniqueFile(dir, 'doc.pdf');
      await f1.writeAsString('first');
      final f2 = await SafeFilename.uniqueFile(dir, 'doc.pdf');
      expect(f2.path.endsWith('doc (1).pdf'), isTrue);
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
