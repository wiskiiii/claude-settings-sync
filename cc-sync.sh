#!/usr/bin/env bash
# cc-sync：通过 WebDAV 在多台机器之间同步 Claude Code 的 settings.json 和用户级 MCP（~/.claude.json 的 mcpServers）。
# 云端是「库」，每台机器在本机记录每个条目是否参与同步。运行后从菜单选择操作。
# 本机配置（WebDAV 地址、凭据、同步选择）保存在 ~/.claude/cc-sync.json，权限 600。
set -euo pipefail

CONF="$HOME/.claude/cc-sync.json"
SETTINGS="$HOME/.claude/settings.json"
CLAUDE_JSON="$HOME/.claude.json"
R_SETTINGS="claude-settings.json"
R_MCP="claude-mcp.json"

# 供应商与凭据：固定不同步（不进选单、不上传、下载时保留本机；上传时从云端清除）。
# 只含端点、协议、区域和凭据；参考 CC Switch 的供应商字段（src-tauri/src/live/floor.rs）。
PROVIDER_TOP='["apiKeyHelper","apiBaseUrl","apiKey","awsAuthRefresh","awsCredentialExport","gcpAuthRefresh"]'
PROVIDER_ENV_PREFIX='["ANTHROPIC_","AWS_","VERTEX_REGION_"]'
PROVIDER_ENV='["CLAUDE_CODE_USE_BEDROCK","CLAUDE_CODE_USE_VERTEX","CLAUDE_CODE_USE_FOUNDRY","CLAUDE_CODE_USE_GATEWAY",
  "CLAUDE_CODE_USE_MANTLE","CLAUDE_CODE_USE_ANTHROPIC_AWS","CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD",
  "CLOUD_ML_REGION","GOOGLE_APPLICATION_CREDENTIALS","CLAUDE_CODE_OAUTH_TOKEN","CLAUDE_CODE_OAUTH_REFRESH_TOKEN",
  "CLAUDE_CODE_OAUTH_SCOPES","CLAUDE_CODE_API_KEY_HELPER_TTL_MS"]'
# settings.json 中新条目默认不勾选的顶层键（只是默认值，可在选单里改）
DEFAULT_OFF='["model","effortLevel","modelSettings","enabledPlugins","extraKnownMarketplaces","hooks"]'
# 会执行命令或加载代码的 settings 顶层键：下载时这些条目有变化需输入 yes 确认（MCP 条目一律按此处理）
RISKY='["hooks","statusLine","otelHeadersHelper","enabledPlugins","extraKnownMarketplaces"]'

for c in curl jq diff; do command -v "$c" >/dev/null || { echo "缺少 $c"; exit 1; }; done
{ : </dev/tty; } 2>/dev/null || { echo "需要在终端中运行"; exit 1; }

if [ -t 1 ]; then TTY=1; else TTY=0; fi
IN_TUI=0
tui_leave() { if [ "$IN_TUI" = 1 ]; then printf '\033[?7h\033[?25h\033[?1049l'; IN_TUI=0; restore_tty; fi; }
W=$(mktemp -d)
# 菜单和选单显示期间关闭终端回显和行缓冲（逐键读取，快速按键时不显示按键序列），退出时恢复
STTY0=$(stty -g </dev/tty 2>/dev/null || true)
noecho() { stty -echo -icanon min 1 time 0 </dev/tty 2>/dev/null || true; }
restore_tty() { if [ -n "$STTY0" ]; then stty "$STTY0" </dev/tty 2>/dev/null || true; fi; }
trap 'tui_leave; restore_tty; if [ "$TTY" = 1 ]; then printf "\033[?25h"; fi; rm -rf "$W"' EXIT
trap 'exit 130' INT TERM

# ─── 输出与交互 ───────────────────────────────────────────────

c() { if [ "$TTY" = 1 ]; then printf '\033[%sm%s\033[0m' "$1" "$2"; else printf '%s' "$2"; fi; }
say() { printf '%s\n' "$*"; }
die() { tui_leave; say "$(c 31 "$*")"; exit 1; }
banner() { if [ "$TTY" = 1 ]; then printf '\033[1;7;33m %s \033[0m\n' "$1"; else say "==== $1 ===="; fi; }
section() { echo; say "$(c 1 "── $1 ──")"; }
# 清掉终端里积压的按键（网络延迟时用户以为没按到而多按的回车等），
# 并在 0.25 秒保护期后再清一次，避免误传给新出现的菜单或提示
flush_input() {
  local st
  st=$(stty -g </dev/tty 2>/dev/null) || return 0
  stty -icanon -echo min 0 time 0 </dev/tty 2>/dev/null || true
  cat </dev/tty >/dev/null 2>&1 || true
  stty "$st" </dev/tty 2>/dev/null || true
}
settle() { flush_input; sleep 0.25 2>/dev/null || sleep 1; flush_input; }

# input <变量名> <提示> [s]：先显示提示、清掉积压按键，再读一行；第三个参数为 s 时不回显
input() {
  local __v=''
  printf '%s' "$2"
  settle
  if [ "${3:-}" = s ]; then IFS= read -rs __v </dev/tty || true; echo
  else read -r __v </dev/tty || true; fi
  printf -v "$1" '%s' "$__v"
}

ask() { local a; input a "$1 "; [ "$a" = y ] || [ "$a" = Y ]; }

# tty_read <字节数> <超时>：用 dd 直接读终端，结果存入 TTY_IN；超时单位 0.1 秒，0 表示一直等。
# 不用 bash 的 read -n：bash 3.2 下它会让 Esc 序列的后续字节滞留，导致方向键和 Esc 分不清。
tty_read() {
  if [ "$2" = 0 ]; then stty -icanon -echo min 1 time 0 </dev/tty 2>/dev/null || true
  else stty -icanon -echo min 0 time "$2" </dev/tty 2>/dev/null || true; fi
  TTY_IN=$(dd bs="$1" count=1 2>/dev/null </dev/tty; echo x)
  TTY_IN=${TTY_IN%x}
}

# read_key [超时]：读一个按键存入 KEY（UP DOWN LEFT RIGHT ESC ENTER 或字符本身）；超时或读不到返回 1。
# Esc 之后 0.1 秒内有后续字节的是方向键等序列，没有的是单独按下的 Esc。
read_key() {
  local t
  tty_read 1 "${1:-0}"
  [ -n "$TTY_IN" ] || return 1
  case $TTY_IN in
    $'\033')
      # 逐字节读完转义序列（CSI 的参数是数字和分号，遇到其他字符即结束），不多读后面的按键
      tty_read 1 1; t=$TTY_IN
      case $t in
        '[' | O)
          while tty_read 1 1 && [ -n "$TTY_IN" ]; do
            t+=$TTY_IN
            case $TTY_IN in [0-9\;]) ;; *) break ;; esac
          done ;;
      esac
      case $t in
        '[A' | OA) KEY=UP ;;
        '[B' | OB) KEY=DOWN ;;
        '[C' | OC) KEY=RIGHT ;;
        '[D' | OD) KEY=LEFT ;;
        '') KEY=ESC ;;
        *) KEY=OTHER ;;
      esac ;;
    $'\n' | $'\r') KEY=ENTER ;;
    *) KEY=$TTY_IN ;;
  esac
}

# 文本输入时只按了 Esc（再回车）视为返回
is_esc() { [ "$1" = $'\033' ]; }
colorize() {
  if [ "$TTY" = 1 ]; then
    sed -e $'s/^-.*/\033[31m&\033[0m/' -e $'s/^+.*/\033[32m&\033[0m/' -e $'s/^@@.*/\033[36m&\033[0m/'
  else cat; fi
}

# ─── 本机配置 ─────────────────────────────────────────────────

# conf_read [jq 参数...] <过滤器>
conf_read() { [ -f "$CONF" ] || return 0; jq -r "$@" "$CONF" 2>/dev/null || true; }

# conf_write <过滤器> [jq 参数...]：原子写入，权限 600
conf_write() {
  local f=$1 src="$CONF"; shift
  [ -f "$src" ] || { src="$W/empty.json"; echo '{}' >"$src"; }
  mkdir -p "$(dirname "$CONF")"
  (umask 077; jq "$@" "$f" "$src" >"$W/conf.new")
  mv "$W/conf.new" "$CONF"
  chmod 600 "$CONF"
}

load_creds() {
  if [ -f "$CONF" ]; then
    jq -e 'type == "object"' "$CONF" >/dev/null 2>&1 || die "$CONF 不是有效的 JSON 对象"
    chmod 600 "$CONF"
  fi
  URL=$(conf_read '.webdav.url // empty')
  USER_NAME=$(conf_read '.webdav.user // empty')
  PASS=$(conf_read '.webdav.pass // empty')
  DIR_URL="${URL%/}/"
}

# ─── WebDAV ───────────────────────────────────────────────────

# 凭据经 stdin 传给 curl，不出现在任何进程参数里
dav() {
  local cred="$USER_NAME:$PASS"
  cred=${cred//\\/\\\\}; cred=${cred//\"/\\\"}
  printf 'user = "%s"\n' "$cred" | curl -K - -sS "$@"
}

etag_of() {
  dav -X PROPFIND -H 'Depth: 0' -H 'Content-Type: application/xml' \
    --data '<?xml version="1.0" encoding="utf-8"?><propfind xmlns="DAV:"><prop><getetag/></prop></propfind>' \
    "$1" 2>/dev/null | tr -d '\r\n' | sed -n 's/.*<[^/>]*getetag[^>]*>\([^<]*\)<.*/\1/p' \
    | sed -e 's/&quot;/"/g' -e 's/&#34;/"/g' || true
}

# fetch <远端文件名> <保存路径>：远端不存在时写入 {}；设置 ETAG
fetch() {
  local code
  ETAG=$(etag_of "$DIR_URL$1")
  code=$(dav -L -o "$2" -w '%{http_code}' "$DIR_URL$1") || code=000
  case $code in
    2*) jq -e 'type == "object"' "$2" >/dev/null 2>&1 || die "云端的 $1 不是有效的 JSON 对象" ;;
    404) echo '{}' >"$2"; ETAG='' ;;
    401) die "认证失败（401），在菜单中检查 WebDAV 设置" ;;
    000) die "无法连接 $DIR_URL" ;;
    *) die "下载 $1 失败：HTTP $code" ;;
  esac
}

# put <远端文件名> <本地文件> <下载时的云端内容>：带 If-Match，防止覆盖其他机器刚上传的内容
put() {
  local code args=()
  [ -z "$ETAG" ] || args=(-H "If-Match: $ETAG")
  code=$(dav -o /dev/null -w '%{http_code}' ${args[@]+"${args[@]}"} -T "$2" "$DIR_URL$1") || code=000
  if [ "$code" = 412 ]; then
    # ETag 不符时再比对一次内容，内容没变就直接上传
    fetch "$1" "$W/recheck.json"
    diff -q <(jq -S . "$3") <(jq -S . "$W/recheck.json") >/dev/null \
      || die "云端的 $1 在此期间被其他机器修改过，未上传，请重新运行"
    code=$(dav -o /dev/null -w '%{http_code}' -T "$2" "$DIR_URL$1") || code=000
  fi
  case $code in
    2*) ;;
    409) die "上传失败：WebDAV 目录不存在" ;;
    000) die "无法连接 $DIR_URL" ;;
    *) die "上传 $1 失败：HTTP $code" ;;
  esac
}

# ─── 条目计算（jq） ───────────────────────────────────────────
# 条目：settings 按顶层键划分，expand 里的对象（默认 env）按子键划分；MCP 按名字划分。
# 每个条目 {k: 名称, p: 路径, v: 值}。$st 为本机选择 {名称: "on"|"off"}。
LIB='
def provenv: . as $e | any($penv[]; . == $e) or any($ppre[]; . as $p | $e | startswith($p))
  or (startswith("CLAUDE_CODE_SKIP_") and endswith("_AUTH"));
# 去掉供应商与凭据字段（仅 settings）
def strip: if $part != "settings" then . else
  with_entries(select(.key as $k | any($ptop[]; . == $k) | not))
  | if (.env | type) == "object" then .env |= with_entries(select(.key | provenv | not)) else . end end;
def items: [to_entries[] | .key as $k
  | if any($exp[]; . == $k) and (.value | type) == "object"
    then .value | to_entries[] | {k: "\($k).\(.key)", p: [$k, .key], v: .value}
    else {k: $k, p: [$k], v: .value} end];
def idx: items | map({key: .k, value: .}) | from_entries;
def dflt($it; $inr):
  if $part == "mcp" then (if $inr then "on" else "off" end)
  elif any($defoff[]; . == $it.p[0]) then "off" else "on" end;
def status($l; $r; $k):
  if $l[$k] != null and $r[$k] != null then (if $l[$k].v == $r[$k].v then "same" else "diff" end)
  elif $l[$k] != null then "local" else "remote" end;
def rows($l; $r; $ks): $ks[] as $k | ($l[$k] // $r[$k]) as $it
  | [$k, (if ($st[$k] // dflt($it; $r[$k] != null)) == "on" then "1" else "0" end),
     status($l; $r; $k), ($it.v | tojson | .[0:300])] | @tsv;
'

jqp() {
  jq -r -n --argjson exp "$EXP" --argjson st "$ST" --argjson seen "$SEEN" --argjson dels "$DELS" --arg part "$PART" \
    --argjson defoff "$DEFAULT_OFF" --argjson risky "$RISKY" \
    --argjson ptop "$PROVIDER_TOP" --argjson penv "$PROVIDER_ENV" --argjson ppre "$PROVIDER_ENV_PREFIX" \
    --slurpfile L "$W/L.json" --slurpfile R "$W/R.json" \
    "$LIB"' ($L[0] | strip | idx) as $l | ($R[0] | strip | idx) as $r | '"$1"
}

load_state() {
  ST=$(conf_read --arg p "$PART" '.[$p] // {} | tojson')
  [ -n "$ST" ] || ST='{}'
  SEEN=$(conf_read --arg p "$PART" '.seen[$p] // [] | tojson')
  [ -n "$SEEN" ] || SEEN='[]'
}

# record_seen upload|download：记录同步后两边都存在的同步项（之后其中一边没了，才当作被删除），以及同步时间
record_seen() {
  conf_write '.seen[$p] = $k | .lastSync[$p][$d] = $t' --arg p "$PART" --arg d "$1" \
    --arg t "$(date '+%Y-%m-%d %H:%M:%S %z')" \
    --argjson k "$(jqp '[$st | to_entries[] | select(.value == "on" and $l[.key] != null and $r[.key] != null) | .key]')"
}

# prepare_part settings|mcp：读入本机（L.json）和云端（R.json）内容
prepare_part() {
  PART=$1
  DELS='[]'
  if [ "$PART" = settings ]; then
    RNAME=$R_SETTINGS; LABEL="settings.json"
    EXP=$(conf_read '.expand // ["env"] | tojson'); [ -n "$EXP" ] || EXP='["env"]'
    if [ -f "$SETTINGS" ]; then cp "$SETTINGS" "$W/L.json"; else echo '{}' >"$W/L.json"; fi
  else
    RNAME=$R_MCP; LABEL="MCP（~/.claude.json 的 mcpServers）"; EXP='[]'
    if [ -f "$CLAUDE_JSON" ]; then
      jq '.mcpServers // {}' "$CLAUDE_JSON" >"$W/L.json" 2>/dev/null || die "$CLAUDE_JSON 不是有效的 JSON"
    else echo '{}' >"$W/L.json"; fi
  fi
  jq -e 'type == "object"' "$W/L.json" >/dev/null 2>&1 || die "本机 $LABEL 不是有效的 JSON 对象"
  load_state
  fetch "$RNAME" "$W/R.json"
}

# ─── 复选单 ───────────────────────────────────────────────────

ck_reset() { CK_KEY=(); CK_ON=(); CK_HDR=(); CK_SEC=(); CK_ST=(); CK_PV=(); }
ck_header() { CK_KEY+=("$1"); CK_ON+=(0); CK_HDR+=(1); CK_SEC+=("$2"); CK_ST+=(""); CK_PV+=(""); }

# ck_rows <分区>：stdin 为 rows() 的输出
ck_rows() {
  local k on st pv lab
  while IFS=$'\t' read -r k on st pv; do
    case $st in
      same) lab="same  " ;;
      diff) lab=$(c 33 "diff  ") ;;
      local) lab=$(c 36 "local ") ;;
      *) lab=$(c 35 "remote") ;;
    esac
    CK_KEY+=("$k"); CK_ON+=("$on"); CK_HDR+=(0); CK_SEC+=("$1"); CK_ST+=("$lab"); CK_PV+=("$pv")
  done
}

ck_count() { local i n=0; for ((i = 0; i < ${#CK_KEY[@]}; i++)); do [ "${CK_HDR[$i]}" = 1 ] || n=$((n + 1)); done; echo "$n"; }

ck_move() {
  local i=$((cur + $1))
  while [ "$i" -ge 0 ] && [ "$i" -lt "${#CK_KEY[@]}" ]; do
    if [ "${CK_HDR[$i]}" != 1 ]; then cur=$i; return 0; fi
    i=$((i + $1))
  done
  return 0
}

ck_flip() { if [ "${CK_ON[$1]}" = 1 ]; then CK_ON[$1]=0; else CK_ON[$1]=1; fi; }

# 当前分区：有未勾选的就全选，否则全不选
ck_flip_sec() {
  local s=${CK_SEC[$cur]} i v=0
  for ((i = 0; i < ${#CK_KEY[@]}; i++)); do
    if [ "${CK_HDR[$i]}" != 1 ] && [ "${CK_SEC[$i]}" = "$s" ] && [ "${CK_ON[$i]}" != 1 ]; then v=1; fi
  done
  for ((i = 0; i < ${#CK_KEY[@]}; i++)); do
    if [ "${CK_HDR[$i]}" != 1 ] && [ "${CK_SEC[$i]}" = "$s" ]; then CK_ON[$i]=$v; fi
  done
  return 0
}

ck_line() {
  local i=$1 mark='  ' box='[ ]'
  if [ "${CK_HDR[$i]}" = 1 ]; then LINE=$(c '1;36' "${CK_KEY[$i]}"); return 0; fi
  if [ "$i" = "$cur" ]; then mark="$(c '1;33' '>') "; fi
  if [ "${CK_ON[$i]}" = 1 ]; then box=$(c 32 '[x]'); fi
  local name=${CK_KEY[$i]}
  # 名称超过列宽时截断，末尾用 ~ 标记
  if [ "${#name}" -gt "$NWD" ]; then name="${name:0:$((NWD - 1))}~"; fi
  printf -v LINE '  %s%s %-*s  %s  %s' "$mark" "$box" "$NWD" "$name" "${CK_ST[$i]}" "$(c 2 "${CK_PV[$i]}")"
}

# 不是终端时：输入编号切换
ck_plain() {
  local i a x
  while :; do
    say "$1"
    for ((i = 0; i < ${#CK_KEY[@]}; i++)); do
      if [ "${CK_HDR[$i]}" = 1 ]; then say "${CK_KEY[$i]}"; continue; fi
      if [ "${CK_ON[$i]}" = 1 ]; then x=x; else x=' '; fi
      printf '%4d) [%s] %-*s  %s\n' "$i" "$x" "$NW" "${CK_KEY[$i]}" "${CK_ST[$i]}"
    done
    input a "输入编号切换（空格分隔），直接回车保存，Esc 回车返回："
    [ -n "$a" ] || return 0
    ! is_esc "$a" || return 1
    for x in $a; do
      case $x in '' | *[!0-9]*) continue ;; esac
      if [ "$x" -lt "${#CK_KEY[@]}" ] && [ "${CK_HDR[$x]}" != 1 ]; then ck_flip "$x"; fi
    done
  done
}

# checklist <标题>：回车返回 0（保存），←/Esc 返回 1（返回上一级，不保存）
checklist() {
  local title=$1 n=${#CK_KEY[@]} cur=0 top=0 i key rest rows cols h vis out LINE
  while [ "$cur" -lt "$n" ] && [ "${CK_HDR[$cur]}" = 1 ]; do cur=$((cur + 1)); done
  [ "$cur" -lt "$n" ] || return 1
  NW=4
  for ((i = 0; i < n; i++)); do
    if [ "${CK_HDR[$i]}" != 1 ] && [ "${#CK_KEY[$i]}" -gt "$NW" ]; then NW=${#CK_KEY[$i]}; fi
  done
  if [ "$TTY" != 1 ]; then ck_plain "$title"; return; fi

  printf '\033[?1049h\033[?25l\033[?7l'; IN_TUI=1; noecho
  # 等待按键时每 0.2 秒检查一次终端尺寸，变化后立即重画
  local size last='' redraw=1 settled=0
  while :; do
    size=$(stty size </dev/tty 2>/dev/null || echo "24 80")
    if [ "$redraw" = 1 ] || [ "$size" != "$last" ]; then
      last=$size; redraw=0
      read -r rows cols <<<"$size"
      [ "${rows:-0}" -gt 0 ] 2>/dev/null || rows=24
      h=$((rows - 3)); [ "$h" -ge 3 ] || h=3
      # 名称列宽：取最长名称，但给状态和预览至少留 30 列
      NWD=$NW
      if [ "${cols:-0}" -gt 0 ] 2>/dev/null && [ "$NWD" -gt $((cols - 30)) ]; then NWD=$((cols - 30)); fi
      [ "$NWD" -ge 8 ] || NWD=8
      vis=$cur
      if [ "$cur" -gt 0 ] && [ "${CK_HDR[$((cur - 1))]}" = 1 ]; then vis=$((cur - 1)); fi
      [ "$vis" -ge "$top" ] || top=$vis
      [ "$cur" -lt $((top + h)) ] || top=$((cur - h + 1))
      out=$'\033[H\033[2J'"$(c 1 "$title")"$'\n'"$(c 2 '↑↓ 移动  空格 切换  a 本组全选/全不选  回车 保存  ←/Esc 返回')"$'\n'
      for ((i = top; i < n && i < top + h; i++)); do ck_line "$i"; out+=$'\n'"$LINE"; done
      printf '%s' "$out"
      [ "$settled" = 1 ] || { settle; settled=1; }
    fi
    read_key 2 || continue
    redraw=1
    case $KEY in
      UP | k) ck_move -1 ;;
      DOWN | j) ck_move 1 ;;
      ' ') ck_flip "$cur" ;;
      a | A) ck_flip_sec ;;
      ENTER) tui_leave; return 0 ;;
      LEFT | ESC) tui_leave; return 1 ;;
    esac
  done
}

# 把复选单的结果写入本机配置
ck_save() {
  local i
  : >"$W/sel.tsv"
  for ((i = 0; i < ${#CK_KEY[@]}; i++)); do
    [ "${CK_HDR[$i]}" = 1 ] || printf '%s\t%s\t%s\n' "${CK_SEC[$i]}" "${CK_KEY[$i]}" "${CK_ON[$i]}" >>"$W/sel.tsv"
  done
  conf_write 'reduce $rows[] as $x (.; .[$x[0]][$x[1]] = (if $x[2] == "1" then "on" else "off" end))' \
    --argjson rows "$(jq -Rn '[inputs | split("\t")]' <"$W/sel.tsv")"
}

# 新条目：弹选单并保存；取消返回 1
ask_new() {
  [ -s "$W/new.tsv" ] || return 0
  ck_reset; ck_header "$LABEL" "$PART"; ck_rows "$PART" <"$W/new.tsv"
  checklist "发现 $(ck_count) 个新条目（$1）：勾选的参与同步，选择会保存在本机" || return 1
  ck_save; load_state
}

# ─── 上传 / 下载 ──────────────────────────────────────────────

# 列出本机被固定排除的供应商与凭据字段
show_provider() {
  local prov
  [ "$PART" = settings ] || return 0
  prov=$(jqp '([$L[0] | idx | keys_unsorted[]] - [$l | keys_unsorted[]]) | join(" ")')
  [ -z "$prov" ] || say "$(c 2 "供应商与凭据（固定不同步）：$prov")"
}

show_diff() {
  if diff -q <(jq -S . "$1") <(jq -S . "$2") >/dev/null; then say "没有变化"; return 1; fi
  diff -u <(jq -S . "$1") <(jq -S . "$2") | tail -n +3 | colorize || true
}

sync_up() {
  local miss off
  prepare_part "$1"
  section "$LABEL"
  jqp '[$l | keys_unsorted[] | select($st[.] == null)] as $ks | rows($l; $r; $ks)' >"$W/new.tsv"
  ask_new "本机 → 云端" || { ABORT=1; say "已返回主菜单"; return 0; }

  miss=$(jqp '[$st | to_entries[] | select(.value == "on" and (.key as $k | any($seen[]; . == $k)) and $r[.key] != null and $l[.key] == null) | .key] | join(" ")')
  if [ -n "$miss" ] && ask "这些同步项本机已没有：$miss
从云端删除？[y/N]"; then
    DELS=$(jqp '[$st | to_entries[] | select(.value == "on" and (.key as $k | any($seen[]; . == $k)) and $r[.key] != null and $l[.key] == null) | .key]')
  fi
  off=$(jqp '[$l | keys_unsorted[] | select($st[.] != "on")] | join(" ")')
  [ -z "$off" ] || say "不同步：$off"
  show_provider

  jqp 'reduce ($l[] | select($st[.k] == "on")) as $i ($R[0] | strip; setpath($i.p; $i.v))
    | reduce ($dels[] | $r[.].p) as $p (.; delpaths([$p]))' >"$W/out.json"
  show_diff "$W/R.json" "$W/out.json" || { record_seen upload; return 0; }
  ask "确认上传，覆盖 WebDAV 上的 ${RNAME}？[y/N]" || { say "已取消"; return 0; }
  put "$RNAME" "$W/out.json" "$W/R.json"
  say "$(c 32 "已上传到 $DIR_URL$RNAME")"
  cp "$W/out.json" "$W/R.json"; record_seen upload
}

sync_down() {
  local miss off risky a
  prepare_part "$1"
  section "$LABEL"
  jqp '[$r | keys_unsorted[] | select($st[.] == null)] as $ks | rows($l; $r; $ks)' >"$W/new.tsv"
  ask_new "云端 → 本机" || { ABORT=1; say "已返回主菜单"; return 0; }

  miss=$(jqp '[$st | to_entries[] | select(.value == "on" and (.key as $k | any($seen[]; . == $k)) and $l[.key] != null and $r[.key] == null) | .key] | join(" ")')
  if [ -n "$miss" ] && ask "这些同步项云端已没有：$miss
从本机删除？[y/N]"; then
    DELS=$(jqp '[$st | to_entries[] | select(.value == "on" and (.key as $k | any($seen[]; . == $k)) and $l[.key] != null and $r[.key] == null) | .key]')
  fi
  off=$(jqp '[$r | keys_unsorted[] | select($st[.] != "on")] | join(" ")')
  [ -z "$off" ] || say "不同步：$off"
  show_provider

  jqp 'reduce ($r[] | select($st[.k] == "on")) as $i ($L[0]; setpath($i.p; $i.v))
    | reduce ($dels[] | $l[.].p) as $p (.; delpaths([$p]))' >"$W/out.json"
  risky=$(jqp '[$r[] | select($st[.k] == "on" and .v != $l[.k].v)
    | select($part == "mcp" or (.p[0] as $t | any($risky[]; . == $t))) | .k] | join(" ")')
  show_diff "$W/L.json" "$W/out.json" || { record_seen download; return 0; }

  if [ -n "$risky" ]; then
    say "$(c '1;31' "⚠ 以下条目会执行命令或加载代码，请逐项核对上面的 diff：$risky")"
    input a "确认无误请输入 yes 写入本机："
    [ "$a" = yes ] || { say "已取消"; return 0; }
  else
    ask "确认下载，覆盖本机 ${LABEL}？[y/N]" || { say "已取消"; return 0; }
  fi
  write_local
  cp "$W/out.json" "$W/L.json"; record_seen download
}

write_local() {
  local tmp
  if [ "$PART" = settings ]; then
    mkdir -p "$(dirname "$SETTINGS")"
    if [ -f "$SETTINGS" ]; then cp "$SETTINGS" "$SETTINGS.bak"; say "已备份到 $SETTINGS.bak"; fi
    (umask 077; cp "$W/out.json" "$SETTINGS")
    say "$(c 32 "已写入 $SETTINGS")"
    return 0
  fi
  # 写入前重新读取 ~/.claude.json，只替换 mcpServers
  tmp=$(mktemp "$CLAUDE_JSON.cc-sync.XXXXXX")
  if [ -f "$CLAUDE_JSON" ]; then
    cp "$CLAUDE_JSON" "$CLAUDE_JSON.bak"; chmod 600 "$CLAUDE_JSON.bak"
    jq --slurpfile m "$W/out.json" '.mcpServers = $m[0]' "$CLAUDE_JSON" >"$tmp" \
      || { rm -f "$tmp"; die "读取 $CLAUDE_JSON 失败，未写入"; }
    say "已备份到 $CLAUDE_JSON.bak"
  else
    jq -n --slurpfile m "$W/out.json" '{mcpServers: $m[0]}' >"$tmp"
  fi
  if [ -L "$CLAUDE_JSON" ]; then cat "$tmp" >"$CLAUDE_JSON"; rm -f "$tmp"
  else chmod 600 "$tmp"; mv "$tmp" "$CLAUDE_JSON"; fi
  say "$(c 32 "已写入 $CLAUDE_JSON 的 mcpServers（新开的 Claude Code 会话生效）")"
}

select_items() {
  local p
  ck_reset
  for p in settings mcp; do
    prepare_part "$p"
    ck_header "$LABEL" "$p"
    jqp '(($l | keys_unsorted) + (($r | keys_unsorted) - ($l | keys_unsorted))) as $ks | rows($l; $r; $ks)' \
      >"$W/all.tsv"
    ck_rows "$p" <"$W/all.tsv"
  done
  [ "$(ck_count)" -gt 0 ] || { say "本机和云端都没有可同步的条目"; return 0; }
  if checklist "选择同步项：勾选的条目在本机参与上传和下载"; then ck_save; say "$(c 32 "已保存到 $CONF")"
  else say "未保存，已返回主菜单"; fi
}

# ─── WebDAV 设置 ──────────────────────────────────────────────

setup() {
  local u n p code
  section "WebDAV 设置"
  say "保存到 ${CONF}（权限 600）"
  load_creds
  say "$(c 2 '直接回车保留 [ ] 中的当前值；按 Esc 再回车返回主菜单')"
  input u "WebDAV 目录 URL${URL:+ [$URL]}: "
  ! is_esc "$u" || { say "已返回主菜单"; return 0; }
  u=${u:-$URL}
  input n "用户名${USER_NAME:+ [$USER_NAME]}: "
  ! is_esc "$n" || { say "已返回主菜单"; return 0; }
  n=${n:-$USER_NAME}
  input p "密码${PASS:+（直接回车保持不变）}: " s; p=${p:-$PASS}
  if [ -z "$u" ] || [ -z "$n" ] || [ -z "$p" ]; then say "URL、用户名、密码都不能为空，未保存"; return 0; fi

  URL=$u USER_NAME=$n PASS=$p DIR_URL="${u%/}/"
  code=$(dav -o /dev/null -w '%{http_code}' -X PROPFIND -H 'Depth: 0' "$DIR_URL" 2>/dev/null) || code=000
  case $code in
    207 | 200) say "$(c 32 连接成功)" ;;
    401) say "$(c 31 '认证失败（401）')" ;;
    404) say "$(c 31 '目录不存在（404）')" ;;
    000) say "$(c 31 '无法连接')" ;;
    *) say "$(c 31 "连接失败：HTTP $code")" ;;
  esac
  case $code in
    207 | 200) ;;
    *) ask "仍然保存？[y/N]" || { say "未保存"; return 0; } ;;
  esac
  # 经环境变量传给 jq，凭据不出现在进程参数里
  export CC_SYNC_URL=$u CC_SYNC_USER=$n CC_SYNC_PASS=$p
  conf_write '.webdav = {url: env.CC_SYNC_URL, user: env.CC_SYNC_USER, pass: env.CC_SYNC_PASS}'
  unset CC_SYNC_URL CC_SYNC_USER CC_SYNC_PASS
  say "$(c 32 已保存)"
}

# ─── 主菜单 ───────────────────────────────────────────────────

# pick <选项...>：方向键选择，回车确认，Esc 退出；结果为选中项序号（从 0 起，Esc 为 -1），存入 PICK
pick() {
  local n=$# cur=${PICK:-0} i key rest opts=("$@") first=1 settled=0
  [ "$cur" -ge 0 ] && [ "$cur" -lt "$n" ] || cur=0
  if [ "$TTY" != 1 ]; then
    for ((i = 0; i < n; i++)); do printf '  %d) %s\n' $((i + 1)) "${opts[$i]}"; done
    input key "输入序号，Esc 回车退出："
    case $key in
      [1-9]) [ "$key" -le "$n" ] && PICK=$((key - 1)) || PICK=-1 ;;
      *) PICK=-1 ;;
    esac
    return 0
  fi
  printf '\033[?25l'; noecho
  while :; do
    [ "$first" = 1 ] || printf '\033[%dA' "$((n + 1))"
    first=0
    for ((i = 0; i < n; i++)); do
      if [ "$i" = "$cur" ]; then printf '\r\033[K  %s %s\n' "$(c '1;33' '>')" "$(c 1 "${opts[$i]}")"
      else printf '\r\033[K    %s\n' "${opts[$i]}"; fi
    done
    printf '\r\033[K%s\n' "$(c 2 '↑↓ 移动  回车/→ 打开  Esc 退出')"
    [ "$settled" = 1 ] || { settle; settled=1; }
    read_key || KEY=ESC
    case $KEY in
      UP | k) cur=$(((cur + n - 1) % n)) ;;
      DOWN | j) cur=$(((cur + 1) % n)) ;;
      ENTER | RIGHT) PICK=$cur; break ;;
      ESC) PICK=-1; break ;;
    esac
  done
  restore_tty; printf '\033[?25h'
}

main() {
  banner "cc-sync"
  load_creds
  if [ -z "$URL" ] || [ -z "$PASS" ]; then say "首次使用，先配置 WebDAV"; setup; fi
  PICK=0
  while :; do
    load_creds
    echo
    if [ -n "$URL" ]; then say "WebDAV：$USER_NAME @ $URL"; else say "WebDAV：$(c 31 未配置)"; fi
    pick "上传（本机 → WebDAV）" "下载（WebDAV → 本机）" "选择同步项" "WebDAV 设置" "退出"
    case $PICK in
      0 | 1 | 2) [ -n "$URL" ] || { say "请先配置 WebDAV"; PICK=3; continue; } ;;
    esac
    case $PICK in
      0)
        ABORT=0; banner "上传：本机 → WebDAV"
        sync_up settings; [ "$ABORT" = 1 ] || sync_up mcp
        [ "$ABORT" = 1 ] || return 0 ;;
      1)
        ABORT=0; banner "下载：WebDAV → 本机"
        sync_down settings; [ "$ABORT" = 1 ] || sync_down mcp
        [ "$ABORT" = 1 ] || return 0 ;;
      2) select_items ;;
      3) setup ;;
      *) return 0 ;;
    esac
  done
}

main
