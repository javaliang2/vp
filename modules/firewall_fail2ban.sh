#!/bin/bash
# 防火墙与 Fail2Ban 模块 (修复优化版 v3 - 稳定性/持久化/误封修复)

if [ -z "$VPS_COMMON_LOADED" ]; then
    source /usr/local/share/vn_modules/common.sh 2>/dev/null || {
        echo "无法加载公共函数库"
        exit 1
    }
fi
detect_os
check_dependencies

if [ "$(id -u)" -ne 0 ]; then
    echo "请使用 root 运行此模块"
    exit 1
fi

# 搜索引擎爬虫 UA（用于 404/高频类 jail 的 ignoreregex，避免误封爬虫影响 SEO）
BOT_IGNORE='"[^"]*(Googlebot|bingbot|Baiduspider|YandexBot|DuckDuckBot|Applebot)[^"]*"$'

# -------- 公共辅助函数（v3 新增）--------
_pause() { read -rp "按回车键继续..." _dummy; }

f2b_running() {
    fail2ban-client ping &>/dev/null || pgrep -x fail2ban-server &>/dev/null
}

# 取 SSH 端口：get_ssh_port 失败/为空/非数字时兜底 22，只取第一个端口
safe_ssh_port() {
    local p
    p=$(get_ssh_port 2>/dev/null | head -n1 | awk '{print $1}')
    if ! { [[ $p =~ ^[0-9]+$ ]] && [ "$p" -ge 1 ] && [ "$p" -le 65535 ]; }; then
        p=22
    fi
    echo "$p"
}

# 校验单端口或 a:b 范围
valid_port_token() {
    local t="$1" s e
    if [[ $t =~ ^[0-9]{1,5}$ ]]; then
        [ "$t" -ge 1 ] && [ "$t" -le 65535 ]
    elif [[ $t =~ ^([0-9]{1,5}):([0-9]{1,5})$ ]]; then
        s=${BASH_REMATCH[1]}; e=${BASH_REMATCH[2]}
        [ "$s" -ge 1 ] && [ "$e" -le 65535 ] && [ "$s" -le "$e" ]
    else
        return 1
    fi
}

# 端口 token（单端口/范围）是否覆盖给定端口
port_covers() {
    local t="$1" p="$2"
    if [[ $t == *:* ]]; then
        [ "$p" -ge "${t%%:*}" ] && [ "$p" -le "${t##*:}" ]
    else
        [ "$t" = "$p" ]
    fi
}

# 校验 IPv4/IPv6（可带掩码）
valid_ip_or_cidr() {
    local s="$1" i
    if [[ $s =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})(/([0-9]{1,2}))?$ ]]; then
        for i in 1 2 3 4; do
            [ "${BASH_REMATCH[$i]}" -le 255 ] || return 1
        done
        [ -z "${BASH_REMATCH[6]}" ] || [ "${BASH_REMATCH[6]}" -le 32 ]
        return
    fi
    if [[ $s =~ ^[0-9A-Fa-f:]+(/[0-9]{1,3})?$ ]] && [[ $s == *:*:* ]]; then
        return 0
    fi
    return 1
}

ask_protocols() {
    local ans
    read -rp "协议 [tcp/udp/both，默认 tcp]: " ans
    case "${ans,,}" in
        udp)  echo "udp" ;;
        both) echo "tcp udp" ;;
        *)    echo "tcp" ;;
    esac
}

# 输出可用的 iptables 命令（v6 仅在系统启用 IPv6 时）
_ipt_cmds() {
    echo iptables
    if command -v ip6tables &>/dev/null && [ -f /proc/net/if_inet6 ]; then
        echo ip6tables
    fi
}

# 当前对外监听的 TCP 端口（排除回环），逗号分隔
show_listening_ports() {
    command -v ss &>/dev/null || return 0
    ss -tlnH 2>/dev/null | awk '{print $4}' | grep -vE '^(127\.|\[::1\]|::1)' \
        | sed 's/.*://' | grep -E '^[0-9]+$' | sort -un | paste -sd, -
}

firewalld_active_zones() {
    local z
    z=$(firewall-cmd --get-active-zones 2>/dev/null | grep -vE '^[[:space:]]' | awk '{print $1}')
    echo "${z:-public}"
}

# 防火墙规则被重置后（-F / reload / reset），重新挂回防扫描链、ipset 封锁和 fail2ban 链
reapply_security_rules() {
    [ -x /usr/local/sbin/f2b-portscan-restore.sh ] && /usr/local/sbin/f2b-portscan-restore.sh &>/dev/null
    [ -x /usr/local/sbin/f2b-ipset-restore.sh ] && /usr/local/sbin/f2b-ipset-restore.sh &>/dev/null
    if f2b_running; then fail2ban-client reload &>/dev/null; fi
    return 0
}

# -------- ipset 持久化（黑名单 + GeoIP）--------
persist_ipset_rules() {
    command -v ipset &>/dev/null || return 0
    mkdir -p /etc/iptables
    : > /etc/iptables/ipset.rules
    local s
    for s in $(ipset list -n 2>/dev/null | grep -E '^(blacklist6?|geoip_[a-z]{2})$'); do
        ipset save "$s" >> /etc/iptables/ipset.rules
    done

    cat > /usr/local/sbin/f2b-ipset-restore.sh <<'RESTORE_EOF'
#!/bin/bash
# 由 firewall_fail2ban.sh 自动生成：恢复 ipset 黑名单/GeoIP 集合并挂回 DROP 规则
F=/etc/iptables/ipset.rules
[ -s "$F" ] && ipset restore -exist < "$F"
for s in $(ipset list -n 2>/dev/null | grep -E '^(blacklist|geoip_[a-z]{2})$'); do
    iptables -C INPUT -m set --match-set "$s" src -j DROP 2>/dev/null || \
        iptables -I INPUT -m set --match-set "$s" src -j DROP
done
if ipset list -n 2>/dev/null | grep -qx blacklist6 && command -v ip6tables &>/dev/null; then
    ip6tables -C INPUT -m set --match-set blacklist6 src -j DROP 2>/dev/null || \
        ip6tables -I INPUT -m set --match-set blacklist6 src -j DROP
fi
exit 0
RESTORE_EOF
    chmod +x /usr/local/sbin/f2b-ipset-restore.sh

    cat > /etc/systemd/system/f2b-ipset-restore.service <<'EOF'
[Unit]
Description=Restore ipset blacklist / GeoIP sets (by firewall_fail2ban.sh)
After=network.target iptables-restore-custom.service ufw.service firewalld.service
Before=fail2ban.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/f2b-ipset-restore.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload &>/dev/null
    systemctl enable f2b-ipset-restore.service &>/dev/null
    return 0
}

# 构建探测链。参数: <iptables|ip6tables> <链名> <日志前缀> <逗号分隔白名单端口>
# 要点：lo 直接放行；白名单按 multiport 15 个上限自动分片；
#       任何一步失败都整体回滚（绝不留下"只有 LOG、没有白名单"的链）；LOG 做了限速。
# 注意：本函数会被 declare -f 写进开机恢复脚本，必须自包含（不依赖颜色变量/其他函数）。
build_portscan_chain() {
    local ipt="$1" chain="$2" prefix="$3" ports="$4"
    command -v "$ipt" &>/dev/null || return 1
    local item w weight=0 chunk="" fail=0 count=0 arr=()

    while "$ipt" -D INPUT -p tcp -m conntrack --ctstate NEW -j "$chain" 2>/dev/null; do :; done
    while "$ipt" -D INPUT -p tcp -m state --state NEW -j "$chain" 2>/dev/null; do :; done
    "$ipt" -F "$chain" 2>/dev/null; "$ipt" -X "$chain" 2>/dev/null
    "$ipt" -N "$chain" 2>/dev/null || return 1
    "$ipt" -A "$chain" -i lo -j RETURN || fail=1

    IFS=',' read -ra arr <<< "${ports// /}"
    for item in "${arr[@]}"; do
        [ "$fail" -ne 0 ] && break
        [ -z "$item" ] && continue
        item="${item/-/:}"
        if [[ $item =~ ^[0-9]{1,5}$ ]] && [ "$item" -ge 1 ] && [ "$item" -le 65535 ]; then
            w=1
        elif [[ $item =~ ^([0-9]{1,5}):([0-9]{1,5})$ ]] && [ "${BASH_REMATCH[1]}" -ge 1 ] \
             && [ "${BASH_REMATCH[2]}" -le 65535 ] && [ "${BASH_REMATCH[1]}" -le "${BASH_REMATCH[2]}" ]; then
            w=2
        else
            echo "无效端口: $item" >&2; fail=1; break
        fi
        if [ $((weight + w)) -gt 15 ]; then
            "$ipt" -A "$chain" -p tcp -m multiport --dports "$chunk" -j RETURN || fail=1
            chunk=""; weight=0
        fi
        chunk="${chunk:+$chunk,}$item"; weight=$((weight + w)); count=$((count + 1))
    done
    [ "$count" -gt 0 ] || fail=1
    if [ "$fail" -eq 0 ] && [ -n "$chunk" ]; then
        "$ipt" -A "$chain" -p tcp -m multiport --dports "$chunk" -j RETURN || fail=1
    fi

    if [ "$fail" -eq 0 ]; then
        "$ipt" -A "$chain" -p tcp -m hashlimit --hashlimit-name "$chain" --hashlimit-mode srcip \
            --hashlimit-upto 20/min --hashlimit-burst 10 -j LOG --log-prefix "$prefix" 2>/dev/null \
        || "$ipt" -A "$chain" -m limit --limit 30/min --limit-burst 60 -j LOG --log-prefix "$prefix" 2>/dev/null \
        || "$ipt" -A "$chain" -j LOG --log-prefix "$prefix" || fail=1
    fi
    if [ "$fail" -eq 0 ]; then
        "$ipt" -I INPUT 1 -p tcp -m conntrack --ctstate NEW -j "$chain" 2>/dev/null \
        || "$ipt" -I INPUT 1 -p tcp -m state --state NEW -j "$chain" || fail=1
    fi

    if [ "$fail" -ne 0 ]; then
        "$ipt" -F "$chain" 2>/dev/null; "$ipt" -X "$chain" 2>/dev/null
        return 1
    fi
    return 0
}

remove_portscan_chains() {
    local pair ipt chain
    for pair in "iptables F2B_PORTSCAN" "ip6tables F2B_PORTSCAN6"; do
        set -- $pair; ipt=$1; chain=$2
        command -v "$ipt" &>/dev/null || continue
        while "$ipt" -D INPUT -p tcp -m conntrack --ctstate NEW -j "$chain" 2>/dev/null; do :; done
        while "$ipt" -D INPUT -p tcp -m state --state NEW -j "$chain" 2>/dev/null; do :; done
        "$ipt" -F "$chain" 2>/dev/null; "$ipt" -X "$chain" 2>/dev/null
    done
}

# -------- Fail2Ban 白名单 / 参数辅助 --------
f2b_ignoreip_get() {
    grep -m1 '^ignoreip[[:space:]]*=' /etc/fail2ban/jail.local 2>/dev/null \
        | sed 's/^ignoreip[[:space:]]*=[[:space:]]*//'
}

f2b_ignoreip_set() {
    local list="$1" jl="/etc/fail2ban/jail.local" tmp
    tmp=$(mktemp) || return 1
    if grep -q '^ignoreip[[:space:]]*=' "$jl"; then
        awk -v v="$list" '!d && /^ignoreip[[:space:]]*=/ { print "ignoreip = " v; d=1; next } { print }' "$jl" > "$tmp"
    elif grep -q '^\[DEFAULT\]' "$jl"; then
        awk -v v="$list" '{ print } /^\[DEFAULT\]/ && !d { print "ignoreip = " v; d=1 }' "$jl" > "$tmp"
    else
        rm -f "$tmp"; return 1
    fi
    cat "$tmp" > "$jl"; rm -f "$tmp"
}

f2b_ignoreip_add() {
    local ip="$1" cur x
    valid_ip_or_cidr "$ip" || return 1
    cur=$(f2b_ignoreip_get)
    for x in $cur; do
        [ "$x" = "$ip" ] && return 0
    done
    f2b_ignoreip_set "${cur:-127.0.0.1/8 ::1} $ip"
}

f2b_ignoreip_remove() {
    local target="$1" cur new="" x found=1
    cur=$(f2b_ignoreip_get)
    for x in $cur; do
        if [ "$x" = "$target" ]; then found=0; continue; fi
        new="${new:+$new }$x"
    done
    [ "$found" -eq 0 ] && f2b_ignoreip_set "$new"
    return "$found"
}

# 只改写 [DEFAULT] 段内的参数（精确匹配键名，不会误伤 bantime.increment 等）；没有则补在段内
f2b_set_default_param() {
    local key="$1" val="$2" jl="/etc/fail2ban/jail.local" tmp
    tmp=$(mktemp) || return 1
    awk -v k="$key" -v v="$val" '
        /^\[/ {
            if (indef && !done) { print k " = " v; done=1 }
            indef = ($0 == "[DEFAULT]")
        }
        indef && !done && $0 ~ ("^" k "[[:space:]]*=") { print k " = " v; done=1; next }
        { print }
        END { if (indef && !done) print k " = " v }
    ' "$jl" > "$tmp" && cat "$tmp" > "$jl"
    rm -f "$tmp"
}

# 载入某国家 IP 段到 ipset（先装到临时集合再原子替换），并插入 DROP 规则
geoip_block() {
    local cc="$1" setname="geoip_$1" tmpset="geoip_$1_new"
    local url="https://www.ipdeny.com/ipblocks/data/countries/${cc}.zone"
    local tmp_file valid_file myip sure
    tmp_file=$(mktemp); valid_file=$(mktemp)

    printf "${YELLOW}正在下载 [%s] 的 IP 数据库...${NC}\n" "$cc"
    wget -qO "$tmp_file" "$url"
    # 只接受标准 CIDR 行，丢弃其他任何内容
    grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$' "$tmp_file" > "$valid_file"
    if [ ! -s "$valid_file" ]; then
        printf "${RED}下载失败或数据无效，可能是网络问题或不支持的代码: %s${NC}\n" "$cc"
        rm -f "$tmp_file" "$valid_file"; return 1
    fi

    printf "${YELLOW}正在载入防火墙 (共 %s 条网段)...${NC}\n" "$(wc -l < "$valid_file")"
    ipset destroy "$tmpset" 2>/dev/null
    if ! ipset create "$tmpset" hash:net maxelem 131072; then
        printf "${RED}创建 ipset 失败${NC}\n"; rm -f "$tmp_file" "$valid_file"; return 1
    fi
    if ! sed "s/^/add $tmpset /" "$valid_file" | ipset restore -exist; then
        printf "${RED}导入 ipset 失败${NC}\n"
        ipset destroy "$tmpset" 2>/dev/null; rm -f "$tmp_file" "$valid_file"; return 1
    fi
    rm -f "$tmp_file" "$valid_file"

    # 防自锁：当前连接 IP 若落在该国家段内，需要二次确认
    myip=$(get_current_client_ip)
    if [ -n "$myip" ] && [[ $myip != *:* ]] && ipset test "$tmpset" "$myip" &>/dev/null; then
        printf "${RED}⚠ 您当前的连接 IP (%s) 属于 [%s]，封锁后会立刻断开！${NC}\n" "$myip" "$cc"
        read -rp "输入 YES 确认继续: " sure
        if [ "$sure" != "YES" ]; then
            ipset destroy "$tmpset" 2>/dev/null; printf "已取消\n"; return 1
        fi
    fi

    if ipset list -n 2>/dev/null | grep -qx "$setname"; then
        ipset swap "$tmpset" "$setname" && ipset destroy "$tmpset"
    else
        ipset rename "$tmpset" "$setname"
    fi
    iptables -C INPUT -m set --match-set "$setname" src -j DROP 2>/dev/null || \
        iptables -I INPUT -m set --match-set "$setname" src -j DROP
    persist_ipset_rules
    printf "${GREEN}✔ 成功！来自 [%s] 的所有访问已被防火墙拦截（已持久化，重启后自动恢复）。${NC}\n" "$cc"
}

# -------- 防火墙 --------
# -------- 防火墙状态 --------
detect_firewall() {
    case "$(get_active_firewall)" in
        ufw)
            if ufw status 2>/dev/null | grep -q "Status: active"; then
                printf "${GREEN}UFW 运行中${NC}\n"
            else
                printf "${YELLOW}UFW 已安装（未运行）${NC}\n"
            fi
            ;;
        firewalld)
            if firewall-cmd --state 2>/dev/null | grep -q "running"; then
                printf "${GREEN}firewalld 运行中${NC}\n"
            else
                printf "${YELLOW}firewalld 已安装（未运行）${NC}\n"
            fi
            ;;
        iptables)
            local policy rules_count
            policy=$(iptables -S INPUT 2>/dev/null | awk '$1=="-P"{print $3}')
            rules_count=$(iptables -S INPUT 2>/dev/null | grep -c '^-A')
            if [ "$policy" != "ACCEPT" ] || [ "$rules_count" -gt 0 ]; then
                printf "${GREEN}iptables 运行中${NC}\n"
            else
                printf "${YELLOW}iptables 已安装（未运行）${NC}\n"
            fi
            ;;
        *)
            printf "${RED}未安装${NC}\n"
            ;;
    esac
}

# 优化：统一防火墙类型判断，优先看"正在运行"的是哪个，而不是简单看"装没装"。
# 背景：install_firewall/enable_firewall 只会 stop/disable 另一个，不会卸载，
# 所以 ufw 和 firewalld 的可执行文件可能同时存在。之前 open_ports/close_ports 等函数
# 用 command -v 判断，会永远优先选中先装的那个，跟 detect_firewall 实际报告的运行状态对不上。
# 若两者都未运行（比如刚装完还没启用），按 ufw > firewalld > iptables 的顺序兜底，保持原有默认行为。
get_active_firewall() {
    if command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
        echo "ufw"
    elif command -v firewall-cmd &>/dev/null && firewall-cmd --state 2>/dev/null | grep -q "running"; then
        echo "firewalld"
    elif command -v ufw &>/dev/null; then
        echo "ufw"
    elif command -v firewall-cmd &>/dev/null; then
        echo "firewalld"
    elif command -v iptables &>/dev/null; then
        echo "iptables"
    else
        echo "none"
    fi
}

# 优化：纯 iptables 场景（没装 ufw/firewalld）下的规则持久化。
# 原理跟防扫描的持久化一致：写入 iptables-save 快照 + 注册开机恢复的 systemd 服务，
# 不依赖发行版专属的 iptables-persistent/netfilter-persistent 包。
# 纯 iptables 场景的规则持久化。
# 快照里过滤掉 fail2ban 链 / 防扫描链 / ipset 引用 / Docker 链：
#   - iptables-restore 是原子的，引用了尚未恢复的 ipset 会导致整体失败（开机裸奔）
#   - fail2ban 启动时自己会创建 f2b-* 链，快照里带着会冲突
# 这些规则由 f2b-portscan-restore / f2b-ipset-restore 两个服务单独恢复。
persist_iptables_rules() {
    mkdir -p /etc/iptables
    local filt='f2b-|F2B_PORTSCAN|match-set|DOCKER'
    iptables-save -t filter 2>/dev/null | grep -vE "$filt" > /etc/iptables/rules.v4
    if command -v ip6tables-save &>/dev/null; then
        ip6tables-save -t filter 2>/dev/null | grep -vE "$filt" > /etc/iptables/rules.v6
    fi

    cat > /etc/systemd/system/iptables-restore-custom.service <<'EOF'
[Unit]
Description=Restore iptables rules saved by firewall_fail2ban.sh
DefaultDependencies=no
After=local-fs.target
Before=network-pre.target fail2ban.service f2b-portscan-restore.service f2b-ipset-restore.service shutdown.target
Wants=network-pre.target
Conflicts=shutdown.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c '[ -s /etc/iptables/rules.v4 ] && iptables-restore < /etc/iptables/rules.v4; [ -s /etc/iptables/rules.v6 ] && command -v ip6tables-restore >/dev/null 2>&1 && ip6tables-restore < /etc/iptables/rules.v6; exit 0'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload &>/dev/null
    systemctl enable iptables-restore-custom.service &>/dev/null
    printf "${GREEN}iptables 规则已持久化 (/etc/iptables/rules.v4)，并注册开机恢复服务${NC}\n"
}

install_firewall() {
    local ssh_port=$(get_ssh_port)
    printf "${BLUE}正在安装防火墙...${NC}\n"
    if [ "$OS_FAMILY" = "debian" ]; then
        # 优化：安装前清理可能冲突的 firewalld
        if command -v systemctl &>/dev/null; then
            systemctl stop firewalld &>/dev/null
            systemctl disable firewalld &>/dev/null
        fi
        apt-get update -qq && apt-get install -y ufw || {
            printf "${RED}UFW 安装失败${NC}\n"; return
        }
        ufw allow "$ssh_port"/tcp      
        printf "${GREEN}UFW 安装完成，SSH 端口 $ssh_port 已预放行（防火墙未启用）${NC}\n"
    else
        # 优化：安装前清理可能冲突的 ufw
        if command -v systemctl &>/dev/null; then
            systemctl stop ufw &>/dev/null
            systemctl disable ufw &>/dev/null
        fi
        yum install -y firewalld || {
            printf "${RED}firewalld 安装失败${NC}\n"; return
        }
        systemctl start firewalld && systemctl enable firewalld
        firewall-cmd --zone=public --add-port="${ssh_port}/tcp" --permanent
        firewall-cmd --reload
        printf "${GREEN}firewalld 安装并已启用，SSH 端口 $ssh_port 已放行${NC}\n"
    fi
}

enable_firewall() {
    local ssh_port; ssh_port=$(safe_ssh_port)
    local fw; fw=$(get_active_firewall)

    if [ "$fw" = "ufw" ] || [ "$fw" = "firewalld" ]; then
        local lp go
        lp=$(show_listening_ports)
        if [ -n "$lp" ]; then
            printf "${YELLOW}当前对外监听的 TCP 端口: %s${NC}\n" "$lp"
            printf "${YELLOW}启用后，除已放行端口外都将被默认拒绝；如需保留请先用「开放指定端口」放行。${NC}\n"
            read -rp "继续启用防火墙？[Y/n]: " go; go=${go:-Y}
            [[ $go =~ ^[Yy]$ ]] || return
        fi
    fi

    case "$fw" in
        ufw)
            if command -v systemctl &>/dev/null; then
                systemctl stop firewalld &>/dev/null
                systemctl disable firewalld &>/dev/null
                systemctl enable ufw &>/dev/null
            fi
            ufw allow "$ssh_port"/tcp
            ufw --force enable
            printf "${GREEN}UFW 已开启，SSH 端口 $ssh_port 已放行，并设为开机自启${NC}\n"
            ;;
        firewalld)
            if command -v systemctl &>/dev/null; then
                systemctl stop ufw &>/dev/null
                systemctl disable ufw &>/dev/null
                systemctl start firewalld && systemctl enable firewalld
            else
                service firewalld start
            fi
            # 必须先确认 firewalld 已在运行，再写规则（未运行时 firewall-cmd 会直接失败）
            if ! firewall-cmd --state 2>/dev/null | grep -q running; then
                printf "${RED}firewalld 启动失败，未修改任何规则，请检查: journalctl -u firewalld${NC}\n"
                return
            fi
            firewall-cmd --zone=public --add-port="${ssh_port}/tcp" --permanent
            firewall-cmd --reload
            reapply_security_rules
            printf "${GREEN}firewalld 已开启，SSH 端口 $ssh_port 已放行，并设为开机自启${NC}\n"
            ;;
        *)
            printf "${RED}未找到防火墙，请先安装${NC}\n"
            ;;
    esac
}

open_all_ports() {
    local ssh_port; ssh_port=$(safe_ssh_port)
    local fw; fw=$(get_active_firewall)
    local c
    printf "${YELLOW}开放全部端口前，已确保 SSH($ssh_port) 不被禁用${NC}\n"
    case "$fw" in
        ufw)
            printf "${YELLOW}这会清空 UFW 的全部现有规则（含手动添加的）。${NC}\n"
            read -rp "确认继续？[y/N]: " c
            [[ $c =~ ^[Yy]$ ]] || return
            ufw --force reset
            ufw default allow incoming
            ufw default allow outgoing
            ufw allow "$ssh_port"/tcp
            ufw --force enable
            printf "${GREEN}UFW 默认策略已设为 ALLOW，历史 deny 规则已一并清空${NC}\n"
            ;;
        firewalld)
            local zone
            for zone in $(firewalld_active_zones); do
                firewall-cmd --zone="$zone" --set-target=ACCEPT --permanent 2>/dev/null
            done
            firewall-cmd --set-default-zone=trusted 2>/dev/null
            firewall-cmd --reload
            reapply_security_rules
            printf "${GREEN}firewalld 当前生效区域 ($(firewalld_active_zones | tr '\n' ' ')) 已设为 ACCEPT，默认区域也已设为 trusted${NC}\n"
            ;;
        iptables)
            # 只动 INPUT 链：避免 -F 清空全表导致 Docker 等的链被破坏
            for c in $(_ipt_cmds); do
                "$c" -P INPUT ACCEPT
                "$c" -F INPUT
            done
            persist_iptables_rules
            reapply_security_rules
            printf "${GREEN}iptables INPUT 策略已改为 ACCEPT（fail2ban/防扫描/黑名单规则已重新挂载）${NC}\n"
            ;;
        *)
            printf "${RED}未检测到可用防火墙${NC}\n"
            ;;
    esac
}

close_all_ports() {
    local ssh_port; ssh_port=$(safe_ssh_port)
    printf "${RED}⚠ 关闭全部端口可能导致你失去 SSH 连接！${NC}\n"
    local keep_ssh
    read -rp "是否保留 SSH 端口？(推荐保留) [Y/n]: " keep_ssh
    keep_ssh=${keep_ssh:-Y}
    local open_ssh=false
    [[ $keep_ssh =~ ^[Yy]$ ]] && open_ssh=true
    if [ "$open_ssh" = false ]; then
        local sure
        read -rp "不保留 SSH 将立即断开远程管理，请输入 YES 确认: " sure
        [ "$sure" = "YES" ] || { printf "已取消\n"; return; }
    fi

    local c
    case "$(get_active_firewall)" in
        ufw)
            ufw --force reset
            ufw default deny incoming
            ufw default allow outgoing
            [ "$open_ssh" = true ] && ufw allow "$ssh_port"/tcp
            ufw --force enable
            printf "${GREEN}UFW 已重置，仅保留必要端口${NC}\n"
            ;;
        firewalld)
            local zone p s
            for zone in $(firewalld_active_zones) public; do
                # 撤销 open_all_ports 设置的 target=ACCEPT
                firewall-cmd --permanent --zone="$zone" --set-target=default &>/dev/null
                [ "$open_ssh" = true ] && firewall-cmd --permanent --zone="$zone" --add-port="${ssh_port}/tcp" &>/dev/null
                for p in $(firewall-cmd --permanent --zone="$zone" --list-ports 2>/dev/null); do
                    [ "$open_ssh" = true ] && [ "$p" = "${ssh_port}/tcp" ] && continue
                    firewall-cmd --permanent --zone="$zone" --remove-port="$p" &>/dev/null
                done
                for s in $(firewall-cmd --permanent --zone="$zone" --list-services 2>/dev/null); do
                    firewall-cmd --permanent --zone="$zone" --remove-service="$s" &>/dev/null
                done
            done
            firewall-cmd --set-default-zone=public
            firewall-cmd --reload
            reapply_security_rules
            printf "${GREEN}firewalld 已恢复 public 区域默认 target，并移除所有额外端口/服务（SSH: $open_ssh）${NC}\n"
            ;;
        iptables)
            # 先放行规则、最后才把策略改成 DROP，避免当前 SSH 会话被瞬间切断
            for c in $(_ipt_cmds); do
                "$c" -P INPUT ACCEPT
                "$c" -F INPUT
                "$c" -A INPUT -i lo -j ACCEPT
                "$c" -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
                [ "$c" = "ip6tables" ] && "$c" -A INPUT -p ipv6-icmp -j ACCEPT
                [ "$open_ssh" = true ] && "$c" -A INPUT -p tcp --dport "$ssh_port" -j ACCEPT
                "$c" -P INPUT DROP
            done
            persist_iptables_rules
            reapply_security_rules
            printf "${GREEN}iptables 已配置为 DROP 所有入站（含 IPv6，SSH: $open_ssh）${NC}\n"
            ;;
        *)
            printf "${RED}未检测到可用防火墙${NC}\n"
            ;;
    esac
}

open_ports() {
    local ports protos port p fw_port c
    read -rp "请输入要开放的端口（多个用空格分隔，支持范围如 1000:2000）：" ports
    [[ -z "$ports" ]] && printf "${RED}未输入任何端口${NC}\n" && return
    for port in $ports; do
        valid_port_token "$port" || { printf "${RED}无效端口: %s${NC}\n" "$port"; return; }
    done
    protos=$(ask_protocols)

    case "$(get_active_firewall)" in
        ufw)
            for port in $ports; do
                for p in $protos; do
                    ufw allow proto "$p" to any port "$port"
                done
            done
            printf "${GREEN}UFW 规则已添加${NC}\n"
            ;;
        firewalld)
            for port in $ports; do
                fw_port="${port/:/-}"
                for p in $protos; do
                    firewall-cmd --zone=public --add-port="${fw_port}/${p}" --permanent
                done
            done
            firewall-cmd --reload
            reapply_security_rules
            printf "${GREEN}firewalld 端口已开放${NC}\n"
            ;;
        iptables)
            for c in $(_ipt_cmds); do
                for port in $ports; do
                    for p in $protos; do
                        "$c" -C INPUT -p "$p" --dport "$port" -j ACCEPT 2>/dev/null || \
                            "$c" -A INPUT -p "$p" --dport "$port" -j ACCEPT
                    done
                done
            done
            persist_iptables_rules
            printf "${GREEN}iptables 规则已添加${NC}\n"
            ;;
        *)
            printf "${RED}未检测到可用防火墙${NC}\n"
            ;;
    esac
}

close_ports() {
    local ports protos port p fw_port c sure
    local ssh_port; ssh_port=$(safe_ssh_port)
    read -rp "请输入要关闭的端口（多个用空格分隔，支持范围如 1000:2000）：" ports
    [[ -z "$ports" ]] && printf "${RED}未输入任何端口${NC}\n" && return
    for port in $ports; do
        valid_port_token "$port" || { printf "${RED}无效端口: %s${NC}\n" "$port"; return; }
        if port_covers "$port" "$ssh_port"; then
            printf "${RED}⚠ %s 包含当前 SSH 端口 %s，关闭后将无法远程登录！${NC}\n" "$port" "$ssh_port"
            read -rp "输入 YES 确认继续: " sure
            [ "$sure" = "YES" ] || { printf "已取消\n"; return; }
        fi
    done
    protos=$(ask_protocols)

    case "$(get_active_firewall)" in
        ufw)
            local def_allow=false
            ufw status verbose 2>/dev/null | grep -q 'Default: allow (incoming)' && def_allow=true
            for port in $ports; do
                for p in $protos; do
                    ufw delete allow proto "$p" to any port "$port" &>/dev/null
                    # 兼容旧版本脚本创建的无协议规则
                    [[ $port != *:* ]] && ufw delete allow "$port" &>/dev/null
                    if [ "$def_allow" = true ]; then
                        ufw deny proto "$p" to any port "$port"
                    fi
                done
            done
            printf "${GREEN}UFW 已移除放行规则${NC}"
            [ "$def_allow" = true ] && printf "${GREEN}，并因默认策略为 ALLOW 额外添加了 deny 规则${NC}"
            printf "\n"
            ;;
        firewalld)
            for port in $ports; do
                fw_port="${port/:/-}"
                for p in $protos; do
                    firewall-cmd --zone=public --remove-port="${fw_port}/${p}" --permanent
                done
            done
            firewall-cmd --reload
            reapply_security_rules
            printf "${GREEN}firewalld 端口已关闭${NC}\n"
            ;;
        iptables)
            for c in $(_ipt_cmds); do
                for port in $ports; do
                    for p in $protos; do
                        while "$c" -D INPUT -p "$p" --dport "$port" -j ACCEPT 2>/dev/null; do :; done
                        # 默认策略为 ACCEPT 时，仅删除放行规则并不能真正关闭，需要显式 DROP
                        if "$c" -S INPUT 2>/dev/null | grep -q '^-P INPUT ACCEPT'; then
                            "$c" -C INPUT -p "$p" --dport "$port" -j DROP 2>/dev/null || \
                                "$c" -I INPUT -p "$p" --dport "$port" -j DROP
                        fi
                    done
                done
            done
            persist_iptables_rules
            printf "${GREEN}iptables 规则已更新${NC}\n"
            ;;
        *)
            printf "${RED}未检测到可用防火墙${NC}\n"
            ;;
    esac
}

show_firewall_status() {
    clear
    printf "${BLUE}===== 防火墙详细状态 =====${NC}\n"
    if command -v ufw &>/dev/null && ufw status | grep -q "Status: active"; then
        printf "${GREEN}UFW 状态:${NC}\n"
        ufw status verbose
    elif command -v firewall-cmd &>/dev/null && firewall-cmd --state 2>/dev/null | grep -q "running"; then
        printf "${GREEN}firewalld 状态:${NC}\n"
        firewall-cmd --state
        echo ""
        printf "默认区域: %s\n" "$(firewall-cmd --get-default-zone)"
        for zone in $(firewall-cmd --get-active-zones | grep -v "interfaces\|sources" | tr ' ' '\n' | grep -v '^$'); do
            printf "\n区域: %s\n" "$zone"
            firewall-cmd --zone="$zone" --list-all
        done
    elif command -v iptables &>/dev/null; then
        printf "${YELLOW}iptables 规则 (无 UFW/firewalld 管理):${NC}\n"
        iptables -L INPUT -n -v --line-numbers 2>/dev/null
        iptables -L FORWARD -n -v --line-numbers 2>/dev/null
        iptables -L OUTPUT -n -v --line-numbers 2>/dev/null
    else
        printf "${RED}未检测到活动的防火墙${NC}\n"
    fi
    echo ""
    read -rp "按回车键继续..." dummy
}

# -------- Fail2Ban --------
# 优化：状态检测同时显示运行状态与开机自启状态，避免"装完忘启用"
detect_fail2ban() {
    if command -v fail2ban-client &>/dev/null; then
        local run_txt enable_txt
        if f2b_running; then
            run_txt="${GREEN}运行中${NC}"
        else
            run_txt="${YELLOW}未运行${NC}"
        fi
        if command -v systemctl &>/dev/null; then
            if systemctl is-enabled fail2ban &>/dev/null; then
                enable_txt="${GREEN}已开机自启${NC}"
            else
                enable_txt="${RED}未开机自启${NC}"
            fi
        elif command -v chkconfig &>/dev/null; then
            if chkconfig --list fail2ban 2>/dev/null | grep -q "3:on"; then
                enable_txt="${GREEN}已开机自启${NC}"
            else
                enable_txt="${RED}未开机自启${NC}"
            fi
        else
            enable_txt="${YELLOW}未知${NC}"
        fi
        printf "已安装（%b / %b）\n" "$run_txt" "$enable_txt"
    else
        printf "${RED}未安装${NC}\n"
    fi
}

# 优化：独立的开机自启设置函数，install_fail2ban 复用，也可在菜单中单独调用
# 适用场景：已安装但未设置自启、手动装过 fail2ban、systemctl enable 未生效等
enable_fail2ban_autostart() {
    if ! command -v fail2ban-client &>/dev/null; then
        printf "${RED}Fail2Ban 未安装，请先安装${NC}\n"; return
    fi
    printf "${BLUE}正在设置 Fail2Ban 开机自启...${NC}\n"
    if command -v systemctl &>/dev/null; then
        systemctl enable fail2ban &>/dev/null
        if systemctl is-enabled fail2ban &>/dev/null; then
            printf "${GREEN}✔ 已设置开机自启（systemd）${NC}\n"
        else
            printf "${RED}✘ 设置失败，请手动执行: systemctl enable fail2ban${NC}\n"
        fi
        if ! f2b_running; then
            systemctl start fail2ban &>/dev/null && printf "${GREEN}已同步启动 Fail2Ban${NC}\n"
        fi
    else
        chkconfig fail2ban on 2>/dev/null || update-rc.d fail2ban defaults 2>/dev/null
        if command -v chkconfig &>/dev/null && chkconfig --list fail2ban 2>/dev/null | grep -q "3:on"; then
            printf "${GREEN}✔ 已设置开机自启（chkconfig）${NC}\n"
        else
            printf "${YELLOW}已尝试设置，请手动确认: chkconfig fail2ban on 或 update-rc.d fail2ban defaults${NC}\n"
        fi
        if ! f2b_running; then
            service fail2ban start &>/dev/null && printf "${GREEN}已同步启动 Fail2Ban${NC}\n"
        fi
    fi
}

# 优化：多重兜底检测当前登录 IP
# 背景：SSH_CLIENT/SSH_CONNECTION 只在原始 SSH 登录 shell 里存在，
# 若脚本是在 tmux/screen 断开重连后的会话里运行，这两个变量会是空的，
# 导致白名单写入失败而不自知，存在把自己封锁在外的风险。
get_current_client_ip() {
    local ip=""
    ip=$(echo "$SSH_CLIENT" | awk '{print $1}')
    if [ -z "$ip" ]; then
        ip=$(echo "$SSH_CONNECTION" | awk '{print $1}')
    fi
    if [ -z "$ip" ]; then
        # who am i 兜底：适配 tmux/screen 场景，读取终端登录记录里的来源 IP
        ip=$(who am i 2>/dev/null | grep -oE '\([0-9]{1,3}(\.[0-9]{1,3}){3}\)' | tr -d '()' | head -1)
    fi
    if [ -z "$ip" ]; then
        # w 命令兜底：取当前终端对应的登录来源
        ip=$(w -h 2>/dev/null | awk -v tty="$(tty 2>/dev/null | sed 's|/dev/||')" '$2==tty{print $3}' | grep -oE '^[0-9]{1,3}(\.[0-9]{1,3}){3}' | head -1)
    fi
    echo "$ip"
}

install_fail2ban() {
    printf "${BLUE}正在安装 Fail2Ban...${NC}\n"
    if [ "$OS_FAMILY" = "debian" ]; then
        apt-get update -qq && apt-get install -y fail2ban iptables || {
            printf "${RED}Fail2Ban 安装失败${NC}\n"; return
        }
    else
        yum install -y epel-release && yum install -y fail2ban iptables || {
            printf "${RED}Fail2Ban 安装失败${NC}\n"; return
        }
    fi

    local jail_local="/etc/fail2ban/jail.local"
    [ ! -f "$jail_local" ] && cp /etc/fail2ban/jail.conf "$jail_local"
    mkdir -p /etc/fail2ban/jail.d

    grep -q '^ignoreip[[:space:]]*=' "$jail_local" || f2b_ignoreip_set "127.0.0.1/8 ::1"

    # 自动将当前 SSH 连接 IP 写入白名单，防止误封自己
    local current_ip; current_ip=$(get_current_client_ip)
    if [ -n "$current_ip" ] && f2b_ignoreip_add "$current_ip"; then
        printf "${GREEN}已自动将您当前的远程 IP ($current_ip) 加为不限制白名单。${NC}\n"
    else
        printf "${RED}⚠ 未能自动检测到您当前的连接 IP（可能处于 tmux/screen 会话中）！${NC}\n"
        local manual_ip
        read -rp "为避免把自己封锁在外，请手动输入您的公网 IP 加入白名单（留空跳过，风险自担）: " manual_ip
        if [ -n "$manual_ip" ]; then
            if f2b_ignoreip_add "$manual_ip"; then
                printf "${GREEN}已将 %s 加入白名单${NC}\n" "$manual_ip"
            else
                printf "${RED}IP 格式无效，未加入白名单${NC}\n"
            fi
        fi
    fi

    # 显式启用 sshd jail 并指定真实 SSH 端口（不同发行版默认不一致，且 port=ssh 只代表 22）
    local ssh_port; ssh_port=$(safe_ssh_port)
    {
        echo "[sshd]"
        echo "enabled = true"
        echo "port = $ssh_port"
        if [ ! -f /var/log/auth.log ] && [ ! -f /var/log/secure ] && command -v journalctl &>/dev/null; then
            echo "backend = systemd"
        fi
    } > /etc/fail2ban/jail.d/zz-sshd-enabled.local

    enable_fail2ban_autostart

    sleep 2
    if f2b_running; then
        printf "${GREEN}Fail2Ban 安装完成并已启动${NC}\n"
        fail2ban-client status sshd &>/dev/null \
            && printf "${GREEN}sshd 防护已生效（端口 %s）${NC}\n" "$ssh_port" \
            || printf "${YELLOW}⚠ sshd jail 未生效，请检查: fail2ban-client status / journalctl -u fail2ban${NC}\n"
    else
        printf "${RED}Fail2Ban 安装后未能启动，请检查: journalctl -u fail2ban${NC}\n"
    fi
}

show_ban_records() {
    if ! command -v fail2ban-client &>/dev/null; then
        printf "${RED}Fail2Ban 未安装${NC}\n"; return
    fi
    printf "${BLUE}==== 拦截记录 ====${NC}\n"
    fail2ban-client status
    for jail in $(fail2ban-client status | grep "Jail list" | cut -d: -f2 | tr -d ','); do
        printf "${GREEN}-- $jail --${NC}\n"
        fail2ban-client status "$jail"
        echo ""
    done
}

# 优化：新增一键手动解封 IP 功能
unban_ip_fail2ban() {
    if ! command -v fail2ban-client &>/dev/null; then
        printf "${RED}Fail2Ban 未安装${NC}\n"; return
    fi
    local target_ip
    read -rp "请输入需要紧急解封的 IP: " target_ip
    [ -z "$target_ip" ] && printf "${RED}输入不能为空${NC}\n" && return
    valid_ip_or_cidr "$target_ip" || { printf "${RED}IP 格式无效${NC}\n"; return; }

    printf "${YELLOW}正在尝试从所有 Jail 规则中释放 ${target_ip}...${NC}\n"
    local has_unbanned=false jail bset
    for jail in $(fail2ban-client status | grep "Jail list" | cut -d: -f2 | tr -d ','); do
        if fail2ban-client set "$jail" unbanip "$target_ip" &>/dev/null; then
            printf "${GREEN}已成功从 [$jail] 移出该 IP${NC}\n"
            has_unbanned=true
        fi
    done
    # 同时清理手动黑名单 ipset
    if command -v ipset &>/dev/null; then
        for bset in blacklist blacklist6; do
            if ipset del "$bset" "$target_ip" &>/dev/null; then
                printf "${GREEN}已从 ipset [$bset] 移除该 IP${NC}\n"
                has_unbanned=true
                persist_ipset_rules
            fi
        done
    fi
    if [ "$has_unbanned" = false ]; then
        printf "${YELLOW}未在任何活动监控链中发现该 IP 封禁记录。${NC}\n"
    fi
}

config_fail2ban() {
    if ! command -v fail2ban-client &>/dev/null; then
        printf "${RED}Fail2Ban 未安装${NC}\n"; return
    fi
    local conf_file="/etc/fail2ban/jail.local"
    [ ! -f "$conf_file" ] && cp /etc/fail2ban/jail.conf "$conf_file"

    local bantime findtime maxretry
    read -rp "封禁时长(秒, 默认600, -1为永久): " bantime; bantime=${bantime:-600}
    read -rp "时间窗口(秒, 默认600): " findtime; findtime=${findtime:-600}
    read -rp "最大尝试次数(默认5): " maxretry; maxretry=${maxretry:-5}
    if ! [[ $bantime =~ ^(-1|[0-9]+)$ ]] || ! [[ $findtime =~ ^[0-9]+$ ]] || ! [[ $maxretry =~ ^[0-9]+$ ]]; then
        printf "${RED}参数必须是数字，已取消${NC}\n"; return
    fi

    cp "$conf_file" "${conf_file}.bak"
    f2b_set_default_param bantime "$bantime"
    f2b_set_default_param findtime "$findtime"
    f2b_set_default_param maxretry "$maxretry"

    if fail2ban-server -t &>/dev/null; then
        systemctl restart fail2ban 2>/dev/null || service fail2ban restart
        printf "${GREEN}参数已更新，Fail2Ban 已重启${NC}\n"
    else
        cp "${conf_file}.bak" "$conf_file"
        printf "${RED}配置语法错误，已回滚 $conf_file${NC}\n"
    fi
}

uninstall_fail2ban() {
    local confirm
    read -rp "确定要卸载 Fail2Ban 吗？[y/N] " confirm
    [[ ! $confirm =~ ^[Yy]$ ]] && return
    systemctl stop fail2ban 2>/dev/null; systemctl disable fail2ban 2>/dev/null

    # 清理防扫描：探测链、LOG 规则、开机恢复服务与脚本
    remove_portscan_chains
    systemctl disable --now f2b-portscan-restore.service &>/dev/null
    rm -f /etc/systemd/system/f2b-portscan-restore.service /usr/local/sbin/f2b-portscan-restore.sh \
          /etc/fail2ban/scripts/portscan-whiteports.conf /etc/fail2ban/scripts/portscan-ipv6.conf \
          /etc/fail2ban/filter.d/portscan.conf /etc/fail2ban/filter.d/portscan6.conf \
          /etc/fail2ban/jail.d/zz-sshd-enabled.local /etc/fail2ban/jail.d/zz-recidive-enabled.local
    systemctl daemon-reload &>/dev/null

    if [ "$OS_FAMILY" = "debian" ]; then apt-get purge -y fail2ban; else yum remove -y fail2ban; fi
    printf "${GREEN}Fail2Ban 已卸载，防扫描规则与开机恢复服务已清理${NC}\n"
    [ -f /etc/fail2ban/jail.local ] && printf "${YELLOW}已保留 /etc/fail2ban/jail.local（含白名单与自定义 jail），不需要请手动删除。${NC}\n"
}

# 优化：新增独立的白名单管理菜单
# 场景：换了办公地点/新 IP、需要给同事临时加白名单、或安装时自动检测失败需要事后补充
manage_fail2ban_whitelist() {
    local jail_local="/etc/fail2ban/jail.local"
    if [ ! -f "$jail_local" ]; then
        printf "${RED}配置文件不存在，请先安装 Fail2Ban${NC}\n"; return
    fi
    local wl_choice current_list new_ip rm_ip ip
    while true; do
        clear
        printf "${BLUE}===== Fail2Ban 白名单管理 =====${NC}\n"
        current_list=$(f2b_ignoreip_get)
        printf "当前白名单: %s\n" "${current_list:-无}"
        echo "--------------------------------------"
        echo "1. 添加 IP/网段到白名单"
        echo "2. 从白名单移除 IP/网段"
        echo "3. 重新检测并添加当前连接 IP"
        echo "0. 返回"
        read -rp "选择: " wl_choice
        case $wl_choice in
            1)
                read -rp "输入要加入白名单的 IP/网段 (如 1.2.3.4 或 1.2.3.0/24): " new_ip
                [ -z "$new_ip" ] && continue
                if ! valid_ip_or_cidr "$new_ip"; then
                    printf "${RED}格式无效${NC}\n"; _pause; continue
                fi
                cp -f "$jail_local" "${jail_local}.bak"
                f2b_ignoreip_add "$new_ip"
                if fail2ban-server -t &>/dev/null; then
                    f2b_running && fail2ban-client reload &>/dev/null
                    printf "${GREEN}已添加 %s 到白名单${NC}\n" "$new_ip"
                else
                    cp -f "${jail_local}.bak" "$jail_local"
                    printf "${RED}配置语法错误，已回滚${NC}\n"
                fi
                _pause
                ;;
            2)
                read -rp "输入要移除的 IP/网段（需与白名单中完全一致）: " rm_ip
                [ -z "$rm_ip" ] && continue
                cp -f "$jail_local" "${jail_local}.bak"
                if f2b_ignoreip_remove "$rm_ip"; then
                    if fail2ban-server -t &>/dev/null; then
                        f2b_running && fail2ban-client reload &>/dev/null
                        printf "${GREEN}已从白名单移除 %s${NC}\n" "$rm_ip"
                    else
                        cp -f "${jail_local}.bak" "$jail_local"
                        printf "${RED}配置语法错误，已回滚${NC}\n"
                    fi
                else
                    printf "${YELLOW}白名单中没有 %s${NC}\n" "$rm_ip"
                fi
                _pause
                ;;
            3)
                ip=$(get_current_client_ip)
                if [ -z "$ip" ]; then
                    printf "${RED}未能自动检测到当前连接 IP，请使用选项 1 手动添加${NC}\n"
                else
                    cp -f "$jail_local" "${jail_local}.bak"
                    f2b_ignoreip_add "$ip"
                    if fail2ban-server -t &>/dev/null; then
                        f2b_running && fail2ban-client reload &>/dev/null
                        printf "${GREEN}已添加当前连接 IP %s 到白名单${NC}\n" "$ip"
                    else
                        cp -f "${jail_local}.bak" "$jail_local"
                        printf "${RED}配置语法错误，已回滚${NC}\n"
                    fi
                fi
                _pause
                ;;
            0) break ;;
            *) printf "${RED}无效选项${NC}\n"; sleep 1 ;;
        esac
    done
}

# ---------- 防扫描 / 黑名单/地域限制----------
advanced_defense_menu() {
    while true; do
        clear
        printf "${BLUE}===== 高级入侵防御 =====${NC}\n"
        printf "Fail2Ban: "; detect_fail2ban
        echo "1. 启用防端口扫描 (recidive+portscan)"
        echo "2. IP 黑名单管理 (ipset)"
        echo "3. GeoIP 国家/地域封锁 (自动载入)"
        echo "4. WordPress 防护 (wp-login/xmlrpc 爆破)"
        echo "5. 通用 Nginx 日志防护 (404扫描/敏感路径/恶意UA/CC/自定义)"
        echo "0. 返回 Fail2Ban 菜单"
        read -rp "选择: " ad_choice
        case $ad_choice in
            1) enable_portscan_protection ;;
            2) manage_ip_blacklist ;;
            3) manage_geoip ;;
            4) enable_wp_login_protection ;;
            5) enable_nginx_generic_protection ;;
            0) break ;;
            *) printf "${RED}无效选项${NC}\n"; sleep 1 ;;
        esac
    done
}

# ---------- 防端口扫描 ----------
# 优化：检测 firewalld 是否在跑，以及当前 iptables 走的是 legacy 还是 nf_tables 后端。
# 二者一般不会互相清除规则（各自独立生效于同一 netfilter hook），
# 但用 firewall-cmd 审计时看不到这里加的规则，容易误判为没生效，所以在此提前告知。
check_firewall_backend_conflict() {
    if command -v firewall-cmd &>/dev/null && firewall-cmd --state 2>/dev/null | grep -q running; then
        local ipt_backend confirm_continue
        ipt_backend=$(iptables --version 2>&1 | grep -oE '\(legacy\)|\(nf_tables\)' | tr -d '()')
        printf "${YELLOW}⚠ 检测到 firewalld 正在运行（iptables 后端: %s）。${NC}\n" "${ipt_backend:-未知}"
        printf "${YELLOW}  本功能直接操作 iptables，firewall-cmd 审计时看不到这里的规则，请用 iptables -L F2B_PORTSCAN -n 确认。${NC}\n"
        printf "${YELLOW}  旧系统（iptables 后端）上 firewall-cmd --reload 可能清掉这些规则；本脚本在 reload 后会自动重新挂载，${NC}\n"
        printf "${YELLOW}  但若你在脚本外手动 reload，请执行 systemctl restart f2b-portscan-restore 重建。${NC}\n"
        read -rp "是否继续? [Y/n]: " confirm_continue
        confirm_continue=${confirm_continue:-Y}
        [[ ! $confirm_continue =~ ^[Yy]$ ]] && return 1
    fi
    return 0
}

# 优化：从当前已启用的防火墙里读出已放行端口，作为白名单默认值，
# 避免用户在 open_ports() 里新开了业务端口，却忘了同步到这里而被误封
# -------- 已放行端口读取（作为防扫描白名单默认值）--------
get_active_open_ports() {
    local raw="" s
    if command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
        raw=$(ufw status 2>/dev/null | grep "ALLOW" | grep -v '(v6)' | awk '{print $1}' \
              | grep -v '/udp' | sed 's|/tcp||' | tr ',' '\n')
    elif command -v firewall-cmd &>/dev/null && firewall-cmd --state 2>/dev/null | grep -q running; then
        raw=$(firewall-cmd --zone=public --list-ports 2>/dev/null | tr ' ' '\n' | grep '/tcp' | sed 's|/tcp||; s|-|:|')
        for s in $(firewall-cmd --zone=public --list-services 2>/dev/null); do
            raw="$raw"$'\n'$(firewall-cmd --permanent --service="$s" --get-ports 2>/dev/null \
                | tr ' ' '\n' | grep '/tcp' | sed 's|/tcp||; s|-|:|')
        done
    elif command -v iptables &>/dev/null; then
        raw=$(iptables -S INPUT 2>/dev/null | grep -- '-j ACCEPT' | grep -oE -- '--dports? [0-9:,]+' \
              | awk '{print $2}' | tr ',' '\n')
    fi
    echo "$raw" | grep -E '^[0-9]+(:[0-9]+)?$' | sort -t: -k1,1n -k2,2n | awk '!s[$0]++' | paste -sd, -
}

# 优化：持久化探测链，防止重启后静默失效
# 原理：把白名单端口写入配置文件，注册一个在 fail2ban 启动前执行的 systemd 服务，
# 开机自动重建 F2B_PORTSCAN(6) 检测链，不依赖具体发行版的 iptables-persistent 包
# 持久化探测链：写白名单 + 生成恢复脚本（复用同一份 build_portscan_chain）+ systemd 服务
persist_portscan_rules() {
    local white_ports="$1" has6="$2"
    mkdir -p /etc/fail2ban/scripts
    echo "$white_ports" > /etc/fail2ban/scripts/portscan-whiteports.conf
    echo "$has6" > /etc/fail2ban/scripts/portscan-ipv6.conf

    {
        echo '#!/bin/bash'
        echo '# 由 firewall_fail2ban.sh 自动生成，开机重建端口扫描探测链，勿手动编辑'
        declare -f build_portscan_chain
        cat <<'RESTORE_EOF'
WHITE_PORTS=$(cat /etc/fail2ban/scripts/portscan-whiteports.conf 2>/dev/null)
[ -z "$WHITE_PORTS" ] && exit 0
build_portscan_chain iptables F2B_PORTSCAN "Portscan4: " "$WHITE_PORTS" || echo "F2B_PORTSCAN 构建失败" >&2
if [ "$(cat /etc/fail2ban/scripts/portscan-ipv6.conf 2>/dev/null)" = "true" ] && command -v ip6tables &>/dev/null && [ -f /proc/net/if_inet6 ]; then
    build_portscan_chain ip6tables F2B_PORTSCAN6 "Portscan6: " "$WHITE_PORTS" || echo "F2B_PORTSCAN6 构建失败" >&2
fi
exit 0
RESTORE_EOF
    } > /usr/local/sbin/f2b-portscan-restore.sh
    chmod +x /usr/local/sbin/f2b-portscan-restore.sh

    cat > /etc/systemd/system/f2b-portscan-restore.service <<'EOF'
[Unit]
Description=Restore Fail2Ban portscan detection chains (by firewall_fail2ban.sh)
After=network.target iptables-restore-custom.service ufw.service firewalld.service
Before=fail2ban.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/f2b-portscan-restore.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload &>/dev/null
    systemctl enable f2b-portscan-restore.service &>/dev/null
    printf "${GREEN}已注册开机自启恢复服务 (f2b-portscan-restore.service)，重启后探测链会自动重建。${NC}\n"
}

# ---------- 防端口扫描 (修复优化版 v2 - 持久化/IPv6/防火墙冲突检测) ----------
enable_portscan_protection() {
    if ! f2b_running; then
        printf "${RED}Fail2Ban 未运行，请先启动。${NC}\n"
        _pause; return
    fi
    check_firewall_backend_conflict || { _pause; return; }

    local ssh_port; ssh_port=$(safe_ssh_port)
    local detected default_ports listening
    detected=$(get_active_open_ports)
    listening=$(show_listening_ports)
    default_ports=$(echo "${ssh_port},80,443,${detected},${listening}" | tr ',' '\n' | grep -v '^$' \
        | sort -t: -k1,1n -k2,2n | awk '!s[$0]++' | paste -sd, -)

    printf "${YELLOW}⚠ 警告：必须豁免正常业务端口，否则正常访客将被当成扫描者封禁！${NC}\n"
    printf "${BLUE}（默认值已合并：SSH、80/443、防火墙已放行端口、当前对外监听端口）${NC}\n"
    printf "${BLUE}（多节点部署时，别的节点访问的内网端口也要在这里放行，或把节点 IP 加入 Fail2Ban 白名单）${NC}\n"
    local white_ports
    read -rp "请输入要放行的业务端口 (逗号分隔，默认 $default_ports): " white_ports
    white_ports=${white_ports:-"$default_ports"}
    white_ports=${white_ports// /}

    # 保证 SSH 端口一定在白名单里
    local covered=false tok
    for tok in ${white_ports//,/ }; do
        port_covers "${tok/-/:}" "$ssh_port" && covered=true
    done
    [ "$covered" = false ] && white_ports="${white_ports},${ssh_port}"

    local has_ipv6=false
    if command -v ip6tables &>/dev/null && [ -f /proc/net/if_inet6 ]; then
        has_ipv6=true
    fi

    local jail_local="/etc/fail2ban/jail.local"
    local action_dir="/etc/fail2ban/action.d"
    [ -f "$jail_local" ] || cp /etc/fail2ban/jail.conf "$jail_local"

    if [ ! -f "$action_dir/iptables-allports.conf" ]; then
        printf "${RED}✘ 未找到 %s/iptables-allports.conf，Fail2Ban 安装可能不完整，已取消。${NC}\n" "$action_dir"
        _pause; return
    fi
    if [ "$has_ipv6" = true ] && [ ! -f "$action_dir/ip6tables-allports.conf" ]; then
        printf "${YELLOW}⚠ 未找到 ip6tables-allports.conf，将不启用 IPv6 防扫描。${NC}\n"
        has_ipv6=false
    fi

    # ---------- 日志源（优先文件，其次 journal）----------
    local portscan_backend="" logpath_entry=""
    if [ -f /var/log/kern.log ]; then
        logpath_entry="logpath = /var/log/kern.log"
    elif [ -f /var/log/messages ]; then
        logpath_entry="logpath = /var/log/messages"
    elif command -v journalctl &>/dev/null; then
        portscan_backend=$'backend = systemd\njournalmatch = _TRANSPORT=kernel'
    else
        printf "${RED}✘ 未找到内核日志来源，功能启用取消。${NC}\n"
        sleep 2; return
    fi

    # ---------- 先构建探测链：任何失败都中止，不改动 fail2ban 配置 ----------
    printf "${YELLOW}正在构建探测链...${NC}\n"
    if ! build_portscan_chain iptables F2B_PORTSCAN "Portscan4: " "$white_ports"; then
        printf "${RED}✘ IPv4 探测链构建失败（端口格式错误或 iptables 不支持），已取消，未修改 Fail2Ban 配置。${NC}\n"
        _pause; return
    fi
    if [ "$has_ipv6" = true ]; then
        if ! build_portscan_chain ip6tables F2B_PORTSCAN6 "Portscan6: " "$white_ports"; then
            printf "${YELLOW}⚠ IPv6 探测链构建失败，仅启用 IPv4。${NC}\n"
            has_ipv6=false
        fi
    fi

    # ---------- 过滤器 ----------
    cat > /etc/fail2ban/filter.d/portscan.conf <<'EOF'
[Definition]
failregex = .*Portscan4: .* SRC=<HOST>
ignoreregex =
EOF
    if [ "$has_ipv6" = true ]; then
        cat > /etc/fail2ban/filter.d/portscan6.conf <<'EOF'
[Definition]
failregex = .*Portscan6: .* SRC=<HOST>
ignoreregex =
EOF
    fi

    cp "$jail_local" "${jail_local}.bak"

    # 按段落边界删除旧的 [portscan]/[portscan6]
    local section
    for section in portscan portscan6; do
        if grep -q "^\[${section}\]" "$jail_local"; then
            awk -v sec="[$section]" '
                $0 == sec { skip=1; next }
                /^\[/ && skip { skip=0 }
                !skip { print }
            ' "$jail_local" > "${jail_local}.tmp" && mv "${jail_local}.tmp" "$jail_local"
        fi
    done

    cat >> "$jail_local" <<EOF

[portscan]
enabled  = true
filter   = portscan
${logpath_entry}
${portscan_backend}
maxretry = 4
findtime = 60
bantime  = 86400
banaction = iptables-allports[name=portscan]
EOF
    if [ "$has_ipv6" = true ]; then
        cat >> "$jail_local" <<EOF

[portscan6]
enabled  = true
filter   = portscan6
${logpath_entry}
${portscan_backend}
maxretry = 4
findtime = 60
bantime  = 86400
banaction = ip6tables-allports[name=portscan6]
EOF
    fi

    # recidive：新版 jail.conf 里没有 enabled 行，用 jail.d 覆盖文件显式启用
    local recidive_note=""
    if grep -q '^\[recidive\]' /etc/fail2ban/jail.conf "$jail_local" 2>/dev/null; then
        if [ -f /var/log/fail2ban.log ]; then
            mkdir -p /etc/fail2ban/jail.d
            printf '[recidive]\nenabled = true\n' > /etc/fail2ban/jail.d/zz-recidive-enabled.local
            recidive_note="，recidive 已启用"
        else
            printf "${YELLOW}⚠ 未找到 /var/log/fail2ban.log，跳过 recidive。${NC}\n"
        fi
    fi

    printf "${YELLOW}正在使规则生效...${NC}\n"
    if fail2ban-server -t &>/dev/null; then
        fail2ban-client reload &>/dev/null || systemctl restart fail2ban 2>/dev/null
        persist_portscan_rules "$white_ports" "$has_ipv6"
        printf "${GREEN}✔ 防端口扫描已激活！业务端口 ($white_ports) 已被保护，IPv6: %s%s${NC}\n" \
            "$([ "$has_ipv6" = true ] && echo 已启用 || echo 未启用)" "$recidive_note"
    else
        printf "${RED}✘ 配置文件语法错误，已自动回滚。${NC}\n"
        cp "${jail_local}.bak" "$jail_local"
        rm -f /etc/fail2ban/jail.d/zz-recidive-enabled.local
        remove_portscan_chains
    fi
    _pause
}

# ---------- WordPress / nginx wp-login 爆破防护 ----------
# 场景：nginx 反代 WordPress 多节点部署下，wp-login.php / xmlrpc.php 是最常见的暴力破解入口。
# 通过 nginx 访问日志识别对这两个端点的 POST 请求次数，超阈值直接封 IP。
# 依赖 nginx-gateway.sh 已启用的 Cloudflare Real IP 还原，确保日志里记录的是真实客户端 IP。
enable_wp_login_protection() {
    if ! f2b_running; then
        printf "${RED}Fail2Ban 未运行，请先启动。${NC}\n"
        read -rp "按回车键继续..." dummy
        return
    fi

    printf "${BLUE}===== WordPress wp-login/xmlrpc 爆破防护 =====${NC}\n"
    read -rp "nginx 访问日志路径 (支持通配符，多节点可用 *，默认 /var/log/nginx/*access*.log): " log_pattern
    log_pattern=${log_pattern:-"/var/log/nginx/*access*.log"}

    if ! compgen -G "$log_pattern" > /dev/null 2>&1; then
        printf "${YELLOW}⚠ 未在该路径下找到匹配的日志文件，请确认路径正确（仍会继续写入配置）。${NC}\n"
    fi

    read -rp "最大尝试次数(默认5): " maxretry; maxretry=${maxretry:-5}
    read -rp "时间窗口(秒, 默认300): " findtime; findtime=${findtime:-300}
    read -rp "封禁时长(秒, 默认3600): " bantime; bantime=${bantime:-3600}

    # 过滤器：只匹配 POST 请求（GET 是正常打开登录页，不应计入失败次数）
    cat > /etc/fail2ban/filter.d/nginx-wplogin.conf <<'EOF'
[Definition]
failregex = ^<HOST> -.*"POST /(wp-login\.php|xmlrpc\.php)[^"]*" (200|401|403)
ignoreregex =
EOF

    local jail_local="/etc/fail2ban/jail.local"
    [ ! -f "$jail_local" ] && cp /etc/fail2ban/jail.conf "$jail_local"
    cp "$jail_local" "${jail_local}.bak"

    # 移除旧的同名 jail 段落，避免重复写入（沿用 portscan 的 awk 按段落边界删除写法）
    if grep -q '^\[nginx-wplogin\]' "$jail_local"; then
        awk '
            /^\[nginx-wplogin\]/ { skip=1; next }
            /^\[/ && skip { skip=0 }
            !skip { print }
        ' "$jail_local" > "${jail_local}.tmp" && mv "${jail_local}.tmp" "$jail_local"
    fi

    cat >> "$jail_local" <<EOF

[nginx-wplogin]
enabled  = true
port     = http,https
filter   = nginx-wplogin
logpath  = ${log_pattern}
maxretry = ${maxretry}
findtime = ${findtime}
bantime  = ${bantime}
EOF

    if fail2ban-server -t 2>/dev/null; then
        fail2ban-client reload &>/dev/null || systemctl restart fail2ban 2>/dev/null
        printf "${GREEN}✔ WordPress 爆破防护已启用（wp-login.php / xmlrpc.php，%s 次/%s 秒 → 封 %s 秒）${NC}\n" "$maxretry" "$findtime" "$bantime"
    else
        printf "${RED}✘ 配置文件语法错误，已自动回滚。${NC}\n"
        cp "${jail_local}.bak" "$jail_local"
    fi

    read -rp "按回车键继续..." dummy
}

# ---------- 通用 Nginx 日志防护 ----------
# 场景：不局限于 WordPress，覆盖 404 扫描、敏感路径探测、恶意 UA、通用高频(CC)、自定义规则。
# 假定日志是 Nginx 默认 combined 格式：
#   $remote_addr - $remote_user [$time_local] "$request" $status $body_bytes_sent "$http_referer" "$http_user_agent"
# 同样依赖 nginx-gateway.sh 的 Real IP 还原，确保日志里是真实客户端 IP。

# 内部公共函数：写入 filter + jail 段，语法校验，失败自动回滚
# 参数: $1=jail名 $2=filter名 $3=failregex $4=默认maxretry $5=默认findtime $6=默认bantime $7=描述文字
_nginx_write_jail() {
    local jail_name="$1" filter_name="$2" failregex="$3"
    local def_maxretry="$4" def_findtime="$5" def_bantime="$6" desc="$7" ignoreregex="$8"

    read -rp "日志文件路径 (支持通配符；Nginx 默认 /var/log/nginx/*access*.log，若读 Node/PM2 应用日志请填对应路径，如 /root/.pm2/logs/app-out.log): " log_pattern
    log_pattern=${log_pattern:-"/var/log/nginx/*access*.log"}
    if ! compgen -G "$log_pattern" > /dev/null 2>&1; then
        printf "${YELLOW}⚠ 未在该路径下找到匹配的日志文件，请确认路径正确（仍会继续写入配置）。${NC}\n"
    fi

    read -rp "最大尝试次数(默认${def_maxretry}): " maxretry; maxretry=${maxretry:-$def_maxretry}
    read -rp "时间窗口(秒, 默认${def_findtime}): " findtime; findtime=${findtime:-$def_findtime}
    read -rp "封禁时长(秒, 默认${def_bantime}, -1为永久): " bantime; bantime=${bantime:-$def_bantime}

    if ! [[ $jail_name =~ ^[A-Za-z0-9_-]+$ && $filter_name =~ ^[A-Za-z0-9_-]+$ ]]; then
        printf "${RED}名称只能包含字母/数字/下划线/短横线${NC}\n"; return
    fi
    if ! [[ $maxretry =~ ^[0-9]+$ && $findtime =~ ^[0-9]+$ && $bantime =~ ^(-1|[0-9]+)$ ]]; then
        printf "${RED}参数必须是数字，已取消${NC}\n"; return
    fi

    cat > "/etc/fail2ban/filter.d/${filter_name}.conf" <<EOF
[Definition]
failregex = ${failregex}
ignoreregex = ${ignoreregex}
EOF

    local jail_local="/etc/fail2ban/jail.local"
    [ ! -f "$jail_local" ] && cp /etc/fail2ban/jail.conf "$jail_local"
    cp "$jail_local" "${jail_local}.bak"

    # 移除旧的同名 jail 段落，避免重复写入（沿用 wplogin 的 awk 按段落边界删除写法）
    if grep -q "^\[${jail_name}\]" "$jail_local"; then
        awk -v s="[${jail_name}]" '
            $0==s { skip=1; next }
            /^\[/ && skip { skip=0 }
            !skip { print }
        ' "$jail_local" > "${jail_local}.tmp" && mv "${jail_local}.tmp" "$jail_local"
    fi

    cat >> "$jail_local" <<EOF

[${jail_name}]
enabled  = true
port     = http,https
filter   = ${filter_name}
logpath  = ${log_pattern}
maxretry = ${maxretry}
findtime = ${findtime}
bantime  = ${bantime}
EOF

    if fail2ban-server -t 2>/dev/null; then
        fail2ban-client reload &>/dev/null || systemctl restart fail2ban 2>/dev/null
        printf "${GREEN}✔ %s 已启用（%s 次/%s 秒 → 封 %s 秒）${NC}\n" "$desc" "$maxretry" "$findtime" "$bantime"
    else
        printf "${RED}✘ 配置文件语法错误，已自动回滚。${NC}\n"
        cp "${jail_local}.bak" "$jail_local"
    fi
}

enable_nginx_generic_protection() {
    if ! f2b_running; then
        printf "${RED}Fail2Ban 未运行，请先启动。${NC}\n"
        read -rp "按回车键继续..." dummy
        return
    fi

    while true; do
        clear
        printf "${BLUE}===== 通用 Nginx 日志防护 =====${NC}\n"
        printf "${YELLOW}提示：站点在 Cloudflare 后时，务必先让 nginx 还原真实访客 IP 并把 CF 网段加入白名单，否则会把 CF 节点封掉；\n"
        printf "      且 iptables 封禁对经 CF 访问的访客不生效。图片密集的站点请适当调高 4/7 的阈值。${NC}\n"
        echo "1. 404 高频扫描防护 (探测不存在路径的扫描器)"
        echo "2. 敏感路径探测防护 (.env/.git/phpmyadmin 等一次即封)"
        echo "3. 恶意 UA 拦截 (sqlmap/nikto/masscan 等扫描/爆破工具)"
        echo "4. 通用高频请求(CC)防护 (不限状态码，单IP短时间高频访问)"
        echo "--- Next.js / Node.js 专属 ---"
        echo "5. API 认证接口爆破防护 (/api/auth, /api/login, NextAuth 等)"
        echo "6. Next.js/Node 源码与配置探测防护 (.env/.git/next.config.js 等)"
        echo "7. /_next/image 接口滥用防护 (防 SSRF 探测/刷资源)"
        echo "8. GraphQL 接口滥用防护 (/graphql, /api/graphql 高频)"
        echo "9. Gallery-App 登录接口爆破防护 (/api/login, /api/monkey/login)"
        echo "10. 自定义规则 (自行输入 failregex，如某接口爆破)"
        echo "0. 返回"
        read -rp "选择: " g_choice
        case $g_choice in
            1)
                _nginx_write_jail "nginx-404scan" "nginx-404scan" \
'^<HOST> -.*"(GET|POST|HEAD) [^"]*" 404' \
                    20 60 3600 "404 扫描防护" "$BOT_IGNORE"
                read -rp "按回车键继续..." dummy
                ;;
            2)
                _nginx_write_jail "nginx-pathprobe" "nginx-pathprobe" \
'^<HOST> -.*"(GET|POST|HEAD) /(\.env|\.git\/|\.svn\/|\.ssh\/|wp-config\.php\.bak|phpmyadmin|pma\/|adminer\.php|actuator\/env|\.aws\/credentials|docker-compose\.ya?ml|\.DS_Store|config\.php\.bak|backup\.sql)[^"]*"' \
                    1 600 86400 "敏感路径探测防护"
                read -rp "按回车键继续..." dummy
                ;;
            3)
                _nginx_write_jail "nginx-badua" "nginx-badua" \
'^<HOST> -.*"(GET|POST|HEAD) [^"]*".*"[^"]*(?i:sqlmap|nikto|nmap|masscan|nessus|acunetix|w3af|havij|dirbuster|gobuster|wpscan|zgrab|nuclei)[^"]*"$' \
                    1 600 86400 "恶意 UA 拦截"
                read -rp "按回车键继续..." dummy
                ;;
            4)
                _nginx_write_jail "nginx-flood" "nginx-flood" \
'^<HOST> -' \
                    300 10 600 "高频请求(CC)防护" "$BOT_IGNORE"
                read -rp "按回车键继续..." dummy
                ;;
            5)
                # NextAuth 默认路径是 /api/auth/*（callback/credentials, signin, session 等），
                # 也覆盖常见的自定义 /api/login、/api/signin
                _nginx_write_jail "nginx-apiauth" "nginx-apiauth" \
'^<HOST> -.*"POST /api/(auth|login|signin|session)[^"]*" (401|403|429)' \
                    5 300 3600 "API 认证接口爆破防护"
                read -rp "按回车键继续..." dummy
                ;;
            6)
                # Next.js 构建产物/配置文件、Node 常见泄露路径，正常用户不会碰
                _nginx_write_jail "nginx-nodesrc" "nginx-nodesrc" \
'^<HOST> -.*"(GET|POST|HEAD) /(\.env(\.\w+)?|\.git\/|next\.config\.(js|mjs|ts)|package(-lock)?\.json|node_modules\/|_next\/webpack-hmr|\.next\/(server|standalone)\/|ecosystem\.config\.js|server\.js|ssr-manifest\.json)[^"]*"' \
                    1 600 86400 "Next.js/Node 源码与配置探测防护"
                read -rp "按回车键继续..." dummy
                ;;
            7)
                # Image Optimization 接口本身是合法功能，正常用户请求量不会很密集，
                # 阈值比敏感路径宽松一些，但比普通页面请求严格
                _nginx_write_jail "nginx-nextimage" "nginx-nextimage" \
'^<HOST> -.*"GET /_next/image\?url=' \
                    200 60 1800 "/_next/image 接口滥用防护" "$BOT_IGNORE"
                read -rp "按回车键继续..." dummy
                ;;
            8)
                _nginx_write_jail "nginx-graphql" "nginx-graphql" \
'^<HOST> -.*"POST /(api/)?graphql[^"]*"' \
                    60 60 1800 "GraphQL 接口滥用防护"
                read -rp "按回车键继续..." dummy
                ;;
            9)
                # 专为 gallery-app 定制：前台 /api/login 与后台 /api/monkey/login 是两套独立体系，
                # 应用自身已做账号锁定(5次锁15分钟)+IP限流(10次/分钟)，失败只会返回 401 或 429，
                # 不会出现 403，此处默认阈值比应用层限流更松，避免跟应用层锁定逻辑打架、
                # 主要用于在防火墙层直接丢弃持续爆破该 IP 的连接。
                _nginx_write_jail "nginx-gallery-login" "nginx-gallery-login" \
'^<HOST> -.*"POST /api/(login|monkey/login)[^"]*" (401|429)' \
                    10 300 3600 "Gallery-App 登录接口爆破防护"
                read -rp "按回车键继续..." dummy
                ;;
            10)
                read -rp "请输入自定义 filter/jail 名(英文, 如 nginx-loginapi): " cname
                [ -z "$cname" ] && continue
                if ! [[ $cname =~ ^[A-Za-z0-9_-]+$ ]]; then printf "${RED}名称只能包含字母/数字/下划线/短横线${NC}\n"; sleep 1; continue; fi
                echo "请输入 failregex（需包含 <HOST> 占位符）："
                echo "示例：^<HOST> -.*\"POST /api/login[^\"]*\" 401"
                read -r custom_regex
                [ -z "$custom_regex" ] && continue
                if [[ "$custom_regex" != *"<HOST>"* ]]; then printf "${RED}failregex 必须包含 <HOST>${NC}\n"; sleep 1; continue; fi
                _nginx_write_jail "$cname" "$cname" "$custom_regex" 5 300 3600 "自定义规则($cname)"
                read -rp "按回车键继续..." dummy
                ;;
            0) break ;;
            *) printf "${RED}无效选项${NC}\n"; sleep 1 ;;
        esac
    done
}

# ---------- IP 黑名单管理 ----------
# ---------- IP 黑名单管理 ----------
manage_ip_blacklist() {
    if ! command -v ipset &>/dev/null; then
        printf "${YELLOW}未检测到 ipset 环境，正在尝试自动配置...${NC}\n"
        if [ "$OS_FAMILY" = "debian" ]; then
            apt-get update -qq && apt-get install -y ipset
        else
            yum install -y ipset
        fi
        command -v ipset &>/dev/null || { printf "${RED}ipset 安装失败${NC}\n"; _pause; return; }
    fi

    local ip_choice ban_ip unban_ip bset ipt myip sure
    while true; do
        clear
        printf "${BLUE}===== IP 黑名单 (ipset) =====${NC}\n"
        echo "1. 查看黑名单列表"
        echo "2. 手动添加 IP 到黑名单 (支持 IPv4/IPv6 单个地址)"
        echo "3. 从黑名单移除 IP"
        echo "4. 彻底清空黑名单"
        echo "5. 立即持久化保存 (增删时已自动保存，开机由 f2b-ipset-restore 服务恢复)"
        echo "0. 返回"
        read -rp "选择: " ip_choice
        case $ip_choice in
            1)
                ipset list blacklist 2>/dev/null || echo "IPv4 黑名单集合当前未创建"
                ipset list blacklist6 2>/dev/null
                _pause
                ;;
            2)
                read -rp "输入要封禁的 IP: " ban_ip
                [ -z "$ban_ip" ] && continue
                if [[ $ban_ip == */* ]] || ! valid_ip_or_cidr "$ban_ip"; then
                    printf "${RED}请输入合法的单个 IPv4/IPv6 地址（不支持网段）${NC}\n"; _pause; continue
                fi
                myip=$(get_current_client_ip)
                if [ -n "$myip" ] && [ "$myip" = "$ban_ip" ]; then
                    printf "${RED}⚠ 这是您当前的连接 IP，封禁后会立刻断开！${NC}\n"
                    read -rp "输入 YES 确认: " sure
                    [ "$sure" = "YES" ] || continue
                fi
                if [[ $ban_ip == *:* ]]; then
                    bset=blacklist6; ipt=ip6tables
                    ipset create blacklist6 hash:ip family inet6 timeout 0 -exist
                else
                    bset=blacklist; ipt=iptables
                    ipset create blacklist hash:ip timeout 0 -exist
                fi
                if ipset add "$bset" "$ban_ip" -exist; then
                    "$ipt" -C INPUT -m set --match-set "$bset" src -j DROP 2>/dev/null || \
                        "$ipt" -I INPUT -m set --match-set "$bset" src -j DROP
                    persist_ipset_rules
                    printf "${GREEN}已成功将 %s 拉入黑名单并彻底丢弃其报文（已持久化）。${NC}\n" "$ban_ip"
                else
                    printf "${RED}添加失败，请检查 IP 是否合法${NC}\n"
                fi
                _pause
                ;;
            3)
                read -rp "输入要解除的 IP: " unban_ip
                [ -z "$unban_ip" ] && continue
                if [[ $unban_ip == *:* ]]; then bset=blacklist6; else bset=blacklist; fi
                if ipset del "$bset" "$unban_ip" 2>/dev/null; then
                    persist_ipset_rules
                    printf "${GREEN}IP %s 已从黑名单中移除${NC}\n" "$unban_ip"
                else
                    printf "${YELLOW}黑名单中没有 %s${NC}\n" "$unban_ip"
                fi
                _pause
                ;;
            4)
                ipset flush blacklist 2>/dev/null
                ipset flush blacklist6 2>/dev/null
                persist_ipset_rules
                printf "${GREEN}黑名单池已全部清空${NC}\n"
                _pause
                ;;
            5)
                persist_ipset_rules
                printf "${GREEN}已保存至 /etc/iptables/ipset.rules，并注册开机恢复服务 (f2b-ipset-restore.service)${NC}\n"
                _pause
                ;;
            0) break ;;
            *) printf "${RED}无效选项${NC}\n"; sleep 1 ;;
        esac
    done
}

# ---------- GeoIP 自动化地域封锁 (基于 ipset) ----------
manage_geoip() {
    if ! command -v ipset &>/dev/null || ! command -v wget &>/dev/null; then
        printf "${YELLOW}正在安装地域封锁所需依赖 (ipset, wget)...${NC}\n"
        if [ "$OS_FAMILY" = "debian" ]; then
            apt-get update -qq && apt-get install -y ipset wget
        else
            yum install -y ipset wget
        fi
        if ! command -v ipset &>/dev/null || ! command -v wget &>/dev/null; then
            printf "${RED}依赖安装失败${NC}\n"; _pause; return
        fi
    fi

    local geo_choice cc blocked setname
    while true; do
        clear
        printf "${BLUE}===== GeoIP 地域封锁 (一键版) =====${NC}\n"
        echo "提示：基于 ipdeny.com 的 IPv4 地址库和 ipset 实现；站点在 CDN/Cloudflare 后面时本功能对访客无效"
        echo "--------------------------------------------------------"
        echo "1. 封锁指定国家/地区"
        echo "2. 解封指定国家/地区"
        echo "3. 查看当前已封锁的地区"
        echo "4. 清空所有地域封锁"
        echo "0. 返回上级菜单"
        read -rp "选择: " geo_choice
        case $geo_choice in
            1)
                read -rp "请输入要封锁的国家代码 (2位字母，如 cn=中国, ru=俄罗斯, us=美国): " cc
                cc=$(echo "$cc" | tr '[:upper:]' '[:lower:]')
                if [[ ! "$cc" =~ ^[a-z]{2}$ ]]; then
                    printf "${RED}格式错误，请输入正确的2位字母代码！${NC}\n"
                    sleep 2; continue
                fi
                geoip_block "$cc"
                _pause
                ;;
            2)
                read -rp "请输入要解封的国家代码 (如 cn): " cc
                cc=$(echo "$cc" | tr '[:upper:]' '[:lower:]')
                if [[ ! "$cc" =~ ^[a-z]{2}$ ]]; then
                    printf "${RED}格式错误${NC}\n"; sleep 1; continue
                fi
                setname="geoip_$cc"
                # 先删 iptables 规则（可能有重复），再销毁 ipset 集合
                while iptables -D INPUT -m set --match-set "$setname" src -j DROP 2>/dev/null; do :; done
                ipset destroy "$setname" 2>/dev/null
                persist_ipset_rules
                printf "${GREEN}已解除对 [%s] 地区的封锁${NC}\n" "$cc"
                _pause
                ;;
            3)
                printf "${GREEN}当前已被封锁的地区代码：${NC}\n"
                blocked=$(ipset list -n 2>/dev/null | grep -E '^geoip_[a-z]{2}$' | sed 's/geoip_//')
                if [ -z "$blocked" ]; then
                    echo "当前未配置任何地域封锁。"
                else
                    echo "$blocked"
                fi
                _pause
                ;;
            4)
                printf "${YELLOW}正在清空所有 GeoIP 封锁规则...${NC}\n"
                for setname in $(ipset list -n 2>/dev/null | grep -E '^geoip_[a-z]{2}$'); do
                    while iptables -D INPUT -m set --match-set "$setname" src -j DROP 2>/dev/null; do :; done
                    ipset destroy "$setname" 2>/dev/null
                done
                persist_ipset_rules
                printf "${GREEN}所有地域封锁已全部清空${NC}\n"
                _pause
                ;;
            0) break ;;
            *) printf "${RED}无效选项${NC}\n"; sleep 1 ;;
        esac
    done
}

fail2ban_menu() {
    while true; do
        clear
        printf "${BLUE}===== Fail2Ban 管理 =====${NC}\n"
        printf "当前状态："; detect_fail2ban
        echo "1. 安装 Fail2Ban"
        echo "2. 查看当前拦截记录"
        echo "3. 手动一键解封指定 IP"
        echo "4. 基础参数配置"
        echo "5. 卸载 Fail2Ban"
        echo "6. 防扫/黑名单/地域限制"
        echo "7. 设置/确认开机自启"
        echo "8. 白名单管理"
        echo "0. 返回上级菜单"
        read -rp "请选择操作: " fb_choice
        case $fb_choice in
            1) install_fail2ban ;;
            2) show_ban_records ;;
            3) unban_ip_fail2ban ;;
            4) config_fail2ban ;;
            5) uninstall_fail2ban ;;
            6) advanced_defense_menu ;;
            7) enable_fail2ban_autostart ;;
            8) manage_fail2ban_whitelist ;;
            0) break ;;
            *) printf "${RED}无效选项${NC}\n" ;;
        esac
        echo ""; read -rp "按回车键继续..." dummy
    done
}

# 组合菜单
firewall_menu() {
    while true; do
        clear
        printf "${BLUE}===== 防火墙 / Fail2Ban 管理 =====${NC}\n"
        printf "当前防火墙状态："; detect_firewall
        printf "当前 Fail2Ban 状态："; detect_fail2ban
        echo "--------------------------------------"
        echo "1. 安装防火墙"
        echo "2. 开启防火墙"
        echo "3. 开放全部端口"
        echo "4. 关闭全部端口"
        echo "5. 开放指定端口"
        echo "6. 关闭指定端口"
        echo "7. 查看防火墙详细状态"
        echo "--------------------------------------"
        echo "8. Fail2Ban 管理"
        echo "0. 返回主菜单"
        read -rp "请选择操作: " fw_choice
        case $fw_choice in
            1) install_firewall ;;
            2) enable_firewall ;;
            3) open_all_ports ;;
            4) close_all_ports ;;
            5) open_ports ;;
            6) close_ports ;;
            7) show_firewall_status ;;
            8) fail2ban_menu ;;
            0) break ;;
            *) printf "${RED}无效选项${NC}\n" ;;
        esac
    done
}

firewall_menu
