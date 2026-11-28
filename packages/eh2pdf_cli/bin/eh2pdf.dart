/// eh2pdf 命令行工具。
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:path/path.dart' as p;

Future<void> main(List<String> args) async {
  var minimumLevel = 'info';
  Diagnostics.accepts = (level) =>
      diagnosticLevels.indexOf(level) >= diagnosticLevels.indexOf(minimumLevel);
  Diagnostics.sink = (entry) => stderr.writeln(entry.text);
  final runner = Eh2pdfRunner(
    'eh2pdf',
    'E-Hentai 图廊转 PDF 工具',
  )
    ..addCommand(ConvertCommand())
    ..addCommand(AccountsCommand())
    ..addCommand(KeysCommand())
    ..addCommand(TagsCommand());
  try {
    if (args.isNotEmpty &&
        !args.any((v) => v == '--help' || v == '-h' || v == 'help')) {
      await _unlockCredentials();
      minimumLevel = Config.load().settings.logLevel;
      await migrateCredentials();
    }
    await runner.run(args);
  } on UsageException catch (e) {
    stderr.writeln('${diagnosticText(e.message)}\n\n${e.usage}');
    exit(64);
  } catch (e, st) {
    Diagnostics.handled('cli', '命令执行失败', e, st);
    exit(1);
  }
}

Future<void> _unlockCredentials() async {
  final dir = Directory(Config.configDirPath);
  final data = Directory(Config.dataDirPath);
  try {
    await CredentialVault.unlock(dir,
        dataDirectory: data,
        passphrase: Platform.environment['EH2PDF_VAULT_PASSPHRASE']);
  } on VaultPasswordRequired catch (e) {
    if (!stdin.hasTerminal)
      throw const VaultException(
          '请使用交互式终端解锁凭据库，或通过进程环境提供 EH2PDF_VAULT_PASSPHRASE');
    final echo = stdin.echoMode;
    try {
      stdin.echoMode = false;
      stderr.write(e.creating ? '设置主密码（至少 10 个字符）: ' : '主密码: ');
      final pass = stdin.readLineSync();
      stderr.writeln();
      if (pass == null) throw const VaultException('已取消解锁');
      if (e.creating) {
        stderr.write('再次输入主密码: ');
        final again = stdin.readLineSync();
        stderr.writeln();
        if (again != pass) throw const VaultException('两次密码不一致');
      }
      await CredentialVault.unlock(dir, dataDirectory: data, passphrase: pass);
    } finally {
      stdin.echoMode = echo;
    }
  }
}

/// 带默认子命令的 runner:args 包在「命令含子命令且未提供」时不会调用
/// 父命令的 run(),而直接报 Missing subcommand——导致 `accounts`/`keys`/
/// `tags` 的默认列表行为成为死代码。这里在用户未指定子命令时补插
/// 默认子命令(list/list/status),恢复文档化行为。
class Eh2pdfRunner extends CommandRunner<void> {
  Eh2pdfRunner(String executableName, String description)
      : super(executableName, description);

  @override
  Future<void> run(Iterable<String> args) async {
    final rewritten = applyDefaultSubcommands(args.toList());
    await super.run(rewritten);
  }
}

/// 纯函数:为 `accounts`/`keys`/`tags` 补插默认子命令(可单测)。
List<String> applyDefaultSubcommands(List<String> args) {
  if (args.isEmpty) return args;
  final cmd = args.first;
  // 仅在「裸命令」或「命令 + --json」时补插;
  // 已含子命令/帮助(或未知选项)时不动,由 args 正常报错/展示帮助
  final bare = args.length == 1 || (args.length == 2 && args[1] == '--json');
  if (!bare) return args;
  const defaults = {
    'accounts': 'list',
    'keys': 'list',
    'tags': 'status',
  };
  final sub = defaults[cmd];
  if (sub == null) return args;
  return [cmd, sub, ...args.skip(1)];
}

void _log(String msg) => Diagnostics.log('info', 'cli', msg);

String? _readSecret(String prompt) {
  if (!stdin.hasTerminal) return stdin.readLineSync()?.trim();
  final echo = stdin.echoMode;
  try {
    stdin.echoMode = false;
    stderr.write(prompt);
    return stdin.readLineSync()?.trim();
  } finally {
    stdin.echoMode = echo;
    stderr.writeln();
  }
}

class ConvertCommand extends Command<void> {
  @override
  final name = 'convert';
  @override
  final description = '把图廊 URL 转换为 PDF(归档或直下图廊)';

  ConvertCommand() {
    argParser
      ..addOption('out', abbr: 'o', help: '输出目录(默认当前目录)')
      ..addOption('account', abbr: 'a', help: '使用的账号名(默认第一个启用的账号)')
      ..addOption('concurrency', abbr: 'c', defaultsTo: '4', help: '图片下载并发路数')
      ..addOption('mode',
          defaultsTo: 'direct',
          allowed: ['auto', 'archive', 'direct'],
          help: '下载模式(默认 direct:直下图廊;auto:有 AAH 密钥则归档,否则直下)')
      ..addOption('source',
          defaultsTo: 'auto',
          allowed: ['auto', 'official', 'aah'],
          help: '归档来源;official 会消耗 GP,请谨慎')
      ..addOption('dltype',
          defaultsTo: 'org',
          allowed: ['org', 'res'],
          help: '归档类型（AAH、官方均支持，org=原图，res=重采样）')
      ..addOption('size',
          defaultsTo: 'resample',
          allowed: ['resample', 'original'],
          help: '直下图片尺寸(resample=1280x 重采样[默认,与 JHenTai 一致],'
              'original=原图,高峰/GP 不足自动降级重采样)')
      ..addOption('quality', defaultsTo: '95', help: '非 JPEG 转码质量(1-100)')
      ..addFlag('no-cover', help: '不生成封面页', negatable: false)
      ..addFlag('cbz', help: '同时导出 CBZ', negatable: false)
      ..addFlag('json', help: '以 JSON 输出结果', negatable: false);
  }

  @override
  Future<void> run() async {
    final rest = argResults!.rest;
    if (rest.isEmpty) usageException('缺少 URL 参数:eh2pdf convert <url>');
    if (rest.length > 1) {
      Diagnostics.log(
          'warning', 'cli', '一次仅转换一个图廊，已忽略 ${rest.length - 1} 个多余参数');
    }
    final parsed = parseUrl(rest.first);
    if (parsed == null) usageException('无法识别的 URL: ${rest.first}');

    final config = Config.load();
    final accountName = argResults!['account'] as String?;
    final account = config.findAccount(accountName);
    if (accountName != null && account == null) {
      usageException('账号不存在或未启用: $accountName');
    }

    final route =
        config.settings.sourceNetwork(officialGalleryScript, account?.proxy);
    final session = EhSession(
      account: account,
      proxy: route.proxy,
      userAgent: config.settings.userAgent ?? EhSession.defaultUserAgent,
    );
    final throttle = account?.throttleSeconds ?? 3.0;
    final limiter = RateLimiter(
      minInterval: Duration(milliseconds: (throttle * 1000).round()),
    );
    final timeout = Duration(seconds: config.settings.timeoutSeconds);
    final client = EhClient(
      session: session,
      limiter: limiter,
      connectTimeout: timeout,
      receiveTimeout: timeout,
      retryAttempts: config.settings.retryAttempts,
      directDns: route.directDns,
      ehViewerDirect: route.ehViewerDirect,
      domainFronting: config.settings.domainFronting,
    );
    final concurrency =
        int.tryParse(argResults!['concurrency'] as String)?.clamp(1, 8) ?? 4;
    final delay = config.settings.pageDelayMilliseconds;
    final direct = DirectDownloader(
      client: client,
      concurrency: concurrency,
      retries: config.settings.retryAttempts,
      pageDelayMinMs: delay.min,
      pageDelayMaxMs: delay.max,
    );
    final pool = config.aahKeys.isEmpty
        ? null
        : AahKeyPool(
            keys: config.aahKeys,
            proxy: config.settings.effectiveGlobalProxy,
            userAgent: config.settings.userAgent,
          );
    final manager = DownloadManager(
      client: client,
      direct: direct,
      session: session,
      limiter: limiter,
      pool: pool,
      networkTimeout: timeout,
      archiveConcurrency: config.settings.archiveConcurrency,
    );

    final GalleryMeta meta;
    final DownloadResult result;
    try {
      _log('解析图廊 ${parsed.gid}(${parsed.site.host})...');
      meta = await client.metadata(parsed);
      _log('标题: ${meta.title}');
      _log('页数: ${meta.filecount ?? '未知'}  标签: ${meta.tags.length}');

      final mode =
          DownloadMode.values.firstWhere((m) => m.name == argResults!['mode']);
      result = await manager.download(
        u: parsed,
        meta: meta,
        cacheRoot: config.cacheRootDir,
        mode: mode,
        source: argResults!['source'] as String,
        dltype: argResults!['dltype'] as String,
        imageSize: argResults!['size'] as String,
        onProgress: (done, total) {
          if (done % 5 == 0 || done == total) _log('下载 $done/$total');
        },
      );
    } finally {
      client.dio.close(force: true);
    }
    _log('下载完成: ${result.imagePaths.length} 张(通道: ${result.provenance})');

    // 封面(可选):CJK 字体解析链 + 汉化标签库
    final wantCover =
        !(argResults!['no-cover'] as bool) && config.settings.pdfCover;
    // 标签汉化库:封面标签与 CBZ ComicInfo 统一使用;均不需要时跳过联网
    final needTags = wantCover || (argResults!['cbz'] as bool);
    TagDb? tagDb;
    if (needTags) {
      try {
        tagDb = await TagDb.loadOrFetch(Config.dataDirPath,
            proxy: config.settings.effectiveGlobalProxy,
            userAgent: config.settings.userAgent);
      } catch (_) {
        tagDb = null;
      }
    }
    final quality =
        int.tryParse(argResults!['quality'] as String)?.clamp(1, 100) ?? 95;
    final outDir = argResults!['out'] as String? ?? config.downloadDir;
    final outBase = galleryOutputBaseName(meta);
    final outFile = p.join(outDir, '$outBase.pdf');
    final cbzFile =
        argResults!['cbz'] as bool ? p.join(outDir, '$outBase.cbz') : null;
    final pdfPool = IsolatePool(size: 1);
    _log('组装 PDF...');
    try {
      await PdfBuilder.buildInWorker(
          packPool: pdfPool,
          options: PdfBuildOptions(
              imagePaths: result.imagePaths,
              outPath: outFile,
              cbzPath: cbzFile,
              meta: meta,
              quality: quality,
              coverEnabled: wantCover,
              normalizeImageSize: config.settings.normalizeImageSize,
              cjkFont: config.settings.cjkFont,
              fontDataDir: Config.dataDirPath,
              proxy: config.settings.effectiveGlobalProxy,
              userAgent: config.settings.userAgent,
              tagNamespaces: tagDb?.namespaces ?? const {},
              tagTags: tagDb?.tags ?? const {}));
    } finally {
      pdfPool.dispose();
    }
    _log('完成: $outFile');
    if (cbzFile != null) _log('CBZ: $cbzFile');

    if (argResults!['json'] as bool) {
      stdout.writeln(jsonEncode({
        'ok': true,
        'gid': parsed.gid,
        'title': meta.title,
        'pages': result.imagePaths.length,
        'provenance': result.provenance,
        'file': outFile,
        if (cbzFile != null) 'cbz': cbzFile,
      }));
    }
  }
}

class AccountsCommand extends Command<void> {
  @override
  final name = 'accounts';
  @override
  final description = '列出已配置的 E-Hentai 账号(与网页端同源)';

  AccountsCommand() {
    addSubcommand(AccountsListCommand());
    addSubcommand(AccountsAddCommand());
    addSubcommand(AccountsTestCommand());
  }

  @override
  Future<void> run() async {
    // 默认行为由 runner 补插的 list 子命令承担(见 applyDefaultSubcommands);
    // 若经 `help` 等路径直接调用,等价于 list
    await AccountsListCommand().run();
  }
}

class AccountsListCommand extends Command<void> {
  @override
  final name = 'list';
  @override
  final description = '列出已配置的账号';

  AccountsListCommand() {
    argParser.addFlag('json', help: '以 JSON 输出', negatable: false);
  }

  @override
  Future<void> run() async {
    final config = Config.load();
    if (argResults!['json'] as bool) {
      stdout.writeln(jsonEncode({
        'accounts': [
          for (final a in config.accounts)
            {
              'name': a.name,
              'enabled': a.enabled,
              'throttle_seconds': a.throttleSeconds,
              'exhentai_ok': a.exhentaiOk,
            }
        ]
      }));
      return;
    }
    if (config.accounts.isEmpty) {
      stdout.writeln('(无账号) eh2pdf accounts add --name NAME');
      return;
    }
    for (final a in config.accounts) {
      stdout.writeln(
          '${a.enabled ? '[启用]' : '[禁用]'} ${a.name}  限速 ${a.throttleSeconds}s/请求'
          '${a.exhentaiOk == null ? '' : '  EX权限=${a.exhentaiOk}'}');
    }
  }
}

class AccountsAddCommand extends Command<void> {
  @override
  final name = 'add';
  @override
  final description = '从标准输入读取 Cookie 并保存账号';

  AccountsAddCommand() {
    argParser.addOption('name', mandatory: true, help: '账号名称');
  }

  @override
  Future<void> run() async {
    final name = (argResults!['name'] as String).trim();
    if (name.isEmpty) usageException('需要 --name');
    final cookie = EhCookie.parse(_readSecret('Cookie: ') ?? '');
    if (cookie == null || !cookie.valid) usageException('Cookie 无效');
    final config = Config.load();
    if (config.accounts.any((account) => account.name == name)) {
      usageException('该账号名称已存在');
    }
    final account = Account(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      name: name,
      ipbMemberId: cookie.ipbMemberId,
      ipbPassHash: cookie.ipbPassHash,
      igneous: cookie.igneous,
    );
    await Config(
      accounts: [...config.accounts, account],
      aahKeys: config.aahKeys,
      settings: config.settings,
    ).save();
    stdout.writeln('已添加账号: $name');
  }
}

class AccountsTestCommand extends Command<void> {
  @override
  final name = 'test';
  @override
  final description = '校验账号:登录态 + exhentai 权限探测';

  @override
  Future<void> run() async {
    final config = Config.load();
    final name = argResults!.rest.isEmpty ? null : argResults!.rest.first;
    final account = config.findAccount(name);
    if (account == null) {
      usageException(name == null ? '没有可用的启用账号' : '账号不存在或未启用: $name');
    }
    stdout.writeln('校验账号 ${account.name} ...');
    final route =
        config.settings.sourceNetwork(officialGalleryScript, account.proxy);
    final dio = EhClient.buildDio(
        proxy: route.proxy,
        directDns: route.directDns,
        ehViewerDirect: route.ehViewerDirect,
        userAgent: config.settings.userAgent);
    late final AccountCheckResult result;
    try {
      result = await AccountChecker(dio: dio).check(account);
    } finally {
      dio.close(force: true);
    }
    stdout.writeln('登录态: ${result.loggedIn ? '有效' : '无效'}'
        '${result.username != null ? '(${result.username})' : ''}');
    stdout.writeln('exhentai 权限: ${result.exhentaiOk ? '可用' : '不可用'}');
    for (final n in result.notes) {
      stdout.writeln('  · $n');
    }
    if (!result.loggedIn) exitCode = 1;
  }
}

class KeysCommand extends Command<void> {
  @override
  final name = 'keys';
  @override
  final description = '管理 Archive at Home 第三方归档密钥(多密钥自动切换)';

  KeysCommand() {
    addSubcommand(KeysListCommand());
    addSubcommand(KeysAddCommand());
    addSubcommand(KeysRemoveCommand());
    addSubcommand(KeysRefreshCommand());
  }

  @override
  Future<void> run() async {
    await KeysListCommand().run();
  }
}

class KeysListCommand extends Command<void> {
  @override
  final name = 'list';
  @override
  final description = '列出密钥';

  @override
  Future<void> run() async {
    final config = Config.load();
    if (config.aahKeys.isEmpty) {
      stdout.writeln('(无密钥) 用 `eh2pdf keys add --label 名称 --key sk-...` 添加;'
          '密钥在 https://archive-at-home.org 用 Telegram 登录获取');
      return;
    }
    for (final k in config.aahKeys) {
      final masked = k.key.length <= 8 ? '***' : '${k.key.substring(0, 5)}...';
      stdout.writeln('${k.enabled ? '[启用]' : '[禁用]'} ${k.label}  $masked'
          '${k.balance != null ? '  余额=${k.balance}' : ''}');
    }
  }
}

class KeysAddCommand extends Command<void> {
  @override
  final name = 'add';
  @override
  final description = '添加密钥';

  KeysAddCommand() {
    argParser
      ..addOption('label', help: '密钥名称')
      ..addOption('key', help: 'API Key(sk-...)');
  }

  @override
  Future<void> run() async {
    final label = argResults!['label'] as String?;
    if (label == null || label.isEmpty) usageException('需要 --label');
    final key = argResults!['key'] as String? ?? _readSecret('AAH API Key: ');
    if (key == null || key.isEmpty) usageException('缺少 API Key');
    final config = Config.load();
    final updated = Config(
      accounts: config.accounts,
      aahKeys: [
        ...config.aahKeys,
        AahKey(
          id: '${DateTime.now().millisecondsSinceEpoch}',
          label: label,
          key: key,
        ),
      ],
      settings: config.settings,
    );
    await updated.save();
    stdout.writeln('已添加密钥: $label');
  }
}

class KeysRemoveCommand extends Command<void> {
  @override
  final name = 'remove';
  @override
  final description = '删除密钥(按名称或 id)';

  @override
  Future<void> run() async {
    final target = argResults!.rest.isEmpty ? null : argResults!.rest.first;
    if (target == null) usageException('需要密钥名称或 id');
    final config = Config.load();
    final updated = Config(
      accounts: config.accounts,
      aahKeys: config.aahKeys
          .where((k) => k.label != target && k.id != target)
          .toList(),
      settings: config.settings,
    );
    await updated.save();
    stdout.writeln('已删除: $target');
  }
}

class KeysRefreshCommand extends Command<void> {
  @override
  final name = 'refresh';
  @override
  final description = '查询并保存全部密钥余额';

  @override
  Future<void> run() async {
    final config = Config.load();
    if (config.aahKeys.isEmpty) {
      stdout.writeln('(无密钥)');
      return;
    }
    final pool = AahKeyPool(
      keys: config.aahKeys,
      proxy: config.settings.effectiveGlobalProxy,
      userAgent: config.settings.userAgent,
    );
    final balances = await pool.refreshAll();
    final updated = Config(
      accounts: config.accounts,
      aahKeys: [
        for (final k in config.aahKeys)
          AahKey(
            id: k.id,
            label: k.label,
            key: k.key,
            balance: balances[k.id],
            enabled: k.enabled,
          ),
      ],
      settings: config.settings,
    );
    await updated.save();
    for (final e in balances.entries) {
      stdout.writeln('${e.key}: 余额 ${e.value}');
    }
  }
}

class TagsCommand extends Command<void> {
  @override
  final name = 'tags';
  @override
  final description = 'EhTagTranslation 汉化库管理';

  TagsCommand() {
    addSubcommand(TagsUpdateCommand());
    addSubcommand(TagsStatusCommand());
  }

  @override
  Future<void> run() async {
    await TagsStatusCommand().run();
  }
}

class TagsUpdateCommand extends Command<void> {
  @override
  final name = 'update';
  @override
  final description = '下载最新汉化库(db.text.json.gz)';

  @override
  Future<void> run() async {
    _log('下载 EhTagTranslation 数据库...');
    final settings = Config.load().settings;
    final db = await TagDb.fetch(
      Config.dataDirPath,
      proxy: settings.effectiveGlobalProxy,
      userAgent: settings.userAgent,
    );
    stdout.writeln(
        '已更新: 版本 ${db.version},命名空间 ${db.namespaceCount},标签 ${db.tagCount}');
    stdout.writeln('缓存: ${Config.dataDirPath}/tagdb.json');
  }
}

class TagsStatusCommand extends Command<void> {
  @override
  final name = 'status';
  @override
  final description = '查看本地汉化库状态';

  @override
  Future<void> run() async {
    final db = await TagDb.loadOrNull(Config.dataDirPath);
    if (db == null) {
      stdout.writeln('未安装本地汉化库。运行 `eh2pdf tags update` 下载。');
      return;
    }
    stdout.writeln(
        '版本 ${db.version} · 命名空间 ${db.namespaceCount} · 标签 ${db.tagCount}');
    stdout.writeln('示例: female:tanlines → '
        '${translateTag('female:tanlines', db).display}');
    stdout.writeln('示例: language:chinese → '
        '${translateTag('language:chinese', db).display}');
  }
}
