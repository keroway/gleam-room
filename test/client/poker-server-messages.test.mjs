// handleServerMessage（web_poker.gleam）が state/participant_joined/
// participant_left/vote_registered/revealed/round_reset/error の各分岐を
// 正しく処理することの回帰テスト。web.gleam 側の server-messages.test.mjs
// （#187）と同じ狙いで、加えて Planning Poker 固有の受け入れ基準
// （reveal 前は投票値が見えない・自分の投票は reveal 前なら変更できる）
// を検証する。
import { test } from "node:test";
import assert from "node:assert/strict";
import { startClient } from "./harness.mjs";

const POKER_MODULE = { modulePath: "src/gleamroom/web_poker.gleam", functionName: "poker_html" };

function joinAndConnect(client, participants = [], phase = "voting", votes = []) {
  client.submitJoin();
  const socket = client.latestSocket();
  socket.handlers.open?.();
  socket.handlers.message?.({
    data: JSON.stringify({ type: "state", phase, participants, votes }),
  });
  return socket;
}

// request_id 付きで送られた reset/vote への直接応答を注入する。sent を省くと直近の送信。
function replyToLast(socket, result, sent = JSON.parse(socket.sent[socket.sent.length - 1])) {
  socket.handlers.message?.({
    data: JSON.stringify({ type: "vote_reply", request_id: sent.request_id, result }),
  });
}

test("participant_joined は participants に追加されログに残る", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client);
    socket.handlers.message?.({
      data: JSON.stringify({
        type: "participant_joined",
        participant: { participant_id: "p1", display_name: "Alice", has_voted: false },
      }),
    });

    assert.ok(
      client.logs.some((line) => line.includes("joined: Alice")),
      "参加ログが残っていない",
    );
    assert.deepEqual(
      client.childTextContents("participants"),
      ["Alice (not voted)"],
      "participants 要素に Alice が描画されていない",
    );
  } finally {
    client.dispose();
  }
});

test("handleServerMessage内で例外が発生すると、握り潰さずerrの内容をログに残す（#552）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client);

    // 各 case はフィールド形状ガード済み（#527）のため、実際に例外を起こす
    // には switch(message.type) 自体が失敗する必要がある。"null" は妥当な
    // JSON だが message が null になり、.type 参照で TypeError を投げる。
    socket.handlers.message?.({
      data: "null",
    });

    const failureLog = client.logs.find((line) =>
      line.includes("failed to handle server message"),
    );
    assert.ok(failureLog, "ハンドリング失敗ログが残っていない");
    assert.ok(
      /Cannot read propert/.test(failureLog),
      `err の内容がログに含まれていない: ${failureLog}`,
    );
  } finally {
    client.dispose();
  }
});

test("participant_joined メッセージが妥当なJSONだが participant フィールド欠落だと、participants を更新せず部分適用状態にならない（#527）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client);
    socket.handlers.message?.({
      data: JSON.stringify({ type: "participant_joined" }),
    });

    assert.ok(
      client.logs.some((line) => line.includes("participant_joined message missing expected fields")),
      "形状不正を示すログが残っていない",
    );
    assert.deepEqual(
      client.childTextContents("participants"),
      [],
      "participant フィールド欠落なのに participants に描画されている",
    );
  } finally {
    client.dispose();
  }
});

test("participant_left はログに残る", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: false },
    ]);
    socket.handlers.message?.({
      data: JSON.stringify({ type: "participant_left", participant_id: "p1" }),
    });

    assert.ok(
      client.logs.some((line) => line.includes("left: p1")),
      "退出ログが残っていない",
    );
  } finally {
    client.dispose();
  }
});

test("reveal後にparticipant_leftを受信すると、退出者の投票も結果一覧から消える（#651）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(
      client,
      [
        { participant_id: "p1", display_name: "Alice", has_voted: true },
        { participant_id: "p2", display_name: "Bob", has_voted: true },
      ],
      "revealed",
      [
        { participant_id: "p1", display_name: "Alice", value: "5" },
        { participant_id: "p2", display_name: "Bob", value: "8" },
      ],
    );
    assert.deepEqual(client.childTextContents("votes"), ["Alice: 5", "Bob: 8"]);

    socket.handlers.message?.({
      data: JSON.stringify({ type: "participant_left", participant_id: "p2" }),
    });

    assert.deepEqual(client.childTextContents("participants"), ["Alice (voted)"]);
    assert.deepEqual(
      client.childTextContents("votes"),
      ["Alice: 5"],
      "退出者の投票が結果一覧に残っている",
    );
  } finally {
    client.dispose();
  }
});

test("reveal後にparticipant_joinedを受信すると、入室者の未投票行が結果一覧に追加される（#657）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(
      client,
      [{ participant_id: "p1", display_name: "Alice", has_voted: true }],
      "revealed",
      [{ participant_id: "p1", display_name: "Alice", value: "5" }],
    );
    const joined = JSON.stringify({
      type: "participant_joined",
      participant: { participant_id: "p2", display_name: "Bob", has_voted: false },
    });
    socket.handlers.message?.({ data: joined });
    // 同じイベントが重複しても行は増えない。
    socket.handlers.message?.({ data: joined });

    assert.deepEqual(client.childTextContents("participants"), ["Alice (voted)", "Bob (not voted)"]);
    assert.deepEqual(client.childTextContents("votes"), ["Alice: 5", "Bob: (no vote)"]);

    socket.handlers.message?.({
      data: JSON.stringify({ type: "participant_left", participant_id: "p2" }),
    });
    assert.deepEqual(client.childTextContents("votes"), ["Alice: 5"]);
  } finally {
    client.dispose();
  }
});

test("Voting中にparticipant_joinedを受信しても、結果一覧には行を追加しない（#657）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client);
    socket.handlers.message?.({
      data: JSON.stringify({
        type: "participant_joined",
        participant: { participant_id: "p2", display_name: "Bob", has_voted: false },
      }),
    });

    assert.deepEqual(client.childTextContents("participants"), ["Bob (not voted)"]);
    assert.deepEqual(client.childTextContents("votes"), []);
  } finally {
    client.dispose();
  }
});

test("participant_joined の display_name が欠落・null・数値だと、participants・公開中のvotesを変えず警告を残す（#754）", () => {
  for (const displayName of [undefined, null, 5]) {
    const client = startClient(POKER_MODULE);
    try {
      const socket = joinAndConnect(
        client,
        [{ participant_id: "p1", display_name: "Alice", has_voted: false }],
        "revealed",
        [{ participant_id: "p1", display_name: "Alice", value: null }],
      );
      socket.handlers.message?.({
        data: JSON.stringify({
          type: "participant_joined",
          participant: { participant_id: "p2", display_name: displayName },
        }),
      });

      assert.ok(
        client.logs.some((line) => line.includes("participant_joined message missing expected fields")),
        "形状不正を示すログが残っていない",
      );
      assert.deepEqual(client.childTextContents("participants"), ["Alice (not voted)"]);
      assert.deepEqual(client.childTextContents("votes"), ["Alice: (no vote)"]);
    } finally {
      client.dispose();
    }
  }
});

test("participant_joined の has_voted が boolean でないと、participants を変えず警告を残す（#758）", () => {
  for (const hasVoted of [undefined, null, "false", 0]) {
    const client = startClient(POKER_MODULE);
    try {
      const socket = joinAndConnect(client, [
        { participant_id: "p1", display_name: "Alice", has_voted: false },
      ]);
      socket.handlers.message?.({
        data: JSON.stringify({
          type: "participant_joined",
          participant: { participant_id: "p2", display_name: "Bob", has_voted: hasVoted },
        }),
      });

      assert.ok(
        client.logs.some((line) => line.includes("participant_joined message missing expected fields")),
        "形状不正を示すログが残っていない",
      );
      assert.deepEqual(client.childTextContents("participants"), ["Alice (not voted)"]);
    } finally {
      client.dispose();
    }
  }
});

test("state の participants[].has_voted が boolean でないと、connected にならず Join 期限を維持する（#758）", () => {
  for (const hasVoted of [undefined, null, "false", 1]) {
    const client = startClient(POKER_MODULE);
    try {
      client.submitJoin();
      const socket = client.latestSocket();
      socket.handlers.open?.();
      const before = client.timerDelays();
      socket.handlers.message?.({
        data: JSON.stringify({
          type: "state",
          phase: "voting",
          participants: [{ participant_id: "p1", display_name: "Alice", has_voted: hasVoted }],
          votes: [],
        }),
      });

      assert.notEqual(client.connectionState(), "connected");
      assert.deepEqual(client.timerDelays(), before);
      assert.ok(
        client.logs.some((line) => line.includes("state message missing expected fields")),
        "形状不正を示すログが残っていない",
      );
    } finally {
      client.dispose();
    }
  }
});

test("participant_left メッセージが妥当なJSONだが participant_id フィールド欠落だと、participants から誤って削除しない（#527）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: false },
    ]);
    socket.handlers.message?.({
      data: JSON.stringify({ type: "participant_left" }),
    });

    assert.ok(
      client.logs.some((line) => line.includes("participant_left message missing expected fields")),
      "形状不正を示すログが残っていない",
    );
    assert.deepEqual(
      client.childTextContents("participants"),
      ["Alice (not voted)"],
      "participant_id フィールド欠落なのに participants から削除されている",
    );
  } finally {
    client.dispose();
  }
});

test("vote_registered はログに残るが、投票値そのものは送られてこないので露出しない", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: false },
    ]);
    socket.handlers.message?.({
      data: JSON.stringify({ type: "vote_registered", participant_id: "p1" }),
    });

    assert.ok(
      client.logs.some((line) => line.includes("vote registered: p1")),
      "投票ログが残っていない",
    );
    // vote_registered のペイロードは participant_id だけで、投票値を
    // 一切含まない（reveal 前は他人の投票値が DOM に現れない、の起点）。
    assert.ok(
      !client.logs.some((line) => line.includes("value")),
      "vote_registered が投票値らしきものをログに出している",
    );
    assert.deepEqual(
      client.childTextContents("participants"),
      ["Alice (voted)"],
      "vote_registered 後に participants の投票済み表示が更新されていない",
    );
    assert.deepEqual(
      client.childTextContents("votes"),
      [],
      "reveal 前なのに votes 要素に何か描画されている",
    );
  } finally {
    client.dispose();
  }
});

test("vote_registered が未知の participant_id を受け取った場合、silent skip せずログに残す", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: false },
    ]);
    socket.handlers.message?.({
      data: JSON.stringify({ type: "vote_registered", participant_id: "unknown-id" }),
    });

    assert.ok(
      client.logs.some((line) => line.includes("unknown-id")),
      "未知の participant_id での vote_registered がログに残っていない",
    );
    assert.deepEqual(
      client.childTextContents("participants"),
      ["Alice (not voted)"],
      "未知の participant_id なのに既存 participant の表示が変わっている",
    );
  } finally {
    client.dispose();
  }
});

test("vote_registered メッセージが妥当なJSONだが participant_id フィールド欠落だと、投票済み表示を更新しない（#527）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: false },
    ]);
    socket.handlers.message?.({
      data: JSON.stringify({ type: "vote_registered" }),
    });

    assert.ok(
      client.logs.some((line) => line.includes("vote_registered message missing expected fields")),
      "形状不正を示すログが残っていない",
    );
    assert.deepEqual(
      client.childTextContents("participants"),
      ["Alice (not voted)"],
      "participant_id フィールド欠落なのに投票済み表示が更新されている",
    );
  } finally {
    client.dispose();
  }
});

test("同じ vote_registered が連続配信されても2回目はログに積まれない（自己エコー対策 #526）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: false },
    ]);
    socket.handlers.message?.({
      data: JSON.stringify({ type: "vote_registered", participant_id: "p1" }),
    });
    socket.handlers.message?.({
      data: JSON.stringify({ type: "vote_registered", participant_id: "p1" }),
    });

    const registeredLogs = client.logs.filter((line) => line.includes("vote registered: p1"));
    assert.equal(registeredLogs.length, 1, "自己エコーによる vote_registered が二重にログされている");
  } finally {
    client.dispose();
  }
});

test("reveal 前は投票ボタンが有効なままで、自分の投票は変更できる", () => {
  const client = startClient(POKER_MODULE);
  try {
    joinAndConnect(client);

    client.click("card-1");
    client.click("card-5");

    const socket = client.latestSocket();
    const sentVotes = socket.sent.map((raw) => JSON.parse(raw)).filter((m) => m.type === "vote");
    assert.deepEqual(
      sentVotes.map((m) => m.value),
      ["1", "5"],
      "reveal 前の投票変更が送信されていない",
    );
  } finally {
    client.dispose();
  }
});

test("revealed メッセージが妥当なJSONだが votes フィールド欠落だと、phase・votes を更新せず部分適用状態にならない（#527）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: true },
    ]);
    socket.handlers.message?.({
      data: JSON.stringify({ type: "revealed" }),
    });

    assert.ok(
      client.logs.some((line) => line.includes("revealed message missing expected fields")),
      "形状不正を示すログが残っていない",
    );
    assert.deepEqual(
      client.childTextContents("votes"),
      [],
      "votes フィールド欠落なのに votes 要素に描画されている",
    );
  } finally {
    client.dispose();
  }
});

test("revealed で votes がログに残り、round_reset で phase が voting に戻る", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: true },
    ]);
    socket.handlers.message?.({
      data: JSON.stringify({
        type: "revealed",
        votes: [{ participant_id: "p1", display_name: "Alice", value: "5" }],
      }),
    });

    assert.ok(
      client.logs.some((line) => line.includes("revealed: 1 vote(s)")),
      "reveal ログが残っていない",
    );
    assert.deepEqual(
      client.childTextContents("votes"),
      ["Alice: 5"],
      "revealed 後に votes 要素へ投票値が描画されていない",
    );

    socket.handlers.message?.({ data: JSON.stringify({ type: "round_reset" }) });
    assert.ok(
      client.logs.some((line) => line.includes("round reset")),
      "リセットログが残っていない",
    );
    assert.deepEqual(
      client.childTextContents("votes"),
      [],
      "round_reset 後も votes 要素に投票値が残っている",
    );
  } finally {
    client.dispose();
  }
});

test("同じ revealed / round_reset が連続配信されても2回目はログに積まれない（自己エコー対策 #526）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: true },
    ]);
    const revealedMessage = JSON.stringify({
      type: "revealed",
      votes: [{ participant_id: "p1", display_name: "Alice", value: "5" }],
    });
    socket.handlers.message?.({ data: revealedMessage });
    socket.handlers.message?.({ data: revealedMessage });

    const revealedLogs = client.logs.filter((line) => line.includes("revealed:"));
    assert.equal(revealedLogs.length, 1, "自己エコーによる revealed が二重にログされている");

    socket.handlers.message?.({ data: JSON.stringify({ type: "round_reset" }) });
    socket.handlers.message?.({ data: JSON.stringify({ type: "round_reset" }) });

    const resetLogs = client.logs.filter((line) => line.includes("round reset"));
    assert.equal(resetLogs.length, 1, "自己エコーによる round_reset が二重にログされている");
  } finally {
    client.dispose();
  }
});

test("他参加者の round_reset の後に自分の reveal の応答と自己エコーが届くと、公開状態で終わる（#908）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: true },
    ]);
    client.click("reveal");
    const revealedMessage = JSON.stringify({
      type: "revealed",
      votes: [{ participant_id: "p1", display_name: "Alice", value: null }],
    });
    socket.handlers.message?.({ data: JSON.stringify({ type: "round_reset" }) });
    socket.handlers.message?.({ data: revealedMessage });
    socket.handlers.message?.({ data: revealedMessage });

    assert.deepEqual(client.childTextContents("votes"), ["Alice: (no vote)"]);
    assert.equal(client.isDisabled("card-5"), true, "公開状態なのにカードが押せる");
  } finally {
    client.dispose();
  }
});

// 公開済みの未投票ラウンドで Reveal を押した直後に reset されると、旧ラウンドと
// 新ラウンドの公開結果が同じ内容になる。round_id で区別する（#910）。
for (const [name, reset] of [
  ["他参加者の reset", (client, socket) => {
    socket.handlers.message?.({ data: JSON.stringify({ type: "round_reset", round_id: 2 }) });
  }],
  ["自分の reset", (client, socket) => {
    client.click("reset");
    const sent = JSON.parse(socket.sent.at(-1));
    socket.handlers.message?.({ data: JSON.stringify({
      type: "vote_reply",
      request_id: sent.request_id,
      result: { type: "round_reset", round_id: 2 },
    }) });
    socket.handlers.message?.({ data: JSON.stringify({ type: "round_reset", round_id: 2 }) });
  }],
]) {
  test(`未投票の公開結果が${name}の前後で同じでも、新ラウンドだけを表示する（#910）`, () => {
    const client = startClient(POKER_MODULE);
    try {
      const socket = joinAndConnect(client, [
        { participant_id: "p1", display_name: "Alice", has_voted: false },
      ]);
      const receive = (message) =>
        socket.handlers.message?.({ data: JSON.stringify(message) });
      const votes = [{ participant_id: "p1", display_name: "Alice", value: null }];
      receive({ type: "revealed", round_id: 1, votes });
      client.click("reveal");
      reset(client, socket);

      receive({ type: "revealed", round_id: 2, votes });
      receive({ type: "revealed", round_id: 2, votes });
      assert.deepEqual(client.childTextContents("votes"), ["Alice: (no vote)"]);
      assert.equal(client.isDisabled("card-5"), true, "公開状態なのにカードが押せる");

      // 旧ラウンドの遅延通知は、内容が違っても最新の結果を上書きしない。
      receive({ type: "revealed", round_id: 1, votes: [{ ...votes[0], value: "5" }] });
      assert.deepEqual(client.childTextContents("votes"), ["Alice: (no vote)"]);
    } finally {
      client.dispose();
    }
  });
}

test("旧番号と適用済み番号の round_reset は公開結果を消さず、新しい番号は消す（#957）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: true },
    ]);
    const receive = (message) =>
      socket.handlers.message?.({ data: JSON.stringify(message) });
    receive({
      type: "revealed",
      round_id: 3,
      votes: [{ participant_id: "p1", display_name: "Alice", value: "5" }],
    });

    receive({ type: "round_reset", round_id: 2 });
    assert.deepEqual(client.childTextContents("votes"), ["Alice: 5"]);
    receive({ type: "round_reset", round_id: 3 });
    assert.deepEqual(client.childTextContents("votes"), ["Alice: 5"]);
    receive({ type: "round_reset", round_id: 4 });
    assert.deepEqual(client.childTextContents("votes"), []);
  } finally {
    client.dispose();
  }
});

test("一斉通知の round_reset の round_id が数値でなければ公開結果を残す（#973）", () => {
  for (const roundId of ["2", null]) {
    const label = JSON.stringify(roundId);
    const client = startClient(POKER_MODULE);
    try {
      const socket = joinAndConnect(client, [
        { participant_id: "p1", display_name: "Alice", has_voted: true },
      ]);
      const receive = (message) =>
        socket.handlers.message?.({ data: JSON.stringify(message) });
      receive({
        type: "revealed",
        round_id: 3,
        votes: [{ participant_id: "p1", display_name: "Alice", value: "5" }],
      });

      receive({ type: "round_reset", round_id: roundId });
      assert.deepEqual(client.childTextContents("votes"), ["Alice: 5"], label);
      assert.equal(client.isDisabled("card-8"), true, label);

      receive({ type: "round_reset", round_id: 4 });
      assert.deepEqual(client.childTextContents("votes"), [], label);
      assert.equal(client.isDisabled("card-8"), false, label);
    } finally {
      client.dispose();
    }
  }
});

test("state の round_id が数値でなければ参加成立せず、Join 期限を維持する（#985）", () => {
  for (const roundId of ["2", null]) {
    const label = JSON.stringify(roundId);
    const client = startClient(POKER_MODULE);
    try {
      client.submitJoin();
      const socket = client.latestSocket();
      socket.handlers.open?.();
      const before = client.timerDelays();
      socket.handlers.message?.({ data: JSON.stringify({
        type: "state",
        round_id: roundId,
        phase: "voting",
        participants: [{ participant_id: "p1", display_name: "Alice", has_voted: true }],
        votes: [],
      }) });

      assert.notEqual(client.connectionState(), "connected", label);
      assert.deepEqual(client.timerDelays(), before, label);
      assert.deepEqual(client.childTextContents("participants"), [], label);
      assert.ok(client.logs.some((line) => line.includes("state message missing expected fields")), label);
    } finally {
      client.dispose();
    }
  }
});

test("revealed の round_id が数値でなければ表示とラウンドを変えない（#985）", () => {
  for (const roundId of ["1", "3", null]) {
    const label = JSON.stringify(roundId);
    const client = startClient(POKER_MODULE);
    try {
      client.submitJoin();
      const socket = client.latestSocket();
      socket.handlers.open?.();
      const receive = (message) =>
        socket.handlers.message?.({ data: JSON.stringify(message) });
      receive({
        type: "state",
        round_id: 2,
        phase: "voting",
        participants: [{ participant_id: "p1", display_name: "Alice", has_voted: true }],
        votes: [],
      });
      const votes = [{ participant_id: "p1", display_name: "Alice", value: "8" }];

      receive({ type: "revealed", round_id: roundId, votes });
      assert.deepEqual(client.childTextContents("votes"), [], label);
      assert.equal(client.isDisabled("card-8"), false, label);
      assert.ok(client.logs.some((line) => line.includes("revealed message has invalid round_id")), label);

      // ラウンドが 2 のままなので、番号 2 の公開通知は受理される。
      receive({ type: "revealed", round_id: 2, votes });
      assert.deepEqual(client.childTextContents("votes"), ["Alice: 8"], label);
    } finally {
      client.dispose();
    }
  }
});

// JSON で表せる「数値だが正の安全な整数でない」番号。
const NON_POSITIVE_INTEGER_ROUND_IDS = [4.5, 0, -1, Number.MAX_SAFE_INTEGER + 1];

test("state の round_id が正の整数でなければ参加成立せず、次の正しい state で参加できる（#989）", () => {
  for (const roundId of NON_POSITIVE_INTEGER_ROUND_IDS) {
    const client = startClient(POKER_MODULE);
    try {
      client.submitJoin();
      const socket = client.latestSocket();
      socket.handlers.open?.();
      const state = {
        type: "state",
        round_id: roundId,
        phase: "voting",
        participants: [{ participant_id: "p1", display_name: "Alice", has_voted: false }],
        votes: [],
      };
      socket.handlers.message?.({ data: JSON.stringify(state) });
      assert.notEqual(client.connectionState(), "connected", `${roundId}`);
      assert.deepEqual(client.childTextContents("participants"), [], `${roundId}`);

      socket.handlers.message?.({ data: JSON.stringify({ ...state, round_id: 1 }) });
      assert.equal(client.connectionState(), "connected", `${roundId}`);
    } finally {
      client.dispose();
    }
  }
});

test("revealed・round_reset の round_id が正の整数でなければ状態を変えず、次の正しい通知を適用する（#989）", () => {
  for (const roundId of NON_POSITIVE_INTEGER_ROUND_IDS) {
    const client = startClient(POKER_MODULE);
    try {
      const socket = joinAndConnect(client, [
        { participant_id: "p1", display_name: "Alice", has_voted: true },
      ]);
      const receive = (message) =>
        socket.handlers.message?.({ data: JSON.stringify(message) });
      const votes = (value) => [{ participant_id: "p1", display_name: "Alice", value }];
      receive({ type: "revealed", round_id: 3, votes: votes("5") });

      receive({ type: "revealed", round_id: roundId, votes: votes("8") });
      receive({ type: "round_reset", round_id: roundId });
      assert.deepEqual(client.childTextContents("votes"), ["Alice: 5"], `${roundId}`);
      assert.equal(client.isDisabled("card-8"), true, `${roundId}`);

      receive({ type: "round_reset", round_id: 4 });
      assert.deepEqual(client.childTextContents("votes"), [], `${roundId}`);
      receive({ type: "revealed", round_id: 4, votes: votes("8") });
      assert.deepEqual(client.childTextContents("votes"), ["Alice: 8"], `${roundId}`);
    } finally {
      client.dispose();
    }
  }
});

test("reset の直接応答の round_id が正の整数でなければ状態と保留を残し、正しい応答を適用する（#989）", () => {
  for (const roundId of NON_POSITIVE_INTEGER_ROUND_IDS) {
    const client = startClient(POKER_MODULE);
    try {
      const socket = joinAndConnect(client, [
        { participant_id: "p1", display_name: "Alice", has_voted: true },
      ]);
      socket.handlers.message?.({ data: JSON.stringify({
        type: "revealed",
        round_id: 3,
        votes: [{ participant_id: "p1", display_name: "Alice", value: "5" }],
      }) });
      client.click("reset");
      const sent = JSON.parse(socket.sent[socket.sent.length - 1]);

      replyToLast(socket, { type: "round_reset", round_id: roundId }, sent);
      assert.deepEqual(client.childTextContents("votes"), ["Alice: 5"], `${roundId}`);
      assert.equal(client.isDisabled("card-8"), true, `${roundId}`);

      replyToLast(socket, { type: "round_reset", round_id: 4 }, sent);
      assert.deepEqual(client.childTextContents("votes"), [], `${roundId}`);
      assert.equal(client.isDisabled("card-8"), false, `${roundId}`);
    } finally {
      client.dispose();
    }
  }
});

test("reset の直接応答は旧番号と適用済み番号で公開結果を消さず、新しい番号は消す（#966）", () => {
  for (const roundId of [2, 3, 4]) {
    const client = startClient(POKER_MODULE);
    try {
      const socket = joinAndConnect(client, [
        { participant_id: "p1", display_name: "Alice", has_voted: true },
      ]);
      const receive = (message) =>
        socket.handlers.message?.({ data: JSON.stringify(message) });
      receive({
        type: "revealed",
        round_id: 3,
        votes: [{ participant_id: "p1", display_name: "Alice", value: "5" }],
      });
      client.click("reset");
      replyToLast(socket, { type: "round_reset", round_id: roundId });

      const isNew = roundId > 3;
      assert.deepEqual(client.childTextContents("votes"), isNew ? [] : ["Alice: 5"], `round_id ${roundId}`);
      assert.equal(client.isDisabled("card-8"), !isNew, `round_id ${roundId}`);
    } finally {
      client.dispose();
    }
  }
});

test("reset の直接応答の round_id が数値でなければ公開結果と保留を残す（#970）", () => {
  // resets = 9 は最初の reset が追跡上限から外れた場合（evictedResets 側）。
  for (const resets of [1, 9]) {
    for (const roundId of ["1", null]) {
      const label = `${JSON.stringify(roundId)}, ${resets} sent`;
      const client = startClient(POKER_MODULE);
      try {
        const socket = joinAndConnect(client, [
          { participant_id: "p1", display_name: "Alice", has_voted: true },
        ]);
        socket.handlers.message?.({ data: JSON.stringify({
          type: "revealed",
          round_id: 2,
          votes: [{ participant_id: "p1", display_name: "Alice", value: "5" }],
        }) });
        for (let i = 0; i < resets; i++) client.click("reset");
        const sent = socket.sent.map((m) => JSON.parse(m)).find((m) => m.type === "reset");
        const logged = () => client.logs.filter((line) => line.includes("error [room_busy]: timeout")).length;
        const busy = { type: "error", code: "room_busy", message: "timeout" };

        replyToLast(socket, { type: "round_reset", round_id: roundId }, sent);
        assert.deepEqual(client.childTextContents("votes"), ["Alice: 5"], label);
        assert.equal(client.isDisabled("card-8"), true, label);

        replyToLast(socket, busy, sent);
        replyToLast(socket, busy, sent);
        assert.equal(logged(), 1, label);
      } finally {
        client.dispose();
      }
    }
  }
});

test("番号付きでも自分の reset の自己エコーと次の他者の reset を区別する（#957）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: false },
    ]);
    const receive = (message) =>
      socket.handlers.message?.({ data: JSON.stringify(message) });
    client.click("reset");
    replyToLast(socket, { type: "round_reset", round_id: 2 });
    client.click("card-8");
    const vote = JSON.parse(socket.sent.at(-1));
    receive({ type: "round_reset", round_id: 2 });
    assert.equal(client.getAttribute("card-8", "aria-pressed"), "true");
    replyToLast(socket, { type: "vote_registered", participant_id: "p1" }, vote);

    receive({
      type: "revealed",
      round_id: 2,
      votes: [{ participant_id: "p1", display_name: "Alice", value: "8" }],
    });
    receive({ type: "round_reset", round_id: 3 });
    assert.deepEqual(client.childTextContents("votes"), []);
    assert.equal(client.getAttribute("card-8", "aria-pressed"), "false");
  } finally {
    client.dispose();
  }
});

test("round_id 付きの異なる公開結果は内容比較の履歴に蓄積されず、最新結果は反映される（#945）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: true },
    ]);
    const receive = (message) =>
      socket.handlers.message?.({ data: JSON.stringify(message) });
    const votes = (value) => [{ participant_id: "p1", display_name: "Alice", value }];
    // 到着数が期待数に届かないよう複数回送り、reset 時に旧エコーの除外が働くようにする。
    client.click("reveal");
    client.click("reveal");
    client.click("reveal");
    receive({ type: "revealed", round_id: 1, votes: votes("3") });
    assert.deepEqual(client.childTextContents("votes"), ["Alice: 3"]);
    receive({ type: "revealed", round_id: 1, votes: votes("5") });
    assert.deepEqual(client.childTextContents("votes"), ["Alice: 5"]);
    receive({ type: "round_reset", round_id: 2 });

    // 履歴は外から読めないので、番号なし通知の除外対象で観測する。
    // reset 時点の結果（5）は除外され、それより前の結果（3）は残っていない。
    receive({ type: "revealed", votes: votes("5") });
    assert.deepEqual(client.childTextContents("votes"), []);
    receive({ type: "revealed", votes: votes("3") });
    assert.deepEqual(client.childTextContents("votes"), ["Alice: 3"]);
  } finally {
    client.dispose();
  }
});

test("重複 round_reset の間に送った投票は、成功応答までカード選択が維持される（#677）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: false },
    ]);
    client.click("reset");
    replyToLast(socket, { type: "round_reset" });
    client.click("card-8");
    const sent = JSON.parse(socket.sent[socket.sent.length - 1]);
    socket.handlers.message?.({ data: JSON.stringify({ type: "round_reset" }) });
    replyToLast(socket, { type: "vote_registered", participant_id: "p1" }, sent);
    socket.handlers.message?.({
      data: JSON.stringify({ type: "vote_registered", participant_id: "p1" }),
    });

    assert.equal(client.getAttribute("card-8", "aria-pressed"), "true");
    assert.deepEqual(client.childTextContents("participants"), ["Alice (voted)"]);
  } finally {
    client.dispose();
  }
});

test("reset 送信後・直接応答前に送った投票は、reset 成功応答で消えず選択が維持される（#683）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: false },
    ]);
    client.click("reset");
    const resetSent = JSON.parse(socket.sent[socket.sent.length - 1]);
    client.click("card-8");
    const voteSent = JSON.parse(socket.sent[socket.sent.length - 1]);
    replyToLast(socket, { type: "round_reset" }, resetSent);
    socket.handlers.message?.({ data: JSON.stringify({ type: "round_reset" }) });
    assert.equal(client.getAttribute("card-8", "aria-pressed"), "true");
    replyToLast(socket, { type: "vote_registered", participant_id: "p1" }, voteSent);
    socket.handlers.message?.({
      data: JSON.stringify({ type: "vote_registered", participant_id: "p1" }),
    });
    assert.equal(client.getAttribute("card-8", "aria-pressed"), "true");
    assert.deepEqual(client.childTextContents("participants"), ["Alice (voted)"]);

    socket.handlers.message?.({
      data: JSON.stringify({
        type: "revealed",
        votes: [{ participant_id: "p1", display_name: "Alice", value: "8" }],
      }),
    });
    assert.equal(client.getAttribute("card-8", "aria-pressed"), "true");
    assert.deepEqual(client.childTextContents("votes"), ["Alice: 8"]);
  } finally {
    client.dispose();
  }
});

test("reset が rate_limited で拒否されても、後続の他参加者の round_reset は適用される（#679）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: false },
    ]);
    client.click("reset");
    replyToLast(socket, { type: "error", code: "rate_limited", message: "slow down" });
    socket.handlers.message?.({ data: JSON.stringify({ type: "round_reset" }) });
    client.click("card-8");
    const sent = JSON.parse(socket.sent[socket.sent.length - 1]);
    replyToLast(socket, { type: "vote_registered", participant_id: "p1" }, sent);
    socket.handlers.message?.({ data: JSON.stringify({ type: "round_reset" }) });

    assert.equal(client.getAttribute("card-8", "aria-pressed"), "false");
    assert.deepEqual(client.childTextContents("participants"), ["Alice (not voted)"]);
  } finally {
    client.dispose();
  }
});

test("reset を応答前に2回送っても、自己エコー4通が新ラウンドの未応答票を消さない（#681）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: false },
    ]);
    client.click("reset");
    const first = JSON.parse(socket.sent[socket.sent.length - 1]);
    client.click("reset");
    const second = JSON.parse(socket.sent[socket.sent.length - 1]);
    replyToLast(socket, { type: "round_reset" }, first);
    socket.handlers.message?.({ data: JSON.stringify({ type: "round_reset" }) });
    replyToLast(socket, { type: "round_reset" }, second);
    client.click("card-8");
    const vote = JSON.parse(socket.sent[socket.sent.length - 1]);
    socket.handlers.message?.({ data: JSON.stringify({ type: "round_reset" }) });
    replyToLast(socket, { type: "vote_registered", participant_id: "p1" }, vote);

    assert.equal(client.getAttribute("card-8", "aria-pressed"), "true");
    assert.deepEqual(client.childTextContents("participants"), ["Alice (voted)"]);
  } finally {
    client.dispose();
  }
});

test("reset の未応答が上限に達したら送信を止め、応答後に再び送れる（#685）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client);
    client.click("reset");
    const first = JSON.parse(socket.sent[socket.sent.length - 1]);
    replyToLast(socket, { type: "error", code: "rate_limited", message: "slow down" }, first);
    const before = socket.sent.length;
    for (let i = 0; i < 20; i++) client.click("reset");
    assert.equal(socket.sent.length - before, 8);
    const last = JSON.parse(socket.sent[socket.sent.length - 1]);
    replyToLast(socket, { type: "error", code: "rate_limited", message: "slow down" }, last);
    client.click("reset");
    assert.equal(socket.sent.length - before, 9);
  } finally {
    client.dispose();
  }
});

test("相関応答を受けていない旧サーバーでは reset の未応答が最古から捨てられ、送信は止まらない（#685）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client);
    const before = socket.sent.length;
    for (let i = 0; i < 20; i++) client.click("reset");
    assert.equal(socket.sent.length - before, 20);
  } finally {
    client.dispose();
  }
});

test("初回応答前に reset が上限を超えて捨てられても、その成功応答と自己エコーで後続票を消さない（#687）", () => {
  for (const resets of [8, 9]) {
    const client = startClient(POKER_MODULE);
    try {
      const socket = joinAndConnect(client, [
        { participant_id: "p1", display_name: "Alice", has_voted: false },
      ]);
      const sentResets = [];
      for (let i = 0; i < resets; i++) {
        client.click("reset");
        sentResets.push(JSON.parse(socket.sent[socket.sent.length - 1]));
      }
      client.click("card-8");
      const vote = JSON.parse(socket.sent[socket.sent.length - 1]);
      for (const sent of sentResets) {
        replyToLast(socket, { type: "round_reset" }, sent);
        socket.handlers.message?.({ data: JSON.stringify({ type: "round_reset" }) });
      }
      replyToLast(socket, { type: "vote_registered", participant_id: "p1" }, vote);
      socket.handlers.message?.({
        data: JSON.stringify({ type: "vote_registered", participant_id: "p1" }),
      });

      assert.equal(client.getAttribute("card-8", "aria-pressed"), "true", `resets=${resets}`);
      assert.deepEqual(client.childTextContents("participants"), ["Alice (voted)"]);
    } finally {
      client.dispose();
    }
  }
});

test("reset の拒否前に vote を送っても、受理済み投票は後続の他参加者のリセットで消える（#681）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: false },
    ]);
    client.click("reset");
    const reset = JSON.parse(socket.sent[socket.sent.length - 1]);
    client.click("card-5");
    const rejectedVote = JSON.parse(socket.sent[socket.sent.length - 1]);
    replyToLast(socket, { type: "error", code: "rate_limited", message: "slow down" }, reset);
    replyToLast(socket, { type: "error", code: "rate_limited", message: "slow down" }, rejectedVote);
    socket.handlers.message?.({ data: JSON.stringify({ type: "round_reset" }) });
    client.click("card-8");
    const vote = JSON.parse(socket.sent[socket.sent.length - 1]);
    replyToLast(socket, { type: "vote_registered", participant_id: "p1" }, vote);
    socket.handlers.message?.({ data: JSON.stringify({ type: "round_reset" }) });

    assert.equal(client.getAttribute("card-8", "aria-pressed"), "false");
    assert.deepEqual(client.childTextContents("participants"), ["Alice (not voted)"]);
  } finally {
    client.dispose();
  }
});

test("revealed で未投票者(value: null)は votes 要素に (no vote) として描画される", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: true },
      { participant_id: "p2", display_name: "Carol", has_voted: false },
    ]);
    socket.handlers.message?.({
      data: JSON.stringify({
        type: "revealed",
        votes: [
          { participant_id: "p1", display_name: "Alice", value: "5" },
          { participant_id: "p2", display_name: "Carol", value: null },
        ],
      }),
    });

    assert.deepEqual(
      client.childTextContents("votes"),
      ["Alice: 5", "Carol: (no vote)"],
      "未投票者の value: null が (no vote) として votes 要素に描画されていない",
    );
  } finally {
    client.dispose();
  }
});

test("同名の参加者は参加者一覧と公開結果で同じ番号付きラベルで区別される（#874）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: false },
      { participant_id: "p2", display_name: "Alice", has_voted: false },
      { participant_id: "p3", display_name: "Bob", has_voted: false },
    ]);
    assert.deepEqual(client.childTextContents("participants"), ["Alice (1) (not voted)", "Alice (2) (not voted)", "Bob (not voted)"]);

    socket.handlers.message?.({
      data: JSON.stringify({ type: "vote_registered", participant_id: "p2" }),
    });
    assert.deepEqual(client.childTextContents("participants"), ["Alice (1) (not voted)", "Alice (2) (voted)", "Bob (not voted)"]);

    socket.handlers.message?.({
      data: JSON.stringify({
        type: "revealed",
        votes: [
          { participant_id: "p1", display_name: "Alice", value: null },
          { participant_id: "p2", display_name: "Alice", value: "8" },
          { participant_id: "p3", display_name: "Bob", value: null },
        ],
      }),
    });
    assert.deepEqual(client.childTextContents("votes"), [
      "Alice (1): (no vote)",
      "Alice (2): 8",
      "Bob: (no vote)",
    ]);
  } finally {
    client.dispose();
  }
});

test("番号付きラベルと同じ表示名の参加者がいるときは、その番号を飛ばす（#902）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const people = [
      { participant_id: "p1", display_name: "Alice" },
      { participant_id: "p2", display_name: "Alice" },
      { participant_id: "p3", display_name: "Alice (1)" },
    ];
    const socket = joinAndConnect(
      client,
      people.map((p) => ({ ...p, has_voted: false })),
    );
    assert.deepEqual(client.childTextContents("participants"), [
      "Alice (2) (not voted)",
      "Alice (3) (not voted)",
      "Alice (1) (not voted)",
    ]);

    socket.handlers.message?.({
      data: JSON.stringify({
        type: "revealed",
        votes: people.map((p) => ({ ...p, value: "5" })),
      }),
    });
    assert.deepEqual(client.childTextContents("votes"), [
      "Alice (2): 5",
      "Alice (3): 5",
      "Alice (1): 5",
    ]);
  } finally {
    client.dispose();
  }
});

test("Revealed中にjoinしたclientは、state.votesから他参加者の確定済み投票値を受け取る（#407）", () => {
  const client = startClient(POKER_MODULE);
  try {
    joinAndConnect(
      client,
      [
        { participant_id: "p1", display_name: "Alice", has_voted: true },
        { participant_id: "p2", display_name: "Carol", has_voted: false },
      ],
      "revealed",
      [
        { participant_id: "p1", display_name: "Alice", value: "5" },
        { participant_id: "p2", display_name: "Carol", value: null },
      ],
    );

    assert.deepEqual(
      client.childTextContents("votes"),
      ["Alice: 5", "Carol: (no vote)"],
      "Revealed中にjoinした直後、state.votesの投票値がvotes要素に描画されていない",
    );
  } finally {
    client.dispose();
  }
});

test("Voting中にjoinしたclientのvotesは常に空(has_votedのみが真)", () => {
  const client = startClient(POKER_MODULE);
  try {
    joinAndConnect(
      client,
      [{ participant_id: "p1", display_name: "Alice", has_voted: true }],
      "voting",
      [],
    );

    assert.deepEqual(
      client.childTextContents("votes"),
      [],
      "Voting中のjoinでvotes要素に何か描画されている",
    );
  } finally {
    client.dispose();
  }
});

// docs/planning-poker.md のカード値に無い文字列。
const UNDEFINED_CARD_VALUES = ["999", "", "Coffee"];

test("state の票が定義外のカード値なら参加成立せず、次の正しい state が反映される（#994）", () => {
  for (const value of UNDEFINED_CARD_VALUES) {
    const label = JSON.stringify(value);
    for (const phase of ["voting", "revealed"]) {
      const client = startClient(POKER_MODULE);
      try {
        client.submitJoin();
        const socket = client.latestSocket();
        socket.handlers.open?.();
        const receive = (message) =>
          socket.handlers.message?.({ data: JSON.stringify(message) });
        const state = (voteValue) => ({
          type: "state",
          round_id: 1,
          phase,
          participants: [{ participant_id: "p1", display_name: "Alice", has_voted: true }],
          votes: [{ participant_id: "p1", display_name: "Alice", value: voteValue }],
        });

        receive(state(value));
        assert.notEqual(client.connectionState(), "connected", `${label} ${phase}`);
        assert.deepEqual(client.childTextContents("participants"), [], `${label} ${phase}`);
        assert.deepEqual(client.childTextContents("votes"), [], `${label} ${phase}`);

        receive(state("5"));
        assert.equal(client.connectionState(), "connected", `${label} ${phase}`);
        assert.deepEqual(
          client.childTextContents("votes"),
          phase === "revealed" ? ["Alice: 5"] : [],
          `${label} ${phase}`,
        );
      } finally {
        client.dispose();
      }
    }
  }
});

test("revealed の票が定義外のカード値ならラウンドを進めず、次の正しい通知が反映される（#994）", () => {
  for (const value of UNDEFINED_CARD_VALUES) {
    const label = JSON.stringify(value);
    const client = startClient(POKER_MODULE);
    try {
      const socket = joinAndConnect(client, [
        { participant_id: "p1", display_name: "Alice", has_voted: true },
      ]);
      const receive = (message) =>
        socket.handlers.message?.({ data: JSON.stringify(message) });
      const votes = (voteValue) => [{ participant_id: "p1", display_name: "Alice", value: voteValue }];

      receive({ type: "revealed", round_id: 2, votes: votes(value) });
      assert.deepEqual(client.childTextContents("votes"), [], label);
      assert.equal(client.isDisabled("card-5"), false, label);

      receive({ type: "revealed", round_id: 1, votes: votes("5") });
      assert.deepEqual(client.childTextContents("votes"), ["Alice: 5"], label);
    } finally {
      client.dispose();
    }
  }
});

test("voting の state に票が含まれていても、結果欄にもログにも値を出さない（#986）", () => {
  const participants = [{ participant_id: "p1", display_name: "Alice", has_voted: true }];
  for (const votes of [
    [{ participant_id: "p1", display_name: "Alice", value: "secret-8" }],
    [{ participant_id: "p1", display_name: "Alice", value: "secret-8" }, null],
    // 定義済みの値は state が受理され、票だけを無視する経路を通る。
    [{ participant_id: "p1", display_name: "Alice", value: "coffee" }],
  ]) {
    const client = startClient(POKER_MODULE);
    try {
      joinAndConnect(client, participants, "voting", votes);

      assert.deepEqual(client.childTextContents("votes"), []);
      assert.ok(client.logs.some((line) => line.includes("state message")));
      assert.ok(!client.logs.some((line) => line.includes("secret-8") || line.includes("coffee")));
    } finally {
      client.dispose();
    }
  }
});

test("拒否以外のサーバー error はログに残るが接続は維持される", () => {
  const client = startClient(POKER_MODULE);
  try {
    joinAndConnect(client);
    const socket = client.latestSocket();
    socket.handlers.message?.({
      data: JSON.stringify({ type: "error", code: "invalid_card", message: "bad card" }),
    });

    assert.ok(
      client.logs.some((line) => line.includes("error [invalid_card]: bad card")),
      "エラーログが残っていない",
    );
    assert.equal(client.connectionState(), "connected", "拒否以外の error で接続が切られている");
  } finally {
    client.dispose();
  }
});

test("未知の message.type はエラーにせずログに残す（#440: プロトコルドリフトの防衛線）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: false },
    ]);
    const logsBeforeUnknown = client.logs.length;

    assert.doesNotThrow(() => {
      socket.handlers.message?.({
        data: JSON.stringify({ type: "some_future_message_type", foo: "bar" }),
      });
    });

    assert.ok(
      client.logs.some((line) => line.includes("unrecognized message")),
      "未知メッセージのログが残っていない",
    );
    assert.equal(
      client.logs.length,
      logsBeforeUnknown + 1,
      "未知メッセージ以外のログが増えている（状態が変化した疑い）",
    );
    assert.deepEqual(
      client.childTextContents("participants"),
      ["Alice (not voted)"],
      "未知メッセージで既存の participants 描画が壊れている",
    );
  } finally {
    client.dispose();
  }
});

test("壊れた JSON の message イベントは例外を漏らさずログに残り、直前の participants 状態を保つ（#324）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: false },
    ]);
    const logsBeforeMalformed = client.logs.length;

    socket.handlers.message?.({ data: "not valid json" });

    assert.ok(
      client.logs.some((line) => line.includes("could not parse server message")),
      "パース失敗ログが残っていない",
    );
    assert.equal(
      client.logs.length,
      logsBeforeMalformed + 1,
      "パース失敗以外のログが増えている（状態が変化した疑い）",
    );

    // 直前の participants 状態が壊れていなければ、既存参加者の退出は
    // 通常どおり処理されるはず。
    socket.handlers.message?.({
      data: JSON.stringify({ type: "participant_left", participant_id: "p1" }),
    });
    assert.ok(
      client.logs.some((line) => line.includes("left: p1")),
      "壊れた JSON の後で participants 状態が失われている",
    );
  } finally {
    client.dispose();
  }
});

test("state メッセージが妥当なJSONだが participants フィールド欠落だと、connected にならず誤って「パース失敗」と表示されない（#478）", () => {
  const client = startClient(POKER_MODULE);
  try {
    client.submitJoin();
    const socket = client.latestSocket();
    socket.handlers.open?.();

    socket.handlers.message?.({
      data: JSON.stringify({ type: "state", phase: "voting" }),
    });

    assert.notEqual(
      client.connectionState(),
      "connected",
      "参加者情報が反映できないのに connected 扱いになっている",
    );
    assert.ok(
      client.logs.some((line) => line.includes("state message missing expected fields")),
      "形状不正を示すログが残っていない",
    );
    assert.ok(
      !client.logs.some((line) => line.includes("could not parse server message")),
      "JSON 自体は妥当なパースに成功しているのに「パース失敗」と誤ログされている",
    );
  } finally {
    client.dispose();
  }
});

test("state の participants/votes に不正な要素があると、connected にならず部分適用しない（#647）", () => {
  for (const body of [
    { type: "state", phase: "voting", participants: [null], votes: [] },
    { type: "state", phase: "voting", participants: [{ participant_id: "p1" }], votes: [] },
    {
      type: "state",
      phase: "revealed",
      participants: [],
      votes: [{ participant_id: "p1", display_name: "A", value: 5 }],
    },
  ]) {
    const client = startClient(POKER_MODULE);
    try {
      client.submitJoin();
      const socket = client.latestSocket();
      socket.handlers.open?.();
      socket.handlers.message?.({ data: JSON.stringify(body) });

      assert.notEqual(client.connectionState(), "connected");
      assert.ok(
        client.logs.some((line) => line.includes("state message missing expected fields")),
        "形状不正を示すログが残っていない",
      );
    } finally {
      client.dispose();
    }
  }
});

test("state の phase が voting/revealed 以外だと、connected にならず Join 期限を維持する（#746）", () => {
  for (const phase of ["unknown", "", 42, null]) {
    const client = startClient(POKER_MODULE);
    try {
      client.submitJoin();
      const socket = client.latestSocket();
      socket.handlers.open?.();
      const before = client.timerDelays();
      socket.handlers.message?.({
        data: JSON.stringify({
          type: "state",
          phase,
          participants: [{ participant_id: "p1", display_name: "Alice", has_voted: false }],
          votes: [],
        }),
      });

      assert.notEqual(client.connectionState(), "connected");
      assert.deepEqual(client.timerDelays(), before, "Join 期限タイマーが解除されている");
      assert.ok(
        client.logs.some((line) => line.includes("state message missing expected fields")),
        "形状不正を示すログが残っていない",
      );
    } finally {
      client.dispose();
    }
  }
});

test("state の votes が配列でないと、connected にならず Join 期限を維持する（#748）", () => {
  for (const votes of [null, {}, "broken"]) {
    const client = startClient(POKER_MODULE);
    try {
      client.submitJoin();
      const socket = client.latestSocket();
      socket.handlers.open?.();
      const before = client.timerDelays();
      socket.handlers.message?.({
        data: JSON.stringify({
          type: "state",
          phase: "revealed",
          participants: [{ participant_id: "p1", display_name: "Alice", has_voted: true }],
          votes,
        }),
      });

      assert.notEqual(client.connectionState(), "connected");
      assert.deepEqual(client.timerDelays(), before, "Join 期限タイマーが解除されている");
      assert.ok(
        client.logs.some((line) => line.includes("state message missing expected fields")),
        "形状不正を示すログが残っていない",
      );
    } finally {
      client.dispose();
    }
  }
});

test("revealed の votes に不正な要素があると、phase・カード状態・votes を更新しない（#647）", () => {
  const client = startClient(POKER_MODULE);
  try {
    client.submitJoin();
    const socket = client.latestSocket();
    socket.handlers.open?.();
    socket.handlers.message?.({
      data: JSON.stringify({ type: "state", phase: "voting", participants: [], votes: [] }),
    });
    socket.handlers.message?.({
      data: JSON.stringify({ type: "revealed", votes: [null] }),
    });

    assert.equal(client.isDisabled("card-5"), false, "カードが無効化されている");
    assert.deepEqual(client.childTextContents("votes"), []);
    assert.ok(
      client.logs.some((line) => line.includes("revealed message missing expected fields")),
    );
  } finally {
    client.dispose();
  }
});

// join 拒否コード（#314）: サーバーが接続を閉じずに error を返す場合でも
// UI を即座に未接続へ戻し、フォームを再送信可能にする必要がある。
for (const code of ["room_full", "invalid_room_id", "invalid_display_name", "room_unavailable"]) {
  test(`${code} エラーは接続状態を未接続にリセットする（#314）`, () => {
    const client = startClient(POKER_MODULE);
    try {
      client.submitJoin();
      const socket = client.latestSocket();
      socket.handlers.open?.();
      socket.handlers.message?.({
        data: JSON.stringify({ type: "error", code, message: "rejected" }),
      });

      assert.equal(client.connectionState(), "disconnected");
    } finally {
      client.dispose();
    }
  });
}

// room_busy（#570）は vote/reveal/reset タイムアウト由来で、サーバは接続を
// 閉じずに保持する。上の恒久拒否コードと違い、クライアントは close イベント
// を待たず即座に "未接続" 扱いにはしない（詳細な再接続の検証は
// poker-reconnect.test.mjs 側）。
test("room_busy エラーは即座に接続状態をリセットしない（close イベントを待つ）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client);
    socket.handlers.message?.({
      data: JSON.stringify({ type: "error", code: "room_busy", message: "busy" }),
    });

    assert.equal(
      client.connectionState(),
      "connected",
      "room_busy 直後に接続状態がリセットされている（close イベントを待たずに切断扱いしている）",
    );
  } finally {
    client.dispose();
  }
});

// already_joined はこの接続が既にroomへ参加済みであることを示すだけで
// join失敗ではないため、room_full等の join拒否コードとは異なり接続状態・
// UIを一切変更しない意図的な設計（#553 / buzzer側 server-messages.test.mjs
// と同型）。
test("already_joined エラーはログに残るが接続状態・participants描画を変えない", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: false },
    ]);

    socket.handlers.message?.({
      data: JSON.stringify({ type: "error", code: "already_joined", message: "already joined" }),
    });

    assert.equal(client.connectionState(), "connected");
    assert.deepEqual(
      client.childTextContents("participants"),
      ["Alice (not voted)"],
      "already_joined で既存の participants 描画が壊れている",
    );
  } finally {
    client.dispose();
  }
});

test("名前末尾が「✓」の未投票者と投票済みの参加者を一覧で区別でき、resetで両名とも未投票になる（#943）", () => {
  const client = startClient(POKER_MODULE);
  try {
    const socket = joinAndConnect(client, [
      { participant_id: "p1", display_name: "Alice", has_voted: true },
      { participant_id: "p2", display_name: "Alice ✓", has_voted: false },
    ]);
    assert.deepEqual(client.childTextContents("participants"), [
      "Alice (voted)",
      "Alice ✓ (not voted)",
    ]);

    socket.handlers.message?.({ data: JSON.stringify({ type: "round_reset" }) });

    assert.deepEqual(client.childTextContents("participants"), [
      "Alice (not voted)",
      "Alice ✓ (not voted)",
    ]);
  } finally {
    client.dispose();
  }
});
