// 短時間の切断から同じ参加者として戻る（#766）。join の応答で受け取った
// resume token をタブ単位の sessionStorage に保存し、再接続・再読み込みでは
// join ではなく resume を送る。戻れなかったときは理由と次の導線を出す。
import { test } from "node:test";
import assert from "node:assert/strict";
import { startClient } from "./harness.mjs";
import { buzzerState, INSTANCE, lastSent } from "./buzzer-wire.mjs";

const RESUME_KEY = "gleamroom.buzzer.resume";
const TOKEN = "token-abc";

function send(socket, message) {
  socket.handlers.message?.({ data: JSON.stringify(message) });
}

function saved(client) {
  const raw = client.storage.get(RESUME_KEY);
  return raw === undefined ? null : JSON.parse(raw);
}

function joinWithToken(client, roomId = "R", displayName = "N") {
  client.submitJoin(roomId, displayName);
  const socket = client.latestSocket();
  socket.handlers.open?.();
  send(socket, { ...buzzerState({ selfId: "me" }), resume_token: TOKEN });
  return socket;
}

const savedSession = {
  [RESUME_KEY]: JSON.stringify({
    room_id: "R",
    display_name: "N",
    room_instance_id: INSTANCE,
    resume_token: TOKEN,
  }),
};

test("join の応答の resume token を部屋・名前・部屋の世代と一緒に保存する", () => {
  const client = startClient();
  try {
    const socket = joinWithToken(client);
    assert.equal(lastSent(socket, "join").v, 2);
    assert.deepEqual(saved(client), {
      room_id: "R",
      display_name: "N",
      room_instance_id: INSTANCE,
      resume_token: TOKEN,
    });
  } finally {
    client.dispose();
  }
});

test("切断後の自動再接続は join ではなく resume を送る", () => {
  const client = startClient();
  try {
    const socket = joinWithToken(client);
    socket.handlers.close?.();
    client.runTimers();
    const next = client.latestSocket();
    next.handlers.open?.();
    const first = JSON.parse(next.sent[0]);
    assert.deepEqual(first, {
      type: "resume",
      v: 2,
      room_id: "R",
      room_instance_id: INSTANCE,
      resume_token: TOKEN,
    });
    // resume の応答には token が付かない。保存済みのものを使い続ける。
    send(next, buzzerState({ selfId: "me", revision: 3 }));
    assert.equal(client.connectionState(), "connected");
    assert.equal(saved(client).resume_token, TOKEN);
  } finally {
    client.dispose();
  }
});

test("sessionStorage に書けなくても、同じページの自動再接続は resume を送る（#792）", () => {
  const client = startClient({ storageWriteFails: true });
  try {
    const socket = joinWithToken(client);
    assert.equal(saved(client), null, "書き込みは失敗しているはず");
    socket.handlers.close?.();
    client.runTimers();
    const next = client.latestSocket();
    next.handlers.open?.();
    assert.deepEqual(JSON.parse(next.sent[0]), {
      type: "resume",
      v: 2,
      room_id: "R",
      room_instance_id: INSTANCE,
      resume_token: TOKEN,
    });
  } finally {
    client.dispose();
  }
});

test("別の部屋の保存値が残り上書きに失敗しても、自動再接続は新しい部屋の resume を送る（#796）", () => {
  const client = startClient({
    pathname: "/r/NEW234",
    storageWriteFails: true,
    storage: {
      [RESUME_KEY]: JSON.stringify({
        room_id: "OLD234",
        display_name: "Alice",
        room_instance_id: "old-instance",
        resume_token: "old-token",
      }),
    },
  });
  try {
    client.submitJoin("NEW234", "Alice");
    const socket = client.latestSocket();
    socket.handlers.open?.();
    send(socket, { ...buzzerState({ selfId: "me" }), resume_token: TOKEN });
    socket.handlers.close?.();
    client.runTimers();
    const next = client.latestSocket();
    next.handlers.open?.();
    assert.deepEqual(JSON.parse(next.sent[0]), {
      type: "resume",
      v: 2,
      room_id: "NEW234",
      room_instance_id: INSTANCE,
      resume_token: TOKEN,
    });
  } finally {
    client.dispose();
  }
});

test("ページを開き直すと保存した参加に自動で戻る", () => {
  const client = startClient({ storage: savedSession });
  try {
    assert.equal(client.sockets.length, 1, "保存した参加があるのに接続していない");
    const socket = client.latestSocket();
    socket.handlers.open?.();
    assert.equal(JSON.parse(socket.sent[0]).type, "resume");
    send(socket, buzzerState({ selfId: "me" }));
    assert.equal(client.connectionState(), "connected");
  } finally {
    client.dispose();
  }
});

test("保存が無ければページを開いても接続しない", () => {
  const client = startClient();
  try {
    assert.equal(client.sockets.length, 0);
  } finally {
    client.dispose();
  }
});

test("小文字の部屋コードで参加しても、保存は大文字になる（#804）", () => {
  const client = startClient();
  try {
    joinWithToken(client, "k7m2qx", "Alice");
    assert.equal(saved(client).room_id, "K7M2QX");
  } finally {
    client.dispose();
  }
});

test("小文字で保存済みの参加も、招待URLを開くと同じ名前で resume が送られる（#804）", () => {
  const client = startClient({
    pathname: "/r/k7m2qx",
    storage: {
      [RESUME_KEY]: JSON.stringify({
        room_id: "k7m2qx",
        display_name: "Alice",
        room_instance_id: INSTANCE,
        resume_token: TOKEN,
      }),
    },
  });
  try {
    assert.equal(client.sockets.length, 1, "保存した参加があるのに自動接続していない");
    const socket = client.latestSocket();
    socket.handlers.open?.();
    assert.deepEqual(JSON.parse(socket.sent[0]), {
      type: "resume",
      v: 2,
      room_id: "K7M2QX",
      room_instance_id: INSTANCE,
      resume_token: TOKEN,
    });
  } finally {
    client.dispose();
  }
});

test("別の名前で参加し直すときは保存した token を使わない（表示名では戻れない）", () => {
  const client = startClient({ storage: savedSession });
  try {
    // 自動復帰を断念させてから、別の名前でフォームから参加する。
    const socket = client.latestSocket();
    socket.handlers.open?.();
    send(socket, { type: "error", code: "invalid_token", message: "x" });
    client.submitJoin("R", "Other");
    const next = client.latestSocket();
    next.handlers.open?.();
    assert.equal(JSON.parse(next.sent[0]).type, "join");
  } finally {
    client.dispose();
  }
});

for (const code of ["room_gone", "resume_expired", "invalid_token"]) {
  test(`${code} なら token を捨て、理由と次の導線を出し、再接続しない`, () => {
    const client = startClient({ storage: savedSession });
    try {
      const socket = client.latestSocket();
      socket.handlers.open?.();
      client.node("create-form").hidden = true;
      send(socket, { type: "error", code, message: "x" });
      assert.equal(saved(client), null, "戻れない token が残っている");
      assert.equal(client.connectionState(), "resume-failed");
      if (code === "room_gone") {
        // 元の部屋に参加し直せるとは案内しない（#977）。
        assert.match(client.textOf("status"), /新しい招待を確認するか、部屋を作成してください/);
        assert.doesNotMatch(client.textOf("status"), /参加できます/);
        assert.equal(client.node("create-form").hidden, false, "作成フォームが出ていない");
      } else {
        assert.match(client.textOf("status"), /新しい参加者として参加できます/);
      }
      assert.equal(client.isDisabled("join"), false, "新規参加できない");
      assert.equal(client.pendingTimers(), 0, "戻れないのに再接続を予約した");
      // 次の参加は新規 join になる。
      client.submitJoin("R", "N");
      const next = client.latestSocket();
      next.handlers.open?.();
      assert.equal(JSON.parse(next.sent[0]).type, "join");
    } finally {
      client.dispose();
    }
  });
}

test("終了済みの部屋の復帰が session_finished なら、参加を約束せず token を捨てる（#983）", () => {
  const client = startClient({ storage: savedSession });
  try {
    const socket = client.latestSocket();
    socket.handlers.open?.();
    client.node("create-form").hidden = true;
    send(socket, { type: "error", code: "session_finished", message: "x" });
    socket.handlers.close?.();
    assert.equal(saved(client), null, "戻れない token が残っている");
    assert.match(client.textOf("status"), /この部屋は終了しています/);
    assert.doesNotMatch(client.textOf("status"), /参加できます/);
    assert.equal(client.node("create-form").hidden, false, "作成フォームが出ていない");
    assert.equal(client.pendingTimers(), 0, "戻れないのに再接続を予約した");
  } finally {
    client.dispose();
  }
});

test("session_replaced なら再接続せず、別の画面で接続し直したことを伝える", () => {
  const client = startClient();
  try {
    const socket = joinWithToken(client);
    send(socket, { type: "error", code: "session_replaced", message: "x" });
    socket.handlers.close?.();
    assert.equal(client.connectionState(), "replaced");
    assert.equal(client.pendingTimers(), 0, "取り合いになる再接続を予約した");
    assert.equal(saved(client), null);
  } finally {
    client.dispose();
  }
});

function confirmLeave(socket) {
  const { request_id } = lastSent(socket, "leave");
  send(socket, { type: "reply", request_id, result: { type: "left" } });
}

test("left 応答の前に切れたら復帰情報を残し、resume で戻る（#810）", () => {
  const client = startClient();
  try {
    const socket = joinWithToken(client);
    client.click("leave");
    socket.handlers.close?.({ code: 1006, wasClean: false });
    assert.notEqual(saved(client), null);
    assert.equal(client.pendingTimers(), 1);
    client.runTimers();
    const next = client.latestSocket();
    assert.notEqual(next, socket);
    next.handlers.open?.();
    assert.ok(lastSent(next, "resume"), "resume を送っていない");
  } finally {
    client.dispose();
  }
});

test("Leave は leave を送って token を捨て、再接続しない", () => {
  const client = startClient();
  try {
    const socket = joinWithToken(client);
    assert.equal(client.isDisabled("leave"), false);
    client.click("leave");
    assert.ok(lastSent(socket, "leave"), "leave を送っていない");
    // サーバの left 応答で退出が成立するまでは、復帰情報を残す（#808, #810）。
    assert.notEqual(saved(client), null);
    assert.equal(client.isDisabled("leave"), true);
    confirmLeave(socket);
    socket.handlers.close?.();
    assert.equal(saved(client), null);
    assert.equal(client.pendingTimers(), 0, "退出後に再接続を予約した");
    assert.equal(client.sockets.length, 1);
  } finally {
    client.dispose();
  }
});

test("Leave を送れないときは退出済みにせず、復帰情報を残す（#808）", () => {
  const client = startClient();
  try {
    const socket = joinWithToken(client);
    socket.readyState = WebSocket.CLOSING;
    client.click("leave");
    assert.equal(lastSent(socket, "leave"), undefined);
    assert.notEqual(saved(client), null);
    assert.notEqual(client.connectionState(), "disconnected");
  } finally {
    client.dispose();
  }
});

test("Leave が rate_limited で拒否されたら復帰情報を残し、再度退出できる（#808）", () => {
  const client = startClient();
  try {
    const socket = joinWithToken(client);
    client.click("leave");
    const first = lastSent(socket, "leave");
    // 別の要求の拒否では、退出待ちを解除しない。
    send(socket, {
      type: "reply",
      request_id: "other",
      result: { type: "error", code: "rate_limited", message: "x" },
    });
    assert.equal(client.isDisabled("leave"), true);
    send(socket, {
      type: "reply",
      request_id: first.request_id,
      result: { type: "error", code: "rate_limited", message: "x" },
    });
    assert.notEqual(saved(client), null);
    assert.equal(client.isDisabled("leave"), false);
    client.click("leave");
    confirmLeave(socket);
    assert.equal(saved(client), null);
  } finally {
    client.dispose();
  }
});

test("退出待ちの接続が session_replaced で終わっても、次の参加で退出できる（#808）", () => {
  const client = startClient();
  try {
    const socket = joinWithToken(client);
    client.click("leave");
    send(socket, { type: "error", code: "session_replaced", message: "x" });
    const next = joinWithToken(client);
    client.click("leave");
    assert.ok(lastSent(next, "leave"), "新しい接続で leave を送れない");
  } finally {
    client.dispose();
  }
});

test("切断中の参加者は印付きで残り、戻ると印が消える", () => {
  const client = startClient();
  try {
    client.submitJoin();
    const socket = client.latestSocket();
    socket.handlers.open?.();
    send(socket, buzzerState({
      selfId: "me",
      participants: [
        { participant_id: "me", display_name: "Me", connected: true },
        { participant_id: "bob", display_name: "Bob", connected: true },
      ],
    }));
    send(socket, {
      type: "participant_disconnected",
      room_instance_id: INSTANCE,
      revision: 2,
      participant_id: "bob",
    });
    assert.deepEqual(client.childTextContents("participants"), ["Me（参加者・接続中）", "Bob（参加者・切断中）"]);
    send(socket, {
      type: "participant_reconnected",
      room_instance_id: INSTANCE,
      revision: 3,
      participant_id: "bob",
    });
    assert.deepEqual(client.childTextContents("participants"), ["Me（参加者・接続中）", "Bob（参加者・接続中）"]);
  } finally {
    client.dispose();
  }
});

test("state の参加者の connected=false も印付きで描画する", () => {
  const client = startClient();
  try {
    client.submitJoin();
    const socket = client.latestSocket();
    socket.handlers.open?.();
    send(socket, buzzerState({
      participants: [{ participant_id: "bob", display_name: "Bob", connected: false }],
    }));
    assert.deepEqual(client.childTextContents("participants"), ["Bob（参加者・切断中）"]);
  } finally {
    client.dispose();
  }
});
