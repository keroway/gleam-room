// 司会・参加者・会場表示の画面と受付の段階（#768）。どのボタンを出すかは
// サーバの state と通知（self_role・phase）だけで決める。権限はサーバが
// 確かめるので、ここで見るのは案内として正しい部品が出ているかどうか。
import { test } from "node:test";
import assert from "node:assert/strict";
import { startClient, flapWithoutJoining } from "./harness.mjs";
import {
  buzzerState,
  buzzAccepted,
  error,
  INSTANCE,
  lastSent,
  participant,
  participantJoined,
  phaseChanged,
  reply,
  roundReset,
} from "./buzzer-wire.mjs";

const RESUME_KEY = "gleamroom.buzzer.resume";

function send(socket, message) {
  socket.handlers.message?.({ data: JSON.stringify(message) });
}

function joinAs(client, state) {
  client.submitJoin();
  const socket = client.latestSocket();
  socket.handlers.open?.();
  send(socket, state);
  return socket;
}

const people = [
  participant("host", "Host", { role: "host" }),
  participant("alice", "Alice"),
  participant("bob", "Bob"),
  participant("carol", "Carol", { connected: false }),
];

const asHost = (overrides = {}) =>
  buzzerState({ selfId: "host", selfRole: "host", phase: "waiting", participants: people, ...overrides });

const asPlayer = (overrides = {}) =>
  buzzerState({ selfId: "alice", selfRole: "player", phase: "waiting", participants: people, ...overrides });

test("参加者は受付前は押せず、受付が始まると押せる。最初の BUZZ で回答者を出す", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asPlayer());
    assert.equal(client.isDisabled("buzz"), true, "受付前なのに押せる");
    assert.match(client.textOf("phase"), /受付前/);
    assert.equal(client.node("player-help").hidden, false, "参加者向けの説明が無い");
    assert.equal(client.node("host-panel").hidden, true, "参加者に司会の操作が出ている");

    send(socket, phaseChanged(2, "open"));
    assert.equal(client.isDisabled("buzz"), false);
    assert.match(client.textOf("phase"), /受付中/);

    send(socket, buzzAccepted(3, { participantId: "bob", displayName: "Bob" }));
    assert.match(client.textOf("phase"), /回答者：Bob/);
    // 回答者が決まった後も、まだ押していなければ押せる（順番に積まれる）。
    assert.equal(client.isDisabled("buzz"), false);
  } finally {
    client.dispose();
  }
});

test("参加者一覧で司会が分かり、人数は参加者だけを数える", () => {
  const client = startClient();
  try {
    joinAs(client, asPlayer());
    assert.deepEqual(client.childTextContents("participants"), [
      "Host（司会・接続中）",
      "Alice（参加者・接続中）",
      "Bob（参加者・接続中）",
      "Carol（参加者・切断中）",
    ]);
    assert.equal(client.textOf("participant-count"), "（3人）");
  } finally {
    client.dispose();
  }
});

test("表示名の末尾が印に見えても、実際の役割と接続状態を区別できる（#980）", () => {
  const client = startClient();
  try {
    joinAs(
      client,
      asHost({
        participants: [
          participant("host", "Host", { role: "host" }),
          participant("p1", "Host（司会）"),
          participant("p2", "Carol", { connected: false }),
          participant("p3", "Carol（切断中）"),
        ],
      }),
    );
    assert.deepEqual(client.childTextContents("participants"), [
      "Host（司会・接続中）",
      "Host（司会）（参加者・接続中）",
      "Carol（参加者・切断中）",
      "Carol（切断中）（参加者・接続中）",
    ]);
  } finally {
    client.dispose();
  }
});

test("司会には操作パネルが出て BUZZ は出ない。段階に合う操作だけ押せる", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    assert.equal(client.node("host-panel").hidden, false);
    assert.equal(client.node("buzz").hidden, true, "司会に BUZZ が出ている");
    const enabled = () =>
      ["open-acceptance", "close-acceptance", "skip", "next-question"].filter(
        (id) => !client.isDisabled(id),
      );
    assert.deepEqual(enabled(), ["open-acceptance", "next-question"]);

    client.click("open-acceptance");
    const open = lastSent(socket, "open");
    assert.deepEqual({ type: open.type, round: open.round_id }, { type: "open", round: 1 });
    // 応答待ちの間は段階の操作を重ねて送れない。
    assert.deepEqual(enabled(), []);
    send(socket, reply(open.request_id, phaseChanged(2, "open")));
    assert.deepEqual(enabled(), ["close-acceptance", "skip", "next-question"]);

    send(socket, buzzAccepted(3, { participantId: "alice", displayName: "Alice" }));
    assert.deepEqual(enabled(), ["skip", "next-question"]);
    assert.match(client.textOf("phase"), /回答者：Alice/);

    client.click("next-question");
    const next = lastSent(socket, "next_question");
    assert.equal(next.round_id, 1);
    send(socket, reply(next.request_id, roundReset(4, 2)));
    // 問題が変わった直後は「次の問題へ」をしばらく押せない（二重クリック対策）。
    assert.deepEqual(enabled(), ["open-acceptance"]);
    client.runTimers();
    assert.deepEqual(enabled(), ["open-acceptance", "next-question"]);
    client.click("open-acceptance");
    assert.equal(lastSent(socket, "open").round_id, 2, "新しい問題の round を名指ししていない");
  } finally {
    client.dispose();
  }
});

test("誰も押していない問題を閉じると、通知でも再同期でも受付し直せない（#847）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost({ phase: "open" }));
    client.click("skip");
    const skip = lastSent(socket, "skip");
    send(socket, reply(skip.request_id, { ...phaseChanged(2, "waiting"), closed: true }));
    assert.match(client.textOf("phase"), /この問題は終わりました/);
    assert.equal(client.isDisabled("open-acceptance"), true);
    assert.equal(client.isDisabled("next-question"), false);

    send(socket, { ...asHost({ revision: 2 }), closed: true });
    assert.match(client.textOf("phase"), /この問題は終わりました/);
    assert.equal(client.isDisabled("open-acceptance"), true);

    send(socket, roundReset(3, 2));
    assert.match(client.textOf("phase"), /受付前/);
    assert.equal(client.isDisabled("open-acceptance"), false);
  } finally {
    client.dispose();
  }
});

test("「次の問題へ」を素早く2回押しても問題は1つしか進まない", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost({ phase: "locked" }));
    client.click("next-question");
    const first = lastSent(socket, "next_question");
    // 1回目の応答が2回目のクリックより先に届いた場合。
    send(socket, reply(first.request_id, roundReset(2, 2)));
    client.click("next-question");
    const sent = socket.sent.map((raw) => JSON.parse(raw)).filter((m) => m.type === "next_question");
    assert.equal(sent.length, 1, "2回目のクリックで問題がもう1つ進む");
  } finally {
    client.dispose();
  }
});

test("閉じた問題の押順が残っている間は受付を開き直せない", () => {
  const client = startClient();
  try {
    joinAs(client, asHost({
      phase: "waiting",
      buzzes: [{ participant_id: "alice", display_name: "Alice", position: 1 }],
    }));
    assert.equal(client.isDisabled("open-acceptance"), true);
    assert.equal(client.isDisabled("next-question"), false);
  } finally {
    client.dispose();
  }
});

test("会場表示へのリンクは部屋コードの /display を指す", () => {
  const client = startClient();
  try {
    joinAs(client, asHost());
    assert.equal(client.node("display-link").href, "http://127.0.0.1:4000/r/R/display");
  } finally {
    client.dispose();
  }
});

test("部屋の終了は2回押して確定する", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    client.click("end-session");
    assert.equal(lastSent(socket, "end_session"), undefined, "1回目で終了を送った");
    assert.match(client.textOf("end-session"), /もう一度押すと終了/);
    client.click("end-session");
    assert.ok(lastSent(socket, "end_session"));

    send(socket, phaseChanged(2, "finished"));
    assert.match(client.textOf("phase"), /終了しました/);
    for (const id of ["open-acceptance", "next-question", "end-session", "transfer-host"]) {
      assert.equal(client.isDisabled(id), true, `終了後も ${id} が押せる`);
    }
  } finally {
    client.dispose();
  }
});

test("レート制限で拒否された部屋の終了を再試行して成功したら、拒否の案内を消す（#797）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    client.click("end-session");
    client.click("end-session");
    const first = lastSent(socket, "end_session");
    send(socket, reply(first.request_id, error("rate_limited")));
    assert.match(client.textOf("notice"), /少し待って/, "拒否直後に理由が読めない");

    client.click("end-session");
    client.click("end-session");
    const retry = lastSent(socket, "end_session");
    assert.notEqual(retry.request_id, first.request_id);
    send(socket, reply(retry.request_id, phaseChanged(2, "finished")));
    assert.match(client.textOf("phase"), /終了しました/);
    assert.equal(client.textOf("notice"), "", "成功後も拒否の案内が残っている");
  } finally {
    client.dispose();
  }
});

test("終了した部屋では参加者も押せない", () => {
  const client = startClient();
  try {
    joinAs(client, asPlayer({ phase: "finished" }));
    assert.equal(client.isDisabled("buzz"), true);
    assert.equal(client.node("player-help").hidden, true);
  } finally {
    client.dispose();
  }
});

test("司会を渡せる相手は接続中の参加者だけで、選んだ相手の id を送る", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    assert.deepEqual(client.childTextContents("transfer-target"), ["Alice", "Bob"]);
    client.node("transfer-target").value = "bob";
    client.click("transfer-host");
    const sent = lastSent(socket, "transfer_host");
    assert.equal(sent.participant_id, "bob");
    assert.equal(typeof sent.request_id, "string");
  } finally {
    client.dispose();
  }
});

test("同じ表示名の参加者は一覧と移譲先で対応する印が付き、選んだ方の id を送る（#850）", () => {
  const client = startClient();
  try {
    const socket = joinAs(
      client,
      asHost({ participants: [participant("host", "Host", { role: "host" }), participant("p1", "Alex")] }),
    );
    assert.deepEqual(client.childTextContents("transfer-target"), ["Alex"]);
    send(socket, participantJoined(2, participant("p2", "Alex")));
    assert.deepEqual(client.childTextContents("transfer-target"), ["Alex #p1", "Alex #p2"]);
    assert.deepEqual(client.childTextContents("participants"), ["Host（司会・接続中）", "Alex #p1（参加者・接続中）", "Alex #p2（参加者・接続中）"]);
    client.node("transfer-target").value = "p2";
    client.click("transfer-host");
    assert.equal(lastSent(socket, "transfer_host").participant_id, "p2");
    send(socket, { type: "participant_left", room_instance_id: INSTANCE, revision: 3, participant_id: "p1" });
    assert.deepEqual(client.childTextContents("participants"), ["Host（司会・接続中）", "Alex（参加者・接続中）"]);
    assert.deepEqual(client.childTextContents("transfer-target"), ["Alex"]);
  } finally {
    client.dispose();
  }
});

test("ID の先頭が同じ同名の参加者は、区別できる長さまで印を伸ばす（#850）", () => {
  const client = startClient();
  try {
    joinAs(client, asHost({ participants: [participant("abcd1x", "Alex"), participant("abcd2y", "Alex")] }));
    assert.deepEqual(client.childTextContents("participants"), [
      "Alex #abcd1（参加者・接続中）",
      "Alex #abcd2（参加者・接続中）",
    ]);
  } finally {
    client.dispose();
  }
});

test("同名識別用の印が別の参加者の表示名と一致するときは、印を伸ばして見分ける（#868）", () => {
  const client = startClient();
  try {
    joinAs(
      client,
      asHost({
        participants: [
          participant("host", "Host", { role: "host" }),
          participant("aBcD_1", "A"),
          participant("eFgH_1", "A"),
          participant("iJkL_1", "A #aBcD"),
        ],
      }),
    );
    const labels = client.childTextContents("participants");
    assert.equal(new Set(labels).size, labels.length);
    assert.deepEqual(labels, [
      "Host（司会・接続中）",
      "A #aBcD_（参加者・接続中）",
      "A #eFgH（参加者・接続中）",
      "A #aBcD（参加者・接続中）",
    ]);
  } finally {
    client.dispose();
  }
});

test("選んだ移譲先が切断したら未選択になり、別の相手へ送らず選び直すまで押せない", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    client.node("transfer-target").value = "bob";
    send(socket, { type: "participant_disconnected", room_instance_id: INSTANCE, revision: 2, participant_id: "bob" });
    assert.equal(client.node("transfer-target").value, "");
    assert.equal(client.isDisabled("transfer-host"), true);
    client.click("transfer-host");
    assert.equal(lastSent(socket, "transfer_host"), undefined);
    send(socket, { type: "participant_reconnected", room_instance_id: INSTANCE, revision: 3, participant_id: "bob" });
    client.node("transfer-target").value = "alice";
    send(socket, { type: "participant_reconnected", room_instance_id: INSTANCE, revision: 4, participant_id: "bob" });
    assert.equal(client.node("transfer-target").value, "alice");
    assert.equal(client.isDisabled("transfer-host"), false);
  } finally {
    client.dispose();
  }
});

test("切断で未選択になったあと、接続中の相手を選び直した直後に司会を渡せる（#801）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    client.node("transfer-target").value = "bob";
    send(socket, { type: "participant_disconnected", room_instance_id: INSTANCE, revision: 2, participant_id: "bob" });
    assert.equal(client.isDisabled("transfer-host"), true);
    client.node("transfer-target").value = "alice";
    client.change("transfer-target");
    assert.equal(client.isDisabled("transfer-host"), false);
    client.click("transfer-host");
    assert.equal(lastSent(socket, "transfer_host").participant_id, "alice");
    client.node("transfer-target").value = "";
    client.change("transfer-target");
    assert.equal(client.isDisabled("transfer-host"), true);
  } finally {
    client.dispose();
  }
});

test("選んだ移譲先の切断で候補が一度ゼロになっても、後から来た人を自動選択しない（#790）", () => {
  const client = startClient();
  try {
    const socket = joinAs(
      client,
      asHost({ participants: [participant("host", "Host", { role: "host" }), participant("bob", "Bob")] }),
    );
    assert.equal(client.node("transfer-target").value, "bob");
    send(socket, { type: "participant_disconnected", room_instance_id: INSTANCE, revision: 2, participant_id: "bob" });
    assert.equal(client.isDisabled("transfer-host"), true);
    send(socket, participantJoined(3, participant("alice", "Alice")));
    assert.equal(client.node("transfer-target").value, "");
    assert.equal(client.isDisabled("transfer-host"), true);
    client.click("transfer-host");
    assert.equal(lastSent(socket, "transfer_host"), undefined);
    client.node("transfer-target").value = "alice";
    send(socket, participantJoined(4, participant("dave", "Dave")));
    assert.equal(client.node("transfer-target").value, "alice");
    assert.equal(client.isDisabled("transfer-host"), false);
  } finally {
    client.dispose();
  }
});

test("司会を渡すと参加者になり、保存していた司会 token を消す", () => {
  const storage = {
    [RESUME_KEY]: JSON.stringify({
      room_id: "R",
      display_name: "N",
      room_instance_id: INSTANCE,
      resume_token: "resume-secret",
      host_token: "host-secret",
    }),
  };
  const client = startClient({ storage });
  try {
    const socket = client.latestSocket();
    socket.handlers.open?.();
    const resume = JSON.parse(socket.sent[0]);
    assert.equal(resume.type, "resume");
    assert.equal(resume.host_token, "host-secret", "司会 token を添えて戻っていない");
    send(socket, asHost());

    send(socket, { type: "host_transferred", room_instance_id: INSTANCE, revision: 2, from: "host", to: "alice" });
    assert.equal(client.node("host-panel").hidden, true);
    assert.equal(client.node("buzz").hidden, false);
    assert.match(client.textOf("notice"), /司会を渡しました/);
    const saved = JSON.parse(client.storage.get(RESUME_KEY));
    assert.equal(saved.host_token, undefined);
    assert.equal(saved.resume_token, "resume-secret");
  } finally {
    client.dispose();
  }
});

const hostSession = {
  [RESUME_KEY]: JSON.stringify({
    room_id: "R",
    display_name: "N",
    room_instance_id: INSTANCE,
    resume_token: "resume-secret",
    host_token: "host-secret",
  }),
};

function resumeAsHost(client, state = asHost()) {
  const socket = client.latestSocket();
  socket.handlers.open?.();
  send(socket, state);
  return socket;
}

function leave(client, socket) {
  client.click("leave");
  send(socket, reply(lastSent(socket, "leave").request_id, { type: "left" }));
}

test("司会が退出しても司会 token を残し、「参加する」で司会に戻れる（#897）", () => {
  const client = startClient({ storage: hostSession });
  try {
    leave(client, resumeAsHost(client));
    assert.match(client.textOf("status"), /司会に戻れます/);
    assert.equal(client.pendingTimers(), 0, "退出後に再接続を予約した");

    client.submitJoin("R", "N");
    const next = client.latestSocket();
    next.handlers.open?.();
    const resume = JSON.parse(next.sent[0]);
    assert.equal(resume.type, "resume");
    assert.equal(resume.host_token, "host-secret");
    send(next, { ...asHost(), host_token: "host-secret" });
    assert.equal(client.node("host-panel").hidden, false);
    assert.equal(JSON.parse(client.storage.get(RESUME_KEY)).left, undefined);
  } finally {
    client.dispose();
  }
});

test("退出した司会は再読み込みでは自動で戻らない（#897）", () => {
  const first = startClient({ storage: hostSession });
  let stored;
  try {
    leave(first, resumeAsHost(first));
    stored = first.storage.get(RESUME_KEY);
  } finally {
    first.dispose();
  }
  const client = startClient({ storage: { [RESUME_KEY]: stored } });
  try {
    assert.equal(client.sockets.length, 0, "退出したのに自動で接続した");
    assert.match(client.textOf("status"), /司会に戻れます/);
    assert.equal(client.node("display-name").value, "N");
  } finally {
    client.dispose();
  }
});

test("終了した部屋で司会が退出したら、戻れないので復帰情報を消す（#897）", () => {
  const client = startClient({ storage: hostSession });
  try {
    leave(client, resumeAsHost(client, asHost({ phase: "finished" })));
    assert.equal(client.storage.get(RESUME_KEY), undefined);
    assert.doesNotMatch(client.textOf("status"), /司会に戻れます/);
  } finally {
    client.dispose();
  }
});

test("参加者一覧が司会だけでも token を残し、部屋が終わっていれば room_gone で消す（#897）", () => {
  const client = startClient({ storage: hostSession });
  try {
    const alone = asHost({ participants: [participant("host", "Host", { role: "host" })] });
    // 退出と同時に参加した人の通知は届かないことがあるので、一覧では判断しない。
    leave(client, resumeAsHost(client, alone));
    assert.equal(JSON.parse(client.storage.get(RESUME_KEY)).host_token, "host-secret");

    client.submitJoin("R", "N");
    const next = client.latestSocket();
    next.handlers.open?.();
    send(next, { type: "error", code: "room_gone", message: "x" });
    assert.equal(client.storage.get(RESUME_KEY), undefined);
  } finally {
    client.dispose();
  }
});

test("resume の応答に付いた司会 token を保存し直す（host_assigned を取りこぼした場合）", () => {
  const storage = {
    [RESUME_KEY]: JSON.stringify({
      room_id: "R",
      display_name: "N",
      room_instance_id: INSTANCE,
      resume_token: "resume-secret",
    }),
  };
  const client = startClient({ storage });
  try {
    const socket = client.latestSocket();
    socket.handlers.open?.();
    assert.equal(JSON.parse(socket.sent[0]).host_token, undefined);
    send(socket, { ...asHost(), host_token: "seat-secret" });
    const saved = JSON.parse(client.storage.get(RESUME_KEY));
    assert.equal(saved.host_token, "seat-secret");
    assert.equal(saved.resume_token, "resume-secret");
    assert.ok(!client.logs.join("\n").includes("seat-secret"));
  } finally {
    client.dispose();
  }
});

test("司会を受け取ると操作パネルが出て、届いた司会 token を保存する（ログには出さない）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, { ...asPlayer(), resume_token: "resume-secret" });
    send(socket, { type: "host_transferred", room_instance_id: INSTANCE, revision: 2, from: "host", to: "alice" });
    send(socket, { type: "host_assigned", host_token: "new-host-secret" });
    assert.equal(client.node("host-panel").hidden, false);
    assert.match(client.textOf("notice"), /あなたが司会になりました/);
    assert.equal(JSON.parse(client.storage.get(RESUME_KEY)).host_token, "new-host-secret");
    assert.ok(!client.logs.join("\n").includes("new-host-secret"));
    assert.deepEqual(client.childTextContents("participants").slice(0, 2), ["Host（参加者・接続中）", "Alice（司会・接続中）"]);
  } finally {
    client.dispose();
  }
});

test("操作が通らなかった理由を画面に出し、接続は続ける", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asPlayer());
    client.click("buzz");
    send(socket, reply(lastSent(socket, "buzz").request_id, error("not_accepting")));
    assert.match(client.textOf("notice"), /まだ受付が始まっていません/);
    assert.equal(client.connectionState(), "connected");
  } finally {
    client.dispose();
  }
});

test("終了した部屋に参加しようとすると理由を出し、新しく作る導線を出す", () => {
  const client = startClient();
  try {
    client.submitJoin();
    const socket = client.latestSocket();
    socket.handlers.open?.();
    send(socket, error("session_finished"));
    assert.match(client.textOf("status"), /終了しています/);
    assert.equal(client.pendingTimers(), 0);
    assert.equal(client.node("create-form").hidden, false);
  } finally {
    client.dispose();
  }
});

test("会場表示は名前を入れずにすぐ watch で見始め、操作部品を出さない", () => {
  const client = startClient({ pathname: "/r/k7m2qx/display" });
  try {
    assert.equal(client.node("entry").hidden, true, "入力欄が出ている");
    const socket = client.latestSocket();
    assert.ok(socket, "会場表示が接続していない");
    socket.handlers.open?.();
    assert.deepEqual(JSON.parse(socket.sent[0]), { type: "watch", v: 2, room_id: "K7M2QX" });

    send(socket, buzzerState({ selfId: null, selfRole: "display", phase: "open", participants: people }));
    assert.equal(client.connectionState(), "connected");
    assert.equal(client.node("buzz").hidden, true);
    assert.equal(client.node("host-panel").hidden, true);
    assert.equal(client.node("leave").hidden, true);
    // 招待は静的 HTML で hidden。会場表示では一度も表示しない。
    assert.notEqual(client.node("invite").hidden, false, "会場表示に招待が出ている");
    assert.equal(client.node("display-help").hidden, false);
    assert.match(client.textOf("phase"), /受付中/);

    send(socket, buzzAccepted(2, { participantId: "bob", displayName: "Bob" }));
    assert.match(client.textOf("phase"), /回答者：Bob/);
    assert.deepEqual(client.childTextContents("buzzes"), ["Bob"]);
    assert.equal(client.storage.get(RESUME_KEY), undefined, "会場表示が参加情報を保存した");
  } finally {
    client.dispose();
  }
});

test("会場表示は切れても入力欄を出さず、自動で見直す", () => {
  const client = startClient({ pathname: "/r/K7M2QX/display" });
  try {
    const socket = client.latestSocket();
    socket.handlers.open?.();
    send(socket, buzzerState({ selfId: null, selfRole: "display" }));
    socket.handlers.close?.();
    assert.equal(client.node("entry").hidden, true);
    client.runTimers();
    const next = client.latestSocket();
    assert.notEqual(next, socket);
    next.handlers.open?.();
    assert.equal(JSON.parse(next.sent[0]).type, "watch");
  } finally {
    client.dispose();
  }
});

test("終了した部屋の会場表示は、接続が閉じても最終結果を残して再接続しない", () => {
  const client = startClient({ pathname: "/r/K7M2QX/display" });
  try {
    const socket = client.latestSocket();
    socket.handlers.open?.();
    send(socket, buzzerState({ selfId: null, selfRole: "display", phase: "finished", participants: people }));
    const before = client.textOf("phase");
    socket.handlers.close?.();
    client.runTimers();
    assert.equal(client.sockets.length, 1, "再接続して結果を失う");
    assert.equal(client.textOf("phase"), before);
    assert.equal(client.node("results").hidden, false);
    assert.match(client.textOf("status"), /最終結果/);
    assert.equal(client.connectionState(), "disconnected");
  } finally {
    client.dispose();
  }
});

test("会場表示は自動再接続を使い切ると再試行を案内し、再試行で watch から復旧する", () => {
  const client = startClient({ pathname: "/r/K7M2QX/display" });
  try {
    const socket = client.latestSocket();
    socket.handlers.open?.();
    send(socket, buzzerState({ selfId: null, selfRole: "display" }));
    socket.handlers.close?.();
    client.runTimers();
    assert.notEqual(client.node("display-retry")?.hidden, false, "上限前に再試行を出した");

    assert.notEqual(flapWithoutJoining(client, 10), null);
    assert.equal(client.sockets.length, 6);
    assert.equal(client.pendingTimers(), 0);
    assert.equal(client.node("display-retry").hidden, false);
    assert.match(client.textOf("status"), /もう一度接続する/);

    client.click("display-retry");
    assert.equal(client.node("display-retry").hidden, true);
    assert.equal(client.sockets.length, 7);
    const next = client.latestSocket();
    next.handlers.open?.();
    assert.deepEqual(JSON.parse(next.sent[0]), { type: "watch", v: 2, room_id: "K7M2QX" });
    send(next, buzzerState({ selfId: null, selfRole: "display" }));
    assert.equal(client.connectionState(), "connected");
    assert.equal(client.textOf("status"), "接続中");
  } finally {
    client.dispose();
  }
});

for (const [code, status] of [
  ["room_unavailable", /混み合っている/],
  ["displays_full", /上限（8画面）/],
]) {
  test(`会場表示は ${code} で拒否されても同じ部屋への watch を手動で再試行できる`, () => {
    const client = startClient({ pathname: "/r/K7M2QX/display" });
    try {
      const socket = client.latestSocket();
      socket.handlers.open?.();
      send(socket, { type: "error", code, message: "rejected" });
      socket.handlers.close?.();
      assert.equal(client.node("display-retry").hidden, false);
      assert.equal(client.node("entry").hidden, true);
      assert.match(client.textOf("status"), status);
      assert.match(client.textOf("status"), /もう一度接続する/);
      assert.equal(client.pendingTimers(), 0, "拒否の後に自動再接続を予約した");

      client.click("display-retry");
      assert.equal(client.node("display-retry").hidden, true);
      assert.equal(client.sockets.length, 2);
      const next = client.latestSocket();
      next.handlers.open?.();
      assert.deepEqual(JSON.parse(next.sent[0]), { type: "watch", v: 2, room_id: "K7M2QX" });
      send(next, buzzerState({ selfId: null, selfRole: "display" }));
      assert.equal(client.connectionState(), "connected");
    } finally {
      client.dispose();
    }
  });
}

test("参加者の画面では自動再接続を使い切っても会場表示用の再試行を出さない", () => {
  const client = startClient();
  try {
    client.submitJoin();
    assert.notEqual(flapWithoutJoining(client, 10), null);
    assert.notEqual(client.node("display-retry")?.hidden, false);
  } finally {
    client.dispose();
  }
});
