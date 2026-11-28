part of 'venera_library.dart';

class _JmCheckInFailure extends StateError {
  _JmCheckInFailure.fromReport(Map report)
    : diagnosticMessage = _describe(report, forLog: true),
      super(_describe(report));

  // The account screen can explain a refusal in the site's own words. Only
  // local labels and protocol codes may be written to a private diagnostic.
  final String diagnosticMessage;

  static String _describe(Map report, {bool forLog = false}) {
    final stage = report['stage'] == 'submit' ? '提交签到' : '查询签到记录';
    final reason = switch (report['reason']) {
      'login' => '请重新登录当前 JM 账号',
      'uid' => '账号缺少用户编号，请重新登录',
      'empty' => '站点未返回签到数据，请打开 JM 官方客户端核对账号状态',
      'restricted' when !forLog => 'JM 站点提示账号受限',
      'restricted' when report['inactive'] == true =>
        'JM 站点提示账号因长期未登录而受限，请前往官方客户端核对账号状态。',
      'restricted' => 'JM 站点明确提示账号受限',
      'rejected' => '站点拒绝此请求',
      'network' => '未收到站点响应',
      _ => '站点返回无法识别的数据',
    };
    return [
      stage,
      reason,
      if (report['detail'] case final String detail
          when !forLog && report['reason'] == 'restricted' && detail.isNotEmpty)
        diagnosticText(detail, limit: 280)
            .replaceAll(RegExp(r'[\u202a-\u202e\u2066-\u2069]'), '')
            .replaceAll(RegExp(r'\s+'), ' '),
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
  const empty = v => v == null || (typeof v === 'string' && !v.trim()) ||
    (Array.isArray(v) && v.length === 0) || (object(v) && Object.keys(v).length === 0);
  const restrictedZh = /(?:[帐账帳賬][户戶号號]|用[户戶]|[会會][员員]|您|你)(?:因[^。！？!?\n]{1,64}?(?=已|被|遭|受))?[，,\s]*(?:目前|已[经經]?|被|遭(?:到)?|[暂暫][时時]|永久|[处處][于於]|受到?)*(?:受限|限制|[冻凍][结結]|[锁鎖]定|封(?:禁|[锁鎖号號]|停)|停[权權用]|禁用|禁止(?:登[录錄入]|[签簽]到))/;
  const restrictedEn = /\b(?:account|user)\s+(?:(?:is|was|has been|temporarily|permanently|currently)\s+)*(?:restricted|suspended|locked|blocked|disabled|banned)\b/i;
  const inactive = /(?:[长長]期|[长長][时時][间間]|太久|[过過]久|久)\s*[未没沒](?:有)?登[录錄入陸陆]|\b(?:due to|for)\s+(?:prolonged\s+)?inactivity\b/i;
  const dayKey = '_eh2pdf_jm_checked_day_v1';
  // JM's monthly calendar and daily rewards use Taiwan time, independently
  // of the timezone on the device. Its rows contain day-of-month strings.
  const jmDay = ms => new Date(ms + 8*3600000).toISOString().slice(0,10);
  function calendarSigned(data, day) {
    return Array.isArray(data.record) && data.record.some(week => Array.isArray(week) &&
      week.some(cell => cell?.signed === true && Number(cell.date) === Number(day.slice(-2))));
  }
  function fail(stage, reason, http, code, detail) {
    const error = Error(reason);
    error.report = {
      method:'jm_checkin_failure', stage, reason, http, code, detail,
      inactive: Boolean(detail && inactive.test(detail))
    };
    error.verifyCalendar = stage === 'submit' && (reason === 'network' || reason === 'malformed' ||
      reason === 'empty' || (reason === 'rejected' && http >= 500));
    throw error;
  }
  function statesRestriction(message) {
    return message.split(/[。！？!?；;\n]/).some(sentence => {
      // A conditional help message or a lifted restriction describes no current block.
      const [statement] = sentence.split(/(?:^|[：:，,])\s*(?:如果|假如|若|if\b)/i,1);
      if (/(?:限制|封禁|[冻凍][结結])(?:[现現]已|已[经經]?)?解除|已解除[^，,。]{0,12}限制/.test(statement)) return false;
      if (/(?:未|[没沒]有)(?:被|遭到?|受)?(?:限制|封禁|[冻凍][结結])/.test(statement)) return false;
      if (restrictedZh.test(statement) || restrictedEn.test(statement) ||
          /已(?:限制|封禁|[冻凍][结結]|停用)(?:了)?(?:您|你|[该該]|此)的?[帐账帳賬][户戶号號]/.test(statement)) return true;
      // Some replies put the inactivity reason between the account and the action.
      return inactive.test(statement) && /[帐账帳賬][户戶号號]/.test(statement) &&
        /(?:已被?|遭到?|被|受)(?:限制|[冻凍][结結]|封禁|停用)/.test(statement);
    });
  }
  function restrictionDetail(envelope, data) {
    const fields = [...new Set([envelope, data, envelope?.error, data?.error].filter(object))];
    function text(value) {
      if (typeof value !== 'string') return '';
      const excerpt = value.slice(0,512).trim();
      return /^[\[{]/.test(excerpt) || /<[!/a-z][^>]*>/i.test(excerpt) ? '' : excerpt;
    }
    const messages = fields.flatMap(v =>
      [v.errorMsg, v.error, v.msg, v.message, v.reason, v.detail].map(text)).filter(Boolean);
    const match = [...messages, text(data)].find(statesRestriction);
    const status = /^(?:restricted|banned|suspended|locked|blocked|disabled)$/i;
    const accountCode = /^account[_-](?:restricted|banned|suspended|locked|blocked|disabled)$/i;
    const flagged = fields.some(v => status.test(text(v.account_status ?? v.accountStatus)) ||
      [v.status, v.code, v.error_code].some(code => accountCode.test(text(code))));
    if (!match && !flagged) return null;
    const reasons = fields.flatMap(v => [text(v.reason), text(v.detail)]).filter(Boolean);
    const useful = messages.filter(m => !/^(?:ok|success|error|fail(?:ed)?)$/i.test(m));
    const primary = match || reasons[0] || useful[0] || '';
    const extra = [...reasons,...useful].find(m => !primary.includes(m));
    return extra ? primary+' · '+extra : primary;
  }
  function checkStatus(value, stage, http, code) {
    const messages = [value.errorMsg, value.error, value.msg, value.message]
      .filter(text => typeof text === 'string');
    if (code === 401 || messages.some(text => login.test(text))) fail(stage,'login',http,code);
    if (stage === 'submit' && messages.some(text => already.test(text.trim()))) return true;
    const hasError = [value.errorMsg,value.error].some(v => v && v !== '0');
    const refused = typeof value.status === 'string' && /^(?:error|fail|failed|denied)$/i.test(value.status);
    if (hasError || ('code' in value && code !== 200) || refused) {
      fail(stage,'rejected',http,code);
    }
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
    let envelope = response.body;
    try { envelope = JSON.parse(response.body); } catch (_) { /* May be a plain-text error. */ }
    const code = apiCode(envelope);
    let data = object(envelope) && 'data' in envelope ? envelope.data : envelope;
    if (object(envelope) && typeof data === 'string' && data.trim()) {
      try {
        const value = data.trim();
        data = JSON.parse(/^[\[{]/.test(value) ? value : source.convertData(value,time + apiSecret));
      }
      catch (_) { /* A plain-text refusal or malformed ciphertext is still distinguishable. */ }
    }
    const detail = restrictionDetail(envelope,data);
    if (detail !== null) {
      const siteCode = code != null && code !== 200 ? code : apiCode(data) ?? code;
      fail(stage,'restricted',http,siteCode,detail);
    }
    if (http === 401 || code === 401) fail(stage,'login',http,code);
    if (http !== 200) fail(stage,'rejected',http,code);
    if (object(envelope) && checkStatus(envelope,stage,http,code)) return {already:true};
    if (empty(data)) {
      // Some responses put the actual result next to data. A transport-level
      // "ok" alone is not a check-in acknowledgement.
      const msg = typeof envelope?.msg === 'string' ? envelope.msg.trim() : '';
      const genericAck = /^(?:ok|success|(?:[请請]求|操作)?成功)[。！!]?$/i;
      const resultAtTop = object(envelope) && ('daily_id' in envelope || (msg && !genericAck.test(msg)));
      if (!resultAtTop) fail(stage,'empty',http,code);
      data = envelope;
    }
    if (!object(data)) fail(stage,'malformed',http,code);
    if (data !== envelope && checkStatus(data,stage,http,apiCode(data))) return {already:true};
    if (Object.entries(data).every(([key,value]) => key === 'code' ||
        (['msg','message','error','errorMsg'].includes(key) && empty(value)))) fail(stage,'empty',http,code);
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
        const after = await calendar().catch(recheck => {
          if (['restricted','login'].includes(recheck?.report?.reason)) throw recheck;
          return null;
        });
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
      if (!error?.report) throw error;
      const message = sdkSendMessage(error.report);
      const reason = error.report.reason;
      if (automatic && (reason === 'restricted' || reason === 'empty')) {
        const day = jmDay(Date.now());
        const key = '_eh2pdf_jm_notice_day_' + reason;
        if (this.loadData(key) !== day) {
          sdkSendMessage({method:'daily_notice',message});
          this.saveData(key,day);
        }
      }
      throw Error(reason);
    }
  };
})();
''';
