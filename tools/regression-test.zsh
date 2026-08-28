#!/bin/zsh
set -euo pipefail

ROOT=${0:A:h:h}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() {
  print -u2 -- "FAIL: $*"
  exit 1
}

print -- "==> launchd template replacement"
grep -Fq 's|__API_KEY_FILE__|$API_KEY_FILE|g' "$ROOT/install.sh" \
  || fail "install.sh does not replace __API_KEY_FILE__"

rendered="$TMP/forwarder.plist"
sed -e 's|__NODE__|/opt/homebrew/bin/node|g' \
    -e 's|__SCRIPT__|/Users/test/.local/bin/mirasim-relay-forwarder|g' \
    -e 's|__PORT__|62999|g' \
    -e 's|__API_KEY_FILE__|/Users/test/.config/mirasim/relay-api-key|g' \
    -e 's|__LOG__|/Users/test/Library/Logs/mirasim-relay-forwarder.log|g' \
    "$ROOT/launchd/local.mirasim-relay-forwarder.plist.template" > "$rendered"

if grep -Eq '__[A-Z0-9_]+__' "$rendered"; then
  grep -En '__[A-Z0-9_]+__' "$rendered" >&2 || true
  fail "rendered plist still contains template placeholders"
fi

grep -Fq '<string>/Users/test/.config/mirasim/relay-api-key</string>' "$rendered" \
  || fail "API key file path was not rendered"
plutil -lint "$rendered" >/dev/null

print -- "==> claude PATH discovery"
mkdir -p "$TMP/wrapper" "$TMP/path-bin" "$TMP/home"
cp "$ROOT/bin/claude-mira" "$TMP/wrapper/claude-mira"
cat > "$TMP/wrapper/mirasim-relay-port" <<'EOF'
#!/bin/zsh
print -- 54321
EOF
cat > "$TMP/path-bin/claude" <<'EOF'
#!/bin/zsh
print -- "claude=$0"
print -- "base=$ANTHROPIC_BASE_URL"
print -- "token=$ANTHROPIC_AUTH_TOKEN"
print -- "arg=${1:-}"
EOF
chmod +x "$TMP/wrapper/claude-mira" "$TMP/wrapper/mirasim-relay-port" "$TMP/path-bin/claude"

output=$(HOME="$TMP/home" PATH="$TMP/path-bin:/usr/bin:/bin" \
  "$TMP/wrapper/claude-mira" probe 2>"$TMP/stderr")
[[ $output == *"claude=$TMP/path-bin/claude"* ]] || fail "claude-mira did not use claude from PATH"
[[ $output == *"base=http://127.0.0.1:54321"* ]] || fail "relay base URL was not forwarded"
[[ $output == *"arg=probe"* ]] || fail "arguments were not forwarded"

print -- "==> MIRA_CLAUDE_BIN override precedence"
cat > "$TMP/explicit-claude" <<'EOF'
#!/bin/zsh
print -- "explicit=$0"
EOF
chmod +x "$TMP/explicit-claude"
output=$(HOME="$TMP/home" PATH="$TMP/path-bin:/usr/bin:/bin" \
  MIRA_CLAUDE_BIN="$TMP/explicit-claude" "$TMP/wrapper/claude-mira" 2>"$TMP/stderr")
[[ $output == "explicit=$TMP/explicit-claude" ]] || fail "MIRA_CLAUDE_BIN did not take precedence"

print -- "OK: regression tests passed"
