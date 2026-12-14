#!/usr/bin/env bash
# ====================================================
#  文件/目录交互式迁移工具 (支持本机及跨机)
#  - 跨机：rsync + 自动密钥管理 (无密钥自动用密码推公钥)
#  - 本机：调用 rsync 保持权限并显示进度
# ====================================================

GREEN='\033[0;32m'; RED='\033[0;31m'; YELLOW='\033[0;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

log()  { echo -e "${GREEN}✔ ${NC}$*"; }
warn() { echo -e "${YELLOW}! ${NC}$*"; }
err()  { echo -e "${RED}✘ ${NC}$*"; exit 1; }
info() { echo -e "${CYAN}i ${NC}$*"; }

echo -e "${CYAN}${BOLD}=============================================${NC}"
echo -e "${CYAN}${BOLD}       文件/目录交互式迁移工具 (rsync)${NC}"
echo -e "${CYAN}${BOLD}=============================================${NC}"
echo ""

# ── 环境检查 (基础包) ──────────────────────────────────────
SUDO=""
if [ "$(id -u)" -ne 0 ]; then
    command -v sudo &>/dev/null || err "当前非 root 且未安装 sudo，无法自动安装依赖，请用 root 运行或手动安装"
    SUDO="sudo"
fi

# 不同发行版包名不同：$1 为逻辑名 (rsync / ssh-client / sshpass)
install_pkg() {
    local name=$1 pkg
    warn "未检测到 ${name}，正在自动安装..."
    if command -v apt-get &>/dev/null; then
        case "$name" in ssh-client) pkg=openssh-client ;; *) pkg=$name ;; esac
        $SUDO apt-get update -qq && $SUDO apt-get install -y -qq "$pkg"
    elif command -v dnf &>/dev/null || command -v yum &>/dev/null; then
        local pm=yum; command -v dnf &>/dev/null && pm=dnf
        case "$name" in ssh-client) pkg=openssh-clients ;; *) pkg=$name ;; esac
        # sshpass 在 RHEL/CentOS 系位于 EPEL
        [ "$name" = "sshpass" ] && $SUDO $pm install -y epel-release &>/dev/null
        $SUDO $pm install -y "$pkg"
    elif command -v apk &>/dev/null; then
        case "$name" in ssh-client) pkg=openssh-client ;; *) pkg=$name ;; esac
        $SUDO apk add -q "$pkg"
    else
        err "无法自动安装 ${name}，请手动安装后重试"
    fi
    command -v "${name/ssh-client/ssh}" &>/dev/null || err "${name} 安装失败，请手动安装后重试"
}

command -v rsync &>/dev/null || install_pkg rsync

# 展开用户输入里的 ~
expand_tilde() {
    case "$1" in
        "~")   echo "$HOME" ;;
        "~/"*) echo "$HOME/${1#\~/}" ;;
        *)     echo "$1" ;;
    esac
}

# 询问源路径，设置 LOCAL_PATH（规整后）与 SRC_ARG（传给 rsync 的参数）
ask_source() {
    read -rp "$1" LOCAL_PATH
    LOCAL_PATH=$(expand_tilde "$LOCAL_PATH")
    [ -n "$LOCAL_PATH" ] || err "源路径不能为空"
    [ -e "$LOCAL_PATH" ] || err "源路径不存在：$LOCAL_PATH"
    # 去掉末尾多余的 /（根目录除外），由下面的选项统一决定语义
    while [ "${#LOCAL_PATH}" -gt 1 ] && [ "${LOCAL_PATH%/}" != "$LOCAL_PATH" ]; do
        LOCAL_PATH="${LOCAL_PATH%/}"
    done
    SRC_ARG="$LOCAL_PATH"
    if [ -d "$LOCAL_PATH" ]; then
        info "源是目录：默认会在目标下创建同名目录（$(basename "$LOCAL_PATH")/）"
        read -rp "改为只同步目录【内的内容】，不创建同名目录？[y/N]: " C
        case "$C" in [yY]*) SRC_ARG="${LOCAL_PATH}/" ;; esac
    fi
}

# ── 选择操作模式 ────────────────────────────────────────────
echo "请选择迁移模式："
echo "  1) 跨机传输 (推送到远程 VPS)"
echo "  2) 本机迁移 (本机目录到目录)"
read -rp "请输入选项 [默认 1]: " OP_MODE
OP_MODE=${OP_MODE:-1}
echo ""

# ==========================================================
#  模式 2：本机迁移
# ==========================================================
if [ "$OP_MODE" = "2" ]; then
    info "已选择：本机迁移"
    echo ""

    ask_source "本地源路径（文件或目录，必填）: "

    info "目标路径规则：源为目录时，目标视为目录；源为文件时，以 / 结尾或已存在的目录视为目录，否则视为目标文件名"
    read -rp "本地目标路径（必填）: " DEST_PATH
    DEST_PATH=$(expand_tilde "$DEST_PATH")
    [ -n "$DEST_PATH" ] || err "目标路径不能为空"

    # 判断目标是“目录”还是“文件名”
    DEST_IS_DIR=0
    if [ -d "$LOCAL_PATH" ]; then
        DEST_IS_DIR=1
    else
        case "$DEST_PATH" in
            */) DEST_IS_DIR=1 ;;
            *)  [ -d "$DEST_PATH" ] && DEST_IS_DIR=1 ;;
        esac
    fi

    # 防止把目录复制进它自己内部（递归）
    if [ -d "$LOCAL_PATH" ]; then
        SRC_ABS=$(realpath "$LOCAL_PATH" 2>/dev/null || echo "$LOCAL_PATH")
        DEST_ABS=$(realpath -m "$DEST_PATH" 2>/dev/null || echo "$DEST_PATH")
        case "${DEST_ABS%/}/" in
            "${SRC_ABS%/}"/*) err "目标位于源目录内部（${DEST_ABS}），会造成递归复制，已中止" ;;
        esac
    fi

    # 创建目标目录（或目标文件所在的父目录）
    if [ "$DEST_IS_DIR" -eq 1 ]; then
        mkdir -p -- "$DEST_PATH" || err "无法创建目标目录：$DEST_PATH"
    else
        mkdir -p -- "$(dirname -- "$DEST_PATH")" || err "无法创建目标父目录"
    fi

    echo ""
    echo -e "${GREEN}${BOLD}🚀 开始本机迁移${NC}"
    info "  源：$SRC_ARG"
    info "  目标：$DEST_PATH"
    echo ""

    # 本机拷贝不需要 -z 压缩
    rsync -avP -- "${SRC_ARG}" "${DEST_PATH}"
    RSYNC_EXIT=$?

    echo ""
    echo -e "${CYAN}${BOLD}=============================================${NC}"
    if [ "${RSYNC_EXIT}" -eq 0 ]; then
        log "本机迁移成功完成！"
    else
        err "迁移失败（退出码：${RSYNC_EXIT}），请检查权限或磁盘空间。"
    fi
    echo -e "${CYAN}${BOLD}=============================================${NC}"
    exit "${RSYNC_EXIT}"
fi

# ==========================================================
#  模式 1：跨机传输
# ==========================================================
info "已选择：跨机传输 (推送到远程 VPS)"
command -v ssh &>/dev/null || install_pkg ssh-client
command -v ssh-keygen &>/dev/null || err "未找到 ssh-keygen，请安装 OpenSSH 客户端"
log "跨机环境检查通过"
echo ""

# ── 收集参数 ──
ask_source "本地路径（文件或目录，必填）: "

read -rp "目标 VPS IP（必填，IPv6 直接写地址即可）: " REMOTE_IP
[ -z "$REMOTE_IP" ] && err "IP 不能为空"
REMOTE_IP=${REMOTE_IP#[}; REMOTE_IP=${REMOTE_IP%]}   # 容忍用户自带方括号

read -rp "SSH 端口 [默认 22]: " REMOTE_PORT
REMOTE_PORT=${REMOTE_PORT:-22}
[[ "$REMOTE_PORT" =~ ^[0-9]+$ ]] || err "端口必须是数字"

read -rp "登录用户 [默认 root]: " REMOTE_USER
REMOTE_USER=${REMOTE_USER:-root}

read -rp "远程保存路径（必填，如 /root/ ，路径可含空格）: " REMOTE_PATH
[ -z "$REMOTE_PATH" ] && err "远程路径不能为空"

read -rp "启用压缩传输 -z？(已压缩的文件/视频建议选 n) [Y/n]: " ZIP
case "$ZIP" in [nN]*) RSYNC_FLAGS="-avP" ;; *) RSYNC_FLAGS="-avzP" ;; esac

echo ""

# IPv6 在 rsync 目标里需要方括号，ssh 命令里不需要
RSYNC_HOST="$REMOTE_IP"
[[ "$REMOTE_IP" == *:* ]] && RSYNC_HOST="[${REMOTE_IP}]"

# ── SSH 参数（保留默认 known_hosts；首次连接自动记录指纹，指纹变化则拒绝）──
SSH_DIR="$HOME/.ssh"
mkdir -p "$SSH_DIR" && chmod 700 "$SSH_DIR"
if [ -n "${SUDO_USER:-}" ] && [ "$(id -u)" -eq 0 ]; then
    warn "当前通过 sudo 运行，将使用 root 的密钥目录：$SSH_DIR（而非 ${SUDO_USER} 的）"
fi

SSH_OPTS=(-p "$REMOTE_PORT" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8)
SSH_TARGET="${REMOTE_USER}@${REMOTE_IP}"
KEY_OK=0

# 找本机已有的公钥（优先 ed25519，其次 rsa、ecdsa）
PUBKEY_FILE=""
for f in "$SSH_DIR/id_ed25519.pub" "$SSH_DIR/id_rsa.pub" "$SSH_DIR/id_ecdsa.pub"; do
    [ -f "$f" ] && PUBKEY_FILE="$f" && break
done

# 测试是否已经可以密钥登录，并区分“网络问题”与“密钥未授权”
SSH_OUT=$(ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$SSH_TARGET" "echo ok" 2>&1)
SSH_RC=$?
if [ "$SSH_RC" -eq 0 ]; then
    KEY_OK=1
    log "已检测到可用密钥，直接走密钥登录"
elif echo "$SSH_OUT" | grep -qiE "host key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED"; then
    err "目标机指纹与 known_hosts 记录不一致（可能重装系统，也可能是中间人）。确认无误后执行：ssh-keygen -R ${REMOTE_IP}"
elif echo "$SSH_OUT" | grep -qi "permission denied"; then
    : # 能连上，只是密钥未授权 → 走推公钥流程
else
    err "无法连接到 ${REMOTE_IP}:${REMOTE_PORT}：$(echo "$SSH_OUT" | tail -n 1)"
fi

if [ "$KEY_OK" -eq 0 ]; then
    info "未找到可用密钥，将用密码把公钥推到目标机（仅需一次）"
    echo ""

    # 没有公钥就生成一对
    if [ -z "$PUBKEY_FILE" ]; then
        info "本机无 SSH 密钥，自动生成 ed25519 密钥对..."
        ssh-keygen -t ed25519 -N "" -f "$SSH_DIR/id_ed25519" -C "vps-send-$(hostname)" \
            || err "密钥生成失败"
        PUBKEY_FILE="$SSH_DIR/id_ed25519.pub"
        log "密钥已生成：$PUBKEY_FILE"
    else
        info "使用现有公钥：$PUBKEY_FILE"
    fi

    PUBKEY_CONTENT=$(cat "$PUBKEY_FILE")
    echo ""

    # 推公钥需要密码 → sshpass
    command -v sshpass &>/dev/null || install_pkg sshpass

    read -s -rp "输入 ${REMOTE_USER}@${REMOTE_IP} 的密码（仅此一次）: " REMOTE_PASS
    echo ""
    echo ""

    info "推送公钥到目标机..."
    export SSHPASS="${REMOTE_PASS}"

    # 公钥通过 stdin 传入，避免引号注入；仅在不存在时追加，不改动已有内容
    if printf '%s\n' "$PUBKEY_CONTENT" | sshpass -e ssh "${SSH_OPTS[@]}" -o PubkeyAuthentication=no "$SSH_TARGET" '
        set -e
        read -r KEY
        mkdir -p ~/.ssh && chmod 700 ~/.ssh
        touch ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys
        # 文件末尾没有换行时先补一个，防止与上一条密钥粘连
        [ -s ~/.ssh/authorized_keys ] && [ -n "$(tail -c1 ~/.ssh/authorized_keys)" ] && echo >> ~/.ssh/authorized_keys
        grep -qxF "$KEY" ~/.ssh/authorized_keys || echo "$KEY" >> ~/.ssh/authorized_keys
    '; then
        log "公钥推送成功"
    else
        unset SSHPASS REMOTE_PASS
        err "公钥推送失败（密码错误，或目标机未开放密码登录），请检查后重试"
    fi
    unset SSHPASS REMOTE_PASS

    # 验证密钥是否生效
    info "验证密钥登录..."
    if ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$SSH_TARGET" "echo ok" &>/dev/null; then
        log "密钥登录验证通过 ✓"
    else
        warn "密钥验证失败，可能目标机未开启 PubkeyAuthentication"
        warn "请在目标机 /etc/ssh/sshd_config 确认："
        warn "  PubkeyAuthentication yes"
        warn "  AuthorizedKeysFile .ssh/authorized_keys"
        warn "然后重启 SSH 服务（Debian/Ubuntu 为 ssh，其它多为 sshd）"
        err "迁移中止"
    fi
fi

# ── 检查远程是否安装了 rsync ──
info "检查远程 rsync..."
if ! ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$SSH_TARGET" "command -v rsync >/dev/null 2>&1"; then
    warn "目标机未安装 rsync，请先在目标机安装："
    warn "  Debian/Ubuntu: apt-get install -y rsync"
    warn "  CentOS/RHEL:   yum install -y rsync"
    warn "  Alpine:        apk add rsync"
    err "迁移中止"
fi
log "远程 rsync 可用"

# 路径含空格：优先使用 --protect-args（若本机 rsync 支持）
RSYNC_EXTRA=()
rsync --help 2>&1 | grep -q -- '--protect-args' && RSYNC_EXTRA+=(--protect-args)

# ── 执行 rsync 传输 ──
echo ""
echo -e "${GREEN}${BOLD}🚀 开始跨机推送${NC}"
info "  本地：$SRC_ARG"
info "  目标：${REMOTE_USER}@${REMOTE_IP}:${REMOTE_PATH}  (端口 ${REMOTE_PORT})"
echo ""

rsync "$RSYNC_FLAGS" "${RSYNC_EXTRA[@]}" \
    -e "ssh -p ${REMOTE_PORT} -o StrictHostKeyChecking=accept-new" \
    -- "${SRC_ARG}" \
    "${REMOTE_USER}@${RSYNC_HOST}:${REMOTE_PATH}"
RSYNC_EXIT=$?

echo ""
echo -e "${CYAN}${BOLD}=============================================${NC}"
if [ "${RSYNC_EXIT}" -eq 0 ]; then
    log "跨机传输成功完成！"
    echo ""
    info "下次推送到同一台机器直接运行脚本即可，无需再输密码"
    echo ""
    info "如需关闭目标机的密码登录（推荐），请务必按顺序操作，避免把自己锁在门外："
    echo "  1) 另开一个终端，确认密钥登录可用： ssh -p ${REMOTE_PORT} ${REMOTE_USER}@${REMOTE_IP}"
    echo "  2) 在目标机编辑 /etc/ssh/sshd_config，设置 PasswordAuthentication no"
    echo "     （同时检查 /etc/ssh/sshd_config.d/*.conf，里面可能有覆盖项，如 50-cloud-init.conf）"
    echo "  3) 用 sshd -T | grep -i passwordauthentication 确认已生效为 no"
    echo "  4) 重启服务：Debian/Ubuntu 用 systemctl restart ssh，其它发行版用 systemctl restart sshd"
    echo "  5) 保留原终端不要关，再开新终端验证能登录后再收工"
    echo ""
else
    err "传输失败（退出码：${RSYNC_EXIT}），可能原因：网络中断、远程路径无权限、磁盘空间不足"
fi
echo -e "${CYAN}${BOLD}=============================================${NC}"
exit "${RSYNC_EXIT}"
