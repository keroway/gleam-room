// 早押しのワイヤープロトコル v2（#765）のテスト用メッセージ。
// 状態を変える通知はすべて room_instance_id と revision を持ち、クライアントは
// ちょうど次の revision だけを適用する。テストではこの規則に沿った値を組み立てる。
export const INSTANCE = "inst-1";

// 既定は「受付中の部屋の参加者」（#768）。BUZZ を押せる状態から始まるので、
// 並び順や再送を確かめるテストは段階を意識せずに書ける。
export function buzzerState({
  selfId = "p1",
  participants = [],
  buzzes = [],
  revision = 1,
  roundId = 1,
  instance = INSTANCE,
  protocolVersion = 2,
  phase = "open",
  selfRole = "player",
  answererId = null,
  excluded = [],
  results = [],
} = {}) {
  const state = {
    type: "state",
    protocol_version: protocolVersion,
    room_instance_id: instance,
    self_role: selfRole,
    round_id: roundId,
    revision,
    phase,
    participants,
    buzzes,
    answerer_id: answererId,
    excluded,
    results,
  };
  if (selfId !== null) state.self_id = selfId;
  return state;
}

export const participant = (id, displayName, { role = "player", connected = true } = {}) => ({
  participant_id: id,
  display_name: displayName,
  connected,
  role,
});

export const phaseChanged = (revision, phase, roundId = 1, instance = INSTANCE) => ({
  type: "phase_changed",
  room_instance_id: instance,
  revision,
  round_id: roundId,
  phase,
});

export const participantJoined = (revision, participant, instance = INSTANCE) => ({
  type: "participant_joined",
  room_instance_id: instance,
  revision,
  participant,
});

export const participantLeft = (revision, participantId, instance = INSTANCE) => ({
  type: "participant_left",
  room_instance_id: instance,
  revision,
  participant_id: participantId,
});

export const buzzAccepted = (
  revision,
  { participantId = "p1", displayName = "Alice", position = 1, roundId = 1 } = {},
  instance = INSTANCE,
) => ({
  type: "buzz_accepted",
  phase: "locked",
  room_instance_id: instance,
  revision,
  round_id: roundId,
  participant_id: participantId,
  display_name: displayName,
  position,
});

export const roundReset = (revision, roundId, instance = INSTANCE) => ({
  type: "round_reset",
  room_instance_id: instance,
  revision,
  round_id: roundId,
});

export const reply = (requestId, result) => ({
  type: "reply",
  request_id: requestId,
  result,
});

export const error = (code, message = code) => ({ type: "error", code, message });

/// クライアントが送った最後の buzz/reset/sync（JSON を解いたもの）。
export function lastSent(socket, type) {
  const sent = socket.sent.map((data) => JSON.parse(data)).filter((m) => m.type === type);
  return sent[sent.length - 1];
}

// --- #769: 正誤判定 ---

export const result = (roundId, participantId, displayName, judgment) => ({
  round_id: roundId,
  participant_id: participantId,
  display_name: displayName,
  judgment,
});

export const judged = (revision, { roundId = 1, participantId, displayName, judgment, phase }, instance = INSTANCE) => ({
  type: "judged",
  room_instance_id: instance,
  revision,
  round_id: roundId,
  participant_id: participantId,
  display_name: displayName,
  judgment,
  phase: phase ?? (judgment === "correct" ? "waiting" : "locked"),
});

export const answererChanged = (revision, answererId, phase, roundId = 1, instance = INSTANCE) => ({
  type: "answerer_changed",
  room_instance_id: instance,
  revision,
  round_id: roundId,
  answerer_id: answererId,
  phase,
});

export const reopened = (revision, roundId = 1, instance = INSTANCE) => ({
  type: "reopened",
  room_instance_id: instance,
  revision,
  round_id: roundId,
});

export const resultCorrected = (revision, roundId, participantId, judgment, instance = INSTANCE) => ({
  type: "result_corrected",
  room_instance_id: instance,
  revision,
  round_id: roundId,
  participant_id: participantId,
  judgment,
});
