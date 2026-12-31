// クライアントが WebSocket の接続先に渡す URL の回帰テスト（#1020）。
// 方式はページに合わせ（http: は ws:、https: は wss:）、ホストとポートは
// 開いたページのもの、パスはページごとの絶対パスになる。
import { test } from "node:test";
import assert from "node:assert/strict";
import { startClient } from "./harness.mjs";

const HOST = "quiz.example:8443";

const POKER = { modulePath: "src/gleamroom/web_poker.gleam", functionName: "poker_html" };

const PAGES = [
  ["buzzer", {}, "/ws"],
  // 招待 URL で開いても、接続先はページのパスに引きずられない。
  ["buzzer（招待 URL）", { pathname: "/r/k7m2qx" }, "/ws"],
  ["poker", POKER, "/poker/ws"],
];

const SCHEMES = [
  ["http:", "ws:"],
  ["https:", "wss:"],
];

for (const [name, page, path] of PAGES) {
  for (const [protocol, scheme] of SCHEMES) {
    test(`${name}: ${protocol} のページからは ${scheme} で ${path} へ接続する`, () => {
      const client = startClient({ ...page, protocol, host: HOST });
      try {
        client.submitJoin();
        assert.equal(client.sockets.length, 1);
        assert.equal(client.latestSocket().url, `${scheme}//${HOST}${path}`);
      } finally {
        client.dispose();
      }
    });
  }
}
