import envoy
import gleamroom

/// `BIND` の未設定・不正値・正常値を区別すること（#770）。
///
/// `PORT` と同じくプロセス全体で共有される状態なので、assert より前に
/// 片付ける（#88、`max_rooms_test.gleam` と同じ理由）。
fn read_bind_with(value: String) -> String {
  envoy.set("BIND", value)
  let bind = gleamroom.read_bind()
  envoy.unset("BIND")
  bind
}

pub fn read_bind_uses_loopback_when_unset_test() {
  envoy.unset("BIND")
  assert gleamroom.read_bind() == "localhost"
}

pub fn read_bind_accepts_all_ipv4_interfaces_test() {
  assert read_bind_with("0.0.0.0") == "0.0.0.0"
}

pub fn read_bind_accepts_an_ipv6_address_test() {
  assert read_bind_with("::") == "::"
}

pub fn read_bind_accepts_localhost_test() {
  assert read_bind_with("localhost") == "localhost"
}

/// 不正値をそのまま mist に渡すと起動時に panic する。警告して
/// ループバックへ倒す（公開しない側）。
pub fn read_bind_falls_back_on_an_invalid_value_test() {
  assert read_bind_with("example.com") == "localhost"
}

pub fn read_bind_falls_back_on_an_empty_value_test() {
  assert read_bind_with("") == "localhost"
}

pub fn read_bind_with_leaves_no_bind_behind_test() {
  let _ = read_bind_with("0.0.0.0")
  assert envoy.get("BIND") == Error(Nil)
}
