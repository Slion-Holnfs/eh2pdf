import 'package:eh2pdf_app/ui/about_page.dart';
import 'package:eh2pdf_app/ui/vault_gate.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

void main() {
  testWidgets('a failed unlock can be retried before startup runs', (
    tester,
  ) async {
    var starts = 0;
    await tester.pumpWidget(
      VaultGate(
        unlock: (passphrase) async {
          if (passphrase == null) throw const VaultPasswordRequired(false);
          if (passphrase != 'test-password') throw const VaultException('解锁失败');
        },
        start: () async {
          starts++;
        },
        child: const MaterialApp(home: Text('workspace')),
      ),
    );
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('vault_gate_passphrase_field'));
    final submit = find.byKey(const ValueKey('vault_gate_submit_button'));
    for (final value in ['invalid', 'test-password']) {
      expect(starts, 0);
      expect(find.text('workspace'), findsNothing);
      await tester.enterText(input, value);
      await tester.ensureVisible(submit);
      await tester.tap(submit);
      await tester.pumpAndSettle();
    }
    expect(starts, 1);
    expect(find.text('workspace'), findsOneWidget);
    expect(input, findsNothing);
  });

  testWidgets('about displays the installed package version and build', (
    tester,
  ) async {
    PackageInfo.setMockInitialValues(
      appName: 'EH To PDF',
      packageName: 'org.slion.eh2pdf',
      version: '4.3.2',
      buildNumber: '71',
      buildSignature: '',
    );
    await tester.pumpWidget(const MaterialApp(home: AboutPage()));
    await tester.pumpAndSettle();
    expect(find.text('版本 4.3.2+71'), findsOneWidget);
    final logo = tester.widget<SvgPicture>(find.byType(SvgPicture));
    expect(
      (logo.bytesLoader as SvgAssetLoader).assetName,
      'assets/icons/app.svg',
    );
    expect(find.text('Venera 图源与默认目录'), findsOneWidget);
    expect(find.text('凭据设备加密'), findsOneWidget);
  });
}
