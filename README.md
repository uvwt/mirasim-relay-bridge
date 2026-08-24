# mirasim-relay-bridge

把 [Mirasim](https://mirofish.ai) 内置的 Anthropic 反代接出来，让**独立的 `claude` CLI** 和
**Zed 的 ACP agent** 也能走同一条链路 —— 不复制凭证、不碰 token 刷新、不写死端口。

macOS only（依赖 `lsof` 的行为和 macOS 上的进程模型）。

> Mirasim 的反代**不是应用级常驻**的：每次 agent run 都会单独创建代理，run 结束就 `dispose()`。
> 直接使用端口发现脚本时仍需要一个正在运行的 agent 会话；安装[常驻转发器](#常驻转发器)后，
> 转发器会在没有真实会话时自动维持一个零模型调用的 anchor run，因此 Zed 等长驻客户端无需手动保活。


---

## 问题

Mirasim 是个 Electron 应用，它把 Claude Code 包在自己的反代后面：启动 agent 会话时，往子进程注入

```
ANTHROPIC_BASE_URL=http://127.0.0.1:<proxyPort>
ANTHROPIC_AUTH_TOKEN=mirasim-relay-managed-credential
```

这个本地端点会把请求转发到官方 relay，并在转发时换上你账号的真实托管凭证。

问题是**这套注入只对它自己拉起的进程生效**。你在终端里直接敲 `claude`、或者让 Zed 通过 ACP
拉起 Claude，走的都是原生登录态，跟 Mirasim 的额度和记录完全是两条线。

这个仓库把那条链路接出来。

---

## 排查思路

值得单独写出来的是过程，而不是结论 —— 结论就三个脚本。

### 1. 先看 env，确认本地端点存在

在 Mirasim 拉起的会话里 `env | grep -i anthropic`，能看到 `ANTHROPIC_BASE_URL` 指向
`127.0.0.1` 的某个高位端口，`ANTHROPIC_AUTH_TOKEN` 是个**占位符字符串**（不是真 key）。
占位符这一点很关键：说明鉴权不是由客户端负责的，本地端点会自己换凭证。

### 2. 确认本地端点不做鉴权

```bash
curl http://127.0.0.1:<port>/v1/messages \
  -H 'content-type: application/json' -H 'x-api-key: whatever' \
  -d '{"model":"...","max_tokens":8,"messages":[{"role":"user","content":"hi"}]}'
```

拿 `x-api-key: whatever` 就能拿到正常回复 —— 它**忽略传入的 token**，只认「请求来自本机」。
所以任何本机进程指过去就能用，这是整个方案成立的前提。

### 3. 找上游反代

`lsof` 定位监听方是应用主进程，再去 app bundle 里 grep 编译进去的常量：

```bash
lsof -nP -iTCP:<port>
grep -ohE 'https://[a-zA-Z0-9._-]+' /Applications/Mirasim.app/Contents/Resources/server.cjs \
  | sort -u | grep -i relay
```

得到 `https://mirasim-relay.mirofish.ai`，以及解析逻辑：环境变量 `RELAY_BASE_URL` / `RELAY_URL`
优先，否则用编译进去的常量（release 版写死，只有 dev build 能覆盖）。

完整链路：

```
claude / Zed ACP
      ↓  ANTHROPIC_BASE_URL
127.0.0.1:<proxyPort>          ← Mirasim 主进程，在这里换上真实托管凭证
      ↓
https://mirasim-relay.mirofish.ai
      ↓
上游模型服务
```

### 4. 试过但放弃的路：直连 relay

拿配置文件里的托管 token 直接打 relay，`401 invalid user token`。

一开始我以为是 token 过期（它确实有 `exp`，靠 refreshToken 续期）。但等应用刷新出一个**还有
47 分钟才过期**的新 token 再试，依然 401 —— 所以过期不是原因。回去翻 bundle 才看到真正的门槛：

```bash
grep -ohE "'x-mirasim-[a-z0-9-]+'" server.cjs | sort -u
# x-mirasim-device  x-mirasim-nonce  x-mirasim-sig  x-mirasim-ts  x-mirasim-token …
```

relay 要的是**签名请求** —— 时间戳 + nonce + 设备标识 + HMAC 签名。光有 bearer token 没用。
要直连就得把它的签名协议重新实现一遍，既脆弱又没必要。

顺带一个结论：**不要去调登录后端的 `/auth/refresh`**。服务端一旦轮换 refreshToken，应用自己存的
那份就作废了，代价是被强制重新登录。为了省一个进程依赖去换「可能把你踢下线」的风险，不划算。

所以最终方案仍然是走本地端点，签名和凭证刷新都继续交给应用。直接模式需要 Mirasim 有活着的会话；
常驻模式则让转发器启动一个不发模型请求的 anchor run，只用于维持 Mirasim 自己的代理生命周期。


---

## 三个设计决策

### 端口必须动态发现

`proxyPort` 是运行时分配的，而且**跟着 agent run 的生命周期走**：

```js
// server.cjs 里的形状（反混淆后）
finally { await proxy.dispose(); }
return { exitCode, sessionId, proxyPort: proxy.port, … }
```

同时开两个会话就有两个端口，会话结束端口就消失，应用重启全变。所以任何写死端口的配置（包括写进
`settings.json` 的 `env`）都会失效。

判别哪个端口是反代，用 `GET /v1/models`：反代返回 JSON 模型列表，应用自己的 web UI 端口返回
HTML，shell 端点返回 `401 bad shell token`。**零 token 开销**，比发一个真 prompt 去试要好。

（早期版本假设「应用启动时会建一个常驻代理，端口号最小的那个活得最久」—— 这是错的，压根没有
常驻代理。现在只是按端口号顺序取第一个能用的。）


### 不用 `pgrep`

第一版用 `pgrep -f Mirasim` 找主进程，结果只匹配到 helper 进程，主进程匹配不上（macOS 上
`pgrep -f` 读不到它的完整 argv）。改成从 `lsof` 的监听套接字反推，一步到位，顺便直接拿到端口。

### 不用 `npx -y` 拉 ACP 适配器

Zed 的 registry 条目是用 npx 按需拉 `@agentclientprotocol/claude-agent-acp`。包装脚本里照抄
这个做法会踩两个坑：npx 的缓存目录在受限环境下可能写不进去（`ENOENT`），以及每次启动都要付
一次包解析开销。改成 `npm install --prefix` 装到固定位置、直接 `exec node <bin>`。

还有一条硬约束：**ACP 的 stdout 是 JSON-RPC 通道**，包装脚本往 stdout 写任何一个字节都会把协议
弄坏。所有诊断输出必须走 stderr。

---

## 安装

```bash
git clone https://github.com/<you>/mirasim-relay-bridge
cd mirasim-relay-bridge
./install.sh
```

装桥接脚本到 `~/.local/bin`，装 ACP 适配器到 `~/.local/share/mirasim-acp`，然后打印 Zed 配置片段。
幂等，可反复跑。

| 脚本 | 作用 |
|---|---|
| `mirasim-relay-port` | 打印反代端口，找不到则退出 1。其余脚本都调它 |
| `mirasim-relay-anchor-child` | 零模型调用的占位子进程，让 Mirasim 的 agent run 保持存活 |
| `claude-mira` | 包 `claude` CLI：发现端口 → 注入 env → `exec claude "$@"` |
| `claude-acp-mira` | 包 ACP 适配器，给 Zed 用 |
| `mirasim-relay-forwarder` | 常驻转发器：固定端口对外，无代理时自动启动 anchor 并动态解析端口 |

## 常驻转发器

长驻客户端有个结构性问题：**端口只在启动时发现一次**。Zed 的 ACP server 一开就是几小时，
它绑定的那个 Mirasim 会话一结束，端口就没了，agent 随之报废。

转发器把这层解耦开：

```
Zed → 127.0.0.1:62999（固定，转发器）→ 127.0.0.1:<proxyPort>（每次请求现解析）→ relay
```

- 先复用当前可用的 Mirasim 代理；完全没有代理时，转发器通过 Mirasim 自己的 `claude` CLI 启动一个
  anchor run，并把 `MIRASIM_CLAUDE_BIN` 指向只会等待的 `mirasim-relay-anchor-child`。anchor 不发 prompt、
  不调用模型，只让 Mirasim 自己创建的代理保持在 run 生命周期内。
- 端口缓存起来复用；**上游连不上（`ECONNREFUSED`）就作废缓存、重新解析并按需重建 anchor**。
  于是 Mirasim 会话轮换、anchor 异常退出时客户端都不需要重启。
- anchor 使用独立进程组；转发器退出时一起清理，异常退出后会延迟重建，避免残留孤儿进程和紧密重启循环。
- 响应**原样流式透传**，SSE 不缓冲（实测首字节/总耗时的比例跟直连一致）。
- Mirasim 或 anchor 无法建立代理时返回 **503 + Anthropic 错误结构**，客户端能显示成正常报错而不是崩掉。
- 所有请求（包括 `GET /__mira/health`）都要求认证；兼容 `Authorization: Bearer <key>` 和 Anthropic 标准 `x-api-key: <key>`。安装器将随机 Key 保存为 `~/.config/mirasim/relay-api-key`（0600）。

装成 launchd LaunchAgent（`RunAtLoad` + `KeepAlive`，进程被杀会自动拉起）：

```bash
./install.sh --daemon
```

安装器会生成或复用 `~/.config/mirasim/relay-api-key`。客户端通过 `ANTHROPIC_AUTH_TOKEN` 携带同一 Key；因此固定端口也可以安全地放到 Cloudflare Tunnel 后面，但仍建议限制域名和访问来源。密钥文件不要提交到 Git。

管理：

```bash
launchctl kickstart -k gui/$UID/local.mirasim-relay-forwarder   # 重启
launchctl bootout gui/$UID/local.mirasim-relay-forwarder        # 停掉
curl -s http://127.0.0.1:62999/__mira/health \
  -H "Authorization: Bearer $(cat ~/.config/mirasim/relay-api-key)"
tail -f ~/Library/Logs/mirasim-relay-forwarder.log
```

一个实现上的坑：转发器 fork 解析器时必须**清掉 `MIRA_RELAY_PORT`**，否则解析器会把转发器
自己的端口报回来，转发成环。（它不会误判自己是 Mirasim 的代理 —— 解析器只看 `lsof` 里
COMMAND 匹配 `Mirasim` 的进程，转发器的 COMMAND 是 `node`。）


## 用法

### CLI

```bash
claude-mira                          # 交互式
claude-mira -p 'hello'               # 一次性
claude-mira --model claude-opus-5    # 参数原样透传
MIRA_RELAY_PORT=62873 claude-mira    # 手动指定端口，跳过发现
MIRA_WAIT_SECS=30 claude-mira        # 等最多 30s 让代理出现
```

想让交互式 shell 里的 `claude` 默认走反代，加到 `~/.zshrc`：

```zsh
[[ -z ${MIRASIM_INSTANCE_KEY:-} ]] && alias claude='claude-mira'
```

那个守卫是为了别在 Mirasim 自己拉起的会话里套第二层（那边 env 已经注入好了，再发现一次可能挑到
别的会话的端口）。逃生口是 `command claude`（或 `\claude`），走原生登录态。

`alias` 只作用于交互式 shell，所以脚本、IDE 插件、其他工具里的 `claude` 调用不受影响 —— 这是有意的。

### Zed

并进 `~/.config/zed/settings.json` 的 `agent_servers`，**重启 Zed**：

```json
"claude-mira": {
  "type": "custom",
  "command": "/Users/<you>/.local/bin/claude-acp-mira",
  "args": [],
  "env": { "MIRA_RELAY_PORT": "62999" }
}
```

`env` 里那个端口指向[常驻转发器](#常驻转发器)（固定不变），所以 Mirasim 会话轮换时不用重启
Zed 的 agent。没装转发器就去掉 `env` 那行，让它每次启动自己发现 —— 代价是会话一换就得重启 agent。

建议保留原来的 `claude-acp` registry 条目 —— 那是你的原生登录态逃生口，两个可以并存，在 agent
面板里自由切。

注意 Zed 的 `agent_servers.env` 只能写静态值，所以**不能**在那里直接写 `ANTHROPIC_BASE_URL`：
端口是动态的。包一层脚本正是为了这个。

### VSCode（Claude Code 插件）

这里**不需要新脚本** —— 有了转发器，静态 env 就够了。并进 VSCode 的 **User** settings，重启窗口：

```json
"claudeCode.environmentVariables": [
  { "name": "ANTHROPIC_BASE_URL",   "value": "http://127.0.0.1:62999" },
  { "name": "ANTHROPIC_AUTH_TOKEN", "value": "<复制 ~/.config/mirasim/relay-api-key 的内容>" }
]
```

跟 Zed 那节的结论正好相反，原因就是端口：Zed 要包脚本是因为它只能写静态值而端口是动态的；
这里指向的是[常驻转发器](#常驻转发器)的固定端口，所以静态值反而是对的。**没装转发器就别走这条路**，
写死的端口活不过一次会话轮换。

依据是插件的 `resolveClaudeBinary()`（2.1.241）：这个设置经 `Qh()` 盖在 `{...process.env}` 上，
再传给 spawn，所以插件自带的那个二进制会照单全收。两点要注意：设置的 `scope` 是 `machine`，
写进 workspace settings 不生效；env 只在 spawn 时读一次，改完要 reload window。

#### 没有转发器时：`claudeProcessWrapper`

插件另留了个口子可以动态发现端口，代价是每次 spawn 才解析一次（会话一换照样失效）：

```js
// resolveClaudeBinary() 反混淆后
if (e) return { pathToClaudeCodeExecutable: e, executableArgs: r ? [r] : [], env: t };
//              ^ 你的 wrapper                                  ^ 插件自带的 binary
```

配上 `Su()` 的分发（`executableArgs` 非空时 `command=wrapper, args=[...executableArgs, ...cliArgs]`），
实际调用形如 `wrapper <插件自带binary> <args…>`。所以 **`claude-mira` 不能直接填进去** ——
它无视 `$1`、`exec` 自己的 `~/.local/bin/claude`，结果是版本错配，而且那个 binary 路径会变成一个
prompt 参数。得另写一个只注入、不换 binary 的：

```zsh
port=$("${0:A:h}/mirasim-relay-port") || exit 1
export ANTHROPIC_BASE_URL="http://127.0.0.1:$port"
export ANTHROPIC_AUTH_TOKEN="mirasim-relay-managed-credential"
exec "$@"          # ← 关键：透传插件给的 binary 和参数
```

顺带一个副作用：一旦设了 `claudeProcessWrapper`，插件会把 `resolvePermissionModeInCli` 翻成
`false`，权限模式改由插件侧解析。

## 验证

```bash
python3 tools/acp-smoke.py
```

真跑一轮 ACP 握手（`initialize` → `session/new` → `session/prompt`），期望看到：

```
initialize: {"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,...}}
session/new: {..."sessionId":"..."}
session/prompt: {..."stopReason":"end_turn","usage":{...}}
AGENT TEXT: ACP RELAY OK
STDERR: claude-acp-mira: → http://127.0.0.1:61855
```

VSCode 那条不用等插件 UI —— 直接拿它自带的二进制按插件的方式注入 env 跑一轮就行：

```bash
env ANTHROPIC_BASE_URL=http://127.0.0.1:62999 \
    ANTHROPIC_AUTH_TOKEN="$(cat ~/.config/mirasim/relay-api-key)" \
    ~/.vscode/extensions/anthropic.claude-code-*/resources/native-binary/claude \
    -p 'reply with exactly: VSCODE RELAY OK'
```

跑之前可以检查常驻转发器状态：

```bash
curl -s http://127.0.0.1:62999/__mira/health \
  -H "Authorization: Bearer $(cat ~/.config/mirasim/relay-api-key)"
```

`upstreamPort` 应该是具体动态端口；没有真实 Mirasim 会话时，`anchorPid` 还会显示自动维持代理的 anchor 进程。

## 卸载

```bash
rm ~/.local/bin/{mirasim-relay-port,mirasim-relay-forwarder,mirasim-relay-anchor-child,claude-mira,claude-acp-mira}
rm -rf ~/.local/share/mirasim-acp
```

再删掉 `~/.zshrc` 里的 alias 和 Zed `settings.json` 里的 `claude-mira` 条目。

---

## 限制

- 直接使用 `mirasim-relay-port` / `claude-mira` 而**没有安装常驻转发器**时，仍需要 Mirasim 有一个正在运行的
  agent 会话；反代跟着 run 走，run 结束就 `dispose()`。`./install.sh --daemon` 会用零模型调用 anchor 自动补齐这层生命周期。
- **`MIRA_WAIT_SECS=<n>`** 可以让直接模式等待代理出现（轮询，默认 0 = 立刻失败）。常驻转发器内部会自行等待 anchor 建立代理。
- Mirasim App 的安装路径和 `server.cjs` 路径属于内部实现细节；常驻模式默认按标准 `/Applications/Mirasim.app` 路径启动，
  可通过 `MIRA_MIRASIM_BIN`、`MIRA_MIRASIM_SERVER`、`MIRA_ANCHOR_CHILD` 覆盖。
- 走这条链路的请求**计入你的 Mirasim 配额**，并会被 relay 按应用自身的记录设置记录下来。
- 适配器版本写在 `install.sh` 的 `ACP_VERSION` 里，跟 Zed registry 的版本不会自动同步。

## 卸载补充

装了转发器的话还要：

```bash
launchctl bootout gui/$UID/local.mirasim-relay-forwarder
rm ~/Library/LaunchAgents/local.mirasim-relay-forwarder.plist
```



## 免责

这是**互操作性**工具：用你自己的账号、自己的额度，把你已经装在自己机器上的应用的本地端点接给
同机的其他客户端用。没有绕过任何计费或鉴权 —— 凭证始终由应用持有和刷新，脚本从不读取、复制或
存储任何凭证。

依赖的是 Mirasim 的内部实现细节（端口分配方式、本地端点行为），版本更新可能随时打破。
跟 Mirofish 和 Zed Industries 均无关联。

## License

MIT
