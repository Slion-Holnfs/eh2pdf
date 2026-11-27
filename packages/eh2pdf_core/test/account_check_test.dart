import 'package:dio/dio.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  test('the EX login landing restores the requested search or favorites page', () {
    final root = Uri.https('exhentai.org', '/');
    final callback = root.replace(queryParameters: {'poni': 'fixture'});
    final search = root.replace(queryParameters: {'f_search': 'landscape'});
    final favorites = root.resolve('favorites.php?next=123');
    expect(shouldResumeExGalleryGet(search, callback, root), isTrue);
    expect(shouldResumeExGalleryGet(favorites, callback, root), isTrue);
    for (final (request, from, to) in [
      (root, callback, root),
      (callback, callback, root),
      (search, root, root),
      (search, callback, favorites),
      (search, callback, root.replace(host: 'another.example')),
      (search.replace(host: 'another.example'), callback, root),
    ]) {
      expect(shouldResumeExGalleryGet(request, from, to), isFalse);
    }
  });

  const account = Account(
      id: 'a',
      name: 'Botanical library',
      ipbMemberId: '1',
      ipbPassHash: 'fixture',
      igneous: 'old',
      rawCookie:
          'ipb_member_id=1; ipb_pass_hash=fixture; igneous=old; setting=yes');
  late Dio dio;
  late Map<String, String> sent;
  late Response<String> Function(RequestOptions) reply;
  setUp(() {
    dio = Dio();
    sent = {};
    dio.interceptors.add(InterceptorsWrapper(onRequest: (r, h) {
      sent[r.uri.toString()] = r.headers['Cookie']?.toString() ?? '';
      h.resolve(reply(r));
    }));
  });
  tearDown(() => dio.close(force: true));

  test(
    'EX site check follows the forum handoff with independent cookies',
    () async {
      final visits = <String>[];
      var finished = false;
      reply = (r) {
        final uri = r.uri;
        final cookie = r.headers['Cookie'] as String? ?? '';
        Response<String> redirect(String to, [String? setCookie]) => Response(
          requestOptions: r,
          statusCode: 302,
          data: '',
          headers: Headers.fromMap({
            'location': [to],
            if (setCookie != null) 'set-cookie': [setCookie],
          }),
        );
        if (uri.host == 'forums.e-hentai.org' && uri.path == '/remoteapi.php') {
          visits.add('forum');
          expect(cookie, 'forum_session=fixture');
          return redirect(
            'https://exhentai.org/?poni=fixture',
            'forum_only=x; Path=/',
          );
        }
        if (uri.host != 'exhentai.org') {
          return Response(
            requestOptions: r,
            statusCode: 200,
            data: '<div id="homebox"></div>',
          );
        }
        expect(cookie, isNot(contains('forum_')));
        if (uri.queryParameters.containsKey('poni')) {
          visits.add('callback');
          return redirect('/', 'yay=site-only; Path=/; Secure; HttpOnly');
        }
        if (!cookie.contains('yay=site-only')) {
          visits.add('ex');
          return redirect(
            'https://forums.e-hentai.org/remoteapi.php?ex=fixture',
          );
        }
        finished = true;
        return Response(
          requestOptions: r,
          statusCode: 200,
          data: '<table class="itg"></table>',
        );
      };
      final result = await AccountChecker(
        dio: dio,
        forumCookies: (_) => 'forum_session=fixture; igneous=wrong',
      ).check(account);
      expect(visits, ['ex', 'forum', 'callback']);
      expect(finished && result.exhentaiOk, isTrue);
      expect(
        sent['https://forums.e-hentai.org/index.php?showuser=1'],
        'forum_session=fixture',
      );
    },
  );

  test(
      'refresh sends existing login without stale igneous and accepts only EX-issued replacement',
      () async {
    reply = (r) => Response(
        requestOptions: r,
        statusCode: 200,
        data: 'ok',
        headers: Headers.fromMap({
          'set-cookie': [
            'irrelevant=ignore; Path=/',
            'igneous=newexample; domain=.exhentai.org; Path=/; Secure; HttpOnly'
          ]
        }));
    final c = await AccountChecker(dio: dio).requestIgneous(account);
    expect(c?.value, 'newexample');
    expect(c?.secure, isTrue);
    expect(sent.values.single, contains('ipb_pass_hash=fixture'));
    expect(sent.values.single, isNot(contains('igneous=')));
  });
  test(
      'refresh leaves previous session intact on sentinel, expired cookie, foreign redirect or error',
      () async {
    for (final value in [
      'mystery; Path=/',
      'deleted; Path=/',
      '0; Path=/',
      'NULL; Path=/',
      'old; Max-Age=0',
      'issued; Domain=example.org',
      'issued; Path=/another'
    ]) {
      reply = (r) => Response(
          requestOptions: r,
          statusCode: 200,
          data: '',
          headers: Headers.fromMap({
            'set-cookie': ['igneous=$value']
          }));
      expect(await AccountChecker(dio: dio).requestIgneous(account), isNull);
    }
    for (final status in [302, 403]) {
      reply = (r) => Response(
          requestOptions: r,
          statusCode: status,
          data: '',
          headers: Headers.fromMap({
            'set-cookie': ['igneous=other; Path=/'],
            'location': ['https://example.org/login']
          }));
      expect(await AccountChecker(dio: dio).requestIgneous(account), isNull);
    }
    expect(sent.keys, ['https://exhentai.org/']);
  });
  test('same-origin redirects retain new cookie only for that origin',
      () async {
    reply = (r) => r.path.endsWith('home')
        ? Response(requestOptions: r, statusCode: 200, data: 'ok')
        : Response(
            requestOptions: r,
            statusCode: 302,
            headers: Headers.fromMap({
              'location': ['/home'],
              'set-cookie': ['igneous=fresh; Path=/']
            }),
            data: '');
    final c = await AccountChecker(dio: dio).requestIgneous(account);
    expect(c?.value, 'fresh');
    expect(sent['https://exhentai.org/home'], contains('igneous=fresh'));
  });
  test(
      'site checks use domain-specific cookies and reject generic challenge pages',
      () async {
    reply = (r) => Response(
        requestOptions: r,
        statusCode: 200,
        data: r.uri.host == 'forums.e-hentai.org'
            ? '<b id="profilename">Ada</b>'
            : r.uri.host == 'exhentai.org'
                ? '<table class="itg"></table>'
                : '<div id="homebox">Image Limits</div>');
    final valid = await AccountChecker(dio: dio).check(account);
    expect(valid.loggedIn, isTrue);
    expect(valid.exhentaiOk, isTrue);
    expect(valid.username, 'Ada');
    for (final path
        in sent.keys.where((s) => !s.startsWith('https://exhentai.org'))) {
      expect(sent[path], isNot(contains('igneous')));
    }
    expect(sent['https://exhentai.org/'], contains('igneous=old'));
    reply =
        (r) => Response(requestOptions: r, statusCode: 503, data: 'Challenge');
    final challenge = await AccountChecker(dio: dio).check(account);
    expect(challenge.loginDetermined, isFalse);
    expect(challenge.exhentaiOk, isFalse);
    reply = (r) => Response(
        requestOptions: r,
        statusCode: 200,
        data: 'This page requires you to log on.');
    final expired = await AccountChecker(dio: dio).check(account);
    expect(expired.loginDetermined, isTrue);
    expect(expired.loggedIn, isFalse);
  });
}
