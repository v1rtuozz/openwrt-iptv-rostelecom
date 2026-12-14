#!/bin/sh

set -u
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

VER="3.1.0"
TMPDIR=/tmp/iptv-v3

# ---- то что меняется в меню ----
rb_timeout=180
cap_time=20
single_lan=0
use_pppoe=1
wan_dev=""
iptv_dev=""
ip_lan="192.168.100.1"
mask_lan="255.255.255.0"
ip_up="10.0.0.1/24"
altnet_list="198.18.20.5 10.179.47.27 10.171.151.11 212.12.12.235 212.12.12.234 212.193.149.193 212.193.157.250 46.235.189.194 195.209.81.195 212.193.155.254 212.193.153.129 212.193.155.240 65.9.46.41"

# ---- рабочее ----
workdir=""
snap=""
confirm=""
wd_pid=""
rollback_sh=""
restored=0
rule_mcast=""
phy_up=""
lan_ports=""
iptv_port=""
pppoe_user=""
pppoe_pass=""
model=""
files="network firewall dhcp igmpproxy"

info() { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

cleanup() { [ -n "$workdir" ] && [ -d "$workdir" ] && rm -rf "$workdir"; }
trap cleanup EXIT
trap 'printf "\nПрервано.\n" >&2; exit 130' HUP INT TERM

pause() { printf 'Enter...'; IFS= read -r _ || true; }

ask() {
    p="$1"; d="${2:-}"
    if [ -n "$d" ]; then printf '%s [%s]: ' "$p" "$d" >&2
    else printf '%s: ' "$p" >&2
    fi
    IFS= read -r v || v=""
    [ -n "$v" ] || v="$d"
    printf '%s' "$v"
}

uc()  { uci -c "$workdir" "$@"; }
ucq() { uci -q -c "$workdir" "$@"; }
ulist() { ucq get "$1" 2>/dev/null | tr -d "\"'"; }

dedup() {
    out=""
    for w in $1; do
        [ -n "$w" ] || continue
        case " $out " in *" $w "*) ;; *) out="$out $w" ;; esac
    done
    printf '%s' "$out"
}

set_list() {
    s="$1"; k="$2"; vals=$(dedup "$3")
    uc delete "$s.$k" >/dev/null 2>&1 || true
    for v in $vals; do uc add_list "$s.$k=$v" || return 1; done
    return 0
}

add_uniq() {
    s="$1"; k="$2"; v="$3"
    cur=$(ulist "$s.$k")
    case " $cur " in *" $v "*) return 0 ;; esac
    uc add_list "$s.$k=$v"
}

find_sec() {
    i=0
    while ucq get "$1.@$2[$i]" >/dev/null 2>&1; do
        n=$(ucq get "$1.@$2[$i].name" 2>/dev/null || true)
        [ "$n" = "$3" ] && { printf '%s.@%s[%s]' "$1" "$2" "$i"; return 0; }
        i=$((i + 1))
    done
    return 1
}

ensure_zone() {
    if sec=$(find_sec firewall zone "$2"); then :; else
        sec="firewall.$1"
        uc set "$sec=zone" || return 1
        uc set "$sec.name=$2" || return 1
    fi
    printf '%s' "$sec"
}

ensure_rule() {
    if sec=$(find_sec firewall rule "$2"); then :; else
        sec="firewall.$1"
        uc set "$sec=rule" || return 1
        uc set "$sec.name=$2" || return 1
    fi
    printf '%s' "$sec"
}

running() { pidof "$1" >/dev/null 2>&1 || pgrep -x "$1" >/dev/null 2>&1; }

jtrue() {
    if command -v jsonfilter >/dev/null 2>&1; then
        jsonfilter -e "@.$1" 2>/dev/null | grep -qx true
    else
        grep -Eq "\"$1\"[[:space:]]*:[[:space:]]*true"
    fi
}

wan_up() {
    if command -v ifstatus >/dev/null 2>&1; then
        ifstatus wan 2>/dev/null | jtrue up
    else
        ubus call network.interface.wan status 2>/dev/null | jtrue up
    fi
}

get_model() {
    m=""
    if [ -r /etc/board.json ] && command -v jsonfilter >/dev/null 2>&1; then
        m=$(jsonfilter -e '@.model.name' /etc/board.json 2>/dev/null || true)
    fi
    if [ -z "$m" ] && command -v ubus >/dev/null 2>&1; then
        m=$(ubus call system board 2>/dev/null | jsonfilter -e '@.model.name' 2>/dev/null || true)
    fi
    printf '%s' "${m:-unknown}"
}

# ---- UCI value read/write ----
# uci show даёт "key='value'" с экранированием одинарных кавычек как '\''.
# Читаем, снимаем внешние кавычки, разэкранируем. Так можно сравнивать
# с тем что ввёл юзер, включая пароли с кавычками.

uci_get_val() {
    v=$(uci -c "$workdir" show "$1" 2>/dev/null | head -1 | sed "s/^[^=]*=//")
    [ -n "$v" ] || return 1
    case "$v" in
        \'*\')
            v=${v#\'}
            v=${v%\'}
            v=$(printf '%s' "$v" | sed "s/'\\\\''/'/g")
            ;;
    esac
    printf '%s' "$v"
}

check_pppoe_written() {
    [ "$use_pppoe" -eq 1 ] || return 0
    [ -n "$pppoe_user" ] || return 0

    su=$(uci_get_val network.wan.username || true)
    [ "$su" = "$pppoe_user" ] || \
        die "username после записи не совпал с введённым. Смотри uci show network.wan"

    sp=$(uci_get_val network.wan.password || true)
    [ "$sp" = "$pppoe_pass" ] || \
        die "password после записи не совпал. Скорее всего спецсимволы, смотри uci show network.wan"
    return 0
}

# ---- snapshot/rollback/watchdog ----

make_snap() {
    mkdir -p "$TMPDIR" || die "mkdir $TMPDIR"
    snap="$TMPDIR/snap.$$"
    rm -rf "$snap"; mkdir -p "$snap" || die "mkdir snap"
    for f in $files; do
        [ -f "/etc/config/$f" ] && cp -a "/etc/config/$f" "$snap/$f" || true
    done
    confirm="$TMPDIR/confirm.$$"
    wd_pid="$TMPDIR/wd.$$.pid"
    rollback_sh="$TMPDIR/rb.$$.sh"
    rm -f "$confirm" "$wd_pid" "$rollback_sh"
}

kill_wd() {
    [ -n "${confirm:-}" ] && : > "$confirm" 2>/dev/null || true
    if [ -f "$wd_pid" ]; then
        p=$(cat "$wd_pid" 2>/dev/null)
        [ -n "$p" ] && kill "$p" 2>/dev/null || true
        rm -f "$wd_pid"
    fi
}

do_restore() {
    [ "$restored" -eq 1 ] && return 0
    restored=1
    kill_wd
    info "Откат..."
    for f in $files; do
        if [ -f "$snap/$f" ]; then
            cp -a "$snap/$f" "/etc/config/$f" || warn "не восстановил $f"
        else
            rm -f "/etc/config/$f"
        fi
    done
    sync
    /etc/init.d/network reload >/dev/null 2>&1
    /etc/init.d/dnsmasq restart >/dev/null 2>&1
    /etc/init.d/firewall reload >/dev/null 2>&1
    [ -x /etc/init.d/igmpproxy ] && /etc/init.d/igmpproxy restart >/dev/null 2>&1
    rm -rf "$snap"
    warn "Снимок восстановлен. Проверь доступ."
}

arm_wd() {
    cat > "$rollback_sh" <<EOF
#!/bin/sh
sleep $rb_timeout
[ -f "$confirm" ] && exit 0
for f in $files; do
    if [ -f "$snap/\$f" ]; then
        cp -a "$snap/\$f" "/etc/config/\$f" 2>/dev/null
    else
        rm -f "/etc/config/\$f"
    fi
done
sync
/etc/init.d/network reload >/dev/null 2>&1
/etc/init.d/dnsmasq restart >/dev/null 2>&1
/etc/init.d/firewall reload >/dev/null 2>&1
[ -x /etc/init.d/igmpproxy ] && /etc/init.d/igmpproxy restart >/dev/null 2>&1
rm -rf "$snap"
EOF
    chmod 700 "$rollback_sh" || die "chmod rb"
    nohup "$rollback_sh" >/dev/null 2>&1 &
    echo $! > "$wd_pid"
    info "Watchdog: откат через ${rb_timeout}s если не будет подтверждения"
}

ok_wd() { kill_wd; rm -rf "$snap"; }

# ---- work ----

prep_work() {
    workdir=$(mktemp -d "$TMPDIR/work.XXXXXX") || die "mktemp work"
    for f in $files; do
        if [ -f "/etc/config/$f" ]; then
            cp -a "/etc/config/$f" "$workdir/$f" || die "copy $f"
        else
            : > "$workdir/$f" || die "create $f"
        fi
    done
}

write_cfg() {
    f="$1"
    [ -f "$workdir/$f" ] || return 1
    uc commit "$f" >/dev/null 2>&1 || true
    t="/etc/config/$f.v3.$$"
    cat "$workdir/$f" > "$t" || return 1
    chmod 600 "$t" || return 1
    mv "$t" "/etc/config/$f" || return 1
}

write_all() {
    for f in $files; do write_cfg "$f" || return 1; done
    sync
}

# ---- LAN ports ----

lan_port_list() {
    ports=""

    if [ -r /etc/board.json ] && command -v jsonfilter >/dev/null 2>&1; then
        ports=$(jsonfilter -e '@.network.lan.ports[*]' /etc/board.json 2>/dev/null | tr '\n' ' ')
    fi

    if [ -z "$ports" ]; then
        i=0
        while uci -q get "network.@device[$i]" >/dev/null 2>&1; do
            n=$(uci -q get "network.@device[$i].name" 2>/dev/null | tr -d "\"'")
            if [ "$n" = "br-lan" ]; then
                ports=$(uci -q get "network.@device[$i].ports" 2>/dev/null | tr -d "\"'")
                break
            fi
            i=$((i + 1))
        done
    fi

    # Если br-lan пуст, а в br-iptv что-то есть - значит это ре-ран
    # после single_lan-режима. Берём порт из br-iptv чтобы не потерять.
    if [ -z "$ports" ]; then
        i=0
        while uci -q get "network.@device[$i]" >/dev/null 2>&1; do
            n=$(uci -q get "network.@device[$i].name" 2>/dev/null | tr -d "\"'")
            if [ "$n" = "br-iptv" ]; then
                ports=$(uci -q get "network.@device[$i].ports" 2>/dev/null | tr -d "\"'")
                break
            fi
            i=$((i + 1))
        done
    fi

    # lan.device напрямую - VLAN или одиночный интерфейс без бриджа
    if [ -z "$ports" ]; then
        d=$(uci -q get network.lan.device 2>/dev/null | tr -d "\"'")
        case "$d" in
            *.*) ports="${d%.*}" ;;
            eth*|lan*|swp*) ports="$d" ;;
        esac
    fi

    if [ -z "$ports" ]; then
        for d in /sys/class/net/*; do
            n=${d##*/}
            case "$n" in lan*) ports="$ports $n" ;; esac
        done
    fi

    out=""
    for p in $ports; do
        case "$p" in wan|wan.*|pppoe-*|br-*) continue ;; esac
        case " $out " in *" $p "*) continue ;; esac
        out="$out $p"
    done
    printf '%s' "$out"
}

check_lan_dev() {
    d=$(ucq get network.lan.device 2>/dev/null | tr -d "\"'")

    if [ "$d" = "br-lan" ]; then
        cnt=0
        for p in $lan_ports; do cnt=$((cnt + 1)); done
        if [ "$cnt" -le 1 ]; then
            [ "$single_lan" -eq 1 ] || \
                die "Один LAN-порт ($lan_ports). IPTV заберёт его, LAN пропадёт.
                     Включи опцию 'IPTV на 1 LAN' в Настройках (3), если согласен,
                     или используй роутер с 2+ LAN-портами."
            printf 'IPTV займёт единственный LAN-порт (%s). Управление только по wifi. Точно? (y/N): ' "$lan_ports"
            read -r a
            case "$a" in y|Y) ;; *) die "Отменено" ;; esac
            iptv_port=$(printf '%s' "$lan_ports" | awk '{print $1}')
            info "IPTV на: $iptv_port"
        fi
        return 0
    fi

    warn "network.lan.device = '$d' (не br-lan)"
    warn "На однопортовом без VLAN разделить LAN и IPTV нельзя."
    printf 'Продолжить как есть? (y/N): '
    read -r a
    case "$a" in y|Y) return 0 ;; *) die "Отменено" ;; esac
}

pick_iptv_port() {
    [ -n "$iptv_port" ] && return 0
    [ -n "$lan_ports" ] || die "LAN-портов нет"

    cnt=0
    for p in $lan_ports; do cnt=$((cnt + 1)); done

    printf '\nLAN-порты: '
    i=1
    for p in $lan_ports; do printf '%d=%s ' "$i" "$p"; i=$((i + 1)); done
    printf '\n'

    def=""
    for p in $lan_ports; do def="$p"; done
    a=$(ask "Порт под IPTV (номер или имя)" "$def")

    case "$a" in
        *[!0-9]*)
            case " $lan_ports " in
                *" $a "*) iptv_port="$a" ;;
                *) die "Порт '$a' не в списке" ;;
            esac ;;
        *)
            [ "$a" -ge 1 ] && [ "$a" -le "$cnt" ] || die "Нет такого номера"
            i=1
            for p in $lan_ports; do
                [ "$i" -eq "$a" ] && iptv_port="$p"
                i=$((i + 1))
            done ;;
    esac
    [ -n "$iptv_port" ] || die "Порт не выбран"
    info "IPTV: $iptv_port"
}

# ---- VLAN device ----
# Если parent - реальный netdev (DSA-порт, ethN, или уже VLAN-интерфейс),
# 8021q заведётся нормально. Если parent - не netdev (swconfig-коммутатор),
# честно говорим что не можем, пусть юзер настроит руками.

ensure_vlan_dev() {
    n="$1"
    case "$n" in *.*) ;; *) return 0 ;; esac
    parent="${n%.*}"
    vid="${n#*.}"
    case "$vid" in *[!0-9]*) warn "vid '$vid' не числовой, пропускаю $n"; return 0 ;; esac

    # Уже есть?
    i=0
    while ucq get "network.@device[$i]" >/dev/null 2>&1; do
        nm=$(ucq get "network.@device[$i].name" 2>/dev/null | tr -d "\"'")
        [ "$nm" = "$n" ] && return 0
        i=$((i + 1))
    done

    if [ ! -d "/sys/class/net/$parent" ]; then
        warn "родитель '$parent' не netdev (swconfig?). VLAN $n не создаю."
        warn "Создай его вручную (switch_vlan) или укажи в настройках готовый"
        warn "VLAN-интерфейс, например eth0.20 если он уже есть."
        return 1
    fi

    s=$(uc add network device) || die "add device"
    uc set "$s.name=$n" || die "set name"
    uc set "$s.type=8021q" || die "set type"
    uc set "$s.ifname=$parent" || die "set ifname"
    uc set "$s.vid=$vid" || die "set vid"
    info "VLAN $n (parent=$parent vid=$vid)"
    return 0
}

# ---- PPPoE ----

ask_pppoe() {
    [ "$use_pppoe" -eq 1 ] || return 0
    printf '\nPPPoE\n'
    pppoe_user=$(ask "Логин")
    [ -n "$pppoe_user" ] || die "логин пустой"

    printf 'Пароль: '
    read -r -s pppoe_pass || pppoe_pass=""
    printf '\n'
    printf 'Ещё раз: '
    read -r -s p2 || p2=""
    printf '\n'
    [ "$pppoe_pass" = "$p2" ] || die "пароли разные"
}

# ---- merge network ----

merge_net() {
    ucq get network.wan >/dev/null 2>&1 || die "нет network.wan"
    ucq get network.lan >/dev/null 2>&1 || die "нет network.lan"

    # br-lan
    if d=$(find_sec network device br-lan); then :; else
        d="network.br_lan"
        uc set "$d=device" || return 1
        uc set "$d.name=br-lan" || return 1
    fi
    uc set "$d.type=bridge" || return 1
    uc set "$d.igmp_snooping=1" || return 1
    ex=$(ulist "$d.ports")
    n=""
    for p in $ex; do
        case " $lan_ports " in *" $p "*) ;; *) n="$n $p" ;; esac
    done
    for p in $lan_ports; do [ "$p" = "$iptv_port" ] || n="$n $p"; done
    set_list "$d" ports "$n" || return 1

    # br-iptv
    if d2=$(find_sec network device br-iptv); then :; else
        d2="network.br_iptv"
        uc set "$d2=device" || return 1
        uc set "$d2.name=br-iptv" || return 1
    fi
    uc set "$d2.type=bridge" || return 1
    uc set "$d2.igmp_snooping=1" || return 1
    uc set "$d2.igmpversion=2" || return 1
    ex=$(ulist "$d2.ports")
    n=""
    for p in $ex; do
        case " $lan_ports " in *" $p "*) ;; *) n="$n $p" ;; esac
    done
    n="$n $iptv_port"
    set_list "$d2" ports "$n" || return 1

    # iptv_lan
    if ! ucq get network.iptv_lan >/dev/null 2>&1; then
        uc set network.iptv_lan=interface || return 1
        uc set network.iptv_lan.proto=static || return 1
        uc set "network.iptv_lan.ipaddr=$ip_lan" || return 1
        uc set "network.iptv_lan.netmask=$mask_lan" || return 1
        uc set network.iptv_lan.delegate=0 || return 1
    fi
    uc set network.iptv_lan.device=br-iptv || return 1

    # wan device override
    if [ -n "$wan_dev" ]; then
        ensure_vlan_dev "$wan_dev" || return 1
        uc set "network.wan.device=$wan_dev" || return 1
    fi

    # iptv device
    if [ -n "$iptv_dev" ]; then
        ensure_vlan_dev "$iptv_dev" || return 1
        idev="$iptv_dev"
    else
        ex=$(ucq get network.iptv.device 2>/dev/null | tr -d "\"'")
        if [ -n "$ex" ]; then
            idev="$ex"
        else
            w=$(ucq get network.wan.device 2>/dev/null | tr -d "\"'")
            [ -n "$w" ] || w="wan"
            idev="$w"
        fi
    fi

    if ! ucq get network.iptv >/dev/null 2>&1; then
        uc set network.iptv=interface || return 1
        uc set "network.iptv.device=$idev" || return 1
        uc set network.iptv.proto=static || return 1
        uc add_list "network.iptv.ipaddr=$ip_up" || return 1
        uc set network.iptv.defaultroute=0 || return 1
        uc set network.iptv.delegate=0 || return 1
    else
        uc set "network.iptv.device=$idev" || return 1
        cur=$(ulist network.iptv.ipaddr)
        [ -n "$cur" ] || uc add_list "network.iptv.ipaddr=$ip_up" || return 1
    fi

    # pppoe
    if [ "$use_pppoe" -eq 1 ]; then
        uc set network.wan.proto=pppoe || return 1
        uc set "network.wan.username=$pppoe_user" || return 1
        uc set "network.wan.password=$pppoe_pass" || return 1
        [ -n "$(ucq get network.wan.mtu 2>/dev/null || true)" ] || \
            uc set network.wan.mtu=1492 || return 1
        [ -n "$(ucq get network.wan.keepalive 2>/dev/null || true)" ] || \
            uc set "network.wan.keepalive=5 10" || return 1
    fi
    return 0
}

# ---- merge firewall ----

merge_fw() {
    zi=$(ensure_zone iptv_zone iptv) || return 1
    uc set "$zi.input=REJECT" || return 1
    uc set "$zi.output=ACCEPT" || return 1
    uc set "$zi.forward=REJECT" || return 1
    add_uniq "$zi" network iptv || return 1

    zl=$(ensure_zone lan_zone lan) || return 1
    add_uniq "$zl" network iptv_lan || return 1

    rig=$(ensure_rule iptv_igmp 'Allow-IPTV-IGMP') || return 1
    uc set "$rig.src=iptv" || return 1
    uc set "$rig.proto=igmp" || return 1
    uc set "$rig.target=ACCEPT" || return 1
    uc set "$rig.family=ipv4" || return 1

    rule_mcast=$(ensure_rule iptv_mcast 'Allow-IPTV-Multicast-UDP') || return 1
    uc set "$rule_mcast.src=iptv" || return 1
    uc set "$rule_mcast.proto=udp" || return 1
    # dest - зона, не сеть. iptv_lan сидит в зоне lan.
    uc set "$rule_mcast.dest=lan" || return 1
    uc set "$rule_mcast.dest_ip=224.0.0.0/4" || return 1
    uc set "$rule_mcast.target=ACCEPT" || return 1
    return 0
}

# ---- merge dhcp ----

merge_dhcp() {
    if ! ucq get dhcp.iptv_lan >/dev/null 2>&1; then
        uc set dhcp.iptv_lan=dhcp || return 1
    fi
    uc set dhcp.iptv_lan.interface=iptv_lan || return 1
    [ -n "$(ucq get dhcp.iptv_lan.start 2>/dev/null || true)" ] || \
        uc set dhcp.iptv_lan.start=100 || return 1
    [ -n "$(ucq get dhcp.iptv_lan.limit 2>/dev/null || true)" ] || \
        uc set dhcp.iptv_lan.limit=150 || return 1
    [ -n "$(ucq get dhcp.iptv_lan.leasetime 2>/dev/null || true)" ] || \
        uc set dhcp.iptv_lan.leasetime=12h || return 1
    return 0
}

# ---- merge igmpproxy ----

find_phy() {
    i=0
    while ucq get "igmpproxy.@phyint[$i]" >/dev/null 2>&1; do
        d=$(ucq get "igmpproxy.@phyint[$i].direction" 2>/dev/null || true)
        n=$(ucq get "igmpproxy.@phyint[$i].network" 2>/dev/null || true)
        if [ "$d" = "$1" ] && [ "$n" = "$2" ]; then
            printf 'igmpproxy.@phyint[%s]' "$i"
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

merge_igmp() {
    if ! ucq get igmpproxy.@igmpproxy[0] >/dev/null 2>&1; then
        uc add igmpproxy igmpproxy >/dev/null || return 1
    fi
    uc set igmpproxy.@igmpproxy[0].quickleave=1 || return 1

    if phy_up=$(find_phy upstream iptv); then :; else
        phy_up=$(uc add igmpproxy phyint) || return 1
        uc set "$phy_up.network=iptv" || return 1
        uc set "$phy_up.direction=upstream" || return 1
    fi
    uc set "$phy_up.zone=iptv" || return 1

    if dn=$(find_phy downstream iptv_lan); then :; else
        dn=$(uc add igmpproxy phyint) || return 1
        uc set "$dn.network=iptv_lan" || return 1
        uc set "$dn.direction=downstream" || return 1
    fi
    uc set "$dn.zone=lan" || return 1

    if ! find_phy disabled loopback >/dev/null 2>&1; then
        lo=$(uc add igmpproxy phyint) || return 1
        uc set "$lo.network=loopback" || return 1
        uc set "$lo.direction=disabled" || return 1
    fi

    cur=$(ulist "$phy_up.altnet")
    set_list "$phy_up" altnet "$cur $altnet_list" || return 1
    return 0
}

merge_all() {
    merge_net  || die "merge network"
    merge_fw   || die "merge firewall"
    merge_dhcp || die "merge dhcp"
    merge_igmp || die "merge igmpproxy"
}

# ---- validate ----

validate() {
    for f in $files; do
        [ -s "$workdir/$f" ] && { uc show "$f" >/dev/null 2>&1 || die "uci не читает $f"; }
    done

    ucq get network.wan >/dev/null 2>&1 || die "нет wan"
    ucq get network.iptv >/dev/null 2>&1 || die "нет iptv"
    ucq get network.iptv_lan >/dev/null 2>&1 || die "нет iptv_lan"

    check_pppoe_written

    zs=$(uc show firewall 2>/dev/null | awk -F"'" '/@zone\[[0-9]+\]\.name=/ {print $2}')
    for z in iptv lan; do
        case " $zs " in *" $z "*) ;; *) die "нет зоны '$z' в firewall" ;; esac
    done

    [ -n "$rule_mcast" ] || die "rule_mcast не создан"
    [ "$(ucq get "$rule_mcast.dest" 2>/dev/null)" = "lan" ] || die "mcast dest != lan"
    [ "$(ucq get "$rule_mcast.src" 2>/dev/null)" = "iptv" ] || die "mcast src != iptv"

    nets=$(uc show igmpproxy 2>/dev/null | awk -F"'" '/\.network=/ {print $2}')
    for n in $nets; do
        ucq get "network.$n" >/dev/null 2>&1 || die "igmpproxy -> network.$n, а такого нет"
    done

    al=$(ulist "$phy_up.altnet")
    seen=""
    for ip in $al; do
        case " $seen " in *" $ip "*) die "дубль altnet: $ip" ;; esac
        seen="$seen $ip"
    done
    return 0
}

# ---- health ----

mgmt_alive() {
    for d in br-lan br-iptv; do
        ip -4 addr show dev "$d" 2>/dev/null | grep -q 'inet ' && return 0
    done
    # fallback: любой не-wan интерфейс с IP
    for d in /sys/class/net/*; do
        n=${d##*/}
        case "$n" in lo|wan|wan.*|pppoe-*) continue ;; esac
        ip -4 addr show dev "$n" 2>/dev/null | grep -q 'inet ' && return 0
    done
    return 1
}

fw_has_mcast() {
    if command -v nft >/dev/null 2>&1; then
        nft list ruleset 2>/dev/null | grep -q '224.0.0.0/4'
    elif command -v iptables-save >/dev/null 2>&1; then
        iptables-save 2>/dev/null | grep -q '224.0.0.0/4'
    else
        return 1
    fi
}

health() {
    bad=0
    n=0; up=0
    while [ "$n" -lt 30 ]; do
        wan_up && { up=1; break; }
        sleep 2; n=$((n + 1))
    done
    [ "$use_pppoe" -eq 1 ] && [ "$up" -eq 0 ] && { warn "wan не поднялся за 60с"; bad=1; }

    mgmt_alive || { warn "нет IPv4 на LAN-интерфейсах"; bad=1; }
    running dnsmasq || { warn "dnsmasq мёртв"; bad=1; }
    running igmpproxy || { warn "igmpproxy мёртв"; bad=1; }
    fw_has_mcast || { warn "нет multicast-правила в nft/iptables"; bad=1; }
    return "$bad"
}

# ---- apply ----

apply_all() {
    arm_wd
    write_all || { do_restore; die "не записалось"; }
    /etc/init.d/network reload || { do_restore; die "network reload"; }
    sleep 2
    /etc/init.d/firewall reload || { do_restore; die "firewall reload"; }
    /etc/init.d/dnsmasq restart || { do_restore; die "dnsmasq"; }
    [ -x /etc/init.d/igmpproxy ] || { do_restore; die "нет igmpproxy init"; }
    /etc/init.d/igmpproxy restart || { do_restore; die "igmpproxy restart"; }

    if ! health; then
        do_restore
        die "healthcheck провален"
    fi
    ok_wd
    info "Готово. Watchdog снят."
}

do_install() {
    dry="$1"

    if [ ! -x /etc/init.d/igmpproxy ]; then
        printf 'igmpproxy не установлен. Ставим? (y/N): '
        read -r a
        case "$a" in
            y|Y) opkg update && opkg install igmpproxy || die "opkg install igmpproxy" ;;
            *) die "без igmpproxy никак" ;;
        esac
    fi

    info "Модель: $model"
    make_snap
    prep_work

    lan_ports=$(lan_port_list)
    check_lan_dev
    pick_iptv_port
    ask_pppoe

    merge_all
    validate

    if [ "$dry" -eq 1 ]; then
        info "dry-run: всё проверилось, не записываю."
        info "IPTV-порт будет: $iptv_port"
        rm -rf "$snap"
        return 0
    fi

    apply_all
}

# ---- capture ----

need_tcpdump() {
    if ! command -v tcpdump >/dev/null 2>&1; then
        printf 'tcpdump не установлен. Ставим? (y/N): '
        read -r a
        case "$a" in
            y|Y) opkg update && opkg install tcpdump || die "opkg tcpdump" ;;
            *) die "без tcpdump никак" ;;
        esac
    fi
}

up_iface() {
    i=$(uci -q get network.iptv.device 2>/dev/null || true)
    [ -n "$i" ] || i=$(uci -q get network.wan.device 2>/dev/null || true)
    [ -n "$i" ] || i="wan"
    if command -v ubus >/dev/null 2>&1 && command -v jsonfilter >/dev/null 2>&1; then
        r=$(ubus call network.interface.iptv status 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null || true)
        [ -n "$r" ] || r=$(ubus call network.interface.iptv status 2>/dev/null | jsonfilter -e '@.device' 2>/dev/null || true)
        [ -n "$r" ] && i="$r"
    fi
    printf '%s' "$i"
}

sniff_ips() {
    awk '/ > / {
        s = $3
        sub(/\.[0-9]+$/, "", s)
        if (s ~ /^([0-9]{1,3}\.){3}[0-9]{1,3}$/ && !(s in seen)) {
            seen[s] = 1
            print s
            fflush()
        }
    }'
}

cap_manual() {
    need_tcpdump
    i=$(up_iface)
    [ -n "$i" ] || die "не нашёл upstream iface"
    printf '\nСлушаю %s. Только IP multicast. Ctrl-C - выход.\n' "$i" >&2
    tcpdump -i "$i" -n -l -tt 'udp and multicast' 2>/dev/null | sniff_ips
}

cap_auto() {
    need_tcpdump
    i=$(up_iface)
    [ -n "$i" ] || die "не нашёл upstream iface"

    printf '\nЗахват %d сек на %s. Запусти канал на приставке.\n' "$cap_time" "$i"
    raw=$(mktemp "$TMPDIR/cap.XXXXXX") || die "mktemp"
    tcpdump -i "$i" -n -l -tt 'udp and multicast' > "$raw" 2>/dev/null &
    tpid=$!
    sleep "$cap_time"
    kill "$tpid" 2>/dev/null || true
    wait "$tpid" 2>/dev/null || true

    ips=$(sniff_ips < "$raw")
    rm -f "$raw"
    [ -n "$ips" ] || die "IP не найдены. Запусти канал и повтори."

    info "Нашёл:"
    for ip in $ips; do info "  $ip"; done

    make_snap
    prep_work
    if ! phy_up=$(find_phy upstream iptv); then
        die "в igmpproxy нет upstream phyint для iptv. Сначала установи."
    fi
    for ip in $ips; do
        add_uniq "$phy_up" altnet "$ip" || die "add $ip failed"
    done
    uc show igmpproxy >/dev/null 2>&1 || die "uci не читает igmpproxy"

    arm_wd
    write_cfg igmpproxy || { do_restore; die "write igmpproxy"; }
    /etc/init.d/igmpproxy restart || { do_restore; die "restart igmpproxy"; }
    sleep 2
    running igmpproxy || { do_restore; die "igmpproxy не поднялся"; }
    ok_wd
    info "Добавлено в igmpproxy."
}

# ---- status ----

show_status() {
    printf '\n--- Статус ---\n'
    printf 'Модель:         %s\n' "$model"
    printf 'Откат через:    %d сек\n' "$rb_timeout"
    printf 'Захват:         %d сек\n' "$cap_time"
    printf 'IPTV на 1 LAN:  %s\n' "$([ "$single_lan" -eq 1 ] && echo да || echo нет)"
    printf 'PPPoE:          %s\n' "$([ "$use_pppoe" -eq 1 ] && echo да || echo нет)"
    printf 'wan override:   %s\n' "${wan_dev:-<текущий>}"
    printf 'iptv override:  %s\n' "${iptv_dev:-<device wan>}"

    if [ -x /etc/init.d/igmpproxy ]; then
        running igmpproxy && printf 'igmpproxy:      up\n' || printf 'igmpproxy:      DOWN\n'
    else
        printf 'igmpproxy:      не установлен\n'
    fi
    command -v ifstatus >/dev/null 2>&1 && \
        { wan_up && printf 'wan:            UP\n' || printf 'wan:            DOWN\n'; }
    for d in br-lan br-iptv; do
        if ip -4 addr show dev "$d" 2>/dev/null | grep -q 'inet '; then
            printf '%s:       UP\n' "$d"
        else
            printf '%s:       DOWN\n' "$d"
        fi
    done
    fw_has_mcast && printf 'mcast:          OK\n' || printf 'mcast:          НЕТ\n'
}

# ---- settings ----

edit_altnets() {
    printf '\nТекущий altnet (%d шт):\n' "$(printf '%s' "$altnet_list" | wc -w)"
    for ip in $altnet_list; do printf '  %s\n' "$ip"; done
    printf '\nНовый список через пробел. Enter = не менять. "none" = очистить.\n> '
    IFS= read -r n || n=""
    case "$n" in
        '') return 0 ;;
        none|NONE) altnet_list=""; info "очищено"; return 0 ;;
        *[!0-9./\ ]*) warn "мусор в списке"; return 0 ;;
    esac
    altnet_list=$(printf '%s' "$n" | tr -s ' ' | sed 's/^ //; s/ $//')
    info "обновлено: $(printf '%s' "$altnet_list" | wc -w) шт"
}

menu_cfg() {
    while :; do
        printf '\n--- Настройки ---\n'
        printf '  1) Откат через       [%d сек]\n' "$rb_timeout"
        printf '  2) Захват            [%d сек]\n' "$cap_time"
        printf '  3) IPTV на 1 LAN     [%s]\n' "$([ "$single_lan" -eq 1 ] && echo да || echo нет)"
        printf '  4) PPPoE             [%s]\n' "$([ "$use_pppoe" -eq 1 ] && echo да || echo нет)"
        printf '  5) WAN device        [%s]\n' "${wan_dev:-<не менять>}"
        printf '  6) IPTV device       [%s]\n' "${iptv_dev:-<device wan>}"
        printf '  7) IP iptv_lan       [%s]\n' "$ip_lan"
        printf '  8) Маска iptv_lan    [%s]\n' "$mask_lan"
        printf '  9) IP iptv           [%s]\n' "$ip_up"
        printf ' 10) Altnet            [%d шт]\n' "$(printf '%s' "$altnet_list" | wc -w)"
        printf '  0) Назад\n> '
        IFS= read -r c || c=""
        case "$c" in
            1) v=$(ask "сек" "$rb_timeout")
               case "$v" in ''|*[!0-9]*) warn "?";; *) rb_timeout="$v";; esac ;;
            2) v=$(ask "сек" "$cap_time")
               case "$v" in ''|*[!0-9]*) warn "?";; *) cap_time="$v";; esac ;;
            3) [ "$single_lan" -eq 1 ] && single_lan=0 || single_lan=1 ;;
            4) [ "$use_pppoe" -eq 1 ] && use_pppoe=0 || use_pppoe=1 ;;
            5) wan_dev=$(ask "wan device (пусто=не менять)" "$wan_dev") ;;
            6) iptv_dev=$(ask "iptv device (пусто=wan)" "$iptv_dev") ;;
            7) v=$(ask "IP" "$ip_lan")
               case "$v" in [0-9]*.[0-9]*.[0-9]*.[0-9]*) ip_lan="$v";; *) warn "?";; esac ;;
            8) v=$(ask "маска" "$mask_lan")
               case "$v" in [0-9]*.[0-9]*.[0-9]*.[0-9]*) mask_lan="$v";; *) warn "?";; esac ;;
            9) v=$(ask "CIDR" "$ip_up")
               case "$v" in [0-9]*.[0-9]*.[0-9]*.[0-9]*/*) ip_up="$v";; *) warn "?";; esac ;;
            10) edit_altnets ;;
            0|'') return 0 ;;
        esac
    done
}

# ---- menu ----

menu() {
    while :; do
        clear 2>/dev/null
        printf '\n== IPTV Manager %s ==\n' "$VER"
        printf 'Модель: %s\n\n' "$model"
        printf '  1) Установить (снимок + откат)\n'
        printf '  2) Dry-run\n'
        printf '  3) Захват IP (только показать)\n'
        printf '  4) Захват IP (сразу в igmpproxy)\n'
        printf '  5) Статус\n'
        printf '  6) Настройки\n'
        printf '  0) Выход\n> '
        IFS= read -r c || c=""
        case "$c" in
            1) ( do_install 0 ); r=$?
               [ $r -eq 0 ] && info "ОК" || warn "прервано ($r)"; pause ;;
            2) ( do_install 1 ); r=$?
               [ $r -eq 0 ] && info "ОК" || warn "провал ($r)"; pause ;;
            3) ( cap_manual ) ;;
            4) ( cap_auto ); r=$?
               [ $r -eq 0 ] || warn "прервано ($r)"; pause ;;
            5) show_status; pause ;;
            6) menu_cfg ;;
            0|q|Q) return 0 ;;
        esac
    done
}

main() {
    [ "$(id -u)" -eq 0 ] || die "нужен root"
    command -v uci >/dev/null 2>&1 || die "нет uci"
    mkdir -p "$TMPDIR" || die "mkdir $TMPDIR"
    model=$(get_model)
    menu
}

main
exit 0