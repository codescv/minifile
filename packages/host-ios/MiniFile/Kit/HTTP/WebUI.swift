import Foundation

/// Self-contained single-page web file manager served at `/` by the MiniFile
/// HTTP server. Inline CSS + vanilla JS, no external resources.
public enum WebUI {
  /// Localized HTML document mirroring the active in-app language (`zh` / `en` / `ja`).
  public static var indexHTML: String {
    html(for: L10n.currentLanguage)
  }

  /// Renders the self-contained WebUI HTML document in `language`.
  public static func html(for language: ResolvedLanguage) -> String {
    let t: (L10nKey) -> String = { L10n.tr($0, lang: language) }
    let eh: (String) -> String = escapeHTML

    let jsStrings: [String: String] = [
      "lang": language.htmlLang,
      "pcCompanion": t(.webPcCompanion),
      "errEnterPin": t(.webErrEnterPin),
      "errTooMany": t(.webErrTooManyAttempts),
      "errWrongPin": t(.webErrIncorrectPin),
      "errNet": t(.webErrNetwork),
      "errNetPhone": t(.webErrNetworkPhone),
      "errReqFailed": t(.webErrRequestFailed),
      "root": t(.root),
      "home": t(.webHome),
      "folder": t(.folder),
      "select": t(.select),
      "dlZip": t(.webDownloadAsZip),
      "dl": t(.webDownload),
      "rename": t(.rename),
      "del": t(.delete),
      "actions": t(.webActions),
      "emptyRo": t(.webFolderEmpty),
      "emptyDrop": t(.webFolderEmptyDrop),
      "ok": t(.ok),
      "cancel": t(.cancel),
      "errNameEmpty": t(.webErrNameEmpty),
      "errNameInvalid": t(.webErrNameInvalid),
      "renamedTo": t(.webRenamedTo),
      "deleteTitle": t(.webDeleteTitle),
      "deleteMsgOne": t(.webDeleteConfirmSingle),
      "deleteMsgMany": t(.webDeleteConfirmMulti),
      "deletedOne": t(.webDeletedOne),
      "deletedMany": t(.webDeletedMany),
      "newFolder": t(.webNewFolder),
      "create": t(.create),
      "folderCreated": t(.webFolderCreated),
      "itemsCount": t(.webItemsCount),
      "errReadOnly": t(.webErrReadOnly),
      "netErrShort": t(.webNetworkErrorShort),
      "uploadedOne": t(.webUploadedOne),
      "uploadedMany": t(.webUploadedMany),
      "failedSuffix": t(.webFailedSuffix),
      "uploadingProg": t(.webUploadingProgress),
      "uploadedSum": t(.webUploadedSummary),
      "waiting": t(.webWaiting),
      "done": t(.done),
      "canceled": t(.webCanceled),
      "failedPrefix": t(.webFailedPrefix),
      "dropToPrefix": t(.webDropToPrefix),
      "errDropRead": t(.webErrDropRead),
      "errAlreadyExists": t(.webErrAlreadyExists),
      "errAccessDenied": t(.webErrAccessDenied),
      "errNotAFolder": t(.webErrNotAFolder),
      "errNoSpace": t(.webErrNoSpace),
      "errNoFiles": t(.webErrNoFiles),
      "errNotFound": t(.webErrNotFound),
      "errNotEmpty": t(.webErrNotEmpty),
      "errTooLarge": t(.webErrTooLarge),
    ]

    let jsonStrings = encodeScriptJSON(jsStrings)

    return
      template
      .replacingOccurrences(of: "__HTML_LANG__", with: eh(language.htmlLang))
      .replacingOccurrences(of: "__READ_ONLY__", with: eh(t(.readOnly)))
      .replacingOccurrences(of: "__PC_COMPANION__", with: eh(t(.webPcCompanion)))
      .replacingOccurrences(of: "__LOCK__", with: eh(t(.webLock)))
      .replacingOccurrences(of: "__UPLOAD_FILES__", with: eh(t(.webUploadFiles)))
      .replacingOccurrences(of: "__UPLOAD_FOLDER__", with: eh(t(.webUploadFolder)))
      .replacingOccurrences(of: "__NEW_FOLDER__", with: eh(t(.webNewFolder)))
      .replacingOccurrences(of: "__DOWNLOAD_ZIP__", with: eh(t(.webDownloadZip)))
      .replacingOccurrences(of: "__DELETE__", with: eh(t(.delete)))
      .replacingOccurrences(of: "__REFRESH__", with: eh(t(.webRefresh)))
      .replacingOccurrences(of: "__SELECT_ALL__", with: eh(t(.webSelectAll)))
      .replacingOccurrences(of: "__COL_NAME__", with: eh(t(.webColName)))
      .replacingOccurrences(of: "__COL_SIZE__", with: eh(t(.webColSize)))
      .replacingOccurrences(of: "__COL_MODIFIED__", with: eh(t(.webColModified)))
      .replacingOccurrences(of: "__FOLDER_EMPTY__", with: eh(t(.webFolderEmpty)))
      .replacingOccurrences(of: "__DROP_PROMPT__", with: eh(t(.webDropPrompt)))
      .replacingOccurrences(of: "__UPLOADS__", with: eh(t(.webUploads)))
      .replacingOccurrences(of: "__CANCEL__", with: eh(t(.cancel)))
      .replacingOccurrences(of: "__MINIMIZE__", with: eh(t(.webMinimize)))
      .replacingOccurrences(of: "__CLOSE__", with: eh(t(.close)))
      .replacingOccurrences(of: "__OK__", with: eh(t(.ok)))
      .replacingOccurrences(of: "__ENTER_PIN__", with: eh(t(.webEnterPin)))
      .replacingOccurrences(of: "__ENTER_PIN_DESC__", with: eh(t(.webEnterPinDesc)))
      .replacingOccurrences(of: "__UNLOCK__", with: eh(t(.webUnlock)))
      .replacingOccurrences(of: "__I18N_JSON__", with: jsonStrings)
  }

  private static func escapeHTML(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
      .replacingOccurrences(of: "'", with: "&#39;")
  }

  private static func encodeScriptJSON(_ dict: [String: String]) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
      let raw = String(data: data, encoding: .utf8)
    else { return "{}" }
    return raw.replacingOccurrences(of: "</", with: "<\\/")
  }

  private static let template: String = #"""
    <!DOCTYPE html>
    <html lang="__HTML_LANG__">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
    <meta name="color-scheme" content="light dark">
    <meta name="referrer" content="no-referrer">
    <title>MiniFile</title>
    <style>
    :root{--bg:#f5f6f8;--card:#fff;--fg:#1d1f23;--mut:#6b7280;--line:#e5e7eb;--hov:#f1f5ff;--sel:#e3ecff;--acc:#2563eb;--acc2:#1d4ed8;--accfg:#fff;--dan:#dc2626;--ok:#16a34a;--warn:#b45309;--sh:0 1px 3px rgba(0,0,0,.08),0 8px 24px rgba(0,0,0,.06);--r:12px}
    @media (prefers-color-scheme:dark){:root{--bg:#0f1115;--card:#171a21;--fg:#e6e8eb;--mut:#9aa3af;--line:#272b35;--hov:#1e2430;--sel:#1d2a44;--acc:#3b82f6;--acc2:#60a5fa;--dan:#f87171;--ok:#4ade80;--warn:#fbbf24;--sh:0 1px 3px rgba(0,0,0,.4),0 8px 24px rgba(0,0,0,.3)}}
    *{box-sizing:border-box}
    [hidden]{display:none!important}
    html,body{margin:0;height:100%}
    body{background:var(--bg);color:var(--fg);font:14px/1.45 -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,"Helvetica Neue",Arial,sans-serif;-webkit-text-size-adjust:100%}
    button,input{font:inherit;color:inherit}
    a{color:inherit;text-decoration:none}
    #bar{position:fixed;top:0;left:0;height:3px;width:0;background:var(--acc);z-index:50;transition:width .3s,opacity .4s;opacity:0}
    #bar.on{opacity:1;width:70%}
    header{display:flex;align-items:center;gap:10px;padding:12px max(16px,env(safe-area-inset-left));background:var(--card);border-bottom:1px solid var(--line);position:sticky;top:0;z-index:10}
    .logo{width:34px;height:34px;border-radius:9px;background:linear-gradient(135deg,#3b82f6,#8b5cf6);display:grid;place-items:center;color:#fff;font-weight:700;font-size:17px;flex:none}
    .ttl{min-width:0;flex:1}
    .ttl h1{font-size:16px;margin:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    .ttl small{color:var(--mut);font-size:12px}
    .badge{display:inline-block;font-size:11px;font-weight:600;padding:2px 8px;border-radius:999px;background:rgba(180,83,9,.14);color:var(--warn);vertical-align:middle;margin-left:6px}
    main{max-width:1100px;margin:0 auto;padding:14px max(12px,env(safe-area-inset-left)) 120px}
    .tb{display:flex;flex-wrap:wrap;gap:8px;align-items:center;margin-bottom:12px}
    .btn{display:inline-flex;align-items:center;gap:6px;border:1px solid var(--line);background:var(--card);padding:7px 12px;border-radius:9px;cursor:pointer;white-space:nowrap;transition:background .15s,border-color .15s}
    .btn:hover:not(:disabled){background:var(--hov);border-color:var(--acc)}
    .btn:disabled{opacity:.45;cursor:default}
    .btn.pri{background:var(--acc);border-color:var(--acc);color:var(--accfg)}
    .btn.pri:hover:not(:disabled){background:var(--acc2)}
    .btn.dan{color:var(--dan)}
    .btn.dan.solid{background:var(--dan);border-color:var(--dan);color:#fff}
    .btn .i{font-size:15px;line-height:1}
    .sp{flex:1}
    .crumbs{display:flex;flex-wrap:wrap;align-items:center;gap:2px;margin:0 0 10px;font-size:15px}
    .crumbs a{padding:3px 7px;border-radius:7px;color:var(--acc)}
    .crumbs a:hover{background:var(--hov)}
    .crumbs .cur{padding:3px 7px;font-weight:600}
    .crumbs .sep{color:var(--mut)}
    .card{background:var(--card);border:1px solid var(--line);border-radius:var(--r);box-shadow:var(--sh);overflow:hidden}
    table{width:100%;border-collapse:collapse;table-layout:fixed}
    th,td{padding:9px 10px;text-align:left;border-bottom:1px solid var(--line);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    th{font-size:12px;font-weight:600;color:var(--mut);text-transform:uppercase;letter-spacing:.03em;user-select:none;background:var(--card)}
    th[data-k]{cursor:pointer}
    th[data-k]:hover{color:var(--fg)}
    th .ar{font-size:10px;margin-left:3px}
    tbody tr:last-child td{border-bottom:0}
    tbody tr:hover{background:var(--hov)}
    tbody tr.sel{background:var(--sel)}
    .c-cb{width:46px;text-overflow:clip!important}.c-size{width:96px;text-align:right}.c-date{width:180px}.c-act{width:136px;text-align:right;text-overflow:clip!important}
    td.c-size{color:var(--mut);font-variant-numeric:tabular-nums}
    td.c-date{color:var(--mut)}
    .nm{display:flex;align-items:center;gap:9px;min-width:0}
    .nm .ic{font-size:19px;flex:none;width:24px;text-align:center}
    .nm a{overflow:hidden;text-overflow:ellipsis}
    .nm a:hover{color:var(--acc);text-decoration:underline}
    .nm .sub{display:none;color:var(--mut);font-size:12px}
    .acts{display:inline-flex;gap:2px;opacity:.55;transition:opacity .15s}
    tr:hover .acts{opacity:1}
    .ib{border:0;background:transparent;cursor:pointer;width:32px;height:30px;border-radius:7px;font-size:15px}
    .ib:hover{background:var(--line)}
    input[type=checkbox]{width:16px;height:16px;accent-color:var(--acc);cursor:pointer;vertical-align:middle}
    .empty{padding:56px 16px;text-align:center;color:var(--mut)}
    .empty .big{font-size:42px;margin-bottom:6px}
    .ro .w{display:none!important}
    #drop{position:fixed;inset:0;z-index:40;background:rgba(37,99,235,.14);backdrop-filter:blur(2px);display:none;align-items:center;justify-content:center;pointer-events:none}
    #drop.on{display:flex}
    #drop div{border:3px dashed var(--acc);border-radius:20px;padding:44px 56px;background:var(--card);font-size:18px;font-weight:600;box-shadow:var(--sh);text-align:center}
    #drop .big{font-size:44px}
    #up{position:fixed;right:16px;bottom:16px;width:min(380px,calc(100vw - 32px));background:var(--card);border:1px solid var(--line);border-radius:var(--r);box-shadow:var(--sh);z-index:30;display:none;overflow:hidden}
    #up.on{display:block}
    .uh{padding:10px 12px;display:flex;align-items:center;gap:8px;border-bottom:1px solid var(--line)}
    .uh b{flex:1;font-size:13px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    .pb{height:5px;background:var(--line);border-radius:3px;overflow:hidden}
    .pb i{display:block;height:100%;width:0;background:var(--acc);transition:width .2s}
    .pb.ok i{background:var(--ok)}.pb.err i{background:var(--dan)}
    #upTot{margin:0 12px 8px}
    #upList{max-height:260px;overflow:auto}
    #up.min #upList,#up.min #upTot{display:none}
    .ui{padding:8px 12px;border-top:1px solid var(--line);display:grid;grid-template-columns:1fr auto;gap:4px 8px;align-items:center;font-size:12.5px}
    .ui .n{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .ui .s{color:var(--mut);font-size:11.5px}
    .ui .s.e{color:var(--dan)}.ui .s.k{color:var(--ok)}
    .ui .pb{grid-column:1/-1}
    #toasts{position:fixed;left:50%;bottom:20px;transform:translateX(-50%);display:flex;flex-direction:column;gap:8px;z-index:60;align-items:center;pointer-events:none;width:max-content;max-width:calc(100vw - 24px)}
    .toast{pointer-events:auto;background:#1f2937;color:#fff;padding:10px 16px;border-radius:10px;box-shadow:var(--sh);font-size:13.5px;animation:tin .2s ease-out;max-width:100%;word-break:break-word}
    .toast.err{background:#b91c1c}.toast.ok{background:#15803d}
    @keyframes tin{from{opacity:0;transform:translateY(8px)}to{opacity:1;transform:none}}
    .ov{position:fixed;inset:0;z-index:70;background:rgba(0,0,0,.45);display:none;align-items:center;justify-content:center;padding:16px}
    .ov.on{display:flex}
    .dlg{background:var(--card);border-radius:16px;box-shadow:var(--sh);width:min(400px,100%);padding:22px;border:1px solid var(--line)}
    .dlg h2{margin:0 0 8px;font-size:18px}
    .dlg p{margin:0 0 14px;color:var(--mut);word-break:break-word}
    .dlg .row{display:flex;gap:8px;justify-content:flex-end;margin-top:16px}
    .fld{width:100%;padding:10px 12px;border:1px solid var(--line);border-radius:10px;background:var(--bg);outline:none}
    .fld:focus{border-color:var(--acc);box-shadow:0 0 0 3px rgba(59,130,246,.25)}
    #login .dlg{text-align:center}
    #login .lk{font-size:40px}
    #pin{text-align:center;font-size:22px;letter-spacing:.3em}
    .lerr{color:var(--dan);min-height:20px;margin-top:8px;font-size:13px}
    @media (max-width:720px){.c-date{display:none}.lbl{display:none}.btn{padding:8px 10px}}
    @media (max-width:520px){.c-size{display:none}.nm .sub{display:block}.c-act{width:44px}.acts .x{display:none}.acts .more{display:inline-block!important}header{padding:10px 12px}main{padding:10px 8px 120px}th,td{padding:9px 6px}}
    .acts .more{display:none}
    </style>
    </head>
    <body>
    <div id="bar"></div>
    <header>
      <div class="logo">M</div>
      <div class="ttl"><h1><span id="devName">MiniFile</span><span id="roBadge" class="badge" hidden>__READ_ONLY__</span></h1><small id="devVer">__PC_COMPANION__</small></div>
      <button class="btn" id="logoutBtn" hidden title="__LOCK__"><span class="i">🔒</span><span class="lbl">__LOCK__</span></button>
    </header>
    <main>
      <div class="tb">
        <button class="btn pri w" id="upFilesBtn"><span class="i">⬆️</span><span class="lbl">__UPLOAD_FILES__</span></button>
        <button class="btn w" id="upDirBtn"><span class="i">📂</span><span class="lbl">__UPLOAD_FOLDER__</span></button>
        <button class="btn w" id="mkdirBtn"><span class="i">➕</span><span class="lbl">__NEW_FOLDER__</span></button>
        <span class="sp"></span>
        <button class="btn" id="zipBtn" disabled><span class="i">🗜️</span><span class="lbl">__DOWNLOAD_ZIP__</span><span id="zipN"></span></button>
        <button class="btn dan w" id="delBtn" disabled><span class="i">🗑️</span><span class="lbl">__DELETE__</span><span id="delN"></span></button>
        <button class="btn" id="refBtn" title="__REFRESH__"><span class="i">🔄</span><span class="lbl">__REFRESH__</span></button>
      </div>
      <input type="file" id="fileIn" multiple hidden>
      <input type="file" id="dirIn" webkitdirectory directory multiple hidden>
      <nav class="crumbs" id="crumbs"></nav>
      <div class="card">
        <table>
          <thead><tr>
            <th class="c-cb"><input type="checkbox" id="selAll" title="__SELECT_ALL__"></th>
            <th data-k="name">__COL_NAME__<span class="ar"></span></th>
            <th class="c-size" data-k="size">__COL_SIZE__<span class="ar"></span></th>
            <th class="c-date" data-k="mtime">__COL_MODIFIED__<span class="ar"></span></th>
            <th class="c-act"></th>
          </tr></thead>
          <tbody id="rows"></tbody>
        </table>
        <div class="empty" id="empty" hidden><div class="big">📭</div><div id="emptyMsg">__FOLDER_EMPTY__</div></div>
      </div>
    </main>
    <div id="drop"><div><div class="big">📥</div>__DROP_PROMPT__<br><small id="dropTo" style="color:var(--mut);font-weight:400"></small></div></div>
    <div id="up">
      <div class="uh"><b id="upTitle">__UPLOADS__</b>
        <button class="btn" id="upCancel" style="padding:4px 10px">__CANCEL__</button>
        <button class="ib" id="upMin" title="__MINIMIZE__">▾</button>
        <button class="ib" id="upClose" title="__CLOSE__">✕</button>
      </div>
      <div style="padding-top:8px" id="upTot"><div class="pb"><i id="upTotBar"></i></div></div>
      <div id="upList"></div>
    </div>
    <div id="toasts"></div>
    <div class="ov" id="dlg"><form class="dlg" id="dlgForm" autocomplete="off">
      <h2 id="dlgT"></h2><p id="dlgM"></p>
      <input class="fld" id="dlgIn" spellcheck="false">
      <div class="row"><button type="button" class="btn" id="dlgNo">__CANCEL__</button><button type="submit" class="btn pri" id="dlgOk">__OK__</button></div>
    </form></div>
    <div class="ov" id="login"><form class="dlg" id="loginForm" autocomplete="off">
      <div class="lk">🔐</div><h2>__ENTER_PIN__</h2>
      <p>__ENTER_PIN_DESC__</p>
      <input class="fld" id="pin" type="password" inputmode="numeric" autocomplete="one-time-code" maxlength="32" placeholder="••••">
      <div class="lerr" id="loginErr"></div>
      <div class="row" style="justify-content:center"><button type="submit" class="btn pri" id="loginBtn" style="min-width:140px;justify-content:center">__UNLOCK__</button></div>
    </form></div>
    <script>
    (function () {
      'use strict';
      var T = __I18N_JSON__;
      function fmt(tpl, vars) {
        return String(tpl || '').replace(/\{(\w+)\}/g, function (_, k) { return vars && vars[k] != null ? vars[k] : ''; });
      }
      var $ = function (s) { return document.querySelector(s); };
      var HDR = { 'X-Requested-With': 'MiniFile' };
      var state = { path: '/', entries: [], sort: { key: 'name', dir: 1 }, sel: new Set(), info: null, readOnly: false, loadSeq: 0 };
      var coll = new Intl.Collator(T.lang || undefined, { numeric: true, sensitivity: 'base' });

      function esc(s) {
        return String(s == null ? '' : s).replace(/[&<>"'`]/g, function (c) {
          return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;', '`': '&#96;' }[c];
        });
      }
      function encPath(p) { return encodeURIComponent(p).replace(/%2F/g, '/'); }
      function q(p) { return encodeURIComponent(p); }
      function fmtSize(n) {
        if (n == null || isNaN(n)) return '';
        if (n < 0) return '—';
        if (n < 1024) return n + ' B';
        var u = ['KB', 'MB', 'GB', 'TB'], i = -1;
        do { n /= 1024; i++; } while (n >= 1024 && i < u.length - 1);
        return (n >= 100 ? n.toFixed(0) : n >= 10 ? n.toFixed(1) : n.toFixed(2)) + ' ' + u[i];
      }
      function fmtDate(ms) {
        if (!ms) return '—';
        var d = new Date(ms);
        if (isNaN(d.getTime())) return '—';
        return d.toLocaleString(T.lang || undefined, { year: 'numeric', month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit' });
      }
      function ext(name) { var m = /\.([^.\/]+)$/.exec(name || ''); return m ? m[1].toLowerCase() : ''; }
      function icon(e) {
        if (e.isDir) return '📁';
        var m = (e.mime || '').toLowerCase(), x = ext(e.name);
        if (m.indexOf('image/') === 0 || /^(heic|heif|png|jpe?g|gif|webp|bmp|svg|tiff?)$/.test(x)) return '🖼️';
        if (m.indexOf('video/') === 0 || /^(mov|mp4|m4v|mkv|avi|webm)$/.test(x)) return '🎬';
        if (m.indexOf('audio/') === 0 || /^(mp3|m4a|aac|wav|flac|ogg|aiff?)$/.test(x)) return '🎵';
        if (m === 'application/pdf' || x === 'pdf') return '📕';
        if (/^(zip|rar|7z|tar|gz|tgz|bz2|xz|ipa|dmg)$/.test(x)) return '🗜️';
        if (/^(js|ts|swift|py|java|kt|c|cc|cpp|h|hpp|m|go|rs|rb|php|sh|json|xml|html?|css|ya?ml|toml|sql)$/.test(x)) return '💻';
        if (/^(doc|docx|pages|odt)$/.test(x)) return '📘';
        if (/^(xls|xlsx|numbers|ods|csv)$/.test(x)) return '📗';
        if (/^(ppt|pptx|key|odp)$/.test(x)) return '📙';
        if (m.indexOf('text/') === 0 || /^(txt|md|rtf|log)$/.test(x)) return '📝';
        return '📄';
      }

      /* ---------- toast / busy ---------- */
      function toast(msg, kind) {
        var t = document.createElement('div');
        t.className = 'toast' + (kind ? ' ' + kind : '');
        t.textContent = msg;
        $('#toasts').appendChild(t);
        setTimeout(function () { t.style.transition = 'opacity .3s'; t.style.opacity = '0'; setTimeout(function () { t.remove(); }, 320); }, kind === 'err' ? 5000 : 3000);
      }
      var busyN = 0;
      function busy(on) {
        busyN += on ? 1 : -1;
        var b = $('#bar');
        if (busyN > 0) { b.classList.add('on'); }
        else { busyN = 0; b.style.width = '100%'; setTimeout(function () { b.classList.remove('on'); b.style.width = ''; }, 250); }
      }

      /* ---------- login ---------- */
      var loginWaiters = null;
      function requireLogin() {
        if (!loginWaiters) {
          loginWaiters = [];
          $('#loginErr').textContent = '';
          $('#pin').value = '';
          $('#login').classList.add('on');
          setTimeout(function () { $('#pin').focus(); }, 30);
        }
        return new Promise(function (r) { loginWaiters.push(r); });
      }
      $('#loginForm').addEventListener('submit', function (ev) {
        ev.preventDefault();
        var pin = $('#pin').value.trim();
        var err = $('#loginErr'), btn = $('#loginBtn');
        if (!pin) { err.textContent = T.errEnterPin; return; }
        btn.disabled = true; err.textContent = '';
        fetch('/api/login', {
          method: 'POST', credentials: 'same-origin',
          headers: Object.assign({ 'Content-Type': 'application/json' }, HDR),
          body: JSON.stringify({ pin: pin })
        }).then(function (res) {
          return res.json().catch(function () { return {}; }).then(function (d) {
            if (res.ok && d.ok !== false) {
              $('#login').classList.remove('on');
              if (state.info) state.info.authenticated = true;
              renderHeader();
              var w = loginWaiters || []; loginWaiters = null;
              w.forEach(function (f) { f(); });
            } else if (res.status === 429 || (d && d.code === 'locked')) {
              err.textContent = T.errTooMany;
            } else {
              err.textContent = apiErrMsg(d, res.status, T.errWrongPin);
              $('#pin').select();
            }
          });
        }).catch(function () { err.textContent = T.errNet; })
          .then(function () { btn.disabled = false; });
      });

      /* ---------- api ---------- */
      var ERR_CODES = {
        bad_pin: T.errWrongPin,
        locked: T.errTooMany,
        auth_required: T.errEnterPin,
        read_only: T.errReadOnly,
        exists: T.errAlreadyExists,
        invalid_name: T.errNameInvalid,
        access_denied: T.errAccessDenied,
        traversal: T.errAccessDenied,
        not_a_directory: T.errNotAFolder,
        no_space: T.errNoSpace,
        no_files: T.errNoFiles,
        not_found: T.errNotFound,
        not_empty: T.errNotEmpty,
        too_large: T.errTooLarge
      };
      function apiErrMsg(d, status, fallback) {
        if (d && d.code && ERR_CODES[d.code]) return ERR_CODES[d.code];
        if (status === 429) return T.errTooMany;
        if (status === 507) return T.errNoSpace;
        if (status === 413) return T.errTooLarge;
        return fallback || (d && d.error) || fmt(T.errReqFailed, { status: status });
      }
      function ApiError(status, msg, code) { this.status = status; this.message = msg; this.code = code; }
      function api(method, url, body) {
        var opt = { method: method, credentials: 'same-origin', headers: Object.assign({}, HDR) };
        if (body !== undefined) { opt.headers['Content-Type'] = 'application/json'; opt.body = JSON.stringify(body); }
        busy(true);
        return fetch(url, opt).then(function (res) {
          return res.json().catch(function () { return null; }).then(function (d) {
            if (res.status === 401) { return { retry: true }; }
            if (!res.ok || (d && d.ok === false)) throw new ApiError(res.status, apiErrMsg(d, res.status), d && d.code);
            return { data: d || {} };
          });
        }, function () {
          throw new ApiError(0, T.errNetPhone);
        }).then(function (r) {
          busy(false);
          if (r.retry) return requireLogin().then(function () { return api(method, url, body); });
          return r.data;
        }, function (e) { busy(false); throw e; });
      }
      function fail(e) { toast((e && e.message) || String(e), 'err'); }

      /* ---------- header ---------- */
      function renderHeader() {
        var i = state.info || {};
        $('#devName').textContent = i.name || 'MiniFile';
        $('#devVer').textContent = 'MiniFile' + (i.version ? ' ' + i.version : '') + ' · ' + T.pcCompanion;
        document.title = (i.name ? i.name + ' — ' : '') + 'MiniFile';
        $('#roBadge').hidden = !state.readOnly;
        document.body.classList.toggle('ro', !!state.readOnly);
        $('#logoutBtn').hidden = !(i.authRequired && i.authenticated);
      }

      /* ---------- navigation / listing ---------- */
      function hashPath() {
        var h = location.hash.replace(/^#/, '');
        var p;
        try { p = decodeURIComponent(h); } catch (e) { p = h; }
        if (!p || p.charAt(0) !== '/') p = '/' + p;
        p = p.replace(/\/{2,}/g, '/');
        if (p.length > 1) p = p.replace(/\/$/, '');
        return p;
      }
      function go(p) {
        var h = '#' + encPath(p);
        if (location.hash === h) load(); else location.hash = h;
      }
      function load() {
        var p = hashPath(), seq = ++state.loadSeq;
        return api('GET', '/api/list?path=' + q(p)).then(function (d) {
          if (seq !== state.loadSeq) return;
          if (p !== state.path) state.sel.clear();
          state.path = d.path || p;
          state.entries = Array.isArray(d.entries) ? d.entries : [];
          if (typeof d.readOnly === 'boolean') state.readOnly = d.readOnly;
          var valid = new Set(state.entries.map(function (e) { return e.path; }));
          state.sel.forEach(function (s) { if (!valid.has(s)) state.sel.delete(s); });
          renderHeader();
          render();
        }).catch(function (e) {
          if (seq !== state.loadSeq) return;
          fail(e);
          if (e.status === 404 && p !== '/') go('/');
          else { state.path = p; state.entries = []; render(e.message); }
        });
      }
      window.addEventListener('hashchange', load);

      function sorted() {
        var k = state.sort.key, dir = state.sort.dir;
        return state.entries.slice().sort(function (a, b) {
          if (!!a.isDir !== !!b.isDir) return a.isDir ? -1 : 1;
          var c = 0;
          if (k === 'size') c = (a.isDir ? 0 : (a.size || 0)) - (b.isDir ? 0 : (b.size || 0));
          else if (k === 'mtime') c = (a.mtime || 0) - (b.mtime || 0);
          if (c === 0) c = coll.compare(a.name, b.name);
          return c * dir;
        });
      }
      var view = [];
      function render(errMsg) {
        var cr = ['<a href="#/" title="' + esc(T.root) + '">🏠 ' + esc(T.home) + '</a>'];
        var parts = state.path.split('/').filter(Boolean), acc = '';
        parts.forEach(function (seg, i) {
          acc += '/' + seg;
          cr.push('<span class="sep">›</span>');
          if (i === parts.length - 1) cr.push('<span class="cur">' + esc(seg) + '</span>');
          else cr.push('<a href="#' + esc(encPath(acc)) + '">' + esc(seg) + '</a>');
        });
        $('#crumbs').innerHTML = cr.join('');

        document.querySelectorAll('th[data-k]').forEach(function (th) {
          th.querySelector('.ar').textContent = th.getAttribute('data-k') === state.sort.key ? (state.sort.dir > 0 ? '▲' : '▼') : '';
        });

        view = sorted();
        var html = view.map(function (e, i) {
          var sel = state.sel.has(e.path);
          var href = e.isDir ? '#' + encPath(e.path) : '/raw?path=' + q(e.path);
          var meta = e.isDir ? T.folder : fmtSize(e.size);
          if (e.mtime) meta += ' · ' + fmtDate(e.mtime);
          return '<tr data-i="' + i + '"' + (sel ? ' class="sel"' : '') + '>' +
            '<td class="c-cb"><input type="checkbox" class="cb"' + (sel ? ' checked' : '') + ' aria-label="' + esc(T.select) + '"></td>' +
            '<td><div class="nm"><span class="ic">' + icon(e) + '</span><div style="min-width:0;overflow:hidden">' +
            '<a class="lnk" href="' + esc(href) + '"' + (e.isDir ? '' : ' target="_blank" rel="noopener"') + ' title="' + esc(e.name) + '">' + esc(e.name) + '</a>' +
            '<div class="sub">' + esc(meta) + '</div></div></div></td>' +
            '<td class="c-size">' + (e.isDir ? '—' : esc(fmtSize(e.size))) + '</td>' +
            '<td class="c-date">' + esc(fmtDate(e.mtime)) + '</td>' +
            '<td class="c-act"><span class="acts">' +
            '<button class="ib x" data-a="dl" title="' + esc(e.isDir ? T.dlZip : T.dl) + '">⬇️</button>' +
            '<button class="ib x w" data-a="ren" title="' + esc(T.rename) + '">✏️</button>' +
            '<button class="ib x w" data-a="del" title="' + esc(T.del) + '">🗑️</button>' +
            '<button class="ib more" data-a="more" title="' + esc(T.actions) + '">⋯</button>' +
            '</span></td></tr>';
        }).join('');
        $('#rows').innerHTML = html;
        var em = $('#empty');
        em.hidden = view.length > 0;
        $('#emptyMsg').textContent = errMsg ? errMsg : (state.readOnly ? T.emptyRo : T.emptyDrop);
        updateSel();
      }
      function updateSel() {
        var n = state.sel.size;
        $('#zipBtn').disabled = n === 0;
        $('#delBtn').disabled = n === 0;
        $('#zipN').textContent = n ? ' (' + n + ')' : '';
        $('#delN').textContent = n ? ' (' + n + ')' : '';
        var all = $('#selAll');
        all.checked = n > 0 && n === view.length;
        all.indeterminate = n > 0 && n < view.length;
        all.disabled = view.length === 0;
      }

      /* ---------- table events ---------- */
      document.querySelector('thead').addEventListener('click', function (ev) {
        var th = ev.target.closest('th[data-k]');
        if (!th) return;
        var k = th.getAttribute('data-k');
        if (state.sort.key === k) state.sort.dir *= -1; else { state.sort.key = k; state.sort.dir = k === 'name' ? 1 : -1; }
        render();
      });
      $('#selAll').addEventListener('change', function () {
        if (this.checked) view.forEach(function (e) { state.sel.add(e.path); }); else state.sel.clear();
        render();
      });
      $('#rows').addEventListener('click', function (ev) {
        var tr = ev.target.closest('tr[data-i]');
        if (!tr) return;
        var e = view[+tr.getAttribute('data-i')];
        if (!e) return;
        if (ev.target.classList.contains('cb')) {
          if (ev.target.checked) state.sel.add(e.path); else state.sel.delete(e.path);
          tr.classList.toggle('sel', ev.target.checked);
          updateSel();
          return;
        }
        var b = ev.target.closest('button[data-a]');
        if (b) { rowAction(b.getAttribute('data-a'), e); return; }
        if (ev.target.closest('a')) return;
        if (ev.target.closest('td.c-cb')) { var cb = tr.querySelector('.cb'); cb.click(); return; }
        if (e.isDir) go(e.path);
        else window.open('/raw?path=' + q(e.path), '_blank', 'noopener');
      });

      function download(url) {
        var a = document.createElement('a');
        a.href = url; a.download = ''; a.rel = 'noopener'; a.style.display = 'none';
        document.body.appendChild(a); a.click();
        setTimeout(function () { a.remove(); }, 100);
      }
      function zipUrl(paths) { return '/api/zip?' + paths.map(function (p) { return 'path=' + q(p); }).join('&'); }

      function rowAction(a, e) {
        if (a === 'dl') { download(e.isDir ? zipUrl([e.path]) : '/api/download?path=' + q(e.path)); }
        else if (a === 'ren') { renameEntry(e); }
        else if (a === 'del') { deletePaths([e.path], '“' + e.name + '”'); }
        else if (a === 'more') {
          var opts = [['dl', '⬇️  ' + (e.isDir ? T.dlZip : T.dl)]];
          if (!state.readOnly) { opts.push(['ren', '✏️  ' + T.rename]); opts.push(['del', '🗑️  ' + T.del]); }
          menu(e, opts);
        }
      }

      /* ---------- dialogs ---------- */
      var dlgResolve = null;
      function dialog(o) {
        $('#dlgT').textContent = o.title || '';
        $('#dlgM').textContent = o.msg || '';
        $('#dlgM').hidden = !o.msg;
        var inp = $('#dlgIn');
        inp.hidden = o.input == null;
        inp.value = o.input || '';
        var ok = $('#dlgOk');
        ok.textContent = o.ok || T.ok;
        ok.className = 'btn ' + (o.danger ? 'dan solid' : 'pri');
        $('#dlg').classList.add('on');
        setTimeout(function () {
          if (o.input != null) {
            inp.focus();
            var dot = o.selectBase ? inp.value.lastIndexOf('.') : -1;
            inp.setSelectionRange(0, dot > 0 ? dot : inp.value.length);
          } else ok.focus();
        }, 30);
        return new Promise(function (r) { dlgResolve = r; });
      }
      function closeDlg(v) {
        $('#dlg').classList.remove('on');
        var r = dlgResolve; dlgResolve = null;
        if (r) r(v);
      }
      $('#dlgForm').addEventListener('submit', function (ev) {
        ev.preventDefault();
        closeDlg($('#dlgIn').hidden ? true : $('#dlgIn').value);
      });
      $('#dlgNo').addEventListener('click', function () { closeDlg(null); });
      $('#dlg').addEventListener('click', function (ev) { if (ev.target === this) closeDlg(null); });
      document.addEventListener('keydown', function (ev) {
        if (ev.key === 'Escape' && dlgResolve) closeDlg(null);
      });
      function menu(e, opts) {
        var box = document.createElement('div');
        box.className = 'ov on';
        box.innerHTML = '<div class="dlg"><h2></h2><div class="ms" style="display:flex;flex-direction:column;gap:8px;margin-top:10px"></div>' +
          '<div class="row"><button class="btn" data-x="1">' + esc(T.cancel) + '</button></div></div>';
        box.querySelector('h2').textContent = e.name;
        var ms = box.querySelector('.ms');
        opts.forEach(function (o) {
          var b = document.createElement('button');
          b.className = 'btn' + (o[0] === 'del' ? ' dan' : '');
          b.style.justifyContent = 'flex-start';
          b.textContent = o[1];
          b.addEventListener('click', function () { box.remove(); rowAction(o[0], e); });
          ms.appendChild(b);
        });
        box.addEventListener('click', function (ev) { if (ev.target === box || ev.target.getAttribute('data-x')) box.remove(); });
        document.body.appendChild(box);
      }
      function validName(n) {
        if (!n) return T.errNameEmpty;
        if (n === '.' || n === '..' || /[\/\\\u0000]/.test(n)) return T.errNameInvalid;
        return '';
      }

      /* ---------- write actions ---------- */
      function renameEntry(e) {
        dialog({ title: T.rename, input: e.name, ok: T.rename, selectBase: !e.isDir }).then(function (v) {
          if (v == null) return;
          v = v.trim();
          if (v === e.name) return;
          var bad = validName(v); if (bad) { toast(bad, 'err'); return; }
          return api('POST', '/api/rename', { path: e.path, name: v }).then(function () {
            if (state.sel.delete(e.path)) updateSel();
            toast(fmt(T.renamedTo, { name: v }), 'ok');
            return load();
          });
        }).catch(fail);
      }
      function deletePaths(paths, label) {
        dialog({
          title: fmt(T.deleteTitle, { label: label }),
          msg: paths.length > 1 ? T.deleteMsgMany : T.deleteMsgOne,
          ok: T.del,
          danger: true
        }).then(function (v) {
          if (!v) return;
          return api('POST', '/api/delete', { paths: paths }).then(function (d) {
            paths.forEach(function (p) { state.sel.delete(p); });
            var n = d && typeof d.deleted === 'number' ? d.deleted : paths.length;
            toast(fmt(n === 1 ? T.deletedOne : T.deletedMany, { n: n }), 'ok');
            return load();
          });
        }).catch(fail);
      }
      $('#mkdirBtn').addEventListener('click', function () {
        dialog({ title: T.newFolder, input: T.newFolder, ok: T.create }).then(function (v) {
          if (v == null) return;
          v = v.trim();
          var bad = validName(v); if (bad) { toast(bad, 'err'); return; }
          return api('POST', '/api/mkdir', { path: state.path, name: v }).then(function () {
            toast(T.folderCreated, 'ok');
            return load();
          });
        }).catch(fail);
      });
      $('#delBtn').addEventListener('click', function () {
        var p = Array.from(state.sel);
        if (!p.length) return;
        var label = p.length === 1 ? '“' + p[0].split('/').pop() + '”' : fmt(T.itemsCount, { n: p.length });
        deletePaths(p, label);
      });
      $('#zipBtn').addEventListener('click', function () {
        var p = Array.from(state.sel);
        if (p.length) download(zipUrl(p));
      });
      $('#refBtn').addEventListener('click', function () { load(); });
      $('#logoutBtn').addEventListener('click', function () {
        api('POST', '/api/logout').catch(function () {}).then(function () {
          if (state.info) state.info.authenticated = false;
          state.entries = []; state.sel.clear();
          renderHeader(); render();
          load();
        });
      });

      /* ---------- uploads ---------- */
      var queue = [], pumping = false, rafPending = false, upMin = false;
      function enqueue(items) {
        if (state.readOnly) { toast(T.errReadOnly, 'err'); return; }
        if (!items.length) return;
        var dest = state.path;
        items.forEach(function (it) {
          queue.push({ file: it.file, rel: it.rel && it.rel.indexOf('/') > 0 ? it.rel : '', dest: dest, status: 'queued', loaded: 0, xhr: null, err: '' });
        });
        upMin = false;
        renderQueue();
        pump();
      }
      function uploadOne(it) {
        return new Promise(function (resolve) {
          var xhr = new XMLHttpRequest();
          it.xhr = xhr;
          xhr.open('POST', '/api/upload?path=' + q(it.dest) + '&conflict=rename');
          xhr.setRequestHeader('X-Requested-With', 'MiniFile');
          xhr.withCredentials = true;
          xhr.upload.onprogress = function (e) {
            if (e.lengthComputable && e.total > 0) {
              it.loaded = Math.min(it.file.size, it.file.size * e.loaded / e.total);
              scheduleQueue();
            }
          };
          xhr.onload = function () {
            var d = {};
            try { d = JSON.parse(xhr.responseText) || {}; } catch (e) { d = {}; }
            resolve({ status: xhr.status, data: d });
          };
          xhr.onerror = function () { resolve({ status: 0, data: { error: T.netErrShort } }); };
          xhr.onabort = function () { resolve({ status: -1, data: {} }); };
          var fd = new FormData();
          if (it.rel) fd.append('relpath', it.rel);
          fd.append('file', it.file, it.file.name);
          xhr.send(fd);
        });
      }
      function pump() {
        if (pumping) return;
        pumping = true;
        var touched = new Set(), okN = 0, errN = 0;
        function next() {
          var it = null;
          for (var i = 0; i < queue.length; i++) if (queue[i].status === 'queued') { it = queue[i]; break; }
          if (!it) {
            pumping = false;
            renderQueue();
            if (okN) {
              var msg = fmt(okN === 1 ? T.uploadedOne : T.uploadedMany, { n: okN }) + (errN ? fmt(T.failedSuffix, { n: errN }) : '');
              toast(msg, errN ? 'err' : 'ok');
            }
            if (touched.has(state.path)) load();
            return;
          }
          it.status = 'uploading'; it.loaded = 0; it.err = '';
          renderQueue();
          uploadOne(it).then(function (r) {
            it.xhr = null;
            if (r.status === 401 && it.status === 'uploading') {
              return requireLogin().then(function () { if (it.status === 'uploading') it.status = 'queued'; });
            }
            if (it.status === 'canceled' || r.status === -1) { it.status = 'canceled'; it.loaded = 0; }
            else if (r.status >= 200 && r.status < 300 && r.data.ok !== false) {
              it.status = 'done'; it.loaded = it.file.size; okN++; touched.add(it.dest);
            } else {
              it.status = 'error'; errN++;
              it.err = apiErrMsg(r.data, r.status);
              if (r.status === 403 || r.status === 507 || r.status === 413) toast(it.file.name + ': ' + it.err, 'err');
            }
          }).then(function () { renderQueue(); next(); });
        }
        next();
      }
      function scheduleQueue() {
        if (rafPending) return;
        rafPending = true;
        requestAnimationFrame(function () { rafPending = false; renderQueue(); });
      }
      function renderQueue() {
        var box = $('#up');
        if (!queue.length) { box.classList.remove('on'); return; }
        box.classList.add('on');
        box.classList.toggle('min', upMin);
        $('#upMin').textContent = upMin ? '▴' : '▾';
        var total = 0, loaded = 0, done = 0, active = 0, errs = 0, n = 0;
        queue.forEach(function (it) {
          if (it.status === 'canceled') return;
          n++;
          total += it.file.size;
          loaded += it.status === 'done' ? it.file.size : it.loaded;
          if (it.status === 'done') done++;
          if (it.status === 'error') errs++;
          if (it.status === 'queued' || it.status === 'uploading') active++;
        });
        var pct = total ? Math.floor(loaded * 100 / total) : (active ? 0 : 100);
        var title;
        if (active) title = fmt(T.uploadingProg, { cur: Math.min(done + errs + 1, n), total: n, pct: pct, loaded: fmtSize(loaded), size: fmtSize(total) });
        else title = fmt(T.uploadedSum, { done: done, total: n }) + (errs ? fmt(T.failedSuffix, { n: errs }) : '');
        $('#upTitle').textContent = title;
        $('#upTotBar').style.width = pct + '%';
        $('#upTotBar').parentNode.className = 'pb' + (!active ? (errs ? ' err' : ' ok') : '');
        $('#upCancel').hidden = !active;
        $('#upClose').hidden = !!active;
        if (upMin) return;
        var html = queue.map(function (it, i) {
          var p = it.file.size ? Math.floor(it.loaded * 100 / it.file.size) : (it.status === 'done' ? 100 : 0);
          var st, cls = '';
          if (it.status === 'queued') st = T.waiting + ' · ' + fmtSize(it.file.size);
          else if (it.status === 'uploading') st = p + '% · ' + fmtSize(it.loaded) + ' / ' + fmtSize(it.file.size);
          else if (it.status === 'done') { st = T.done + ' · ' + fmtSize(it.file.size); cls = ' k'; }
          else if (it.status === 'canceled') st = T.canceled;
          else { st = T.failedPrefix + it.err; cls = ' e'; }
          var canX = it.status === 'queued' || it.status === 'uploading';
          return '<div class="ui"><div class="n" title="' + esc(it.rel || it.file.name) + '">' + esc(it.rel || it.file.name) + '</div>' +
            (canX ? '<button class="ib" data-c="' + i + '" title="' + esc(T.cancel) + '" style="width:26px;height:24px;font-size:12px">✕</button>' : '<span></span>') +
            '<div class="s' + cls + '">' + esc(st) + '</div><span></span>' +
            (it.status === 'uploading' || it.status === 'queued' ? '<div class="pb"><i style="width:' + p + '%"></i></div>' : '') + '</div>';
        }).join('');
        $('#upList').innerHTML = html;
      }
      function cancelItem(it) {
        if (it.status === 'uploading') { it.status = 'canceled'; if (it.xhr) it.xhr.abort(); }
        else if (it.status === 'queued') it.status = 'canceled';
      }
      $('#upList').addEventListener('click', function (ev) {
        var b = ev.target.closest('button[data-c]');
        if (!b) return;
        var it = queue[+b.getAttribute('data-c')];
        if (it) { cancelItem(it); renderQueue(); }
      });
      $('#upCancel').addEventListener('click', function () { queue.forEach(cancelItem); renderQueue(); });
      $('#upClose').addEventListener('click', function () {
        queue = queue.filter(function (it) { return it.status === 'queued' || it.status === 'uploading'; });
        renderQueue();
      });
      $('#upMin').addEventListener('click', function () { upMin = !upMin; renderQueue(); });
      window.addEventListener('beforeunload', function (ev) {
        if (queue.some(function (it) { return it.status === 'queued' || it.status === 'uploading'; })) { ev.preventDefault(); ev.returnValue = ''; }
      });

      $('#upFilesBtn').addEventListener('click', function () { $('#fileIn').click(); });
      $('#upDirBtn').addEventListener('click', function () { $('#dirIn').click(); });
      $('#fileIn').addEventListener('change', function () {
        enqueue(Array.from(this.files).map(function (f) { return { file: f, rel: '' }; }));
        this.value = '';
      });
      $('#dirIn').addEventListener('change', function () {
        enqueue(Array.from(this.files).map(function (f) { return { file: f, rel: f.webkitRelativePath || '' }; }));
        this.value = '';
      });

      /* ---------- drag & drop ---------- */
      var dragN = 0;
      function hasFiles(ev) {
        var t = ev.dataTransfer && ev.dataTransfer.types;
        return !!t && Array.prototype.indexOf.call(t, 'Files') >= 0;
      }
      function showDrop(on) {
        $('#drop').classList.toggle('on', on);
        if (on) $('#dropTo').textContent = T.dropToPrefix + state.path;
      }
      window.addEventListener('dragenter', function (ev) {
        if (!hasFiles(ev) || state.readOnly) return;
        ev.preventDefault(); dragN++; showDrop(true);
      });
      window.addEventListener('dragover', function (ev) {
        if (!hasFiles(ev)) return;
        ev.preventDefault();
        ev.dataTransfer.dropEffect = state.readOnly ? 'none' : 'copy';
      });
      window.addEventListener('dragleave', function (ev) {
        if (!hasFiles(ev)) return;
        dragN = Math.max(0, dragN - 1);
        if (!dragN) showDrop(false);
      });
      window.addEventListener('drop', function (ev) {
        if (!hasFiles(ev)) return;
        ev.preventDefault(); dragN = 0; showDrop(false);
        if (state.readOnly) { toast(T.errReadOnly, 'err'); return; }
        collectDrop(ev.dataTransfer).then(enqueue).catch(function (e) { fail(new ApiError(0, T.errDropRead + ((e && e.message) || e))); });
      });
      function collectDrop(dt) {
        var out = [];
        var items = dt.items ? Array.from(dt.items) : [];
        var roots = items.map(function (it) { return it.kind === 'file' && it.webkitGetAsEntry ? it.webkitGetAsEntry() : null; }).filter(Boolean);
        if (!roots.length) {
          Array.from(dt.files || []).forEach(function (f) { out.push({ file: f, rel: '' }); });
          return Promise.resolve(out);
        }
        function walk(entry) {
          if (entry.isFile) {
            return new Promise(function (res, rej) { entry.file(res, rej); }).then(function (f) {
              out.push({ file: f, rel: (entry.fullPath || f.name).replace(/^\/+/, '') });
            });
          }
          if (entry.isDirectory) {
            var reader = entry.createReader();
            var readAll = function () {
              return new Promise(function (res, rej) { reader.readEntries(res, rej); }).then(function (batch) {
                if (!batch.length) return;
                return batch.reduce(function (p, e) { return p.then(function () { return walk(e); }); }, Promise.resolve()).then(readAll);
              });
            };
            return readAll();
          }
          return Promise.resolve();
        }
        return roots.reduce(function (p, e) { return p.then(function () { return walk(e); }); }, Promise.resolve()).then(function () { return out; });
      }

      /* ---------- boot ---------- */
      fetch('/api/info', { credentials: 'same-origin', headers: HDR })
        .then(function (r) { return r.json(); })
        .then(function (d) { state.info = d || {}; state.readOnly = !!state.info.readOnly; })
        .catch(function () { state.info = {}; })
        .then(function () { renderHeader(); return load(); });
    })();
    </script>
    </body>
    </html>
    """#
}
