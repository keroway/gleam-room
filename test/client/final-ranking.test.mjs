// 終了時点の順位表は、その後の退出で変わらない（#843）。
import { test } from "node:test";
import assert from "node:assert/strict";
import { startClient } from "./harness.mjs";
import { buzzerState, participant, participantLeft, phaseChanged, result } from "./buzzer-wire.mjs";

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
];

const asHost = (overrides = {}) =>
  buzzerState({
    selfId: "host",
    selfRole: "host",
    phase: "open",
    participants: people,
    results: [result(1, "alice", "Alice", "correct")],
    ...overrides,
  });

// 画面の順位・CSV・コピー用テキストの3出力。
function outputs(client) {
  return {
    ranking: client.childTextContents("ranking"),
    csv: client.node("export-csv").href,
    text: client.node("results-text").value,
  };
}

const BOTH = ["1位 Alice 1点", "2位 Bob 0点"];

test("終了後に未判定の参加者が退出しても、順位・CSV・コピー用テキストは変わらない（#843）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    send(socket, phaseChanged(2, "finished"));
    const before = outputs(client);
    assert.deepEqual(before.ranking, BOTH);

    send(socket, participantLeft(3, "bob"));
    assert.deepEqual(outputs(client), before);
  } finally {
    client.dispose();
  }
});

test("終了後に復帰した画面は、退出した参加者も final_players から順位に載せる（#843）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    // サーバの実際の形（protocol_test の encode_finished_state_test と同じ）。
    const finalPlayers = JSON.parse(
      '[{"participant_id":"alice","display_name":"Alice","connected":true,"role":"player"},{"participant_id":"bob","display_name":"Bob","connected":true,"role":"player"}]',
    );
    send(socket, {
      ...asHost({ phase: "finished", revision: 3, participants: people.slice(0, 2) }),
      final_players: finalPlayers,
    });
    assert.deepEqual(client.childTextContents("ranking"), BOTH);
    assert.match(client.node("results-text").value, /2位 Bob 0点/);
  } finally {
    client.dispose();
  }
});

test("進行中は、未判定の参加者が退出すると順位から消える（#843）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    send(socket, participantLeft(2, "bob"));
    assert.deepEqual(client.childTextContents("ranking"), ["1位 Alice 1点"]);
  } finally {
    client.dispose();
  }
});

// 司会は final_players に含まれないので、同名の司会の在室で終了結果の名前を変えない（#858）。
const SAME_NAME = [
  participant("h001", "A", { role: "host" }),
  participant("p001", "A"),
];

test("同名の司会が退出しても再同期しても、終了結果の名前は変わらない（#858）", () => {
  const client = startClient();
  try {
    const finished = {
      selfId: "p001",
      selfRole: "player",
      results: [result(1, "p001", "A", "correct")],
    };
    const socket = joinAs(client, buzzerState({ ...finished, phase: "waiting", participants: SAME_NAME }));
    send(socket, phaseChanged(2, "finished"));
    const before = outputs(client);
    assert.deepEqual(before.ranking, ["1位 A 1点"]);
    assert.match(before.text, /第1問 A 正解/);

    send(socket, participantLeft(3, "h001"));
    assert.deepEqual(outputs(client), before);

    send(socket, {
      ...buzzerState({ ...finished, phase: "finished", revision: 3, participants: SAME_NAME.slice(1) }),
      final_players: SAME_NAME.slice(1),
    });
    assert.deepEqual(outputs(client), before);
  } finally {
    client.dispose();
  }
});

test("終了結果でも、同名の参加者どうしは区別する（#858）", () => {
  const client = startClient();
  try {
    const players = [participant("p001", "A"), participant("p002", "A")];
    const socket = joinAs(client, buzzerState({ selfId: "p001", phase: "waiting", participants: players }));
    send(socket, phaseChanged(2, "finished"));
    send(socket, participantLeft(3, "p002"));
    assert.deepEqual(client.childTextContents("ranking"), ["1位 A #p001 0点", "1位 A #p002 0点"]);
  } finally {
    client.dispose();
  }
});
