import gleamroom/client_js

/// The minimal browser client for manually exercising Planning Poker's
/// room join/presence, voting, and reveal behavior end to end.
///
/// Mirrors `web.gleam`'s shape (a single static HTML document with inline
/// CSS/JS, no build tool or framework); the connection/reconnect/log JS both
/// pages have in common is spliced in from `client_js` (#589). It only speaks the wire protocol documented in `docs/planning-poker.md`; it
/// holds no room-domain logic of its own.
pub fn poker_html() -> String {
  "<!doctype html>
<html lang=\"en\">
<head>
<meta charset=\"utf-8\">
<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">
<title>gleam-room planning poker</title>
<style>
  :root { color-scheme: light dark; font-family: system-ui, sans-serif; }
  body { margin: 0 auto; max-width: 40rem; padding: 1rem; }
  fieldset { display: flex; gap: 0.5rem; flex-wrap: wrap; align-items: center; }
  #cards { display: flex; gap: 0.5rem; flex-wrap: wrap; margin: 1rem 0; }
  #cards button {
    padding: 1rem;
    min-width: 3rem;
    font-size: 1.25rem;
    font-weight: bold;
  }
  #cards button[aria-pressed=\"true\"] { outline: 3px solid; }
  #cards button:disabled, #reveal:disabled, #reset:disabled { opacity: 0.5; }
  #participants { padding-left: 1.2rem; }
  #votes { padding-left: 1.2rem; }
  #log {
    height: 12rem;
    overflow-y: auto;
    border: 1px solid currentColor;
    padding: 0.5rem;
    font-family: ui-monospace, monospace;
    font-size: 0.85rem;
  }
  #status[data-state=\"connected\"] { color: green; }
  #status[data-state=\"disconnected\"] { color: crimson; }
</style>
</head>
<body>
<h1>gleam-room planning poker</h1>
<p><a href=\"/\">Buzzer</a></p>

<form id=\"join-form\">
  <fieldset>
    <label>Room <input id=\"room-id\" required autocomplete=\"off\" placeholder=\"ABCD\" maxlength=\"64\"></label>
    <label>Name <input id=\"display-name\" required autocomplete=\"off\" placeholder=\"Alice\" maxlength=\"64\"></label>
    <button type=\"submit\" id=\"join\">Join</button>
    <span id=\"status\" role=\"status\" aria-live=\"polite\" data-state=\"disconnected\">disconnected</span>
  </fieldset>
</form>

<div id=\"cards\">
  <button data-value=\"0\" id=\"card-0\" disabled>0</button>
  <button data-value=\"1\" id=\"card-1\" disabled>1</button>
  <button data-value=\"2\" id=\"card-2\" disabled>2</button>
  <button data-value=\"3\" id=\"card-3\" disabled>3</button>
  <button data-value=\"5\" id=\"card-5\" disabled>5</button>
  <button data-value=\"8\" id=\"card-8\" disabled>8</button>
  <button data-value=\"13\" id=\"card-13\" disabled>13</button>
  <button data-value=\"21\" id=\"card-21\" disabled>21</button>
  <button data-value=\"?\" id=\"card-question\" disabled>?</button>
  <button data-value=\"coffee\" id=\"card-coffee\" disabled>&#9749;</button>
</div>
<fieldset>
  <button id=\"reveal\" disabled>Reveal</button>
  <button id=\"reset\" disabled>Reset round</button>
</fieldset>

<h2>Participants</h2>
<ul id=\"participants\"></ul>

<h2>Votes</h2>
<ul id=\"votes\"></ul>

<h2>Log</h2>
<div id=\"log\"></div>

<script>
(() => {
  const joinForm = document.getElementById(\"join-form\");
  const roomInput = document.getElementById(\"room-id\");
  const nameInput = document.getElementById(\"display-name\");
  const joinButton = document.getElementById(\"join\");
  const statusEl = document.getElementById(\"status\");
  // ボタンの `data-value` HTML 属性ではなくこの対応表で値を持つ。
  // harness.mjs の DOM スタブは実 HTML を解析せず、getElementById で
  // 取り出した要素の dataset は空のまま（#282）。
  const cards = [
    { id: \"card-0\", value: \"0\" },
    { id: \"card-1\", value: \"1\" },
    { id: \"card-2\", value: \"2\" },
    { id: \"card-3\", value: \"3\" },
    { id: \"card-5\", value: \"5\" },
    { id: \"card-8\", value: \"8\" },
    { id: \"card-13\", value: \"13\" },
    { id: \"card-21\", value: \"21\" },
    { id: \"card-question\", value: \"?\" },
    { id: \"card-coffee\", value: \"coffee\" },
  ].map((card) => ({ ...card, el: document.getElementById(card.id) }));
  const revealButton = document.getElementById(\"reveal\");
  const resetButton = document.getElementById(\"reset\");
  const participantsEl = document.getElementById(\"participants\");
  const votesEl = document.getElementById(\"votes\");
  const logEl = document.getElementById(\"log\");

  let socket = null;
  let participants = new Map();
  let phase = \"voting\";
  // サーバーから知らされた最新のラウンド番号（round_id）。0 は未受信。
  let currentRound = 0;
  let votes = [];
  let ownVote = null;
  // 未確定の vote ごとの送信前 ownVote（古い順）。拒否時は null ではなく
  // 末尾の値へ戻す（#575）。応答を待たず連続送信しても、拒否のたびに1段ずつ
  // 受理済みの値へ戻れるよう単一変数ではなくスタックで持つ（#650）。
  let voteRollbacks = [];
  const MAX_VOTE_ROLLBACKS = 32;
  // スタックが上限を超えて捨てた最古の戻し先。スタックが空になった後の拒否は
  // この値へ戻す（捨てると全拒否後に受理済みの値へ戻れない。#655）。
  // undefined は「捨てた値なし」。null は「未投票へ戻す」を表す有効な値。
  let voteRollbackFloor = undefined;
  let lastSentType = null;
  let nextVoteId = 0;
  let confirmedVote = null;
  let confirmedVoteId = 0;
  const pendingVotes = new Map();
  // 上限で追跡から外した未応答票（request_id -> {id, value}）。後から成功応答が届いたら
  // 値を失わず確定票として扱う（#693）。
  const evictedVoteIds = new Map();
  const MAX_PENDING_VOTES = 64;
  let correlatedReplies = false;
  // 自分の reset の直接応答を受けた数ぶん、後続の自己エコー broadcast を捨てる。
  let ownResetEchoes = 0;
  // reset で捨てた旧ラウンドの公開結果。reset 後に遅れて届く旧 revealed の自己エコーを
  // 新ラウンドの reveal と取り違えて旧結果を復活させない（#692）。
  let staleRevealJsons = [];
  let staleRevealLeft = 0;
  // 自分が reveal を送ったラウンドだけ旧自己エコーが遅れて届きうる。他参加者の reveal は
  // broadcast 1通なので旧エコーを持たない（#712）。
  let ownRevealSent = false;
  // 自分の reveal に対する revealed は直接応答と自己エコーの2通届く。reset 前に2通とも
  // 受信済みなら reset 後に旧エコーは来ないので、旧結果として捨ててはならない（#716）。
  let ownRevealedCount = 0;
  // 受理されうる自分の reveal 数 × 2（直接応答+自己エコー）。応答前に複数送ると増える（#734）。
  let ownRevealExpected = 2;
  // 自分の reveal 送信後に受理した公開結果の JSON（重複なし）。内容が異なる連続 reveal の
  // 旧通知を reset 後にすべて捨てるため、最後の votes だけでなく全種類を覚える（#760）。
  let ownRevealSeen = [];
  // 直近の reveal 送信前の追跡状態。rate_limited の拒否で戻す（#718）。
  let revealRollback = null;
  let nextResetId = 0;
  // 自分の vote の成功応答を受けた数ぶん、後続の自己エコー vote_registered を捨てる。
  // reset をまたいで届いた旧ラウンドの自己エコーで has_voted が復活しないようにする（#695）。
  const ownVoteEchoes = new Map();
  // request_id -> reset 送信時点の nextVoteId。これより後の票は reset 後の票（#683）。
  const pendingResets = new Map();
  const MAX_PENDING_RESETS = 8;
  // 上限で追跡から外した reset（旧サーバー互換）。後から届く直接応答と自己エコーを
  // 通常の reset 応答として扱うために keepAfterId だけ覚える（#687）。
  const evictedResets = new Map();

  const WS_PATH = \"/poker/ws\";
  function joinMessage(roomId, displayName) {
    return { type: \"join\", room_id: roomId, display_name: displayName };
  }
  const afterSend = (message) => {
    lastSentType = message.type;
  };
" <> client_js.shared <> "
  function clearVoteRollbacks() {
    voteRollbacks = [];
    voteRollbackFloor = undefined;
    pendingVotes.clear();
    evictedVoteIds.clear();
    confirmedVote = null;
    confirmedVoteId = 0;
  }

  // keepAfterId より後の未応答票は新ラウンドの票として残す。0 なら全て残す（#688）。
  // 自分の reset の成功応答では、reset 送信より後に送った未応答票（id が
  // keepAfterId 超）は新ラウンドの票なので残す。サーバーは reset の後に処理して
  // vote_registered を返すため、消すと選択表示が復元されない（#683）。
  function applyRoundReset(keepAfterId = Infinity) {
    const kept = [...pendingVotes.values()].filter((vote) => vote.id > keepAfterId);
    // 上限で追跡から外した票にも同じ境界を適用する（#969）。
    const keptEvicted = [...evictedVoteIds].filter(([, vote]) => vote.id > keepAfterId);
    if(phase === \"revealed\" && votes.length > 0 && ownRevealSent && ownRevealedCount < ownRevealExpected) {
      const current = JSON.stringify(votes);
      staleRevealJsons = ownRevealSeen.includes(current) ? [...ownRevealSeen] : [...ownRevealSeen, current];
      // 自己エコーは1 reveal あたり直接応答+broadcast の計2通。未到着の分だけ除外する（#720, #734）。
      staleRevealLeft = ownRevealExpected - ownRevealedCount;
    }
    ownRevealSent = false;
    ownRevealedCount = 0;
    ownRevealExpected = 2;
    ownRevealSeen = [];
    phase = \"voting\";
    votes = [];
    ownVote = null;
    clearVoteRollbacks();
    for (const [requestId, vote] of keptEvicted) evictedVoteIds.set(requestId, vote);
    let prior = null;
    for (const vote of kept) {
      pendingVotes.set(String(vote.id), vote);
      voteRollbacks.push({ value: vote.value, prior });
      prior = vote.value;
      ownVote = vote.value;
    }
    for (const participant of participants.values()) {
      participant.has_voted = false;
    }
    updateCardButtons();
    renderParticipants();
    renderVotes();
    log(\"round reset\");
  }

  // round_id の省略は旧形式として受理し、指定値はサーバーが送る正の安全な整数だけを
  // 通す。小数などを採用すると後続の正しい通知を古い扱いにする（#989）。
  function isAcceptableRoundId(roundId) {
    return roundId === undefined || (Number.isSafeInteger(roundId) && roundId > 0);
  }

  function noteRound(roundId) {
    if (typeof roundId === \"number\") currentRound = Math.max(currentRound, roundId);
  }

  function isVoteResult(result) {
    return !!result && ((result.type === \"vote_registered\" &&
        typeof result.participant_id === \"string\") ||
      (result.type === \"error\" &&
        typeof result.code === \"string\" && typeof result.message === \"string\"));
  }

  function isResetResult(result) {
    // 不正な round_id は不正な応答として扱う（#970, #989）。
    return !!result && ((result.type === \"round_reset\" &&
        isAcceptableRoundId(result.round_id)) ||
      (result.type === \"error\" &&
        typeof result.code === \"string\" && typeof result.message === \"string\"));
  }

  function applyResetReply(result, keepAfterId) {
    if (result.type === \"round_reset\") {
      // 番号が適用済み以下の応答では、公開結果などの状態を消さない（#966）。
      const staleReset = typeof result.round_id === \"number\" &&
        result.round_id <= currentRound;
      noteRound(result.round_id);
      // 直接応答の後に自己エコーの broadcast が1通続く。
      ownResetEchoes++;
      if (!staleReset) applyRoundReset(keepAfterId);
    } else {
      log(`error [${result.code}]: ${result.message}`);
      handleConnectionError(result.code);
    }
  }

  function applyVoteReply(message) {
    const resetSource = pendingResets.has(message.request_id) ? pendingResets
      : evictedResets.has(message.request_id) ? evictedResets : null;
    if (resetSource) {
      // 不正な応答で保留を消すと、後続の正しい room_busy を無視してしまう（#958）。
      if (!isResetResult(message.result)) return;
      const keepAfterId = resetSource.get(message.request_id);
      resetSource.delete(message.request_id);
      correlatedReplies = true;
      applyResetReply(message.result, keepAfterId);
      return;
    }
    const result = message.result;
    // 不正な応答で追跡情報を消すと、後続の正しい room_busy を無視してしまう（#965）。
    if (!isVoteResult(result)) return;
    // 未知の参加者の成功応答も同じ理由で、保留を消す前に捨てる（#995）。
    if (result.type === \"vote_registered\" && !participants.has(result.participant_id)) {
      log(`vote registered for unknown participant: ${result.participant_id}`);
      return;
    }
    let pending = pendingVotes.get(message.request_id);
    const evictedVote = pending ? undefined : evictedVoteIds.get(message.request_id);
    if (evictedVote) evictedVoteIds.delete(message.request_id);
    // 上限で捨てた票への room_busy は、票の状態には触れず接続エラーだけ処理する
    // （現接続のタイムアウトは票を捨てても起きている。#675）。リセット前の古い
    // 応答は evictedVoteIds ごと消えているので従来どおり無視される。
    if (evictedVote && result.type === \"error\" && result.code === \"room_busy\") {
      log(`error [${result.code}]: ${result.message}`);
      handleConnectionError(result.code);
      return;
    }
    // 追跡から外した票の成功応答は、保持していた値で確定票を更新する（#693）。
    if (evictedVote && result.type === \"vote_registered\") {
      pending = evictedVote;
    }
    if (!pending) return;
    correlatedReplies = true;
    voteRollbacks = [];
    voteRollbackFloor = undefined;
    pendingVotes.delete(message.request_id);
    if (result.type === \"vote_registered\" && pending.id > confirmedVoteId) {
      confirmedVoteId = pending.id;
      confirmedVote = pending.value;
    }
    ownVote = confirmedVote;
    for (const vote of pendingVotes.values()) {
      if (vote.id > confirmedVoteId) ownVote = vote.value;
    }
    updateCardButtons();
    // The nested result still updates presence/logging and connection errors,
    // but must not enter the legacy value-based rollback path.
    if (result.type === \"error\") {
      log(`error [${result.code}]: ${result.message}`);
      handleConnectionError(result.code);
    } else {
      // 直接応答は未到着の自己エコー枠を消費しない（連続投票で枠が減るのを防ぐ。#732）。
      handleServerMessage(result, true);
      ownVoteEchoes.set(result.participant_id,
        (ownVoteEchoes.get(result.participant_id) || 0) + 1);
    }
  }

  // 接続をまたいで Reveal の追跡状態を持ち越さない（#744）。旧接続の未応答 Reveal が
  // 残ると、新接続での拒否処理後も自己エコー待ちが残り正規の公開通知を捨ててしまう。
  function clearRevealTracking() {
    staleRevealJsons = [];
    staleRevealLeft = 0;
    ownRevealSent = false;
    ownRevealedCount = 0;
    ownRevealExpected = 2;
    ownRevealSeen = [];
    revealRollback = null;
  }

  function resetRoomView() {
    participants = new Map();
    votes = [];
    ownVote = null;
    clearVoteRollbacks();
    ownResetEchoes = 0;
    clearRevealTracking();
    ownVoteEchoes.clear();
    pendingResets.clear();
    evictedResets.clear();
    correlatedReplies = false;
    renderParticipants();
    renderVotes();
    updateCardButtons();
  }

  function setConnected(connected) {
    // 日本語の文言に付けた lang=\"ja\" を、英語表示に戻すときに外す（#938）。
    statusEl.removeAttribute(\"lang\");
    statusEl.textContent = connected ? \"connected\" : \"disconnected\";
    statusEl.dataset.state = connected ? \"connected\" : \"disconnected\";
    joinButton.disabled = connected;
    roomInput.disabled = connected;
    nameInput.disabled = connected;
    revealButton.disabled = !connected;
    resetButton.disabled = !connected;
    updateCardButtons();
  }

  // 投票ボタンは接続中かつ reveal 前だけ押せる。reveal 前なら自分の投票は
  // 何度でも上書きできるため、選択済みでも無効化はしない（受け入れ基準）。
  function updateCardButtons() {
    const connected = statusEl.dataset.state === \"connected\";
    for (const card of cards) {
      card.el.disabled = !connected || phase !== \"voting\";
      card.el.setAttribute(
        \"aria-pressed\",
        card.value === ownVote ? \"true\" : \"false\",
      );
    }
  }

  // 同名の参加者を区別するラベル（#874）。参加者一覧と公開結果で同じ
  // participant_id に同じ番号を使う（participants の挿入順で採番）。
  // 誰かの表示名と一致する番号は飛ばす（#902）。
  function participantLabels() {
    const people = [...participants.values()];
    const names = new Set(people.map((p) => p.display_name));
    const labels = new Map();
    for (const name of names) {
      const sameName = people.filter((p) => p.display_name === name);
      if (sameName.length < 2) continue;
      let number = 0;
      for (const p of sameName) {
        do number += 1;
        while (names.has(`${name} (${number})`));
        labels.set(p.participant_id, `${name} (${number})`);
      }
    }
    return labels;
  }

  function renderParticipants() {
    const labels = participantLabels();
    participantsEl.replaceChildren(
      ...[...participants.values()].map((p) => {
        const li = document.createElement(\"li\");
        const label = labels.get(p.participant_id) ?? p.display_name;
        // 全行に状態を付け、名前の末尾が何であっても状態を読み違えないようにする（#943）。
        li.textContent = `${label} ${p.has_voted ? \"(voted)\" : \"(not voted)\"}`;
        return li;
      }),
    );
  }

  function renderVotes() {
    const labels = participantLabels();
    votesEl.replaceChildren(
      ...votes.map((v) => {
        const li = document.createElement(\"li\");
        const label = labels.get(v.participant_id) ?? v.display_name;
        li.textContent = `${label}: ${v.value ?? \"(no vote)\"}`;
        return li;
      }),
    );
  }

  function isValidVote(v) {
    return (
      typeof v === \"object\" &&
      v !== null &&
      typeof v.participant_id === \"string\" &&
      typeof v.display_name === \"string\" &&
      // 定義外の値を受理するとラウンド番号が進み、後続の正しい票が古い扱いになる（#994）。
      (v.value === null || cards.some((card) => card.value === v.value))
    );
  }

  // room_unavailable は部屋数の上限と一時的な起動失敗の両方で返る。
  const JOIN_PROBLEMS = {
    room_full: \"満員のため参加できません\",
    room_unavailable: \"サーバが混み合っているため部屋に入れません。時間をおいてもう一度お試しください\",
    invalid_display_name: \"名前は1〜64文字で入力してください（改行やタブなどの制御文字は使えません）\",
    invalid_room_id: \"部屋コードが正しくありません\",
  };

  function handleServerMessage(message, isDirectReply = false) {
    switch (message.type) {
      case \"state\":
        // 妥当な JSON でも phase/participants フィールドが欠落・型不一致の
        // ことがある（サーバ側プロトコル変更等）。副作用を始める前に検証し、
        // setConnected(true) 実行済みのまま参加者が更新されない部分適用状態を
        // 避ける（web.gleam #478 と同じ理由）。
        // 配列要素も検証する。null 要素などで setConnected(true) の前後に
        // 例外終了すると部分適用状態が残る（#647）。votes は省略されうる。
        if (
          (message.phase !== \"voting\" && message.phase !== \"revealed\") ||
          !Array.isArray(message.participants) ||
          !message.participants.every(
            (p) =>
              typeof p === \"object\" &&
              p !== null &&
              typeof p.participant_id === \"string\" &&
              typeof p.display_name === \"string\" &&
              typeof p.has_voted === \"boolean\",
          ) ||
          (message.votes !== undefined &&
            (!Array.isArray(message.votes) || !message.votes.every(isValidVote))) ||
          !isAcceptableRoundId(message.round_id)
        ) {
          // 公開前の票の値をログに出さないよう、revealed 以外では votes を除く（#986）。
          const logged = message.phase === \"revealed\" ? message : { ...message, votes: undefined };
          log(`state message missing expected fields: ${JSON.stringify(logged)}`);
          break;
        }
        // join が成立した証拠。ここで初めて試行回数を戻す（web.gleam の #87 と同じ理由）。
        clearJoinTimer();
        reconnectAttempts = 0;
        phase = message.phase;
        // 再 join 先は作り直された部屋かもしれないので、前の番号は引き継がない。
        currentRound = 0;
        noteRound(message.round_id);
        participants = new Map(
          message.participants.map((p) => [p.participant_id, p]),
        );
        // Revealed中にjoinした場合、他参加者が revealed イベントで受け取った
        // のと同じ投票値を state.votes から受け取る(#407)。Voting中は常に
        // 空配列で届く。矛盾して票が入っていても公開前は描画しない（#986）。
        if (phase === \"voting\" && message.votes?.length > 0) {
          log(`state message has votes during voting; ignored ${message.votes.length} vote(s)`);
        }
        votes = phase === \"revealed\" && Array.isArray(message.votes) ? message.votes : [];
        ownVote = null;
        clearVoteRollbacks();
        ownResetEchoes = 0;
        clearRevealTracking();
        ownVoteEchoes.clear();
        pendingResets.clear();
        setConnected(true);
        renderParticipants();
        renderVotes();
        log(`state: phase=${message.phase} ${message.participants.length} participant(s)`);
        break;
      case \"participant_joined\":
        // state ケース（#478）と同じ理由。participant がオブジェクトでない/
        // participant_id が文字列でないと、以降の描画・ログが部分適用状態で
        // 固まるか例外を投げる（#527）。
        if (
          typeof message.participant !== \"object\" ||
          message.participant === null ||
          typeof message.participant.participant_id !== \"string\" ||
          typeof message.participant.display_name !== \"string\" ||
          typeof message.participant.has_voted !== \"boolean\"
        ) {
          log(`participant_joined message missing expected fields: ${JSON.stringify(message)}`);
          break;
        }
        participants.set(message.participant.participant_id, message.participant);
        // Revealed 中の入室は join 後 state の votes（未投票者は value=null の行）と
        // 同じ表示に揃える。Voting 中は votes を使わないので追加しない（#657）。
        if (
          phase === \"revealed\" &&
          !votes.some((v) => v.participant_id === message.participant.participant_id)
        ) {
          votes = [
            ...votes,
            {
              participant_id: message.participant.participant_id,
              display_name: message.participant.display_name,
              value: null,
            },
          ];
          renderVotes();
        }
        renderParticipants();
        log(`joined: ${message.participant.display_name}`);
        break;
      case \"participant_left\":
        if (typeof message.participant_id !== \"string\") {
          log(`participant_left message missing expected fields: ${JSON.stringify(message)}`);
          break;
        }
        participants.delete(message.participant_id);
        // サーバーは退出者の投票を削除する（poker.apply_leave）ので、公開済みの
        // 結果一覧からも同じ participant_id を外して参加者一覧と揃える（#651）。
        votes = votes.filter((v) => v.participant_id !== message.participant_id);
        renderParticipants();
        renderVotes();
        log(`left: ${message.participant_id}`);
        break;
      case \"vote_reply\":
        applyVoteReply(message);
        break;
      case \"vote_registered\": {
        if (typeof message.participant_id !== \"string\") {
          log(`vote_registered message missing expected fields: ${JSON.stringify(message)}`);
          break;
        }
        const participant = participants.get(message.participant_id);
        // 自分の成功応答に対応する自己エコーは、reset をまたいでも状態に反映しない（#695）。
        // 応答が先に has_voted を立てるので、エコーを捨てても表示は欠けない。
        const echoes = isDirectReply ? 0 : ownVoteEchoes.get(message.participant_id) || 0;
        if (echoes > 0) {
          if (echoes === 1) ownVoteEchoes.delete(message.participant_id);
          else ownVoteEchoes.set(message.participant_id, echoes - 1);
          break;
        }
        if (participant) {
          // broadcast_all は発行者本人にも配信するため、同じ vote_registered
          // が reply 経由と broadcast 経由の2回届く（#526）。has_voted は
          // 投票のたびに毎回trueへ上書きされる一意キー相当の値なので、既に
          // trueならこの配信は自己エコーとみなしてスキップする。
          if (participant.has_voted) {
            break;
          }
          participant.has_voted = true;
          renderParticipants();
          log(`vote registered: ${message.participant_id}`);
        } else {
          log(`vote registered for unknown participant: ${message.participant_id}`);
        }
        break;
      }
      case \"revealed\": {
        // state ケース（#478）と同じ理由。votes が配列でないと updateCardButtons
        // 実行済みのまま votes 描画・ログが例外か部分適用状態で固まる（#527）。
        if (!Array.isArray(message.votes) || !message.votes.every(isValidVote)) {
          log(`revealed message missing expected fields: ${JSON.stringify(message)}`);
          break;
        }
        // 不正な番号は新旧を判定できないので、状態を変える前に捨てる（#985, #989）。
        if (!isAcceptableRoundId(message.round_id)) {
          log(`revealed message has invalid round_id: ${JSON.stringify(message)}`);
          break;
        }
        // 同じ理由（#526）で revealed も自己エコーが2回届く。round には
        // position のような一意キーが無いため、直前の revealed と phase・
        // votes 内容が両方一致するかどうかを冪等化キーとして使う。
        // 旧ラウンドの自己エコーは、reset 後に reveal を再送していても新しい reveal の
        // 到着数に数えない。再送の送信・拒否とは独立に、未到着数だけ捨てる（#752）。
        // 新ラウンドの異なる公開結果を先に受理した後でも、未到着の旧エコーは捨てる。
        // phase は問わない（revealed でも旧結果で最新を上書きしない。#756）。
        // round_id があれば旧ラウンドかは番号だけで決まる。値の一致による推定は
        // 同じ結果（全員未投票など）の新ラウンドを捨てるので使わない（#910）。
        if (typeof message.round_id === \"number\") {
          if (message.round_id < currentRound) break;
          noteRound(message.round_id);
        } else if (staleRevealJsons.includes(JSON.stringify(message.votes))) {
          staleRevealLeft--;
          if (staleRevealLeft <= 0) staleRevealJsons = [];
          break;
        }
        if (ownRevealSent) {
          ownRevealedCount++;
          // 内容の履歴は round_id の無い旧サーバー用。番号付き通知は番号で旧ラウンドを
          // 判別できるので蓄積しない（#945）。
          if (typeof message.round_id !== \"number\") {
            const seen = JSON.stringify(message.votes);
            if (!ownRevealSeen.includes(seen)) ownRevealSeen.push(seen);
          }
          // revealed を受けたので reveal は受理済み。以後の rate_limited を reveal への拒否と
          // 取り違えないよう戻し先を捨てる（#726）。
          // 未応答の再送が複数あるときは、到着数から確実に受理済みと言える件数
          // （1件の受理につき2通届くので切り捨て）を引いた残りが無くなるまで保つ（#738）。
          // 1通目は他参加者の公開通知かもしれず、自分の拒否が後から来うる（#750）。
          if (revealRollback !== null) {
            revealRollback.arrived++;
            if (revealRollback.pending <= Math.floor(revealRollback.arrived / 2)) {
              revealRollback = null;
            }
          }
        }
        const alreadyRevealed =
          phase === \"revealed\" && JSON.stringify(votes) === JSON.stringify(message.votes);
        if (alreadyRevealed) {
          break;
        }
        // reset 済みで誰も新ラウンドの票を持たない間に、旧ラウンドと同一内容の revealed が
        // 届いたら旧 reveal の自己エコーとして捨てる（#692）。新ラウンドの reveal は
        // 票が入るので内容が変わるか、票の痕跡（has_voted 等）がある。
        // 新ラウンドで票を入れた痕跡（ownVote・pendingVotes・has_voted）があっても、
        // 未到着の旧エコーが残っている間は同内容の通知を旧エコーとみなす。サーバーは
        // reveal・reset・vote を受信順に処理して配信するので、旧エコーは新ラウンドの
        // 正規の reveal より必ず先に届く。値のある旧投票でも同じ（#740, #742）。
        // 旧エコーの消費は上（#720: 残りが無ければ以後の同内容は新ラウンドの正規通知）。
        // 旧エコーの追跡は新しい公開結果の受理では消さない（#756）。
        phase = \"revealed\";
        votes = message.votes;
        updateCardButtons();
        renderVotes();
        log(`revealed: ${message.votes.length} vote(s)`);
        break;
      }
      case \"round_reset\": {
        // 不正な番号は自己エコーの消費や状態変更の前に捨てる
        // （直接応答の isResetResult と同じ扱い。#973, #989）。
        if (!isAcceptableRoundId(message.round_id)) {
          log(`round_reset message has invalid round_id: ${JSON.stringify(message)}`);
          break;
        }
        // 番号が適用済み以下なら古いか重複した通知なので再適用しない（#957）。
        const staleReset = typeof message.round_id === \"number\" &&
          message.round_id <= currentRound;
        noteRound(message.round_id);
        // 同じ理由（#526）で round_reset も自己エコーが2回届く。自分の reset の
        // 直接応答（vote_reply）を受けるたびに ownResetEchoes を1つ積み、後続の
        // broadcast 1通をその分だけ捨てる: 状態が一致しなくても再適用すると、間に
        // 送った新ラウンドの未応答票を消してしまう（#677）。連続送信・拒否が
        // あっても、応答は request_id で個別に数えるので取り違えない（#681）。
        // 適用済みより新しい番号は自己エコーではない（応答で番号を受けている）。
        if (ownResetEchoes > 0 && (staleReset || typeof message.round_id !== \"number\")) {
          ownResetEchoes--;
          break;
        }
        if (staleReset) break;
        // 自己エコーでなければ、リセット後の状態（voting フェーズ・votes 空・
        // 全員 has_voted=false）と現在の状態が既に一致しているかを冪等化キーにする。
        const alreadyReset =
          phase === \"voting\" &&
          ownVote === null && pendingVotes.size === 0 &&
          votes.length === 0 &&
          ![...participants.values()].some((p) => p.has_voted);
        if (alreadyReset) {
          break;
        }
        // round_id を送るサーバーは、票より前に処理した配信をその票の直接応答より先に
        // 届ける（#908）。まだ応答の無い票は reset の後に処理される新ラウンドの票なので
        // 残す（#688）。番号の無い旧サーバーは順序を保証しないので従来どおり捨てる。
        applyRoundReset(typeof message.round_id === \"number\" ? 0 : Infinity);
        break;
      }
      case \"error\":
        log(`error [${message.code}]: ${message.message}`);
        // room_full/room_unavailable/room_busy 等の接続レベルのエラーは
        // client_js.gleam の共有処理が扱う。
        if (handleConnectionError(message.code)) {
          // 拒否の理由を Join の横の状態欄に出す（#875, #901）。状態は disconnected のまま。
          if (Object.hasOwn(JOIN_PROBLEMS, message.code)) {
            statusEl.setAttribute(\"lang\", \"ja\");
            statusEl.textContent = `${JOIN_PROBLEMS[message.code]}（disconnected）`;
          }
          break;
        }
        // 未決の reveal があるときの rate_limited は reveal への拒否とみなす（#718）。
        // 応答前に reset を送って lastSentType が上書きされても、reset の拒否は request_id 付きの
        // 直接応答で返るので reveal 側として扱う（#726）。応答前に vote を送っても同じ:
        // サーバーは vote の拒否を request_id 付きの vote_reply で返し、通常の error は
        // 受信順で先行する未決の reveal への拒否だけになる（#728）。
        if (message.code === \"rate_limited\" && revealRollback !== null) {
          // 未応答の再送が残っている間は、後続の受理で自己エコーが届きうるので戻さない（#730）。
          if (--revealRollback.pending > 0) {
            ownRevealExpected = Math.max(2, ownRevealExpected - 2);
            // 先に受理の通知が届いていて、残りも全て受理済みと確定したら追跡を終える（#738）。
            if (revealRollback.pending <= Math.floor(revealRollback.arrived / 2)) {
              revealRollback = null;
            }
            break;
          }
          ownRevealSent = revealRollback.sent;
          ownRevealedCount = revealRollback.count;
          ownRevealExpected = revealRollback.expected;
          // 旧エコーの除外は再送と独立なので戻さない（#752）。
          revealRollback = null;
          break;
        }
        // Compatibility fallback only: the updated server always correlates
        // this client's vote errors, so card values are never used to match them.
        if (!correlatedReplies && (
          message.code === \"round_already_revealed\" ||
          message.code === \"voter_not_joined\" ||
          message.code === \"invalid_card\" ||
          (message.code === \"rate_limited\" && lastSentType === \"vote\")
        )) {
          // vote が楽観的に反映した ownVote/aria-pressed をサーバーの拒否に
          // 合わせて巻き戻す（reveal との競合などで届いた vote が拒否される
          // ケース。参加者リストの✓は元々サーバー権威なので不整合はない）。
          // rate_limited は vote 以外（reveal/reset）でも発生しうるため、
          // 直前に送信したメッセージ種別が vote のときだけロールバックする
          // （WebSocket はメッセージ順序を保証し、サーバーは受信順に1件ずつ
          // 処理するため、1件ずつ送って応答を待つ限り、直前送信と直後に届く
          // エラーは対応する）。
          // 既知の制約（#525）: vote の直後に応答を待たず reveal 等を送ると
          // lastSentType が上書きされ、vote への rate_limited を取り違えて
          // ロールバックしない。サーバーの rate_limited は拒否した種別を
          // 返さず、成功応答（vote_registered）も自分のものか判別できないため、
          // クライアントだけでは区別できない。実害はレート制限（30通/30秒）に
          // 達した状態での本人画面の表示ずれのみで、次の state/round_reset で
          // 直る。厳密にするなら rate_limited に拒否した種別
          // （例: rejected_type）を足す案があるが、費用に見合わず見送った。
          // 戻し先は null ではなく送信前の値（2回目以降の vote が拒否されても、
          // サーバーに残っている前回の投票を見失わない。#575）。
          // 拒否通知は拒否した種別を返さないため、直近の vote を拒否されたものと
          // みなして1段戻す。履歴が空なら（対応する vote が無い）何もしない。
          // 拒否された vote の値がエラーに載っている場合（rate_limited, #659）は、
          // 先に拒否され後の vote が受理される混在でも取り違えないよう、その値の
          // 履歴を取り除く。最新でなければ ownVote（最新の送信値）は変えない。
          // 受理済みの履歴は残るため、同じ値が複数あるときは最古ではなく最新の
          // 一致を選ぶ（古い受理済みの同値へ誤対応しない。#661）。
          if (typeof message.value === \"string\") {
            const index = voteRollbacks.findLastIndex((entry) => entry.value === message.value);
            if (index >= 0) {
              const [removed] = voteRollbacks.splice(index, 1);
              if (index === voteRollbacks.length) {
                ownVote = removed.prior;
                updateCardButtons();
              } else {
                voteRollbacks[index].prior = removed.prior;
              }
            } else if (voteRollbackFloor !== undefined) {
              // 一致する履歴が無い値付き拒否は、上限超過で捨てた最古の vote への
              // もの（#665）。残りの最古の戻し先を床値へつなぎ、履歴が空なら戻す。
              if (voteRollbacks.length > 0) {
                voteRollbacks[0].prior = voteRollbackFloor;
              } else {
                ownVote = voteRollbackFloor;
                updateCardButtons();
              }
              voteRollbackFloor = undefined;
            }
          } else if (voteRollbacks.length > 0) {
            ownVote = voteRollbacks.pop().prior;
            updateCardButtons();
          } else if (voteRollbackFloor !== undefined) {
            // 上限超過で捨てた最古の戻し先（#655）。1回だけ使う。
            ownVote = voteRollbackFloor;
            voteRollbackFloor = undefined;
            updateCardButtons();
          }
        }
        break;
      default:
        log(`unrecognized message: ${JSON.stringify(message)}`);
    }
  }

  for (const card of cards) {
    card.el.addEventListener(\"click\", () => {
      // Bound memory if a peer stops acknowledging votes. Normal responses
      // release entries immediately; card changes do not wait for a reply.
      if (pendingVotes.size >= MAX_PENDING_VOTES) {
        if (correlatedReplies) {
          log(\"too many unacknowledged votes; waiting for the server to reply\");
          return;
        }
        // 相関応答を一度も受けていない（旧サーバー）間は request_id で解放
        // されないため、最古の未応答票を捨てて上限を保つ（#673）。
        const evicted = pendingVotes.keys().next().value;
        evictedVoteIds.set(evicted, pendingVotes.get(evicted));
        pendingVotes.delete(evicted);
        if (evictedVoteIds.size > MAX_PENDING_VOTES) {
          evictedVoteIds.delete(evictedVoteIds.keys().next().value);
        }
      }
      const id = ++nextVoteId;
      const requestId = String(id);
      if (!sendIfOpen({ type: \"vote\", value: card.value, request_id: requestId })) return;
      pendingVotes.set(requestId, { id, value: card.value });
      voteRollbacks.push({ value: card.value, prior: ownVote });
      if (voteRollbacks.length > MAX_VOTE_ROLLBACKS) voteRollbackFloor = voteRollbacks.shift().prior;
      ownVote = card.value;
      updateCardButtons();
    });
  }

  revealButton.addEventListener(\"click\", () => {
    // 自分が reveal を送ったので、以降に届く同内容の revealed は新ラウンドの正規通知
    // として受ける（未投票のまま Reveal→Reset→Reveal でも捨てない、#712）。
    if (sendIfOpen({ type: \"reveal\" })) {
      // rate_limited で拒否されたら、この再送は未到着の自己エコーを生まないので
      // 送信前の追跡状態へ戻す（#718）。
      // 未応答の再送が複数あるときは最初の送信前の状態を保ち、全件が拒否されたときに戻す（#730）。
      if (revealRollback === null) {
        revealRollback = { sent: ownRevealSent, count: ownRevealedCount, expected: ownRevealExpected, pending: 1, arrived: 0 };
      } else {
        revealRollback.pending++;
      }
      // 未到着の通知が残っている間の再送は、その分に新しい2通を足す（#734）。
      const outstanding = ownRevealSent ? Math.max(0, ownRevealExpected - ownRevealedCount) : 0;
      ownRevealExpected = outstanding + 2;
      ownRevealSent = true;
      ownRevealedCount = 0;
    }
  });

  resetButton.addEventListener(\"click\", () => {
    // 自分の reset は直接応答（vote_reply）と broadcast の2通で戻る（#677）。
    // 拒否は直接応答のエラーだけで返るので、request_id で成否を個別に数える（#681）。
    // 応答が届かない間に無制限に増えないよう上限を設ける（#685）。投票と同じく、
    // 相関応答を一度も受けていない旧サーバーでは解放されないので最古を捨てる。
    if (pendingResets.size >= MAX_PENDING_RESETS) {
      if (correlatedReplies) {
        log(\"too many unacknowledged resets; waiting for the server to reply\");
        return;
      }
      const evicted = pendingResets.keys().next().value;
      evictedResets.set(evicted, pendingResets.get(evicted));
      pendingResets.delete(evicted);
      if (evictedResets.size > MAX_PENDING_RESETS) {
        evictedResets.delete(evictedResets.keys().next().value);
      }
    }
    const requestId = \"r\" + String(++nextResetId);
    if (sendIfOpen({ type: \"reset\", request_id: requestId })) pendingResets.set(requestId, nextVoteId);
  });
})();
</script>
</body>
</html>
"
}
