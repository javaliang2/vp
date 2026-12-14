#!/bin/bash

# ========================================================
# sing-box 综合管理脚本  v2.8  (Hysteria2强制BBR + 官方仓库安装 + Hysteria2 obfs + AnyTLS padding_scheme)
# ========================================================

RED='\033[1;31m'
GREEN='\033[1;32m'
PURPLE='\033[0;35m'
YELLOW='\033[1;33m'
CYAN='\033[1;36m'
BLUE='\033[1;34m'
PLAIN='\033[0m'

CONFIG_FILE="/etc/sing-box/config.json"
LINK_DIR="/etc/sing-box/links"
HOP_DIR="/etc/sing-box/hop"
CERT_DIR="/etc/sing-box/certs"
BACKUP_DIR="/root/singbox_backup"
SB_BIN=$(command -v sing-box || echo "/usr/local/bin/sing-box")

[[ $EUID -ne 0 ]] && echo -e "${RED}错误: 必须使用 root 运行！${PLAIN}" && exit 1

# ============================================================
# 辅助工具
# ============================================================
pause() {
    echo ""
    read -r -p "操作完成，按回车键继续..."
}

# [F15] URL解码与查询串工具提升到全局，避免 parse_proxy_link 每次重定义
_urldecode() {
    python3 -c "import sys,urllib.parse; print(urllib.parse.unquote(sys.stdin.read().strip()))" 2>/dev/null || cat
}
# SS 分享链接的 userinfo：SIP002 要求 base64url 且不带 = 填充
_ss_userinfo() { printf '%s' "$1:$2" | base64 -w 0 | tr '+/' '-_' | tr -d '='; }
# 用法: _qs_get <query_string> <key>
_qs_get() {
    echo "$1" | tr '&' '\n' | grep -i "^${2}=" | head -1 | cut -d= -f2- | _urldecode
}

# ============================================================
# [F01] 临时文件管理
# ============================================================
_TMP_JSON=""
trap 'rm -f "$_TMP_JSON"' EXIT

make_tmp() {
    _TMP_JSON=$(mktemp /tmp/sb_XXXXXX.json)
}

# [F09] 返回新 mktemp 路径（调用方负责清理）
make_safe_tmp() {
    mktemp /tmp/sb_XXXXXX.json
}

# [F14] 原子写入并重启；restart 失败时明确报错
save_and_restart() {
    if [[ -z "$_TMP_JSON" || ! -f "$_TMP_JSON" ]]; then
        echo -e "${RED}错误: 临时配置文件不存在。${PLAIN}"
        return 1
    fi

    if ! $SB_BIN check -c "$_TMP_JSON" > /dev/null 2>&1; then
        echo -e "${RED}✘ 配置语法检查失败，旧配置已保留。${PLAIN}"
        echo -e "${YELLOW}错误详情:${PLAIN}"
        $SB_BIN check -c "$_TMP_JSON" 2>&1 | head -20
        rm -f "$_TMP_JSON"; _TMP_JSON=""
        return 1
    fi

    mv "$_TMP_JSON" "$CONFIG_FILE"
    _TMP_JSON=""
    fix_perms

    if systemctl restart sing-box 2>&1; then
        sleep 0.5
        if systemctl is-active --quiet sing-box; then
            return 0
        else
            echo -e "${RED}✘ sing-box 启动失败！请检查日志: journalctl -u sing-box -n 30${PLAIN}"
            return 1
        fi
    else
        echo -e "${RED}✘ systemctl restart 失败，请手动检查服务状态。${PLAIN}"
        return 1
    fi
}

# ============================================================
# [F02] 数组越界保护
# ============================================================
validate_index() {
    local input=$1 max=$2
    if [[ ! "$input" =~ ^[0-9]+$ ]] || (( input < 1 || input > max )); then
        echo -e "${RED}✘ 无效序号，请输入 1 ~ $max 之间的数字。${PLAIN}"
        return 1
    fi
    return 0
}

# ============================================================
# [F03] 端口占用检测（TCP+UDP，纯 ss，无需 lsof）
# ============================================================
check_port() {
    local port=$1
    if [[ ! "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
        echo -e "${RED}✘ 端口号无效，请输入 1 ~ 65535 之间的数字。${PLAIN}"
        return 1
    fi
    # -t TCP -u UDP -l LISTEN -n 数字 -p 进程；同时覆盖 TCP 和 UDP
    if ss -tulnp 2>/dev/null | grep -qP ":${port}(?:\s|$)"; then
        local proc
        proc=$(ss -tulnp 2>/dev/null | grep -P ":${port}(?:\s|$)" | awk '{print $NF}' | head -1)
        echo -e "${RED}✘ 端口 $port 已被占用！进程: $proc${PLAIN}"
        echo -e "${YELLOW}  提示: 换一个端口，或用 'ss -tulnp | grep :$port' 查看详情。${PLAIN}"
        return 1
    fi
    return 0
}

# 在候选目录下扫描证书文件（依次尝试 sing-box 自身目录 与 certbot 默认目录）
find_certs() {
    local domain=$1
    local search_dirs=("$CERT_DIR/$domain" "/etc/letsencrypt/live/$domain")
    CERT_PATH=""; KEY_PATH=""
    local c_names=("server.crt" "fullchain.cer" "fullchain.pem" "$domain.cer" "cert.pem")
    local k_names=("server.key" "$domain.key" "privkey.pem" "cert.key")
    for search_dir in "${search_dirs[@]}"; do
        [[ -d "$search_dir" ]] || continue
        for f in "${c_names[@]}"; do [[ -z "$CERT_PATH" && -f "$search_dir/$f" ]] && CERT_PATH="$search_dir/$f"; done
        for f in "${k_names[@]}"; do [[ -z "$KEY_PATH" && -f "$search_dir/$f" ]] && KEY_PATH="$search_dir/$f"; done
        [[ -n "$CERT_PATH" && -n "$KEY_PATH" ]] && break
    done
}

# 官方 deb/rpm 包的 systemd 单元以 sing-box 用户运行；root 写出的 600 配置/证书它读不到，
# 会导致启动失败。此函数按服务实际运行用户修正属组与权限（手动安装以 root 运行时不处理）
fix_perms() {
    local u g
    u=$(systemctl show -p User --value sing-box 2>/dev/null)
    [[ -z "$u" || "$u" == "root" ]] && return 0
    g=$(id -gn "$u" 2>/dev/null) || return 0
    if [[ -d /etc/sing-box ]]; then chgrp "$g" /etc/sing-box; chmod g+rx /etc/sing-box; fi
    if [[ -f "$CONFIG_FILE" ]]; then chgrp "$g" "$CONFIG_FILE"; chmod 640 "$CONFIG_FILE"; fi
    if [[ -d "$CERT_DIR" ]]; then
        chgrp -R "$g" "$CERT_DIR"
        find "$CERT_DIR" -type d -exec chmod 750 {} +
        find "$CERT_DIR" -type f -exec chmod 640 {} +
    fi
}

init_config() {
    mkdir -p /etc/sing-box "$LINK_DIR" "$CERT_DIR"
    if [[ ! -f "$CONFIG_FILE" || ! -s "$CONFIG_FILE" ]]; then
        echo '{"log":{"level":"info"},"inbounds":[],"outbounds":[{"type":"direct","tag":"direct"}],"route":{"rules":[]}}' > "$CONFIG_FILE"
    elif jq -e '[.inbounds[]? | select((.tag // "") == "")] | length > 0' "$CONFIG_FILE" >/dev/null 2>&1; then
        # 官方安装包自带的示例配置含一个无 tag 的 shadowsocks:8080 入站（显示为 Tag: null），
        # 不是本脚本创建的，这里自动清除所有无 tag 入站，保留其余配置
        cp "$CONFIG_FILE" "${CONFIG_FILE}.default.bak" 2>/dev/null
        local _t; _t=$(mktemp)
        if jq '.inbounds |= map(select((.tag // "") != ""))' "$CONFIG_FILE" > "$_t" && [[ -s "$_t" ]]; then
            mv "$_t" "$CONFIG_FILE"
        else
            rm -f "$_t"
        fi
    fi
    # 确保存在 direct 出站，避免清理后配置缺少出口
    if ! jq -e '[.outbounds[]? | select(.tag=="direct")] | length > 0' "$CONFIG_FILE" >/dev/null 2>&1; then
        local _t2; _t2=$(mktemp)
        jq '.outbounds = ((.outbounds // []) + [{"type":"direct","tag":"direct"}])' "$CONFIG_FILE" > "$_t2" && [[ -s "$_t2" ]] && mv "$_t2" "$CONFIG_FILE" || rm -f "$_t2"
    fi
    fix_perms
}
# [v2.8] Hysteria2 端口跳跃：服务端没有内置多端口监听，
# 用 nft(优先)/iptables 把 UDP 端口段 REDIRECT 到监听端口，并用 systemd 单元开机持久化
_hop_apply() {
    local tag="$1" port="$2" range="$3"
    local a="${range%-*}" b="${range#*-}"
    local id="${tag//[^A-Za-z0-9_]/_}"
    local svc="sb-hop-${tag}.service" up="$HOP_DIR/${tag}.up.sh" down="$HOP_DIR/${tag}.down.sh"
    mkdir -p "$HOP_DIR"
    systemctl stop "$svc" 2>/dev/null   # 先用旧的 down 脚本清掉旧规则（端口变更时）
    echo "$range" > "$HOP_DIR/${tag}.range"
    if command -v nft &>/dev/null; then
        cat > "$up" <<EOF
#!/bin/sh
nft delete table inet sbhop_${id} 2>/dev/null
nft -f - <<RULES
table inet sbhop_${id} {
  chain pre {
    type nat hook prerouting priority dstnat; policy accept;
    udp dport ${a}-${b} redirect to :${port}
  }
}
RULES
EOF
        printf '#!/bin/sh\nnft delete table inet sbhop_%s 2>/dev/null\nexit 0\n' "$id" > "$down"
    elif command -v iptables &>/dev/null; then
        cat > "$up" <<EOF
#!/bin/sh
for ipt in iptables ip6tables; do
  command -v \$ipt >/dev/null 2>&1 || continue
  \$ipt -t nat -C PREROUTING -p udp --dport ${a}:${b} -j REDIRECT --to-ports ${port} 2>/dev/null || \\
  \$ipt -t nat -A PREROUTING -p udp --dport ${a}:${b} -j REDIRECT --to-ports ${port}
done
exit 0
EOF
        cat > "$down" <<EOF
#!/bin/sh
for ipt in iptables ip6tables; do
  command -v \$ipt >/dev/null 2>&1 || continue
  \$ipt -t nat -D PREROUTING -p udp --dport ${a}:${b} -j REDIRECT --to-ports ${port} 2>/dev/null
done
exit 0
EOF
    else
        echo -e "${RED}✘ 未找到 nft/iptables，无法设置端口跳跃转发${PLAIN}"
        rm -f "$HOP_DIR/${tag}.range"; return 1
    fi
    cat > "/etc/systemd/system/$svc" <<EOF
[Unit]
Description=Hysteria2 port hopping redirect (${tag})
After=network.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh ${up}
ExecStop=/bin/sh ${down}

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$svc" >/dev/null 2>&1
    if systemctl restart "$svc" 2>/dev/null; then
        echo -e "${GREEN}✔ 端口跳跃已启用: UDP ${a}-${b} → ${port}${PLAIN}"
    else
        echo -e "${RED}✘ 转发规则启动失败，请查看: systemctl status $svc${PLAIN}"; return 1
    fi
}

_hop_remove() {
    local tag="$1" svc="sb-hop-${1}.service"
    systemctl stop "$svc" 2>/dev/null
    systemctl disable "$svc" 2>/dev/null
    rm -f "/etc/systemd/system/$svc" "$HOP_DIR/${tag}".range "$HOP_DIR/${tag}".up.sh "$HOP_DIR/${tag}".down.sh
    systemctl daemon-reload 2>/dev/null
}

# [v2.7] 内核版本 >= $1 ? (去掉 -alpha/-beta 后缀后比较)
_sb_ver_ge() {
    local v; v=$($SB_BIN version 2>/dev/null | awk '/version/{print $3}'); v=${v%%-*}
    [[ -n "$v" && "$(printf '%s\n%s\n' "$v" "$1" | sort -V | head -n1)" == "$1" ]]
}

# ============================================================
# 节点订阅辅助函数：刷新订阅文件
# ============================================================
refresh_sub() {
    if [[ -d "/var/www/singbox-sub" ]]; then
        local sub_file="sub"
        [[ -f "/var/www/singbox-sub/.path_cache" ]] && sub_file=$(cat /var/www/singbox-sub/.path_cache)

        # 清理上一次生成的订阅旧文件
        find /var/www/singbox-sub -maxdepth 1 -type f -not -name ".*" -not -name "*.py" -delete 2>/dev/null

        # 检查有没有 .link 文件
        local count=$(ls -1 "$LINK_DIR"/*.link 2>/dev/null | wc -l)
        if [[ $count -gt 0 ]]; then
            
            # 【核心纠错优化】：遍历所有缓存文件，校验其 Tag 是否在当前的 config.json 中
            for f in "$LINK_DIR"/*.link; do
                [ -e "$f" ] || continue
                
                # 从文件名提取出 Tag 名字 (例如把 /root/links/node1.link 变成 node1)
                local filename=$(basename "$f")
                local current_tag="${filename%.link}"
                
                # 去 config.json 里查询该 Tag 的节点是否存在
                local tag_exists=$(jq -r --arg t "$current_tag" '.inbounds[] | select(.tag==$t) | .tag' "$CONFIG_FILE" 2>/dev/null)
                
                if [[ -z "$tag_exists" ]]; then
                    # 如果 json 里找不到这个 Tag，说明是已删除的“僵尸节点”，直接在硬盘上抹除它
                    rm -f "$f"
                    continue
                fi
                
                # 如果通过校验，才输出内容用于生成订阅
                cat "$f" | tr -d '\r\n'
                echo ""
            done | awk NF | base64 -w 0 > "/var/www/singbox-sub/$sub_file"
            
        else
            echo "" > "/var/www/singbox-sub/$sub_file"
        fi
    fi
}

# 取公网 IP：走 HTTPS、限时 4 秒、校验格式；$1 = 4 | 6
_fetch_ip() {
    local fam="$1" u ip re='^[0-9.]+$'
    [[ "$fam" == "6" ]] && re='^[0-9a-fA-F:]+$'
    for u in https://icanhazip.com https://ifconfig.me; do
        ip=$(curl -s"$fam" --max-time 4 "$u" 2>/dev/null | tr -d '[:space:]')
        if [[ "$ip" =~ $re ]]; then echo "$ip"; return 0; fi
    done
    return 1
}

get_ip() {
    local mode=${1:-"all"} ip4="" ip6=""
    [[ "$mode" != "6" ]] && ip4=$(_fetch_ip 4)
    # 只有明确要 IPv6，或 IPv4 取不到时才去查 IPv6，避免无 IPv6 环境白等超时
    if [[ "$mode" == "6" || ( "$mode" == "all" && -z "$ip4" ) ]]; then ip6=$(_fetch_ip 6); fi
    case $mode in
        4) echo "$ip4" ;;
        6) [[ -n "$ip6" ]] && echo "[$ip6]" ;;
        "all")
            if   [[ -n "$ip4" ]]; then echo "$ip4"
            elif [[ -n "$ip6" ]]; then echo "[$ip6]"
            else echo "127.0.0.1"; fi ;;
    esac
}

show_status() {
    local PID STATUS ENABLE VER MEM WARP_STATUS
    PID=$(systemctl show -p MainPID sing-box 2>/dev/null | cut -d= -f2)
    STATUS=$(systemctl is-active --quiet sing-box && echo -e "${GREEN}运行中${PLAIN}" || echo -e "${RED}已停止${PLAIN}")
    ENABLE=$(systemctl is-enabled --quiet sing-box 2>/dev/null && echo -e "${GREEN}已启用${PLAIN}" || echo -e "${RED}已禁用${PLAIN}")
    VER=$($SB_BIN version 2>/dev/null | awk '/version/ {print $3}')
    MEM=$(ps -o rss= -p "$PID" 2>/dev/null | awk '{printf "%.2fMB", $1/1024}' || echo "0MB")

    # 获取 WARP 状态
    if command -v warp-cli &> /dev/null; then
        local raw_warp
        raw_warp=$(warp-cli --accept-tos status 2>/dev/null | grep -i "Status update" | awk -F': ' '{print $2}')
        # 清理可能存在的回车换行符，防止排版错乱
        raw_warp=${raw_warp//$'\r'/} 
        
        if [[ "$raw_warp" == "Connected" ]]; then
            WARP_STATUS="${GREEN}已连接 (Connected)${PLAIN}"
        elif [[ "$raw_warp" == "Connecting" ]]; then
            WARP_STATUS="${YELLOW}连接中 (Connecting)${PLAIN}"
        elif [[ -n "$raw_warp" ]]; then
            WARP_STATUS="${RED}${raw_warp}${PLAIN}"
        else
            WARP_STATUS="${RED}未运行或异常${PLAIN}"
        fi
    else
        WARP_STATUS="${YELLOW}未安装${PLAIN}"
    fi

    echo -e "${YELLOW}--- 服务监控 ---${PLAIN}"
    echo -e "运行状态: $STATUS\t\t开机自启: $ENABLE"
    echo -e "版本信息: ${BLUE}${VER:-未知}${PLAIN}\t\t内存占用: ${CYAN}${MEM}${PLAIN}"
    echo -e "WARP状态: $WARP_STATUS"
}

# ============================================================
# [F04] 日志查看
# ============================================================
view_logs() {
    while true; do
        clear
        echo -e "${YELLOW}--- 日志查看 ---${PLAIN}"
        echo "1. 查看最近 50 条日志"
        echo "2. 查看最近 200 条日志"
        echo "3. 实时跟踪日志 (Ctrl+C 退出)"
        echo "4. 查看错误日志 (仅 error/warn)"
        echo "5. 导出日志到文件 (/root/singbox_$(date +%Y%m%d).log)"
        echo "0. 返回"
        read -r -p "请选择: " log_choice
        case $log_choice in
            1) echo -e "\n${CYAN}--- 最近 50 条日志 ---${PLAIN}"
               journalctl -u sing-box -n 50 --no-pager; pause ;;
            2) echo -e "\n${CYAN}--- 最近 200 条日志 ---${PLAIN}"
               journalctl -u sing-box -n 200 --no-pager | less ;;
            3) echo -e "\n${CYAN}--- 实时日志 (Ctrl+C 退出) ---${PLAIN}"
               journalctl -u sing-box -f ;;
            4) echo -e "\n${CYAN}--- 错误/警告日志 ---${PLAIN}"
               journalctl -u sing-box -n 200 --no-pager -p warning; pause ;;
            5) local LOG_FILE="/root/singbox_$(date +%Y%m%d).log"
               journalctl -u sing-box --no-pager > "$LOG_FILE"
               echo -e "${GREEN}✔ 日志已导出至: ${BLUE}$LOG_FILE${PLAIN}"; pause ;;
            0) return ;;
            *) echo -e "${RED}无效输入${PLAIN}"; sleep 1 ;;
        esac
    done
}

# ============================================================
# [F16] 日志管理（大小限制 / 级别调整 / 清理）
# ============================================================
JOURNALD_DROPIN="/etc/systemd/journald.conf.d/99-singbox.conf"

_get_journal_disk_usage() {
    journalctl --disk-usage 2>/dev/null | grep -oP '[\d.]+[KMGT]?' | head -1
}

_get_sb_log_level() {
    jq -r '.log.level // "未设置"' "$CONFIG_FILE" 2>/dev/null
}

set_journald_limit() {
    echo -e "${YELLOW}--- 设置 journald 日志大小限制 ---${PLAIN}"
    echo -e "当前 journal 磁盘占用: ${CYAN}$(_get_journal_disk_usage)${PLAIN}"
    read -r -p "最大占用空间，如 200M / 500M (默认 200M): " max_use
    max_use=${max_use:-200M}
    read -r -p "最长保留天数 (默认 7): " retain_days
    retain_days=${retain_days:-7}

    mkdir -p "$(dirname "$JOURNALD_DROPIN")"
    cat > "$JOURNALD_DROPIN" <<EOF
[Journal]
SystemMaxUse=${max_use}
MaxRetentionSec=${retain_days}day
EOF
    systemctl restart systemd-journald
    if [[ $? -eq 0 ]]; then
        echo -e "${GREEN}✔ 已设置: 最大占用 ${max_use}，保留 ${retain_days} 天${PLAIN}"
        echo -e "${GREEN}✔ 配置文件: ${BLUE}$JOURNALD_DROPIN${PLAIN}"
    else
        echo -e "${RED}✘ systemd-journald 重启失败，请检查配置${PLAIN}"
    fi
    pause
}

set_sb_log_level() {
    [[ ! -f "$CONFIG_FILE" ]] && { echo -e "${RED}✘ 未找到配置文件: $CONFIG_FILE${PLAIN}"; pause; return; }

    echo -e "${YELLOW}--- 调整 sing-box 日志级别 ---${PLAIN}"
    echo -e "当前级别: ${CYAN}$(_get_sb_log_level)${PLAIN}"
    echo -e "级别越低越安静，日志量越小；trace > debug > info > warn > error > fatal > panic"
    echo "1. info  (默认，记录连接等常规信息)"
    echo "2. warn  (仅警告及以上，推荐用于减少日志量)"
    echo "3. error (仅错误及以上，最安静)"
    echo "0. 返回"
    read -r -p "请选择: " lvl_choice
    local new_level=""
    case $lvl_choice in
        1) new_level="info" ;;
        2) new_level="warn" ;;
        3) new_level="error" ;;
        0) return ;;
        *) echo -e "${RED}无效输入${PLAIN}"; pause; return ;;
    esac

    make_tmp
    jq --arg lvl "$new_level" '.log.level = $lvl' "$CONFIG_FILE" > "$_TMP_JSON"
    if jq -e . "$_TMP_JSON" >/dev/null 2>&1; then
        if save_and_restart; then
            echo -e "${GREEN}✔ 日志级别已改为: $new_level (已重启 sing-box)${PLAIN}"
        else
            echo -e "${RED}✘ 日志级别修改未生效，请查看上方错误信息${PLAIN}"
        fi
    else
        echo -e "${RED}✘ JSON 校验失败，未修改${PLAIN}"
    fi
    pause
}

clean_exported_logs() {
    echo -e "${YELLOW}--- 清理已导出的日志文件 ---${PLAIN}"
    local files
    files=$(ls -1 /root/singbox_*.log 2>/dev/null)
    if [[ -z "$files" ]]; then
        echo -e "${GREEN}没有找到已导出的日志文件${PLAIN}"; pause; return
    fi
    echo -e "找到以下文件:"
    echo "$files"
    echo -e "总占用: ${CYAN}$(du -ch /root/singbox_*.log 2>/dev/null | tail -1 | cut -f1)${PLAIN}"
    read -r -p "确定全部删除？(y/n): " confirm
    if [[ "$confirm" =~ ^[yY]$ ]]; then
        rm -f /root/singbox_*.log
        echo -e "${GREEN}✔ 已清理${PLAIN}"
    fi
    pause
}

manage_logs() {
    while true; do
        clear
        echo -e "${YELLOW}--- 日志管理 ---${PLAIN}"
        echo -e "journal 磁盘占用: ${CYAN}$(_get_journal_disk_usage)${PLAIN}    sing-box 日志级别: ${CYAN}$(_get_sb_log_level)${PLAIN}"
        echo "-----------------------------------------------"
        echo "1. 查看日志"
        echo "2. 设置 journald 大小/保留限制 (防止磁盘写爆)"
        echo "3. 调整 sing-box 日志级别 (减少日志量)"
        echo "4. 清理已导出的日志文件 (/root/singbox_*.log)"
        echo "5. 立即清理超限日志 (journalctl --vacuum-size)"
        echo "0. 返回"
        read -r -p "请选择: " choice
        case $choice in
            1) view_logs ;;
            2) set_journald_limit ;;
            3) set_sb_log_level ;;
            4) clean_exported_logs ;;
            5) read -r -p "清理到多大 (如 100M，默认100M): " vsize
               vsize=${vsize:-100M}
               journalctl --vacuum-size="$vsize"
               pause ;;
            0) return ;;
            *) echo -e "${RED}无效输入${PLAIN}"; sleep 1 ;;
        esac
    done
}

# ============================================================
# 功能模块
# ============================================================

apply_cert() {
    echo -e "${YELLOW}--- ACME 域名证书申请 ---${PLAIN}"
    read -r -p "请输入解析到本机的域名: " domain
    [[ -z "$domain" ]] && echo -e "${RED}✘ 域名不能为空${PLAIN}" && pause && return
    if [[ ! "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
        echo -e "${RED}✘ 域名格式不合法${PLAIN}"; pause; return
    fi

    echo -e "${CYAN}安装依赖...${PLAIN}"
    if   command -v apt  &>/dev/null; then apt update -qq && apt install -y socat cron curl uuid-runtime
    elif command -v yum  &>/dev/null; then yum  install -y socat crontabs curl util-linux
    elif command -v dnf  &>/dev/null; then dnf  install -y socat crontabs curl util-linux
    fi

    local ACME_BIN="$HOME/.acme.sh/acme.sh"
    [[ ! -f "$ACME_BIN" ]] && curl -fsSL https://get.acme.sh | sh -s email="admin@$domain"

    # 80 端口被占用时：展示占用情况并征求同意，只临时停止常见 Web 服务/sing-box，
    # 申请结束后自动恢复；不再强杀任意进程
    local STOPPED=() svc
    _acme_restore() { for svc in "${STOPPED[@]}"; do systemctl start "$svc" 2>/dev/null; done; }
    if ss -tulnp 2>/dev/null | grep -qP ":80(?:\s|$)"; then
        echo -e "${YELLOW}80 端口被占用：${PLAIN}"
        ss -tulnp 2>/dev/null | grep -P ":80(?:\s|$)"
        read -r -p "是否临时停止占用服务以完成申请 (结束后自动恢复)？(y/n): " ans
        if [[ ! "$ans" =~ ^[yY]$ ]]; then echo -e "${YELLOW}已取消${PLAIN}"; pause; return; fi
        for svc in nginx apache2 httpd caddy sing-box; do
            if systemctl is-active --quiet "$svc" 2>/dev/null && systemctl stop "$svc" 2>/dev/null; then
                STOPPED+=("$svc")
            fi
        done
        if ss -tulnp 2>/dev/null | grep -qP ":80(?:\s|$)"; then
            echo -e "${RED}✘ 80 端口仍被其它进程占用，请手动停止后重试：${PLAIN}"
            ss -tulnp 2>/dev/null | grep -P ":80(?:\s|$)"
            _acme_restore; pause; return
        fi
    fi

    echo -e "${YELLOW}申请 Let's Encrypt 证书...${PLAIN}"
    "$ACME_BIN" --issue -d "$domain" --standalone --server letsencrypt --log
    local rc=$?

    if [[ $rc -eq 0 ]]; then
        local tdir="$CERT_DIR/$domain"; mkdir -p "$tdir"
        # 续期后 acme.sh 会重写证书并把私钥设为 600，所以 reloadcmd 里要重新修正属组并重启 sing-box
        local RELOAD="g=\$(id -gn \"\$(systemctl show -p User --value sing-box 2>/dev/null)\" 2>/dev/null || echo root); chgrp \"\$g\" '$tdir/server.key' '$tdir/server.crt'; chmod 640 '$tdir/server.key' '$tdir/server.crt'; systemctl restart sing-box"
        "$ACME_BIN" --install-cert -d "$domain" \
            --key-file  "$tdir/server.key" \
            --fullchain-file "$tdir/server.crt" \
            --reloadcmd "$RELOAD"
        fix_perms
        echo -e "${GREEN}✔ 证书安装成功！路径: ${BLUE}$tdir${PLAIN}"
        echo -e "${CYAN}已配置自动续期，续期后会自动修正权限并重启 sing-box。${PLAIN}"
    else
        echo -e "${RED}✘ 申请失败，常见原因：${PLAIN}"
        echo "  1. DNS 未解析到本机  2. 80端口被云防火墙拦截  3. Let's Encrypt 频率限制"
    fi
    _acme_restore
    pause
}

# 统一备份格式: bin/sing-box (仅手动安装) + etc/ (整个 /etc/sing-box)
_make_backup() {
    local out="$1" tmp rc
    tmp=$(mktemp -d)
    if [[ -f /usr/local/bin/sing-box ]]; then
        mkdir -p "$tmp/bin" && cp /usr/local/bin/sing-box "$tmp/bin/sing-box"
    fi
    [[ -d /etc/sing-box ]] && cp -a /etc/sing-box "$tmp/etc"
    tar -czf "$out" -C "$tmp" . >/dev/null 2>&1; rc=$?
    rm -rf "$tmp"
    return $rc
}

auto_backup() {
    mkdir -p "$BACKUP_DIR"
    local TIME; TIME=$(date +%Y%m%d_%H%M%S)
    if _make_backup "$BACKUP_DIR/auto_bak_before_update_$TIME.tar.gz"; then
        echo -e "${YELLOW}[自动快照] 已备份: auto_bak_before_update_$TIME.tar.gz${PLAIN}"
    else
        echo -e "${RED}[自动快照] 备份失败！${PLAIN}"
    fi
}

backup_restore() {
    clear
    echo -e "${YELLOW}--- 备份与还原 ---${PLAIN}"
    echo "1. 立即备份 (内核 + 配置)  2. 还原备份  0. 返回"
    read -r -p "选择: " br_choice
    [[ "$br_choice" == "0" ]] && return
    mkdir -p "$BACKUP_DIR"

    if [[ "$br_choice" == "1" ]]; then
        local TIME; TIME=$(date +%Y%m%d_%H%M%S)
        if _make_backup "$BACKUP_DIR/singbox_full_$TIME.tar.gz"; then
            echo -e "${GREEN}✔ 备份完成: singbox_full_$TIME.tar.gz${PLAIN}"
        else
            echo -e "${RED}✘ 备份失败${PLAIN}"
        fi

    elif [[ "$br_choice" == "2" ]]; then
        local files=() f
        for f in "$BACKUP_DIR"/*.tar.gz; do [[ -e "$f" ]] && files+=("$(basename "$f")"); done
        if [[ ${#files[@]} -eq 0 ]]; then
            echo -e "${RED}没有找到备份文件${PLAIN}"
        else
            printf '%s\n' "${files[@]}" | cat -n
            read -r -p "选择要还原的序号: " r_idx
            if ! validate_index "$r_idx" "${#files[@]}"; then pause; return; fi
            local R_FILE="${files[$((r_idx-1))]}" TMP_RST SRC="" BIN_SRC=""
            TMP_RST=$(mktemp -d)
            if ! tar -xzf "$BACKUP_DIR/$R_FILE" -C "$TMP_RST"; then
                echo -e "${RED}✘ 解压失败，备份文件可能已损坏${PLAIN}"
                rm -rf "$TMP_RST"; pause; return
            fi
            # 兼容三种格式: 新格式 etc/ ；旧"立即备份" sing-box/ 目录；旧"自动快照"平铺
            if   [[ -d "$TMP_RST/etc" ]];            then SRC="$TMP_RST/etc"
            elif [[ -d "$TMP_RST/sing-box" ]];       then SRC="$TMP_RST/sing-box"
            elif [[ -f "$TMP_RST/config.json" ]];    then SRC="$TMP_RST"
            fi
            if   [[ -f "$TMP_RST/bin/sing-box" ]];   then BIN_SRC="$TMP_RST/bin/sing-box"
            elif [[ -f "$TMP_RST/sing-box" ]];       then BIN_SRC="$TMP_RST/sing-box"
            fi
            if [[ -z "$SRC" && -z "$BIN_SRC" ]]; then
                echo -e "${RED}✘ 备份中未找到可还原的内容，已放弃${PLAIN}"
                rm -rf "$TMP_RST"; pause; return
            fi
            systemctl stop sing-box
            [[ -n "$BIN_SRC" ]] && cp "$BIN_SRC" /usr/local/bin/sing-box && chmod +x /usr/local/bin/sing-box
            if [[ -n "$SRC" ]]; then
                mkdir -p /etc/sing-box
                cp -a "$SRC"/. /etc/sing-box/
                [[ "$SRC" == "$TMP_RST" ]] && rm -f /etc/sing-box/sing-box   # 平铺格式里混有二进制
            fi
            rm -rf "$TMP_RST"
            fix_perms
            if systemctl restart sing-box && systemctl is-active --quiet sing-box; then
                echo -e "${GREEN}✔ 还原 $R_FILE 完成${PLAIN}"
            else
                echo -e "${RED}✘ 已还原文件，但 sing-box 启动失败: journalctl -u sing-box -n 30${PLAIN}"
            fi
        fi
    fi
    pause
}

# ============================================================
# [升级] 手动下载官方 GitHub Release 二进制（仅作为 APT/DNF 官方仓库
# 不可用时的回退方案；成功返回 0，失败返回 1，不在此处 pause）
# ============================================================
install_base_manual() {
    echo -e "${CYAN}>>> 回退为手动下载官方 Release 二进制...${PLAIN}"
    if   command -v apt &>/dev/null; then apt update -y && apt install -y curl jq tar wget uuid-runtime
    elif command -v yum &>/dev/null; then yum install -y curl jq tar wget util-linux
    elif command -v dnf &>/dev/null; then dnf install -y curl jq tar wget util-linux
    else echo -e "${RED}不支持的包管理器${PLAIN}"; return 1; fi

    local arch
    case "$(uname -m)" in
        x86_64)  arch="amd64"  ;;
        aarch64) arch="arm64"  ;;
        armv7l)  arch="armv7"  ;;
        *) echo -e "${RED}不支持的架构: $(uname -m)${PLAIN}"; return 1 ;;
    esac

    echo -e "${CYAN}获取 sing-box 最新版本...${PLAIN}"
    local TAG
    TAG=$(curl -s "https://api.github.com/repos/SagerNet/sing-box/releases/latest" | jq -r .tag_name)
    [[ -z "$TAG" || "$TAG" == "null" ]] && { echo -e "${RED}无法获取版本号，检查网络或 GitHub API 限制${PLAIN}"; return 1; }
    echo -e "${CYAN}架构: $arch  版本: $TAG${PLAIN}"

    local TMP_DIR; TMP_DIR=$(mktemp -d)
    local url="https://github.com/SagerNet/sing-box/releases/download/${TAG}/sing-box-${TAG#v}-linux-${arch}.tar.gz"

    wget -q --show-progress -O "$TMP_DIR/sing-box.tar.gz" "$url" || {
        echo -e "${RED}下载失败${PLAIN}"; rm -rf "$TMP_DIR"; return 1; }
    tar -xzf "$TMP_DIR/sing-box.tar.gz" -C "$TMP_DIR" || {
        echo -e "${RED}解压失败${PLAIN}"; rm -rf "$TMP_DIR"; return 1; }

    local BIN; BIN=$(find "$TMP_DIR" -type f -name "sing-box" -executable | head -1)
    [[ -z "$BIN" ]] && { echo -e "${RED}未找到可执行文件${PLAIN}"; rm -rf "$TMP_DIR"; return 1; }
    cp "$BIN" /usr/local/bin/sing-box && chmod +x /usr/local/bin/sing-box
    rm -rf "$TMP_DIR"

    # 手动安装没有发行版打包好的 systemd 单元，需要自建
    cat > /etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=sing-box service
After=network.target nss-lookup.target

[Service]
ExecStart=/usr/local/bin/sing-box run -c $CONFIG_FILE
Restart=on-failure
RestartSec=10s
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    return 0
}

# ============================================================
# [升级] 安装/更新 sing-box
# 优先使用官方 APT / DNF / YUM 仓库（deb.sagernet.org / sing-box.app），
# 好处：官方签名校验、后续可直接 apt/dnf 升级、系统自带 systemd 单元
# （/usr/bin/sing-box + /etc/sing-box/config.json，与本脚本路径一致）。
# 仓库不可用或系统不支持时，自动回退到手动下载 GitHub Release 二进制。
# ============================================================
install_base() {
    echo -e "${GREEN}>>> 检测系统与安装方式...${PLAIN}"
    local method=""

    if command -v apt-get &>/dev/null; then
        echo -e "${CYAN}检测到 APT，尝试通过官方仓库安装/升级 sing-box...${PLAIN}"
        apt-get update -y && apt-get install -y curl jq tar wget uuid-runtime gnupg

        mkdir -p /etc/apt/keyrings
        if [[ ! -s /etc/apt/keyrings/sagernet.asc ]]; then
            curl -fsSL https://sing-box.app/gpg.key -o /etc/apt/keyrings/sagernet.asc
            chmod a+r /etc/apt/keyrings/sagernet.asc
        fi
        if [[ ! -f /etc/apt/sources.list.d/sagernet.sources ]]; then
            cat > /etc/apt/sources.list.d/sagernet.sources <<-EOF
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: /etc/apt/keyrings/sagernet.asc
EOF
        fi

        if apt-get update -y && apt-get install -y sing-box; then
            method="apt"
        else
            echo -e "${RED}✘ 官方 APT 仓库安装失败，回退到手动下载方式${PLAIN}"
        fi

    elif command -v dnf &>/dev/null || command -v yum &>/dev/null; then
        echo -e "${CYAN}检测到 DNF/YUM，尝试通过官方仓库安装/升级 sing-box...${PLAIN}"
        if command -v dnf &>/dev/null; then
            dnf install -y curl jq tar wget util-linux dnf-plugins-core
            ( dnf config-manager --add-repo https://sing-box.app/sing-box.repo 2>/dev/null ) || \
            ( dnf config-manager addrepo --from-repofile=https://sing-box.app/sing-box.repo 2>/dev/null )
            if dnf install -y sing-box; then method="dnf"; fi
        else
            yum install -y curl jq tar wget util-linux yum-utils
            yum-config-manager --add-repo https://sing-box.app/sing-box.repo
            if yum install -y sing-box; then method="yum"; fi
        fi
        [[ -z "$method" ]] && echo -e "${RED}✘ 官方 DNF/YUM 仓库安装失败，回退到手动下载方式${PLAIN}"

    else
        echo -e "${YELLOW}未识别 APT/DNF/YUM 包管理器，使用通用手动下载方式${PLAIN}"
    fi

    if [[ -z "$method" ]]; then
        if install_base_manual; then
            method="manual"
        else
            echo -e "${RED}✘ 安装失败${PLAIN}"; pause; return
        fi
    fi

    # 重新定位可执行文件路径：官方仓库装到 /usr/bin，手动安装在 /usr/local/bin
    SB_BIN=$(command -v sing-box || echo "/usr/local/bin/sing-box")

    systemctl daemon-reload
    systemctl enable sing-box >/dev/null 2>&1
    init_config

    [[ "$0" != "/usr/local/bin/ssb" ]] && cp "$0" /usr/local/bin/ssb && chmod +x /usr/local/bin/ssb
    systemctl restart sing-box

    local VER; VER=$($SB_BIN version 2>/dev/null | awk '/version/{print $3}')
    echo -e "${GREEN}✔ 安装完成！版本: ${VER:-未知}   安装方式: ${method}${PLAIN}"
    pause
}

add_node() {
    if [[ ! -f "$SB_BIN" ]] && ! command -v sing-box &>/dev/null; then
        echo -e "${RED}✘ 未检测到 sing-box，请先安装！${PLAIN}"; pause; return; fi

    clear
    echo -e "${YELLOW}--- 添加节点配置 ---${PLAIN}"
    echo " 1. VLESS + Reality"
    echo " 2. TUIC v5"
    echo " 3. Hysteria2"
    echo " 4. Shadowsocks"
    echo " 5. VLESS + WS + CF"
    echo " 6. Socks5"
    echo " 7. HTTPS Proxy"
    echo " 8. Trojan"
    echo " 9. AnyTLS"
    echo " 0. 返回"
    read -r -p "请选择 [0-9]: " choice
    [[ "$choice" == "0" || -z "$choice" ]] && return

    local IP UUID LINK TAG
    IP=$(get_ip)
    UUID=$(uuidgen 2>/dev/null || cat /proc/sys/kernel/random/uuid)
    
    # 修复：使用 hex 直接生成 16 位字符，避免 tr 过滤导致的长度不足和程序阻塞
    gen_pass() { openssl rand -hex 8; } 

    case $choice in
        1) # VLESS + Reality
            read -r -p "端口 (默认 443): " PORT; PORT=${PORT:-443}
            if ! check_port "$PORT"; then pause; return; fi
            read -r -p "目标 SNI (默认 music.apple.com): " SNI; SNI=${SNI:-"music.apple.com"}
            TAG="reality-${PORT}"
            local KEYS PRIVATE PUBLIC SID
            KEYS=$($SB_BIN generate reality-keypair)
            PRIVATE=$(echo "$KEYS" | awk -F': ' '/Private/{print $2}' | tr -d '[:space:]')
            PUBLIC=$(echo "$KEYS"  | awk -F': ' '/Public/{print $2}'  | tr -d '[:space:]')
            SID=$(openssl rand -hex 8)
            make_tmp
            jq --arg port "$PORT" --arg uuid "$UUID" --arg sni "$SNI" \
               --arg priv "$PRIVATE" --arg sid "$SID" --arg tag "$TAG" \
               '.inbounds += [{"type":"vless","tag":$tag,"listen":"::","listen_port":($port|tonumber),
                 "users":[{"uuid":$uuid,"flow":"xtls-rprx-vision"}],
                 "tls":{"enabled":true,"server_name":$sni,
                   "reality":{"enabled":true,"handshake":{"server":$sni,"server_port":443},
                     "private_key":$priv,"short_id":[$sid]}}}]' \
               "$CONFIG_FILE" > "$_TMP_JSON"
            LINK="vless://$UUID@$IP:$PORT?security=reality&sni=$SNI&fp=chrome&pbk=$PUBLIC&sid=$SID&type=tcp&flow=xtls-rprx-vision#$TAG"
            ;;

        2|3|7|8) # 需要证书的协议
            local p_type def_p usr_json tls_json PASS SNI_NAME ALLOW_INS OBFS_JSON="null" MASQ_JSON="null" HOP_RANGE=""
            case $choice in
                2) p_type="tuic";     def_p=8443 ;;
                3) p_type="hysteria2";def_p=443  ;;
                7) p_type="http";     def_p=443  ;;
                8) p_type="trojan";   def_p=443  ;;
            esac
            read -r -p "端口 (默认 $def_p): " PORT; PORT=${PORT:-$def_p}
            if ! check_port "$PORT"; then pause; return; fi
            read -r -p "密码 (回车随机生成): " PASS; PASS=${PASS:-$(gen_pass)}
            TAG="${p_type}-${PORT}"

            echo -e "\n----------------------------------------"
            # 安全修复：对于 TCP 协议增加自签名证书高危警告
            if [[ "$p_type" == "trojan" || "$p_type" == "http" ]]; then
                echo -e "${YELLOW}⚠️ 警告: [$p_type] 属于 TCP 协议！${PLAIN}"
                echo -e "${YELLOW}在公网使用自签名证书极易被防火墙特征识别并秒封 IP！${PLAIN}"
                echo -e "${YELLOW}👉 强烈建议优先选择 [2. 自动检测 ACME 证书]${PLAIN}"
            fi
            
            echo " 1. 自签名证书  2. 自动检测 ACME 证书 ($CERT_DIR)"
            read -r -p "证书类型: " c_choice
            if [[ "$c_choice" == "2" ]]; then
                read -r -p "对应域名: " domain; find_certs "$domain"
                [[ -z "$CERT_PATH" ]] && echo -e "${RED}✘ 未找到证书${PLAIN}" && pause && return
                SNI_NAME="$domain"; ALLOW_INS=0
            else
                CERT_PATH="/etc/sing-box/${p_type}.crt"; KEY_PATH="/etc/sing-box/${p_type}.key"
                [[ ! -f "$CERT_PATH" ]] && openssl req -x509 -nodes \
                    -newkey ec:<(openssl ecparam -name prime256v1) \
                    -keyout "$KEY_PATH" -out "$CERT_PATH" -subj "/CN=icloud.com" -days 3650 2>/dev/null
                SNI_NAME="icloud.com"; ALLOW_INS=1
            fi

            tls_json="{\"enabled\":true,\"certificate_path\":\"$CERT_PATH\",\"key_path\":\"$KEY_PATH\"}"
            case "$p_type" in
                tuic)
                    usr_json="[{\"uuid\":\"$UUID\",\"password\":\"$PASS\"}]"
                    tls_json="{\"enabled\":true,\"certificate_path\":\"$CERT_PATH\",\"key_path\":\"$KEY_PATH\",\"alpn\":[\"h3\"]}"
                    LINK="tuic://$UUID:$PASS@$IP:$PORT?sni=$SNI_NAME&alpn=h3&allow_insecure=$ALLOW_INS&congestion_control=bbr#$TAG" ;;
                hysteria2)
                    usr_json="[{\"password\":\"$PASS\"}]"
                    local LINK_Q="insecure=$ALLOW_INS&sni=$SNI_NAME"

                    # [升级] Hysteria2 obfs 流量混淆：伪装 QUIC 特征，增强抗 DPI 识别能力
                    echo -e "\n${YELLOW}--- Hysteria2 obfs 流量混淆（可选）---${PLAIN}"
                    echo " 1. 不启用"
                    echo " 2. Salamander（推荐，兼容性最好，客户端普遍支持）"
                    echo " 3. Gecko（更强抗DPI，需 sing-box ≥ 1.14.0 且客户端同样支持）"
                    read -r -p "选择 (默认 1 不启用): " obfs_choice
                    local OBFS_TYPE=""
                    case "$obfs_choice" in
                        2) OBFS_TYPE="salamander" ;;
                        3) local _sbv; _sbv=$($SB_BIN version 2>/dev/null | awk '/version/{print $3}'); _sbv=${_sbv%%-*}
                           if [[ -n "$_sbv" && "$(printf '%s\n1.14.0\n' "$_sbv" | sort -V | head -n1)" == "1.14.0" ]]; then
                               OBFS_TYPE="gecko"
                           else
                               echo -e "${RED}✘ 当前内核 ${_sbv:-未知} 不支持 Gecko（需 ≥1.14.0），请先用菜单 5 更新内核；本次不启用混淆${PLAIN}"
                           fi ;;
                    esac
                    if [[ -n "$OBFS_TYPE" ]]; then
                        local OBFS_PASS; OBFS_PASS=$(gen_pass)
                        OBFS_JSON=$(jq -n --arg t "$OBFS_TYPE" --arg p "$OBFS_PASS" '{"type":$t,"password":$p}')
                        LINK_Q="${LINK_Q}&obfs=${OBFS_TYPE}&obfs-password=${OBFS_PASS}"
                        echo -e "${GREEN}✔ 已启用 $OBFS_TYPE 混淆，密码: $OBFS_PASS${PLAIN}"
                    fi

                    # [v2.7] masquerade：认证失败的 HTTP/3 请求的表现（默认返回 404）
                    echo -e "\n${YELLOW}--- Hysteria2 伪装站点 masquerade（可选）---${PLAIN}"
                    echo "认证失败/被主动探测的 HTTP/3 请求将反代到该站点；留空则返回 404"
                    read -r -p "反代目标 URL (如 https://www.bing.com，回车跳过): " MASQ_URL
                    MASQ_URL=${MASQ_URL//[[:space:]]/}    # 去掉空格/回车
                    [[ -n "$MASQ_URL" && ! "$MASQ_URL" =~ ^https?:// ]] && MASQ_URL="https://$MASQ_URL"
                    local _masq_re='^https?://[A-Za-z0-9._~:/?#@!$&()*+,;=%-]+$'
                    if [[ -n "$MASQ_URL" ]]; then
                        if [[ "$MASQ_URL" =~ $_masq_re ]]; then
                            if _sb_ver_ge 1.14.0; then
                                MASQ_JSON=$(jq -n --arg u "$MASQ_URL" '{"type":"proxy","url":$u,"rewrite_host":true}')
                            else
                                MASQ_JSON=$(jq -n --arg u "$MASQ_URL" '$u')
                            fi
                            echo -e "${GREEN}✔ 已设置伪装站点: $MASQ_URL${PLAIN}"
                        else
                            echo -e "${YELLOW}URL 格式无效，已跳过 masquerade${PLAIN}"
                        fi
                    fi

                    # [v2.8] 端口跳跃（可选）
                    echo -e "\n${YELLOW}--- Hysteria2 端口跳跃（可选）---${PLAIN}"
                    echo "客户端在端口段内定期切换 UDP 端口，缓解运营商 QoS/封端口；"
                    echo "服务端无内置多端口监听，由 nft/iptables 把该端口段转发到 $PORT。"
                    read -r -p "端口段 (如 50000-60000，回车不启用): " HOP_RANGE
                    HOP_RANGE=${HOP_RANGE//[[:space:]]/}; HOP_RANGE=${HOP_RANGE//:/-}
                    if [[ -n "$HOP_RANGE" ]]; then
                        local _bad="" _ha _hb _clash
                        if [[ ! "$HOP_RANGE" =~ ^[0-9]{1,5}-[0-9]{1,5}$ ]]; then
                            _bad="格式应为 起始-结束，例如 50000-60000"
                        else
                            _ha=$((10#${HOP_RANGE%-*})); _hb=$((10#${HOP_RANGE#*-}))
                            if (( _ha < 1024 || _hb > 65535 || _ha >= _hb )); then
                                _bad="范围需在 1024-65535 之间，且起始 < 结束"
                            elif (( PORT >= _ha && PORT <= _hb )); then
                                _bad="监听端口 $PORT 不能落在该范围内"
                            else
                                _clash=$(jq --argjson a "$_ha" --argjson b "$_hb" \
                                    '[.inbounds[].listen_port | select(. >= $a and . <= $b)] | length' "$CONFIG_FILE")
                                (( _clash > 0 )) && _bad="范围内包含其他入站已使用的端口"
                                HOP_RANGE="${_ha}-${_hb}"
                            fi
                        fi
                        if [[ -n "$_bad" ]]; then
                            echo -e "${YELLOW}端口跳跃已跳过: ${_bad}${PLAIN}"; HOP_RANGE=""
                        else
                            # mport 为通用参数：不认识它的客户端会忽略并继续使用单端口，不影响连接
                            LINK_Q="${LINK_Q}&mport=${HOP_RANGE}"
                        fi
                    fi

                    LINK="hysteria2://$PASS@$IP:$PORT?${LINK_Q}#$TAG" ;;
                trojan)
                    usr_json="[{\"password\":\"$PASS\"}]"
                    LINK="trojan://$PASS@$IP:$PORT?security=tls&sni=$SNI_NAME&allowInsecure=$ALLOW_INS#$TAG" ;;
                http)
                    usr_json="[{\"username\":\"$PASS\",\"password\":\"$PASS\"}]"
                    LINK="https://$PASS:$PASS@$IP:$PORT?security=tls&sni=$SNI_NAME&allowInsecure=$ALLOW_INS#$TAG" ;;
            esac
            make_tmp
            # [升级] Hysteria2 未设置 up_mbps/down_mbps 时显式开启 ignore_client_bandwidth，
            # 强制客户端使用 BBR 拥塞控制，避免退化为旧版 Hysteria CC 导致性能不稳定；
            # 若启用了 obfs 混淆则一并写入
            jq --arg port "$PORT" --arg type "$p_type" --arg tag "$TAG" \
               --argjson users "$usr_json" --argjson tls "$tls_json" --argjson obfs "$OBFS_JSON" --argjson masq "$MASQ_JSON" \
               '.inbounds += [({"type":$type,"tag":$tag,"listen":"::","listen_port":($port|tonumber),
                 "users":$users,"tls":$tls}
                 + (if $type=="hysteria2" then {"ignore_client_bandwidth":true} else {} end)
                 + (if $type=="tuic" then {"congestion_control":"bbr"} else {} end)
                 + (if ($type=="hysteria2" and $obfs != null) then {"obfs":$obfs} else {} end)
                 + (if ($type=="hysteria2" and $masq != null) then {"masquerade":$masq} else {} end))]' \
               "$CONFIG_FILE" > "$_TMP_JSON"
            ;;

        4) # Shadowsocks 2022
            read -r -p "端口 (默认 8388): " PORT; PORT=${PORT:-8388}
            if ! check_port "$PORT"; then pause; return; fi
            local PASS METHOD
            PASS=$(openssl rand -base64 16); METHOD="2022-blake3-aes-128-gcm"; TAG="ss-${PORT}"
            make_tmp
            jq --arg port "$PORT" --arg pass "$PASS" --arg method "$METHOD" --arg tag "$TAG" \
               '.inbounds += [{"type":"shadowsocks","tag":$tag,"listen":"::","listen_port":($port|tonumber),
                 "method":$method,"password":$pass}]' \
               "$CONFIG_FILE" > "$_TMP_JSON"
            LINK="ss://$(_ss_userinfo "$METHOD" "$PASS")@$IP:$PORT#$TAG"
            ;;

        5) # VLESS + WS + CF
            read -r -p "域名: " domain; find_certs "$domain"
            [[ -z "$CERT_PATH" ]] && echo -e "${RED}✘ 证书不存在${PLAIN}" && pause && return
            read -r -p "端口 (默认 443): " PORT; PORT=${PORT:-443}
            if ! check_port "$PORT"; then pause; return; fi
            
            # 安全修复：使用 openssl 生成真随机 6 位路径
            local rand_path="/$(openssl rand -hex 3)"
            read -r -p "WS 路径 (默认 $rand_path): " WSPATH; WSPATH=${WSPATH:-"$rand_path"}
            
            TAG="vless-ws-${PORT}"
            make_tmp
            jq --arg port "$PORT" --arg uuid "$UUID" --arg path "$WSPATH" \
               --arg domain "$domain" --arg tag "$TAG" \
               --arg cert "$CERT_PATH" --arg key "$KEY_PATH" \
               '.inbounds += [{"type":"vless","tag":$tag,"listen":"::","listen_port":($port|tonumber),
                 "users":[{"uuid":$uuid}],
                 "transport":{"type":"ws","path":$path},
                 "tls":{"enabled":true,"server_name":$domain,
                   "certificate_path":$cert,"key_path":$key}}]' \
               "$CONFIG_FILE" > "$_TMP_JSON"
            LINK="vless://$UUID@$domain:$PORT?encryption=none&security=tls&type=ws&path=${WSPATH//\//%2F}#$TAG"
            ;;

        6) # Socks5
            read -r -p "端口: " PORT
            if ! check_port "$PORT"; then pause; return; fi
            read -r -p "用户名: " USER; read -r -p "密码: " PASS; TAG="socks-${PORT}"
            make_tmp
            jq --arg port "$PORT" --arg user "$USER" --arg pass "$PASS" --arg tag "$TAG" \
               '.inbounds += [{"type":"socks","tag":$tag,"listen":"::","listen_port":($port|tonumber),
                 "users":[{"username":$user,"password":$pass}]}]' \
               "$CONFIG_FILE" > "$_TMP_JSON"
            LINK="socks5://$USER:$PASS@$IP:$PORT#$TAG"
            ;;
            
        9) # AnyTLS
            read -r -p "端口 (默认 443): " PORT; PORT=${PORT:-443}
            if ! check_port "$PORT"; then pause; return; fi
            read -r -p "密码 (回车随机生成): " PASS; PASS=${PASS:-$(gen_pass)}
            TAG="anytls-${PORT}"

            echo -e "\n----------------------------------------"
            # 安全修复：AnyTLS 自签警告
            echo -e "${YELLOW}⚠️ 警告: [AnyTLS] 属于 TCP 协议！${PLAIN}"
            echo -e "${YELLOW}在公网使用自签名证书极易被防火墙特征识别并秒封 IP！${PLAIN}"
            echo -e "${YELLOW}👉 强烈建议优先选择 [3. Reality] 或 [2. 自动检测 ACME 证书]${PLAIN}"
            
            echo " 1. 自签名证书  2. 自动检测 ACME 证书 ($CERT_DIR)  3. Reality（无需证书）"
            read -r -p "证书类型: " c_choice
            local AT_REALITY=0 AT_PBK="" AT_SID="" AT_TLS_JSON=""
            if [[ "$c_choice" == "3" ]]; then
                # [v2.7] AnyTLS + Reality：复用 VLESS Reality 的密钥与握手配置，无需域名/证书
                AT_REALITY=1
                read -r -p "目标 SNI (默认 music.apple.com): " SNI_NAME; SNI_NAME=${SNI_NAME:-music.apple.com}
                local AT_KEYS AT_PRIV
                AT_KEYS=$($SB_BIN generate reality-keypair)
                AT_PRIV=$(echo "$AT_KEYS" | awk -F': ' '/Private/{print $2}' | tr -d '[:space:]')
                AT_PBK=$(echo  "$AT_KEYS" | awk -F': ' '/Public/{print $2}'  | tr -d '[:space:]')
                if [[ -z "$AT_PRIV" || -z "$AT_PBK" ]]; then
                    echo -e "${RED}✘ Reality 密钥生成失败${PLAIN}"; pause; return; fi
                AT_SID=$(openssl rand -hex 8); ALLOW_INS=0
                AT_TLS_JSON=$(jq -n --arg sni "$SNI_NAME" --arg priv "$AT_PRIV" --arg sid "$AT_SID" \
                    '{"enabled":true,"server_name":$sni,
                      "reality":{"enabled":true,"handshake":{"server":$sni,"server_port":443},
                        "private_key":$priv,"short_id":[$sid]}}')
            elif [[ "$c_choice" == "2" ]]; then
                read -r -p "对应域名: " domain; find_certs "$domain"
                [[ -z "$CERT_PATH" ]] && echo -e "${RED}✘ 未找到证书${PLAIN}" && pause && return
                SNI_NAME="$domain"; ALLOW_INS=0
            else
                CERT_PATH="/etc/sing-box/anytls.crt"; KEY_PATH="/etc/sing-box/anytls.key"
                [[ ! -f "$CERT_PATH" ]] && openssl req -x509 -nodes \
                    -newkey ec:<(openssl ecparam -name prime256v1) \
                    -keyout "$KEY_PATH" -out "$CERT_PATH" -subj "/CN=icloud.com" -days 3650 2>/dev/null
                SNI_NAME="icloud.com"; ALLOW_INS=1
            fi
            if [[ "$AT_REALITY" -eq 0 ]]; then
                AT_TLS_JSON=$(jq -n --arg sni "$SNI_NAME" --arg cert "$CERT_PATH" --arg key "$KEY_PATH" \
                    '{"enabled":true,"server_name":$sni,"certificate_path":$cert,"key_path":$key}')
            fi

            # [升级] AnyTLS padding_scheme：流量填充方案，对抗基于包长分布的被动流量识别
            echo -e "\n${YELLOW}--- AnyTLS padding_scheme 流量填充方案（可选）---${PLAIN}"
            echo " 1. 使用内置默认方案（推荐，官方 anytls-go 默认值）"
            echo " 2. 自定义填充方案（逐行输入，回车空行结束）"
            read -r -p "选择 (默认 1): " pad_choice
            local PADDING_JSON="null"
            if [[ "$pad_choice" == "2" ]]; then
                echo -e "${CYAN}格式参考官方默认（每行一条，直接回车空行结束输入）：${PLAIN}"
                echo "  stop=8"
                echo "  0=30-30"
                echo "  1=100-400"
                echo "  2=400-500,c,500-1000,c,500-1000,c,500-1000,c,500-1000"
                echo "  3=9-9,500-1000"
                echo "  4=500-1000"
                echo "  5=500-1000"
                echo "  6=500-1000"
                echo "  7=500-1000"
                echo -e "  ${YELLOW}(每行只能输入一条规则，需分别输入)${PLAIN}"
                local pad_lines=() pad_line
                while true; do
                    read -r -p "  第$(( ${#pad_lines[@]} + 1 ))行 (留空结束): " pad_line
                    [[ -z "$pad_line" ]] && break
                    pad_lines+=("$pad_line")
                done
                if [[ ${#pad_lines[@]} -gt 0 ]]; then
                    PADDING_JSON=$(printf '%s\n' "${pad_lines[@]}" | jq -R . | jq -s .)
                    echo -e "${GREEN}✔ 已录入 ${#pad_lines[@]} 行自定义填充方案${PLAIN}"
                else
                    echo -e "${YELLOW}未输入内容，回退为内置默认方案${PLAIN}"
                fi
            fi

            make_tmp
            jq --arg port "$PORT" --arg pass "$PASS" --arg tag "$TAG" \
               --argjson tls "$AT_TLS_JSON" \
               --argjson padding "$PADDING_JSON" \
               '.inbounds += [({"type":"anytls","tag":$tag,"listen":"::","listen_port":($port|tonumber),
                 "users":[{"name":"default_user","password":$pass}],
                 "tls":$tls}
                 + (if $padding != null then {"padding_scheme":$padding} else {} end))]' \
               "$CONFIG_FILE" > "$_TMP_JSON"
            
            if [[ "$AT_REALITY" -eq 1 ]]; then
                LINK="anytls://${PASS}@${IP}:${PORT}?security=reality&sni=${SNI_NAME}&fp=chrome&pbk=${AT_PBK}&sid=${AT_SID}&type=tcp#${TAG}"
                echo -e "\n${YELLOW}提示: anytls:// 链接里的 Reality 参数不是统一标准，部分客户端可能无法导入。${PLAIN}"
                echo -e "${YELLOW}sing-box 客户端可直接使用以下出站配置:${PLAIN}"
                jq -n --arg t "$TAG" --arg s "$IP" --arg p "$PORT" --arg pw "$PASS" \
                    --arg sni "$SNI_NAME" --arg pbk "$AT_PBK" --arg sid "$AT_SID" \
                    '{"type":"anytls","tag":$t,"server":$s,"server_port":($p|tonumber),"password":$pw,
                      "tls":{"enabled":true,"server_name":$sni,
                             "utls":{"enabled":true,"fingerprint":"chrome"},
                             "reality":{"enabled":true,"public_key":$pbk,"short_id":$sid}}}'
            else
                LINK="anytls://${PASS}@${IP}:${PORT}?sni=${SNI_NAME}&insecure=${ALLOW_INS}#${TAG}"
            fi
            ;;
    esac

    if [[ -n "$_TMP_JSON" && -f "$_TMP_JSON" ]]; then
        if save_and_restart; then
            [[ -n "$LINK" ]] && echo "$LINK" > "$LINK_DIR/${TAG}.link"
            if [[ -n "$HOP_RANGE" ]]; then
                if _hop_apply "$TAG" "$PORT" "$HOP_RANGE"; then
                    echo -e "${YELLOW}提示: 云厂商安全组/外部防火墙需放行 UDP ${HOP_RANGE}${PLAIN}"
                    echo -e "${YELLOW}sing-box 客户端出站示例:${PLAIN}"
                    jq -n --arg t "$TAG" --arg s "$IP" --arg r "${HOP_RANGE/-/:}" --arg pw "$PASS" \
                        --arg sni "$SNI_NAME" --argjson ins "$([[ "$ALLOW_INS" == "1" ]] && echo true || echo false)" \
                        --argjson obfs "$OBFS_JSON" \
                        '{"type":"hysteria2","tag":$t,"server":$s,"server_ports":[$r],"hop_interval":"30s",
                          "password":$pw,"tls":{"enabled":true,"server_name":$sni,"insecure":$ins}}
                         + (if $obfs != null then {"obfs":$obfs} else {} end)'
                fi
            fi
            refresh_sub
            echo -e "${GREEN}✔ 节点添加成功！${PLAIN}"
            echo -e "分享链接:\n${BLUE}$LINK${PLAIN}"
        fi
    fi
    pause
}

manage_configs() {
    clear
    echo -e "${YELLOW}--- 节点配置查看 ---${PLAIN}"
    local count; count=$(jq '.inbounds | length' "$CONFIG_FILE")
    if [[ "$count" -eq 0 ]]; then echo "暂无入站节点"; pause; return; fi

    jq -r '.inbounds[] | "Tag: \(.tag) | Type: \(.type) | Port: \(.listen_port)"' "$CONFIG_FILE" | cat -n
    read -r -p "请选择序号 (q返回): " idx
    [[ "$idx" == "q" ]] && return
    if ! validate_index "$idx" "$count"; then pause; return; fi

    local TAG CONF TYPE PORT IP SNI HOST
    TAG=$(jq -r ".inbounds[$((idx-1))].tag"  "$CONFIG_FILE")
    CONF=$(jq -c ".inbounds[$((idx-1))]"      "$CONFIG_FILE")
    TYPE=$(echo "$CONF" | jq -r .type)
    PORT=$(echo "$CONF" | jq -r .listen_port)
    IP=$(get_ip)

    echo -e "\n${GREEN}================ 原始 JSON 配置 ================${PLAIN}"
    echo "$CONF" | jq .
    echo -e "${GREEN}===============================================${PLAIN}"
    echo -e "\n${YELLOW}>>>> 节点分享链接 <<<<${PLAIN}"

    if [[ -f "$LINK_DIR/${TAG}.link" ]]; then
        echo -e "${BLUE}$(cat "$LINK_DIR/${TAG}.link")${PLAIN}"
    else
        echo -e "${RED}未找到持久化链接文件，尝试从配置生成...${PLAIN}"
        SNI=$(echo "$CONF" | jq -r '.tls.server_name // ""')
        HOST=${SNI:-$IP}
        case $TYPE in
            vless)
                local UUID; UUID=$(echo "$CONF" | jq -r '.users[0].uuid')
                local SID;  SID=$(echo  "$CONF" | jq -r '.tls.reality.short_id[0] // ""')
                if [[ -n "$SID" ]]; then
                    echo -e "${RED}Reality 节点公钥 (pbk) 未存储于 config.json。${PLAIN}"
                    echo -e "${YELLOW}请查看 $LINK_DIR/${TAG}.link，或删除重建该节点. ${PLAIN}"
                else
                    local WSPATH; WSPATH=$(echo "$CONF" | jq -r '.transport.path // ""')
                    echo -e "${BLUE}vless://$UUID@$HOST:$PORT?encryption=none&security=tls&type=ws&host=$SNI&path=$WSPATH#$TAG${PLAIN}"
                fi ;;
            tuic)
                local UUID PASS
                UUID=$(echo "$CONF" | jq -r '.users[0].uuid')
                PASS=$(echo "$CONF" | jq -r '.users[0].password')
                echo -e "${BLUE}tuic://$UUID:$PASS@$HOST:$PORT?congestion_control=bbr&sni=$SNI&alpn=h3#$TAG${PLAIN}" ;;
            hysteria2)
                local PASS; PASS=$(echo "$CONF" | jq -r '.users[0].password')
                local OBFS_T OBFS_P OBFS_Q=""
                OBFS_T=$(echo "$CONF" | jq -r '.obfs.type // ""')
                OBFS_P=$(echo "$CONF" | jq -r '.obfs.password // ""')
                [[ -n "$OBFS_T" ]] && OBFS_Q="&obfs=${OBFS_T}&obfs-password=${OBFS_P}"
                [[ -f "$HOP_DIR/${TAG}.range" ]] && OBFS_Q="${OBFS_Q}&mport=$(cat "$HOP_DIR/${TAG}.range")"
                echo -e "${BLUE}hysteria2://$PASS@$HOST:$PORT?sni=$SNI${OBFS_Q}#$TAG${PLAIN}" ;;
            shadowsocks)
                local METHOD PASS
                METHOD=$(echo "$CONF" | jq -r .method)
                PASS=$(echo   "$CONF" | jq -r .password)
                echo -e "${BLUE}ss://$(_ss_userinfo "$METHOD" "$PASS")@$IP:$PORT#$TAG${PLAIN}" ;;
            anytls)
                local PASS; PASS=$(echo "$CONF" | jq -r '.users[0].password // ""')
                local INS;  INS=$(echo  "$CONF" | jq -r '.tls.insecure // false')
                local IV=0; [[ "$INS" == "true" ]] && IV=1
                if [[ -n "$(echo "$CONF" | jq -r '.tls.reality.short_id[0] // ""')" ]]; then
                    echo -e "${RED}Reality 节点公钥 (pbk) 未存储于 config.json。${PLAIN}"
                    echo -e "${YELLOW}请查看 $LINK_DIR/${TAG}.link，或删除重建该节点。${PLAIN}"
                else
                    echo -e "${BLUE}anytls://$PASS@$HOST:$PORT?sni=$SNI&insecure=$IV#$TAG${PLAIN}"
                fi ;;
            http)
                local USER PASS
                USER=$(echo "$CONF" | jq -r '.users[0].username // ""')
                PASS=$(echo "$CONF" | jq -r '.users[0].password // ""')
                [[ -n "$USER" ]] && echo -e "${BLUE}https://$USER:$PASS@$HOST:$PORT#$TAG${PLAIN}" \
                                 || echo -e "${BLUE}https://$HOST:$PORT#$TAG${PLAIN}" ;;
            trojan)
                local PASS; PASS=$(echo "$CONF" | jq -r '.users[0].password // ""')
                local INS;  INS=$(echo  "$CONF" | jq -r '.tls.insecure // false')
                local IV=0; [[ "$INS" == "true" ]] && IV=1
                echo -e "${BLUE}trojan://$PASS@$HOST:$PORT?security=tls&sni=$SNI&allowInsecure=$IV#$TAG${PLAIN}" ;;
            *) echo -e "${RED}暂不支持该协议 ($TYPE) 的链接还原${PLAIN}" ;;
        esac
    fi
    echo ""; pause
}

edit_node() {
    if [[ ! -f "$SB_BIN" ]] && ! command -v sing-box &>/dev/null; then
        echo -e "${RED}✘ 未检测到 sing-box，请先安装${PLAIN}"; pause; return; fi

    clear
    echo -e "${YELLOW}--- 修改/删除节点配置 ---${PLAIN}"
    local count; count=$(jq '.inbounds | length' "$CONFIG_FILE")
    [[ "$count" -eq 0 ]] && echo "暂无入站节点" && pause && return

    jq -r '.inbounds[] | "Tag: \(.tag) | Type: \(.type) | Port: \(.listen_port)"' "$CONFIG_FILE" | cat -n
    read -r -p "请选择序号 (q返回): " idx
    [[ "$idx" == "q" || -z "$idx" ]] && return
    if ! validate_index "$idx" "$count"; then pause; return; fi

    local i=$((idx-1))
    local TAG; TAG=$(jq -r ".inbounds[$i].tag"  "$CONFIG_FILE")
    local TYPE;TYPE=$(jq -r ".inbounds[$i].type" "$CONFIG_FILE")
    [[ "$TAG" == "null" ]] && echo -e "${RED}选择无效${PLAIN}" && pause && return

    echo -e "\n${CYAN}当前节点: $TAG ($TYPE)${PLAIN}"
    echo "1. 修改端口"
    echo "2. 修改 UUID / 密码"
    echo "3. 修改 SNI"
    echo "4. 删除此节点 (自动清理关联路由)"
    echo "0. 返回"
    read -r -p "请选择操作: " op

    case $op in
        1)
            read -r -p "新端口: " NEW_PORT; [[ -z "$NEW_PORT" ]] && return
            if ! check_port "$NEW_PORT"; then pause; return; fi
            make_tmp
            jq --argjson i "$i" --arg p "$NEW_PORT" '.inbounds[$i].listen_port = ($p|tonumber)' "$CONFIG_FILE" > "$_TMP_JSON"
            ;;
        2)
            # [F10] TUIC 同时有 uuid 和 password，分别处理
            if [[ "$TYPE" == "tuic" ]]; then
                read -r -p "新 UUID (回车跳过): " NEW_UUID
                read -r -p "新密码   (回车跳过): " NEW_PASS
                [[ -z "$NEW_UUID" && -z "$NEW_PASS" ]] && return
                make_tmp
                jq --argjson i "$i" --arg u "$NEW_UUID" --arg p "$NEW_PASS" '
                    (if $u != "" then .inbounds[$i].users[0].uuid     = $u else . end) |
                    (if $p != "" then .inbounds[$i].users[0].password = $p else . end)' \
                    "$CONFIG_FILE" > "$_TMP_JSON"
            else
                local AUTH_PATH='["users",0,"uuid"]'
                [[ "$TYPE" =~ ^(trojan|hysteria2|http)$ ]] && AUTH_PATH='["users",0,"password"]'
                [[ "$TYPE" == "shadowsocks" ]]              && AUTH_PATH='["password"]'
                read -r -p "新凭证: " NEW_AUTH; [[ -z "$NEW_AUTH" ]] && return
                make_tmp
                jq --argjson i "$i" --argjson ap "$AUTH_PATH" --arg v "$NEW_AUTH" \
                    '.inbounds[$i] |= setpath($ap; $v)' "$CONFIG_FILE" > "$_TMP_JSON"
            fi
            ;;
        3)
            read -r -p "新 SNI: " NEW_SNI; [[ -z "$NEW_SNI" ]] && return
            make_tmp
            jq --argjson i "$i" --arg s "$NEW_SNI" '
                .inbounds[$i].tls.server_name = $s |
                if .inbounds[$i].tls.reality then
                    .inbounds[$i].tls.reality.handshake.server = $s
                else . end' "$CONFIG_FILE" > "$_TMP_JSON"
            ;;
        4)
            read -r -p "确定删除 $TAG 及关联路由？(y/n): " confirm
            [[ "$confirm" != "y" ]] && return
            make_tmp
            jq --arg tag "$TAG" '
                (if .route.rules then del(.route.rules[] | select(
                    .inbound == $tag or
                    ((.inbound|type)=="array" and (.inbound|any(.==$tag)))
                )) else . end) |
                del(.inbounds[] | select(.tag == $tag))
            ' "$CONFIG_FILE" > "$_TMP_JSON"
            if save_and_restart; then
                rm -f "$LINK_DIR/${TAG}.link"
                _hop_remove "$TAG"
                refresh_sub
                echo -e "${GREEN}✔ 节点及关联路由已删除${PLAIN}"
            fi
            pause; return
            ;;
        *) return ;;
    esac

    if [[ -n "$_TMP_JSON" && -f "$_TMP_JSON" ]]; then
        if save_and_restart; then
            echo -e "${GREEN}✔ 配置已更新！${PLAIN}"
            local CONF PORT IP SNI NEW_LINK
            CONF=$(jq -c ".inbounds[] | select(.tag == \"$TAG\")" "$CONFIG_FILE")
            [[ -z "$CONF" ]] && pause && return
            PORT=$(echo "$CONF" | jq -r .listen_port)
            IP=$(get_ip)
            SNI=$(echo "$CONF" | jq -r '.tls.server_name // ""')

            case $TYPE in
                vless)
                    local UUID SID FLOW
                    UUID=$(echo "$CONF" | jq -r '.users[0].uuid')
                    SID=$(echo  "$CONF" | jq -r '.tls.reality.short_id[0] // ""')
                    FLOW=$(echo "$CONF" | jq -r '.users[0].flow // ""')
                    if [[ -n "$SID" ]]; then
                        # [F07] 从旧 .link 文件读取 pbk，避免丢失
                        local OLD_PBK=""
                        [[ -f "$LINK_DIR/${TAG}.link" ]] && \
                            OLD_PBK=$(grep -oP '(?<=pbk=)[^&]+' "$LINK_DIR/${TAG}.link" 2>/dev/null || true)
                        if [[ -n "$OLD_PBK" ]]; then
                            NEW_LINK="vless://$UUID@$IP:$PORT?security=reality&sni=$SNI&fp=chrome&pbk=$OLD_PBK&sid=$SID&type=tcp&flow=$FLOW#$TAG"
                        else
                            echo -e "${YELLOW}⚠ 无法获取 Reality 公钥，建议删除重建节点。${PLAIN}"
                        fi
                    else
                        local WSPATH; WSPATH=$(echo "$CONF" | jq -r '.transport.path // ""')
                        NEW_LINK="vless://$UUID@${SNI:-$IP}:$PORT?encryption=none&security=tls&type=ws&host=$SNI&path=$WSPATH#$TAG"
                    fi ;;
                trojan)
                    local PASS; PASS=$(echo "$CONF" | jq -r '.users[0].password')
                    NEW_LINK="trojan://$PASS@$IP:$PORT?security=tls&sni=$SNI&allowInsecure=1#$TAG" ;;
                hysteria2)
                    local PASS OT OP OLD_INS="" HQ
                    PASS=$(echo "$CONF" | jq -r '.users[0].password')
                    [[ -f "$LINK_DIR/${TAG}.link" ]] && \
                        OLD_INS=$(grep -oP '(?<=insecure=)[^&#]+' "$LINK_DIR/${TAG}.link" 2>/dev/null | head -n1)
                    HQ="sni=$SNI&insecure=${OLD_INS:-1}"
                    OT=$(echo "$CONF" | jq -r '.obfs.type // ""'); OP=$(echo "$CONF" | jq -r '.obfs.password // ""')
                    [[ -n "$OT" ]] && HQ="${HQ}&obfs=${OT}&obfs-password=${OP}"
                    if [[ -f "$HOP_DIR/${TAG}.range" ]]; then
                        local HR; HR=$(cat "$HOP_DIR/${TAG}.range")
                        _hop_apply "$TAG" "$PORT" "$HR" >/dev/null
                        HQ="${HQ}&mport=${HR}"
                    fi
                    NEW_LINK="hysteria2://$PASS@$IP:$PORT?${HQ}#$TAG" ;;
                tuic)
                    local UUID PASS
                    UUID=$(echo "$CONF" | jq -r '.users[0].uuid')
                    PASS=$(echo "$CONF" | jq -r '.users[0].password')
                    NEW_LINK="tuic://$UUID:$PASS@$IP:$PORT?congestion_control=bbr&sni=$SNI&alpn=h3&allow_insecure=1#$TAG" ;;
                shadowsocks)
                    local METHOD PASS
                    METHOD=$(echo "$CONF" | jq -r .method)
                    PASS=$(echo   "$CONF" | jq -r .password)
                    NEW_LINK="ss://$(_ss_userinfo "$METHOD" "$PASS")@$IP:$PORT#$TAG" ;;
            esac
            if [[ -n "$NEW_LINK" ]]; then
                echo "$NEW_LINK" > "$LINK_DIR/${TAG}.link"
                echo -e "新分享链接:\n${BLUE}$NEW_LINK${PLAIN}"
            fi
        fi
    fi
    pause
}

# ==============================================================
# parse_proxy_link — 全协议解析
# 支持: ss:// socks5:// https:// vless:// trojan:// hysteria2:// hy2:// tuic://
# 输出全局变量: hop_type R_ADDR R_PORT R_PASS R_USER R_METHOD
#               R_UUID R_SNI R_FLOW R_PBK R_SID R_ALPN
#               R_TLS_INSECURE R_TRANSPORT R_WS_PATH R_NAME
# ==============================================================
parse_proxy_link() {
    local link=$1
    local content qs host_port user_info

    hop_type="" R_ADDR="" R_PORT="" R_PASS="" R_USER="" R_METHOD=""
    R_UUID="" R_SNI="" R_FLOW="" R_PBK="" R_SID="" R_ALPN="" R_FP="" R_OBFS="" R_OBFS_PW="" R_HOPS_JSON=""
    R_TLS_INSECURE="0" R_TRANSPORT="tcp" R_WS_PATH="" R_NAME=""

    R_NAME=$(echo "$link" | grep -oP '(?<=#)[^#]*$' | _urldecode 2>/dev/null || true)

    if [[ "$link" =~ ^ss:// ]]; then
        hop_type=1
        content=$(echo "$link" | sed 's|ss://||' | cut -d'#' -f1)
        if [[ "$content" == *"@"* ]]; then
            local b64_part; b64_part=$(echo "$content" | cut -d'@' -f1)
            host_port=$(echo "$content" | cut -d'@' -f2 | cut -d'/' -f1 | cut -d'?' -f1)
            local decoded; decoded=$(echo "$b64_part" | tr '_-' '/+' | \
                awk '{l=length($0)%4;if(l==2)$0=$0"==";else if(l==3)$0=$0"=";print}' | base64 -d 2>/dev/null)
            R_METHOD=$(echo "$decoded" | cut -d':' -f1)
            R_PASS=$(echo   "$decoded" | cut -d':' -f2-)
        else
            local decoded; decoded=$(echo "$content" | tr '_-' '/+' | \
                awk '{l=length($0)%4;if(l==2)$0=$0"==";else if(l==3)$0=$0"=";print}' | base64 -d 2>/dev/null)
            if [[ "$decoded" =~ ^(.+):(.+)@(.+):([0-9]+) ]]; then
                R_METHOD="${BASH_REMATCH[1]}"; R_PASS="${BASH_REMATCH[2]}"
                host_port="${BASH_REMATCH[3]}:${BASH_REMATCH[4]}"
            fi
        fi
        R_ADDR=$(echo "$host_port" | cut -d':' -f1)
        R_PORT=$(echo "$host_port" | cut -d':' -f2)

    elif [[ "$link" =~ ^socks5?:// ]]; then
        hop_type=2
        content=$(echo "$link" | sed 's|socks5\?://||' | cut -d'#' -f1)
        if [[ "$content" == *"@"* ]]; then
            user_info=$(echo "$content" | cut -d'@' -f1)
            host_port=$(echo "$content" | cut -d'@' -f2 | cut -d'/' -f1 | cut -d'?' -f1)
            R_USER=$(echo "$user_info" | cut -d':' -f1)
            R_PASS=$(echo "$user_info" | cut -d':' -f2-)
        else
            host_port=$(echo "$content" | cut -d'/' -f1 | cut -d'?' -f1)
        fi
        R_ADDR=$(echo "$host_port" | cut -d':' -f1)
        R_PORT=$(echo "$host_port" | cut -d':' -f2)

    elif [[ "$link" =~ ^https:// ]]; then
        hop_type=3
        content=$(echo "$link" | sed 's|https://||' | cut -d'#' -f1)
        if [[ "$content" == *"@"* ]]; then
            user_info=$(echo "$content" | cut -d'@' -f1)
            host_port=$(echo "$content" | cut -d'@' -f2 | cut -d'/' -f1 | cut -d'?' -f1)
            R_USER=$(echo "$user_info" | cut -d':' -f1)
            R_PASS=$(echo "$user_info" | cut -d':' -f2-)
        else
            host_port=$(echo "$content" | cut -d'/' -f1 | cut -d'?' -f1)
        fi
        R_ADDR=$(echo "$host_port" | cut -d':' -f1)
        R_PORT=$(echo "$host_port" | cut -d':' -f2)

    elif [[ "$link" =~ ^vless:// ]]; then
        hop_type=4
        content=$(echo "$link" | sed 's|vless://||' | cut -d'#' -f1)
        R_UUID=$(echo "$content" | cut -d'@' -f1)
        host_port=$(echo "$content" | cut -d'@' -f2 | cut -d'?' -f1)
        qs=$(echo "$content" | grep -o '?.*' | cut -c2-)
        if [[ "$host_port" =~ ^\[([^\]]+)\]:([0-9]+)$ ]]; then
            R_ADDR="${BASH_REMATCH[1]}"; R_PORT="${BASH_REMATCH[2]}"
        else
            R_ADDR=$(echo "$host_port" | cut -d':' -f1)
            R_PORT=$(echo "$host_port" | cut -d':' -f2)
        fi
        R_SNI=$(_qs_get "$qs" "sni"); [[ -z "$R_SNI" ]] && R_SNI=$(_qs_get "$qs" "host")
        R_FLOW=$(_qs_get "$qs" "flow")
        R_PBK=$(_qs_get "$qs" "pbk")
        R_SID=$(_qs_get "$qs" "sid")
        R_FP=$(_qs_get "$qs" "fp")
        R_TRANSPORT=$(_qs_get "$qs" "type"); R_TRANSPORT=${R_TRANSPORT:-tcp}
        R_WS_PATH=$(_qs_get "$qs" "path")
        local ins; ins=$(_qs_get "$qs" "allowInsecure")
        [[ "$ins" == "1" || "$ins" == "true" ]] && R_TLS_INSECURE="1"
        R_PASS="$R_UUID"

    elif [[ "$link" =~ ^trojan:// ]]; then
        hop_type=5
        content=$(echo "$link" | sed 's|trojan://||' | cut -d'#' -f1)
        R_PASS=$(echo "$content" | cut -d'@' -f1)
        host_port=$(echo "$content" | cut -d'@' -f2 | cut -d'?' -f1)
        qs=$(echo "$content" | grep -o '?.*' | cut -c2-)
        if [[ "$host_port" =~ ^\[([^\]]+)\]:([0-9]+)$ ]]; then
            R_ADDR="${BASH_REMATCH[1]}"; R_PORT="${BASH_REMATCH[2]}"
        else
            R_ADDR=$(echo "$host_port" | cut -d':' -f1)
            R_PORT=$(echo "$host_port" | cut -d':' -f2)
        fi
        R_SNI=$(_qs_get "$qs" "sni"); [[ -z "$R_SNI" ]] && R_SNI=$(_qs_get "$qs" "host")
        R_TRANSPORT=$(_qs_get "$qs" "type"); R_TRANSPORT=${R_TRANSPORT:-tcp}
        R_WS_PATH=$(_qs_get "$qs" "path")
        local ins; ins=$(_qs_get "$qs" "allowInsecure")
        [[ "$ins" == "1" || "$ins" == "true" ]] && R_TLS_INSECURE="1"

    elif [[ "$link" =~ ^(hysteria2|hy2):// ]]; then
        hop_type=6
        content=$(echo "$link" | sed 's|hysteria2://||;s|hy2://||' | cut -d'#' -f1)
        if [[ "$content" == *"@"* ]]; then
            R_PASS=$(echo "$content" | cut -d'@' -f1)
            host_port=$(echo "$content" | cut -d'@' -f2 | cut -d'?' -f1)
        else
            host_port=$(echo "$content" | cut -d'?' -f1)
        fi
        qs=$(echo "$content" | grep -o '?.*' | cut -c2-)
        if [[ "$host_port" =~ ^\[([^\]]+)\]:([0-9]+)$ ]]; then
            R_ADDR="${BASH_REMATCH[1]}"; R_PORT="${BASH_REMATCH[2]}"
        else
            R_ADDR=$(echo "$host_port" | cut -d':' -f1)
            R_PORT=$(echo "$host_port" | cut -d':' -f2)
        fi
        R_SNI=$(_qs_get "$qs" "sni")
        R_OBFS=$(_qs_get "$qs" "obfs"); R_OBFS_PW=$(_qs_get "$qs" "obfs-password")
        # 端口跳跃：支持 host:443,5000-6000 以及 ?mport=5000-6000 两种写法
        local _hp; _hp=$(_qs_get "$qs" "mport")
        if [[ -z "$_hp" && "$R_PORT" =~ [,-] ]]; then _hp="$R_PORT"; fi
        [[ "$R_PORT" =~ [,-] ]] && R_PORT="${R_PORT%%[,-]*}"
        if [[ -n "$_hp" ]]; then
            R_HOPS_JSON=$(echo "$_hp" | tr ',' '\n' | awk NF | sed -E 's/^([0-9]+)$/\1:\1/; s/-/:/' | jq -R . | jq -s -c .)
        fi
        local ins; ins=$(_qs_get "$qs" "insecure")
        [[ "$ins" == "1" || "$ins" == "true" ]] && R_TLS_INSECURE="1"

    elif [[ "$link" =~ ^tuic:// ]]; then
        hop_type=7
        content=$(echo "$link" | sed 's|tuic://||' | cut -d'#' -f1)
        local auth_part; auth_part=$(echo "$content" | cut -d'@' -f1)
        host_port=$(echo "$content" | cut -d'@' -f2 | cut -d'?' -f1)
        qs=$(echo "$content" | grep -o '?.*' | cut -c2-)
        R_UUID=$(echo "$auth_part" | cut -d':' -f1)
        R_PASS=$(echo "$auth_part" | cut -d':' -f2-)
        if [[ "$host_port" =~ ^\[([^\]]+)\]:([0-9]+)$ ]]; then
            R_ADDR="${BASH_REMATCH[1]}"; R_PORT="${BASH_REMATCH[2]}"
        else
            R_ADDR=$(echo "$host_port" | cut -d':' -f1)
            R_PORT=$(echo "$host_port" | cut -d':' -f2)
        fi
        R_SNI=$(_qs_get "$qs" "sni")
        R_ALPN=$(_qs_get "$qs" "alpn")
        local ins; ins=$(_qs_get "$qs" "allow_insecure")
        [[ "$ins" == "1" || "$ins" == "true" ]] && R_TLS_INSECURE="1"

    elif [[ "$link" =~ ^anytls:// ]]; then
        hop_type=8 # <-- 为 AnyTLS 分配新的 hop_type
        content=$(echo "$link" | sed 's|anytls://||' | cut -d'#' -f1)
        R_PASS=$(echo "$content" | cut -d'@' -f1)
        host_port=$(echo "$content" | cut -d'@' -f2 | cut -d'?' -f1)
        qs=$(echo "$content" | grep -o '?.*' | cut -c2-)
        if [[ "$host_port" =~ ^\[([^\]]+)\]:([0-9]+)$ ]]; then
            R_ADDR="${BASH_REMATCH[1]}"; R_PORT="${BASH_REMATCH[2]}"
        else
            R_ADDR=$(echo "$host_port" | cut -d':' -f1)
            R_PORT=$(echo "$host_port" | cut -d':' -f2)
        fi
        R_SNI=$(_qs_get "$qs" "sni"); [[ -z "$R_SNI" ]] && R_SNI=$(_qs_get "$qs" "host")
        R_PBK=$(_qs_get "$qs" "pbk"); R_SID=$(_qs_get "$qs" "sid"); R_FP=$(_qs_get "$qs" "fp")
        local ins; ins=$(_qs_get "$qs" "insecure"); [[ -z "$ins" ]] && ins=$(_qs_get "$qs" "allow_insecure")
        [[ "$ins" == "1" || "$ins" == "true" ]] && R_TLS_INSECURE="1"
    fi
}

# ==============================================================
# link_to_outbound_json — 把 parse_proxy_link 结果转为出站 JSON
# [F05] 修正 Socks5/HTTP jq 双对象 + 语法
# [F06] insecure 统一转为 jq boolean 字面量
# ==============================================================
link_to_outbound_json() {
    local tag=${1:-"node-$(date +%s)"}
    local ins_bool; ins_bool=$([[ "$R_TLS_INSECURE" == "1" ]] && echo "true" || echo "false")
    local json=""

    case "$hop_type" in
        1) # Shadowsocks
            json=$(jq -n \
                --arg t "$tag" --arg s "$R_ADDR" --arg p "$R_PORT" \
                --arg m "$R_METHOD" --arg pw "$R_PASS" \
                '{"type":"shadowsocks","tag":$t,"server":$s,
                  "server_port":($p|tonumber),"method":$m,"password":$pw}')
            ;;
        2) # Socks5 — [F05]
            if [[ -n "$R_USER" ]]; then
                json=$(jq -n \
                    --arg t "$tag" --arg s "$R_ADDR" --arg p "$R_PORT" \
                    --arg u "$R_USER" --arg pw "$R_PASS" \
                    '{"type":"socks","tag":$t,"server":$s,
                      "server_port":($p|tonumber),"version":"5",
                      "username":$u,"password":$pw}')
            else
                json=$(jq -n \
                    --arg t "$tag" --arg s "$R_ADDR" --arg p "$R_PORT" \
                    '{"type":"socks","tag":$t,"server":$s,
                      "server_port":($p|tonumber),"version":"5"}')
            fi
            ;;
        3) # HTTP/HTTPS 代理 — [F05][F06]
            if [[ -n "$R_USER" ]]; then
                json=$(jq -n \
                    --arg t "$tag" --arg s "$R_ADDR" --arg p "$R_PORT" \
                    --arg u "$R_USER" --arg pw "$R_PASS" \
                    --argjson ins "$ins_bool" \
                    '{"type":"http","tag":$t,"server":$s,
                      "server_port":($p|tonumber),
                      "username":$u,"password":$pw,
                      "tls":{"enabled":true,"insecure":$ins}}')
            else
                json=$(jq -n \
                    --arg t "$tag" --arg s "$R_ADDR" --arg p "$R_PORT" \
                    --argjson ins "$ins_bool" \
                    '{"type":"http","tag":$t,"server":$s,
                      "server_port":($p|tonumber),
                      "tls":{"enabled":true,"insecure":$ins}}')
            fi
            ;;
        4) # VLESS — [F06]
            local tls_obj transport_obj="null"
            if [[ -n "$R_PBK" ]]; then
                tls_obj=$(jq -n \
                    --arg sni "$R_SNI" --arg pbk "$R_PBK" --arg sid "$R_SID" \
                    --arg fp "${R_FP:-chrome}" --argjson ins "$ins_bool" \
                    '{"enabled":true,"server_name":$sni,"insecure":$ins,
                      "utls":{"enabled":true,"fingerprint":$fp},
                      "reality":{"enabled":true,"public_key":$pbk,"short_id":$sid}}')
            else
                tls_obj=$(jq -n \
                    --arg sni "$R_SNI" --argjson ins "$ins_bool" \
                    '{"enabled":true,"server_name":$sni,"insecure":$ins}')
            fi
            [[ "$R_TRANSPORT" == "ws"   ]] && transport_obj=$(jq -n --arg p "$R_WS_PATH" '{"type":"ws","path":$p}')
            [[ "$R_TRANSPORT" == "grpc" ]] && transport_obj=$(jq -n --arg p "$R_WS_PATH" '{"type":"grpc","service_name":$p}')
            if [[ -n "$R_FLOW" ]]; then
                json=$(jq -n \
                    --arg t "$tag" --arg s "$R_ADDR" --arg p "$R_PORT" \
                    --arg uuid "$R_UUID" --arg flow "$R_FLOW" \
                    --argjson tls "$tls_obj" --argjson tr "$transport_obj" \
                    '{"type":"vless","tag":$t,"server":$s,
                      "server_port":($p|tonumber),"uuid":$uuid,"flow":$flow,"tls":$tls}
                     + (if $tr != null then {"transport":$tr} else {} end)')
            else
                json=$(jq -n \
                    --arg t "$tag" --arg s "$R_ADDR" --arg p "$R_PORT" \
                    --arg uuid "$R_UUID" \
                    --argjson tls "$tls_obj" --argjson tr "$transport_obj" \
                    '{"type":"vless","tag":$t,"server":$s,
                      "server_port":($p|tonumber),"uuid":$uuid,"tls":$tls}
                     + (if $tr != null then {"transport":$tr} else {} end)')
            fi
            ;;
        5) # Trojan — [F06]
            local tls_obj transport_obj="null"
            tls_obj=$(jq -n --arg sni "$R_SNI" --argjson ins "$ins_bool" \
                '{"enabled":true,"server_name":$sni,"insecure":$ins}')
            [[ "$R_TRANSPORT" == "ws" ]] && transport_obj=$(jq -n --arg p "$R_WS_PATH" '{"type":"ws","path":$p}')
            json=$(jq -n \
                --arg t "$tag" --arg s "$R_ADDR" --arg p "$R_PORT" \
                --arg pw "$R_PASS" --argjson tls "$tls_obj" --argjson tr "$transport_obj" \
                '{"type":"trojan","tag":$t,"server":$s,
                  "server_port":($p|tonumber),"password":$pw,"tls":$tls}
                 + (if $tr != null then {"transport":$tr} else {} end)')
            ;;
        6) # Hysteria2 — [F06]
            local tls_obj
            tls_obj=$(jq -n --arg sni "$R_SNI" --argjson ins "$ins_bool" \
                '{"enabled":true,"server_name":$sni,"insecure":$ins}')
            json=$(jq -n \
                --arg t "$tag" --arg s "$R_ADDR" --arg p "$R_PORT" \
                --arg pw "$R_PASS" --argjson tls "$tls_obj" \
                --arg ot "$R_OBFS" --arg op "$R_OBFS_PW" --argjson sp "${R_HOPS_JSON:-[]}" \
                '{"type":"hysteria2","tag":$t,"server":$s,
                  "server_port":($p|tonumber),"password":$pw,"tls":$tls}
                 + (if $ot != "" then {"obfs":{"type":$ot,"password":$op}} else {} end)
                 + (if ($sp|length) > 0 then {"server_ports":$sp} else {} end)')
            ;;
        7) # TUIC — [F06]
            local alpn_json="[]"
            [[ -n "$R_ALPN" ]] && alpn_json=$(echo "$R_ALPN" | tr ',' '\n' | jq -R . | jq -s .)
            local tls_obj
            tls_obj=$(jq -n \
                --arg sni "$R_SNI" --argjson alpn "$alpn_json" --argjson ins "$ins_bool" \
                '{"enabled":true,"server_name":$sni,"insecure":$ins,"alpn":$alpn}')
            json=$(jq -n \
                --arg t "$tag" --arg s "$R_ADDR" --arg p "$R_PORT" \
                --arg uuid "$R_UUID" --arg pw "$R_PASS" --argjson tls "$tls_obj" \
                '{"type":"tuic","tag":$t,"server":$s,
                  "server_port":($p|tonumber),"uuid":$uuid,"password":$pw,
                  "congestion_control":"bbr","tls":$tls}')
            ;;
        8) # AnyTLS - 客户端/出站只需 password
            local tls_obj
            tls_obj=$(jq -n --arg sni "$R_SNI" --argjson ins "$ins_bool" \
                --arg fp "${R_FP:-chrome}" --arg pbk "$R_PBK" --arg sid "$R_SID" \
                '{"enabled":true,"server_name":$sni,"insecure":$ins,"utls":{"enabled":true,"fingerprint":$fp}}
                 + (if $pbk != "" then {"reality":{"enabled":true,"public_key":$pbk,"short_id":$sid}} else {} end)')
            json=$(jq -n \
                --arg t "$tag" --arg s "$R_ADDR" --arg p "$R_PORT" \
                --arg pw "$R_PASS" --argjson tls "$tls_obj" \
                '{"type":"anytls","tag":$t,"server":$s,
                  "server_port":($p|tonumber),"password":$pw,"tls":$tls}')
            ;;
        *) echo ""; return 1 ;;
    esac
    echo "$json"
}

manage_routing() {
    local rt_choice IN_TAGS OUT_TAG OUT_JSON RULE_JSON
    local idx LOCAL_TAG RAW_LINK NEW_RULE_JSON

    while true; do
        clear
        echo -e "${YELLOW}================================================${PLAIN}"
        echo -e "${YELLOW}         路由分流与链式代理管理${PLAIN}"
        echo -e "${YELLOW}================================================${PLAIN}"
        echo -e "${CYAN}--- 常规网站分流 ---${PLAIN}"
        echo " 1. 添加分流规则"
        echo " 2. 查看当前分流规则"
        echo " 3. 删除特定分流规则"
        echo -e "\n${CYAN}--- 链式代理与跳板 ---${PLAIN}"
        echo " 4. 添加跳转节点 (链式代理)"
        echo " 5. 查看当前活跃链式链路"
        echo " 6. 重置入站规则 (恢复直连)"
        echo "------------------------------------------------"
        echo " 0. 返回主菜单"
        echo "------------------------------------------------"
        read -r -p "请选择: " rt_choice

        case $rt_choice in
            1) # 添加分流规则
                echo -e "\n${CYAN}1. 选择来源入站:${PLAIN}"
                local in_count; in_count=$(jq '.inbounds | length' "$CONFIG_FILE")
                [[ "$in_count" -eq 0 ]] && echo -e "${RED}无入站配置${PLAIN}" && pause && continue
                jq -r '.inbounds | keys[] as $i | "\($i+1)) Tag: \(.[$i].tag) [\(.[$i].type)]"' "$CONFIG_FILE"
                read -r -p "序号 (逗号隔开, 回车=全部): " in_idxs

                if [[ -z "$in_idxs" ]]; then
                    IN_TAGS="null"
                else
                    local invalid=0
                    while IFS= read -r i; do
                        validate_index "$i" "$in_count" 2>/dev/null || invalid=1
                    done < <(echo "$in_idxs" | tr ',' '\n')
                    [[ "$invalid" -eq 1 ]] && pause && continue
                    IN_TAGS=$(echo "$in_idxs" | tr ',' '\n' | while read -r i; do
                        jq -r ".inbounds[$((i-1))].tag" "$CONFIG_FILE"
                    done | jq -R . | jq -s . -c)
                fi

                echo -e "\n${CYAN}2. 匹配目标:${PLAIN}"
                echo "1) 全部流量 | 2) 域名 | 3) GeoSite | 4) IP/CIDR"
                read -r -p "选择 [1-4]: " target_type
                local RULE_PART="{}" RS_JSON="[]"
                case $target_type in
                    2) read -r -p "域名: " val; RULE_PART=$(echo "$val" | tr ',' '\n' | jq -R . | jq -s '{"domain":.}' -c) ;;
                    3) # [v2.5] geosite 字段已在 sing-box 1.12.0 移除，改用 SagerNet/sing-geosite 的远程规则集
                       read -r -p "GeoSite 名称 (如 netflix,openai，逗号隔开): " val
                       val=$(echo "$val" | tr -d ' ')
                       if [[ -z "$val" || ! "$val" =~ ^[A-Za-z0-9@!,_-]+$ ]]; then
                           echo -e "${RED}✘ 名称无效${PLAIN}"; pause; continue; fi
                       RS_JSON=$(echo "$val" | tr ',' '\n' | awk NF | jq -R '{"type":"remote","tag":("geosite-"+.),"format":"binary","url":("https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-"+.+".srs")}' | jq -s -c .)
                       RULE_PART=$(echo "$RS_JSON" | jq -c '{"rule_set":[.[].tag]}') ;;
                    4) read -r -p "IP/CIDR: " val; RULE_PART=$(echo "$val" | tr ',' '\n' | jq -R . | jq -s '{"ip_cidr":.}' -c) ;;
                esac

                echo -e "\n${CYAN}3. 目标出站:${PLAIN}"
                echo "1) 粘贴链接 | 2) 手动输入 | 3) 自动优选 | 4) 轮询分流"
                read -r -p "选择 [1-4]: " out_mode
                OUT_TAG="route-out-$(date +%s)"; OUT_JSON=""

                if [[ "$out_mode" == "1" ]]; then
                    # [F08] 全协议解析
                    read -r -p "链接: " RAW_LINK
                    parse_proxy_link "$RAW_LINK"
                    if [[ -z "$R_ADDR" ]]; then
                        echo -e "${RED}✘ 链接解析失败${PLAIN}"; pause; continue; fi
                    OUT_JSON=$(link_to_outbound_json "$OUT_TAG")
                    if [[ -z "$OUT_JSON" ]]; then
                        echo -e "${RED}✘ 不支持的协议 (hop_type=$hop_type)${PLAIN}"; pause; continue; fi

                elif [[ "$out_mode" == "2" ]]; then
                    echo "1) SS  2) Socks5  3) HTTP/HTTPS"
                    read -r -p "协议: " h_type
                    read -r -p "地址: " R_ADDR; read -r -p "端口: " R_PORT
                    case $h_type in
                        1) read -r -p "加密: " R_METHOD; read -r -p "密码: " R_PASS; hop_type=1 ;;
                        2) read -r -p "用户: " R_USER; read -r -p "密码: " R_PASS; hop_type=2 ;;
                        3) read -r -p "用户: " R_USER; read -r -p "密码: " R_PASS
                           read -r -p "跳过证书验证? [y/N]: " _skip
                           [[ "$_skip" =~ ^[yY]$ ]] && R_TLS_INSECURE="1" || R_TLS_INSECURE="0"
                           hop_type=3 ;;
                        *) echo -e "${RED}无效协议${PLAIN}"; continue ;;
                    esac
                    OUT_JSON=$(link_to_outbound_json "$OUT_TAG")

                elif [[ "$out_mode" == "3" || "$out_mode" == "4" ]]; then
                    echo -e "\n${YELLOW}选择代理成员:${PLAIN}"
                    local ob_count
                    ob_count=$(jq '[.outbounds[] | select(.type!="direct" and .type!="dns" and .type!="block")] | length' "$CONFIG_FILE")
                    jq -r '[.outbounds[] | select(.type!="direct" and .type!="dns" and .type!="block")] |
                        keys[] as $i | "\($i+1)) [\(.[$i].type)] \(.[$i].tag)"' "$CONFIG_FILE"
                    read -r -p "序号 (逗号隔开): " m_idxs
                    [[ -z "$m_idxs" ]] && continue
                    local MEMBER_TAGS
                    MEMBER_TAGS=$(echo "$m_idxs" | tr ',' '\n' | while read -r i; do
                        jq -r ".outbounds[$((i-1))].tag" "$CONFIG_FILE"
                    done | jq -R . | jq -s . -c)
                    OUT_TAG="group-out-$(date +%s)"
                    if [[ "$out_mode" == "3" ]]; then
                        OUT_JSON=$(jq -n --arg t "$OUT_TAG" --argjson m "$MEMBER_TAGS" \
                            '{"type":"urltest","tag":$t,"outbounds":$m,
                              "url":"https://www.gstatic.com/generate_204","interval":"3m0s"}')
                    else
                        OUT_JSON=$(jq -n --arg t "$OUT_TAG" --argjson m "$MEMBER_TAGS" \
                            '{"type":"selector","tag":$t,"outbounds":$m}')
                    fi
                fi

                # [F13] 写入前保护：OUT_JSON 不能为空
                if [[ -z "$OUT_JSON" ]]; then
                    echo -e "${RED}✘ 出站配置为空，已取消${PLAIN}"; pause; continue; fi

                RULE_JSON=$(echo "$RULE_PART" | jq --arg ot "$OUT_TAG" --argjson it "$IN_TAGS" \
                    '. + {"outbound":$ot} + (if $it != null then {"inbound":$it} else {} end)' -c)

                make_tmp
                jq --argjson out_obj "$OUT_JSON" --argjson rule_obj "$RULE_JSON" --argjson rs "$RS_JSON" \
                   '.outbounds += [$out_obj] | .route.rules = [$rule_obj] + .route.rules
                    | . as $c | (if ($rs|length)>0 then .route.rule_set = (($c.route.rule_set // []) + [$rs[] | select(.tag as $t | (($c.route.rule_set // []) | map(.tag) | index($t)) == null)]) else . end)' \
                   "$CONFIG_FILE" > "$_TMP_JSON"
                save_and_restart && echo -e "${GREEN}✔ 分流规则添加成功！${PLAIN}" \
                                 || echo -e "${RED}✖ 规则添加失败（详见上方错误信息）！${PLAIN}"
                pause ;;

            2) # 查看规则
                echo -e "\n${CYAN}当前分流规则:${PLAIN}"
                jq -r '.route.rules | keys[] as $i |
                    "\($i+1)) [入站: \(.[$i].inbound // "全部")] -> [出站: \(.[$i].outbound)]"' "$CONFIG_FILE"
                pause ;;

            3) # 删除规则 — [F16] 用 map+index 替代 del($idxs[])，兼容性更好
                echo -e "\n${YELLOW}删除分流规则序号 (all=全部):${PLAIN}"
                jq -r '.route.rules | keys[] as $i | "\($i+1)) \(.[$i].outbound)"' "$CONFIG_FILE"
                read -r -p "> " d_choice

                local T1; T1=$(make_safe_tmp)
                local T2; T2=$(make_safe_tmp)

                if [[ "$d_choice" == "all" ]]; then
                    jq '.route.rules = [] |
                        .outbounds |= map(select(
                            .tag | (startswith("route-out-") or startswith("group-out-")) | not))' \
                        "$CONFIG_FILE" > "$T1" && mv "$T1" "$CONFIG_FILE" && rm -f "$T2"
                else
                    # 转为0-based索引数组
                    local del_idxs
                    del_idxs=$(echo "$d_choice" | tr ',' '\n' | \
                        grep -E '^[0-9]+$' | awk '{print $1-1}' | jq -R . | jq -s .)
                    jq --argjson dels "$del_idxs" \
                        '.route.rules = [.route.rules | to_entries[] |
                            select(.key as $k | ($dels | index($k)) == null) | .value]' \
                        "$CONFIG_FILE" > "$T1"
                    # 清理不再被规则引用的 route-out/group-out 出站
                    jq '.outbounds |= map(select(
                        ((.tag | (startswith("route-out-") or startswith("group-out-"))) | not) or
                        (.tag as $t | any(.route.rules[]; .outbound == $t))
                    ))' "$T1" > "$T2" && rm -f "$T1"
                    if $SB_BIN check -c "$T2" > /dev/null 2>&1; then
                        mv "$T2" "$CONFIG_FILE"
                    else
                        echo -e "${RED}✖ 语法检查失败，已取消！${PLAIN}"
                        rm -f "$T2"; pause; continue
                    fi
                fi
                systemctl restart sing-box && echo -e "${GREEN}✔ 规则已更新${PLAIN}"
                pause ;;

            4) # 链式代理
                clear
                echo -e "${YELLOW}━━━ 链式代理配置 ━━━${PLAIN}"
                echo -e "${CYAN}架构: 入站 ──▶ 跳板1 ──▶ [跳板2…] ──▶ 落地组 ──▶ 互联网${PLAIN}\n"

                # 步骤1：选入站
                echo -e "${YELLOW}[步骤1] 选择入站:${PLAIN}"
                local in_count; in_count=$(jq '.inbounds | length' "$CONFIG_FILE")
                [[ "$in_count" -eq 0 ]] && echo -e "${RED}无入站配置${PLAIN}" && pause && continue
                jq -r '.inbounds | keys[] as $i |
                    "  \($i+1)) \(.[$i].tag)  [\(.[$i].type):\(.[$i].listen_port)]"' "$CONFIG_FILE"
                read -r -p "序号: " idx; [[ -z "$idx" ]] && continue
                if ! validate_index "$idx" "$in_count"; then pause; continue; fi
                LOCAL_TAG=$(jq -r ".inbounds[$((idx-1))].tag" "$CONFIG_FILE")
                echo -e "  ✔ 入站: ${GREEN}$LOCAL_TAG${PLAIN}\n"

                # 步骤2：落地节点
                echo -e "${YELLOW}[步骤2] 配置落地节点（无 detour）:${PLAIN}"
                _list_base_outbounds() {
                    jq -r '[.outbounds[] | select(
                        .type!="direct" and .type!="dns" and
                        .type!="block" and .type!="urltest" and .type!="selector"
                    )] | keys[] as $i |
                    "  \($i+1)) [\(.[$i].type)] \(.[$i].tag)  \(.[$i].server // ""):\(.[$i].server_port // "")"' "$CONFIG_FILE"
                }
                _count_base_outbounds() {
                    jq '[.outbounds[] | select(
                        .type!="direct" and .type!="dns" and
                        .type!="block" and .type!="urltest" and .type!="selector"
                    )] | length' "$CONFIG_FILE"
                }
                _get_base_ob_tag() {
                    jq -r "[.outbounds[] | select(
                        .type!=\"direct\" and .type!=\"dns\" and
                        .type!=\"block\" and .type!=\"urltest\" and .type!=\"selector\"
                    )] | .[$(($1-1))].tag" "$CONFIG_FILE"
                }

                local base_out_count; base_out_count=$(_count_base_outbounds)
                [[ "$base_out_count" -eq 0 ]] && echo -e "${RED}✘ 无可用出站节点，请先添加${PLAIN}" && pause && continue
                _list_base_outbounds

                echo -e "\n  落地模式: A) 单节点  B) 自动优选  C) 轮询"
                read -r -p "  [A/B/C]: " land_mode; land_mode=${land_mode^^}

                local LAND_FINAL_TAG="" LAND_NEW_JSON="" member_tags_arr=()

                case "$land_mode" in
                    A)
                        read -r -p "  序号: " l_idx
                        if ! validate_index "$l_idx" "$base_out_count"; then pause; continue; fi
                        LAND_FINAL_TAG=$(_get_base_ob_tag "$l_idx")
                        echo -e "  ✔ 落地: ${GREEN}$LAND_FINAL_TAG${PLAIN}" ;;
                    B|C)
                        read -r -p "  序号 (逗号隔开，≥2个): " m_idxs; [[ -z "$m_idxs" ]] && continue
                        local bad=0
                        while IFS= read -r mi; do
                            mi=$(echo "$mi" | tr -d ' ')
                            if ! validate_index "$mi" "$base_out_count" 2>/dev/null; then
                                echo -e "${RED}  序号 $mi 无效${PLAIN}"; bad=1; break; fi
                            member_tags_arr+=( "$(_get_base_ob_tag "$mi")" )
                        done < <(echo "$m_idxs" | tr ',' '\n')
                        [[ "$bad" -eq 1 ]] && pause && continue
                        [[ ${#member_tags_arr[@]} -lt 2 ]] && echo -e "${RED}  至少选 2 个${PLAIN}" && pause && continue
                        local MEMBER_JSON
                        MEMBER_JSON=$(printf '%s\n' "${member_tags_arr[@]}" | jq -R . | jq -s .)
                        LAND_FINAL_TAG="land-$(date +%s)"
                        if [[ "$land_mode" == "B" ]]; then
                            read -r -p "  测速 URL (回车默认): " test_url; test_url=${test_url:-"https://www.gstatic.com/generate_204"}
                            read -r -p "  间隔 (回车=3m): " test_iv; test_iv=${test_iv:-"3m0s"}
                            read -r -p "  容差 ms (回车=50): " tol; tol=${tol:-50}
                            [[ ! "$tol" =~ ^[0-9]+$ ]] && tol=50
                            LAND_NEW_JSON=$(jq -n \
                                --arg t "$LAND_FINAL_TAG" --argjson m "$MEMBER_JSON" \
                                --arg url "$test_url" --arg iv "$test_iv" --argjson tol "$tol" \
                                '{"type":"urltest","tag":$t,"outbounds":$m,"url":$url,"interval":$iv,"tolerance":$tol}')
                            echo -e "  ✔ 自动优选: ${GREEN}$LAND_FINAL_TAG${PLAIN} (${#member_tags_arr[@]} 节点)"
                        else
                            LAND_NEW_JSON=$(jq -n \
                                --arg t "$LAND_FINAL_TAG" --argjson m "$MEMBER_JSON" \
                                '{"type":"selector","tag":$t,"outbounds":$m,"default":($m[0])}')
                            echo -e "  ✔ 轮询组: ${GREEN}$LAND_FINAL_TAG${PLAIN} (${#member_tags_arr[@]} 节点)"
                        fi ;;
                    *) echo -e "${RED}无效${PLAIN}"; pause; continue ;;
                esac

                # 步骤3：跳板
                echo -e "\n${YELLOW}[步骤3] 配置跳板（从靠近落地的一跳开始）:${PLAIN}"
                echo -e "  ${CYAN}先加离落地最近的跳板，最后加离入站最近的跳板${PLAIN}\n"
                local hop_tags=() hop_jsons=()
                local next_tag="$LAND_FINAL_TAG"

                while true; do
                    local hop_num=$(( ${#hop_tags[@]} + 1 ))
                    echo -e "  ${YELLOW}── 跳板 #$hop_num (detour → $next_tag) ──${PLAIN}"
                    echo "  1) 粘贴链接  2) 已有出站  3) 手动输入  0) 完成"
                    read -r -p "  选择: " hop_src
                    [[ "$hop_src" == "0" ]] && break

                    local CUR_HOP_TAG="" CUR_HOP_JSON=""

                    case "$hop_src" in
                        1)
                            read -r -p "  链接: " RAW_LINK
                            parse_proxy_link "$RAW_LINK"
                            [[ -z "$R_ADDR" ]] && echo -e "${RED}  解析失败${PLAIN}" && continue
                            local ns; ns=$(echo "$R_NAME" | tr ' ' '_' | tr -dc 'a-zA-Z0-9._-')
                            CUR_HOP_TAG="hop${hop_num}-${ns:-$(date +%s)}"
                            local raw_j; raw_j=$(link_to_outbound_json "$CUR_HOP_TAG")
                            [[ -z "$raw_j" ]] && echo -e "${RED}  不支持的协议${PLAIN}" && continue
                            CUR_HOP_JSON=$(echo "$raw_j" | jq --arg d "$next_tag" '. + {"detour":$d}')
                            ;;
                        2)
                            local ao_count
                            ao_count=$(jq '[.outbounds[] | select(.type!="direct" and .type!="dns" and .type!="block")] | length' "$CONFIG_FILE")
                            jq -r '[.outbounds[] | select(.type!="direct" and .type!="dns" and .type!="block")] |
                                keys[] as $i | "  \($i+1)) [\(.[$i].type)] \(.[$i].tag)  detour=\(.[$i].detour // "无")"' "$CONFIG_FILE"
                            read -r -p "  序号: " h_idx
                            if ! validate_index "$h_idx" "$ao_count"; then continue; fi
                            CUR_HOP_TAG=$(jq -r "[.outbounds[] | select(.type!=\"direct\" and .type!=\"dns\" and .type!=\"block\")] | .[$(($h_idx-1))].tag" "$CONFIG_FILE")
                            CUR_HOP_JSON=""   # 已有节点，写入阶段直接 patch detour
                            ;;
                        3)
                            # [F11][F17] 用局部变量名避免遮蔽全局 hop_type；手动输入前清除污染
                            echo "  1) SS  2) Socks5  3) HTTPS"
                            read -r -p "  协议: " _proto
                            R_ADDR=""; R_PORT=""; R_USER=""; R_PASS=""; R_METHOD=""; R_TLS_INSECURE="0"
                            read -r -p "  地址: " R_ADDR; read -r -p "  端口: " R_PORT
                            CUR_HOP_TAG="hop${hop_num}-$(date +%s)"
                            case "$_proto" in
                                1) read -r -p "  加密: " R_METHOD; read -r -p "  密码: " R_PASS; hop_type=1 ;;
                                2) read -r -p "  用户: " R_USER;   read -r -p "  密码: " R_PASS; hop_type=2 ;;
                                3) read -r -p "  用户: " R_USER;   read -r -p "  密码: " R_PASS
                                   read -r -p "  跳过证书验证? [y/N]: " _sk
                                   [[ "$_sk" =~ ^[yY]$ ]] && R_TLS_INSECURE="1" || R_TLS_INSECURE="0"
                                   hop_type=3 ;;
                                *) echo -e "${RED}无效协议${PLAIN}"; continue ;;
                            esac
                            local raw_j; raw_j=$(link_to_outbound_json "$CUR_HOP_TAG")
                            [[ -z "$raw_j" ]] && echo -e "${RED}  JSON 生成失败${PLAIN}" && continue
                            CUR_HOP_JSON=$(echo "$raw_j" | jq --arg d "$next_tag" '. + {"detour":$d}')
                            ;;
                        *) echo -e "${RED}无效输入${PLAIN}"; continue ;;
                    esac

                    [[ -z "$CUR_HOP_TAG" ]] && continue
                    hop_tags+=("$CUR_HOP_TAG"); hop_jsons+=("$CUR_HOP_JSON")
                    next_tag="$CUR_HOP_TAG"
                    local prev_label; [[ ${#hop_tags[@]} -eq 1 ]] && prev_label="$LAND_FINAL_TAG" || prev_label="${hop_tags[-2]}"
                    echo -e "  ✔ 跳板 #$hop_num: ${GREEN}$CUR_HOP_TAG${PLAIN} ──▶ detour→${YELLOW}$prev_label${PLAIN}\n"
                done

                [[ ${#hop_tags[@]} -eq 0 ]] && echo -e "${RED}✘ 至少需要一个跳板${PLAIN}" && pause && continue

                local FIRST_HOP_TAG="${hop_tags[-1]}"

                # 步骤4：写入
                echo -e "\n${YELLOW}[步骤4] 写入配置...${PLAIN}"
                echo -ne "  预览: ${BLUE}$LOCAL_TAG${PLAIN}"
                for (( i=${#hop_tags[@]}-1; i>=0; i-- )); do echo -ne " ──▶ ${GREEN}${hop_tags[$i]}${PLAIN}"; done
                echo -e " ──▶ ${YELLOW}$LAND_FINAL_TAG${PLAIN} ──▶ 互联网"

                NEW_RULE_JSON=$(jq -n --arg itag "$LOCAL_TAG" --arg otag "$FIRST_HOP_TAG" \
                    '{"inbound":[$itag],"outbound":$otag}')

                make_tmp; local TMP_CFG="$_TMP_JSON"
                cp "$CONFIG_FILE" "$TMP_CFG"

                [[ -n "$LAND_NEW_JSON" ]] && \
                    jq --argjson o "$LAND_NEW_JSON" '.outbounds += [$o]' "$TMP_CFG" > "${TMP_CFG}.t" && mv "${TMP_CFG}.t" "$TMP_CFG"

                for (( i=0; i<${#hop_tags[@]}; i++ )); do
                    local htag="${hop_tags[$i]}" hjson="${hop_jsons[$i]}"
                    local hdetour; [[ $i -eq 0 ]] && hdetour="$LAND_FINAL_TAG" || hdetour="${hop_tags[$((i-1))]}"
                    if [[ -n "$hjson" ]]; then
                        jq --argjson o "$hjson" '.outbounds += [$o]' \
                            "$TMP_CFG" > "${TMP_CFG}.t" && mv "${TMP_CFG}.t" "$TMP_CFG"
                    else
                        jq --arg tag "$htag" --arg det "$hdetour" \
                            '(.outbounds[] | select(.tag==$tag)) |= (.+{"detour":$det})' \
                            "$TMP_CFG" > "${TMP_CFG}.t" && mv "${TMP_CFG}.t" "$TMP_CFG"
                    fi
                done

                jq --argjson rule "$NEW_RULE_JSON" --arg itag "$LOCAL_TAG" \
                    '.route.rules = ([$rule] + [.route.rules[] | select(
                        if .inbound then
                            if (.inbound|type)=="array"
                            then (.inbound|contains([$itag]))|not
                            else .inbound!=$itag end
                        else true end
                    )])' "$TMP_CFG" > "${TMP_CFG}.t" && mv "${TMP_CFG}.t" "$TMP_CFG"

                if $SB_BIN check -c "$TMP_CFG" > /dev/null 2>&1; then
                    mv "$TMP_CFG" "$CONFIG_FILE"; _TMP_JSON=""
                    systemctl restart sing-box
                    echo -e "\n${GREEN}✔ 链式配置成功，共 ${#hop_tags[@]} 跳！${PLAIN}"
                    [[ "$land_mode" == "B" ]] && echo -e "  落地: ${CYAN}自动优选 (${#member_tags_arr[@]} 节点)${PLAIN}"
                    [[ "$land_mode" == "C" ]] && echo -e "  落地: ${CYAN}轮询组 (${#member_tags_arr[@]} 节点)${PLAIN}"
                else
                    echo -e "${RED}✖ 配置校验失败，已回滚${PLAIN}"
                    $SB_BIN check -c "$TMP_CFG" 2>&1 | head -20
                    rm -f "$TMP_CFG" "${TMP_CFG}.t"; _TMP_JSON=""
                fi
                pause ;;

            5) # 链路可视化
                clear; echo -e "${YELLOW}━━━ 当前链式链路 ━━━${PLAIN}\n"
                local rules_count; rules_count=$(jq '[.route.rules[] | select(.inbound!=null)] | length' "$CONFIG_FILE")
                if [[ "$rules_count" -eq 0 ]]; then echo -e "  暂无链式规则"; pause; continue; fi
                jq -r '.route.rules[] | select(.inbound!=null) |
                    "\(.inbound | if type=="array" then join(",") else . end)|\(.outbound)"' \
                    "$CONFIG_FILE" | while IFS='|' read -r inbound first_out; do
                    echo -e "  ${BLUE}入站: $inbound${PLAIN}"
                    echo -ne "  路径: ${GREEN}$first_out${PLAIN}"
                    local cur="$first_out" visited="$first_out" depth=0
                    while true; do
                        (( depth++ )); [[ $depth -gt 20 ]] && echo -ne " ${RED}[可能循环!]${PLAIN}" && break
                        local nxt; nxt=$(jq -r --arg t "$cur" \
                            '.outbounds[] | select(.tag==$t) | .detour // ""' "$CONFIG_FILE" 2>/dev/null | head -1)
                        [[ -z "$nxt" ]] && break
                        echo "$visited" | grep -qF "$nxt" && echo -ne " ──▶ ${RED}[$nxt ← 循环!]${PLAIN}" && break
                        visited="$visited $nxt"
                        local nt; nt=$(jq -r --arg t "$nxt" '.outbounds[] | select(.tag==$t) | .type' "$CONFIG_FILE" 2>/dev/null | head -1)
                        case "$nt" in
                            urltest)  echo -ne " ──▶ ${CYAN}$nxt[优选组]${PLAIN}" ;;
                            selector) echo -ne " ──▶ ${PURPLE}$nxt[轮询组]${PLAIN}" ;;
                            "")       echo -ne " ──▶ ${YELLOW}互联网${PLAIN}" ;;
                            *)        echo -ne " ──▶ ${GREEN}$nxt${PLAIN}" ;;
                        esac
                        cur="$nxt"
                    done
                    local members; members=$(jq -r --arg t "$cur" \
                        '.outbounds[] | select(.tag==$t) | .outbounds // [] | join(", ")' "$CONFIG_FILE" 2>/dev/null | head -1)
                    [[ -n "$members" ]] && echo -ne "\n  成员: ${YELLOW}$members${PLAIN}"
                    echo -e "\n"
                done
                pause ;;

            6) # 重置直连 — [F09]
                echo -e "\n${YELLOW}选择要恢复直连的入站:${PLAIN}"
                local in_tags; in_tags=$(jq -r '.route.rules[] | select(.inbound!=null) | .inbound |
                    if type=="array" then .[0] else . end' "$CONFIG_FILE")
                echo "$in_tags" | cat -n
                read -r -p "序号: " del_idx
                local DEL_IN_TAG; DEL_IN_TAG=$(echo "$in_tags" | sed -n "${del_idx}p")
                if [[ -n "$DEL_IN_TAG" ]]; then
                    local T_RST; T_RST=$(make_safe_tmp)
                    jq --arg itag "$DEL_IN_TAG" '
                        .route.rules |= map(
                            if (if .inbound|type=="array"
                                then .inbound|contains([$itag])
                                else .inbound==$itag end)
                            then .outbound="direct" else . end)
                    ' "$CONFIG_FILE" > "$T_RST"
                    if $SB_BIN check -c "$T_RST" > /dev/null 2>&1; then
                        mv "$T_RST" "$CONFIG_FILE"
                        systemctl restart sing-box
                        echo -e "${GREEN}✔ [$DEL_IN_TAG] 已恢复直连${PLAIN}"
                    else
                        echo -e "${RED}✖ 语法校验失败${PLAIN}"; rm -f "$T_RST"
                    fi
                fi
                pause ;;

            0) return 0 ;;
        esac
    done
}

add_outbound() {
    _write_one_node() {
        local tag=$1 json=$2
        [[ -z "$json" ]] && return 1
        make_tmp
        jq --argjson obj "$json" '.outbounds += [$obj]' "$CONFIG_FILE" > "$_TMP_JSON"
        if save_and_restart; then
            echo -e "${GREEN}  ✔ [$tag] 写入成功${PLAIN}"; return 0
        else
            echo -e "${RED}  ✖ [$tag] 校验失败，已跳过${PLAIN}"; return 1
        fi
    }

    while true; do
        clear
        echo -e "${YELLOW}--- 添加出站节点 ---${PLAIN}"
        echo "1. 粘贴单条链接 (SS/Socks5/HTTPS/VLESS/Trojan/Hysteria2/TUIC)"
        echo "2. 手动输入 (SS / Socks5 / HTTPS)"
        echo "3. 订阅导入 (URL 或本地文件，批量解析)"
        echo "0. 返回主菜单"
        echo "---"
        read -r -p "选择 [0-3]: " node_type
        [[ "$node_type" == "0" ]] && break

        if [[ "$node_type" == "1" ]]; then
            read -r -p "节点链接: " RAW_LINK
            parse_proxy_link "$RAW_LINK"
            if [[ -z "$R_ADDR" ]]; then echo -e "${RED}✘ 解析失败${PLAIN}"; pause; continue; fi
            local name_safe; name_safe=$(echo "$R_NAME" | tr ' ' '_' | tr -dc 'a-zA-Z0-9._-')
            local OUT_TAG="${name_safe:-hop-$(date +%s)}"
            local OUT_JSON; OUT_JSON=$(link_to_outbound_json "$OUT_TAG")
            [[ -z "$OUT_JSON" ]] && echo -e "${RED}✘ 不支持协议 (hop_type=$hop_type)${PLAIN}" && pause && continue
            _write_one_node "$OUT_TAG" "$OUT_JSON"

        elif [[ "$node_type" == "2" ]]; then
            echo "1) SS  2) Socks5  3) HTTPS"
            read -r -p "协议: " proto_choice
            read -r -p "地址: " R_ADDR; read -r -p "端口: " R_PORT
            R_USER=""; R_PASS=""; R_METHOD=""; R_TLS_INSECURE="0"
            local OUT_TAG="hop-$(date +%s)" OUT_JSON
            case $proto_choice in
                1) read -r -p "加密: " R_METHOD; read -r -p "密码: " R_PASS; hop_type=1 ;;
                2) read -r -p "用户 (可选): " R_USER; read -r -p "密码 (可选): " R_PASS; hop_type=2 ;;
                3) read -r -p "用户 (可选): " R_USER; read -r -p "密码 (可选): " R_PASS
                   read -r -p "跳过证书验证? [y/N]: " _sk
                   [[ "$_sk" =~ ^[yY]$ ]] && R_TLS_INSECURE="1"
                   hop_type=3 ;;
                *) echo -e "${RED}非法输入${PLAIN}"; continue ;;
            esac
            OUT_JSON=$(link_to_outbound_json "$OUT_TAG")
            _write_one_node "$OUT_TAG" "$OUT_JSON"

        elif [[ "$node_type" == "3" ]]; then
            clear; echo -e "${YELLOW}--- 订阅导入 ---${PLAIN}"
            echo "1. 从 URL 拉取  2. 本地文件  0. 返回"
            read -r -p "选择: " sub_mode; [[ "$sub_mode" == "0" ]] && continue
            local raw_content=""
            if [[ "$sub_mode" == "1" ]]; then
                read -r -p "订阅 URL: " SUB_URL; [[ -z "$SUB_URL" ]] && continue
                echo -e "${CYAN}拉取订阅...${PLAIN}"
                raw_content=$(curl -sL --connect-timeout 10 --max-time 30 "$SUB_URL")
                [[ -z "$raw_content" ]] && echo -e "${RED}✘ 拉取失败${PLAIN}" && pause && continue
            elif [[ "$sub_mode" == "2" ]]; then
                read -r -p "本地文件路径: " SUB_FILE
                [[ ! -f "$SUB_FILE" ]] && echo -e "${RED}✘ 文件不存在${PLAIN}" && pause && continue
                raw_content=$(cat "$SUB_FILE")
            else continue; fi

            local link_list="" decoded
            decoded=$(echo "$raw_content" | tr -d '\r\n ' | base64 -d 2>/dev/null)
            if echo "$decoded" | grep -qE '^(ss|socks5?|https|vless|trojan|hysteria2|hy2|tuic)://'; then
                link_list="$decoded"; echo -e "${CYAN}检测到 Base64 编码订阅，已解码${PLAIN}"
            elif echo "$raw_content" | grep -qE '^(ss|socks5?|https|vless|trojan|hysteria2|hy2|tuic)://'; then
                link_list="$raw_content"; echo -e "${CYAN}检测到明文链接订阅${PLAIN}"
            else
                echo -e "${RED}✘ 无法识别订阅格式${PLAIN}"; pause; continue; fi

            local total=0 ok=0 fail=0
            while IFS= read -r line; do
                [[ -z "$line" || "$line" =~ ^# ]] && continue
                [[ ! "$line" =~ ^(ss|socks5?|https|vless|trojan|hysteria2|hy2|tuic):// ]] && continue
                ((total++))
                parse_proxy_link "$line"
                if [[ -z "$R_ADDR" ]]; then
                    echo -e "${RED}  [$total] 解析失败: ${line:0:60}${PLAIN}"; ((fail++)); continue; fi
                local name_safe; name_safe=$(echo "$R_NAME" | tr ' ' '_' | tr -dc 'a-zA-Z0-9._-')
                local base_tag="${name_safe:-sub-$total}" final_tag dup=1
                final_tag="$base_tag"
                while jq -e --arg t "$final_tag" '.outbounds[] | select(.tag==$t)' \
                    "$CONFIG_FILE" > /dev/null 2>&1; do
                    final_tag="${base_tag}-${dup}"; ((dup++)); done
                local node_json; node_json=$(link_to_outbound_json "$final_tag")
                if [[ -z "$node_json" ]]; then
                    echo -e "${YELLOW}  [$total] 不支持协议，跳过: $R_ADDR${PLAIN}"; ((fail++)); continue; fi
                make_tmp
                jq --argjson obj "$node_json" '.outbounds += [$obj]' "$CONFIG_FILE" > "$_TMP_JSON"
                if $SB_BIN check -c "$_TMP_JSON" > /dev/null 2>&1; then
                    mv "$_TMP_JSON" "$CONFIG_FILE"; _TMP_JSON=""
                    echo -e "${GREEN}  [$total] ✔ $final_tag ($R_ADDR:$R_PORT)${PLAIN}"; ((ok++))
                else
                    rm -f "$_TMP_JSON"; _TMP_JSON=""
                    echo -e "${RED}  [$total] ✖ 校验失败: $R_ADDR${PLAIN}"; ((fail++)); fi
            done <<< "$link_list"

            echo -e "\n${YELLOW}共 $total 条，成功 ${GREEN}$ok${PLAIN}${YELLOW}，失败 ${RED}$fail${PLAIN}${YELLOW} 条${PLAIN}"
            if (( ok > 0 )); then
                systemctl restart sing-box && \
                    echo -e "${GREEN}✔ 重启完成，$ok 节点已生效${PLAIN}" || \
                    echo -e "${RED}✘ 重启失败，请检查配置${PLAIN}"
            fi
        fi
        pause
    done
}

# ============================================================
# 出站节点管理 (带关联路由安全清理)
# ============================================================
manage_outbounds() {
    while true; do
        clear
        echo -e "${YELLOW}--- 出站节点管理 (Outbounds) ---${PLAIN}"
        echo -e "当前配置文件中的出站节点："

        # 获取所有出站节点的 Tag 和类型
        local tags types
        mapfile -t tags  < <(jq -r '.outbounds[].tag'  "$CONFIG_FILE")
        mapfile -t types < <(jq -r '.outbounds[].type' "$CONFIG_FILE")
        local count=${#tags[@]}

        if [[ $count -eq 0 ]]; then
            echo -e "${RED}没有找到任何出站配置！${PLAIN}"
            pause; return
        fi

        # 动态遍历列表并打印
        for ((i=0; i<$count; i++)); do
            local current_tag="${tags[$i]}"
            local current_type="${types[$i]}"
            
            # 标记并保护系统保留出站 (不能删)
            if [[ "$current_tag" == "direct" || "$current_tag" == "block" || "$current_tag" == "dns-out" ]]; then
                echo -e "  ${GREEN}$((i+1)).${PLAIN} [系统内置] Tag: ${CYAN}${current_tag}${PLAIN} (类型: ${current_type})"
            else
                echo -e "  ${GREEN}$((i+1)).${PLAIN} [可删除]   Tag: ${CYAN}${current_tag}${PLAIN} (类型: ${current_type})"
            fi
        done

        echo "-----------------------------------------------"
        echo "0. 返回主菜单"
        read -r -p "请输入要删除的节点序号: " del_idx

        if [[ "$del_idx" == "0" ]]; then
            return
        elif [[ "$del_idx" -gt 0 && "$del_idx" -le "$count" ]]; then
            local target_idx=$((del_idx-1))
            local target_tag="${tags[$target_idx]}"

            # 防呆保护机制：禁止删除维持网络运作的核心出站
            if [[ "$target_tag" == "direct" || "$target_tag" == "block" || "$target_tag" == "dns-out" ]]; then
                echo -e "${RED}✘ 警告: [ $target_tag ] 是维持 sing-box 正常运行的核心出站，禁止删除！${PLAIN}"
                pause; continue
            fi

            echo -e "${YELLOW}确认要彻底删除出站节点 [ $target_tag ] 吗？(y/n)${PLAIN}"
            read -r -p "选择: " confirm
            if [[ "${confirm,,}" == "y" ]]; then
                make_tmp
                
                # 核心逻辑：删除该出站，同时遍历 route 规则，把指向该出站的失效分流规则一并安全移除！
                jq --arg tag "$target_tag" '
                    del(.outbounds[] | select(.tag == $tag)) |
                    if .route and .route.rules then
                        .route.rules |= map(select(.outbound != $tag))
                    else
                        .
                    end
                ' "$CONFIG_FILE" > "$_TMP_JSON"

                if save_and_restart; then
                    echo -e "${GREEN}✔ 出站节点 [ $target_tag ] 及其关联的失效路由规则已成功清理！${PLAIN}"
                    
                    # 针对 WARP 的联动提示
                    if [[ "$target_tag" == "warp-out" ]]; then
                        echo -e "${YELLOW}提示: 如果你不想在后台继续运行 WARP 本地进程，可执行以下命令彻底卸载:${PLAIN}"
                        echo -e "warp-cli --accept-tos disconnect && apt-get purge -y cloudflare-warp"
                    fi
                else
                    echo -e "${RED}✘ 删除失败，配置文件已回滚。${PLAIN}"
                fi
            fi
        else
            echo -e "${RED}无效的序号输入！${PLAIN}"
        fi
        pause
    done
}

# ============================================================
# 节点订阅主管理模块
# ============================================================
# [v2.6] 订阅服务：只响应秘密路径，不再用 http.server（会列目录并暴露随机路径）
write_sub_server() {
    mkdir -p /var/www/singbox-sub
    rm -f /var/www/singbox-sub/https_server.py
    cat > /var/www/singbox-sub/sub_server.py <<'PYEOF2'
import http.server, ssl, sys, os
ROOT = "/var/www/singbox-sub"

class Handler(http.server.BaseHTTPRequestHandler):
    timeout = 10   # 单个连接最多占用 10 秒，防止挂起的连接卡死服务
    def _send(self, code, body=b"", head_only=False):
        self.send_response(code)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if not head_only:
            self.wfile.write(body)

    def _serve(self, head_only=False):
        try:
            name = open(os.path.join(ROOT, ".path_cache")).read().strip()
            ok = bool(name) and self.path.split("?")[0] == "/" + name
            body = open(os.path.join(ROOT, name), "rb").read() if ok else b""
        except OSError:
            ok, body = False, b""
        if ok:
            self._send(200, body, head_only)
        else:
            self._send(404, b"", head_only)

    def do_GET(self):  self._serve()
    def do_HEAD(self): self._serve(True)
    def log_message(self, *a): pass

port = int(sys.argv[1])
httpd = http.server.ThreadingHTTPServer(("0.0.0.0", port), Handler)
if len(sys.argv) >= 4:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(certfile=sys.argv[2], keyfile=sys.argv[3])
    # 握手推迟到各连接的处理线程里进行，避免一个慢握手阻塞 accept()
    httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True, do_handshake_on_connect=False)
httpd.serve_forever()
PYEOF2
}

manage_subscription() {
    while true; do
        clear
        echo -e "${YELLOW}--- 节点订阅服务管理 ---${PLAIN}"
        local sub_status
        if systemctl is-active --quiet singbox-sub 2>/dev/null; then
            sub_status="${GREEN}运行中${PLAIN}"
        else
            sub_status="${RED}已停止${PLAIN}"
        fi
        echo -e "当前状态: $sub_status"
        echo "-------------------------"
        echo "1. 开启/更新订阅服务 (生成安全 URL)"
        echo "2. 查看我的订阅链接"
        echo "3. 关闭订阅服务"
        echo "0. 返回主菜单"
        read -r -p "请选择: " sub_choice

        case $sub_choice in
            1)
                local count=$(ls -1 "$LINK_DIR"/*.link 2>/dev/null | wc -l)
                if [[ $count -eq 0 ]]; then
                    echo -e "${RED}✘ 当前没有已保存的节点链接，请先去添加节点！${PLAIN}"
                    pause; continue
                fi

                local LAST_PROTO; [[ -f "/etc/sing-box/.sub_proto" ]] && LAST_PROTO=$(cat /etc/sing-box/.sub_proto)
                LAST_PROTO=${LAST_PROTO:-2}
                
                echo "1. 普通 HTTP (明文，易被墙)   2. 安全 HTTPS (防嗅探，需已有证书)"
                read -r -p "请选择订阅协议 [当前/默认 ${LAST_PROTO}]: " sub_proto
                sub_proto=${sub_proto:-$LAST_PROTO}
                echo "$sub_proto" > /etc/sing-box/.sub_proto

                local SUB_PORT EXEC_CMD SUB_URL
                mkdir -p /var/www/singbox-sub

                # 【修复核心：固定订阅路径】
                # 检查是否已经存在路径缓存。如果存在，就复用老路径；如果不存在，再生成随机新路径。
                local SUB_PATH
                if [[ -f "/var/www/singbox-sub/.path_cache" ]]; then
                    SUB_PATH=$(cat /var/www/singbox-sub/.path_cache)
                    echo -e "${GREEN}检测到已有订阅链接，沿用原路径: ${SUB_PATH}${PLAIN}"
                else
                    SUB_PATH="sub_$(openssl rand -hex 8)"
                    echo "$SUB_PATH" > /var/www/singbox-sub/.path_cache
                    echo -e "${YELLOW}首次生成订阅，已创建安全路径: ${SUB_PATH}${PLAIN}"
                fi

                local LAST_PORT; [[ -f "/etc/sing-box/.sub_port" ]] && LAST_PORT=$(cat /etc/sing-box/.sub_port)

                if [[ "$sub_proto" == "2" ]]; then
                    read -r -p "请输入已申请证书的域名 (例如 node.example.com): " sub_domain
                    find_certs "$sub_domain"
                    if [[ -z "$CERT_PATH" || -z "$KEY_PATH" ]]; then
                        echo -e "${RED}✘ 未找到该域名的证书，请先在主菜单选 8 进行 ACME 申请！${PLAIN}"
                        pause; continue
                    fi

                    LAST_PORT=${LAST_PORT:-8443}
                    read -r -p "请输入 HTTPS 订阅服务端口 (当前/默认 ${LAST_PORT}): " SUB_PORT
                    SUB_PORT=${SUB_PORT:-$LAST_PORT}
                    echo "$SUB_PORT" > /etc/sing-box/.sub_port

                    write_sub_server
                    EXEC_CMD="/usr/bin/python3 /var/www/singbox-sub/sub_server.py $SUB_PORT $CERT_PATH $KEY_PATH"
                    SUB_URL="https://$sub_domain:$SUB_PORT/$SUB_PATH"
                else
                    LAST_PORT=${LAST_PORT:-8080}
                    read -r -p "请输入 HTTP 订阅服务端口 (当前/默认 ${LAST_PORT}): " SUB_PORT
                    SUB_PORT=${SUB_PORT:-$LAST_PORT}
                    echo "$SUB_PORT" > /etc/sing-box/.sub_port

                    write_sub_server
                    EXEC_CMD="/usr/bin/python3 /var/www/singbox-sub/sub_server.py $SUB_PORT"
                    SUB_URL="http://$(get_ip):$SUB_PORT/$SUB_PATH"
                fi

                # 更新时订阅服务自己占着旧端口，先停掉再检测，否则必然报"端口已被占用"
                systemctl stop singbox-sub >/dev/null 2>&1
                if ! check_port "$SUB_PORT"; then pause; continue; fi

                echo -e "${CYAN}生成/刷新订阅文件...${PLAIN}"
                refresh_sub

                # 重启服务而不是仅在首次启动
                cat > /etc/systemd/system/singbox-sub.service <<EOF
[Unit]
Description=Sing-box Subscription Server
After=network.target

[Service]
Type=simple
WorkingDirectory=/var/www/singbox-sub
ExecStart=$EXEC_CMD
Restart=always
User=root
NoNewPrivileges=yes
ProtectHome=yes

[Install]
WantedBy=multi-user.target
EOF
                systemctl daemon-reload
                # 【修复核心：强制重启服务】确保 Python Server 挂掉时能重新拉起，并读取最新配置
                systemctl restart singbox-sub >/dev/null 2>&1
                systemctl enable singbox-sub >/dev/null 2>&1

                echo -e "${GREEN}✔ 订阅服务开启/刷新成功！${PLAIN}"
                echo -e "请在客户端导入以下专属订阅链接 (路径已随机加密):"
                echo -e "${BLUE}$SUB_URL${PLAIN}"
                
                echo "$SUB_URL" > /var/www/singbox-sub/.url_cache
                pause ;;

            2)
                if systemctl is-active --quiet singbox-sub 2>/dev/null && [[ -f "/var/www/singbox-sub/.url_cache" ]]; then
                    echo -e "\n你的专属订阅链接为:\n${BLUE}$(cat /var/www/singbox-sub/.url_cache)${PLAIN}"
                    echo -e "${YELLOW}提示: 路径具有唯一性，首次开启时随机生成，之后沿用同一路径，关闭服务后重开才会变化。${PLAIN}"
                else
                    echo -e "\n${RED}✘ 订阅服务未开启，或链接缓存丢失！${PLAIN}"
                fi
                pause ;;

            3)
                systemctl stop singbox-sub >/dev/null 2>&1
                systemctl disable singbox-sub >/dev/null 2>&1
                rm -f /etc/systemd/system/singbox-sub.service
                systemctl daemon-reload
                rm -rf /var/www/singbox-sub
                echo -e "${GREEN}✔ 订阅服务已彻底关闭，相关缓存与脚本已清理。${PLAIN}"
                pause ;;
                
            0) return ;;
            *) echo -e "${RED}无效输入${PLAIN}"; sleep 1 ;;
        esac
    done
}

update_kernel() {
    echo -e "${CYAN}更新前自动备份...${PLAIN}"; auto_backup
    
    echo -e "${YELLOW}正在停止服务以解除文件锁定...${PLAIN}"
    # 核心修复点：调用底层安装前，先杀掉进程释放文件锁
    systemctl stop sing-box >/dev/null 2>&1
    
    echo -e "${YELLOW}开始更新 sing-box 内核...${PLAIN}"
    install_base
    
    # 覆盖完成后，重新启动服务加载新内核
    systemctl start sing-box >/dev/null 2>&1
    
    # 稍微等一秒，确保服务完全启动后再去抓取版本号
    sleep 1
    
    local VER; VER=$($SB_BIN version 2>/dev/null | awk '/version/{print $3}')
    echo -e "${GREEN}✔ 更新完成！当前最新版本: ${VER:-未知}${PLAIN}"
    pause
}
    
# ============================================================
# 一键部署 WARP 并对接 Sing-box 出站 (适配最新版 warp-cli)
# ============================================================
setup_warp_outbound() {
    clear
    echo -e "${YELLOW}--- 一键部署 WARP 并对接 Sing-box 出站 ---${PLAIN}"
    
    # 1. 检查并安装 warp-cli
    if ! command -v warp-cli &> /dev/null; then
        echo -e "${CYAN}检测到未安装 warp-cli，开始自动拉取并安装...${PLAIN}"
        if command -v apt-get &> /dev/null; then
            apt-get update -y && apt-get install -y curl lsb-release gnupg
            curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg | gpg --yes --dearmor --output /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg
            echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ $(lsb_release -cs) main" | tee /etc/apt/sources.list.d/cloudflare-client.list
            apt-get update -y && apt-get install -y cloudflare-warp
        elif command -v yum &> /dev/null || command -v dnf &> /dev/null; then
            curl -fsSl https://pkg.cloudflareclient.com/cloudflare-warp-ascii.repo | tee /etc/yum.repos.d/cloudflare-warp.repo
            if command -v dnf &> /dev/null; then
                dnf install -y cloudflare-warp
            else
                yum install -y cloudflare-warp
            fi
        else
            echo -e "${RED}✘ 不支持的系统包管理器，请手动安装 cloudflare-warp。${PLAIN}"
            pause; return
        fi
    fi

    # 2. 静默注册并配置本地 Socks5 代理模式
    echo -e "\n${CYAN}配置 WARP 本地代理隧道...${PLAIN}"
    
    # 强制重置可能存在的旧状态 (适配新版语法)
    warp-cli --accept-tos disconnect 2>/dev/null
    warp-cli --accept-tos registration delete 2>/dev/null

    # 先切换到代理模式并绑定端口，再注册/连接
    # 目的：避免注册后 warp-svc 按默认的全隧道 (warp) 模式自动发起连接，
    # 那样会把 VPS 全部流量（含 SSH）瞬间劫持进隧道，导致连接中断
    warp-cli --accept-tos mode proxy
    warp-cli --accept-tos proxy port 40000

    # 执行全自动流：代理模式 -> 绑定端口 -> 注册 -> 连接 (适配新版语法)
    # 用 yes 兜底，防止个别版本的 registration new 仍会弹出交互确认导致脚本卡死
    if yes | warp-cli --accept-tos registration new; then
        warp-cli --accept-tos connect
        
        echo -e "${YELLOW}等待 WARP 隧道建立...${PLAIN}"
        sleep 3

        if warp-cli --accept-tos status | grep -i "Connected" > /dev/null 2>&1; then
            echo -e "${GREEN}✔ WARP 代理已成功稳定运行在 127.0.0.1:40000${PLAIN}"
        else
            echo -e "${RED}✘ WARP 连接未生效，请检查服务器网络或尝试重启机器。${PLAIN}"
            warp-cli --accept-tos status
            pause; return
        fi
    else
        echo -e "${RED}✘ WARP 注册请求被拒。${PLAIN}"
        pause; return
    fi

    # 3. 注入 Sing-box 出站配置
    echo -e "\n${CYAN}正在将 WARP 节点写入 Sing-box 出站配置...${PLAIN}"
    make_tmp
    
    local has_warp
    has_warp=$(jq 'any(.outbounds[]; .tag == "warp-out")' "$CONFIG_FILE")
    
    if [[ "$has_warp" == "true" ]]; then
        echo -e "${YELLOW}检测到配置文件中已存在 Tag 为 [warp-out] 的出站节点，无需重复添加。${PLAIN}"
    else
        # 注意: WARP 本地代理模式只支持 TCP CONNECT，不支持 SOCKS5 UDP ASSOCIATE，
        # 所以这里显式声明 network 为 tcp，避免 UDP 流量（如 QUIC/HTTP3、DNS UDP 查询）
        # 被分流到 warp-out 后连接失败或长时间挂起
        jq '.outbounds += [{
            "type": "socks",
            "tag": "warp-out",
            "server": "127.0.0.1",
            "server_port": 40000,
            "version": "5",
            "network": "tcp"
        }]' "$CONFIG_FILE" > "$_TMP_JSON"
        
        if save_and_restart; then
            echo -e "${GREEN}✔ WARP 出站节点 (warp-out) 注入成功！${PLAIN}"
            echo -e "-----------------------------------------------"
            echo -e "${YELLOW}💡 进阶玩法提示：${PLAIN}"
            echo -e "你现在可以进入主菜单的【4. 路由分流管理】 -> 【1. 添加分流规则】"
            echo -e "将想要解锁的特定域名目标出站统统指向 ${CYAN}warp-out${PLAIN} 即可实现精准解锁！"
        else
            echo -e "${RED}✘ 写入 Sing-box 配置失败，已回滚。${PLAIN}"
        fi
    fi
    pause
}

enable_bbr() {
    echo -e "${YELLOW}检查 BBR 状态...${PLAIN}"
    local kv; kv=$(uname -r | cut -d- -f1)
    if [[ $(echo -e "4.9\n$kv" | sort -V | head -n1) == "4.9" ]]; then
        if lsmod | grep -q bbr; then
            echo -e "${GREEN}BBR 已运行${PLAIN}"
        else
            echo -e "${CYAN}开启 BBR...${PLAIN}"
            grep -q "default_qdisc=fq"     /etc/sysctl.conf || echo "net.core.default_qdisc=fq" >> /etc/sysctl.conf
            grep -q "tcp_congestion.*bbr"  /etc/sysctl.conf || echo "net.ipv4.tcp_congestion_control=bbr" >> /etc/sysctl.conf
            sysctl -p >/dev/null 2>&1
            lsmod | grep -q bbr && echo -e "${GREEN}✔ BBR 已开启${PLAIN}" || echo -e "${RED}✘ 开启失败${PLAIN}"
        fi
    else
        echo -e "${RED}内核版本 $kv 过低，不支持 BBR${PLAIN}"
    fi
    pause
}

# ============================================================
# 主菜单
# ============================================================
while true; do
    clear
    echo -e "==============================================="
    echo -e "          ${GREEN}Sing-box 综合管理脚本  v2.8${PLAIN}"
    echo -e "==============================================="
    show_status
    echo -e "-----------------------------------------------"
    echo -e "  ${GREEN}1.${PLAIN} 安装/重装 sing-box"
    echo -e "  ${GREEN}2.${PLAIN} 节点快速配置"
    echo -e "  ${GREEN}3.${PLAIN} 配置/分享链接查看"
    echo -e "  ${GREEN}4.${PLAIN} 路由分流/链式代理"
    echo -e "  ${GREEN}5.${PLAIN} 更新 sing-box 内核"
    echo -e "  ${GREEN}6.${PLAIN} 备份/还原配置"
    echo -e "  ${GREEN}7.${PLAIN} 开启 BBR 加速"
    echo -e "  ${GREEN}8.${PLAIN} 申请 SSL 证书 (ACME)"
    echo -e "  ${GREEN}9.${PLAIN} 添加出站/自动优选/轮询"
    echo -e " ${GREEN}10.${PLAIN} 修改/删除节点"
    echo -e " ${GREEN}11.${PLAIN} 日志管理"
    echo -e " ${GREEN}12.${PLAIN} 一键订阅"
    echo -e " ${GREEN}13.${PLAIN} 一键部署WARP出站"
    echo -e " ${GREEN}14.${PLAIN} 出站管理"
    echo -e "-----------------------------------------------"
    echo -e " ${GREEN}88${PLAIN} 启动  ${GREEN}99${PLAIN} 停止  ${GREEN}66${PLAIN} 重启  ${RED}77${PLAIN} 卸载  ${RED}0${PLAIN} 退出"
    echo -e "==============================================="
    read -r -p " 请输入选项: " choice

    case "$choice" in
        1)  install_base ;;
        2)  add_node ;;
        3)  manage_configs ;;
        4)  manage_routing ;;
        5)  update_kernel ;;
        6)  backup_restore ;;
        7)  enable_bbr ;;
        8)  apply_cert ;;
        9)  add_outbound ;;
        10) edit_node ;;
        11) manage_logs ;;
        12) manage_subscription ;;
        13) setup_warp_outbound ;;
        14) manage_outbounds ;;
        88) echo -e "${YELLOW}启动...${PLAIN}"; systemctl start sing-box; sleep 1 ;;
        99) echo -e "${YELLOW}停止...${PLAIN}"; systemctl stop  sing-box; sleep 1 ;;
        66) echo -e "${YELLOW}重启...${PLAIN}"; systemctl restart sing-box; sleep 1 ;;
        77)
            read -r -p "确定卸载？(y/n): " confirm
            if [[ "$confirm" =~ ^[yY]$ ]]; then
                systemctl stop sing-box 2>/dev/null
                systemctl disable sing-box 2>/dev/null
                for _hf in "$HOP_DIR"/*.range; do
                    [[ -f "$_hf" ]] && _hop_remove "$(basename "$_hf" .range)"
                done
                # [v2.6] 官方仓库安装的包一并卸载，并移除仓库配置
                if command -v dpkg &>/dev/null && dpkg -s sing-box &>/dev/null; then
                    apt-get purge -y sing-box
                    rm -f /etc/apt/sources.list.d/sagernet.sources /etc/apt/keyrings/sagernet.asc
                elif command -v rpm &>/dev/null && rpm -q sing-box &>/dev/null; then
                    dnf remove -y sing-box 2>/dev/null || yum remove -y sing-box
                    rm -f /etc/yum.repos.d/sing-box.repo
                fi
                rm -f /etc/systemd/system/sing-box.service
                systemctl daemon-reload
                rm -f /usr/local/bin/ssb /usr/local/bin/sing-box
                rm -rf /etc/sing-box
                echo -e "${GREEN}✔ 已彻底卸载${PLAIN}"; exit 0
            fi ;;
        0)  exit 0 ;;
        *)  echo -e "${RED}✘ 无效输入${PLAIN}"; sleep 1 ;;
    esac
done
