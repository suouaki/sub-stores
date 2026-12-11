#!/usr/bin/env bash
set -Eeuo pipefail

SOURCE_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
SERVICE_USER="substore"
SERVICE_GROUP="substore"
SERVICE_NAME="sub-store"
ENV_FILE="/etc/sub-store/sub-store.env"
STAGING=""

fail() {
    printf '错误：%s\n' "$*" >&2
    exit 1
}

prompt_default() {
    local answer
    read -r -p "$1 [$2]: " answer
    printf '%s' "${answer:-$2}"
}

confirm() {
    local answer
    read -r -p "$1 [y/N]: " answer
    [[ "$answer" == "y" || "$answer" == "Y" ]]
}

valid_absolute_path() {
    local value="$1"
    [[ "$value" =~ ^/[-A-Za-z0-9._/]+$ ]] || return 1
    [[ "$value" != *"//"* ]] || return 1
    case "$value" in
        */../*|*/..|*/./*|*/.) return 1 ;;
    esac
}

cleanup() {
    local status=$?
    if [[ -n "$STAGING" && -d "$STAGING" ]]; then
        rm -rf -- "$STAGING"
    fi
    exit "$status"
}
trap cleanup EXIT

[[ "$(uname -s)" == "Linux" ]] || fail "此脚本只支持 Linux。"
[[ "$EUID" -eq 0 ]] || fail "需要 root 权限，请使用 sudo bash ./deploy.sh 运行。"
command -v systemctl >/dev/null 2>&1 || fail "未找到 systemctl。"
[[ -d /run/systemd/system ]] || fail "当前系统没有运行 systemd。"
command -v tar >/dev/null 2>&1 || fail "未找到 tar。"
command -v getent >/dev/null 2>&1 || fail "未找到 getent。"
command -v runuser >/dev/null 2>&1 || fail "未找到 runuser。"
command -v useradd >/dev/null 2>&1 || fail "未找到 useradd。"
command -v groupadd >/dev/null 2>&1 || fail "未找到 groupadd。"
command -v install >/dev/null 2>&1 || fail "未找到 install。"

FRONTEND_SOURCE="$SOURCE_ROOT/Sub-Store-Front-End"
BACKEND_SOURCE="$SOURCE_ROOT/Sub-Store/backend"
NODE_VERSION_FILE="$SOURCE_ROOT/Sub-Store/.node-version"
[[ -f "$FRONTEND_SOURCE/package.json" ]] || fail "找不到前端项目：$FRONTEND_SOURCE"
[[ -f "$BACKEND_SOURCE/package.json" ]] || fail "找不到后端项目：$BACKEND_SOURCE"
[[ -f "$NODE_VERSION_FILE" ]] || fail "找不到 Node.js 版本文件：$NODE_VERSION_FILE"

command -v node >/dev/null 2>&1 || fail "请先安装 Node.js。"
NODE_BIN="$(readlink -f -- "$(command -v node)")"
[[ -x "$NODE_BIN" ]] || fail "Node.js 不可执行：$NODE_BIN"
[[ "$NODE_BIN" != *[[:space:]]* ]] || fail "Node.js 路径不能包含空格：$NODE_BIN"
NODE_VERSION="$("$NODE_BIN" -p 'process.versions.node')"
EXPECTED_NODE_VERSION="$(tr -d '[:space:]' < "$NODE_VERSION_FILE")"
if [[ "$NODE_VERSION" != "$EXPECTED_NODE_VERSION" ]]; then
    printf '提示：项目测试版本为 Node.js %s，当前版本为 %s。\n' \
        "$EXPECTED_NODE_VERSION" "$NODE_VERSION"
    confirm "是否继续部署？" || fail "请安装项目指定的 Node.js 版本后重试。"
fi

if command -v corepack >/dev/null 2>&1; then
    pnpm() {
        corepack pnpm "$@"
    }
elif command -v pnpm >/dev/null 2>&1; then
    pnpm() {
        command pnpm "$@"
    }
else
    fail "请先安装 Corepack 或 pnpm。"
fi

APP_ROOT="$(prompt_default '应用安装目录' '/opt/sub-store')"
DATA_DIR="$(prompt_default '持久化数据目录' '/var/lib/sub-store')"
PORT="$(prompt_default '服务端口' '3000')"
BIND_HOST="$(prompt_default '监听地址（建议 127.0.0.1 并配置 HTTPS 反向代理）' '127.0.0.1')"
SERVICE_NAME="$(prompt_default 'systemd 服务名称' 'sub-store')"

valid_absolute_path "$APP_ROOT" || fail "安装目录必须是无空格的规范绝对路径。"
valid_absolute_path "$DATA_DIR" || fail "数据目录必须是无空格的规范绝对路径。"
[[ "$APP_ROOT" != "$DATA_DIR" ]] || fail "应用目录和数据目录不能相同。"
[[ "$APP_ROOT/" != "$DATA_DIR/"* && "$DATA_DIR/" != "$APP_ROOT/"* ]] ||
    fail "应用目录和数据目录不能相互嵌套。"
[[ "$PORT" =~ ^[0-9]{1,5}$ ]] || fail "端口必须是 1 到 65535 的整数。"
PORT_NUMBER=$((10#$PORT))
(( PORT_NUMBER >= 1 && PORT_NUMBER <= 65535 )) || fail "端口必须是 1 到 65535 的整数。"
case "$BIND_HOST" in
    127.0.0.1|0.0.0.0|::1|::) ;;
    *) fail "监听地址仅支持 127.0.0.1、0.0.0.0、::1 或 ::。" ;;
esac
[[ "$SERVICE_NAME" =~ ^[A-Za-z0-9_.-]+$ ]] ||
    fail "systemd 服务名称只能包含字母、数字、点、下划线和连字符。"
[[ "$NODE_BIN" != *[[:space:]]* ]] || fail "Node.js 路径不能包含空格。"

[[ ! -L "$APP_ROOT" ]] || fail "应用目录不能是符号链接：$APP_ROOT"
[[ ! -L "$ENV_FILE" ]] || fail "$ENV_FILE 是符号链接；为避免覆盖其他配置，已停止。"
if [[ -e "$APP_ROOT/current" && ! -L "$APP_ROOT/current" ]]; then
    fail "$APP_ROOT/current 已存在且不是符号链接；为避免覆盖现有文件，已停止。"
fi

UNIT_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
[[ ! -L "$UNIT_FILE" ]] || fail "$UNIT_FILE 是符号链接；为避免覆盖其他服务配置，已停止。"
if { [[ -e "$UNIT_FILE" ]] || systemctl cat "${SERVICE_NAME}.service" >/dev/null 2>&1; } &&
    ! confirm "${SERVICE_NAME}.service 已存在，备份后替换该服务配置？"; then
    fail "已取消部署。"
fi

mkdir -p -- "$APP_ROOT/releases"
STAGING="$(mktemp -d "$APP_ROOT/releases/.staging.XXXXXX")"
mkdir -p "$STAGING/frontend" "$STAGING/backend"

copy_project() {
    local source="$1"
    local destination="$2"
    tar -C "$source" \
        --exclude=.git \
        --exclude=node_modules \
        --exclude=dist \
        --exclude=root.json \
        --exclude=sub-store.json \
        --exclude=sub-store.min.js \
        --exclude=.env \
        --exclude='.env.*' \
        --exclude='*.local' \
        -cf - . | tar -C "$destination" -xf -
}

printf '\n复制源码到暂存 release...\n'
copy_project "$FRONTEND_SOURCE" "$STAGING/frontend"
copy_project "$BACKEND_SOURCE" "$STAGING/backend"
cp -- "$NODE_VERSION_FILE" "$STAGING/.node-version"

printf '\n安装前端依赖并构建...\n'
(
    cd "$STAGING/frontend"
    printf 'VITE_API_URL=/api\nVITE_PUBLIC_PATH=/\n' > .env.production.local
    export VITE_API_URL=/api
    export VITE_PUBLIC_PATH=/
    pnpm install --frozen-lockfile
    pnpm build
)
[[ -s "$STAGING/frontend/dist/index.html" ]] || fail "前端构建没有生成 dist/index.html。"

printf '\n安装后端依赖并构建...\n'
(
    cd "$STAGING/backend"
    pnpm install --frozen-lockfile
    pnpm bundle:esbuild
)
[[ -s "$STAGING/backend/dist/sub-store.bundle.js" ]] ||
    fail "后端构建没有生成 dist/sub-store.bundle.js。"

rm -rf -- "$STAGING/frontend/node_modules" "$STAGING/backend/node_modules"

if ! getent group "$SERVICE_GROUP" >/dev/null 2>&1; then
    groupadd --system "$SERVICE_GROUP"
fi
if ! getent passwd "$SERVICE_USER" >/dev/null 2>&1; then
    NOLOGIN="$(command -v nologin || printf '/usr/sbin/nologin')"
    useradd --system --gid "$SERVICE_GROUP" --home-dir "$DATA_DIR" \
        --no-create-home --shell "$NOLOGIN" "$SERVICE_USER"
fi

chown -R "root:$SERVICE_GROUP" "$STAGING"
chmod -R u+rwX,g+rX,o-rwx "$STAGING"

RELEASE="$APP_ROOT/releases/$(date '+%Y%m%d%H%M%S')-$$"
[[ ! -e "$RELEASE" ]] || fail "release 目录已存在：$RELEASE"
mv -- "$STAGING" "$RELEASE"
STAGING=""

mkdir -p -- "$DATA_DIR" /etc/sub-store
chown "$SERVICE_USER:$SERVICE_GROUP" "$DATA_DIR"
chmod 0750 "$DATA_DIR"
runuser -u "$SERVICE_USER" -g "$SERVICE_GROUP" -- "$NODE_BIN" --version >/dev/null ||
    fail "systemd 服务用户 $SERVICE_USER 无法执行 Node.js：$NODE_BIN"
runuser -u "$SERVICE_USER" -g "$SERVICE_GROUP" -- \
    test -r "$RELEASE/backend/dist/sub-store.bundle.js" ||
    fail "服务用户无法读取后端构建文件；请检查应用目录父级权限。"
runuser -u "$SERVICE_USER" -g "$SERVICE_GROUP" -- \
    test -r "$RELEASE/frontend/dist/index.html" ||
    fail "服务用户无法读取前端构建文件；请检查应用目录父级权限。"

if [[ -f "$ENV_FILE" ]]; then
    ENV_BACKUP="${ENV_FILE}.backup.$(date '+%Y%m%d%H%M%S')"
    cp -p -- "$ENV_FILE" "$ENV_BACKUP"
    chmod 0600 "$ENV_BACKUP"
fi
ENV_TMP="$(mktemp /etc/sub-store/.sub-store-env.XXXXXX)"
if [[ -f "$ENV_FILE" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
        key="${line%%=*}"
        case "$key" in
            SUB_STORE_BACKEND_API_PORT|SUB_STORE_BACKEND_API_HOST|\
            SUB_STORE_BACKEND_MERGE|SUB_STORE_FRONTEND_BACKEND_PATH|\
            SUB_STORE_FRONTEND_PATH|SUB_STORE_DATA_BASE_PATH)
                continue
                ;;
        esac
        printf '%s\n' "$line" >> "$ENV_TMP"
    done < "$ENV_FILE"
fi
{
    printf 'SUB_STORE_BACKEND_API_PORT=%s\n' "$PORT_NUMBER"
    printf 'SUB_STORE_BACKEND_API_HOST=%s\n' "$BIND_HOST"
    printf 'SUB_STORE_BACKEND_MERGE=true\n'
    printf 'SUB_STORE_FRONTEND_BACKEND_PATH=/api\n'
    printf 'SUB_STORE_FRONTEND_PATH=%s/current/frontend/dist\n' "$APP_ROOT"
    printf 'SUB_STORE_DATA_BASE_PATH=%s\n' "$DATA_DIR"
} >> "$ENV_TMP"
install -o root -g root -m 0600 "$ENV_TMP" "$ENV_FILE"
rm -f -- "$ENV_TMP"

if [[ -f "$UNIT_FILE" ]]; then
    cp -p -- "$UNIT_FILE" "${UNIT_FILE}.backup.$(date '+%Y%m%d%H%M%S')"
fi
cat > "$UNIT_FILE" <<EOF
[Unit]
Description=Sub-Store frontend and backend
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=$SERVICE_USER
Group=$SERVICE_GROUP
WorkingDirectory=$APP_ROOT/current/backend
EnvironmentFile=$ENV_FILE
ExecStart=$NODE_BIN $APP_ROOT/current/backend/dist/sub-store.bundle.js
Restart=on-failure
RestartSec=5s
TimeoutStopSec=30s
NoNewPrivileges=true
PrivateTmp=true
UMask=0027

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 "$UNIT_FILE"

NEXT_LINK="$APP_ROOT/.current.$$"
ln -s -- "$RELEASE" "$NEXT_LINK"
mv -Tf -- "$NEXT_LINK" "$APP_ROOT/current"

systemctl daemon-reload
systemctl enable "${SERVICE_NAME}.service"
if systemctl is-active --quiet "${SERVICE_NAME}.service"; then
    systemctl restart "${SERVICE_NAME}.service"
else
    systemctl start "${SERVICE_NAME}.service"
fi

if [[ "$BIND_HOST" == "::" || "$BIND_HOST" == "::1" ]]; then
    HEALTH_HOST="[::1]"
else
    HEALTH_HOST="127.0.0.1"
fi
READY=0
for _ in $(seq 1 30); do
    if systemctl is-active --quiet "${SERVICE_NAME}.service"; then
        if ! command -v curl >/dev/null 2>&1 ||
            curl --fail --silent --show-error --max-time 2 \
                "http://${HEALTH_HOST}:${PORT_NUMBER}/api/utils/env" >/dev/null 2>&1; then
            READY=1
            break
        fi
    fi
    sleep 1
done

if (( READY == 0 )); then
    printf '\n服务启动或健康检查失败，最近日志：\n' >&2
    systemctl status --no-pager "${SERVICE_NAME}.service" >&2 || true
    journalctl -u "${SERVICE_NAME}.service" --no-pager -n 50 >&2 || true
    fail "部署未通过健康检查。请检查日志后修复；当前 release：$RELEASE"
fi

printf '\n部署完成。\n'
printf 'Release：%s\n' "$RELEASE"
printf '服务：systemctl status %s.service\n' "$SERVICE_NAME"
printf '日志：journalctl -u %s.service -f\n' "$SERVICE_NAME"
printf '健康检查：http://%s:%s/api/utils/env\n' "$HEALTH_HOST" "$PORT_NUMBER"
if [[ "$BIND_HOST" == "127.0.0.1" || "$BIND_HOST" == "::1" ]]; then
    printf '当前仅监听本机，请配置 HTTPS 反向代理后从公网访问。\n'
else
    printf '服务使用明文 HTTP；公网部署前请配置 HTTPS 反向代理和防火墙。\n'
fi
