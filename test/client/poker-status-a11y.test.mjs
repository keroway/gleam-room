// Poker の状態欄が支援技術に通知され、日本語の文言が日本語として扱われる（#938）。
import { test } from "node:test";
import assert from "node:assert/strict";
import { extractIndexHtml } from "./extract.mjs";
import { startClient } from "./harness.mjs";

const POKER_MODULE = { modulePath: "src/gleamroom/web_poker.gleam", functionName: "poker_html" };

const joined = { type: "state", phase: "voting", participants: [], votes: [] };

function receive(socket, message) {
  socket.handlers.message?.({ data: JSON.stringify(message) });
}

function openSocket(client) {
  client.submitJoin();
  const socket = client.latestSocket();
  socket.handlers.open?.();
  return socket;
}

test("状態欄は role=status と aria-live=polite を持つ", () => {
  const html = extractIndexHtml(POKER_MODULE.modulePath, POKER_MODULE.functionName);
  const tag = /<span id="status"[^>]*>/.exec(html)?.[0];

  assert.match(tag, /\srole="status"/);
  assert.match(tag, /\saria-live="polite"/);
});

for (const code of ["room_full", "room_unavailable", "invalid_display_name", "invalid_room_id"]) {
  test(`${code} の日本語の理由は lang=ja、接続状態の英語表示では外れる`, () => {
    const client = startClient(POKER_MODULE);
    try {
      receive(openSocket(client), { type: "error", code, message: "nope" });
      assert.equal(client.getAttribute("status", "lang"), "ja");

      const retry = openSocket(client);
      receive(retry, joined);
      assert.equal(client.textOf("status"), "connected");
      assert.equal(client.getAttribute("status", "lang"), null);

      retry.handlers.close?.();
      assert.equal(client.textOf("status"), "disconnected");
      assert.equal(client.getAttribute("status", "lang"), null);
    } finally {
      client.dispose();
    }
  });
}

for (const [label, roomId, displayName] of [
  ["空白のみの入力", " ", "N"],
  ["64バイト超の名前", "R", "あ".repeat(23)],
]) {
  test(`${label}の日本語エラーは lang=ja`, () => {
    const client = startClient(POKER_MODULE);
    try {
      client.submitJoin(roomId, displayName);
      assert.equal(client.getAttribute("status", "lang"), "ja");
    } finally {
      client.dispose();
    }
  });
}

test("client_outdated の日本語の案内は lang=ja", () => {
  const client = startClient(POKER_MODULE);
  try {
    receive(openSocket(client), { type: "error", code: "client_outdated", message: "old" });
    assert.match(client.textOf("status"), /再読み込み/);
    assert.equal(client.getAttribute("status", "lang"), "ja");
  } finally {
    client.dispose();
  }
});
