#!/bin/zsh

emulate -L zsh
set -euo pipefail

ROOT=${0:A:h:h}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() {
  print -u2 -- "FAIL: $*"
  exit 1
}

assert_first_line() {
  local file=$1 expected=$2
  local actual
  actual=$(head -n 1 "$file")
  [[ $actual == $expected ]] || fail "期望 $file 首行为 '$expected'，实际为 '$actual'"
}

make_claude() {
  local claude_path=$1 label=$2
  mkdir -p "${claude_path:h}"
  cat > "$claude_path" <<EOF
#!/bin/zsh
print -r -- "$label" > "\$MIRA_TEST_LOG"
print -r -- "\$ANTHROPIC_BASE_URL" >> "\$MIRA_TEST_LOG"
print -r -- "\$*" >> "\$MIRA_TEST_LOG"
EOF
  chmod +x "$claude_path"
}

make_wrapper_fixture() {
  local dir=$1
  mkdir -p "$dir"
  cp "$ROOT/bin/claude-mira" "$dir/claude-mira"
  cat > "$dir/mirasim-relay-port" <<'EOF'
#!/bin/zsh
print -- 61234
EOF
  chmod +x "$dir/claude-mira" "$dir/mirasim-relay-port"
}

test_install_replaces_all_plist_tokens() {
  local home="$TMP/install-home"
  local fake_bin="$TMP/install-bin"
  local api_key_file="$home/.config/mirasim/relay-api-key"
  local plist="$home/Library/LaunchAgents/local.mirasim-relay-forwarder.plist"

  mkdir -p "$fake_bin" "${api_key_file:h}"
  print -- 'test-api-key' > "$api_key_file"

  for command_name in node launchctl sleep; do
    cat > "$fake_bin/$command_name" <<'EOF'
#!/bin/sh
exit 0
EOF
    chmod +x "$fake_bin/$command_name"
  done
  cat > "$fake_bin/curl" <<'EOF'
#!/bin/sh
printf '%s\n' '{"ok":true}'
EOF
  chmod +x "$fake_bin/curl"

  /usr/bin/env HOME="$home" \
    PATH="$fake_bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    BIN_DIR="$home/.local/bin" \
    ACP_DIR="$home/.local/share/mirasim-acp" \
    MIRA_API_KEY_FILE="$api_key_file" \
    zsh "$ROOT/install.sh" --daemon >/dev/null

  [[ -f $plist ]] || fail "install.sh 没有生成 plist"
  if grep -Eq '__[A-Z0-9_]+__' "$plist"; then
    fail "生成后的 plist 仍残留模板变量：$(grep -Eo '__[A-Z0-9_]+__' "$plist" | tr '\n' ' ')"
  fi
  grep -Fq "<string>$api_key_file</string>" "$plist" || fail "plist 没有写入 MIRA_API_KEY_FILE 的真实路径"
  /usr/bin/plutil -lint "$plist" >/dev/null || fail "生成后的 plist 不是合法 plist"
}

test_claude_explicit_override_wins() {
  local dir="$TMP/explicit-wrapper"
  local home="$TMP/explicit-home"
  local path_bin="$TMP/explicit-path"
  local explicit_bin="$TMP/explicit-bin/claude"
  local log="$TMP/explicit.log"

  make_wrapper_fixture "$dir"
  make_claude "$path_bin/claude" path
  make_claude "$explicit_bin" explicit

  /usr/bin/env HOME="$home" PATH="$path_bin:/usr/bin:/bin" MIRA_CLAUDE_BIN="$explicit_bin" MIRA_TEST_LOG="$log" \
    "$dir/claude-mira" --version >/dev/null 2>/dev/null

  assert_first_line "$log" explicit
}

test_claude_is_discovered_from_path() {
  local dir="$TMP/path-wrapper"
  local home="$TMP/path-home"
  local path_bin="$TMP/path-bin"
  local log="$TMP/path.log"

  make_wrapper_fixture "$dir"
  make_claude "$path_bin/claude" path

  /usr/bin/env -u MIRA_CLAUDE_BIN HOME="$home" PATH="$path_bin:/usr/bin:/bin" MIRA_TEST_LOG="$log" \
    "$dir/claude-mira" -p hello >/dev/null 2>/dev/null

  assert_first_line "$log" path
}

test_claude_falls_back_to_local_bin() {
  local dir="$TMP/fallback-wrapper"
  local home="$TMP/fallback-home"
  local log="$TMP/fallback.log"

  make_wrapper_fixture "$dir"
  make_claude "$home/.local/bin/claude" fallback

  /usr/bin/env -u MIRA_CLAUDE_BIN HOME="$home" PATH="/usr/bin:/bin" MIRA_TEST_LOG="$log" \
    "$dir/claude-mira" --help >/dev/null 2>/dev/null

  assert_first_line "$log" fallback
}

test_claude_path_self_reference_uses_fallback() {
  local dir="$TMP/recursive-wrapper"
  local home="$TMP/recursive-home"
  local path_bin="$TMP/recursive-path"
  local log="$TMP/recursive.log"

  make_wrapper_fixture "$dir"
  mkdir -p "$path_bin"
  ln -s "$dir/claude-mira" "$path_bin/claude"
  make_claude "$home/.local/bin/claude" fallback-after-self

  /usr/bin/env -u MIRA_CLAUDE_BIN HOME="$home" PATH="$path_bin:/usr/bin:/bin" MIRA_TEST_LOG="$log" \
    "$dir/claude-mira" --version >/dev/null 2>/dev/null

  assert_first_line "$log" fallback-after-self
}

test_claude_missing_reports_error() {
  local dir="$TMP/missing-wrapper"
  local home="$TMP/missing-home"
  local stderr_file="$TMP/missing.stderr"

  make_wrapper_fixture "$dir"
  mkdir -p "$home"

  if /usr/bin/env -u MIRA_CLAUDE_BIN HOME="$home" PATH="/usr/bin:/bin" "$dir/claude-mira" --version >/dev/null 2>"$stderr_file"; then
    fail "没有 Claude CLI 时 claude-mira 应该失败"
  fi
  grep -Fq "找不到 claude 可执行文件" "$stderr_file" || fail "缺失 Claude CLI 时没有给出明确错误"
}

print -- '1/6 install.sh plist 模板替换'
test_install_replaces_all_plist_tokens
print -- '2/6 MIRA_CLAUDE_BIN 显式覆盖优先'
test_claude_explicit_override_wins
print -- '3/6 PATH 自动发现 claude'
test_claude_is_discovered_from_path
print -- '4/6 fallback 到 ~/.local/bin/claude'
test_claude_falls_back_to_local_bin
print -- '5/6 PATH 指回 wrapper 时不会递归'
test_claude_path_self_reference_uses_fallback
print -- '6/6 Claude CLI 全部缺失时明确报错'
test_claude_missing_reports_error
print -- 'PASS: 6/6 回归测试通过'
