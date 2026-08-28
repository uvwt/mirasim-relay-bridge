#!/bin/zsh
# install.sh — 装 wrapper 到 ~/.local/bin，装 ACP 适配器，打印 Zed 配置片段。
#
#   ./install.sh            只装脚本和适配器
#   ./install.sh --daemon   顺便把常驻转发器装成 launchd LaunchAgent（推荐给 Zed 用）
#
# 幂等，可反复跑。卸载见 README。

emulate -L zsh
set -euo pipefail

ACP_VERSION=${ACP_VERSION:-0.66.0}
BIN_DIR=${BIN_DIR:-$HOME/.local/bin}
ACP_DIR=${ACP_DIR:-$HOME/.local/share/mirasim-acp}
FORWARD_PORT=${MIRA_FORWARD_PORT:-62999}
API_KEY_FILE=${MIRA_API_KEY_FILE:-$HOME/.config/mirasim/relay-api-key}
LABEL=local.mirasim-relay-forwarder
PLIST=$HOME/Library/LaunchAgents/$LABEL.plist
LOG=$HOME/Library/Logs/mirasim-relay-forwarder.log
SRC=${0:A:h}

want_daemon=0
[[ ${1:-} == --daemon ]] && want_daemon=1

print -- "==> 装 wrapper 到 $BIN_DIR"
mkdir -p "$BIN_DIR"
for f in mirasim-relay-port mirasim-relay-forwarder mirasim-relay-anchor-child claude-mira claude-acp-mira; do
  install -m 0755 "$SRC/bin/$f" "$BIN_DIR/$f"
  print -- "    $f"
done

print -- "==> 装 ACP 适配器到 $ACP_DIR"
if command -v npm >/dev/null 2>&1; then
  mkdir -p "$ACP_DIR"
  npm install --prefix "$ACP_DIR" --no-audit --no-fund \
    "@agentclientprotocol/claude-agent-acp@${ACP_VERSION}"
else
  print -u2 -- "    跳过：没找到 npm。只用 CLI（claude-mira）的话不影响；Zed 集成需要它。"
fi

if (( want_daemon )); then
  print -- "==> 准备 Bearer API Key"
  mkdir -p "${API_KEY_FILE:h}"
  if [[ ! -s $API_KEY_FILE ]]; then
    umask 077
    openssl rand -hex 32 > "$API_KEY_FILE"
    print -- "    已生成：$API_KEY_FILE"
  else
    chmod 600 "$API_KEY_FILE"
    print -- "    复用现有：$API_KEY_FILE"
  fi
  api_key=$(<"$API_KEY_FILE")

  print -- "==> 装常驻转发器（launchd，端口 $FORWARD_PORT）"
  node_bin=$(command -v node || true)
  if [[ -z $node_bin ]]; then
    print -u2 -- "    跳过：没找到 node，转发器需要它。"
  else
    mkdir -p "${PLIST:h}" "${LOG:h}"
    sed -e "s|__NODE__|$node_bin|g" \
        -e "s|__SCRIPT__|$BIN_DIR/mirasim-relay-forwarder|g" \
        -e "s|__PORT__|$FORWARD_PORT|g" \
        -e "s|__API_KEY_FILE__|$API_KEY_FILE|g" \
        -e "s|__LOG__|$LOG|g" \
        "$SRC/launchd/$LABEL.plist.template" > "$PLIST"
    # 已装过就先卸掉，保证读到新 plist
    launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
    launchctl bootstrap "gui/$UID" "$PLIST"
    sleep 2
    if health=$(curl -sf --max-time 5 "http://127.0.0.1:$FORWARD_PORT/__mira/health"                  -H "Authorization: Bearer $api_key" 2>/dev/null); then
      print -- "    起来了：$health"
    else
      print -u2 -- "    还没响应，看日志：$LOG"
    fi
  fi
fi

print -- "==> 自检"
if port=$("$BIN_DIR/mirasim-relay-port" 2>/dev/null); then
  print -- "    找到反代端口：$port"
elif (( want_daemon )); then
  print -u2 -- "    常驻转发器暂未建立反代；检查日志：$LOG"
else
  print -- "    暂时没有反代端口。未启用常驻转发器时，需要先让 Mirasim 有一个正在运行的 agent 会话。"
  print -- "    长驻客户端建议重跑：./install.sh --daemon"
fi

case ":$PATH:" in
  *":$BIN_DIR:"*) ;;
  *) print -- "\n注意：$BIN_DIR 不在 PATH 里，加一行：\n  export PATH=\"$BIN_DIR:\$PATH\"" ;;
esac

cat <<EOF

装好了。

CLI：
  claude-mira -p 'hello'
  # 想让交互式 shell 里的 claude 默认走反代，加到 ~/.zshrc：
  #   [[ -z \${MIRASIM_INSTANCE_KEY:-} ]] && alias claude='claude-mira'
  # 逃生口：command claude ...

Zed：把这段并进 ~/.config/zed/settings.json 的 agent_servers，然后重启 Zed。
  "claude-mira": {
    "type": "custom",
    "command": "$BIN_DIR/claude-acp-mira",
    "args": [],
    "env": { "MIRA_RELAY_PORT": "$FORWARD_PORT" }
  }
EOF

if (( want_daemon )); then
  cat <<EOF
  ↑ env 里那个端口指向常驻转发器（固定），所以 Mirasim 会话轮换时不用重启 Zed 的 agent。

转发器管理：
  launchctl kickstart -k gui/$UID/$LABEL     # 重启
  launchctl bootout gui/$UID/$LABEL          # 停掉
  curl -s http://127.0.0.1:$FORWARD_PORT/__mira/health \
    -H "Authorization: Bearer \$(cat $API_KEY_FILE)"
  tail -f $LOG
EOF
else
  cat <<EOF
  ↑ 没装转发器的话去掉 env 那行，让它每次自己发现端口
    （代价：绑定的 Mirasim 会话一结束，Zed 的 agent 就断了，得重启 agent）
    想要固定端口就重跑：./install.sh --daemon
EOF
fi
