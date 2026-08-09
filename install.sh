#!/bin/zsh
# install.sh — 装 wrapper 到 ~/.local/bin，装 ACP 适配器，打印 Zed 配置片段。
# 幂等，可反复跑。卸载见 README。

emulate -L zsh
set -euo pipefail

ACP_VERSION=${ACP_VERSION:-0.66.0}
BIN_DIR=${BIN_DIR:-$HOME/.local/bin}
ACP_DIR=${ACP_DIR:-$HOME/.local/share/mirasim-acp}
SRC=${0:A:h}

print -- "==> 装 wrapper 到 $BIN_DIR"
mkdir -p "$BIN_DIR"
for f in mirasim-relay-port claude-mira claude-acp-mira; do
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

print -- "==> 自检"
if port=$("$BIN_DIR/mirasim-relay-port" 2>/dev/null); then
  print -- "    找到反代端口：$port"
else
  print -- "    暂时没有反代端口。反代跟着 agent run 走 —— 在 Mirasim 里开个会话就有了。"
  print -- "    装完照样能用，跑的时候再发现。"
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
    "env": {}
  }
EOF
