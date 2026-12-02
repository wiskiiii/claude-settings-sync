# claude-settings-sync

通过 WebDAV 在多台机器之间同步 Claude Code 的 `~/.claude/settings.json`。单个 bash 脚本，不需要安装。

## 用法

上传本机配置：

```bash
bash <(curl -fsSL -H 'Accept: application/vnd.github.raw' https://api.github.com/repos/wiskiiii/claude-settings-sync/contents/claude-sync.sh) \
  upload \
  --url <WebDAV 目录> \
  --user <用户名> \
  --pass <密码>
```

下载到本机：

```bash
bash <(curl -fsSL -H 'Accept: application/vnd.github.raw' https://api.github.com/repos/wiskiiii/claude-settings-sync/contents/claude-sync.sh) \
  download \
  --url <WebDAV 目录> \
  --user <用户名> \
  --pass <密码>
```

命令可整段粘贴到终端，回车一次执行；行尾的 `\` 后面不能有空格。

`--url` 是 WebDAV 上的一个目录，例如 `https://dav.example.com/dav/backup`。配置保存为该目录下的 `claude-settings.json`，目录不存在时会尝试创建。

依赖：`bash`、`curl`、`jq`、`diff`。macOS 15 及以上自带 jq；Linux 可能需要先安装 jq。

脚本通过 GitHub API 获取，push 后立即生效；未登录时每个 IP 每小时限 60 次。也可以用 raw 地址（不限次数，但 push 后有几分钟缓存），把命令第一行换成：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/wiskiiii/claude-settings-sync/main/claude-sync.sh) \
```

## 行为

- **上传**：去掉黑名单字段，列出被忽略的字段（`ignored:`），显示与远端的 diff，确认后上传。
- **下载**：以远端内容为准写入本机，本机的黑名单字段保持原值（同样列在 `ignored:` 后）；本机有而远端没有的其他字段会被删除。显示 diff，确认后写入，原文件备份为 `settings.json.bak`（只保留前一版）。
- 运行开始时醒目显示方向（“上传：本机 → WebDAV”或“下载：WebDAV → 本机”），确认提示也写明是上传还是下载。
- 内容没有变化时直接退出。

## 黑名单

默认：

```
model effortLevel modelSettings enabledPlugins extraKnownMarketplaces hooks
```

运行时用参数在默认黑名单上增减（`--ignore` 加入，`--unignore` 移出），两个参数都可以重复使用，一次也可以写多个（空格或逗号分隔）：

```bash
... upload --url ... --user ... --pass ... --ignore 'theme,env.ANTHROPIC_*' --unignore hooks
```

- `--ignore`：忽略该字段：不上传，下载时保留本机的值（加入黑名单）。适合本机专用、远端没有的字段
- `--unignore`：同步该字段（移出默认黑名单），按写法精确匹配（`--unignore env.ANTHROPIC_*` 才能去掉 `env.ANTHROPIC_*`）；同一字段同时出现在两边时以 `--unignore` 为准
- 上传和下载要用同样的增减参数，否则两边过滤的字段不一致

字段写法：

- 顶层键直接写，如 `theme`
- 嵌套键写成 `父键.子键`，如 `env.ANTHROPIC_API_KEY`
- `*` 匹配任意字符，如 `env.ANTHROPIC_*`

也可以直接改脚本顶部的 `BLACKLIST`（空格或换行分隔）。

## 注意

- 密码写在命令里，会留在 shell 历史中。
- 凭据通过 stdin 传给 curl，不出现在 curl 的进程参数里。
