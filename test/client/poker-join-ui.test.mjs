// join が成立する前に "connected" UI へ遷移してしまう不整合の回帰テスト。
// web.gleam 側の join-ui.test.mjs（#62）と同じ検証を web_poker.gleam に対して行う。
import { test } from "node:test";
import assert from "node:assert/strict";
import { startClient } from "./harness.mjs";

const POKER_MODULE = { modulePath: "src/gleamroom/web_poker.gleam", functionName: "poker_html" };

test("open だけでは connected にならない", () => {
  const client = startClient(POKER_MODULE);
  try {
    client.submitJoin();
    client.latestSocket().handlers.open?.();

    assert.notEqual(client.connectionState(), "connected");
    // reveal/reset の初期 disabled は静的HTML由来（<button disabled>）で、
    // setConnected() を経由しないためこの harness では再現されない。ここで
    // 検証するのは open だけでは setConnected(true) が呼ばれない（join/room-id/
    // display-name が無効化されない）ことに限る。
    assert.equal(client.isDisabled("join"), false, "join未成立でjoinボタンが無効化されている");
    assert.equal(client.isDisabled("room-id"), false, "join未成立でroom-id入力欄が無効化されている");
    assert.equal(
      client.isDisabled("display-name"),
      false,
      "join未成立でdisplay-name入力欄が無効化されている",
    );
  } finally {
    client.dispose();
  }
});

test("join成立（state受信）で初めて connected になる", () => {
  const client = startClient(POKER_MODULE);
  try {
    client.submitJoin();
    const socket = client.latestSocket();
    socket.handlers.open?.();
    socket.handlers.message?.({
      data: JSON.stringify({ type: "state", phase: "voting", participants: [] }),
    });

    assert.equal(client.connectionState(), "connected");
    assert.equal(client.isDisabled("reveal"), false, "join成立後もrevealが無効化されたまま");
    assert.equal(client.isDisabled("reset"), false, "join成立後もresetが無効化されたまま");
    assert.equal(client.isDisabled("join"), true, "join成立後もjoinボタンが押せてしまう");
    assert.equal(client.isDisabled("room-id"), true, "join成立後もroom-id入力欄が編集できてしまう");
    assert.equal(
      client.isDisabled("display-name"),
      true,
      "join成立後もdisplay-name入力欄が編集できてしまう",
    );
  } finally {
    client.dispose();
  }
});

test("join成立後にソケットが切断されると再度 join できる状態に戻る", () => {
  const client = startClient(POKER_MODULE);
  try {
    client.submitJoin();
    const socket = client.latestSocket();
    socket.handlers.open?.();
    socket.handlers.message?.({
      data: JSON.stringify({ type: "state", phase: "voting", participants: [] }),
    });
    socket.handlers.close?.();

    assert.equal(client.connectionState(), "disconnected");
    assert.equal(client.isDisabled("reveal"), true, "切断後もrevealが押せてしまう");
    assert.equal(client.isDisabled("reset"), true, "切断後もresetが押せてしまう");
    assert.equal(client.isDisabled("join"), false, "切断後にjoinボタンが無効化されたまま");
    assert.equal(client.isDisabled("room-id"), false, "切断後にroom-id入力欄が無効化されたまま");
    assert.equal(
      client.isDisabled("display-name"),
      false,
      "切断後にdisplay-name入力欄が無効化されたまま",
    );
  } finally {
    client.dispose();
  }
});

for (const code of ["room_full", "invalid_display_name", "invalid_room_id", "room_unavailable"]) {
  test(`${code} エラーは connected に戻さず、再度 join できる状態にする`, () => {
    const client = startClient(POKER_MODULE);
    try {
      client.submitJoin();
      const socket = client.latestSocket();
      socket.handlers.open?.();
      socket.handlers.message?.({
        data: JSON.stringify({ type: "error", code, message: "nope" }),
      });

      assert.equal(client.connectionState(), "disconnected");
      assert.equal(client.pendingTimers(), 0, "拒否直後に自動再接続を予約してはいけない");
      assert.equal(client.isDisabled("reveal"), true, `${code}拒否後もrevealが押せてしまう`);
      assert.equal(client.isDisabled("reset"), true, `${code}拒否後もresetが押せてしまう`);
      assert.equal(
        client.isDisabled("join"),
        false,
        `${code}拒否後にjoinボタンが無効化されたまま`,
      );

      const before = client.sockets.length;
      client.submitJoin();
      assert.equal(client.sockets.length, before + 1, "再度joinできていない");
    } finally {
      client.dispose();
    }
  });
}

// 満員の拒否理由が参加フォームの状態欄に出る（#875）。
test("room_full 拒否では状態欄に満員と分かる文言が出て、再 join 成立で connected に戻る", () => {
  const client = startClient(POKER_MODULE);
  try {
    client.submitJoin();
    const socket = client.latestSocket();
    socket.handlers.open?.();
    socket.handlers.message?.({
      data: JSON.stringify({ type: "error", code: "room_full", message: "full" }),
    });

    assert.match(client.textOf("status"), /満員/);
    assert.equal(client.connectionState(), "disconnected");

    client.submitJoin();
    const retry = client.latestSocket();
    retry.handlers.open?.();
    retry.handlers.message?.({
      data: JSON.stringify({ type: "state", phase: "voting", participants: [], votes: [] }),
    });
    assert.equal(client.textOf("status"), "connected");
  } finally {
    client.dispose();
  }
});

// 満員以外の拒否理由も状態欄に出る（#901）。
for (const [code, reason] of [
  ["room_unavailable", /混み合っている/],
  ["invalid_display_name", /名前は/],
  ["invalid_room_id", /部屋コード/],
]) {
  test(`${code} 拒否では状態欄に参加できない理由が出る`, () => {
    const client = startClient(POKER_MODULE);
    try {
      client.submitJoin();
      const socket = client.latestSocket();
      socket.handlers.open?.();
      socket.handlers.message?.({
        data: JSON.stringify({ type: "error", code, message: "nope" }),
      });

      assert.match(client.textOf("status"), reason);
      assert.equal(client.connectionState(), "disconnected");
    } finally {
      client.dispose();
    }
  });
}

// 拒否後に再joinが成立した後、旧ソケットの遅延closeが現行接続を壊す問題の回帰テスト（#645）。
test("拒否→再join成立後に旧ソケットのcloseが遅延発火しても現行接続は維持される", () => {
  const client = startClient(POKER_MODULE);
  try {
    client.submitJoin();
    const oldSocket = client.latestSocket();
    oldSocket.handlers.open?.();
    oldSocket.handlers.message?.({
      data: JSON.stringify({ type: "error", code: "room_full", message: "nope" }),
    });

    client.submitJoin();
    const newSocket = client.latestSocket();
    newSocket.handlers.open?.();
    newSocket.handlers.message?.({
      data: JSON.stringify({ type: "state", phase: "voting", participants: [], votes: [] }),
    });
    assert.equal(client.connectionState(), "connected");
    const before = client.sockets.length;

    oldSocket.handlers.close?.();
    client.runTimers();

    assert.equal(client.connectionState(), "connected");
    assert.equal(newSocket.readyState, 1, "現行ソケットが閉じられている");
    assert.equal(client.sockets.length, before, "旧closeで追加接続が発生している");
  } finally {
    client.dispose();
  }
});

// 空白のみの入力で無音 no-op になる問題の回帰テスト（#123 / buzzer側 join-ui.test.mjs と同型）。
for (const [roomId, displayName] of [
  [" ", "N"],
  ["R", " "],
  ["", ""],
]) {
  test(`room ID/display name が空白のみだと接続を試みずログに理由を出す (roomId=${JSON.stringify(roomId)}, displayName=${JSON.stringify(displayName)})`, () => {
    const client = startClient(POKER_MODULE);
    try {
      client.submitJoin(roomId, displayName);

      assert.equal(client.sockets.length, 0, "空白のみの入力で接続を試みてはいけない");
      assert.ok(
        client.logs.some((line) => line.includes("入力してください")),
        "理由がログに出ていない",
      );
    } finally {
      client.dispose();
    }
  });
}

// maxlength="64" は UTF-16 コード単位でのみ制限するが、サーバの
// is_valid_field は UTF-8 バイト数(<=64)も要求する。マルチバイト文字は
// maxlength を満たしても超過しうるため、送信前にクライアント側でも検知する
// 回帰テスト（#549 / buzzer側 join-ui.test.mjs と同型）。
test("display nameがUTF-8で64バイトを超えると接続を試みずログに理由を出す", () => {
  const client = startClient(POKER_MODULE);
  try {
    // 23文字(maxlength=64は満たす) * UTF-8で1文字3バイト = 69バイト(>64)。
    const displayName = "あ".repeat(23);
    client.submitJoin("ROOM1", displayName);

    assert.equal(client.sockets.length, 0, "64バイト超過の入力で接続を試みてはいけない");
    assert.ok(
      client.logs.some((line) => line.includes("64バイト以内")),
      "バイト数超過の理由がログに出ていない",
    );
  } finally {
    client.dispose();
  }
});

test("display nameがUTF-8で64バイト以内なら通常どおり接続を試みる", () => {
  const client = startClient(POKER_MODULE);
  try {
    // 21文字 * 3バイト = 63バイト(<=64)。
    const displayName = "あ".repeat(21);
    client.submitJoin("ROOM1", displayName);

    assert.equal(client.sockets.length, 1, "64バイト以内の入力で接続を試みていない");
  } finally {
    client.dispose();
  }
});

// socket確立中(open〜state受信前)の二重submitが無音で握りつぶされる問題の
// 回帰テスト（#458 / buzzer側 join-ui.test.mjs と同型）。
test("socket確立中の二重submitはログを残して新規接続を開始しない", () => {
  const client = startClient(POKER_MODULE);
  try {
    client.submitJoin();
    client.latestSocket().handlers.open?.();

    const before = client.sockets.length;
    client.submitJoin();

    assert.equal(client.sockets.length, before, "socket確立中に再度接続を試みてはいけない");
    assert.ok(
      client.logs.some((line) => line.includes("already connecting or connected")),
      "二重submitの理由がログに出ていない",
    );
  } finally {
    client.dispose();
  }
});

test("not_joined のような join 以外のエラーは接続状態を変えない", () => {
  const client = startClient(POKER_MODULE);
  try {
    client.submitJoin();
    const socket = client.latestSocket();
    socket.handlers.open?.();
    socket.handlers.message?.({
      data: JSON.stringify({ type: "state", phase: "voting", participants: [] }),
    });
    socket.handlers.message?.({
      data: JSON.stringify({ type: "error", code: "not_joined", message: "nope" }),
    });

    assert.equal(client.connectionState(), "connected");
  } finally {
    client.dispose();
  }
});
