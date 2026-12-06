// 会場表示のパスに無効な部屋コードを指定したとき、保存済みの別の部屋へ
// 自動接続しない（#870）。
import { test } from "node:test";
import assert from "node:assert/strict";
import { startClient } from "./harness.mjs";
import { INSTANCE } from "./buzzer-wire.mjs";

const RESUME_KEY = "gleamroom.buzzer.resume";
const storage = {
  [RESUME_KEY]: JSON.stringify({
    room_id: "SAVE01",
    display_name: "Alice",
    room_instance_id: INSTANCE,
    resume_token: "token-abc",
  }),
};

test("無効な部屋コードの会場表示は保存済みの部屋に接続しない", () => {
  const client = startClient({ pathname: `/r/${"A".repeat(65)}/display`, storage });
  try {
    assert.equal(client.sockets.length, 0);
    assert.match(client.node("status").textContent, /部屋コードが正しくありません/);
  } finally {
    client.dispose();
  }
});

test("妥当な部屋コードの会場表示は指定した部屋を見る", () => {
  const client = startClient({ pathname: "/r/OTHER1/display", storage });
  try {
    assert.equal(client.sockets.length, 1);
    client.latestSocket().handlers.open?.();
    const first = JSON.parse(client.latestSocket().sent[0]);
    assert.equal(first.type, "watch");
    assert.equal(first.room_id, "OTHER1");
  } finally {
    client.dispose();
  }
});
