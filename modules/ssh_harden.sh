#!/bin/bash
# SSH 安全加固模块（密钥管理 + 关闭密码登录 + 端口管理）
#
# 设计要点：
#  - 所有改动写在 sshd_config 顶部的受管区块 (# BEGIN vps-harden:xxx)，
#    不再用 sed 改写系统/云厂商的配置文件（sshd 同一选项先出现者生效，放最前面即可覆盖）
#  - 每次改动前做带时间戳的快照 (sshd_config + sshd_config.d)，失败回滚到“本次操作之前”
#  - 高风险操作带“失联自动回滚”：限时内没有在新窗口确认登录成功，自动恢复旧配置
#  - 用 sshd -T 校验实际生效值，而不是只看文本
#  - 可独立运行；若存在公共库 common.sh 则优先使用

# ---------- 0. 权限检查 ----------
if [ "$(id -u)" -ne 0 ]; then
    printf "\033[31m✘ 错误：请使用 root 权限执行此脚本 (可以先使用 sudo -i 切换)\033[0m\n"
    exit 1
fi

# ---------- 1. 公共函数库（可选）与颜色回退 ----------
if [ -z "$VPS_COMMON_LOADED" ]; then
    # shellcheck disable=SC1091
    source /usr/local/share/vn_modules/common.sh 2>/dev/null
fi
RED=${RED:-'\033[0;31m'}
GREEN=${GREEN:-'\033[0;32m'}
YELLOW=${YELLOW:-'\033[0;33m'}
BLUE=${BLUE:-'\033[0;34m'}
NC=${NC:-'\033[0m'}
declare -F detect_os >/dev/null && detect_os
declare -F check_dependencies >/dev/null && check_dependencies

# ---------- 2. 全局变量 ----------
SSH_CONF="${SSH_CONF:-/etc/ssh/sshd_config}"
SSH_CONF_D="$(dirname "$SSH_CONF")/sshd_config.d"
BACKUP_ROOT="$(dirname "$SSH_CONF")/.vps-harden-backups"
SOCKET_DROPIN="/etc/systemd/system/ssh.socket.d/vps-harden.conf"
# authorized_keys 中“有效公钥行”的判定（允许行首带 options，排除注释）
KEY_RE='^[[:space:]]*([^#[:space:]].*[[:space:]])?(ssh-ed25519|ssh-rsa|ecdsa-sha2-[a-z0-9]+|sk-[a-z0-9@.-]+)[[:space:]]+AAAA[A-Za-z0-9+/=]+'

SSHD_BIN=$(command -v sshd 2>/dev/null)
if [ -z "$SSHD_BIN" ]; then
    for _p in /usr/sbin/sshd /usr/local/sbin/sshd; do
        [ -x "$_p" ] && SSHD_BIN=$_p && break
    done
fi
if [ ! -x "$SSHD_BIN" ]; then
    printf "${RED}✘ 未找到 sshd，请先安装 openssh-server${NC}\n"; exit 1
fi
if ! command -v ssh-keygen &>/dev/null; then
    printf "${RED}✘ 未找到 ssh-keygen，请先安装 OpenSSH 客户端${NC}\n"; exit 1
fi
if [ ! -f "$SSH_CONF" ]; then
    printf "${RED}✘ 未找到 %s${NC}\n" "$SSH_CONF"; exit 1
fi

# ---------- 3. 通用小工具 ----------
pause()    { read -r -p "按回车键继续..." _dummy; }
yesno()    { local a; read -r -p "$1 [y/N]: " a; [[ $a =~ ^[Yy]$ ]]; }
yesno_y()  { local a; read -r -p "$1 [Y/n]: " a; [[ ! $a =~ ^[Nn]$ ]]; }
msg_ok()   { printf "${GREEN}%s${NC}\n" "$*"; }
msg_warn() { printf "${YELLOW}%s${NC}\n" "$*"; }
msg_err()  { printf "${RED}%s${NC}\n" "$*"; }

expand_tilde() {
    case "$1" in
        "~")   echo "$HOME" ;;
        "~/"*) echo "$HOME/${1#\~/}" ;;
        *)     echo "$1" ;;
    esac
}

# ---------- 4. sshd 实际生效值 (sshd -T) ----------
ensure_privsep_dir() { [ -d /run/sshd ] || mkdir -p /run/sshd 2>/dev/null && chmod 0755 /run/sshd 2>/dev/null; }
sshd_T() { ensure_privsep_dir; "$SSHD_BIN" -T -f "$SSH_CONF" 2>/dev/null; }
eff()    { sshd_T | awk -v k="$1" '$1==k {print $2; exit}'; }

current_ports() {
    local p
    p=$(sshd_T | awk '$1=="port"{print $2}')
    if [ -z "$p" ] && declare -F get_ssh_port >/dev/null; then p=$(get_ssh_port); fi
    echo "${p:-22}"
}
refresh_port() { SSH_PORT=$(current_ports | head -n1); }

validate_config() {
    local out
    ensure_privsep_dir
    if ! out=$("$SSHD_BIN" -t -f "$SSH_CONF" 2>&1); then
        printf "${RED}✘ sshd 配置检查未通过：${NC}\n%s\n" "$out"
        return 1
    fi
    return 0
}

port_listening() {
    command -v ss &>/dev/null || return 1
    ss -tln 2>/dev/null | awk 'NR>1{print $4}' | grep -qE "[:.]$1\$"
}

# 等待所有端口开始监听（最多 5 秒）；没有 ss 时无法验证，视为通过
wait_ports() {
    command -v ss &>/dev/null || return 0
    local i p ok
    for i in 1 2 3 4 5; do
        ok=1
        for p in "$@"; do port_listening "$p" || ok=0; done
        [ "$ok" -eq 1 ] && return 0
        sleep 1
    done
    return 1
}

is_socket_mode() { systemctl is-active --quiet ssh.socket 2>/dev/null; }

# ---------- 5. 目标用户与授权文件 ----------
TARGET_USER=root
TARGET_HOME=/root
TARGET_GROUP=root
AUTH_KEYS=/root/.ssh/authorized_keys

user_auth_file() {
    local pat
    pat=$(eff authorizedkeysfile)
    pat=${pat:-.ssh/authorized_keys}
    pat=${pat//\%h/$TARGET_HOME}
    pat=${pat//\%u/$TARGET_USER}
    pat=${pat//\%\%/%}
    [[ $pat == /* ]] || pat="$TARGET_HOME/$pat"
    echo "$pat"
}

set_target_user() {
    local entry
    entry=$(getent passwd "$1") || return 1
    TARGET_USER=$1
    TARGET_HOME=$(echo "$entry" | cut -d: -f6)
    TARGET_GROUP=$(id -gn "$1" 2>/dev/null || echo "$1")
    AUTH_KEYS=$(user_auth_file)
}

ensure_auth_file() {
    local d
    d=$(dirname "$AUTH_KEYS")
    if [ "$d" = "$TARGET_HOME/.ssh" ]; then
        mkdir -p "$d" && chmod 700 "$d" && chown "$TARGET_USER:$TARGET_GROUP" "$d"
    else
        mkdir -p "$d"
    fi
    touch "$AUTH_KEYS" && chmod 600 "$AUTH_KEYS" && chown "$TARGET_USER:$TARGET_GROUP" "$AUTH_KEYS"
}

# 有效公钥数量（注意：grep -c 无匹配时已输出 0，不能再 || echo 0）
count_valid_keys() {
    local f=${1:-$AUTH_KEYS} n
    [ -s "$f" ] || { echo 0; return; }
    n=$(grep -Ec "$KEY_RE" "$f" 2>/dev/null)
    echo "${n:-0}"
}

key_blob() { awk '{for(i=1;i<=NF;i++) if($i ~ /^AAAA/){print $i; exit}}' <<<"$1"; }

valid_pubkey() {
    local t rc
    t=$(mktemp) || return 1
    printf '%s\n' "$1" > "$t"
    ssh-keygen -l -f "$t" >/dev/null 2>&1
    rc=$?
    rm -f "$t"
    return $rc
}

append_key() {
    ensure_auth_file || return 1
    # 末尾没有换行时先补一个，防止与上一条密钥粘连
    if [ -s "$AUTH_KEYS" ] && [ -n "$(tail -c1 "$AUTH_KEYS")" ]; then echo >> "$AUTH_KEYS"; fi
    printf '%s\n' "$1" >> "$AUTH_KEYS"
}

# 逐行校验并添加；返回 0 表示至少新增了一条
add_pubkey_text() {
    local text line blob added=0 skipped=0 bad=0
    text=$(printf '%s' "$1" | tr -d '\r')
    while IFS= read -r line; do
        [[ -z "${line// }" || $line =~ ^[[:space:]]*# ]] && continue
        if ! valid_pubkey "$line"; then bad=$((bad+1)); continue; fi
        blob=$(key_blob "$line")
        if grep -qF -- "$blob" "$AUTH_KEYS" 2>/dev/null; then
            skipped=$((skipped+1))
        else
            append_key "$line" && added=$((added+1))
        fi
    done <<<"$text"
    [ "$added" -gt 0 ]   && msg_ok "已添加 ${added} 条公钥到 ${AUTH_KEYS}"
    [ "$skipped" -gt 0 ] && msg_warn "${skipped} 条公钥已存在，已跳过"
    [ "$bad" -gt 0 ]     && msg_err "${bad} 行不是有效的公钥，已忽略"
    [ "$added" -gt 0 ]
}

show_keys() {
    local n=0 line t
    t=$(mktemp)
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n+1))
        [[ -z "${line// }" || $line =~ ^[[:space:]]*# ]] && continue
        printf '%s\n' "$line" > "$t"
        printf '%3d  %s\n' "$n" "$(ssh-keygen -l -f "$t" 2>/dev/null || echo "[无法解析] ${line:0:60}...")"
    done < "$AUTH_KEYS"
    rm -f "$t"
}

# ---------- 6. 快照 / 回滚 / 失联保护 ----------
SNAP_DIR=""

prune_backups() {
    ls -1dt "$BACKUP_ROOT"/*/ 2>/dev/null | tail -n +21 | while IFS= read -r d; do rm -rf -- "$d"; done
}

snapshot() {
    SNAP_DIR="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)-$$"
    mkdir -p "$SNAP_DIR" && chmod 700 "$BACKUP_ROOT" "$SNAP_DIR" || return 1
    cp -a "$SSH_CONF" "$SNAP_DIR/sshd_config" || return 1
    if [ -d "$SSH_CONF_D" ]; then cp -a "$SSH_CONF_D" "$SNAP_DIR/sshd_config.d" || return 1; fi
    if [ -f "$SOCKET_DROPIN" ]; then cp -a "$SOCKET_DROPIN" "$SNAP_DIR/socket_dropin.orig"; fi
    prune_backups
    return 0
}

restart_sshd() {
    if systemctl restart ssh 2>/dev/null; then return 0
    elif systemctl restart sshd 2>/dev/null; then return 0
    elif service ssh restart 2>/dev/null; then return 0
    elif service sshd restart 2>/dev/null; then return 0
    elif /etc/init.d/ssh restart 2>/dev/null; then return 0
    fi
    return 1
}

# 仅恢复配置文件（尚未重启时使用）
restore_files() {
    local snap=$1
    cp -a "$snap/sshd_config" "$SSH_CONF" || return 1
    if [ -d "$snap/sshd_config.d" ]; then
        rm -rf "${SSH_CONF_D:?}"
        cp -a "$snap/sshd_config.d" "$SSH_CONF_D"
    fi
}

# 恢复配置并重启服务（含 socket 激活的端口配置）
restore_snapshot() {
    local snap=$1
    restore_files "$snap" || return 1
    if [ -f "$SOCKET_DROPIN" ] || [ -f "$snap/socket_dropin.orig" ]; then
        if [ -f "$snap/socket_dropin.orig" ]; then
            cp -a "$snap/socket_dropin.orig" "$SOCKET_DROPIN"
        else
            rm -f "$SOCKET_DROPIN"
        fi
        systemctl daemon-reload 2>/dev/null
        systemctl restart ssh.socket 2>/dev/null
    fi
    restart_sshd
}

# 后台“定时炸弹”：即使当前会话断开，超时后也会自动回滚
start_watchdog() {
    local snap=$1 secs=$2 code body
    code="$(declare -f restart_sshd restore_files restore_snapshot)"
    body='echo $$ > "$5/watchdog.pid"; SSH_CONF=$1; SSH_CONF_D=$2; SOCKET_DROPIN=$3; sleep "$4"; restore_snapshot "$5"; touch "$5/rolled_back"'
    setsid bash -c "$code"$'\n'"$body" _ "$SSH_CONF" "$SSH_CONF_D" "$SOCKET_DROPIN" "$secs" "$snap" </dev/null >/dev/null 2>&1 &
}

cancel_watchdog() {
    local pf="$1/watchdog.pid" pid
    if [ -f "$pf" ]; then
        pid=$(cat "$pf")
        kill -- "-$pid" 2>/dev/null || kill "$pid" 2>/dev/null
        rm -f "$pf"
    fi
}

print_test_hint() {
    printf "${YELLOW}请【保持当前窗口不要关闭】，另开一个终端测试（强制只用密钥）：${NC}\n"
    printf "  ssh -p %s -o PreferredAuthentications=publickey -o PasswordAuthentication=no %s@<服务器IP>\n" "$1" "$TARGET_USER"
}

# 返回 0 = 用户确认保留；返回 1 = 已回滚
confirm_or_rollback() {
    local snap=$1 secs=$2 ans=""
    read -r -t "$secs" -p "测试成功请输入 OK 并回车保留；输入其它内容或 ${secs} 秒内无操作将自动回滚: " ans
    echo ""
    if [ -f "$snap/rolled_back" ]; then
        msg_warn "已超时，后台保护已自动回滚到修改前的配置。"
        return 1
    fi
    if [[ ${ans^^} == OK ]]; then
        cancel_watchdog "$snap"
        return 0
    fi
    cancel_watchdog "$snap"
    msg_warn "未确认，正在回滚到修改前的配置..."
    restore_snapshot "$snap" && msg_ok "已回滚。" || msg_err "回滚时重启 SSH 失败，请手动检查！"
    return 1
}

# ---------- 7. 受管区块（写在 sshd_config 最顶部）----------
strip_block() {
    local name=$1 tmp
    tmp=$(mktemp)
    awk -v b="# BEGIN vps-harden:$name" -v e="# END vps-harden:$name" '
        $0==b {skip=1; next}
        $0==e {skip=0; next}
        !skip {print}' "$SSH_CONF" > "$tmp" && cat "$tmp" > "$SSH_CONF"
    rm -f "$tmp"
}

# 用法: put_block <name> <<EOF ...内容... EOF
put_block() {
    local name=$1 tmp
    strip_block "$name"
    tmp=$(mktemp)
    {
        echo "# BEGIN vps-harden:$name"
        cat
        echo "# END vps-harden:$name"
        cat "$SSH_CONF"
    } > "$tmp" && cat "$tmp" > "$SSH_CONF"
    rm -f "$tmp"
}

# Port 是累加的（不是先到先得），所以要把其它位置的 Port 行注释掉
neutralize_ports() {
    local f
    for f in "$SSH_CONF" "$SSH_CONF_D"/*.conf; do
        [ -f "$f" ] || continue
        sed -i -E 's/^([[:space:]]*)([Pp][Oo][Rr][Tt])([[:space:]=]+[0-9]+)/\1#vps-harden-off# \2\3/' "$f"
    done
}

apply_ports() {
    local p
    strip_block ports
    neutralize_ports
    { for p in "$@"; do echo "Port $p"; done; } | put_block ports
}

apply_socket_ports() {
    local p
    mkdir -p "$(dirname "$SOCKET_DROPIN")"
    {
        echo "[Socket]"
        echo "ListenStream="
        for p in "$@"; do echo "ListenStream=$p"; done
    } > "$SOCKET_DROPIN"
    systemctl daemon-reload && systemctl restart ssh.socket && { systemctl restart ssh 2>/dev/null; true; }
}

reload_ports() {
    if is_socket_mode; then apply_socket_ports "$@"; else restart_sshd; fi
}

# ---------- 8. 防火墙 / SELinux 辅助 ----------
open_firewall_port() {
    local p=$1
    if command -v ufw &>/dev/null && LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then
        if yesno_y "检测到 ufw 已启用，是否放行 ${p}/tcp？"; then ufw allow "${p}/tcp"; fi
    elif command -v firewall-cmd &>/dev/null && firewall-cmd --state &>/dev/null; then
        if yesno_y "检测到 firewalld 已启用，是否放行 ${p}/tcp？"; then
            firewall-cmd --permanent --add-port="${p}/tcp" && firewall-cmd --reload
        fi
    else
        msg_warn "未检测到 ufw/firewalld。若使用 iptables/nftables 或云厂商安全组，请自行放行 ${p}/tcp"
    fi
}

selinux_allow_port() {
    command -v getenforce &>/dev/null || return 0
    [ "$(getenforce 2>/dev/null)" = "Enforcing" ] || return 0
    if command -v semanage &>/dev/null; then
        if semanage port -a -t ssh_port_t -p tcp "$1" 2>/dev/null || semanage port -m -t ssh_port_t -p tcp "$1" 2>/dev/null; then
            msg_ok "SELinux：已允许 sshd 使用端口 $1"
            return 0
        fi
    fi
    msg_warn "SELinux 为 Enforcing，且无法自动放行端口 $1（缺少 semanage 或执行失败）。"
    msg_warn "  请先执行：semanage port -a -t ssh_port_t -p tcp $1  （包名通常为 policycoreutils-python-utils）"
    yesno "仍要继续？（不处理可能导致 sshd 无法监听新端口）"
}

# ---------- 9. 功能：生成密钥对 ----------
generate_key() {
    printf "${BLUE}===== 生成 SSH 密钥对 =====${NC}\n"
    printf "密钥类型: 1. RSA (4096)   2. Ed25519 (推荐)\n"
    local key_type key_path key_comment ans
    local pass_opt=(-N "")
    read -r -p "请选择 [1-2，默认2]: " key_type
    key_type=${key_type:-2}

    read -r -p "密钥保存路径 (默认 ~/.ssh/vps_key): " key_path
    key_path=$(expand_tilde "${key_path:-~/.ssh/vps_key}")

    read -r -p "密钥备注 (默认 vps@$(hostname)): " key_comment
    key_comment=${key_comment:-vps@$(hostname)}

    if [ -e "$key_path" ]; then
        yesno "文件已存在，是否覆盖？" || return
        rm -f "$key_path" "${key_path}.pub"
    fi
    if yesno "是否为私钥设置口令（更安全，但每次使用需输入）？"; then pass_opt=(); fi

    mkdir -p "$(dirname "$key_path")"
    case $key_type in
        1) ssh-keygen -t rsa -b 4096 -f "$key_path" -C "$key_comment" "${pass_opt[@]}" ;;
        *) ssh-keygen -t ed25519 -f "$key_path" -C "$key_comment" "${pass_opt[@]}" ;;
    esac || { msg_err "✘ 密钥生成失败"; pause; return; }

    echo ""
    msg_ok "密钥对已生成:"
    printf "  私钥: %s\n  公钥: %s.pub\n\n" "$key_path" "$key_path"
    printf "${GREEN}========== 公钥内容 ==========${NC}\n"
    cat "${key_path}.pub"
    printf "${GREEN}========== 公钥结束 ==========${NC}\n\n"

    if yesno_y "是否把这把公钥加入用户 ${TARGET_USER} 的授权列表？"; then
        add_pubkey_text "$(cat "${key_path}.pub")"
    fi

    if yesno_y "是否在屏幕显示私钥，以便复制保存到本地？（屏幕/滚动记录会留存内容，请注意环境安全）"; then
        printf "${YELLOW}========== 私钥内容 (请妥善保管，不要泄露) ==========${NC}\n"
        printf "${RED}"; cat "$key_path"; printf "${NC}"
        printf "${YELLOW}========== 私钥结束 ==========${NC}\n\n"
    fi

    msg_warn "提示：请把私钥保存到本地，登录测试成功后应删除服务器上的私钥文件。"
    if yesno "现在删除服务器上的私钥文件吗？（请先确认已保存到本地！）"; then
        if command -v shred &>/dev/null; then shred -u "$key_path"; else rm -f "$key_path"; fi
        msg_ok "服务器上的私钥已删除（公钥保留）。"
    fi
    pause
}

# ---------- 10. 功能：添加公钥 ----------
add_pubkey_local() {
    printf "${BLUE}===== 添加公钥到 %s =====${NC}\n" "$TARGET_USER"
    echo "可添加的公钥来源:"
    echo "1. 粘贴公钥内容"
    echo "2. 从文件读取"
    echo "3. 从本机 ~/.ssh/*.pub 中选择"
    echo "0. 返回"
    local src_choice pubkey="" pubkey_path pubs=() i pick
    read -r -p "选择: " src_choice

    case $src_choice in
        1)
            printf "请粘贴公钥内容（可多行，每行一条），粘贴后按 Ctrl+D 结束:\n"
            pubkey=$(cat)
            ;;
        2)
            read -r -p "输入公钥文件路径: " pubkey_path
            pubkey_path=$(expand_tilde "$pubkey_path")
            if [ -f "$pubkey_path" ]; then
                pubkey=$(cat "$pubkey_path")
            else
                msg_err "文件不存在"; pause; return
            fi
            ;;
        3)
            mapfile -t pubs < <(ls -1 "$HOME"/.ssh/*.pub 2>/dev/null)
            if [ "${#pubs[@]}" -eq 0 ]; then
                msg_err "未找到 ~/.ssh/*.pub"; pause; return
            fi
            for i in "${!pubs[@]}"; do printf "  %d) %s\n" "$((i+1))" "${pubs[$i]}"; done
            read -r -p "选择编号: " pick
            if ! [[ $pick =~ ^[0-9]+$ ]] || [ "$pick" -lt 1 ] || [ "$pick" -gt "${#pubs[@]}" ]; then
                msg_err "无效选择"; pause; return
            fi
            pubkey=$(cat "${pubs[$((pick-1))]}")
            ;;
        0) return ;;
        *) msg_err "无效选项"; pause; return ;;
    esac

    add_pubkey_text "$pubkey" || true
    pause
}

# ---------- 11. 功能：关闭 / 开启密码登录 ----------
disable_password_auth() {
    msg_err "⚠ 警告：关闭密码登录后，只能通过密钥登录！"
    echo ""

    local keys permit snap
    keys=$(count_valid_keys "$AUTH_KEYS")
    if [ "$keys" -eq 0 ]; then
        msg_err "✘ 错误：用户 ${TARGET_USER} 的授权文件 (${AUTH_KEYS}) 中没有任何有效公钥！"
        echo "   请先使用菜单选项 2 添加公钥（或用 vps-rsync.sh 推送公钥）。"
        pause; return
    fi
    printf "${GREEN}用户 %s 检测到 %d 个有效公钥 (%s)。${NC}\n" "$TARGET_USER" "$keys" "$AUTH_KEYS"

    permit=$(eff permitrootlogin)
    if [ "$TARGET_USER" = "root" ]; then
        case $permit in
            no)
                msg_err "✘ PermitRootLogin 当前为 no：root 无法登录，关闭密码后你将被锁在外面。"
                echo "   请先改用普通用户的密钥（菜单 11 切换用户），或调整 PermitRootLogin 后再来。"
                pause; return ;;
            forced-commands-only)
                msg_warn "! PermitRootLogin 为 forced-commands-only，root 的普通密钥登录会被拒绝。"
                yesno "仍要继续？" || return ;;
        esac
    fi

    if [ "$(eff passwordauthentication)" = "no" ]; then
        msg_ok "当前生效的 PasswordAuthentication 已经是 no，无需修改。"
        pause; return
    fi

    yesno "是否继续？（建议已用密钥成功登录过一次）" || return

    snapshot || { msg_err "✘ 无法创建备份，已中止"; pause; return; }
    snap=$SNAP_DIR

    put_block auth <<'EOF'
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
EOF

    printf "${YELLOW}正在检查配置...${NC}\n"
    validate_config || { restore_files "$snap"; msg_err "已恢复原配置。"; pause; return; }

    if [ "$(eff passwordauthentication)" != "no" ] || [ "$(eff pubkeyauthentication)" != "yes" ]; then
        msg_err "✘ 实际生效值与预期不符（可能被 Match 块等其它配置覆盖），已恢复原配置。"
        restore_files "$snap"; pause; return
    fi
    msg_ok "配置语法正确，生效值已确认（password=no, pubkey=yes）。"

    yesno "即将重启 SSH 服务（现有会话不会断开），继续？" || {
        restore_files "$snap"; msg_warn "已取消，配置已恢复。"; pause; return; }

    start_watchdog "$snap" 150
    if ! restart_sshd; then
        msg_err "✘ SSH 服务重启失败，正在回滚..."
        cancel_watchdog "$snap"; restore_snapshot "$snap"; pause; return
    fi
    msg_ok "✔ SSH 服务已重启，密码登录已关闭（待确认）。"
    refresh_port
    print_test_hint "$SSH_PORT"
    if confirm_or_rollback "$snap" 120; then
        msg_ok "✔ 已确认保留：仅允许密钥登录。"
    fi
    pause
}

enable_password_auth() {
    msg_warn "将重新开启密码登录..."
    yesno "确定？" || return
    local snap
    snapshot || { msg_err "✘ 无法创建备份，已中止"; pause; return; }
    snap=$SNAP_DIR

    put_block auth <<'EOF'
PubkeyAuthentication yes
PasswordAuthentication yes
EOF

    validate_config || { restore_files "$snap"; msg_err "已恢复原配置。"; pause; return; }
    if [ "$(eff passwordauthentication)" != "yes" ]; then
        msg_err "✘ 实际生效值不是 yes（可能被其它配置覆盖），已恢复原配置。"
        restore_files "$snap"; pause; return
    fi
    if restart_sshd; then
        msg_ok "密码登录已重新开启。"
        if [ "$(eff permitrootlogin)" != "yes" ]; then
            msg_warn "注意：PermitRootLogin 为 $(eff permitrootlogin)，root 仍不能用密码登录。"
        fi
    else
        msg_err "✘ SSH 服务重启失败，正在回滚..."
        restore_snapshot "$snap"
    fi
    pause
}

# ---------- 12. 功能：查看 / 删除公钥 ----------
list_keys() {
    printf "${BLUE}===== 用户 %s 已授权的公钥 (%s) =====${NC}\n" "$TARGET_USER" "$AUTH_KEYS"
    if [ -s "$AUTH_KEYS" ]; then
        show_keys
    else
        msg_warn "没有已授权的公钥。"
    fi
    echo ""
    pause
}

delete_key() {
    if [ ! -s "$AUTH_KEYS" ]; then
        msg_warn "没有已授权的公钥。"; pause; return
    fi
    printf "${BLUE}===== 删除公钥（用户 %s）=====${NC}\n" "$TARGET_USER"
    show_keys
    echo ""
    local line_num total remaining target
    read -r -p "输入要删除的行号 (0 取消): " line_num
    [[ $line_num =~ ^[0-9]+$ ]] && [ "$line_num" -gt 0 ] || return
    total=$(wc -l < "$AUTH_KEYS")
    [ -n "$(tail -c1 "$AUTH_KEYS")" ] && total=$((total+1))
    if [ "$line_num" -gt "$total" ]; then msg_err "行号超出范围"; pause; return; fi

    target=$(sed -n "${line_num}p" "$AUTH_KEYS")
    remaining=$(sed "${line_num}d" "$AUTH_KEYS" | grep -Ec "$KEY_RE")
    remaining=${remaining:-0}

    if [ "$remaining" -eq 0 ]; then
        if [ "$(eff passwordauthentication)" = "no" ]; then
            msg_err "✘ 这是最后一个有效公钥，而密码登录已关闭，删除会让你无法登录。已拒绝。"
            echo "   如确需删除，请先用选项 6 重新开启密码登录。"
            pause; return
        fi
        msg_warn "! 删除后用户 ${TARGET_USER} 将没有任何有效公钥。"
    fi
    printf "将删除第 %s 行：%s...\n" "$line_num" "${target:0:70}"
    yesno "确认删除？" || return

    cp -a "$AUTH_KEYS" "${AUTH_KEYS}.bak.$(date +%Y%m%d-%H%M%S)"
    sed -i "${line_num}d" "$AUTH_KEYS"
    msg_ok "已删除第 ${line_num} 行（原文件已备份为 ${AUTH_KEYS}.bak.*）。"
    pause
}

# ---------- 13. 功能：配置摘要 ----------
show_config() {
    printf "${BLUE}===== SSH 配置摘要（sshd -T 实际生效值）=====${NC}\n"
    local pw pk kb rl
    pw=$(eff passwordauthentication); pk=$(eff pubkeyauthentication)
    kb=$(eff kbdinteractiveauthentication); rl=$(eff permitrootlogin)
    printf "SSH 端口: %s\n" "$(current_ports | tr '\n' ' ')"
    if [ "$pw" = "yes" ]; then printf "密码登录: ${YELLOW}%s${NC}\n" "$pw"; else printf "密码登录: %s\n" "${pw:-未知}"; fi
    printf "密钥认证: %s\n" "${pk:-未知}"
    printf "键盘交互认证: %s\n" "${kb:-(旧版本不显示)}"
    printf "Root 登录: %s\n" "${rl:-未知}"
    printf "当前操作用户: %s\n" "$TARGET_USER"
    printf "授权文件: %s\n" "$AUTH_KEYS"
    printf "有效公钥数: %s\n" "$(count_valid_keys "$AUTH_KEYS")"
    if is_socket_mode; then msg_warn "注意：系统使用 ssh.socket 激活，端口由 systemd socket 决定。"; fi
    printf "本脚本受管区块: %s\n" "$(grep -o 'BEGIN vps-harden:[a-z]*' "$SSH_CONF" 2>/dev/null | sed 's/BEGIN vps-harden://' | tr '\n' ' ')"
    printf "备份目录: %s\n" "$BACKUP_ROOT"
    echo ""
    pause
}

# ---------- 14. 功能：修改端口 / 确认端口切换 ----------
change_ssh_port() {
    printf "${BLUE}===== 修改 SSH 端口 =====${NC}\n"
    local cur_ports new_port p snap
    cur_ports=$(current_ports | tr '\n' ' ')
    printf "当前端口: ${GREEN}%s${NC}\n\n" "$cur_ports"
    read -r -p "请输入新的 SSH 端口 (1-65535): " new_port

    if ! [[ $new_port =~ ^[0-9]{1,5}$ ]] || [ "$((10#$new_port))" -lt 1 ] || [ "$((10#$new_port))" -gt 65535 ]; then
        msg_err "✘ 无效端口号"; pause; return
    fi
    new_port=$((10#$new_port))
    for p in $cur_ports; do
        if [ "$p" = "$new_port" ]; then msg_warn "新端口已在使用中，无需修改。"; pause; return; fi
    done

    if [ "$new_port" -lt 1024 ]; then
        msg_warn "⚠ 警告：1024 以下为特权端口，部分环境可能有额外限制。"
        yesno "确定继续？" || return
    fi
    if port_listening "$new_port"; then
        msg_err "✘ 端口 ${new_port} 已被占用！"; pause; return
    fi

    selinux_allow_port "$new_port" || return
    open_firewall_port "$new_port"

    msg_err "⚠ 请务必确认云厂商安全组/外部防火墙也已放行新端口 ${new_port}！"
    msg_warn "   本操作会同时保留旧端口（${cur_ports}）作为回退，并带 150 秒失联自动回滚。"
    if is_socket_mode; then
        msg_warn "   检测到 ssh.socket 激活：将通过 systemd drop-in 设置监听端口。"
    fi
    yesno "是否继续？" || return

    snapshot || { msg_err "✘ 无法创建备份，已中止"; pause; return; }
    snap=$SNAP_DIR

    # shellcheck disable=SC2086
    apply_ports $cur_ports "$new_port"
    validate_config || { restore_files "$snap"; msg_err "已恢复原配置。"; pause; return; }

    yesno "即将重启 SSH 服务，同时监听新旧端口，继续？" || {
        restore_files "$snap"; msg_warn "已取消，配置已恢复。"; pause; return; }

    start_watchdog "$snap" 150
    # shellcheck disable=SC2086
    if ! reload_ports $cur_ports "$new_port" || ! wait_ports $cur_ports "$new_port"; then
        msg_err "✘ 新端口未能开始监听，正在回滚..."
        cancel_watchdog "$snap"; restore_snapshot "$snap"; pause; return
    fi
    msg_ok "✔ SSH 已同时监听: ${cur_ports}${new_port}"
    print_test_hint "$new_port"
    if confirm_or_rollback "$snap" 120; then
        msg_ok "✔ 新端口 ${new_port} 已确认可用，旧端口仍保留。"
        msg_warn "  确认长期使用新端口后，请用菜单「确认端口切换」移除旧端口，并关闭防火墙中的旧端口规则。"
    fi
    refresh_port
    pause
}

confirm_ssh_port() {
    printf "${BLUE}===== 确认 SSH 端口切换 =====${NC}\n"
    local ports port_count keep_port snap p found=0
    ports=$(current_ports)
    port_count=$(echo "$ports" | wc -l)

    if [ "$port_count" -le 1 ]; then
        msg_ok "当前只有一个端口在监听，无需确认。"
        echo "$ports"; pause; return
    fi

    echo "当前监听的端口:"
    echo "$ports" | nl
    echo ""
    read -r -p "请输入要保留的端口号: " keep_port
    for p in $ports; do [ "$p" = "$keep_port" ] && found=1; done
    if [ "$found" -ne 1 ]; then msg_err "✘ 输入的端口不在当前监听列表中"; pause; return; fi

    yesno "确认只保留端口 ${keep_port}，移除其他端口？" || return

    snapshot || { msg_err "✘ 无法创建备份，已中止"; pause; return; }
    snap=$SNAP_DIR

    apply_ports "$keep_port"
    validate_config || { restore_files "$snap"; msg_err "已恢复原配置。"; pause; return; }

    start_watchdog "$snap" 150
    if ! reload_ports "$keep_port" || ! wait_ports "$keep_port"; then
        msg_err "✘ 端口 ${keep_port} 未能监听，正在回滚..."
        cancel_watchdog "$snap"; restore_snapshot "$snap"; pause; return
    fi
    msg_ok "✔ SSH 现仅监听端口 ${keep_port}（待确认）。"
    print_test_hint "$keep_port"
    if confirm_or_rollback "$snap" 120; then
        msg_ok "✔ 已确认，SSH 仅监听端口 ${keep_port}。"
        msg_warn "  记得在防火墙/安全组中关闭旧端口。"
    fi
    refresh_port
    pause
}

# ---------- 15. 功能：登录记录 ----------
show_login_history() {
    printf "${BLUE}===== 最近成功登录记录 =====${NC}\n"
    local pat='Accepted (publickey|password|keyboard-interactive)'
    local raw_logs="" log_source=""

    if command -v journalctl &>/dev/null; then
        raw_logs=$(journalctl -q -u ssh -u sshd --no-pager -n 2000 2>/dev/null | grep -E "$pat")
        [ -n "$raw_logs" ] && log_source="journalctl (systemd 日志)"
    fi
    if [ -z "$raw_logs" ] && [ -f /var/log/auth.log ]; then
        raw_logs=$(grep -E "$pat" /var/log/auth.log 2>/dev/null)
        [ -n "$raw_logs" ] && log_source="/var/log/auth.log"
    fi
    if [ -z "$raw_logs" ] && [ -f /var/log/secure ]; then
        raw_logs=$(grep -E "$pat" /var/log/secure 2>/dev/null)
        [ -n "$raw_logs" ] && log_source="/var/log/secure"
    fi

    if [ -z "$raw_logs" ]; then
        msg_warn "未找到登录日志（可能日志已被清理，或系统使用了其他日志路径/日志转发方案）。"
        pause; return
    fi

    printf "日志来源: %s\n\n" "$log_source"
    printf "%-20s %-10s %-18s %s\n" "时间" "用户" "认证方式" "来源 IP"
    echo "------------------------------------------------------------------"

    echo "$raw_logs" | tail -n 20 | while IFS= read -r line; do
        local ts user method ip
        ts=$(echo "$line" | awk '{ if ($1 ~ /^[0-9]{4}-/) { t=substr($1,1,19); sub("T"," ",t); print t } else print $1, $2, $3 }')
        method=$(echo "$line" | grep -oE 'Accepted [a-z/-]+' | awk '{print $2}')
        user=$(echo "$line" | grep -oE 'for [^ ]+' | head -1 | awk '{print $2}')
        ip=$(echo "$line" | grep -oE 'from [0-9a-fA-F:.]+' | awk '{print $2}')
        if [ "$user" = "root" ]; then
            printf "${RED}%-20s %-10s %-18s %s${NC}\n" "$ts" "${user:-?}" "${method:-?}" "${ip:-?}"
        else
            printf "%-20s %-10s %-18s %s\n" "$ts" "${user:-?}" "${method:-?}" "${ip:-?}"
        fi
    done

    echo ""
    local total_count
    total_count=$(echo "$raw_logs" | grep -c .)
    printf "日志范围内共 %s 条成功登录记录，以上显示最近 20 条（${RED}红色${NC}为 root 登录）。\n" "$total_count"
    echo ""
    pause
}

# ---------- 16. 功能：切换操作用户 ----------
switch_user() {
    local u
    read -r -p "要管理哪个用户的密钥？[当前 ${TARGET_USER}]: " u
    u=${u:-$TARGET_USER}
    if set_target_user "$u"; then
        msg_ok "已切换到用户 ${TARGET_USER}（授权文件：${AUTH_KEYS}）"
    else
        msg_err "✘ 用户 ${u} 不存在"
    fi
    pause
}

# ---------- 初始化 ----------
set_target_user root
refresh_port

# 仅用于测试：source 本文件但不进入菜单
if [ -n "$SSH_HARDEN_SOURCE_ONLY" ]; then return 0 2>/dev/null || exit 0; fi

# ---------- 主菜单 ----------
while true; do
    clear
    printf "${BLUE}===== SSH 安全加固 =====${NC}\n"
    printf "当前端口: ${GREEN}%s${NC}    操作用户: ${GREEN}%s${NC}\n" "$SSH_PORT" "$TARGET_USER"
    echo "--------------------------------------"
    echo "1. 生成新的密钥对"
    echo "2. 添加公钥到本机授权"
    echo "3. 查看已授权公钥"
    echo "4. 删除指定公钥"
    echo "--------------------------------------"
    echo "5. 关闭密码登录 (仅允许密钥，带失联自动回滚)"
    echo "6. 开启密码登录 (恢复)"
    echo "--------------------------------------"
    echo "7. 查看 SSH 配置摘要"
    echo "8. 修改 SSH 端口 (保留旧端口回退)"
    echo "9. 确认端口切换 (移除旧端口)"
    echo "10. 查看最近成功登录记录"
    echo "11. 切换操作用户 (默认 root)"
    echo "0. 返回主菜单"
    echo "--------------------------------------"
    printf "${YELLOW}提示：若已用 vps-rsync.sh 推送过公钥，可直接 3 查看 → 5 关闭密码登录。${NC}\n"
    read -r -p "请选择: " choice

    case $choice in
        1) generate_key ;;
        2) add_pubkey_local ;;
        3) list_keys ;;
        4) delete_key ;;
        5) disable_password_auth ;;
        6) enable_password_auth ;;
        7) show_config ;;
        8) change_ssh_port ;;
        9) confirm_ssh_port ;;
        10) show_login_history ;;
        11) switch_user ;;
        0) break ;;
        *) msg_err "无效选项"; sleep 1 ;;
    esac
done
