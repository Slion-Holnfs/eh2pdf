part of 'venera_library.dart';

// Only these local labels and numeric protocol codes can reach a private
// diagnostic. A server's error text can contain account or request data.
class _JmCheckInFailure extends StateError {
  _JmCheckInFailure.fromReport(Map report) : super(_describe(report));

  static String _describe(Map report) {
    final stage = report['stage'] == 'submit' ? '提交签到' : '查询签到记录';
    final reason = switch (report['reason']) {
      'login' => '请重新登录当前 JM 账号',
      'uid' => '账号缺少用户编号，请重新登录',
      'rejected' => '站点拒绝此请求',
      'network' => '未收到站点响应',
      _ => '站点返回无法识别的数据',
    };
    return [
      stage,
      reason,
      if (report['http'] case int n when n >= 100 && n <= 599) 'HTTP $n',
      if (report['code'] case int n when n >= 0 && n <= 999 && n != 200)
        'JM $n',
    ].join(' · ');
  }

  @override
  String toString() => message;
}

// JM 1.4.0 assumes data is ciphertext even for business errors, and records
// any nonempty submission message as a success. Keep the catalog's transport
// settings and decryption, but validate this pair of account requests here.
const _jmCheckInBridge = r'''
(() => {
  const source = __source;
  if (source.version !== '1.4.0' || typeof source.dailyCheckIn !== 'function' ||
      typeof source.getApiHeaders !== 'function' || typeof source.convertData !== 'function') return;
  const apiSecret = '185Hcomic3PAPP7R';
  const object = v => v !== null && typeof v === 'object' && !Array.isArray(v);
  const id = v => (typeof v === 'string' || Number.isSafeInteger(v)) && /^[1-9]\d*$/.test(String(v));
  const already = /^(?:(?:今天|今日|本日)\s*)?已(?:经|經)?[签簽]到(?:[过過])?(?:了)?[。！!]?$/;
  const login = /请先登[录入]|請先登[錄入]|未登[录錄入]|(?:login|session) expired|not logged in/i;
  const dayKey = '_eh2pdf_jm_checked_day_v1';
  // JM's monthly calendar and daily rewards use Taiwan time, independently
  // of the timezone on the device. Its rows contain day-of-month strings.
  const jmDay = ms => new Date(ms + 8*3600000).toISOString().slice(0,10);
  function calendarSigned(data, day) {
    return Array.isArray(data.record) && data.record.some(week => Array.isArray(week) &&
      week.some(cell => cell?.signed === true && Number(cell.date) === Number(day.slice(-2))));
  }
  function fail(stage, reason, http, code) {
    const error = Error(reason);
    error.report = {method:'jm_checkin_failure',stage,reason,http,code};
    error.verifyCalendar = stage === 'submit' && (reason === 'network' || reason === 'malformed' || http >= 500);
    throw error;
  }
  function checkStatus(value, stage, http, code) {
    const messages = [value.errorMsg, value.error, value.msg, value.message]
      .filter(text => typeof text === 'string');
    if (code === 401 || messages.some(text => login.test(text))) fail(stage,'login',http,code);
    if (stage === 'submit' && messages.some(text => already.test(text.trim()))) return true;
    const hasError = [value.errorMsg,value.error].some(v => v && v !== '0');
    if (hasError || ('code' in value && code !== 200)) fail(stage,'rejected',http,code);
    return false;
  }
  const apiCode = value => object(value) && /^\d{1,3}$/.test(String(value.code)) ? Number(value.code) : null;
  async function request(stage, url, form) {
    const time = Math.floor(Date.now()/1000);
    const headers = source.getApiHeaders(time);
    // The general mobile API signs daily/daily_chk with its regular API key.
    // Keep the source's client version, user agent and per-account cookie jar.
    headers.token = Convert.hexEncode(Convert.md5(Convert.encodeUtf8(time + apiSecret)));
    let response;
    try {
      response = form === undefined
        ? await Network.get(url,headers)
        : await Network.post(url,{...headers,'Content-Type':'application/x-www-form-urlencoded'},form);
    } catch (_) { fail(stage,'network'); }
    const http = response.status;
    let envelope;
    try { envelope = JSON.parse(response.body); } catch (_) {}
    const code = apiCode(envelope);
    if (http === 401 || code === 401) fail(stage,'login',http,code);
    if (http !== 200) fail(stage,'rejected',http,code);
    if (!object(envelope)) fail(stage,'malformed',http,code);
    if (checkStatus(envelope,stage,http,code)) return {already:true};
    let data = envelope.data ?? envelope;
    if (Array.isArray(data) && !data.length && ('daily_id' in envelope || 'msg' in envelope)) data = envelope;
    if (typeof data === 'string') {
      try { data = JSON.parse(source.convertData(data,time + apiSecret)); }
      catch (_) { fail(stage,'malformed',http,code); }
    }
    if (!object(data)) fail(stage,'malformed',http,code);
    if (data !== envelope && checkStatus(data,stage,http,apiCode(data))) return {already:true};
    if (stage === 'record') {
      if (!id(data.daily_id)) fail(stage,'malformed',http,code);
      const serverTime = Date.parse(response.headers?.date ?? '');
      const day = jmDay(Number.isFinite(serverTime) ? serverTime : Date.now());
      return {dailyId:data.daily_id,day,signed:calendarSigned(data,day)};
    }
    const message = typeof data.msg === 'string' ? data.msg.trim() : '';
    const reward = /^(?:(?:Jcoin|EXP)\s*[:：]?\s*\+?\d+\s*){1,2}$/i.test(message);
    if (data.status === 'ok' || (data.status == null && (reward || /^(?:[签簽]到)?成功[。！!]?$/.test(message)))) {
      return {notice:reward ? message : '签到成功'};
    }
    // An unfamiliar reward message might still describe a successful write.
    // Explicit rejections are definitive; other replies need a calendar read.
    fail(stage,data.status != null ? 'rejected' : 'malformed',http,code);
  }
  async function checkIn(automatic) {
    if (!this.isLogged) {
      if (automatic) return;
      fail('record','login');
    }
    if (this.loadData(dayKey) === jmDay(Date.now())) {
      if (!automatic) UI.showMessage('今日已签到');
      return;
    }
    const uid = this.loadData('uid');
    if (!id(uid)) fail('record','uid');
    // A setting callback skips init() so an explicit mirror change can ask
    // for confirmation. Check-in still needs the same API route as login.
    if (!automatic && this.loadSetting('refreshDomainsOnStart')) {
      try { await this.refreshApiDomains(false); }
      catch (_) { /* The restored or built-in route is still available. */ }
    }
    const base = this.baseUrl;
    const user = 'user_id=' + encodeURIComponent(uid);
    const calendar = () => request('record',base+'/daily?'+user);
    const record = await calendar();
    let notice = '今日已签到';
    if (!record.signed) {
      try {
        const result = await request('submit',base+'/daily_chk',user+'&daily_id='+encodeURIComponent(record.dailyId));
        if (!result.already) notice = result.notice;
      } catch (error) {
        // A lost or empty acknowledgement may follow a successful POST. Read
        // the calendar to confirm it; never replay the submission here.
        if (!error.verifyCalendar) throw error;
        const after = await calendar().catch(() => null);
        if (!after?.signed || after.day !== record.day || String(after.dailyId) !== String(record.dailyId)) throw error;
      }
    }
    this.saveData(dayKey,record.day);
    this.saveData('lastCheckInDate',new Date().toLocaleDateString('zh-CN'));
    if (!automatic || !record.signed) UI.showMessage(notice);
  }
  source.dailyCheckIn = async function(automatic = false) {
    try { await checkIn.call(this,automatic); }
    catch (error) {
      if (error?.report) throw Error(sdkSendMessage(error.report));
      throw error;
    }
  };
})();
''';
