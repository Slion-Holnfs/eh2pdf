import 'dart:convert';

import '../services/browser_login_snapshot.dart';

/// Android and WebView2 return the immediate result of evaluateJavascript.
/// Leave the asynchronous result on the document and read it in a second call.
String startWnacgLoginProbe(String origin, int id) =>
    '$_probe(${jsonEncode(origin)}, $id, ${jsonEncode([wnacgMemberControls, wnacgLoginForm, wnacgFolderOptions])})';

String readWnacgLoginProbe(String origin, int id) =>
    'location.origin === ${jsonEncode(origin)} && window.__eh2pdfWnacgProbe '
    '&& window.__eh2pdfWnacgProbe.id === $id ? window.__eh2pdfWnacgProbe.state : "gone"';

const _probe = r'''
((origin, id, [memberControls, loginForm, folderOptions]) => {
  if (location.origin !== origin) return 'gone';
  if (typeof AbortController !== 'function' || typeof fetch !== 'function') return 'unknown';
  const result = window.__eh2pdfWnacgProbe = {id, state:'pending'};
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 5500);
  async function check(path) {
    const response = await fetch(path, {
      credentials:'same-origin', mode:'same-origin', cache:'no-store',
      signal:controller.signal
    });
    const url = new URL(response.url);
    if (url.origin !== origin) return 'unknown';
    if (response.status === 401 || url.pathname.startsWith('/users-login')) return 'guest';
    if (!response.ok || url.pathname !== path) return 'unknown';
    const doc = new DOMParser().parseFromString(await response.text(), 'text/html');
    if (/[沒没]有[權权]限.{0,12}登[錄录陸陆]/.test(doc.body.textContent)) return 'guest';
    if (doc.querySelector(memberControls)) return 'member';
    // The catalog folder picker also renders unnamed selects on some layouts.
    if (doc.querySelector(loginForm)) return 'guest';
    if (path.startsWith('/users-addfav-') && /收藏/.test(doc.body.textContent) &&
        doc.querySelector(folderOptions)) return 'member';
    for (const item of doc.querySelectorAll('[href*="users-logout"], [onclick*="users-logout"]')) {
      const href = item.getAttribute('href') || '';
      if (href && !/^javascript:/i.test(href)) {
        try {
          const link = new URL(href, response.url);
          if (link.origin === origin && link.pathname === '/users-logout.html') return 'member';
        } catch (_) {}
      }
      const action = item.getAttribute('onclick') || (/^javascript:/i.test(href) ? href : '');
      if (/["']\/users-logout\.html(?:[?#][^"']*)?["']/.test(action)) return 'member';
    }
    return 'unknown';
  }
  (async () => {
    try {
      let guest = false;
      for (const path of ['/users-users_fav.html', '/users-addfav-id-210814.html']) {
        const state = await check(path);
        if (state === 'member') { result.state = state; return; }
        if (state === 'guest') guest = true;
      }
      result.state = guest ? 'guest' : 'unknown';
    } catch (_) {
      // Navigation, browser challenges and transport errors establish no state.
    } finally {
      clearTimeout(timeout);
      if (result.state === 'pending') result.state = 'unknown';
    }
  })();
  return 'pending';
})
''';
