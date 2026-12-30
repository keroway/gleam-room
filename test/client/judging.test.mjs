// 正誤判定・得点・訂正・結果の書き出し（#769）。判定と得点はサーバが決め、
// 画面は state と通知（judged / answerer_changed / reopened /
// result_corrected）だけから回答者・順位・結果を組み立てる。
import { test } from "node:test";
import assert from "node:assert/strict";
import { startClient } from "./harness.mjs";
import {
  answererChanged,
  buzzAccepted,
  buzzerState,
  error,
  judged,
  lastSent,
  participant,
  participantJoined,
  participantLeft,
  phaseChanged,
  reopened,
  reply,
  result,
  resultCorrected,
} from "./buzzer-wire.mjs";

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
  buzzerState({ selfId: "host", selfRole: "host", phase: "open", participants: people, ...overrides });

const asPlayer = (id, overrides = {}) =>
  buzzerState({ selfId: id, selfRole: "player", phase: "open", participants: people, ...overrides });

const JUDGE_BUTTONS = ["judge-correct", "judge-incorrect", "next-candidate", "reopen"];

test("回答者が決まると司会は正解・誤答を押せて、判定は回答者を名指しする", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    const enabled = () => JUDGE_BUTTONS.filter((id) => !client.isDisabled(id));
    assert.deepEqual(enabled(), [], "受付中に判定できる");

    send(socket, buzzAccepted(2, { participantId: "alice", displayName: "Alice" }));
    send(socket, buzzAccepted(3, { participantId: "bob", displayName: "Bob", position: 2 }));
    assert.match(client.textOf("phase"), /回答者：Alice/);
    assert.deepEqual(enabled(), ["judge-correct", "judge-incorrect"]);

    client.click("judge-correct");
    const sent = lastSent(socket, "judge_correct");
    assert.deepEqual(
      { round: sent.round_id, who: sent.participant_id },
      { round: 1, who: "alice" },
    );
    // 応答待ちの間は重ねて送らない（二重クリック）。
    client.click("judge-correct");
    const all = socket.sent.map((raw) => JSON.parse(raw)).filter((m) => m.type === "judge_correct");
    assert.equal(all.length, 1, "判定を2回送った");

    send(socket, reply(sent.request_id, judged(4, { participantId: "alice", displayName: "Alice", judgment: "correct" })));
    assert.match(client.textOf("phase"), /正解：Alice/);
    assert.deepEqual(enabled(), []);
    assert.deepEqual(client.childTextContents("ranking"), ["1位 Alice 1点", "2位 Bob 0点"]);
  } finally {
    client.dispose();
  }
});

test("レート制限で拒否された判定の再試行が成功したら、拒否の案内を消す（#786）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    send(socket, buzzAccepted(2, { participantId: "alice", displayName: "Alice" }));

    client.click("judge-correct");
    const first = lastSent(socket, "judge_correct");
    send(socket, reply(first.request_id, error("rate_limited")));
    assert.match(client.textOf("notice"), /少し待って/, "拒否直後に理由が読めない");
    assert.equal(client.isDisabled("judge-correct"), false);

    client.click("judge-correct");
    const retry = lastSent(socket, "judge_correct");
    assert.notEqual(retry.request_id, first.request_id);
    send(socket, reply(retry.request_id, judged(3, { participantId: "alice", displayName: "Alice", judgment: "correct" })));
    assert.match(client.textOf("phase"), /正解：Alice/);
    assert.equal(client.textOf("notice"), "", "成功後も拒否の案内が残っている");
  } finally {
    client.dispose();
  }
});

test("上限超過で拒否された司会の要求には、200問と1000件の両方を案内する（#926）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost({ phase: "waiting" }));
    client.click("next-question");
    send(socket, reply(lastSent(socket, "next_question").request_id, error("session_full")));
    assert.match(client.textOf("notice"), /200問/);
    assert.match(client.textOf("notice"), /1000件/);
  } finally {
    client.dispose();
  }
});

test("誤答の後は次の候補か受付し直しを選べ、次の候補が回答者になる", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    send(socket, buzzAccepted(2, { participantId: "alice", displayName: "Alice" }));
    send(socket, buzzAccepted(3, { participantId: "bob", displayName: "Bob", position: 2 }));
    send(socket, judged(4, { participantId: "alice", displayName: "Alice", judgment: "incorrect" }));
    assert.match(client.textOf("phase"), /誤答でした/);
    const enabled = () => JUDGE_BUTTONS.filter((id) => !client.isDisabled(id));
    assert.deepEqual(enabled(), ["next-candidate", "reopen"]);

    client.click("next-candidate");
    assert.equal(lastSent(socket, "next_candidate").round_id, 1);
    send(socket, reply(lastSent(socket, "next_candidate").request_id, answererChanged(5, "bob", "locked")));
    assert.match(client.textOf("phase"), /回答者：Bob/);
    assert.deepEqual(enabled(), ["judge-correct", "judge-incorrect"]);
    client.click("judge-incorrect");
    assert.equal(lastSent(socket, "judge_incorrect").participant_id, "bob");
  } finally {
    client.dispose();
  }
});

test("次の候補への応答が reopened なら、押した順を消して受付中に戻る（#832）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    send(socket, buzzAccepted(2, { participantId: "alice", displayName: "Alice" }));
    send(socket, judged(3, { participantId: "alice", displayName: "Alice", judgment: "incorrect" }));

    client.click("next-candidate");
    send(socket, reply(lastSent(socket, "next_candidate").request_id, reopened(4)));
    assert.deepEqual(client.childTextContents("buzzes"), []);
    assert.match(client.textOf("phase"), /受付中/);
    assert.equal(client.isDisabled("next-candidate"), true);
  } finally {
    client.dispose();
  }
});

test("次の候補が尽きた受付中は、受付を止めると問題が終わると司会に案内する（#842）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    // 誰も押していない通常の受付には案内を出さない。
    assert.doesNotMatch(client.textOf("phase"), /この問題は終わります/);
    send(socket, buzzAccepted(2, { participantId: "alice", displayName: "Alice" }));
    send(socket, judged(3, { participantId: "alice", displayName: "Alice", judgment: "incorrect" }));
    send(socket, answererChanged(4, null, "open"));
    assert.match(client.textOf("phase"), /「受付を止める」とこの問題は終わります/);
    assert.equal(client.isDisabled("close-acceptance"), false);

    send(socket, phaseChanged(5, "waiting"));
    assert.match(client.textOf("phase"), /この問題は終わりました/);
    assert.equal(client.isDisabled("open-acceptance"), true);
    assert.equal(client.isDisabled("next-question"), false);
  } finally {
    client.dispose();
  }
});

test("次の候補が尽きた受付中へ再同期しても、案内は司会にだけ出す（#842）", () => {
  const state = {
    buzzes: [{ participant_id: "alice", display_name: "Alice", position: 1 }],
    excluded: ["alice"],
  };
  for (const [initial, expected] of [
    [asHost(state), true],
    [asPlayer("bob", state), false],
  ]) {
    const client = startClient();
    try {
      joinAs(client, initial);
      assert.equal(/この問題は終わります/.test(client.textOf("phase")), expected);
    } finally {
      client.dispose();
    }
  }
});

test("回答者が退出したら、判定は押せず次の候補か受付し直しを選べる（#820）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    send(socket, buzzAccepted(2, { participantId: "alice", displayName: "Alice" }));
    send(socket, buzzAccepted(3, { participantId: "bob", displayName: "Bob", position: 2 }));
    send(socket, participantLeft(4, "alice"));
    assert.match(client.textOf("phase"), /回答者が退出しました/);
    const enabled = () => JUDGE_BUTTONS.filter((id) => !client.isDisabled(id));
    assert.deepEqual(enabled(), ["next-candidate", "reopen"]);
    assert.deepEqual(client.childTextContents("buzzes"), ["Alice", "Bob"]);

    send(socket, answererChanged(5, "bob", "locked"));
    assert.match(client.textOf("phase"), /回答者：Bob/);
    send(socket, judged(6, { participantId: "bob", displayName: "Bob", judgment: "incorrect" }));
    assert.match(client.textOf("phase"), /誤答でした/);
  } finally {
    client.dispose();
  }
});

test("回答者でない人の退出では回答者は変わらない（#820）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    send(socket, buzzAccepted(2, { participantId: "alice", displayName: "Alice" }));
    send(socket, participantLeft(3, "bob"));
    assert.match(client.textOf("phase"), /回答者：Alice/);
  } finally {
    client.dispose();
  }
});

test("回答者の退出後に参加・再同期した画面は、誤答と案内しない（#820）", () => {
  const client = startClient();
  try {
    joinAs(client, asHost({ phase: "locked" }));
    assert.match(client.textOf("phase"), /回答者が退出しました/);
  } finally {
    client.dispose();
  }
});

test("誤答者がいる状態で再同期した画面は、回答者なしの理由を誤答と断定しない（#820）", () => {
  const client = startClient();
  try {
    joinAs(client, asHost({ phase: "locked", excluded: ["alice"] }));
    assert.match(client.textOf("phase"), /回答者がいません/);
    assert.doesNotMatch(client.textOf("phase"), /誤答でした/);
  } finally {
    client.dispose();
  }
});

test("回答者に司会を渡したら、判定は押せず次の候補か受付し直しを選べる（#827）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asPlayer("alice"));
    send(socket, buzzAccepted(2, { participantId: "alice", displayName: "Alice" }));
    send(socket, { type: "host_transferred", room_instance_id: "inst-1", revision: 3, from: "host", to: "alice" });
    assert.match(client.textOf("phase"), /回答者が司会になりました/);
    const enabled = JUDGE_BUTTONS.filter((id) => !client.isDisabled(id));
    assert.deepEqual(enabled, ["next-candidate", "reopen"]);
  } finally {
    client.dispose();
  }
});

test("司会移譲後に再同期した画面は、回答者の退出と案内しない（#827）", () => {
  const client = startClient();
  try {
    joinAs(
      client,
      asHost({ phase: "locked", buzzes: [{ participant_id: "host", display_name: "Host", position: 1 }] }),
    );
    assert.match(client.textOf("phase"), /回答者がいません/);
  } finally {
    client.dispose();
  }
});

test("司会を続けて移譲した後に再同期した画面は、在室中の元回答者を退出と案内しない（#839）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    send(socket, buzzAccepted(2, { participantId: "alice", displayName: "Alice" }));
    send(socket, { type: "host_transferred", room_instance_id: "inst-1", revision: 3, from: "host", to: "alice" });
    send(socket, { type: "host_transferred", room_instance_id: "inst-1", revision: 4, from: "alice", to: "bob" });
    send(
      socket,
      buzzerState({
        selfId: "host",
        selfRole: "player",
        phase: "locked",
        revision: 4,
        participants: [
          participant("host", "Host"),
          participant("alice", "Alice"),
          participant("bob", "Bob", { role: "host" }),
        ],
        buzzes: [{ participant_id: "alice", display_name: "Alice", position: 1 }],
      }),
    );
    assert.match(client.textOf("phase"), /回答者がいません/);
    assert.doesNotMatch(client.textOf("phase"), /退出/);
  } finally {
    client.dispose();
  }
});

test("押順の全員が退出した状態への再同期は、回答者の退出を案内する（#839）", () => {
  const client = startClient();
  try {
    joinAs(
      client,
      asHost({ phase: "locked", buzzes: [{ participant_id: "carol", display_name: "Carol", position: 1 }] }),
    );
    assert.match(client.textOf("phase"), /回答者が退出しました/);
  } finally {
    client.dispose();
  }
});

test("受付し直すと押した順が消えて受付中に戻る", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    send(socket, buzzAccepted(2, { participantId: "alice", displayName: "Alice" }));
    send(socket, judged(3, { participantId: "alice", displayName: "Alice", judgment: "incorrect" }));
    client.click("reopen");
    send(socket, reply(lastSent(socket, "reopen").request_id, reopened(4)));
    assert.deepEqual(client.childTextContents("buzzes"), []);
    assert.match(client.textOf("phase"), /受付中/);
    // 次に押した人が回答者になる。
    send(socket, buzzAccepted(5, { participantId: "bob", displayName: "Bob" }));
    assert.match(client.textOf("phase"), /回答者：Bob/);
  } finally {
    client.dispose();
  }
});

test("誤答した参加者はその問題では押せず、理由が分かる", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asPlayer("alice"));
    send(socket, buzzAccepted(2, { participantId: "alice", displayName: "Alice" }));
    send(socket, judged(3, { participantId: "alice", displayName: "Alice", judgment: "incorrect" }));
    send(socket, reopened(4));
    assert.equal(client.isDisabled("buzz"), true, "誤答したのに押せる");
    assert.match(client.textOf("phase"), /もう押せません/);
    // 他の参加者は押せる。
    const other = startClient();
    try {
      joinAs(other, asPlayer("bob", { excluded: ["alice"], revision: 4 }));
      assert.equal(other.isDisabled("buzz"), false);
    } finally {
      other.dispose();
    }
  } finally {
    client.dispose();
  }
});

test("誤答済みの参加者が司会を返しても、押せると案内しない（#873）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asPlayer("alice"));
    send(socket, buzzAccepted(2, { participantId: "alice", displayName: "Alice" }));
    send(socket, judged(3, { participantId: "alice", displayName: "Alice", judgment: "incorrect" }));
    send(socket, reopened(4));
    send(socket, { type: "host_transferred", room_instance_id: "inst-1", revision: 5, from: "host", to: "alice" });
    send(socket, { type: "host_transferred", room_instance_id: "inst-1", revision: 6, from: "alice", to: "host" });
    assert.match(client.textOf("notice"), /司会を渡しました/);
    assert.doesNotMatch(client.textOf("notice"), /BUZZ できます/);
    assert.equal(client.isDisabled("buzz"), true, "誤答したのに押せる");
    assert.match(client.textOf("phase"), /もう押せません/);
  } finally {
    client.dispose();
  }
});

test("押下済みの参加者が司会を経て戻っても、受付中に BUZZ を押すよう案内しない（#948）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asPlayer("alice"));
    send(socket, buzzAccepted(2, { participantId: "alice", displayName: "Alice" }));
    send(socket, { type: "host_transferred", room_instance_id: "inst-1", revision: 3, from: "host", to: "alice" });
    // 候補が尽きたので、押順を保持したまま受付中に戻る。
    send(socket, phaseChanged(4, "open"));
    send(socket, { type: "host_transferred", room_instance_id: "inst-1", revision: 5, from: "alice", to: "host" });
    assert.equal(client.isDisabled("buzz"), true, "押下済みなのに押せる");
    assert.doesNotMatch(client.textOf("phase"), /BUZZ を押してください/);
    assert.match(client.textOf("phase"), /押下済み/);
  } finally {
    client.dispose();
  }
});

test("自分の押順が残る受付中の state は、押下済みと案内してボタンを無効にする（#948）", () => {
  const client = startClient();
  try {
    joinAs(
      client,
      asPlayer("alice", { buzzes: [{ participant_id: "alice", display_name: "Alice", position: 1 }] }),
    );
    assert.equal(client.isDisabled("buzz"), true);
    assert.doesNotMatch(client.textOf("phase"), /BUZZ を押してください/);
    assert.match(client.textOf("phase"), /押下済み/);
  } finally {
    client.dispose();
  }
});

test("順位は同点を同じ順位にし、退出した人の得点も判定時の名前で残す", () => {
  const client = startClient();
  try {
    const socket = joinAs(
      client,
      asPlayer("bob", {
        phase: "waiting",
        participants: [...people, participant("carol", "Carol")],
        results: [
          result(1, "alice", "Alice", "correct"),
          result(2, "bob", "Bob", "incorrect"),
          result(2, "carol", "Carol", "correct"),
          result(3, "dave", "Dave", "correct"),
          result(4, "dave", "Dave", "correct"),
        ],
      }),
    );
    // 司会は並ばない。dave は既に退出しているが得点は残る。
    assert.deepEqual(client.childTextContents("ranking"), [
      "1位 Dave 2点",
      "2位 Alice 1点",
      "2位 Carol 1点",
      "4位 Bob 0点",
    ]);
    send(socket, participantLeft(2, "alice"));
    assert.ok(client.childTextContents("ranking").includes("2位 Alice 1点"), "退出で得点が消えた");
  } finally {
    client.dispose();
  }
});

test("司会は結果の一覧から判定を訂正でき、訂正の通知で順位が変わる", () => {
  const client = startClient();
  try {
    const socket = joinAs(
      client,
      asHost({ phase: "waiting", results: [result(1, "alice", "Alice", "incorrect")] }),
    );
    const item = client.node("history").children[0];
    assert.equal(item.textContent, "第1問 Alice 誤答");
    const button = item.children[0];
    assert.equal(button.textContent, "正解に訂正");
    client.clickWithin("history", button);
    const sent = lastSent(socket, "correct_result");
    assert.deepEqual(
      { round: sent.round_id, who: sent.participant_id, judgment: sent.judgment },
      { round: 1, who: "alice", judgment: "correct" },
    );
    send(socket, resultCorrected(2, 1, "alice", "correct"));
    assert.deepEqual(client.childTextContents("ranking")[0], "1位 Alice 1点");
    assert.equal(client.node("history").children[0].textContent, "第1問 Alice 正解");
  } finally {
    client.dispose();
  }
});

test("参加通知では訂正ボタンを作り直さず、訂正の通知では更新する（#851）", () => {
  const client = startClient();
  try {
    const socket = joinAs(
      client,
      asHost({ phase: "waiting", results: [result(1, "alice", "Alice", "correct")] }),
    );
    const button = client.node("history").children[0].children[0];
    send(socket, participantJoined(2, participant("chris", "Chris")));
    assert.match(client.node("ranking").children.map((c) => c.textContent).join(), /Chris/);
    assert.strictEqual(client.node("history").children[0].children[0], button);

    send(socket, resultCorrected(3, 1, "alice", "incorrect"));
    assert.equal(client.node("history").children[0].textContent, "第1問 Alice 誤答");
    assert.equal(client.node("history").children[0].children[0].textContent, "正解に訂正");
  } finally {
    client.dispose();
  }
});

test("誤答の直後に正解へ訂正しても、進行欄は誤答のままと言わない（#781）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    send(socket, buzzAccepted(2, { participantId: "alice", displayName: "Alice" }));
    send(socket, judged(3, { participantId: "alice", displayName: "Alice", judgment: "incorrect" }));
    assert.match(client.textOf("phase"), /誤答でした/);
    send(socket, resultCorrected(4, 1, "alice", "correct"));
    assert.equal(client.node("history").children[0].textContent, "第1問 Alice 正解");
    assert.doesNotMatch(client.textOf("phase"), /誤答でした/);
    assert.match(client.textOf("phase"), /Alice.*正解に訂正/);
    assert.deepEqual(
      JUDGE_BUTTONS.filter((id) => !client.isDisabled(id)),
      ["next-candidate", "reopen"],
    );
  } finally {
    client.dispose();
  }
});

test("誤答を正解に訂正したあと次の候補も正解にしたら、進行欄は正解者を全員表示する（#787）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    send(socket, buzzAccepted(2, { participantId: "alice", displayName: "Alice" }));
    send(socket, buzzAccepted(3, { participantId: "bob", displayName: "Bob", position: 2 }));
    send(socket, judged(4, { participantId: "alice", displayName: "Alice", judgment: "incorrect" }));
    send(socket, resultCorrected(5, 1, "alice", "correct"));
    send(socket, answererChanged(6, "bob", "locked"));
    assert.match(client.textOf("phase"), /回答者：Bob/);
    send(socket, judged(7, { participantId: "bob", displayName: "Bob", judgment: "correct" }));
    assert.match(client.textOf("phase"), /正解：Alice、Bob/);
  } finally {
    client.dispose();
  }
});

test("訂正後に受付し直して次の回答者が誤答なら、進行欄はその誤答を出す（#822）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    send(socket, buzzAccepted(2, { participantId: "alice", displayName: "Alice" }));
    send(socket, judged(3, { participantId: "alice", displayName: "Alice", judgment: "incorrect" }));
    send(socket, resultCorrected(4, 1, "alice", "correct"));
    send(socket, reopened(5));
    send(socket, buzzAccepted(6, { participantId: "bob", displayName: "Bob" }));
    assert.match(client.textOf("phase"), /回答者：Bob/);
    send(socket, judged(7, { participantId: "bob", displayName: "Bob", judgment: "incorrect" }));
    assert.match(client.textOf("phase"), /誤答でした/);
    // 誤答の後に過去の結果を訂正し直したら、訂正の案内に戻る。
    send(socket, resultCorrected(8, 1, "bob", "correct"));
    assert.match(client.textOf("phase"), /Alice、Bobの回答は正解に訂正/);
  } finally {
    client.dispose();
  }
});

test("訂正後に受付し直して一時停止したら、受付前と案内し、閉じれば正解者を出す（#863）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    send(socket, buzzAccepted(2, { participantId: "alice", displayName: "Alice" }));
    send(socket, judged(3, { participantId: "alice", displayName: "Alice", judgment: "incorrect" }));
    send(socket, resultCorrected(4, 1, "alice", "correct"));
    send(socket, reopened(5));
    send(socket, phaseChanged(6, "waiting"));
    assert.match(client.textOf("phase"), /受付前（「受付開始」で始まります）/);
    assert.equal(client.isDisabled("open-acceptance"), false);
    assert.equal(client.node("history").children[0].textContent, "第1問 Alice 正解");

    // スキップで閉じた問題は開き直せないので、正解者を出す。
    send(socket, { ...phaseChanged(7, "waiting"), closed: true });
    assert.match(client.textOf("phase"), /正解：Alice（「次の問題へ」で次へ）/);
    assert.equal(client.isDisabled("open-acceptance"), true);
  } finally {
    client.dispose();
  }
});

test("再同期しても、直近の誤答より前の正解訂正を進行欄に出さない（#833）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost());
    send(
      socket,
      asHost({
        phase: "locked",
        revision: 9,
        excluded: ["alice", "bob"],
        buzzes: [{ participant_id: "bob", display_name: "Bob", position: 1 }],
        results: [result(1, "alice", "Alice", "correct"), result(1, "bob", "Bob", "incorrect")],
      }),
    );
    assert.match(client.textOf("phase"), /回答者がいません/);
    assert.doesNotMatch(client.textOf("phase"), /正解に訂正/);
  } finally {
    client.dispose();
  }
});

test("最後の判定を正解に訂正した状態への再同期は、訂正の案内を保つ（#833）", () => {
  const client = startClient();
  try {
    joinAs(
      client,
      asHost({
        phase: "locked",
        excluded: ["alice"],
        buzzes: [{ participant_id: "alice", display_name: "Alice", position: 1 }],
        results: [result(1, "alice", "Alice", "correct")],
      }),
    );
    assert.match(client.textOf("phase"), /Alice.*正解に訂正/);
  } finally {
    client.dispose();
  }
});

test("受付し直しで押順から消えた人の訂正は、再同期で出さない（#833）", () => {
  const client = startClient();
  try {
    joinAs(
      client,
      asHost({
        phase: "locked",
        excluded: ["alice"],
        buzzes: [{ participant_id: "bob", display_name: "Bob", position: 1 }],
        results: [result(1, "alice", "Alice", "correct")],
      }),
    );
    assert.doesNotMatch(client.textOf("phase"), /正解に訂正/);
  } finally {
    client.dispose();
  }
});

test("訂正の通知が2回のクリックの間に届いても、逆向きの訂正を送らない", () => {
  const client = startClient();
  try {
    const socket = joinAs(
      client,
      asHost({ phase: "waiting", results: [result(1, "alice", "Alice", "incorrect")] }),
    );
    client.clickWithin("history", client.node("history").children[0].children[0]);
    send(socket, resultCorrected(2, 1, "alice", "correct"));
    const flipped = client.node("history").children[0].children[0];
    assert.equal(flipped.textContent, "誤答に訂正");
    assert.equal(flipped.disabled, true, "訂正の直後に逆向きの訂正を押せる");
    client.clickWithin("history", flipped);
    const sent = () =>
      socket.sent.map((raw) => JSON.parse(raw)).filter((m) => m.type === "correct_result");
    assert.equal(sent().length, 1, "連打で逆向きの訂正を送った");

    // 保留が明ければ、意図した再訂正はできる。
    client.runTimers();
    const again = client.node("history").children[0].children[0];
    assert.equal(again.disabled, false);
    client.clickWithin("history", again);
    assert.deepEqual(sent().map((m) => m.judgment), ["correct", "incorrect"]);
  } finally {
    client.dispose();
  }
});

test("参加者と終了後の司会には訂正ボタンが出ない", () => {
  for (const state of [
    asPlayer("alice", { phase: "waiting", results: [result(1, "alice", "Alice", "correct")] }),
    asHost({ phase: "finished", results: [result(1, "alice", "Alice", "correct")] }),
  ]) {
    const client = startClient();
    try {
      joinAs(client, state);
      assert.equal(client.node("history").children[0].children.length, 0);
    } finally {
      client.dispose();
    }
  }
});

function csvFrom(client) {
  const href = client.node("export-csv").href;
  const prefix = "data:text/csv;charset=utf-8,";
  assert.ok(href.startsWith(prefix));
  return decodeURIComponent(href.slice(prefix.length));
}

test("CSV は画面と同じ順位で、式に見える名前・引用符・日本語を安全に書き出す", () => {
  const client = startClient();
  try {
    joinAs(
      client,
      asHost({
        phase: "finished",
        participants: [
          participant("host", "Host", { role: "host" }),
          participant("a", "=HYPERLINK(\"x\")"),
          participant("b", "-1+2"),
          participant("c", "@cmd"),
          participant("d", "さくら, \"桜\""),
          participant("e", "＝1+2"),
          participant("f", "＋1"),
          participant("g", "－1"),
          participant("h", "＠cmd"),
        ],
        results: [result(1, "d", "さくら, \"桜\"", "correct"), result(2, "a", "=HYPERLINK(\"x\")", "incorrect")],
      }),
    );
    const csv = csvFrom(client);
    assert.ok(csv.startsWith("﻿"), "BOM が無い");
    const lines = csv.slice(1).split("\r\n");
    assert.deepEqual(lines, [
      '"順位","名前","得点","正解","誤答"',
      '"1","さくら, ""桜""","1","1","0"',
      '"2","\'－1","0","0","0"',
      '"2","\'-1+2","0","0","0"',
      '"2","\'@cmd","0","0","0"',
      '"2","\'＠cmd","0","0","0"',
      '"2","\'＋1","0","0","0"',
      '"2","\'＝1+2","0","0","0"',
      '"2","\'=HYPERLINK(""x"")","0","0","1"',
      "",
    ]);
    // 画面の順位と CSV の順位が一致する。
    assert.deepEqual(
      client.childTextContents("ranking"),
      [
        "1位 さくら, \"桜\" 1点",
        "2位 －1 0点",
        "2位 -1+2 0点",
        "2位 @cmd 0点",
        "2位 ＠cmd 0点",
        "2位 ＋1 0点",
        "2位 ＝1+2 0点",
        "2位 =HYPERLINK(\"x\") 0点",
      ],
    );
  } finally {
    client.dispose();
  }
});

test("結果をコピーでき、コピー API が無ければ選択してコピーする", () => {
  let copied = null;
  const client = startClient({
    execCommand: (command) => {
      copied = command;
      return true;
    },
  });
  try {
    joinAs(client, asHost({ phase: "finished", results: [result(1, "alice", "Alice", "correct")] }));
    client.click("copy-results");
    assert.equal(copied, "copy");
    assert.match(client.textOf("export-result"), /コピーしました/);
    const text = client.node("results-text").value;
    assert.match(text, /1位 Alice 1点（正解1・誤答0）/);
    assert.match(text, /第1問 Alice 正解/);
  } finally {
    client.dispose();
  }
});

test("コピー API の応答待ち中に訂正が入り、その後拒否されても、代替コピーは訂正後の結果になる（#811）", async () => {
  let rejectWrite;
  let copiedText = null;
  let resultsEl = null;
  const client = startClient({
    clipboard: {
      writeText: () =>
        new Promise((_, reject) => {
          rejectWrite = reject;
        }),
    },
    execCommand: () => {
      copiedText = resultsEl.value;
      return true;
    },
  });
  try {
    const socket = joinAs(
      client,
      asHost({ phase: "finished", results: [result(1, "alice", "Alice", "incorrect")] }),
    );
    resultsEl = client.node("results-text");
    client.click("copy-results");
    send(socket, resultCorrected(2, 1, "alice", "correct"));
    rejectWrite(new Error("denied"));
    // harness が setTimeout を差し替えるので、microtask を流すには setImmediate を使う
    await new Promise((resolve) => setImmediate(resolve));
    assert.match(resultsEl.value, /1位 Alice 1点（正解1・誤答0）/);
    assert.match(resultsEl.value, /第1問 Alice 正解/);
    assert.equal(copiedText, resultsEl.value);
    assert.match(client.textOf("export-result"), /コピーしました/);
  } finally {
    client.dispose();
  }
});

test("別の部屋に参加したら、前の部屋で出したコピーの案内を消す（#869）", () => {
  const client = startClient({ execCommand: () => true });
  try {
    client.submitJoin("FIRST", "Alice");
    const first = client.latestSocket();
    first.handlers.open?.();
    send(first, asHost({ phase: "finished", results: [result(1, "alice", "Alice", "correct")] }));
    client.click("copy-results");
    assert.match(client.textOf("export-result"), /コピーしました/);

    first.handlers.close?.();
    client.submitJoin("SECOND", "Bob");
    const second = client.latestSocket();
    second.handlers.open?.();
    send(second, asHost());
    assert.equal(client.textOf("export-result"), "");
  } finally {
    client.dispose();
  }
});

test("別の部屋への参加待ちに前の結果をコピーしても、移動先に案内を残さない（#979）", () => {
  const client = startClient({ execCommand: () => true });
  try {
    client.submitJoin("FIRST", "Alice");
    const first = client.latestSocket();
    first.handlers.open?.();
    send(first, asHost({ phase: "finished", results: [result(1, "alice", "Alice", "correct")] }));
    first.handlers.close?.();
    client.submitJoin("SECOND", "Bob");
    const second = client.latestSocket();
    second.handlers.open?.();
    client.click("copy-results");
    assert.match(client.node("results-text").value, /部屋 FIRST/);
    assert.match(client.textOf("export-result"), /コピーしました/);
    send(second, asHost());
    assert.equal(client.textOf("export-result"), "");
  } finally {
    client.dispose();
  }
});

for (const [title, corrected, expected] of [
  ["判定が訂正されたら、再コピーを案内する", true, /結果が変わりました/],
  ["本文が同じなら、成功と案内する", false, /結果をコピーしました/],
]) test(`コピーの完了前に${title}（#993）`, async () => {
  let resolveWrite;
  let written;
  const client = startClient({
    clipboard: {
      writeText: (text) => {
        written = text;
        return new Promise((resolve) => {
          resolveWrite = resolve;
        });
      },
    },
  });
  try {
    const socket = joinAs(client, asHost({ results: [result(1, "alice", "Alice", "incorrect")] }));
    client.click("copy-results");
    if (corrected) send(socket, resultCorrected(2, 1, "alice", "correct"));
    resolveWrite();
    await new Promise((resolve) => setImmediate(resolve));
    assert.equal(client.node("results-text").value === written, !corrected);
    assert.match(client.textOf("export-result"), expected);
  } finally {
    client.dispose();
  }
});

test("コピーの完了前に切断しても、結果の変化とは扱わない（#993）", async () => {
  let resolveWrite;
  const client = startClient({
    clipboard: {
      writeText: () =>
        new Promise((resolve) => {
          resolveWrite = resolve;
        }),
    },
  });
  try {
    const socket = joinAs(client, asHost({ results: [result(1, "alice", "Alice", "correct")] }));
    client.click("copy-results");
    socket.handlers.close?.();
    resolveWrite();
    await new Promise((resolve) => setImmediate(resolve));
    assert.doesNotMatch(client.textOf("export-result"), /結果が変わりました/);
  } finally {
    client.dispose();
  }
});

test("参加待ちに始めたコピーが部屋の移動後に完了しても、案内を出さない（#979）", async () => {
  let resolveWrite;
  const client = startClient({
    clipboard: {
      writeText: () =>
        new Promise((resolve) => {
          resolveWrite = resolve;
        }),
    },
  });
  try {
    client.submitJoin("FIRST", "Alice");
    const first = client.latestSocket();
    first.handlers.open?.();
    send(first, asHost({ phase: "finished", results: [result(1, "alice", "Alice", "correct")] }));
    first.handlers.close?.();
    client.submitJoin("SECOND", "Bob");
    const second = client.latestSocket();
    second.handlers.open?.();
    client.click("copy-results");
    send(second, asHost());
    resolveWrite();
    await new Promise((resolve) => setImmediate(resolve));
    assert.equal(client.textOf("export-result"), "");
  } finally {
    client.dispose();
  }
});

test("コピーの完了が別の部屋への切り替え後に届いても、案内を出さない（#869）", async () => {
  let resolveWrite;
  const client = startClient({
    clipboard: {
      writeText: () =>
        new Promise((resolve) => {
          resolveWrite = resolve;
        }),
    },
  });
  try {
    client.submitJoin("FIRST", "Alice");
    const first = client.latestSocket();
    first.handlers.open?.();
    send(first, asHost({ phase: "finished", results: [result(1, "alice", "Alice", "correct")] }));
    client.click("copy-results");
    first.handlers.close?.();
    client.submitJoin("SECOND", "Bob");
    const second = client.latestSocket();
    second.handlers.open?.();
    send(second, asHost());
    resolveWrite();
    await new Promise((resolve) => setImmediate(resolve));
    assert.equal(client.textOf("export-result"), "");
  } finally {
    client.dispose();
  }
});

test("コピーの拒否が別の部屋への切り替え後に届いたら、移動先の結果を選択もコピーもしない（#922）", async () => {
  let rejectWrite;
  const commands = [];
  const client = startClient({
    clipboard: {
      writeText: () =>
        new Promise((_, reject) => {
          rejectWrite = reject;
        }),
    },
    execCommand: (command) => {
      commands.push(command);
      return true;
    },
  });
  try {
    client.submitJoin("FIRST", "Alice");
    const first = client.latestSocket();
    first.handlers.open?.();
    send(first, asHost({ phase: "finished", results: [result(1, "alice", "Alice", "correct")] }));
    client.click("copy-results");
    first.handlers.close?.();
    client.submitJoin("SECOND", "Bob");
    const second = client.latestSocket();
    second.handlers.open?.();
    send(second, asHost());
    const before = client.node("results-text").value;
    rejectWrite(new Error("denied"));
    await new Promise((resolve) => setImmediate(resolve));
    assert.deepEqual(commands, []);
    assert.equal(client.node("results-text").selected, undefined);
    assert.equal(client.node("results-text").value, before);
    assert.equal(client.textOf("export-result"), "");
  } finally {
    client.dispose();
  }
});

function pendingCopyClient() {
  const copy = { commands: [] };
  copy.client = startClient({
    clipboard: {
      writeText: () =>
        new Promise((_, reject) => {
          copy.reject = async () => {
            reject(new Error("denied"));
            await new Promise((done) => setImmediate(done));
          };
        }),
    },
    execCommand: (command) => {
      copy.commands.push(command);
      return true;
    },
  });
  return copy;
}

function finishRoom(client, roomId) {
  client.submitJoin(roomId, "Alice");
  const socket = client.latestSocket();
  socket.handlers.open?.();
  send(socket, asHost({ phase: "finished", results: [result(1, "alice", "Alice", "correct")] }));
  return socket;
}

test("別の部屋の終了後にその部屋がなくなっても、前の部屋のコピー拒否はその結果に触れない（#922）", async () => {
  const copy = pendingCopyClient();
  const { client } = copy;
  try {
    const first = finishRoom(client, "FIRST");
    client.click("copy-results");
    first.handlers.close?.();
    const second = finishRoom(client, "SECOND");
    second.handlers.close?.();
    client.runTimers();
    const next = client.latestSocket();
    next.handlers.open?.();
    send(next, error("room_gone"));
    await copy.reject();
    assert.deepEqual(copy.commands, []);
    assert.equal(client.node("results-text").selected, undefined);
  } finally {
    client.dispose();
  }
});

test("部屋がなくなった後に始めたコピーは、同じ部屋へ小文字で参加し直しても代替コピーする（#922）", async () => {
  const copy = pendingCopyClient();
  const { client } = copy;
  try {
    const first = finishRoom(client, "FIRST");
    first.handlers.close?.();
    client.runTimers();
    const next = client.latestSocket();
    next.handlers.open?.();
    send(next, error("room_gone"));
    client.click("copy-results");
    client.submitJoin("first", "Alice");
    await copy.reject();
    assert.deepEqual(copy.commands, ["copy"]);
  } finally {
    client.dispose();
  }
});

function finishAndDisconnect(client) {
  const socket = joinAs(client, asHost({ results: [result(1, "alice", "Alice", "correct")] }));
  send(socket, phaseChanged(2, "finished"));
  const csv = csvFrom(client);
  const text = client.node("results-text").value;
  socket.handlers.close?.();
  return { csv, text };
}

function assertRetained(client, { csv, text }) {
  assert.equal(client.node("results").hidden, false);
  assert.equal(client.node("export").hidden, false);
  assert.equal(client.node("export-retained").hidden, false);
  assert.match(client.textOf("export-retained"), /終了結果/);
  assert.equal(csvFrom(client), csv);
  assert.equal(client.node("results-text").value, text);
}

for (const code of ["room_gone", "session_finished"]) test(`終了結果は切断中も、復帰が ${code} で失敗した後も書き出せる（#821, #983）`, () => {
  let copied = null;
  let resultsEl = null;
  const client = startClient({
    execCommand: () => {
      copied = resultsEl.value;
      return true;
    },
  });
  try {
    const kept = finishAndDisconnect(client);
    resultsEl = client.node("results-text");
    assert.match(kept.text, /1位 Alice 1点/);
    assertRetained(client, kept);

    client.runTimers();
    const next = client.latestSocket();
    next.handlers.open?.();
    send(next, error(code));
    assert.equal(client.connectionState(), code === "room_gone" ? "resume-failed" : "disconnected");
    assert.doesNotMatch(client.textOf("status"), /参加できます/);
    assertRetained(client, kept);
    client.click("copy-results");
    assert.equal(copied, kept.text);
  } finally {
    client.dispose();
  }
});

test("別の部屋の state を受け取ったら、前の部屋の終了結果は残さない（#821）", () => {
  const client = startClient();
  try {
    finishAndDisconnect(client);
    client.runTimers();
    const next = client.latestSocket();
    next.handlers.open?.();
    send(next, asHost());
    assert.equal(client.node("export-retained").hidden, true);
    next.handlers.close?.();
    assert.equal(client.node("results").hidden, true);
    assert.equal(client.node("export").hidden, true);
  } finally {
    client.dispose();
  }
});

test("終了していない結果は、切断後に書き出せる扱いにしない（#821）", () => {
  const client = startClient();
  try {
    const socket = joinAs(client, asHost({ results: [result(1, "alice", "Alice", "correct")] }));
    socket.handlers.close?.();
    assert.equal(client.node("results").hidden, true);
    assert.equal(client.node("export").hidden, true);
  } finally {
    client.dispose();
  }
});

test("同名の2人は判定履歴・順位・保存結果でも印で区別し、退出後も訂正先が分かる（#854）", () => {
  const client = startClient();
  try {
    const host = participant("host", "Host", { role: "host" });
    const socket = joinAs(
      client,
      asHost({
        phase: "waiting",
        participants: [host, participant("abcd0001", "Alex"), participant("efgh0002", "Alex")],
        results: [result(1, "abcd0001", "Alex", "incorrect"), result(1, "efgh0002", "Alex", "incorrect")],
      }),
    );
    const assertLabelled = () => {
      assert.deepEqual(
        client.node("history").children.map((li) => li.textContent),
        ["第1問 Alex #abcd 誤答", "第1問 Alex #efgh 誤答"],
      );
      assert.deepEqual(client.childTextContents("ranking"), ["1位 Alex #abcd 0点", "1位 Alex #efgh 0点"]);
      assert.match(csvFrom(client), /"Alex #abcd"[^]*"Alex #efgh"/);
      assert.match(client.node("results-text").value, /第1問 Alex #abcd 誤答\n第1問 Alex #efgh 誤答/);
    };
    assertLabelled();

    send(socket, participantLeft(2, "abcd0001"));
    assertLabelled();
    assert.deepEqual(client.childTextContents("participants"), ["Host（司会・接続中）", "Alex #efgh（参加者・接続中）"]);

    client.clickWithin("history", client.node("history").children[1].children[0]);
    assert.equal(lastSent(socket, "correct_result").participant_id, "efgh0002");
  } finally {
    client.dispose();
  }
});

test("同名の2人は押順と現在の回答者でも印で区別し、退出後も保つ（#859）", () => {
  const client = startClient();
  try {
    const host = participant("host", "Host", { role: "host" });
    const socket = joinAs(
      client,
      asHost({ participants: [host, participant("p001", "A"), participant("p002", "A")] }),
    );
    send(socket, buzzAccepted(2, { participantId: "p001", displayName: "A" }));
    send(socket, buzzAccepted(3, { participantId: "p002", displayName: "A", position: 2 }));
    assert.deepEqual(client.childTextContents("buzzes"), ["A #p001", "A #p002"]);
    assert.match(client.textOf("phase"), /回答者：A #p001/);

    client.click("judge-incorrect");
    const wrong = lastSent(socket, "judge_incorrect");
    assert.equal(wrong.participant_id, "p001");
    send(socket, reply(wrong.request_id, judged(4, { participantId: "p001", displayName: "A", judgment: "incorrect" })));

    client.click("next-candidate");
    const next = lastSent(socket, "next_candidate");
    send(socket, reply(next.request_id, answererChanged(5, "p002", "locked")));
    assert.match(client.textOf("phase"), /回答者：A #p002/);

    // 判定のない同名の人が退出しても、押順に残る間は区別する。
    send(socket, participantLeft(6, "p001"));
    assert.deepEqual(client.childTextContents("buzzes"), ["A #p001", "A #p002"]);
    assert.match(client.textOf("phase"), /回答者：A #p002/);

    client.click("judge-correct");
    assert.equal(lastSent(socket, "judge_correct").participant_id, "p002");
  } finally {
    client.dispose();
  }
});

test("判定のない同名の人が退出しても、押順の印は残る（#859）", () => {
  const client = startClient();
  try {
    const host = participant("host", "Host", { role: "host" });
    const socket = joinAs(
      client,
      asHost({ participants: [host, participant("p001", "A"), participant("p002", "A")] }),
    );
    send(socket, buzzAccepted(2, { participantId: "p001", displayName: "A" }));
    send(socket, buzzAccepted(3, { participantId: "p002", displayName: "A", position: 2 }));
    send(socket, participantLeft(4, "p002"));
    assert.deepEqual(client.childTextContents("buzzes"), ["A #p001", "A #p002"]);
    assert.deepEqual(client.childTextContents("participants"), ["Host（司会・接続中）", "A #p001（参加者・接続中）"]);
    assert.match(client.textOf("phase"), /回答者：A #p001/);
  } finally {
    client.dispose();
  }
});

test("正解の直後と誤答への訂正後も、進行欄の正解者を印で区別する（#862）", () => {
  const client = startClient();
  try {
    const host = participant("host", "Host", { role: "host" });
    const socket = joinAs(
      client,
      asHost({ participants: [host, participant("p001", "A"), participant("p002", "A")] }),
    );
    send(socket, buzzAccepted(2, { participantId: "p001", displayName: "A" }));
    send(socket, buzzAccepted(3, { participantId: "p002", displayName: "A", position: 2 }));

    client.click("judge-correct");
    const right = lastSent(socket, "judge_correct");
    send(socket, reply(right.request_id, judged(4, { participantId: "p001", displayName: "A", judgment: "correct" })));
    assert.match(client.textOf("phase"), /正解：A #p001（/);
  } finally {
    client.dispose();
  }
});

test("誤答を正解に訂正した表示でも、正解者を印で区別する（#862）", () => {
  const client = startClient();
  try {
    const host = participant("host", "Host", { role: "host" });
    const socket = joinAs(
      client,
      asHost({ participants: [host, participant("p001", "A"), participant("p002", "A")] }),
    );
    send(socket, buzzAccepted(2, { participantId: "p001", displayName: "A" }));
    send(socket, buzzAccepted(3, { participantId: "p002", displayName: "A", position: 2 }));

    client.click("judge-incorrect");
    const wrong = lastSent(socket, "judge_incorrect");
    send(socket, reply(wrong.request_id, judged(4, { participantId: "p001", displayName: "A", judgment: "incorrect" })));

    client.clickWithin("history", client.node("history").children[0].children[0]);
    const fix = lastSent(socket, "correct_result");
    send(
      socket,
      reply(fix.request_id, judged(5, { participantId: "p001", displayName: "A", judgment: "correct", phase: "locked" })),
    );
    assert.match(client.textOf("phase"), /A #p001の回答は正解に訂正されました/);
  } finally {
    client.dispose();
  }
});

test("会場表示は順位を出すが、書き出しの部品は出さない", () => {
  const client = startClient({ pathname: "/r/K7M2QX/display" });
  try {
    const socket = client.latestSocket();
    socket.handlers.open?.();
    send(
      socket,
      buzzerState({
        selfId: null,
        selfRole: "display",
        participants: people,
        results: [result(1, "bob", "Bob", "correct")],
      }),
    );
    assert.equal(client.node("results").hidden, false);
    assert.equal(client.node("export").hidden, true);
    assert.deepEqual(client.childTextContents("ranking"), ["1位 Bob 1点", "2位 Alice 0点"]);
    send(socket, phaseChanged(2, "finished"));
    assert.match(client.textOf("phase"), /終了しました/);
  } finally {
    client.dispose();
  }
});
