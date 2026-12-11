# claude-settings-sync

通过 WebDAV 在多台机器之间同步 Claude Code 的 `~/.claude/settings.json` 和用户级 MCP（`~/.claude.json` 的 `mcpServers`）。单个 bash 脚本，不需要安装。

## 用法

```bash
bash <(curl -fsSL -H 'Accept: application/vnd.github.raw' https://api.github.com/repos/wiskiiii/claude-settings-sync/contents/cc-sync.sh)
```

运行后从菜单选择：

```
  1  上传（本机 → WebDAV）
  2  下载（WebDAV → 本机）
  3  选择同步项
  4  WebDAV 设置
  q  退出
```

首次运行会先要求填写 WebDAV 目录 URL、用户名、密码（不回显），测试连接后保存到 `~/.claude/cc-sync.json`（权限 600）。之后运行不需要任何参数。

依赖：`bash`（3.2 及以上）、`curl`、`jq`、`diff`。macOS 15 及以上自带 jq；Linux 可能需要先安装 jq。

脚本通过 GitHub API 获取，每次运行都是最新版；未登录时每个 IP 每小时限 60 次。也可以用 raw 地址（不限次数，但 push 后有几分钟缓存）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/wiskiiii/claude-settings-sync/main/cc-sync.sh)
```

## 同步模型

云端是「库」，每台机器在本机记录每个条目是否参与同步，各机器可以不同。

- 条目划分：settings 按顶层键；`env` 按子键（如 `env.FOO`）；MCP 按名字。
- 勾选（同步）的条目：上传时用本机的值覆盖云端同名条目，下载时用云端的值覆盖本机。
- 未勾选的条目：上传时不碰云端，下载时保留本机。云端有其他机器上传的条目不会因此被删掉。
- 新条目（本机或云端第一次出现）在上传/下载时弹出选单，选择保存在本机，之后不再询问。菜单 3 可随时修改全部选择。
- 新条目默认值：settings 中 `effortLevel modelSettings enabledPlugins extraKnownMarketplaces hooks` 默认不勾，其余默认勾；MCP 云端已有的默认勾，仅本机有的默认不勾。
- 删除：一个同步项上次同步后两边都有，之后一边删除了，上传/下载时会询问是否在另一边也删除（默认不删）。

## 供应商与凭据（固定不同步）

供应商配置和凭据不进选单、不上传，下载时保留本机的值；云端已有的这类字段会在上传时清除。清单取自 CC Switch 切换供应商时写入 `settings.json` 的字段（`src-tauri/src/live/floor.rs`）：

- 顶层：`apiKeyHelper apiBaseUrl primaryModel smallFastModel apiKey model fallbackModel modelOverrides modelPicker advisorModel awsAuthRefresh awsCredentialExport gcpAuthRefresh`
- `env` 前缀：`ANTHROPIC_*`、`AWS_*`、`VERTEX_REGION_*`，以及 `CLAUDE_CODE_SKIP_*_AUTH`
- `env` 其他：`CLAUDE_CODE_USE_*`（Bedrock、Vertex 等协议选择）、`CLAUDE_CODE_SUBAGENT_MODEL(_FORCE)`、`CLOUD_ML_REGION`、`GOOGLE_APPLICATION_CREDENTIALS`、`CLAUDE_CODE_OAUTH_*`、`CLAUDE_CODE_API_KEY_HELPER_TTL_MS`，以及 CC Switch 按供应商设置的 `CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS`、`CLAUDE_CODE_DISABLE_ARTIFACT`、`ENABLE_TOOL_SEARCH`、`CLAUDE_CODE_DISABLE_THINKING`、`DISABLE_INTERLEAVED_THINKING`、`CLAUDE_CODE_ALWAYS_ENABLE_EFFORT`、`CLAUDE_CODE_EXTRA_BODY`、`CLAUDE_CODE_ENABLE_FINE_GRAINED_TOOL_STREAMING`、`CLAUDE_CODE_AUTO_MODE_SERVER`、`CLAUDE_CODE_MAX_CONTEXT_TOKENS`、`CLAUDE_CODE_AUTO_COMPACT_WINDOW`、`CLAUDE_CODE_MAX_OUTPUT_TOKENS`、`CLAUDE_CODE_DISABLE_1M_CONTEXT`、`CLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT`、`CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY`

清单写在脚本顶部的 `PROVIDER_TOP`、`PROVIDER_ENV_PREFIX`、`PROVIDER_ENV`。MCP 配置里的 token 不在此列，按 MCP 条目的选择同步。

## 选单

`↑↓`/`jk` 移动，空格切换，`a` 本组全选/全不选，回车保存，`q` 取消。不在终端里时改为输入编号。

## 上传 / 下载

- settings 和 MCP 分别显示 diff、分别确认。
- 下载时，会执行命令或加载代码的条目（`hooks`、`statusLine`、`otelHeadersHelper`、`enabledPlugins`、`extraKnownMarketplaces`，以及所有 MCP）有变化时，单独标出，需输入 `yes` 确认。
- 下载写入前备份：`settings.json.bak`、`~/.claude.json.bak`（只留前一版）。`~/.claude.json` 只替换 `mcpServers`，其他内容不动；新开的 Claude Code 会话生效。
- 上传带 `If-Match`：下载后到上传前云端被其他机器改过，则不上传，提示重新运行。

## 本机配置

`~/.claude/cc-sync.json`（权限 600，不上传）：

```json
{
  "webdav":   { "url": "https://…/dav", "user": "…", "pass": "…" },
  "settings": { "theme": "on", "model": "off", "env.FOO": "on" },
  "mcp":      { "github": "on", "private-tool": "off" },
  "seen":     { "settings": ["theme", "env.FOO"], "mcp": ["github"] }
}
```

- 密码明文保存，靠文件权限保护，root 可读。
- 凭据经 stdin 传给 curl、经环境变量传给 jq，不出现在命令行、shell 历史和进程参数里。
- `seen` 由脚本维护，用来判断删除。
- 可选 `"expand": ["env", …]` 指定哪些对象按子键划分，默认 `["env"]`。

## 云端文件

WebDAV 目录下的 `claude-settings.json` 和 `claude-mcp.json`。WebDAV 账号需要读取、写入（创建/上传/修改）权限，不需要删除权限。
