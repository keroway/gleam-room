import gleamroom/client_js

/// The minimal browser client for manually exercising room join/presence
/// and buzzer behavior end to end.
///
/// This is deliberately a single static HTML document with inline CSS/JS,
/// no frontend build tool or framework. It only speaks the wire protocol
/// documented in `docs/mvp.md`; it holds no room-domain logic of its own.
/// JS shared with the Planning Poker page is spliced in from `client_js`.
pub fn index_html() -> String {
  "<!doctype html>
<html lang=\"ja\">
<head>
<meta charset=\"utf-8\">
<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">
<title>gleam-room 早押し</title>
<style>
  :root { color-scheme: light dark; font-family: system-ui, sans-serif; }
  /* display を指定した要素でも hidden 属性で確実に隠す。 */
  [hidden] { display: none !important; }
  body { margin: 0 auto; max-width: 40rem; padding: 1rem; line-height: 1.5; }
  h1 { font-size: 1.4rem; margin: 0 0 0.5rem; }
  h2 { font-size: 1.1rem; margin: 1rem 0 0.5rem; }
  form { margin: 0 0 1rem; }
  fieldset { display: flex; gap: 0.5rem; flex-wrap: wrap; align-items: end; }
  label { display: flex; flex-direction: column; flex: 1 1 12rem; min-width: 0; }
  /* 16px 未満だと iOS Safari が入力時に画面を拡大する。 */
  input, button { font-size: 1rem; }
  input { padding: 0.5rem; min-width: 0; }
  button { padding: 0.5rem 1rem; min-height: 2.75rem; }
  #room-id { text-transform: uppercase; }
  #status { min-height: 1.5em; font-weight: bold; }
  #status[data-state=\"connected\"] { color: green; }
  #status[data-state=\"disconnected\"],
  #status[data-state=\"resume-failed\"],
  #status[data-state=\"replaced\"],
  #status[data-state=\"outdated\"] { color: crimson; }
  #invite { border: 1px solid currentColor; border-radius: 0.5rem; padding: 0 1rem 1rem; }
  #invite-code { font-size: 1.6rem; letter-spacing: 0.15em; font-family: ui-monospace, monospace; }
  #invite-url { width: 100%; box-sizing: border-box; }
  /* QR は暗いテーマでも白地に黒で描く（読み取り機が前提にする向き）。 */
  #invite-qr svg { display: block; width: min(16rem, 100%); height: auto; margin-top: 0.5rem; }
  #buzz {
    display: block;
    width: 100%;
    min-height: 7rem;
    margin: 1rem 0;
    font-size: 2rem;
    font-weight: bold;
    /* 連打してもダブルタップ拡大にならないようにする。 */
    touch-action: manipulation;
  }
  #buzz:disabled { opacity: 0.5; }
  #phase { font-size: 1.6rem; font-weight: bold; margin: 0.5rem 0; }
  #phase[data-phase=\"open\"] { color: green; }
  #phase[data-phase=\"locked\"] { color: darkorange; }
  #notice { min-height: 1.5em; }
  #host-panel { border: 2px solid currentColor; border-radius: 0.5rem; padding: 0 1rem 1rem; }
  #host-panel .controls { display: flex; flex-wrap: wrap; gap: 0.5rem; }
  #host-panel .controls button { flex: 1 1 9rem; }
  #host-panel select { font-size: 1rem; padding: 0.5rem; }
  /* 会場表示（#768）。離れた席からも読めるよう大きく出し、操作部品は出さない。 */
  body.display-mode { max-width: none; }
  body.display-mode #phase { font-size: 4rem; text-align: center; }
  body.display-mode #buzzes { font-size: 2.5rem; }
  body.display-mode #participant-count { font-size: 1.5rem; }
  #judge-controls button { flex: 1 1 7rem; font-weight: bold; }
  /* 順位は「1位」と本文に書くので、リストの番号は出さない。 */
  #ranking { font-size: 1.1rem; list-style: none; padding-left: 0; }
  #history button { margin-left: 0.5rem; min-height: 2.25rem; padding: 0.25rem 0.75rem; }
  #export { border: 1px solid currentColor; border-radius: 0.5rem; padding: 0 1rem 1rem; margin-top: 1rem; }
  #export-csv { display: inline-block; padding: 0.5rem 1rem; }
  #results-text { width: 100%; box-sizing: border-box; font-size: 0.9rem; }
  body.display-mode #ranking { font-size: 2rem; }
  #participants { padding-left: 1.2rem; }
  #log {
    height: 12rem;
    overflow-y: auto;
    border: 1px solid currentColor;
    padding: 0.5rem;
    font-family: ui-monospace, monospace;
    font-size: 0.85rem;
  }
</style>
</head>
<body>
<h1>gleam-room 早押し</h1>
<p><a href=\"/poker\">Planning Poker</a></p>

<div id=\"entry\">
<form id=\"create-form\">
  <h2>部屋を作る</h2>
  <p>部屋を作ると、参加者に配る招待URLとQRコードが表示されます。</p>
  <fieldset>
    <label>あなたの名前 <input id=\"create-name\" required autocomplete=\"off\" placeholder=\"例: 司会\" maxlength=\"64\"></label>
    <button type=\"submit\" id=\"create\">部屋を作る</button>
  </fieldset>
</form>

<form id=\"join-form\">
  <h2 id=\"join-heading\">部屋コードで参加</h2>
  <fieldset>
    <label id=\"room-label\">部屋コード <input id=\"room-id\" required autocomplete=\"off\" autocapitalize=\"characters\" placeholder=\"例: K7M2QX\" maxlength=\"64\"></label>
    <label>あなたの名前 <input id=\"display-name\" required autocomplete=\"off\" placeholder=\"例: さくら\" maxlength=\"64\"></label>
    <button type=\"submit\" id=\"join\">参加する</button>
  </fieldset>
</form>
</div>

<p id=\"status\" role=\"status\" aria-live=\"polite\" data-state=\"disconnected\">未接続</p>

<p id=\"phase\" aria-live=\"polite\" hidden></p>
<p id=\"notice\" role=\"status\" aria-live=\"polite\"></p>

<p id=\"player-help\" hidden>司会が受付を始めたら BUZZ を押してください。一番早く押した人が回答者です。同じ押した順に加われるのは1回だけです。司会が受付し直したときは、誤答した人を除いてもう一度押せます。</p>
<button id=\"buzz\" disabled>BUZZ</button>

<section id=\"host-panel\" hidden aria-labelledby=\"host-heading\">
  <h2 id=\"host-heading\">司会の操作</h2>
  <div class=\"controls\" id=\"judge-controls\">
    <button type=\"button\" id=\"judge-correct\" disabled>正解</button>
    <button type=\"button\" id=\"judge-incorrect\" disabled>誤答</button>
    <button type=\"button\" id=\"next-candidate\" disabled>次の候補へ</button>
    <button type=\"button\" id=\"reopen\" disabled>受付し直す</button>
  </div>
  <p>問題を読み上げたら「受付開始」。最初に押した人が回答者になります。その後も受付は続き、後から押した人は次の候補として押した順に加わります。答えが出たら「次の問題へ」。誰も答えられないときは「この問題を閉じる」。</p>
  <div class=\"controls\">
    <button type=\"button\" id=\"open-acceptance\" disabled>受付開始</button>
    <button type=\"button\" id=\"close-acceptance\" disabled>受付を止める</button>
    <button type=\"button\" id=\"skip\" disabled>この問題を閉じる</button>
    <button type=\"button\" id=\"next-question\" disabled>次の問題へ</button>
  </div>
  <p><a id=\"display-link\" target=\"_blank\" rel=\"noopener\">会場表示を開く</a>（プロジェクタや大きな画面に映す用。操作はできません）</p>
  <p>
    <label>司会を渡す相手 <select id=\"transfer-target\"></select></label>
    <button type=\"button\" id=\"transfer-host\" disabled>司会を渡す</button>
  </p>
  <p><button type=\"button\" id=\"end-session\" disabled>部屋を終了する</button></p>
</section>

<p><button id=\"leave\" disabled>退出する</button></p>

<section id=\"invite\" hidden aria-labelledby=\"invite-heading\">
  <h2 id=\"invite-heading\">参加者を招待する</h2>
  <p>部屋コード <span id=\"invite-code\"></span></p>
  <label>招待URL <input id=\"invite-url\" readonly></label>
  <p><button type=\"button\" id=\"copy-invite\">招待URLをコピー</button> <span id=\"copy-result\" role=\"status\" aria-live=\"polite\"></span></p>
  <div id=\"invite-qr\" role=\"img\" aria-label=\"招待URLのQRコード\"></div>
  <p><span id=\"invite-qr-hint\">スマホのカメラでQRコードを読み取るか、招待URLを送ってください。</span>招待から入った人は名前を入れるだけで参加できます。</p>
</section>

<p id=\"display-help\" hidden>この画面は会場のスクリーン用です。操作はできません。</p>
<p><button type=\"button\" id=\"display-retry\" hidden>もう一度接続する</button></p>

<h2>参加者 <span id=\"participant-count\"></span></h2>
<ul id=\"participants\"></ul>

<h2>押した順</h2>
<ol id=\"buzzes\"></ol>

<section id=\"results\" hidden aria-labelledby=\"results-heading\">
  <h2 id=\"results-heading\">得点</h2>
  <ol id=\"ranking\"></ol>
  <details>
    <summary>問題ごとの結果</summary>
    <ul id=\"history\"></ul>
  </details>
  <div id=\"export\" hidden>
    <p id=\"export-retained\" hidden></p>
    <p>結果はサーバーに保存されません。部屋を終了しても見られますが、全員が退出するかサーバーが再起動すると消えます。終わったらすぐに保存してください。</p>
    <p><a id=\"export-csv\" download=\"gleam-room-results.csv\">CSVで保存</a> <button type=\"button\" id=\"copy-results\">結果をコピー</button> <span id=\"export-result\" role=\"status\" aria-live=\"polite\"></span></p>
    <textarea id=\"results-text\" readonly rows=\"6\" aria-label=\"結果（コピー用）\"></textarea>
  </div>
</section>

<details>
  <summary>接続ログ（不具合の調査用）</summary>
  <div id=\"log\"></div>
</details>

<script>
(() => {
  const entryEl = document.getElementById(\"entry\");
  const createForm = document.getElementById(\"create-form\");
  const createNameInput = document.getElementById(\"create-name\");
  const createButton = document.getElementById(\"create\");
  const joinForm = document.getElementById(\"join-form\");
  const joinHeading = document.getElementById(\"join-heading\");
  const roomLabel = document.getElementById(\"room-label\");
  const roomInput = document.getElementById(\"room-id\");
  const nameInput = document.getElementById(\"display-name\");
  const joinButton = document.getElementById(\"join\");
  const statusEl = document.getElementById(\"status\");
  const inviteEl = document.getElementById(\"invite\");
  const inviteCodeEl = document.getElementById(\"invite-code\");
  const inviteUrlInput = document.getElementById(\"invite-url\");
  const copyButton = document.getElementById(\"copy-invite\");
  const copyResultEl = document.getElementById(\"copy-result\");
  const inviteQrEl = document.getElementById(\"invite-qr\");
  const inviteQrHintEl = document.getElementById(\"invite-qr-hint\");
  const buzzButton = document.getElementById(\"buzz\");
  const leaveButton = document.getElementById(\"leave\");
  const phaseEl = document.getElementById(\"phase\");
  const noticeEl = document.getElementById(\"notice\");
  const playerHelpEl = document.getElementById(\"player-help\");
  const displayHelpEl = document.getElementById(\"display-help\");
  const displayRetryButton = document.getElementById(\"display-retry\");
  const participantCountEl = document.getElementById(\"participant-count\");
  const hostPanel = document.getElementById(\"host-panel\");
  const openButton = document.getElementById(\"open-acceptance\");
  const closeButton = document.getElementById(\"close-acceptance\");
  const skipButton = document.getElementById(\"skip\");
  const nextQuestionButton = document.getElementById(\"next-question\");
  const displayLink = document.getElementById(\"display-link\");
  const transferSelect = document.getElementById(\"transfer-target\");
  const transferButton = document.getElementById(\"transfer-host\");
  const endButton = document.getElementById(\"end-session\");
  const judgeCorrectButton = document.getElementById(\"judge-correct\");
  const judgeIncorrectButton = document.getElementById(\"judge-incorrect\");
  const nextCandidateButton = document.getElementById(\"next-candidate\");
  const reopenButton = document.getElementById(\"reopen\");
  const resultsEl = document.getElementById(\"results\");
  const rankingEl = document.getElementById(\"ranking\");
  const historyEl = document.getElementById(\"history\");
  const exportEl = document.getElementById(\"export\");
  const exportRetainedEl = document.getElementById(\"export-retained\");
  const exportCsvLink = document.getElementById(\"export-csv\");
  const copyResultsButton = document.getElementById(\"copy-results\");
  const exportResultEl = document.getElementById(\"export-result\");
  const resultsTextEl = document.getElementById(\"results-text\");
  const participantsEl = document.getElementById(\"participants\");
  const buzzesEl = document.getElementById(\"buzzes\");
  const logEl = document.getElementById(\"log\");

  let socket = null;
  let participants = new Map();
  let buzzes = [];
  let selfId = null;
  let isConnected = false;
  // 受付の段階と自分の役割（#768）。どちらもサーバの state と通知だけで決める。
  // 画面のボタンを隠すのは操作の案内で、権限はサーバが確かめる。
  let phase = null;
  let selfRole = null;
  // 判定（#769）。回答者・この問題で誤答になった人・会の全判定は、どれも
  // サーバの state と通知だけで決める。得点と順位は results から数える。
  let answererId = null;
  // 回答者なしになった理由（\"left\"、\"incorrect\"、\"host\"、#820・#827）。通知で見た場合だけ
  // 分かり、state（途中参加・再同期）からは分からないので null。
  let noAnswererReason = null;
  let excluded = [];
  let results = [];
  // 終了時点の参加者（司会を除く）。終了後の順位はここから作り、退出で
  // 変わらないようにする（#843）。終了前は null。
  let finalPlayers = null;
  // 司会が今の問題を閉じた（#847）。誰も押していないと押順では見分けられない。
  let questionClosed = false;
  // 受信済みの終了結果（#821）。切断や復帰失敗の後も書き出せるように、
  // このページにだけ残す。終了していない結果は残さない。
  let finishedExport = null;
  // 訂正したばかりの記録（\"round:participant\" → timer）。訂正の通知が届くと
  // ボタンが逆向き（「誤答に訂正」など）に変わるので、連打の2回目で訂正を
  // 取り消さないよう、しばらくその記録の訂正を押せなくする（#769）。
  const CORRECTION_HOLD_MS = 1500;
  const correctionHolds = new Map();
  // 「部屋を終了する」は取り消せないので、2回押して確定する。
  let endArmed = false;
  // 「次の問題へ」を短く2回押すと、1回目の round_reset が2回目より先に届いた
  // 場合に2回目が新しい問題を名指しして、問題が2つ進む。問題が変わった直後は
  // しばらく押せなくする（#768）。
  const NEXT_QUESTION_HOLD_MS = 1000;
  let nextQuestionHoldTimer = null;
  // サーバ権威の状態の位置（#765）。通知は room_instance_id が一致し、
  // revision がちょうど次のものだけを適用する。内容を比べて新旧を推測しない。
  let instanceId = null;
  let revision = 0;
  let roundId = null;
  let syncRequested = false;
  // 送った sync の request_id。拒否（rate_limited など）の応答を見分け、
  // 間隔を広げながら上限回数まで取り直す。state を受け取れば回数を戻す。
  // レート制限の窓は30秒（ws_guard の heartbeat 窓）なので、最後の再試行は
  // 最初の拒否から30秒以上後になるようにし、窓の回復後に必ず1回は試す。
  const SYNC_RETRY_DELAYS_MS = [2000, 8000, 32000];
  let syncRequestId = null;
  let syncRetries = 0;
  let syncRetryTimer = null;
  // 応答待ちの buzz/reset（request_id → 内容）。直接応答（reply）で解決する。
  // 切断で破棄し、上限を超えたら古いものから捨てる。
  const MAX_PENDING_REQUESTS = 16;
  let pending = new Map();
  // 作成（create）を送って、部屋コード付きの state を待っている間だけ
  // { displayName } を持つ（#767）。
  let pendingCreate = null;
  let nextRequestId = 1;

  const PROTOCOL_VERSION = 2;
  const PHASES = [\"waiting\", \"open\", \"locked\", \"finished\"];
  // サーバは空のパス要素を無視してルーティングするので、招待と会場表示の
  // 判定も同じ分解結果を使う（末尾や途中の連続する / を含む。#855）。
  const pathSegments = (location.pathname ?? \"\").split(\"/\").filter((s) => s !== \"\");
  // /r/部屋コード/display で開いた会場表示（#768）。
  const displayMode =
    pathSegments.length === 3 && pathSegments[0] === \"r\" && pathSegments[2] === \"display\";
  const WS_PATH = \"/ws\";
  // このタブで参加した部屋と resume token（#766）。タブ単位の sessionStorage に
  // 置くので、再読み込みでは同じ参加者に戻り、新しいタブは別の人として参加する。
  // 保存できない環境（プライベートモード等）では再読み込みで新規参加になる。
  const RESUME_KEY = \"gleamroom.buzzer.resume\";
  // 同じページで受け取った参加情報のメモリー上の写し（#792）。sessionStorage に
  // 書けない環境でも、再読み込みをまたがない自動再接続では resume で戻れる。
  let memoryResume = null;

  // サーバーは部屋コードを trim して大文字化する。保存値・比較も同じ規則にそろえ、
  // 小文字で保存済みの参加も同じ部屋として扱う（#804）。
  function normalizeRoomId(roomId) {
    return roomId.trim().toUpperCase();
  }

  function loadResume() {
    const saved = loadResumeRaw();
    return saved === null ? null : { ...saved, room_id: normalizeRoomId(saved.room_id) };
  }

  function loadResumeRaw() {
    // 同じページで取得した参加情報を優先する。保存に失敗したとき、別の部屋の
    // 古い保存値で新規参加に戻らないため（#796）。ページ初期化時は null なので保存値を使う。
    if (memoryResume !== null) return memoryResume;
    try {
      const saved = JSON.parse(sessionStorage.getItem(RESUME_KEY) ?? \"null\");
      if (
        saved !== null &&
        typeof saved === \"object\" &&
        typeof saved.room_id === \"string\" &&
        typeof saved.display_name === \"string\" &&
        typeof saved.room_instance_id === \"string\" &&
        typeof saved.resume_token === \"string\"
      ) {
        return saved;
      }
    } catch (_) {}
    return null;
  }

  function saveResume(saved) {
    memoryResume = saved;
    try {
      sessionStorage.setItem(RESUME_KEY, JSON.stringify(saved));
    } catch (_) {}
  }

  function clearResume() {
    memoryResume = null;
    try {
      sessionStorage.removeItem(RESUME_KEY);
    } catch (_) {}
  }

  // 同じ部屋・同じ名前で参加した記録があれば、新規参加ではなく同じ参加者として
  // 戻る（#766）。表示名だけでは戻れない。token を持つこのタブだけが戻れる。
  // 部屋の作成（#767）は roomId を null にして connect する。部屋コードは
  // サーバが発行し、作った本人への state にだけ付く。
  function joinMessage(roomId, displayName) {
    if (roomId === null) {
      return { type: \"create\", v: PROTOCOL_VERSION, display_name: displayName };
    }
    // 会場表示は参加者にならず、token も持たない（#768）。
    if (displayMode) return { type: \"watch\", v: PROTOCOL_VERSION, room_id: roomId };
    const saved = loadResume();
    if (saved && saved.room_id === normalizeRoomId(roomId) && saved.display_name === displayName) {
      const resume = {
        type: \"resume\",
        v: PROTOCOL_VERSION,
        room_id: saved.room_id,
        room_instance_id: saved.room_instance_id,
        resume_token: saved.resume_token,
      };
      // 司会は司会 token も添える。猶予が切れた後でも司会として戻れる（#768）。
      if (typeof saved.host_token === \"string\") resume.host_token = saved.host_token;
      return resume;
    }
    return { type: \"join\", v: PROTOCOL_VERSION, room_id: roomId, display_name: displayName };
  }
  const afterSend = () => {};
" <> client_js.qr_code <> client_js.shared <> "
  function resetRoomView() {
    participants = new Map();
    buzzes = [];
    instanceId = null;
    revision = 0;
    roundId = null;
    phase = null;
    selfRole = null;
    answererId = null;
    excluded = [];
    results = [];
    finalPlayers = null;
    questionClosed = false;
    noticeEl.textContent = \"\";
    clearSyncRetry();
    syncRetries = 0;
    pending = new Map();
    renderParticipants();
    renderBuzzes();
    renderRoleView();
    hideInvite();
    // 作成の応答（部屋コード付きの state）を受け取る前に接続が終わった。
    // 部屋が二重にできないよう、作成は自動で送り直さない（#767）。
    if (pendingCreate !== null) {
      pendingCreate = null;
      createButton.disabled = false;
      createNameInput.disabled = false;
      showProblem(\"部屋を作れませんでした。もう一度「部屋を作る」を押してください\");
    }
  }

  // 版が合わないページからは部屋も作らせない（#928）。
  function handleOutdated() {
    createButton.disabled = true;
    createNameInput.disabled = true;
  }

  // 接続できなかった・参加できなかった理由を画面に出す（#767）。ログを
  // 開かなくても分かるようにする。
  function showProblem(text) {
    statusEl.textContent = text;
  }

  // 会場表示には参加フォームが無いので、自動再接続を使い切ったら再試行の
  // 操作を出す（#812）。
  function handleReconnectGiveUp() {
    if (!displayMode) return;
    showProblem(\"再接続できませんでした。「もう一度接続する」を押してください\");
    displayRetryButton.hidden = false;
  }

  // 全員が退出すると部屋は終わり、会場表示の接続は閉じられる（#898）。終了後の
  // 結果はもう変わらないので、再接続で「見つかりません」に置き換えず残す。
  function keepViewOnClose() {
    if (!displayMode || phase !== \"finished\") return false;
    lastJoin = null;
    statusEl.textContent = \"接続を終了しました。最終結果を表示しています\";
    statusEl.dataset.state = \"disconnected\";
    return true;
  }

  // 招待 URL を参加者に見せる（#767）。載せるのは部屋コードだけで、
  // resume token や司会 token は載せない。
  function inviteUrl(roomId) {
    return `${location.protocol}//${location.host}/r/${encodeURIComponent(roomId)}`;
  }

  function showInvite(roomId) {
    displayLink.href = `${inviteUrl(roomId)}/display`;
    if (displayMode) return;
    const url = inviteUrl(roomId);
    inviteCodeEl.textContent = roomId;
    inviteUrlInput.value = url;
    copyResultEl.textContent = \"\";
    renderQr(url);
    inviteEl.hidden = false;
  }

  function hideInvite() {
    inviteEl.hidden = true;
    copyResultEl.textContent = \"\";
  }

  const SVG_NS = \"http://www.w3.org/2000/svg\";
  const QR_QUIET_ZONE = 4;

  function renderQr(text) {
    const matrix = qrMatrix(text);
    // URL が長すぎて QR に収まらないときは、空の枠と読み取り案内を残さず
    // URL の送付だけを案内する。
    inviteQrEl.hidden = matrix === null;
    inviteQrHintEl.textContent =
      matrix === null
        ? \"招待URLをコピーして送ってください。\"
        : \"スマホのカメラでQRコードを読み取るか、招待URLを送ってください。\";
    if (matrix === null) {
      inviteQrEl.replaceChildren();
      return;
    }
    const size = matrix.length + QR_QUIET_ZONE * 2;
    let d = \"\";
    matrix.forEach((row, y) => {
      row.forEach((dark, x) => {
        if (dark) d += `M${x + QR_QUIET_ZONE} ${y + QR_QUIET_ZONE}h1v1h-1z`;
      });
    });
    const svg = document.createElementNS(SVG_NS, \"svg\");
    svg.setAttribute(\"viewBox\", `0 0 ${size} ${size}`);
    svg.setAttribute(\"shape-rendering\", \"crispEdges\");
    svg.setAttribute(\"aria-hidden\", \"true\");
    const background = document.createElementNS(SVG_NS, \"rect\");
    background.setAttribute(\"width\", String(size));
    background.setAttribute(\"height\", String(size));
    background.setAttribute(\"fill\", \"#fff\");
    const modules = document.createElementNS(SVG_NS, \"path\");
    modules.setAttribute(\"d\", d);
    modules.setAttribute(\"fill\", \"#000\");
    svg.append(background, modules);
    inviteQrEl.replaceChildren(svg);
  }

  // 招待パスから入ったときは、部屋コードの入力と部屋の作成を出さない。
  function enterInviteMode(roomId) {
    roomInput.value = roomId;
    roomLabel.hidden = true;
    createForm.hidden = true;
    joinHeading.textContent = `部屋 ${roomId} に参加`;
  }

  function invitedRoomFromPath() {
    const isInvite = pathSegments.length === 2 && pathSegments[0] === \"r\";
    if (!isInvite && !displayMode) return null;
    let roomId;
    try {
      roomId = decodeURIComponent(pathSegments[1]).trim().toUpperCase();
    } catch (_) {
      return null;
    }
    // サーバが受け付けないコードなら招待として扱わず、通常の画面を出す
    // （部屋コード欄と作成フォームを隠したまま行き詰まらないように）。
    return isRoomId(roomId) ? roomId : null;
  }

  // サーバが受け付ける部屋コードか（trim 後が空でなく 64 バイト以内で、
  // 制御文字と U+2028・U+2029 を含まない）。
  function isRoomId(roomId) {
    if (typeof roomId !== \"string\") return false;
    const trimmed = roomId.trim();
    return trimmed !== \"\" && byteLength(trimmed) <= 64 &&
      !/[\\u0000-\\u001f\\u007f-\\u009f\\u2028\\u2029]/.test(trimmed);
  }

  // 押下済みかどうかはサーバの buzz 一覧と、現ラウンドへの応答待ちの buzz
  // だけから決める（#765）。拒否・受理の応答で pending が消えれば自動的に戻る。
  function hasBuzzed() {
    if (selfId !== null && buzzes.some((b) => b.participant_id === selfId)) {
      return true;
    }
    for (const request of pending.values()) {
      if (request.type === \"buzz\" && request.roundId === roundId) return true;
    }
    return false;
  }

  function updateBuzzButton() {
    buzzButton.disabled =
      !isConnected ||
      selfRole !== \"player\" ||
      (phase !== \"open\" && phase !== \"locked\") ||
      excluded.includes(selfId) ||
      hasBuzzed();
  }

  function nameOf(id) {
    return (
      participants.get(id)?.display_name ??
      buzzes.find((b) => b.participant_id === id)?.display_name ??
      results.find((r) => r.participant_id === id)?.display_name ??
      \"\"
    );
  }

  function answererName() {
    return answererId === null ? null : labelFor(answererId, nameOf(answererId));
  }

  // この問題で正解した人（#769）。通常は1人だが、誤答を正解に訂正したあと
  // 次の候補も正解にすると複数になる（#787）ので、受理された順に全員を返す。
  function correctNamesInRound() {
    const names = results
      .filter((r) => r.round_id === roundId && r.judgment === \"correct\")
      .map((r) => resultLabel(r.participant_id, r.display_name));
    return names.length > 0 ? names.join(\"、\") : null;
  }

  // state には出来事の順序がないので、訂正が最新と言えるのは、この問題の
  // 最後の判定が正解（誤答からの訂正）で、その人がまだ今の押順にいるときだけ（#833）。
  function latestJudgmentWasCorrected() {
    const last = results.filter((r) => r.round_id === roundId).at(-1);
    return last?.judgment === \"correct\" && buzzes.some((b) => b.participant_id === last.participant_id);
  }

  function phaseText() {
    switch (phase) {
      case \"waiting\": {
        // 押順がなく閉じてもいない問題は開き直せるので、正解への訂正が
        // 履歴にあっても受付前の案内を出す（#863）。
        if (!questionClosed && buzzes.length === 0) {
          return selfRole === \"host\" ? \"受付前（「受付開始」で始まります）\" : \"受付前：司会が始めるのを待っています\";
        }
        const correct = correctNamesInRound();
        if (correct !== null) {
          return selfRole === \"host\"
            ? `正解：${correct}（「次の問題へ」で次へ）`
            : `正解：${correct}`;
        }
        return \"この問題は終わりました\";
      }
      case \"open\":
        if (selfRole === \"player\" && excluded.includes(selfId)) {
          return \"受付中（あなたはこの問題ではもう押せません）\";
        }
        // 受付中に押順が残るのは、次の候補が尽きて受付に戻ったときだけ。ここで
        // 受付を止めると、この問題は開き直せない（#842）。
        if (selfRole === \"host\" && buzzes.length > 0) {
          return \"受付中（次の候補はいません。「受付を止める」とこの問題は終わります）\";
        }
        // 押順が残る押下済みの参加者には、無効なボタンを押すよう案内しない。
        if (selfRole === \"player\" && hasBuzzed()) {
          return \"受付中（あなたは押下済みです）\";
        }
        return selfRole === \"player\" ? \"受付中：BUZZ を押してください\" : \"受付中\";
      case \"locked\":
        if (answererId === null) {
          if (noAnswererReason === \"host\") {
            return selfRole === \"host\"
              ? \"回答者が司会になりました。「次の候補へ」か「受付し直す」を選んでください\"
              : \"回答者が司会になりました。次の回答者を待っています\";
          }
          // state からは、誤答がなく押順の全員が部屋にいない場合だけ退出と言える。
          // 在室者が残っていれば、司会の移譲を重ねた後かもしれない（#839）。
          const queuedPresent = buzzes.some((b) => participants.has(b.participant_id));
          if (noAnswererReason === \"left\" || (excluded.length === 0 && !queuedPresent)) {
            return selfRole === \"host\"
              ? \"回答者が退出しました。「次の候補へ」か「受付し直す」を選んでください\"
              : \"回答者が退出しました。次の回答者を待っています\";
          }
          // 誤答のあとに結果履歴で正解へ訂正されても段階は変わらない（#781）。
          // 受付し直した後の誤答は、それより前の訂正より優先する（#822）。
          const corrected = correctNamesInRound();
          // 通知で訂正を受けていなければ、state から言える場合だけ出す（#833）。
          const correctedIsLatest =
            noAnswererReason === \"corrected\" || (noAnswererReason === null && latestJudgmentWasCorrected());
          if (corrected !== null && correctedIsLatest) {
            return selfRole === \"host\"
              ? `${corrected}の回答は正解に訂正されました。「次の候補へ」か「受付し直す」を選んでください`
              : `${corrected}の回答は正解に訂正されました。次の回答者を待っています`;
          }
          // 誤答のあと次の回答者が退出したのかもしれないので、誤答と断定しない。
          if (noAnswererReason !== \"incorrect\") {
            return selfRole === \"host\"
              ? \"回答者がいません。「次の候補へ」か「受付し直す」を選んでください\"
              : \"回答者がいません。次の回答者を待っています\";
          }
          return selfRole === \"host\"
            ? \"誤答でした。「次の候補へ」か「受付し直す」を選んでください\"
            : \"誤答でした。次の回答者を待っています\";
        }
        return `回答者：${answererName() ?? \"\"}`;
      case \"finished\":
        return \"この部屋は終了しました\";
      default:
        return \"\";
    }
  }

  // 役割と段階に合わせて、出す部品と押せるボタンを決める（#768）。
  function renderRoleView() {
    const joined = isConnected && phase !== null;
    phaseEl.hidden = !joined;
    phaseEl.textContent = phaseText();
    phaseEl.dataset.phase = phase ?? \"\";
    playerHelpEl.hidden = !joined || selfRole !== \"player\" || phase === \"finished\";
    buzzButton.hidden = selfRole === \"host\" || displayMode;
    displayHelpEl.hidden = !displayMode;
    leaveButton.hidden = displayMode;
    const isHost = joined && selfRole === \"host\";
    hostPanel.hidden = !isHost;
    const running = isHost && phase !== \"finished\";
    // 応答待ちの間は段階の操作を重ねて送らない。
    const ready = running && !hostCommandPending();
    // 閉じた問題の押順が残っている間は開き直せない（サーバも拒否する）。
    openButton.disabled = !(ready && phase === \"waiting\" && buzzes.length === 0 && !questionClosed);
    closeButton.disabled = !(ready && phase === \"open\");
    skipButton.disabled = !(ready && (phase === \"open\" || phase === \"locked\"));
    // 判定は回答者がいる間だけ、次の候補・受付し直しは誤答の後だけ（#769）。
    const judging = ready && phase === \"locked\" && answererId !== null;
    const afterIncorrect = ready && phase === \"locked\" && answererId === null;
    judgeCorrectButton.disabled = !judging;
    judgeIncorrectButton.disabled = !judging;
    nextCandidateButton.disabled = !afterIncorrect;
    reopenButton.disabled = !afterIncorrect;
    nextQuestionButton.disabled = !ready || nextQuestionHoldTimer !== null;
    endButton.disabled = !running;
    if (!running) disarmEnd();
    renderTransferTargets(running);
    renderResults();
    updateBuzzButton();
  }

  function currentPlayers() {
    return [...participants.values()].filter((p) => p.role !== \"host\");
  }

  // 順位（#769）。参加中（終了後は終了時点）の参加者と、判定が残っている人（退出した人も含む）を
  // 並べる。得点は正解の数。同点は同じ順位にし、名前の順に並べる。
  function ranking() {
    const rows = new Map();
    const row = (id, name) => {
      if (!rows.has(id)) rows.set(id, { participant_id: id, name, score: 0, correct: 0, incorrect: 0 });
      return rows.get(id);
    };
    for (const p of finalPlayers ?? currentPlayers()) {
      row(p.participant_id, p.display_name);
    }
    for (const r of results) {
      const entry = row(r.participant_id, participants.get(r.participant_id)?.display_name ?? r.display_name);
      if (r.judgment === \"correct\") {
        entry.score += 1;
        entry.correct += 1;
      } else {
        entry.incorrect += 1;
      }
    }
    const sorted = [...rows.values()].sort(
      // 同名は ID 順にして、退出で行が入れ替わらないようにする（#854）。
      (a, b) =>
        b.score - a.score ||
        a.name.localeCompare(b.name, \"ja\") ||
        a.participant_id.localeCompare(b.participant_id),
    );
    let rank = 0;
    return sorted.map((entry, index) => {
      if (index === 0 || entry.score !== sorted[index - 1].score) rank = index + 1;
      return { ...entry, name: resultLabel(entry.participant_id, entry.name), rank };
    });
  }

  // CSV の1マス（#769）。式として解釈されないよう、= + - @（全角も含む）・タブ・改行で
  // 始まる値の前に ' を付け、すべてを引用符で囲む（中の \" は \"\" にする）。
  function csvCell(value) {
    let text = String(value);
    if (/^[=+\\-@＝＋－＠\\t\\r\\n]/.test(text)) text = \"'\" + text;
    return `\"${text.replaceAll('\"', '\"\"')}\"`;
  }

  function resultsCsv() {
    const rows = [
      [\"順位\", \"名前\", \"得点\", \"正解\", \"誤答\"],
      ...ranking().map((r) => [r.rank, r.name, r.score, r.correct, r.incorrect]),
    ];
    // Excel が UTF-8 と判別できるよう BOM を付ける。
    return \"\\uFEFF\" + rows.map((row) => row.map(csvCell).join(\",\")).join(\"\\r\\n\") + \"\\r\\n\";
  }

  function resultsText() {
    const lines = [`早押しの結果（部屋 ${lastJoin?.roomId ?? \"\"}）`];
    for (const r of ranking()) {
      lines.push(`${r.rank}位 ${r.name} ${r.score}点（正解${r.correct}・誤答${r.incorrect}）`);
    }
    if (results.length > 0) {
      lines.push(\"\", \"問題ごとの結果\");
      for (const r of results) {
        const name = resultLabel(r.participant_id, r.display_name);
        lines.push(`第${r.round_id}問 ${name} ${r.judgment === \"correct\" ? \"正解\" : \"誤答\"}`);
      }
    }
    return lines.join(\"\\n\");
  }

  let exportResultRoom = null;

  // 案内の所属は、参加待ちで lastJoin が移っても表示中の結果の部屋（#979）。
  function showExportResult(room, message) {
    if (room !== exportRoom()) return;
    exportResultEl.textContent = message;
    exportResultRoom = room;
  }

  function renderResults() {
    const joined = isConnected && phase !== null;
    resultsEl.hidden = !joined && finishedExport === null;
    exportEl.hidden = (!joined && finishedExport === null) || displayMode;
    exportRetainedEl.hidden = joined || finishedExport === null;
    if (!joined) {
      // 一覧は終了時に描いたものが残る。どの部屋の結果かを添える（#821）。
      if (finishedExport !== null) {
        exportRetainedEl.textContent = `接続していません。表示しているのは部屋 ${finishedExport.roomId} の終了結果です。別の部屋に参加すると消えるので、先に保存してください。`;
      }
      return;
    }
    rankingEl.replaceChildren(
      ...ranking().map((r) => {
        const li = document.createElement(\"li\");
        li.textContent = `${r.rank}位 ${r.name} ${r.score}点`;
        return li;
      }),
    );
    const canCorrect = selfRole === \"host\" && phase !== \"finished\";
    renderHistory(canCorrect);
    // コピーの案内は書き出した部屋の結果に対するもの。別の部屋に切り替わったら消す。
    const currentRoom = exportRoom();
    if (currentRoom !== exportResultRoom) {
      exportResultEl.textContent = \"\";
      exportResultRoom = currentRoom;
    }
    exportCsvLink.href = \"data:text/csv;charset=utf-8,\" + encodeURIComponent(resultsCsv());
    resultsTextEl.value = resultsText();
    finishedExport =
      phase === \"finished\" && !displayMode
        ? { roomId: lastJoin?.roomId ?? \"\", text: resultsTextEl.value }
        : null;
  }

  // 表示が変わらない通知（入室など）では行を作り直さない。作り直すと、
  // キーボードで選んでいる訂正ボタンが DOM から外れる（#851）。
  let renderedHistoryKey = null;

  function renderHistory(canCorrect) {
    const key = JSON.stringify([
      canCorrect,
      results.map((r) => [
        r.round_id,
        r.participant_id,
        resultLabel(r.participant_id, r.display_name),
        r.judgment,
        correctionHolds.has(`${r.round_id}:${r.participant_id}`),
      ]),
    ]);
    if (key === renderedHistoryKey) return;
    renderedHistoryKey = key;
    historyEl.replaceChildren(
      ...results.map((r) => {
        const li = document.createElement(\"li\");
        const verdict = r.judgment === \"correct\" ? \"正解\" : \"誤答\";
        li.textContent = `第${r.round_id}問 ${resultLabel(r.participant_id, r.display_name)} ${verdict}`;
        if (canCorrect) {
          // 判定の訂正（#769）。サーバは同じ判定への訂正を拒否するので、
          // 押し直しても得点は二重に変わらない。
          const button = document.createElement(\"button\");
          button.type = \"button\";
          const to = r.judgment === \"correct\" ? \"incorrect\" : \"correct\";
          button.textContent = to === \"correct\" ? \"正解に訂正\" : \"誤答に訂正\";
          button.dataset.roundId = String(r.round_id);
          button.dataset.participantId = r.participant_id;
          button.dataset.judgment = to;
          button.disabled = correctionHolds.has(`${r.round_id}:${r.participant_id}`);
          li.append(button);
        }
        return li;
      }),
    );
  }

  // 切断中は participants と results が空になるので、残した終了結果を使う（#821）。
  function exportText() {
    return !isConnected && finishedExport !== null ? finishedExport.text : resultsText();
  }

  // exportText() がどの部屋の内容を返すか。退出などで何も無ければ空文字。
  function exportRoom() {
    const retained = !isConnected && finishedExport !== null;
    return normalizeRoomId((retained ? finishedExport.roomId : lastJoin?.roomId) ?? \"\");
  }

  // 司会を渡せるのは接続中の参加者だけ（サーバも同じ条件で確かめる）。
  let transferCleared = false;
  let transferRunning = false;
  function renderTransferTargets(running) {
    const previous = transferSelect.value;
    const targets = [...participants.values()].filter(
      (p) => p.role !== \"host\" && p.connected !== false,
    );
    // 選んだ相手が候補から外れたら別の人へ切り替えず、選び直されるまで未選択にする。
    const lostSelection = (transferCleared || previous !== \"\") && !targets.some((p) => p.participant_id === previous);
    // 候補が一時的にゼロになっても未選択を保ち、後から来た人を自動選択しない。
    transferCleared = lostSelection;
    const options = targets.map((p) => {
      const option = document.createElement(\"option\");
      option.value = p.participant_id;
      option.textContent = participantLabel(p);
      return option;
    });
    if (transferCleared && targets.length > 0) {
      const placeholder = document.createElement(\"option\");
      placeholder.value = \"\";
      placeholder.textContent = \"（相手を選んでください）\";
      options.unshift(placeholder);
    }
    transferSelect.replaceChildren(...options);
    if (transferCleared) transferSelect.value = \"\";
    else if (targets.some((p) => p.participant_id === previous)) transferSelect.value = previous;
    else transferSelect.value = targets[0]?.participant_id ?? \"\";
    transferRunning = running;
    transferButton.disabled = !running || transferSelect.value === \"\";
  }

  function hostCommandPending() {
    for (const request of pending.values()) {
      if (request.type !== \"buzz\") return true;
    }
    return false;
  }

  function holdNextQuestion() {
    if (nextQuestionHoldTimer !== null) clearTimeout(nextQuestionHoldTimer);
    nextQuestionHoldTimer = setTimeout(() => {
      nextQuestionHoldTimer = null;
      renderRoleView();
    }, NEXT_QUESTION_HOLD_MS);
  }

  function disarmEnd() {
    endArmed = false;
    endButton.textContent = \"部屋を終了する\";
  }

  function setConnected(connected) {
    statusEl.textContent = connected ? \"接続中\" : \"未接続\";
    statusEl.dataset.state = connected ? \"connected\" : \"disconnected\";
    joinButton.disabled = connected;
    roomInput.disabled = connected;
    nameInput.disabled = connected;
    createButton.disabled = connected;
    createNameInput.disabled = connected;
    // 参加中は入力欄を畳み、狭い画面でも BUZZ を上の方に出す。
    entryEl.hidden = connected || displayMode;
    isConnected = connected;
    leaveButton.disabled = !connected;
    renderRoleView();
  }

  // 同じ表示名が複数いるときだけ、ID の先頭を添えて見分ける（#850）。移譲先・
  // 参加者一覧・押順・回答者・判定履歴・順位・保存結果で対応させる。退出者も区別できる
  // ように、判定が残る人（#854）と押順に残る人（#859）も数える。順番ではなく ID から作る。
  function labelFor(id, name, people = [...buzzes, ...results, ...(finalPlayers ?? []), ...participants.values()]) {
    const known = new Map();
    for (const p of people) {
      known.set(p.participant_id, p.display_name);
    }
    const others = [...known].filter(([otherId, otherName]) => otherName === name && otherId !== id);
    if (others.length === 0) return name;
    let length = 4;
    // 生成したラベルが別の参加者の表示名と一致するときも、ID を伸ばして見分ける（#868）。
    const clashes = (len) =>
      others.some(([otherId]) => otherId.startsWith(id.slice(0, len))) ||
      [...known].some(([otherId, otherName]) => otherId !== id && otherName === `${name} #${id.slice(0, len)}`);
    while (length < id.length && clashes(length)) length += 1;
    return `${name} #${id.slice(0, length)}`;
  }

  // 判定履歴・順位・保存結果の名前。終了後は確定した結果と終了時点の参加者だけで
  // 同名を数え、司会の退出や復帰で表記が変わらないようにする（#858）。
  function resultLabel(id, name) {
    return phase === \"finished\"
      ? labelFor(id, name, [...results, ...(finalPlayers ?? currentPlayers())])
      : labelFor(id, name);
  }

  function participantLabel(participant) {
    return labelFor(participant.participant_id, participant.display_name);
  }

  function renderParticipants() {
    participantsEl.replaceChildren(
      ...[...participants.values()].map((p) => {
        const li = document.createElement(\"li\");
        // 全行の末尾に役割と状態を付け、名前の末尾が何でも読み違えないようにする（#980）。
        const role = p.role === \"host\" ? \"司会\" : \"参加者\";
        const state = p.connected === false ? \"切断中\" : \"接続中\"; // 猶予内は残す（#766）
        li.textContent = `${participantLabel(p)}（${role}・${state}）`;
        return li;
      }),
    );
    const players = [...participants.values()].filter((p) => p.role !== \"host\").length;
    participantCountEl.textContent = phase === null ? \"\" : `（${players}人）`;
  }

  function renderBuzzes() {
    buzzesEl.replaceChildren(
      ...buzzes
        .slice()
        .sort((a, b) => a.position - b.position)
        .map((b) => {
          const li = document.createElement(\"li\");
          li.textContent = labelFor(b.participant_id, b.display_name);
          return li;
        }),
    );
  }

  const isObject = (value) => typeof value === \"object\" && value !== null;
  const isParticipant = (p) =>
    isObject(p) &&
    typeof p.participant_id === \"string\" &&
    typeof p.display_name === \"string\" &&
    (p.connected === undefined || typeof p.connected === \"boolean\") &&
    (p.role === undefined || p.role === \"host\" || p.role === \"player\");
  const JUDGMENTS = [\"correct\", \"incorrect\"];
  const isResult = (r) =>
    isObject(r) &&
    Number.isInteger(r.round_id) &&
    typeof r.participant_id === \"string\" &&
    typeof r.display_name === \"string\" &&
    JUDGMENTS.includes(r.judgment);
  const isBuzz = (b) =>
    isObject(b) &&
    typeof b.participant_id === \"string\" &&
    typeof b.display_name === \"string\" &&
    Number.isInteger(b.position);

  // 状態を変える通知の共通の検証（#765）。部屋の世代と revision が無いものは
  // 適用順を決められないので受理しない。
  function hasPosition(message) {
    return (
      typeof message.room_instance_id === \"string\" &&
      Number.isInteger(message.revision)
    );
  }

  function clearSyncRetry() {
    syncRequested = false;
    syncRequestId = null;
    if (syncRetryTimer !== null) {
      clearTimeout(syncRetryTimer);
      syncRetryTimer = null;
    }
  }

  function requestSync() {
    // 再試行の予約中も待機中として扱う。新しい sync を重ねるとタイマーが
    // 上書きされ、state 受信後も取り消せない再同期が残る。
    if (syncRequested || syncRetryTimer !== null) return;
    syncRequested = true;
    syncRequestId = String(nextRequestId++);
    log(\"missing update detected, requesting the current state\");
    sendIfOpen({ type: \"sync\", request_id: syncRequestId });
  }

  // sync が拒否されたら待機を解き、上限内なら間隔を空けて取り直す。
  // 解かないと、以後の欠番でも sync を送れず古い表示が切断まで残る。
  function handleSyncRejected() {
    syncRequested = false;
    syncRequestId = null;
    if (syncRetries >= SYNC_RETRY_DELAYS_MS.length) {
      log(\"sync rejected repeatedly, waiting for the next missing update\");
      syncRetries = 0;
      // 取得中の案内を残すと取り直しが続いているように見える（#914）。
      // 別の操作の案内は上書きしない。
      if (noticeEl.textContent === COMMAND_PROBLEMS.stale_round) noticeEl.textContent = STALE_SYNC_FAILED;
      return;
    }
    const delay = SYNC_RETRY_DELAYS_MS[syncRetries];
    syncRetries += 1;
    syncRetryTimer = setTimeout(() => {
      syncRetryTimer = null;
      requestSync();
    }, delay);
  }

  // 通知を適用してよいかを revision で判定する（#765）。
  // \"apply\": ちょうど次。\"skip\": 既に適用済み・前の部屋・未参加。
  // 欠番があれば sync を要求して \"skip\" を返す（届いた state で追いつく）。
  function admit(message) {
    if (instanceId === null || message.room_instance_id !== instanceId) {
      return \"skip\";
    }
    if (message.revision <= revision) return \"skip\";
    if (message.revision > revision + 1) {
      requestSync();
      return \"skip\";
    }
    return \"apply\";
  }

  function applyState(message) {
    if (
      !Array.isArray(message.participants) ||
      !Array.isArray(message.buzzes) ||
      !message.participants.every(isParticipant) ||
      !message.buzzes.every(isBuzz) ||
      !hasPosition(message) ||
      !Number.isInteger(message.round_id) ||
      !PHASES.includes(message.phase) ||
      ![\"host\", \"player\", \"display\"].includes(message.self_role) ||
      (message.self_role !== \"display\" && typeof message.self_id !== \"string\") ||
      !(message.answerer_id === undefined || message.answerer_id === null || typeof message.answerer_id === \"string\") ||
      !(message.excluded === undefined || (Array.isArray(message.excluded) && message.excluded.every((id) => typeof id === \"string\"))) ||
      !(message.results === undefined || (Array.isArray(message.results) && message.results.every(isResult))) ||
      !(message.final_players === undefined || (Array.isArray(message.final_players) && message.final_players.every(isParticipant))) ||
      !(message.closed === undefined || typeof message.closed === \"boolean\")
    ) {
      log(`state message missing expected fields: ${JSON.stringify(message)}`);
      // 再同期の応答が不正なら拒否と同じく取り直す。待機したままだと以後の
      // 欠番でも sync を送れない（#1004）。
      if (syncRequested) handleSyncRejected();
      return;
    }
    if (message.protocol_version !== PROTOCOL_VERSION) {
      markOutdated();
      return;
    }
    // 作成の応答は、招待と再接続に使える部屋コードが無ければ受理しない。参加期限を
    // 残し、期限超過で手動の作成に戻す（作成は自動で送り直さない。#1003）。
    if (pendingCreate !== null && !isRoomId(message.room_id)) {
      log(`create response has no valid room_id: ${JSON.stringify(message)}`);
      return;
    }
    // join が成立した証拠。ここで初めて試行回数を戻す（#87）。
    clearJoinTimer();
    reconnectAttempts = 0;
    instanceId = message.room_instance_id;
    revision = message.revision;
    // 通知を取りこぼして state で追いついた場合も、古い問題の案内は残さない。
    if (roundId !== message.round_id || message.buzzes.length === 0) clearRoundFullNotice();
    clearStaleRoundNotice();
    roundId = message.round_id;
    clearSyncRetry();
    syncRetries = 0;
    selfId = message.self_role === \"display\" ? null : message.self_id;
    selfRole = message.self_role;
    phase = message.phase;
    // 取りこぼしの間に最初の BUZZ まで進んでいても、受付は始まっている。
    if (phase === \"open\" || phase === \"locked\") clearNotAcceptingNotice();
    // 作った部屋のコードは作成の応答でだけ届く（#767）。以後の再接続はこの
    // 部屋への resume/join になり、作成を繰り返さない。招待 URL にもしておき、
    // 再読み込みしても同じ部屋に戻れるようにする。
    if (pendingCreate !== null) {
      lastJoin = { roomId: message.room_id, displayName: pendingCreate.displayName };
      enterInviteMode(message.room_id);
      try {
        history.replaceState(null, \"\", `/r/${encodeURIComponent(message.room_id)}`);
      } catch (_) {}
    }
    pendingCreate = null;
    // join の応答にだけ resume token が付く（#766）。resume の応答には付かず、
    // 保存済みのものをそのまま使い続ける。司会 token は作成の応答（#767）、
    // 移譲で司会になったときの host_assigned、司会本人の resume の応答
    // （#768）で届く。resume の応答で毎回受け取り直すので、host_assigned を
    // 取りこぼしても次の再接続で司会 token が手元に戻る。
    // 退出した司会が戻れたら印を外し、以後の再読み込みは自動で戻る（#897）。
    const returning = loadResume();
    if (!displayMode && typeof message.resume_token !== \"string\" && returning?.left) {
      const { left: _left, ...rest } = returning;
      saveResume(rest);
    }
    if (typeof message.resume_token !== \"string\" && typeof message.host_token === \"string\") {
      rememberHostToken(message.host_token);
    }
    if (typeof message.resume_token === \"string\" && lastJoin) {
      const saved = {
        room_id: normalizeRoomId(lastJoin.roomId),
        display_name: lastJoin.displayName,
        room_instance_id: message.room_instance_id,
        resume_token: message.resume_token,
      };
      if (typeof message.host_token === \"string\") saved.host_token = message.host_token;
      saveResume(saved);
    }
    participants = new Map(message.participants.map((p) => [p.participant_id, p]));
    buzzes = message.buzzes;
    answererId = message.answerer_id ?? null;
    noAnswererReason = null;
    excluded = message.excluded ?? [];
    results = message.results ?? [];
    finalPlayers = message.final_players ?? null;
    questionClosed = message.closed === true;
    setConnected(true);
    renderParticipants();
    renderBuzzes();
    if (lastJoin) showInvite(lastJoin.roomId);
    renderRoleView();
    log(`state: ${message.participants.length} participant(s), round ${roundId}, ${phase}, ${selfRole}`);
  }

  // 状態変更の通知（直接応答の中身を含む）を適用する。適用したら true。
  function applyChange(message) {
    switch (message.type) {
      case \"participant_joined\":
        if (!hasPosition(message) || !isParticipant(message.participant)) {
          log(`participant_joined message missing expected fields: ${JSON.stringify(message)}`);
          return false;
        }
        if (admit(message) !== \"apply\") return false;
        participants.set(message.participant.participant_id, message.participant);
        log(`joined: ${message.participant.display_name}`);
        break;
      case \"participant_left\":
        if (!hasPosition(message) || typeof message.participant_id !== \"string\") {
          log(`participant_left message missing expected fields: ${JSON.stringify(message)}`);
          return false;
        }
        if (admit(message) !== \"apply\") return false;
        participants.delete(message.participant_id);
        // サーバと同じ規則で、退出した回答者を外す（#820）。
        if (message.participant_id === answererId) {
          answererId = null;
          noAnswererReason = \"left\";
        }
        log(`left: ${message.participant_id}`);
        break;
      case \"participant_disconnected\":
      case \"participant_reconnected\": {
        if (!hasPosition(message) || typeof message.participant_id !== \"string\") {
          log(`${message.type} message missing expected fields: ${JSON.stringify(message)}`);
          return false;
        }
        if (admit(message) !== \"apply\") return false;
        const connected = message.type === \"participant_reconnected\";
        const participant = participants.get(message.participant_id);
        if (participant) {
          participants.set(message.participant_id, { ...participant, connected });
        }
        log(`${connected ? \"reconnected\" : \"disconnected\"}: ${participant?.display_name ?? message.participant_id}`);
        break;
      }
      case \"buzz_accepted\":
        if (
          !hasPosition(message) ||
          !isBuzz(message) ||
          !Number.isInteger(message.round_id) ||
          !PHASES.includes(message.phase)
        ) {
          log(`buzz_accepted message missing expected fields: ${JSON.stringify(message)}`);
          return false;
        }
        if (admit(message) !== \"apply\") return false;
        buzzes.push({
          participant_id: message.participant_id,
          display_name: message.display_name,
          position: message.position,
        });
        // 受付中の最初の BUZZ が回答者になる（#769。サーバと同じ規則で、
        // revision の順に適用しているので取り違えない）。
        if (phase === \"open\" && message.phase === \"locked\") answererId = message.participant_id;
        phase = message.phase;
        log(`buzz accepted: ${message.participant_id} (#${message.position})`);
        break;
      case \"round_reset\":
        if (!hasPosition(message) || !Number.isInteger(message.round_id)) {
          log(`round_reset message missing expected fields: ${JSON.stringify(message)}`);
          return false;
        }
        if (admit(message) !== \"apply\") return false;
        roundId = message.round_id;
        buzzes = [];
        phase = \"waiting\";
        answererId = null;
        excluded = [];
        questionClosed = false;
        clearRoundFullNotice();
        holdNextQuestion();
        log(`round reset: next question (round ${roundId})`);
        break;
      case \"phase_changed\":
        if (!hasPosition(message) || !PHASES.includes(message.phase) || !Number.isInteger(message.round_id)) {
          log(`phase_changed message missing expected fields: ${JSON.stringify(message)}`);
          return false;
        }
        if (admit(message) !== \"apply\") return false;
        phase = message.phase;
        if (message.closed === true) questionClosed = true;
        if (phase === \"open\") clearNotAcceptingNotice();
        if (phase === \"waiting\") answererId = null;
        // サーバの final_players と同じ規則で、終了の時点で確定する（#843）。
        if (phase === \"finished\") finalPlayers = currentPlayers();
        log(`phase: ${phase}`);
        break;
      case \"judged\":
        if (
          !hasPosition(message) ||
          !isResult(message) ||
          !PHASES.includes(message.phase)
        ) {
          log(`judged message missing expected fields: ${JSON.stringify(message)}`);
          return false;
        }
        if (admit(message) !== \"apply\") return false;
        results.push({
          round_id: message.round_id,
          participant_id: message.participant_id,
          display_name: message.display_name,
          judgment: message.judgment,
        });
        if (message.judgment === \"incorrect\") excluded.push(message.participant_id);
        answererId = null;
        noAnswererReason = message.judgment === \"incorrect\" ? \"incorrect\" : null;
        phase = message.phase;
        log(`judged: ${message.display_name} ${message.judgment}`);
        break;
      case \"answerer_changed\":
        if (
          !hasPosition(message) ||
          !PHASES.includes(message.phase) ||
          !(message.answerer_id === null || typeof message.answerer_id === \"string\")
        ) {
          log(`answerer_changed message missing expected fields: ${JSON.stringify(message)}`);
          return false;
        }
        if (admit(message) !== \"apply\") return false;
        answererId = message.answerer_id;
        noAnswererReason = null;
        phase = message.phase;
        log(`answerer: ${answererId === null ? \"none\" : nameOf(answererId)}`);
        break;
      case \"reopened\":
        if (!hasPosition(message) || !Number.isInteger(message.round_id)) {
          log(`reopened message missing expected fields: ${JSON.stringify(message)}`);
          return false;
        }
        if (admit(message) !== \"apply\") return false;
        buzzes = [];
        answererId = null;
        phase = \"open\";
        clearRoundFullNotice();
        log(\"reopened\");
        break;
      case \"result_corrected\": {
        if (
          !hasPosition(message) ||
          !Number.isInteger(message.round_id) ||
          typeof message.participant_id !== \"string\" ||
          !JUDGMENTS.includes(message.judgment)
        ) {
          log(`result_corrected message missing expected fields: ${JSON.stringify(message)}`);
          return false;
        }
        if (admit(message) !== \"apply\") return false;
        results = results.map((r) =>
          r.round_id === message.round_id && r.participant_id === message.participant_id
            ? { ...r, judgment: message.judgment }
            : r,
        );
        // この問題の正解への訂正が、直近の誤答より新しい出来事になる（#822）。
        if (
          message.round_id === roundId &&
          message.judgment === \"correct\" &&
          (noAnswererReason === \"incorrect\" || noAnswererReason === null)
        ) {
          noAnswererReason = \"corrected\";
        }
        log(`corrected: round ${message.round_id} ${message.participant_id} ${message.judgment}`);
        break;
      }
      case \"host_transferred\": {
        if (!hasPosition(message) || typeof message.from !== \"string\" || typeof message.to !== \"string\") {
          log(`host_transferred message missing expected fields: ${JSON.stringify(message)}`);
          return false;
        }
        if (admit(message) !== \"apply\") return false;
        for (const [id, role] of [[message.from, \"player\"], [message.to, \"host\"]]) {
          const participant = participants.get(id);
          if (participant) participants.set(id, { ...participant, role });
        }
        // サーバと同じ規則で、司会になった回答者を外す（#827）。
        if (message.to === answererId) {
          answererId = null;
          noAnswererReason = \"host\";
        }
        if (message.from === selfId) {
          selfRole = \"player\";
          forgetHostToken();
          noticeEl.textContent = \"司会を渡しました。これからは参加者です\";
        }
        if (message.to === selfId) {
          selfRole = \"host\";
          noticeEl.textContent = \"あなたが司会になりました\";
        }
        log(`host: ${participants.get(message.to)?.display_name ?? message.to}`);
        break;
      }
      default:
        log(`unrecognized message: ${JSON.stringify(message)}`);
        return false;
    }
    revision = message.revision;
    // 同名の印は参加者・押順・結果の全体で決まるので、どの通知でも描き直す（#859）。
    renderParticipants();
    renderBuzzes();
    renderRoleView();
    return true;
  }

  // 司会 token を保存し直す（#768）。移譲で司会になったときに届く。
  function rememberHostToken(token) {
    const saved = loadResume();
    if (saved) saveResume({ ...saved, host_token: token });
  }

  function forgetHostToken() {
    const saved = loadResume();
    if (saved && \"host_token\" in saved) {
      const { host_token: _dropped, ...rest } = saved;
      saveResume(rest);
    }
  }

  // 操作が通らなかった理由（#768）。接続は続く。
  const COMMAND_PROBLEMS = {
    not_accepting: \"今は受付していません\",
    forbidden: \"この操作は司会だけができます\",
    invalid_phase: \"今の段階ではその操作はできません\",
    stale_round: \"画面が古い問題のままでした。最新の状態を取得しています\",
    session_finished: \"この部屋は終了しています\",
    session_full: \"問題数（200問）か判定の数（1000件）の上限に達しました\",
    invalid_target: \"その人には操作できません（回答者が変わったか、相手が接続していません）\",
    excluded: \"この問題では誤答になったので、もう押せません\",
    unchanged: \"その結果はすでにその判定です\",
    rate_limited: \"操作が多すぎて受け付けられませんでした。少し待ってからもう一度お試しください\",
    round_full: \"この問題は押順が上限（128件）に達したため、BUZZ を受け付けられません。次の問題を待ってください\",
  };

  // 押順の上限の案内（#813）は、押順が空になる次の問題・受付し直しで古くなる。
  function clearRoundFullNotice() {
    if (noticeEl.textContent === COMMAND_PROBLEMS.round_full) noticeEl.textContent = \"\";
  }

  // 受付外の拒否の案内（#846）は、受付が始まると古くなる。受付前だけでなく
  // 司会が問題を閉じた後にも届くので、どちらでも成り立つ文言にする（#990）。
  function clearNotAcceptingNotice() {
    if (noticeEl.textContent === COMMAND_PROBLEMS.not_accepting) noticeEl.textContent = \"\";
  }

  // 再同期の再試行を使い切ったときの案内（#914）。再読み込みは resume で戻る。
  const STALE_SYNC_FAILED = \"画面が古い問題のままで、最新の状態を取得できませんでした。ページを再読み込みしてください\";

  // 古い問題への拒否の案内（#911, #914）は、最新の state を適用すると古くなる。
  function clearStaleRoundNotice() {
    if ([COMMAND_PROBLEMS.stale_round, STALE_SYNC_FAILED].includes(noticeEl.textContent)) noticeEl.textContent = \"\";
  }

  // 同じ参加者に戻れなかった理由（#766）。次の行動の案内は handleError が足す。
  const RESUME_FAILURES = {
    room_gone: \"前回の部屋は終了しています\",
    resume_expired: \"切断から時間が経ったため、前回の参加は終了しました\",
    invalid_token: \"前回の参加情報が無効です\",
  };

  // 参加できなかった理由（#767）。
  const JOIN_PROBLEMS = {
    room_full: \"この部屋は満員です（最大64人）\",
    room_unavailable: \"サーバが混み合っているため部屋に入れません。少し待ってからもう一度お試しください\",
    invalid_display_name: \"名前は1〜64文字で入力してください（改行やタブなどの制御文字は使えません）\",
    invalid_room_id: \"部屋コードが正しくありません\",
  };

  // この参加を終える。保存した token を消し、自動再接続もしない。
  // 会場表示は参加者ではなく token も持たない。同じタブに残る参加用の保存情報
  // （別の部屋のもの）は消さない（#791）。参加フォームから別の部屋への join が
  // 失敗したときも、保存情報が今回終える部屋のものでなければ消さない（#800）。
  // 退出の応答待ち（#808）。待ちは、退出を送った接続とその request_id だけが持つ。
  let leavingSocket = null;
  let leaveRequestId = null;

  // 司会が退出しても席は残り、席の token で戻れる（#897）。戻れる間は復帰情報を
  // 残して退出の印を付ける。終了後は戻れない。部屋が残るかは手元の参加者一覧
  // では決めない（退出と同時の参加は通知が届かない）。部屋が終わっていれば
  // resume が room_gone になり、そこで消える。
  function keepHostSeat() {
    if (selfRole !== \"host\" || phase === \"finished\") return false;
    const saved = loadResume();
    if (typeof saved?.host_token !== \"string\") return false;
    saveResume({ ...saved, left: true });
    return true;
  }

  function endParticipation(statusText, state, keepSaved = false) {
    leavingSocket = null;
    leaveRequestId = null;
    if (!displayMode && !keepSaved) {
      const saved = loadResume();
      // 同じ部屋でも別名での新規 join が拒否されただけなら、元の名前の参加情報は残す（#805）。
      if (
        saved &&
        lastJoin &&
        saved.room_id === normalizeRoomId(lastJoin.roomId) &&
        saved.display_name === lastJoin.displayName
      ) {
        clearResume();
      }
    }
    clearJoinTimer();
    stopPing();
    cancelReconnect();
    if (socket) socket.close();
    socket = null;
    lastJoin = null;
    setConnected(false);
    resetRoomView();
    statusEl.textContent = statusText;
    statusEl.dataset.state = state;
  }

  // 会場表示には参加フォームが無いので、時間をおけば通りうる拒否では接続先を
  // 残して手動の再試行を出す（#826）。
  const DISPLAY_RETRY_PROBLEMS = {
    room_unavailable: \"サーバが混み合っているため会場表示に接続できません。少し待ってから「もう一度接続する」を押してください\",
    displays_full: \"この部屋の会場表示は上限（8画面）に達しています。ほかの会場表示を閉じてから「もう一度接続する」を押してください\",
  };

  function handleError(message) {
    log(`error [${message.code}]: ${message.message}`);
    if (displayMode && Object.hasOwn(DISPLAY_RETRY_PROBLEMS, message.code)) {
      const target = lastJoin;
      endParticipation(DISPLAY_RETRY_PROBLEMS[message.code], \"disconnected\");
      lastJoin = target;
      displayRetryButton.hidden = false;
      return;
    }
    if (Object.hasOwn(RESUME_FAILURES, message.code)) {
      // room_gone は元の部屋に参加し直せるとは限らない（#977）。
      const next = message.code === \"room_gone\"
        ? \"新しい招待を確認するか、部屋を作成してください\"
        : \"「参加する」で新しい参加者として参加できます\";
      endParticipation(`${RESUME_FAILURES[message.code]}。${next}`, \"resume-failed\");
      // 部屋ごと終わっているなら、新しく作る導線を出す（#767）。
      if (message.code === \"room_gone\") createForm.hidden = false;
      return;
    }
    if (message.code === \"session_replaced\") {
      // 複製したタブなどが同じ参加者として接続し直した。こちらが再接続すると
      // 取り合いになるので止める。
      endParticipation(
        \"別のタブや端末で同じ参加者として接続し直したため、この画面の接続を終了しました\",
        \"replaced\",
      );
      return;
    }
    if (message.code === \"room_not_found\") {
      // 部屋は終わっているか、コードが違う（#767）。無断で作り直さないので、
      // 新しく作る導線を出す。
      // 会場表示では作成フォームを出せないので、作れるとは案内しない（#791）。
      endParticipation(
        displayMode
          ? \"この部屋は見つかりません。終了したか、URL・部屋コードが違います\"
          : \"この部屋は見つかりません。終了したか、URL・部屋コードが違います。新しく部屋を作ることもできます\",
        \"disconnected\",
      );
      if (!displayMode) createForm.hidden = false;
      return;
    }
    // room_full/room_unavailable/room_busy/client_outdated 等の接続レベルの
    // エラーは client_js.gleam の共有処理が扱う。理由は画面にも出す（#767）。
    if (handleConnectionError(message.code)) {
      if (Object.hasOwn(JOIN_PROBLEMS, message.code)) showProblem(JOIN_PROBLEMS[message.code]);
      return;
    }
    if (!isConnected && message.code === \"session_finished\") {
      // 参加前の拒否（#768）。部屋は続いていない。
      endParticipation(\"この部屋は終了しています。新しく部屋を作ることもできます\", \"disconnected\");
      createForm.hidden = false;
      return;
    }
    if (Object.hasOwn(COMMAND_PROBLEMS, message.code)) {
      noticeEl.textContent = COMMAND_PROBLEMS[message.code];
    }
    // 押下済みだとサーバが言うのに手元の一覧に無いなら、どこかで通知を
    // 取りこぼしている。内容を推測せず state を取り直す（#765）。
    // 古い問題への操作の拒否は、問題切り替えの通知を取りこぼした印（#872）。
    // 後続の通知を待たず、重複抑止付きの再同期で追いつく。
    if (message.code === \"already_buzzed\" || message.code === \"stale_round\") requestSync();
  }

  function handleServerMessage(message) {
    switch (message.type) {
      case \"state\":
        applyState(message);
        break;
      case \"reply\":
        // 直接応答。同じ変更が配信でも届くが revision で一度だけ適用される。
        // 適用済みでも pending の解決は落とさない（#765）。
        if (typeof message.request_id !== \"string\" || !isObject(message.result)) {
          log(`reply message missing expected fields: ${JSON.stringify(message)}`);
          break;
        }
        pending.delete(message.request_id);
        // 退出の成立はこの応答だけで判断する。切断だけでは分からない（#810）。
        if (message.result.type === \"left\") {
          if (message.request_id === leaveRequestId) {
            // 自分で退出したら、終了結果も画面に残さない。
            finishedExport = null;
            const keep = keepHostSeat();
            endParticipation(
              keep ? \"退出しました。部屋が残っていれば、同じ名前で「参加する」を押すと司会に戻れます\" : \"退出しました\",
              \"disconnected\",
              keep,
            );
            log(\"left the room\");
          }
          break;
        }
        // 退出そのものが拒否された（#808）。まだ参加中なので、もう一度退出できる。
        if (message.request_id === leaveRequestId && message.result.type === \"error\") {
          leavingSocket = null;
          leaveRequestId = null;
          leaveButton.disabled = !isConnected;
        }
        if (message.request_id === syncRequestId && message.result.type === \"error\") {
          log(`error [${message.result.code}]: ${message.result.message}`);
          handleSyncRejected();
        } else if (message.result.type === \"error\") {
          handleError(message.result);
        } else {
          applyChange(message.result);
        }
        break;
      case \"error\":
        handleError(message);
        break;
      case \"host_assigned\":
        // 移譲で司会になった本人にだけ届く（#768）。状態の変更ではないので
        // revision は無い。token はログにも画面にも出さない。
        if (typeof message.host_token === \"string\") rememberHostToken(message.host_token);
        log(\"received the host role\");
        break;
      default:
        applyChange(message);
    }
    renderRoleView();
  }

  function sendRequest(type, extra = {}) {
    if (roundId === null) {
      log(\"not joined, ignoring \" + type);
      return;
    }
    const requestId = String(nextRequestId++);
    if (!sendIfOpen({ type, round_id: roundId, request_id: requestId, ...extra })) return;
    // 前の操作の拒否理由は、新しい操作を送った時点で古くなる（#786）。
    // また拒否されれば handleError が改めて表示する。
    noticeEl.textContent = \"\";
    pending.set(requestId, { type, roundId });
    while (pending.size > MAX_PENDING_REQUESTS) {
      pending.delete(pending.keys().next().value);
    }
    renderRoleView();
  }

  function sendCommand(message) {
    const requestId = String(nextRequestId++);
    if (!sendIfOpen({ ...message, request_id: requestId })) return;
    // sendRequest と同じく、前の操作の拒否理由は再送した時点で古くなる（#797）。
    noticeEl.textContent = \"\";
  }

  buzzButton.addEventListener(\"click\", () => {
    noticeEl.textContent = \"\";
    sendRequest(\"buzz\");
  });
  // 司会の操作（#768）。どれも今の問題（round_id）を名指しするので、古い
  // 画面で押しても新しい問題には効かない。
  openButton.addEventListener(\"click\", () => sendRequest(\"open\"));
  closeButton.addEventListener(\"click\", () => sendRequest(\"close\"));
  skipButton.addEventListener(\"click\", () => sendRequest(\"skip\"));
  nextQuestionButton.addEventListener(\"click\", () => {
    // ボタンを無効にするだけでは、無効になる前に入ったクリックを止められない。
    if (nextQuestionHoldTimer !== null || hostCommandPending()) return;
    sendRequest(\"next_question\");
  });
  // 正誤判定（#769）。今の回答者を名指しするので、回答者が変わった後に
  // 古い画面で押しても別の人に点が入らない。応答待ちの間は重ねて送らない。
  const judge = (type) => {
    if (answererId === null || hostCommandPending()) return;
    sendRequest(type, { participant_id: answererId });
  };
  judgeCorrectButton.addEventListener(\"click\", () => judge(\"judge_correct\"));
  judgeIncorrectButton.addEventListener(\"click\", () => judge(\"judge_incorrect\"));
  nextCandidateButton.addEventListener(\"click\", () => {
    if (!hostCommandPending()) sendRequest(\"next_candidate\");
  });
  reopenButton.addEventListener(\"click\", () => {
    if (!hostCommandPending()) sendRequest(\"reopen\");
  });
  historyEl.addEventListener(\"click\", (event) => {
    const data = event?.target?.dataset;
    if (!data?.judgment || !data.participantId) return;
    const key = `${data.roundId}:${data.participantId}`;
    if (correctionHolds.has(key)) return;
    correctionHolds.set(
      key,
      setTimeout(() => {
        correctionHolds.delete(key);
        renderResults();
      }, CORRECTION_HOLD_MS),
    );
    renderResults();
    sendCommand({
      type: \"correct_result\",
      round_id: Number(data.roundId),
      participant_id: data.participantId,
      judgment: data.judgment,
    });
  });
  copyResultsButton.addEventListener(\"click\", () => {
    const text = exportText();
    // 応答までに結果欄の中身が別の部屋のものになったら触れない（#922）。
    const target = exportRoom();
    const stale = () => exportRoom() !== target;
    const fallback = () => {
      if (stale()) return;
      // 非同期の拒否までに訂正が入りうるため、実行時点の表示で欄を更新する
      resultsTextEl.value = exportText();
      resultsTextEl.select?.();
      let copied = false;
      try {
        copied = document.execCommand?.(\"copy\") === true;
      } catch (_) {
        copied = false;
      }
      showExportResult(
        target,
        copied
          ? \"結果をコピーしました\"
          : \"自動でコピーできませんでした。下の欄の結果を選んでコピーしてください\",
      );
    };
    const clipboard = globalThis.navigator?.clipboard;
    if (!clipboard?.writeText) {
      fallback();
      return;
    }
    clipboard.writeText(text).then(() => {
      // コピー中に訂正などで結果が変わったら、古い内容の成功表示を出さない（#993）。
      // 参加待ちや切断で比べる結果が無いときは、成功のまま知らせる。
      const latest = phase !== null || (!isConnected && finishedExport !== null) ? exportText() : text;
      showExportResult(
        target,
        latest === text
          ? \"結果をコピーしました\"
          : \"コピー中に結果が変わりました。もう一度「結果をコピー」を押してください\",
      );
    }, fallback);
  });
  transferSelect.addEventListener(\"change\", () => {
    transferButton.disabled = !transferRunning || transferSelect.value === \"\";
  });
  transferButton.addEventListener(\"click\", () => {
    if (!transferSelect.value) return;
    sendCommand({ type: \"transfer_host\", participant_id: transferSelect.value });
  });
  endButton.addEventListener(\"click\", () => {
    if (!endArmed) {
      endArmed = true;
      endButton.textContent = \"もう一度押すと終了します（取り消せません）\";
      return;
    }
    disarmEnd();
    sendCommand({ type: \"end_session\" });
  });
  // 明示的な退出（#766）。サーバはすぐに参加者を外し、token は使えなくなる。
  // 接続を閉じるだけ（タブを閉じる・再読み込み）は退出ではない。
  // 送れなかった・拒否された場合は退出していないので、復帰情報を残して再試行できる
  // ようにする（#808）。成立はサーバの left 応答で判断する。応答の前に切れたら
  // 復帰情報を残して、通常の再接続に任せる（#810）。
  leaveButton.addEventListener(\"click\", () => {
    if (leavingSocket) return;
    const sent = socket;
    const requestId = String(nextRequestId++);
    if (!sendIfOpen({ type: \"leave\", request_id: requestId })) {
      noticeEl.textContent = \"退出を送信できませんでした。接続を確認して、もう一度お試しください\";
      return;
    }
    noticeEl.textContent = \"\";
    leavingSocket = sent;
    leaveRequestId = requestId;
    leaveButton.disabled = true;
    sent.addEventListener(\"close\", () => {
      if (leavingSocket !== sent) return;
      leavingSocket = null;
      leaveRequestId = null;
    });
  });

  displayRetryButton.addEventListener(\"click\", () => {
    if (socket || !lastJoin) return;
    displayRetryButton.hidden = true;
    cancelReconnect();
    showProblem(\"接続し直しています…\");
    connect(lastJoin.roomId, lastJoin.displayName);
  });

  // 部屋を作る（#767）。作成が確定する（部屋コード付きの state が届く）
  // までは自動再接続しない。送り直すと部屋が二重にできるため。
  createForm.addEventListener(\"submit\", (event) => {
    event.preventDefault();
    if (statusEl.dataset.state === \"outdated\") return;
    if (socket) {
      log(\"already connecting or connected\");
      return;
    }
    const displayName = createNameInput.value.trim();
    if (!displayName || byteLength(displayName) > 64) {
      showProblem(\"名前は1〜64文字で入力してください（UTF-8で64バイト以内）\");
      return;
    }
    cancelReconnect();
    lastJoin = null;
    pendingCreate = { displayName };
    nameInput.value = displayName;
    createButton.disabled = true;
    createNameInput.disabled = true;
    statusEl.textContent = \"部屋を作っています…\";
    connect(null, displayName);
  });

  copyButton.addEventListener(\"click\", () => {
    // navigator.clipboard は https（と localhost）でしか使えない。LAN 内の
    // http で開いたスマホでもコピーできるよう、選択してからの copy に落とす。
    // 押した時点の招待URLに結び付ける（#871）。応答までに部屋が切り替わったら、
    // 別の部屋のURLを選択・コピーしたり案内を出したりしない。
    const url = inviteUrlInput.value;
    const stale = () => inviteUrlInput.value !== url;
    const fallback = () => {
      if (stale()) return;
      inviteUrlInput.select?.();
      let copied = false;
      try {
        copied = document.execCommand?.(\"copy\") === true;
      } catch (_) {
        copied = false;
      }
      copyResultEl.textContent = copied
        ? \"招待URLをコピーしました\"
        : \"自動でコピーできませんでした。選択された招待URLをコピーしてください\";
    };
    const clipboard = globalThis.navigator?.clipboard;
    if (!clipboard?.writeText) {
      fallback();
      return;
    }
    clipboard.writeText(url).then(() => {
      if (stale()) return;
      copyResultEl.textContent = \"招待URLをコピーしました\";
    }, fallback);
  });

  // 招待 URL（/r/部屋コード）から開いたら、名前を入れるだけで参加できる（#767）。
  const invitedRoom = invitedRoomFromPath();
  // 会場表示（/r/部屋コード/display）は名前も入力も無く、すぐ見始める（#768）。
  if (displayMode && invitedRoom !== null) {
    document.body?.classList?.add(\"display-mode\");
    entryEl.hidden = true;
    lastJoin = { roomId: invitedRoom, displayName: \"会場表示\" };
    connect(invitedRoom, \"会場表示\");
    return;
  }
  // 会場表示のパスで部屋コードが無効なら、保存済みの別の部屋へ自動接続せず
  // 案内だけ出す（#870）。
  if (displayMode && invitedRoom === null) {
    document.body?.classList?.add(\"display-mode\");
    entryEl.hidden = true;
    statusEl.textContent = \"会場表示の部屋コードが正しくありません\";
    statusEl.dataset.state = \"resume-failed\";
    return;
  }
  if (invitedRoom !== null) enterInviteMode(invitedRoom);

  // 再読み込み・タブの復元では、保存した参加に自動で戻る（#766）。別の部屋の
  // 招待を開いたときは戻らない（名前を入れて参加すれば新しい参加になる）。
  // コードが無効な招待パスもトップページとは区別し、戻らない（#929）。
  const isInvalidInvite =
    invitedRoom === null && pathSegments.length === 2 && pathSegments[0] === \"r\";
  const savedParticipation = isInvalidInvite ? null : loadResume();
  if (
    savedParticipation &&
    (invitedRoom === null || invitedRoom === savedParticipation.room_id)
  ) {
    roomInput.value = savedParticipation.room_id;
    nameInput.value = savedParticipation.display_name;
    // 自分で退出した司会は、再読み込みでは戻さない。「参加する」で戻る（#897）。
    if (savedParticipation.left) {
      statusEl.textContent = \"退出しています。部屋が残っていれば、同じ名前で「参加する」を押すと司会に戻れます\";
      return;
    }
    lastJoin = {
      roomId: savedParticipation.room_id,
      displayName: savedParticipation.display_name,
    };
    connect(savedParticipation.room_id, savedParticipation.display_name);
  }
})();
</script>
</body>
</html>
"
}
