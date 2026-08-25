import 'package:test/test.dart';

import '../bin/eh2pdf.dart';

void main() {
  test('裸命令补插默认子命令', () {
    expect(applyDefaultSubcommands(['accounts']), ['accounts', 'list']);
    expect(applyDefaultSubcommands(['keys']), ['keys', 'list']);
    expect(applyDefaultSubcommands(['tags']), ['tags', 'status']);
  });

  test('命令 + 选项补插,选项保留在子命令后', () {
    expect(applyDefaultSubcommands(['accounts', '--json']),
        ['accounts', 'list', '--json']);
  });

  test('已含子命令时不动', () {
    expect(applyDefaultSubcommands(['accounts', 'test']),
        ['accounts', 'test']);
    expect(applyDefaultSubcommands(['keys', 'add', '--label', 'x']),
        ['keys', 'add', '--label', 'x']);
    expect(applyDefaultSubcommands(['tags', 'update']), ['tags', 'update']);
  });

  test('帮助/其他命令不动', () {
    expect(applyDefaultSubcommands(['accounts', '--help']),
        ['accounts', '--help']);
    expect(applyDefaultSubcommands(['accounts', '-h']), ['accounts', '-h']);
    expect(applyDefaultSubcommands(['convert', 'url']), ['convert', 'url']);
    expect(applyDefaultSubcommands([]), isEmpty);
  });

  test('裸命令以外的其他命令不被改写', () {
    expect(applyDefaultSubcommands(['convert']), ['convert']);
  });
}
