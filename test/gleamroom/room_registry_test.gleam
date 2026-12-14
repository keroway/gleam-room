import gleam/dict
import gleam/erlang/atom
import gleam/erlang/process
import gleam/otp/actor
import gleam/set
import gleamroom/room_registry

/// 空判定で room を外したとき、`stuck_rooms` の同じ key も外れること（#669）。
///
/// `subject_owner` が成功して `monitored` も消えると、後続の `RoomDown` は
/// 未登録分岐に入り stuck を回収できない。close 側で消さないと、登録部屋が
/// 0 件でも `/health` の `stuck` が恒久的に残る。
pub fn close_if_empty_prunes_the_stuck_record_test() {
  let subject: process.Subject(String) = process.new_subject()
  let core =
    room_registry.new(
      fn() { Ok(actor.Started(pid: process.self(), data: subject)) },
      10,
    )
  let #(looked_up, core) = room_registry.lookup(core, "R", "room")
  assert looked_up == Ok(subject)

  let #(_, core) = room_registry.begin_probes(core)
  let core = room_registry.record_probe(core, "R", subject, False)
  assert set.size(core.stuck_rooms) == 1

  let core = room_registry.close_if_empty(core, "R", subject, True, "room")
  let core =
    room_registry.room_down(core, process.self(), "room", room_registry.Stopped)

  assert dict.size(core.rooms) == 0
  assert set.size(core.stuck_rooms) == 0
}

/// `actor.stop` の exit は正常終了、それ以外はクラッシュに振り分ける（#918）。
/// shutdown は送信元が room か親かを呼び出し側が判定するので別扱い（#714）。
pub fn classify_exit_separates_normal_stop_from_crash_test() {
  let pid = process.self()
  let classify = fn(reason) {
    room_registry.classify_exit(process.ExitMessage(pid:, reason:))
  }
  let abnormal = fn(name) {
    process.Abnormal(atom.to_dynamic(atom.create(name)))
  }

  assert classify(process.Normal) == room_registry.RoomExitedNormally(pid)
  assert classify(process.Killed) == room_registry.RoomExited(pid)
  assert classify(abnormal("badarg")) == room_registry.RoomExited(pid)
  assert classify(abnormal("shutdown"))
    == room_registry.ParentShutdownRequested(pid)
}
