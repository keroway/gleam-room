// BUZZ ボタンの押下済み状態（#576）。#765 以降は推測をやめ、サーバの buzz 一覧と
// 応答待ちの要求（request_id）だけから決める。以前の相関IDなしの推測で個別に
// 塞いでいた取り違え（#689/#690/#708/#710/#724）は、ここで同じ場面を再現して
// 起きないことを確かめる。#768 以降、次の問題へ進めるのは司会だけなので、
// 参加者が自分で reset を送る場面（#689/#690/#708）はもう起きない。次の問題は
// 受付前（waiting）から始まり、司会が受付を開くまで BUZZ は押せない。
import { test } from "node:test";
import assert from "node:assert/strict";
import { startClient } from "./harness.mjs";
import {
  buzzerState,
  buzzAccepted,
  roundReset,
  phaseChanged,
  reopened,
  reply,
  error,
  lastSent,
} from "./buzzer-wire.mjs";

function send(socket, message) {
  socket.handlers.message?.({ data: JSON.stringify(message) });
}

function joinAs(client, state = buzzerState()) {
  client.submitJoin();
  const socket = client.latestSocket();
  socket.handlers.open?.();
  send(socket, state);
  return socket;
}

const aliceAndBob = (overrides = {}) =>
  buzzerState({
    selfId: "alice",
    participants: [
      { participant_id: "alice", display_name: "Alice" },
      { participant_id: "bob", display_name: "Bob" },
    ],
    ...overrides,
  });

test("BUZZ は現在の round と request_id を付けて送り、応答待ちの間はボタンを無効にする", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, buzzerState({ roundId: 3 }));
    assert.equal(client.isDisabled("buzz"), false);
    client.click("buzz");
    const sent = lastSent(socket, "buzz");
    assert.equal(sent.round_id, 3);
    assert.equal(typeof sent.request_id, "string");
    assert.equal(client.isDisabled("buzz"), true, "buzz 後もボタンが押せてしまう");
  } finally {
    client.dispose();
  }
});

test("自分の BUZZ が受理されたらボタンは無効のまま（直接応答と配信は1回だけ適用）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, aliceAndBob());
    client.click("buzz");
    const { request_id } = lastSent(socket, "buzz");
    const accepted = buzzAccepted(2, { participantId: "alice", displayName: "Alice" });
    send(socket, reply(request_id, accepted));
    send(socket, accepted);
    assert.equal(client.isDisabled("buzz"), true);
    assert.deepEqual(client.childTextContents("buzzes"), ["Alice"]);
  } finally {
    client.dispose();
  }
});

test("BUZZ が拒否されたらボタンが有効に戻る（rate_limited など）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client);
    client.click("buzz");
    const { request_id } = lastSent(socket, "buzz");
    send(socket, reply(request_id, error("rate_limited")));
    assert.equal(client.isDisabled("buzz"), false, "拒否後もボタンが無効のまま");
    assert.match(client.textOf("notice"), /少し待って/, "拒否理由が操作欄に出ていない（#782）");
  } finally {
    client.dispose();
  }
});

const fullQueue = Array.from({ length: 128 }, (_, i) => ({
  participant_id: `past${i}`,
  display_name: `Past${i}`,
  position: i + 1,
}));

function rejectedByRoundFull(client) {
  const socket = joinAs(client, buzzerState({ phase: "locked", buzzes: fullQueue }));
  client.click("buzz");
  send(socket, reply(lastSent(socket, "buzz").request_id, error("round_full")));
  assert.match(client.textOf("notice"), /上限（128件）.*次の問題/, "上限の案内が出ていない");
  return socket;
}

test("押順が上限で拒否されたら理由を表示し、次の問題で消えて BUZZ を送れる（#813）", () => {
  const client = startClient();
  try {
    const socket = rejectedByRoundFull(client);
    send(socket, roundReset(2, 2));
    assert.equal(client.textOf("notice"), "", "次の問題でも上限の案内が残っている");
    send(socket, phaseChanged(3, "open", 2));
    client.click("buzz");
    assert.equal(lastSent(socket, "buzz").round_id, 2);
  } finally {
    client.dispose();
  }
});

test("受付し直しで押順が空になったら上限の案内を消す（#813）", () => {
  const client = startClient();
  try {
    const socket = rejectedByRoundFull(client);
    send(socket, reopened(2));
    assert.equal(client.textOf("notice"), "");
    assert.equal(client.isDisabled("buzz"), false);
  } finally {
    client.dispose();
  }
});

test("state で次の問題に追いついた場合も上限の案内を消す（#813）", () => {
  const client = startClient();
  try {
    const socket = rejectedByRoundFull(client);
    send(socket, buzzerState({ revision: 5, roundId: 2 }));
    assert.equal(client.textOf("notice"), "");
  } finally {
    client.dispose();
  }
});

function rejectedByNotAccepting(client) {
  const socket = joinAs(client);
  client.click("buzz");
  const { request_id } = lastSent(socket, "buzz");
  send(socket, phaseChanged(2, "waiting", 1));
  send(socket, reply(request_id, error("not_accepting")));
  assert.match(client.textOf("notice"), /今は受付していません/);
  return socket;
}

for (const closedFirst of [true, false]) {
  const order = closedFirst ? "閉じた通知が先" : "拒否が先";
  test(`問題を閉じた直後の BUZZ 拒否は終了の表示と矛盾しない（${order}、#990）`, () => {
    const client = startClient();
    try {
      const socket = joinAs(client, buzzerState({ phase: "open" }));
      client.click("buzz");
      const { request_id } = lastSent(socket, "buzz");
      const closed = { ...phaseChanged(2, "waiting", 1), closed: true };
      const rejected = reply(request_id, error("not_accepting"));
      for (const message of closedFirst ? [closed, rejected] : [rejected, closed]) {
        send(socket, message);
      }
      assert.match(client.textOf("phase"), /この問題は終わりました/);
      assert.equal(client.textOf("notice"), "今は受付していません");
      send(socket, roundReset(3, 2));
      send(socket, phaseChanged(4, "open", 2));
      assert.equal(client.textOf("notice"), "");
    } finally {
      client.dispose();
    }
  });
}

test("同じ問題の受付が再開したら受付前の案内を消す（#846）", () => {
  const client = startClient();
  try {
    const socket = rejectedByNotAccepting(client);
    send(socket, phaseChanged(3, "open", 1));
    assert.equal(client.textOf("notice"), "");
    assert.equal(client.isDisabled("buzz"), false);
  } finally {
    client.dispose();
  }
});

test("次の問題の受付が始まるまでは受付前の案内を残し、始まったら消す（#846）", () => {
  const client = startClient();
  try {
    const socket = rejectedByNotAccepting(client);
    send(socket, roundReset(3, 2));
    assert.match(client.textOf("notice"), /今は受付していません/);
    send(socket, phaseChanged(4, "open", 2));
    assert.equal(client.textOf("notice"), "");
    assert.equal(client.isDisabled("buzz"), false);
  } finally {
    client.dispose();
  }
});

test("state で受付再開に追いついた場合も受付前の案内を消す（#846）", () => {
  const client = startClient();
  try {
    const socket = rejectedByNotAccepting(client);
    send(socket, buzzerState({ revision: 5 }));
    assert.equal(client.textOf("notice"), "");
  } finally {
    client.dispose();
  }
});

test("state で追いついた時点で locked でも受付前の案内を消す（#846）", () => {
  const client = startClient();
  try {
    const socket = rejectedByNotAccepting(client);
    send(socket, buzzerState({
      revision: 5,
      phase: "locked",
      buzzes: [{ participant_id: "bob", display_name: "Bob", position: 1 }],
    }));
    assert.equal(client.textOf("notice"), "");
    assert.equal(client.isDisabled("buzz"), false);
  } finally {
    client.dispose();
  }
});

test("他参加者の受理通知の後に自分の BUZZ が拒否されたらボタンが有効に戻る（#710 の場面）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, aliceAndBob());
    client.click("buzz");
    send(socket, buzzAccepted(2, { participantId: "bob", displayName: "Bob" }));
    send(socket, reply(lastSent(socket, "buzz").request_id, error("rate_limited")));
    assert.equal(client.isDisabled("buzz"), false);
  } finally {
    client.dispose();
  }
});

test("次の問題（round_reset）で受付前に戻り、司会が受付を開くと押せる", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, aliceAndBob());
    client.click("buzz");
    send(
      socket,
      reply(lastSent(socket, "buzz").request_id,
        buzzAccepted(2, { participantId: "alice", displayName: "Alice" })),
    );
    send(socket, roundReset(3, 2));
    assert.equal(client.isDisabled("buzz"), true, "受付前なのに押せる");
    assert.deepEqual(client.childTextContents("buzzes"), []);
    send(socket, phaseChanged(4, "open", 2));
    assert.equal(client.isDisabled("buzz"), false, "受付開始後もボタンが無効のまま");
    client.click("buzz");
    assert.equal(lastSent(socket, "buzz").round_id, 2);
  } finally {
    client.dispose();
  }
});

test("次の問題で送った BUZZ が成功したらボタンは無効のまま（#724 の場面）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, aliceAndBob({
      buzzes: [{ participant_id: "bob", display_name: "Bob", position: 1 }],
    }));
    send(socket, roundReset(2, 2));
    send(socket, phaseChanged(3, "open", 2));
    client.click("buzz");
    send(socket, buzzAccepted(4, { participantId: "alice", displayName: "Alice", roundId: 2 }));
    assert.equal(client.isDisabled("buzz"), true, "成功した本人のボタンが有効に戻った");
  } finally {
    client.dispose();
  }
});

test("reset 後の他参加者の成功通知では自分のボタンは有効のまま（#724 の場面）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, aliceAndBob({
      buzzes: [{ participant_id: "bob", display_name: "Bob", position: 1 }],
    }));
    send(socket, roundReset(2, 2));
    send(socket, phaseChanged(3, "open", 2));
    send(socket, buzzAccepted(4, { participantId: "bob", displayName: "Bob", roundId: 2 }));
    assert.equal(client.isDisabled("buzz"), false, "他参加者の通知で無効化された");
  } finally {
    client.dispose();
  }
});

test("前の round を名指しした BUZZ は stale_round で拒否され、新しい round では押せる", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, aliceAndBob());
    client.click("buzz");
    const staleId = lastSent(socket, "buzz").request_id;
    send(socket, reply(staleId, error("stale_round")));
    send(socket, roundReset(2, 2));
    send(socket, phaseChanged(3, "open", 2));
    assert.equal(client.isDisabled("buzz"), false);
  } finally {
    client.dispose();
  }
});

test("stale_round の拒否だけが届いたら state を取り直す（#872）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, aliceAndBob());
    client.click("buzz");
    send(socket, reply(lastSent(socket, "buzz").request_id, error("stale_round")));
    assert.ok(lastSent(socket, "sync"), "sync を要求していない");
    assert.match(client.textOf("notice"), /最新の状態を取得しています/);
    send(socket, buzzerState({ revision: 4, roundId: 2 }));
    assert.equal(client.textOf("notice"), "", "取り直した後も取得中の案内が残っている（#911）");
    assert.equal(client.isDisabled("buzz"), false);
  } finally {
    client.dispose();
  }
});

// 初回の sync と再試行3回をすべて拒否する。
function rejectAllSyncs(client, socket) {
  for (let i = 0; i < 4; i++) {
    send(socket, reply(lastSent(socket, "sync").request_id, error("rate_limited")));
    if (i < 3) client.runTimers();
  }
}

test("sync の再試行を使い切ったら取得失敗と復旧方法を案内し、state で消える（#914）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, aliceAndBob());
    client.click("buzz");
    send(socket, reply(lastSent(socket, "buzz").request_id, error("stale_round")));
    rejectAllSyncs(client, socket);
    assert.equal(socket.sent.filter((s) => JSON.parse(s).type === "sync").length, 4);
    assert.match(client.textOf("notice"), /取得できませんでした。ページを再読み込みしてください/);
    send(socket, buzzerState({ revision: 4, roundId: 2 }));
    assert.equal(client.textOf("notice"), "");
  } finally {
    client.dispose();
  }
});

test("sync の再試行を使い切っても別の操作の案内は上書きしない（#914）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, aliceAndBob());
    client.click("buzz");
    send(socket, reply(lastSent(socket, "buzz").request_id, error("stale_round")));
    client.click("buzz");
    send(socket, reply(lastSent(socket, "buzz").request_id, error("rate_limited")));
    rejectAllSyncs(client, socket);
    assert.match(client.textOf("notice"), /少し待って/);
  } finally {
    client.dispose();
  }
});

test("state を適用しても別の操作の案内は消さない（#911）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client);
    client.click("buzz");
    send(socket, reply(lastSent(socket, "buzz").request_id, error("rate_limited")));
    send(socket, buzzerState({ revision: 4 }));
    assert.match(client.textOf("notice"), /少し待って/);
  } finally {
    client.dispose();
  }
});

test("state に自分の buzz があれば最初から押下済みとして表示する（サーバ権威）", () => {
  const client = startClient();
  try {
    joinAs(client, aliceAndBob({
      buzzes: [{ participant_id: "alice", display_name: "Alice", position: 1 }],
    }));
    assert.equal(client.isDisabled("buzz"), true);
  } finally {
    client.dispose();
  }
});

test("already_buzzed なのに手元の一覧に無ければ state を取り直す", () => {
  const client = startClient();
  try {
    const socket = joinAs(client);
    client.click("buzz");
    send(socket, reply(lastSent(socket, "buzz").request_id, error("already_buzzed")));
    assert.ok(lastSent(socket, "sync"), "sync を要求していない");
  } finally {
    client.dispose();
  }
});

test("切断で応答待ちを捨て、再 join（state 受信）でボタンが有効に戻る", () => {
  const client = startClient();
  try {
    const socket = joinAs(client);
    client.click("buzz");
    socket.handlers.close?.();
    assert.equal(client.isDisabled("buzz"), true, "切断中は buzz が押せてはいけない");
    client.runTimers();
    const next = client.latestSocket();
    next.handlers.open?.();
    send(next, buzzerState({ instance: "inst-1", revision: 5 }));
    assert.equal(client.isDisabled("buzz"), false, "再 join 後もボタンが無効のまま");
  } finally {
    client.dispose();
  }
});

test("応答待ちの要求は上限を超えると古いものから捨てる", () => {
  const client = startClient();
  try {
    const socket = joinAs(client);
    // 押下を40回送る（ボタンは応答待ちで無効になるが、harness の click は
    // 無効でも発火する）。上限を超えた古い要求から捨てる。
    for (let i = 0; i < 40; i += 1) client.click("buzz");
    const ids = socket.sent.map((d) => JSON.parse(d)).filter((m) => m.request_id);
    // 最初の要求の応答は既に捨てた要求への応答になるが、例外にならない。
    send(socket, reply(ids[0].request_id, error("rate_limited")));
    assert.equal(client.isDisabled("buzz"), true, "最新の BUZZ の応答待ちが消えた");
  } finally {
    client.dispose();
  }
});
