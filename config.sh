#!/usr/bin/env bash
# =============================================================================
# 抖音续火花助手（douyin-spark-xiaogui）· 配置脚本
#
# 只做一件事：把配置写成项目真正读取的那两个文件。
#   .env                     AUTH_TOKEN / PORT / HOST / DATA_DIR（app.py 启动时读取）
#   $DATA_DIR/config.json    schedule_time / jitter_minutes / send_gap_* /
#                            max_friends_per_run / messages / accounts（每个账号的好友名单）
#
# 用法：
#   bash config.sh                      交互式问答（推荐，回车即用默认值）
#   bash config.sh --minimal            只配登录入口：写 .env（端口+令牌），不碰发送策略
#   bash config.sh --show               只显示当前配置，不写文件
#   bash config.sh -y                   全部取默认值，不提问
#   bash config.sh --port 8002 --time 22:30
#   bash config.sh --account "acc1:张三,李四" --account "acc2:王五:20"
#   bash config.sh --env-file /etc/douyin-spark/2.env \
#                  --data-dir /var/lib/douyin-spark/2      # 多实例场景
#   bash config.sh --help               全部参数
#
# 设计约定：
#   * 幂等：重复执行结果一致；写入前自动备份到 *.bak.<时间戳>
#   * 只覆盖你明确给出的字段，config.json 里其他账号和字段原样保留
#   * 不安装依赖、不重启服务、不上传登录态 —— 那些分别属于 deploy.sh 和网页界面
# =============================================================================
set -euo pipefail

SCRIPT_NAME="$(basename -- "$0")"
REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# ---------------------------------------------------------------- 默认参数 --
DEFAULT_PORT="8001"
DEFAULT_HOST="0.0.0.0"
DEFAULT_TIME="21:00"
DEFAULT_JITTER="30"
DEFAULT_GAP_MIN="6"
DEFAULT_GAP_MAX="12"
DEFAULT_MAX_FRIENDS="20"

# ------------------------------------------------------------ 运行态变量 --
ASSUME_YES=0
INTERACTIVE_MODE="auto"     # auto | yes | no
DRY_RUN=0
ENV_ONLY=0
MINIMAL=0
DO_SHOW=0
DO_RESTART=0
ENV_FILE_OVERRIDE=""

GIVEN_PORT=0; GIVEN_HOST=0; GIVEN_TOKEN=0; GIVEN_DATA=0
GIVEN_TIME=0; GIVEN_JITTER=0; GIVEN_GAPMIN=0; GIVEN_GAPMAX=0
GIVEN_MAXFRIENDS=0; GIVEN_MESSAGES=0

P_PORT=""; P_HOST=""; P_TOKEN=""; P_DATA=""
P_TIME=""; P_JITTER=""; P_GAPMIN=""; P_GAPMAX=""; P_MAXFRIENDS=""

ACCT_IDS=(); ACCT_FRIENDS=(); ACCT_OFFSET=(); ACCT_ENABLED=()
MESSAGES=()

if [ -t 1 ] && [ "${TERM:-dumb}" != "dumb" ]; then USE_COLOR=1; else USE_COLOR=0; fi

# ------------------------------------------------------------------ 输出 --
_c() {
  local color=$1 text=$2
  if [ "$USE_COLOR" -eq 1 ]; then printf '\033[%sm%s\033[0m' "$color" "$text"; else printf '%s' "$text"; fi
}
info() { printf '%s %s\n' "$(_c 36 '›')" "$*"; }
ok()   { printf '%s %s\n' "$(_c 32 '✓')" "$*"; }
warn() { printf '%s %s\n' "$(_c 33 '!')" "$*" >&2; }
die()  { printf '%s %s\n' "$(_c 31 '✗')" "$*" >&2; exit 1; }
hr()   { printf '%s\n' "$(_c 90 '────────────────────────────────────────────────────────────')"; }
section() { printf '\n%s\n' "$(_c 1 "$1")"; }

# ------------------------------------------------------------------ 工具 --
trim() {
  local s=${1-}
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "$s"
}

is_uint()  { [[ ${1-} =~ ^[0-9]+$ ]]; }
is_uint_signed() { [[ ${1-} =~ ^-?[0-9]+$ ]]; }
is_hhmm()  { [[ ${1-} =~ ^([01]?[0-9]|2[0-3]):([0-5][0-9])$ ]]; }
is_port()  { is_uint "${1-}" && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
is_yesno() {
  case "$(trim "${1-}")" in
    ""|y|Y|yes|YES|Yes|是|1|true|TRUE|True|on) return 0 ;;
    n|N|no|NO|No|否|0|false|FALSE|False|off)   return 0 ;;
    *) return 1 ;;
  esac
}
is_yes() {
  case "$(trim "${1-}")" in
    ""|n|N|no|NO|No|否|0|false|FALSE|False|off) return 1 ;;
    *) return 0 ;;
  esac
}

ask() { # ask <变量名> <提示> <默认值> [校验函数]
  local __var=$1 prompt=$2 default=$3 validator=${4:-} answer
  while :; do
    if [ -n "$default" ]; then
      printf '  %s %s [%s]: ' "$(_c 36 '?')" "$prompt" "$default" >&2
    else
      printf '  %s %s: ' "$(_c 36 '?')" "$prompt" >&2
    fi
    if ! IFS= read -r answer; then
      printf '\n' >&2
      answer=$default
      if [ -z "$answer" ]; then
        die "标准输入已结束（EOF），无法继续交互；请改用 -y 或参数模式"
      fi
    fi
    answer=${answer%$'\r'}
    answer=$(trim "$answer")
    [ -z "$answer" ] && answer=$default
    if [ -z "$validator" ] || "$validator" "$answer"; then
      printf -v "$__var" '%s' "$answer"
      return 0
    fi
    warn "输入不合法，请重试"
  done
}

# 把 "张三, 李四；王五" 拆成列表，写入全局 LIST
split_list() {
  local raw=${1-} item
  raw=${raw//，/,}
  raw=${raw//；/,}
  raw=${raw//;/,}
  raw=${raw//、/,}
  LIST=()
  local IFS=','
  for item in $raw; do
    item=$(trim "$item")
    [ -n "$item" ] && LIST+=("$item")
  done
}

gen_token() {
  local t=""
  if [ "${#PY[@]}" -gt 0 ]; then
    t=$("${PY[@]}" -c 'import secrets;print(secrets.token_hex(16))' 2>/dev/null || true)
  fi
  if [ -z "$t" ] && command -v openssl >/dev/null 2>&1; then
    t=$(openssl rand -hex 16 2>/dev/null || true)
  fi
  if [ -z "$t" ] && [ -r /dev/urandom ]; then
    t=$(od -An -tx1 -N16 /dev/urandom 2>/dev/null | tr -d ' \n' || true)
  fi
  [ -n "$t" ] || die "无法生成随机令牌，请用 --token 手动指定"
  printf '%s' "$t"
}

usage() {
  cat <<EOF
抖音续火花助手 · 配置脚本

用法：bash $SCRIPT_NAME [选项]

服务参数（写入 .env）
  --port N              监听端口，默认 $DEFAULT_PORT
  --host H              监听地址，默认 $DEFAULT_HOST；只经 nginx 反代时用 127.0.0.1
  --token T             网页访问令牌，默认随机生成 32 位；显式传空串则不校验
  --data-dir D          数据目录，默认 <项目>/data
  --env-file P          读写哪个 .env（多实例用，默认 <项目>/.env）

发送策略（写入 data/config.json）
  --time HH:MM          每天基准发送时间，默认 $DEFAULT_TIME
  --jitter N            抖动窗口（分钟），默认 $DEFAULT_JITTER
  --gap-min N           好友间隔下限（秒），默认 $DEFAULT_GAP_MIN
  --gap-max N           好友间隔上限（秒），默认 $DEFAULT_GAP_MAX
  --max-friends N       每次最多发送人数，0 = 不限，默认 $DEFAULT_MAX_FRIENDS
  --messages "a|b"      消息模板，用 | 分隔多条

账号（可重复，只覆盖你给出的字段）
  --account "ID:好友1,好友2"        新增或更新账号好友名单
  --account "ID:好友1,好友2:20"     第三段是发送时间偏移（分钟）

行为
  -y, --yes             不提问，全部用默认值/命令行值
  --minimal             只配登录入口：只写 .env（端口/令牌/监听），不碰 config.json
  --interactive         强制进入问答模式（即使 stdin 不是终端）
  --show                只打印当前配置，不写文件
  --env-only            只写 .env，不碰 config.json
  --dry-run             只展示将要写入的内容
  --restart             写完后尝试 systemctl restart douyin-spark
  -h, --help            显示本帮助

示例
  bash $SCRIPT_NAME
  bash $SCRIPT_NAME -y --port 8002 --time 22:30
  bash $SCRIPT_NAME --messages "🔥 续火花|晚安，明天见" --account "acc1:张三,李四:20"
  bash $SCRIPT_NAME --env-file /etc/douyin-spark/2.env --data-dir /var/lib/douyin-spark/2
EOF
}

# -------------------------------------------------------------- 参数解析 --
add_account_arg() {
  local spec=${1-} aid rest friends offset=""
  [ -n "$spec" ] || die "--account 需要一个值，例如 \"acc1:张三,李四\""
  aid=${spec%%:*}
  if [ "$aid" = "$spec" ]; then
    rest=""
  else
    rest=${spec#*:}
  fi
  if [[ $rest == *:* ]]; then
    offset=${rest##*:}
    friends=${rest%:*}
    is_uint "$offset" || die "--account 的偏移分钟必须是整数：$offset"
  else
    friends=$rest
  fi
  aid=$(trim "$aid")
  [ -n "$aid" ] || die "--account 的账号ID不能为空：$spec"

  ACCT_IDS+=("$aid")
  ACCT_FRIENDS+=("$friends")
  ACCT_OFFSET+=("$offset")
  ACCT_ENABLED+=("1")
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --port)        [ $# -ge 2 ] || die "--port 缺少值";        P_PORT=$(trim "$2");        GIVEN_PORT=1;        shift 2 ;;
      --port=*)      P_PORT=$(trim "${1#*=}");                   GIVEN_PORT=1;        shift ;;
      --host)        [ $# -ge 2 ] || die "--host 缺少值";        P_HOST=$(trim "$2");        GIVEN_HOST=1;        shift 2 ;;
      --host=*)      P_HOST=$(trim "${1#*=}");                   GIVEN_HOST=1;        shift ;;
      --token)       [ $# -ge 2 ] || die "--token 缺少值";       P_TOKEN=$2;                 GIVEN_TOKEN=1;       shift 2 ;;
      --token=*)     P_TOKEN=${1#*=};                            GIVEN_TOKEN=1;       shift ;;
      --data-dir)    [ $# -ge 2 ] || die "--data-dir 缺少值";    P_DATA=$(trim "$2");        GIVEN_DATA=1;        shift 2 ;;
      --data-dir=*)  P_DATA=$(trim "${1#*=}");                   GIVEN_DATA=1;        shift ;;
      --env-file)    [ $# -ge 2 ] || die "--env-file 缺少值";    ENV_FILE_OVERRIDE=$2;       shift 2 ;;
      --env-file=*)  ENV_FILE_OVERRIDE=${1#*=};                  shift ;;
      --time)        [ $# -ge 2 ] || die "--time 缺少值";        P_TIME=$(trim "$2");        GIVEN_TIME=1;        shift 2 ;;
      --time=*)      P_TIME=$(trim "${1#*=}");                   GIVEN_TIME=1;        shift ;;
      --jitter)      [ $# -ge 2 ] || die "--jitter 缺少值";      P_JITTER=$(trim "$2");      GIVEN_JITTER=1;      shift 2 ;;
      --jitter=*)    P_JITTER=$(trim "${1#*=}");                 GIVEN_JITTER=1;      shift ;;
      --gap-min)     [ $# -ge 2 ] || die "--gap-min 缺少值";     P_GAPMIN=$(trim "$2");      GIVEN_GAPMIN=1;      shift 2 ;;
      --gap-min=*)   P_GAPMIN=$(trim "${1#*=}");                 GIVEN_GAPMIN=1;      shift ;;
      --gap-max)     [ $# -ge 2 ] || die "--gap-max 缺少值";     P_GAPMAX=$(trim "$2");      GIVEN_GAPMAX=1;      shift 2 ;;
      --gap-max=*)   P_GAPMAX=$(trim "${1#*=}");                 GIVEN_GAPMAX=1;      shift ;;
      --max-friends) [ $# -ge 2 ] || die "--max-friends 缺少值"; P_MAXFRIENDS=$(trim "$2");  GIVEN_MAXFRIENDS=1;  shift 2 ;;
      --max-friends=*) P_MAXFRIENDS=$(trim "${1#*=}");           GIVEN_MAXFRIENDS=1;  shift ;;
      --messages)    [ $# -ge 2 ] || die "--messages 缺少值";    P_MESSAGES_RAW=$2;          GIVEN_MESSAGES=1;    shift 2 ;;
      --messages=*)  P_MESSAGES_RAW=${1#*=};                     GIVEN_MESSAGES=1;    shift ;;
      --account)     [ $# -ge 2 ] || die "--account 缺少值";     add_account_arg "$2";       shift 2 ;;
      --account=*)   add_account_arg "${1#*=}";                  shift ;;
      -y|--yes)      ASSUME_YES=1; INTERACTIVE_MODE="no";        shift ;;
      --interactive) INTERACTIVE_MODE="yes";                     shift ;;
      --minimal|--login-only)
                     MINIMAL=1; ENV_ONLY=1;                      shift ;;
      --show)        DO_SHOW=1;                                  shift ;;
      --env-only)    ENV_ONLY=1;                                 shift ;;
      --dry-run)     DRY_RUN=1;                                  shift ;;
      --restart)     DO_RESTART=1;                               shift ;;
      -h|--help)     usage; exit 0 ;;
      -*)            die "未知参数：$1（用 --help 查看全部参数）" ;;
      *)             die "多余的参数：$1（用 --help 查看全部参数）" ;;
    esac
  done
}

# ------------------------------------------------------------ Python 探测 --
detect_python() {
  PY=()
  local candidate
  for candidate in python3 python; do
    if command -v "$candidate" >/dev/null 2>&1; then
      if "$candidate" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
        PY=("$candidate")
        return 0
      fi
    fi
  done
  if command -v py >/dev/null 2>&1 && py -3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
    PY=(py -3)
    return 0
  fi
  die "找不到 Python 3.8+；本项目本身依赖 Python，请先安装（Debian：apt install python3）"
}

# --------------------------------------------------------------- 读旧配置 --
PORT=""; HOST=""; AUTH_TOKEN=""; DATA_DIR_CFG=""
EXTRA_ENV_LINES=()

load_existing_env() {
  [ -f "$ENV_PATH" ] || return 0
  local line key value
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$(trim "$line")" in ''|'#'*) continue ;; esac
    case "$line" in *=*) ;; *) EXTRA_ENV_LINES+=("$line"); continue ;; esac
    key=$(trim "${line%%=*}")
    value=$(trim "${line#*=}")
    case "$key" in
      PORT)       PORT=$value ;;
      HOST)       HOST=$value ;;
      AUTH_TOKEN) AUTH_TOKEN=$value ;;
      DATA_DIR)   DATA_DIR_CFG=$value ;;
      *)          EXTRA_ENV_LINES+=("$line") ;;
    esac
  done < "$ENV_PATH"
}

# 从 config.json 读取现有值，作为问答默认值
C_TIME=""; C_JITTER=""; C_GAPMIN=""; C_GAPMAX=""; C_MAXFRIENDS=""
C_ACCOUNT_IDS=(); C_ACCOUNT_FRIENDS=(); C_ACCOUNT_OFFSET=()

load_existing_config() {
  [ -f "$CONFIG_PATH" ] || return 0
  local out kind a b c
  if ! out=$("${PY[@]}" - "$CONFIG_PATH" <<'PY'
import json, sys
path = sys.argv[1]
try:
    with open(path, encoding="utf-8-sig") as fh:
        cfg = json.load(fh)
except Exception:
    sys.exit(0)
if not isinstance(cfg, dict):
    sys.exit(0)

def emit(*parts):
    print("\t".join("" if p is None else str(p) for p in parts))

emit("global", "schedule_time", cfg.get("schedule_time", ""))
emit("global", "jitter_minutes", cfg.get("jitter_minutes", ""))
emit("global", "send_gap_min", cfg.get("send_gap_min", ""))
emit("global", "send_gap_max", cfg.get("send_gap_max", ""))
emit("global", "max_friends_per_run", cfg.get("max_friends_per_run", ""))
for msg in (cfg.get("messages") or []):
    emit("message", msg)
accounts = cfg.get("accounts") or {}
if isinstance(accounts, dict):
    for aid, item in accounts.items():
        item = item if isinstance(item, dict) else {}
        emit("account", aid, item.get("offset_minutes", 0) or 0)
        for friend in (item.get("friends") or []):
            emit("friend", aid, friend)
PY
  ); then
    warn "现有 config.json 无法解析，将按新配置写入（原文件会备份）"
    return 0
  fi
  while IFS=$'\t' read -r kind a b; do
    # Windows 下 Python 的 print 会输出 CRLF，这里统一去掉行尾 \r
    kind=${kind%$'\r'}; a=${a-}; a=${a%$'\r'}; b=${b-}; b=${b%$'\r'}
    case "$kind" in
      global)
        case "$a" in
          schedule_time)      C_TIME=${b-} ;;
          jitter_minutes)     C_JITTER=${b-} ;;
          send_gap_min)       C_GAPMIN=${b-} ;;
          send_gap_max)       C_GAPMAX=${b-} ;;
          max_friends_per_run) C_MAXFRIENDS=${b-} ;;
        esac ;;
      message)  MESSAGES+=("${a-}") ;;
      account)
        C_ACCOUNT_IDS+=("${a-}")
        C_ACCOUNT_OFFSET+=("${b-}") ;;
      friend)
        C_ACCOUNT_FRIENDS+=("${a-}") ;;   # 只用于计数，不做默认值
    esac
  done <<< "$out"
}

account_exists() {
  local target=$1 id
  [ "${#C_ACCOUNT_IDS[@]}" -gt 0 ] || return 1
  for id in "${C_ACCOUNT_IDS[@]}"; do
    [ "$id" = "$target" ] && return 0
  done
  return 1
}

existing_friends_of() {
  local target=$1 out kind a b
  out=$("${PY[@]}" - "$CONFIG_PATH" "$target" <<'PY'
import json, sys
path, target = sys.argv[1], sys.argv[2]
try:
    cfg = json.load(open(path, encoding="utf-8-sig"))
except Exception:
    sys.exit(0)
item = (cfg.get("accounts") or {}).get(target) or {}
print("|".join(str(x) for x in (item.get("friends") or [])))
PY
) || out=""
  out=${out%$'\r'}
  printf '%s' "$out"
}

# --------------------------------------------------------------- 写文件 --
write_env_file() {
  local tmp="$ENV_PATH.tmp.$$"
  {
    printf '# 由 config.sh 生成于 %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo unknown)"
    printf '# 格式：KEY=值（不要加引号；app.py 只做 KEY=VALUE 的行解析）\n'
    printf 'AUTH_TOKEN=%s\n' "$AUTH_TOKEN"
    printf 'PORT=%s\n' "$PORT"
    printf 'HOST=%s\n' "$HOST"
    if [ -n "$DATA_DIR" ] && [ "$DATA_DIR" != "$REPO_DIR/data" ]; then
      # 默认数据目录不写进 .env，保持和项目自带约定一致；非默认才显式指定
      printf 'DATA_DIR=%s\n' "$DATA_DIR"
    fi
    if [ "${#EXTRA_ENV_LINES[@]}" -gt 0 ]; then
      printf '# --- 以下是原 .env 中本脚本不管理的行，原样保留 ---\n'
      local line
      for line in "${EXTRA_ENV_LINES[@]}"; do printf '%s\n' "$line"; done
    fi
  } > "$tmp"
  mv -f "$tmp" "$ENV_PATH"
  chmod 600 "$ENV_PATH" 2>/dev/null || true
}

build_values_file() {
  VF=$(mktemp "${TMPDIR:-/tmp}/ds-config.XXXXXX") || die "无法创建临时文件"
  printf 'global\tschedule_time\t%s\n' "$SCHEDULE" >> "$VF"
  printf 'global\tjitter_minutes\t%s\n' "$JITTER" >> "$VF"
  printf 'global\tsend_gap_min\t%s\n' "$GAP_MIN" >> "$VF"
  printf 'global\tsend_gap_max\t%s\n' "$GAP_MAX" >> "$VF"
  printf 'global\tmax_friends_per_run\t%s\n' "$MAX_FRIENDS" >> "$VF"
  local m
  if [ "${#MESSAGES[@]}" -gt 0 ]; then
    for m in "${MESSAGES[@]}"; do
      [ -n "$m" ] && printf 'message\t%s\n' "$m" >> "$VF"
    done
  fi
  local i aid friends offset
  [ "${#ACCT_IDS[@]}" -gt 0 ] || return 0
  for i in "${!ACCT_IDS[@]}"; do
    aid=${ACCT_IDS[$i]}
    printf 'account\t%s\n' "$aid" >> "$VF"
    offset=${ACCT_OFFSET[$i]:-}
    [ -n "$offset" ] && printf 'account_field\t%s\toffset_minutes\t%s\n' "$aid" "$offset" >> "$VF"
    printf 'account_field\t%s\tenabled\t%s\n' "$aid" "${ACCT_ENABLED[$i]:-1}" >> "$VF"
    split_list "${ACCT_FRIENDS[$i]:-}"
    if [ "${#LIST[@]}" -gt 0 ]; then
      local f
      for f in "${LIST[@]}"; do printf 'account_friend\t%s\t%s\n' "$aid" "$f" >> "$VF"; done
    fi
  done
}

merge_config_file() {
  local result
  if ! result=$("${PY[@]}" - "$VF" "$CONFIG_PATH" <<'PY'
import json, os, sys, tempfile

vals_path, cfg_path = sys.argv[1], sys.argv[2]

globals_ = {}
messages = []
accounts = {}
order = []

def acct(aid):
    if aid not in accounts:
        accounts[aid] = {"friends": [], "messages": []}
        order.append(aid)
    return accounts[aid]

with open(vals_path, encoding="utf-8") as fh:
    for raw in fh:
        raw = raw.rstrip("\n")
        if not raw:
            continue
        parts = raw.split("\t")
        kind = parts[0]
        if kind == "global" and len(parts) >= 3:
            globals_[parts[1]] = parts[2]
        elif kind == "message" and len(parts) >= 2:
            messages.append(parts[1])
        elif kind == "account" and len(parts) >= 2:
            acct(parts[1])
        elif kind == "account_field" and len(parts) >= 4:
            acct(parts[1])[parts[2]] = parts[3]
        elif kind == "account_friend" and len(parts) >= 3:
            acct(parts[1])["friends"].append(parts[2])

def to_int(value, default, low=None, high=None):
    try:
        out = int(str(value).strip())
    except (TypeError, ValueError):
        return default
    if low is not None:
        out = max(low, out)
    if high is not None:
        out = min(high, out)
    return out

def opt_int(value):
    if value is None or str(value).strip() == "":
        return None
    try:
        return int(str(value).strip())
    except (TypeError, ValueError):
        return None

cfg = {}
if os.path.exists(cfg_path):
    try:
        with open(cfg_path, encoding="utf-8-sig") as fh:
            data = json.load(fh)
        if isinstance(data, dict):
            cfg = data
    except Exception:
        cfg = {}

cfg.pop("friends", None)          # 旧版单账号字段，新版不再写回

if "schedule_time" in globals_:
    cfg["schedule_time"] = globals_["schedule_time"]
for key in ("jitter_minutes", "send_gap_min", "send_gap_max", "max_friends_per_run"):
    if key in globals_:
        cfg[key] = to_int(globals_[key], 0, low=0)
cfg["jitter_minutes"] = to_int(cfg.get("jitter_minutes", 30), 30, low=0, high=1440)
cfg["send_gap_min"] = to_int(cfg.get("send_gap_min", 6), 6, low=1, high=3600)
cfg["send_gap_max"] = to_int(cfg.get("send_gap_max", 12), 12, low=1, high=3600)
cfg["max_friends_per_run"] = to_int(cfg.get("max_friends_per_run", 20), 20, low=0)
cfg["schedule_time"] = str(cfg.get("schedule_time") or "21:00")
if cfg["send_gap_max"] < cfg["send_gap_min"]:
    cfg["send_gap_max"] = cfg["send_gap_min"]

if messages:
    cfg["messages"] = [m for m in messages if str(m).strip()] or ["🔥"]
if not cfg.get("messages"):
    cfg["messages"] = ["🔥"]

old_accounts = cfg.get("accounts") if isinstance(cfg.get("accounts"), dict) else {}
merged = {str(k): (dict(v) if isinstance(v, dict) else {}) for k, v in old_accounts.items()}

for aid in order:
    src = accounts[aid]
    base = dict(merged.get(aid, {}))
    for field, value in src.items():
        if field in ("friends", "messages"):
            continue
        if field == "enabled":
            base["enabled"] = str(value).strip().lower() in ("1", "true", "yes", "on", "是", "y")
        elif field == "offset_minutes":
            base["offset_minutes"] = to_int(value, 0, low=-1440, high=1440)
        elif field in ("jitter_minutes", "send_gap_min", "send_gap_max", "max_friends_per_run"):
            iv = opt_int(value)
            if iv is None:
                base[field] = None
            else:
                base[field] = max(1, iv) if field == "send_gap_min" else max(0, iv)
        else:
            base[field] = value
    if src["friends"]:
        base["friends"] = [f for f in src["friends"] if str(f).strip()]
    if src["messages"]:
        base["messages"] = [m for m in src["messages"] if str(m).strip()]
    base.setdefault("friends", [])
    base.setdefault("messages", [])
    base.setdefault("label", "")
    base.setdefault("enabled", True)
    base.setdefault("offset_minutes", 0)
    base.setdefault("original_filename", "")
    base.setdefault("uploaded_at", None)
    merged[aid] = base

out = {
    "schedule_time": cfg["schedule_time"],
    "jitter_minutes": cfg["jitter_minutes"],
    "send_gap_min": cfg["send_gap_min"],
    "send_gap_max": cfg["send_gap_max"],
    "max_friends_per_run": cfg["max_friends_per_run"],
    "messages": cfg["messages"],
    "accounts": merged,
}
for key, value in cfg.items():
    if key not in out:
        out[key] = value

target_dir = os.path.dirname(os.path.abspath(cfg_path)) or "."
os.makedirs(target_dir, exist_ok=True)
fd, tmp = tempfile.mkstemp(dir=target_dir, prefix=".config.", suffix=".tmp")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(out, fh, ensure_ascii=False, indent=2)
        fh.write("\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, cfg_path)
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise

print("ACCOUNTS\t%d" % len(merged))
PY
  ); then
    die "写入 config.json 失败"
  fi
  WRITE_ACCOUNT_COUNT=$(printf '%s' "$result" | awk -F'\t' '$1=="ACCOUNTS"{print $2}')
  WRITE_ACCOUNT_COUNT=${WRITE_ACCOUNT_COUNT%$'\r'}
  [ -n "${WRITE_ACCOUNT_COUNT:-}" ] || WRITE_ACCOUNT_COUNT=0
}

# --------------------------------------------------------------- 展示 ----
mask_token() {
  local t=${1-}
  if [ -z "$t" ]; then printf '（空 → 不校验，任何人都能打开）'; return; fi
  if [ "${#t}" -le 8 ]; then printf '%s（%d 位）' "$t" "${#t}"; return; fi
  printf '****%s（%d 位）' "${t: -4}" "${#t}"
}

show_config() {
  hr
  printf '%s\n' "$(_c 1 '当前配置')"
  hr
  printf '.env      %s\n' "$ENV_PATH"
  if [ -f "$ENV_PATH" ]; then
    printf '  访问令牌： %s\n' "$(mask_token "$PORT_TOKEN_SHOW")"
    printf '  端口：     %s\n' "${PORT_SHOW:-?}"
    printf '  监听地址： %s\n' "${HOST_SHOW:-?}"
    printf '  数据目录： %s\n' "${DATA_SHOW:-?}"
  else
    printf '  （文件不存在，可运行本脚本生成）\n'
  fi

  printf 'config.json %s\n' "$CONFIG_PATH"
  if [ -f "$CONFIG_PATH" ]; then
    "${PY[@]}" - "$CONFIG_PATH" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1], encoding="utf-8-sig"))
print("  基准时间： %s（各账号在此之上叠加偏移）" % cfg.get("schedule_time", "21:00"))
print("  抖动窗口： 0~%s 分钟" % cfg.get("jitter_minutes", 0))
print("  好友间隔： %s~%s 秒" % (cfg.get("send_gap_min", 6), cfg.get("send_gap_max", 12)))
maxn = cfg.get("max_friends_per_run", 0)
print("  每次上限： %s" % ("不限" if int(maxn or 0) == 0 else "%s 人" % maxn))
print("  消息模板： %d 条" % len(cfg.get("messages") or []))
accounts = cfg.get("accounts") or {}
print("  账号：     %d 个" % len(accounts))
for aid, item in accounts.items():
    item = item or {}
    friends = item.get("friends") or []
    offset = int(item.get("offset_minutes", 0) or 0)
    state = "启用" if item.get("enabled", True) else "停用"
    print("    - %-14s 好友 %2d 人  偏移 %+d 分  %s" % (aid, len(friends), offset, state))
PY
  else
    printf '  （文件不存在，可运行本脚本生成）\n'
  fi
  hr
}

# ------------------------------------------------------ 只配登录入口 ------
print_login_box() {
  hr
  printf '%s\n' "$(_c 1 '后台入口')"
  printf '  本机访问： http://127.0.0.1:%s\n' "$PORT"
  local ip=""
  if command -v hostname >/dev/null 2>&1; then
    # pipefail 下 hostname -I 在非 Linux 上会返回非零，这里吞掉
    ip=$(hostname -I 2>/dev/null | awk '{print $1}') || ip=""
  fi
  [ -n "$ip" ] && printf '  服务器IP： http://%s:%s\n' "$ip" "$PORT"
  printf '  访问令牌： %s\n' "$AUTH_TOKEN"
  printf '  令牌文件： %s\n' "$ENV_PATH"
  if [ "$HOST" = "127.0.0.1" ]; then
    printf '  %s\n' "$(_c 33 '注意：HOST=127.0.0.1 只能本机访问，需要 nginx 反代或 SSH 隧道')"
  fi
  hr
  printf '  打开网页后弹「访问令牌」框，粘贴上面的令牌即可进入后台。\n'
  printf '  服务没起来时： sudo systemctl restart douyin-spark\n'
  printf '                或临时前台启动： python app.py\n'
}

run_minimal() {
  printf '\n%s\n' "$(_c 1 '🔥 抖音续火花助手 · 只配置登录入口')"
  printf '%s\n' "$(_c 90 '只写 .env（端口/令牌/监听地址）；发送时间、好友名单保持原样，可在后台里配。')"

  if [ "$GIVEN_PORT" -eq 0 ] && [ "$WANT_PROMPT" -eq 1 ]; then
    ask P_PORT "监听端口" "${PORT:-$DEFAULT_PORT}" is_port
  fi
  PORT=${P_PORT:-${PORT:-$DEFAULT_PORT}}
  is_port "$PORT" || die "端口不合法：$PORT（应为 1-65535）"

  if [ "$GIVEN_HOST" -eq 0 ] && [ "$WANT_PROMPT" -eq 1 ]; then
    printf '    %s\n' "$(_c 90 '服务器直接访问填 0.0.0.0；只经 nginx 反代填 127.0.0.1')"
    ask P_HOST "监听地址" "${HOST:-$DEFAULT_HOST}"
  fi
  HOST=${P_HOST:-${HOST:-$DEFAULT_HOST}}
  case "$HOST" in *[[:space:]]*) die "监听地址不能包含空格：$HOST" ;; esac

  if [ "$GIVEN_TOKEN" -eq 1 ]; then
    AUTH_TOKEN=$P_TOKEN
  elif [ "$WANT_PROMPT" -eq 1 ]; then
    local token_default=${AUTH_TOKEN:-"<随机生成>"}
    ask P_TOKEN_ANSWER "访问令牌（回车自动生成）" "$token_default"
    if [ -n "$P_TOKEN_ANSWER" ] && [ "$P_TOKEN_ANSWER" != "<随机生成>" ]; then
      AUTH_TOKEN=$P_TOKEN_ANSWER
    fi
  fi
  [ -n "${AUTH_TOKEN:-}" ] || AUTH_TOKEN=$(gen_token)
  case "$AUTH_TOKEN" in *[[:space:]]*) die "访问令牌不能包含空格" ;; esac

  if [ "$DRY_RUN" -eq 1 ]; then
    warn "--dry-run：不写文件"
  else
    if [ -f "$ENV_PATH" ]; then
      cp -p "$ENV_PATH" "$ENV_PATH.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
    fi
    write_env_file
    ok ".env 已写入：$ENV_PATH"
  fi
  print_login_box
}

# --------------------------------------------------------------- 主流程 --
main() {
  parse_args "$@"
  detect_python

  ENV_PATH=${ENV_FILE_OVERRIDE:-${ENV_FILE:-$REPO_DIR/.env}}
  [ -n "$ENV_PATH" ] || ENV_PATH="$REPO_DIR/.env"
  case "$ENV_PATH" in "~"/*) ENV_PATH="$HOME/${ENV_PATH#\~/}" ;; esac

  load_existing_env

  # 数据目录：命令行 > 环境变量 > .env > <项目>/data
  DATA_DIR=${P_DATA:-${DATA_DIR:-${DATA_DIR_CFG:-}}}
  if [ -n "$DATA_DIR" ]; then
    case "$DATA_DIR" in "~"/*) DATA_DIR="$HOME/${DATA_DIR#\~/}" ;; esac
  else
    DATA_DIR="$REPO_DIR/data"
  fi
  CONFIG_PATH="$DATA_DIR/config.json"

  # 判定是否提问（放在 --show / --minimal 之前，两个模式都要用）
  case "$INTERACTIVE_MODE" in
    yes) WANT_PROMPT=1 ;;
    no)  WANT_PROMPT=0 ;;
    auto) if [ -t 0 ]; then WANT_PROMPT=1; else WANT_PROMPT=0; fi ;;
  esac
  [ "$ASSUME_YES" -eq 1 ] && WANT_PROMPT=0

  # --show 先把已有值读出来再展示
  if [ "$DO_SHOW" -eq 1 ]; then
    PORT_TOKEN_SHOW=${AUTH_TOKEN-}
    PORT_SHOW=${PORT:-$DEFAULT_PORT}
    HOST_SHOW=${HOST:-$DEFAULT_HOST}
    DATA_SHOW=$DATA_DIR
    show_config
    exit 0
  fi

  # --minimal：只写 .env，够登录后台就行
  if [ "$MINIMAL" -eq 1 ]; then
    run_minimal
    exit 0
  fi

  load_existing_config

  # ------------------------------------------------------------- 问答 --
  if [ -f "$REPO_DIR/app.py" ]; then
    printf '\n%s\n' "$(_c 1 '🔥 抖音续火花助手 · 配置向导')"
    printf '%s\n' "$(_c 90 "项目目录：$REPO_DIR")"
  else
    warn "当前目录不像是项目根目录（找不到 app.py），仍继续配置"
  fi

  section '1/3 服务设置（写入 .env）'
  if [ "$GIVEN_PORT" -eq 0 ] && [ "$WANT_PROMPT" -eq 1 ]; then
    ask P_PORT "监听端口" "${PORT:-$DEFAULT_PORT}" is_port
  fi
  PORT=${P_PORT:-${PORT:-$DEFAULT_PORT}}
  is_port "$PORT" || die "端口不合法：$PORT（应为 1-65535）"

  if [ "$GIVEN_HOST" -eq 0 ] && [ "$WANT_PROMPT" -eq 1 ]; then
    printf '    %s\n' "$(_c 90 '仅本机/nginx 反代时填 127.0.0.1；直接对外开放填 0.0.0.0')"
    ask P_HOST "监听地址" "${HOST:-$DEFAULT_HOST}"
  fi
  HOST=${P_HOST:-${HOST:-$DEFAULT_HOST}}
  case "$HOST" in *[[:space:]]*) die "监听地址不能包含空格：$HOST" ;; esac

  if [ "$GIVEN_TOKEN" -eq 1 ]; then
    AUTH_TOKEN=$P_TOKEN
  elif [ "$WANT_PROMPT" -eq 1 ]; then
    local token_default=${AUTH_TOKEN:-"<随机生成>"}
    ask P_TOKEN_ANSWER "访问令牌（回车保留/自动生成）" "$token_default"
    if [ -n "$P_TOKEN_ANSWER" ] && [ "$P_TOKEN_ANSWER" != "<随机生成>" ]; then
      AUTH_TOKEN=$P_TOKEN_ANSWER
    elif [ -z "${AUTH_TOKEN:-}" ]; then
      AUTH_TOKEN=$(gen_token)
    fi
  elif [ -z "${AUTH_TOKEN:-}" ]; then
    AUTH_TOKEN=$(gen_token)
  fi
  case "$AUTH_TOKEN" in *[[:space:]]*) die "访问令牌不能包含空格" ;; esac
  if [ -z "$AUTH_TOKEN" ]; then
    warn "访问令牌为空：网页不做鉴权，任何人拿到地址就能操作"
  elif [ "${#AUTH_TOKEN}" -lt 16 ]; then
    warn "访问令牌只有 ${#AUTH_TOKEN} 位，建议至少 16 位"
  fi

  if [ "$GIVEN_DATA" -eq 0 ] && [ "$WANT_PROMPT" -eq 1 ]; then
    ask P_DATA "数据目录" "$DATA_DIR"
    if [ -n "$P_DATA" ] && [ "$P_DATA" != "$REPO_DIR/data" ]; then
      DATA_DIR=$P_DATA; CONFIG_PATH="$DATA_DIR/config.json"
    fi
  fi

  section '2/3 发送策略（写入 config.json）'
  if [ "$GIVEN_TIME" -eq 0 ] && [ "$WANT_PROMPT" -eq 1 ]; then
    ask P_TIME "每天基准发送时间 HH:MM" "${C_TIME:-$DEFAULT_TIME}" is_hhmm
  fi
  SCHEDULE=${P_TIME:-${C_TIME:-$DEFAULT_TIME}}
  is_hhmm "$SCHEDULE" || die "发送时间格式不对：$SCHEDULE（应为 HH:MM，例如 21:00）"

  if [ "$GIVEN_JITTER" -eq 0 ] && [ "$WANT_PROMPT" -eq 1 ]; then
    ask P_JITTER "抖动窗口（分钟，0 = 不抖动）" "${C_JITTER:-$DEFAULT_JITTER}" is_uint
  fi
  JITTER=${P_JITTER:-${C_JITTER:-$DEFAULT_JITTER}}
  is_uint "$JITTER" || die "抖动必须是非负整数：$JITTER"

  if [ "$GIVEN_GAPMIN" -eq 0 ] && [ "$WANT_PROMPT" -eq 1 ]; then
    ask P_GAPMIN "好友间隔下限（秒）" "${C_GAPMIN:-$DEFAULT_GAP_MIN}" is_uint
  fi
  GAP_MIN=${P_GAPMIN:-${C_GAPMIN:-$DEFAULT_GAP_MIN}}
  is_uint "$GAP_MIN" || die "好友间隔下限必须是非负整数：$GAP_MIN"

  if [ "$GIVEN_GAPMAX" -eq 0 ] && [ "$WANT_PROMPT" -eq 1 ]; then
    ask P_GAPMAX "好友间隔上限（秒）" "${C_GAPMAX:-$DEFAULT_GAP_MAX}" is_uint
  fi
  GAP_MAX=${P_GAPMAX:-${C_GAPMAX:-$DEFAULT_GAP_MAX}}
  is_uint "$GAP_MAX" || die "好友间隔上限必须是非负整数：$GAP_MAX"
  [ "$GAP_MAX" -ge "$GAP_MIN" ] || die "好友间隔上限（$GAP_MAX）不能小于下限（$GAP_MIN）"
  [ "$GAP_MIN" -ge 1 ] || warn "好友间隔下限小于 1 秒，容易被判定为机器人"

  if [ "$GIVEN_MAXFRIENDS" -eq 0 ] && [ "$WANT_PROMPT" -eq 1 ]; then
    ask P_MAXFRIENDS "每次最多发送人数（0 = 不限）" "${C_MAXFRIENDS:-$DEFAULT_MAX_FRIENDS}" is_uint
  fi
  MAX_FRIENDS=${P_MAXFRIENDS:-${C_MAXFRIENDS:-$DEFAULT_MAX_FRIENDS}}
  is_uint "$MAX_FRIENDS" || die "每次最多发送人数必须是非负整数：$MAX_FRIENDS"

  if [ "$GIVEN_MESSAGES" -eq 1 ]; then
    MESSAGES=()
    local raw=${P_MESSAGES_RAW:-} item
    local IFS='|'
    for item in $raw; do
      item=$(trim "$item")
      [ -n "$item" ] && MESSAGES+=("$item")
    done
    unset IFS
    [ "${#MESSAGES[@]}" -gt 0 ] || die "--messages 至少要有一条非空文案"
  elif [ "$WANT_PROMPT" -eq 1 ]; then
    section '文案（每行一条，直接回车结束；直接回车 = 沿用现有）'
    local -a NEW_MSGS=()
    if [ "${#MESSAGES[@]}" -gt 0 ]; then
      local m
      printf '    %s\n' "$(_c 90 '当前：')"
      for m in "${MESSAGES[@]}"; do printf '      · %s\n' "$m"; done
    fi
    local line count=0
    while [ "$count" -lt 10 ]; do
      printf '  %s %s ' "$(_c 36 '>')" "$(_c 90 '文案')" >&2
      if ! IFS= read -r line; then break; fi
      line=${line%$'\r'}
      line=$(trim "$line")
      [ -z "$line" ] && break
      NEW_MSGS+=("$line")
      count=$((count + 1))
    done
    # 用户输入了新文案就整体替换，没输入则沿用现有
    if [ "${#NEW_MSGS[@]}" -gt 0 ]; then
      MESSAGES=("${NEW_MSGS[@]}")
    fi
  fi
  if [ "${#MESSAGES[@]}" -eq 0 ]; then
    MESSAGES=("🔥 续火花")
    warn "没有配置文案，使用默认：🔥 续火花"
  fi

  # -------------------------------------------------------------- 账号 --
  section '3/3 账号好友名单（可选，也可以在网页里配置）'
  if [ "${#ACCT_IDS[@]}" -eq 0 ] && [ "$WANT_PROMPT" -eq 1 ]; then
    local more
    ask more "现在配置账号吗？(y/N)" "N" is_yesno
    if is_yes "$more"; then
      ACCOUNTS_LOOP=1
    else
      ACCOUNTS_LOOP=0
    fi
  else
    ACCOUNTS_LOOP=0
  fi

  while [ "${ACCOUNTS_LOOP:-0}" -eq 1 ]; do
    local aid friends offset enabled
    while :; do
      printf '  %s 账号ID（登录态文件名，如 acc1 / 抖音号）: ' "$(_c 36 '?')" >&2
      IFS= read -r aid || aid=""
      aid=$(trim "${aid%$'\r'}")
      [ -n "$aid" ] && break
      warn "账号ID不能为空"
    done
    if account_exists "$aid"; then
      local pre
      pre=$(existing_friends_of "$aid")
      info "账号「$aid」已存在，好友名单将被替换（留空则保持不变）"
      [ -n "$pre" ] && printf '      现有：%s\n' "${pre//|/, }"
    fi
    printf '  %s 好友名单（逗号分隔，可留空）: ' "$(_c 36 '?')" >&2
    IFS= read -r friends || friends=""
    friends=$(trim "${friends%$'\r'}")
    if [ -z "$friends" ] && account_exists "$aid"; then
      friends=$(existing_friends_of "$aid")
      friends=${friends//|/,}
    fi
    ask offset "发送时间偏移（分钟，可负）" "0" "is_uint_signed"
    ask enabled "是否参与定时发送？(Y/n)" "Y" is_yesno
    ACCT_IDS+=("$aid")
    ACCT_FRIENDS+=("$friends")
    ACCT_OFFSET+=("$offset")
    if is_yes "$enabled"; then ACCT_ENABLED+=("1"); else ACCT_ENABLED+=("0"); fi
    ask more "再加一个账号？(y/N)" "N" is_yesno
    is_yes "$more" || ACCOUNTS_LOOP=0
  done

  # -------------------------------------------------------------- 写入 --
  section '写入'
  if [ "$DRY_RUN" -eq 1 ]; then
    warn "--dry-run：以下内容不会真正写入"
  fi
  info ".env       → $ENV_PATH"
  info "config.json → $CONFIG_PATH"

  if [ "$DRY_RUN" -eq 0 ]; then
    mkdir -p "$DATA_DIR"
    if [ -f "$ENV_PATH" ]; then
      cp -p "$ENV_PATH" "$ENV_PATH.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
    fi
    if [ -f "$CONFIG_PATH" ]; then
      cp -p "$CONFIG_PATH" "$CONFIG_PATH.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
    fi
    write_env_file
    ok ".env 已写入"
    if [ "$ENV_ONLY" -eq 0 ]; then
      build_values_file
      trap 'rm -f "${VF:-}"' EXIT
      merge_config_file
      rm -f "$VF"; VF=""
      trap - EXIT
      ok "config.json 已写入（账号 $WRITE_ACCOUNT_COUNT 个）"
    else
      info "--env-only：跳过 config.json"
    fi
  fi

  # -------------------------------------------------------------- 摘要 --
  PORT_TOKEN_SHOW=$AUTH_TOKEN
  PORT_SHOW=$PORT
  HOST_SHOW=$HOST
  DATA_SHOW=$DATA_DIR
  if [ "$DRY_RUN" -eq 0 ]; then
    show_config
  else
    printf '\n  将写入：端口 %s / 监听 %s / 数据目录 %s / 基准时间 %s\n' "$PORT" "$HOST" "$DATA_DIR" "$SCHEDULE"
    printf '  账号 %s 个，好友共 %s 人\n' "${#ACCT_IDS[@]}" "$(printf '%s' "${ACCT_FRIENDS[*]:-}" | tr ',' '\n' | grep -c . || true)"
  fi

  printf '\n%s\n' "$(_c 1 '下一步')"
  printf '  1. 重启服务让新配置生效： sudo systemctl restart douyin-spark\n'
  printf '  2. 浏览器打开 http://<服务器IP>:%s ，输入访问令牌\n' "$PORT"
  printf '  3. 账号管理 → 上传 state.json（本机 python extract_cookie.py 生成）\n'
  printf '  4. 先点「干跑测试」验证流程，再点「立即发送」\n'
  printf '  配置修改时间：%s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo '-')"

  if [ "$DO_RESTART" -eq 1 ] && [ "$DRY_RUN" -eq 0 ]; then
    if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files douyin-spark.service >/dev/null 2>&1; then
      info "重启 douyin-spark …"
      if systemctl restart douyin-spark 2>/dev/null; then
        ok "服务已重启"
      elif command -v sudo >/dev/null 2>&1 && sudo -n systemctl restart douyin-spark 2>/dev/null; then
        ok "服务已重启（sudo）"
      else
        warn "重启失败（可能需要 root）：sudo systemctl restart douyin-spark"
      fi
    else
      warn "没有找到 douyin-spark.service，跳过重启"
    fi
  fi
}

main "$@"
