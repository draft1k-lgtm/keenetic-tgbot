#!/bin/sh
# Universal Telegram Bot Installer for Keenetic / Netcraze routers (Entware / OPKG)
# Works on any architecture (aarch64, mipsel, mips), any policies, with or without HydraRoute.
set -eu

export PATH="/opt/bin:/opt/sbin:/sbin:/bin:/usr/sbin:/usr/bin"

echo "=================================================="
echo "  Установщик Telegram-бота для Keenetic / Netcraze"
echo "=================================================="
echo ""

if [ ! -d "/opt/etc" ]; then
  echo "Ошибка: Entware (/opt/etc) не найден. Запустите скрипт внутри Entware SSH (порт 222)."
  exit 1
fi

echo "[1/4] Проверка и установка зависимостей (curl, jq, ca-bundle)..."
NEED_PKGS=""
command -v curl >/dev/null 2>&1 || NEED_PKGS="$NEED_PKGS curl"
command -v jq >/dev/null 2>&1 || NEED_PKGS="$NEED_PKGS jq"
[ -f /opt/etc/ssl/certs/ca-certificates.crt ] || NEED_PKGS="$NEED_PKGS ca-bundle"

if [ -n "$NEED_PKGS" ]; then
  opkg update >/dev/null 2>&1 || true
  for pkg in $NEED_PKGS; do
    echo "  -> Установка $pkg..."
    opkg install "$pkg" >/dev/null 2>&1 || echo "  ! Не удалось установить $pkg (продолжаем)"
  done
fi

if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
  echo "Ошибка: для работы бота требуются curl и jq. Установите их: opkg update && opkg install curl jq ca-bundle"
  exit 1
fi

echo ""
echo "[2/4] Настройка доступа..."
BOT_TOKEN="${1:-}"
ALLOWED_USERS="${2:-}"
BG_INTERVAL="${3:-}"

if [ -z "$BOT_TOKEN" ]; then
  printf "Введите токен бота (из @BotFather): "
  read -r BOT_TOKEN
fi
if [ -z "$BOT_TOKEN" ]; then
  echo "Ошибка: токен не может быть пустым."
  exit 1
fi

if [ -z "$ALLOWED_USERS" ]; then
  printf "Введите ваш Telegram ID (из @userinfobot; можно несколько через пробел): "
  read -r ALLOWED_USERS
fi
if [ -z "$ALLOWED_USERS" ]; then
  echo "Ошибка: Telegram ID не может быть пустым."
  exit 1
fi

if [ -z "$BG_INTERVAL" ]; then
  if [ -z "${1:-}" ]; then
    printf "Интервал фоновой проверки в секундах [по умолчанию 300 = 5 мин]: "
    read -r BG_INTERVAL
  fi
  [ -z "$BG_INTERVAL" ] && BG_INTERVAL="300"
fi

mkdir -p /opt/etc/tgbot

cat <<EOF > /opt/etc/tgbot/config.env
BOT_TOKEN="${BOT_TOKEN}"
ALLOWED_USERS="${ALLOWED_USERS}"
BG_INTERVAL="${BG_INTERVAL}"
EOF
chmod 600 /opt/etc/tgbot/config.env

echo ""
echo "[3/4] Установка скрипта бота (/opt/etc/tgbot/bot.sh)..."

cat <<'BOTEOF' > /opt/etc/tgbot/bot.sh
#!/bin/sh
export PATH="/opt/bin:/opt/sbin:/sbin:/bin:/usr/sbin:/usr/bin"
. /opt/etc/tgbot/config.env

API="https://api.telegram.org/bot${BOT_TOKEN}"
OFFSET_FILE="/tmp/tgbot_offset"
KNOWN_MACS="/tmp/tgbot_known_macs"
VPN_STATE_FILE="/tmp/tgbot_vpn_states"
AWAIT_FILE="/tmp/tgbot_await"
REBOOT_FLAG="/tmp/tgbot_reboot_confirm"
ACTIVE_IF_FILE="/tmp/tgbot_api_if"
BG_INTERVAL="${BG_INTERVAL:-300}"

has_hydra() {
  [ -x /opt/bin/hrneo ] || [ -f /opt/etc/HydraRoute/domain.conf ]
}

has_wdtt() {
  [ -x /opt/bin/wdtt-server ] || [ -f /opt/etc/wdtt/passwords.json ]
}

detect_wdtt_bin_name() {
  ARCH_INFO=""
  command -v opkg >/dev/null 2>&1 && ARCH_INFO="$(opkg print-architecture 2>/dev/null | awk '{print $2}' | tr '\n' ' ')"
  ARCH_INFO="$ARCH_INFO $(uname -m 2>/dev/null)"
  case "$ARCH_INFO" in
    *mipsel*|*mipsle*) printf '%s' "wdtt-server-entware-mipsel-softfloat" ;;
    *mips*) printf '%s' "wdtt-server-entware-mips-softfloat" ;;
    *aarch64*|*arm64*) printf '%s' "wdtt-server-entware-arm64" ;;
    *armv7*|*armv7l*) printf '%s' "wdtt-server-entware-armv7" ;;
    *armv5*) printf '%s' "wdtt-server-entware-armv5" ;;
    *x64*|*x86_64*|*amd64*) printf '%s' "wdtt-server-entware-x64" ;;
    *x86*|*i386*|*i486*|*i586*|*i686*) printf '%s' "wdtt-server-entware-x86" ;;
    *) printf '' ;;
  esac
}

gh_curl() {
  RES=$(curl -4 -s --max-time 12 -H "User-Agent: wdtt-updater" "$@" 2>/dev/null || true)
  if [ -z "$RES" ]; then
    RES=$(tg_curl -4 --max-time 12 -H "User-Agent: wdtt-updater" "$@" 2>/dev/null || true)
  fi
  printf "%s" "$RES"
}

get_isp_if() {
  ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

list_vpn_devs() {
  ip -o -4 addr show 2>/dev/null | awk '$2 ~ /^(ppp|nwg|tun|wg|ovpn)/ {print $2}' | sort -u
}

# Automatically pick working transport for api.telegram.org (direct first, then active VPN interfaces)
pick_tg_if() {
  CACHED=$(cat "$ACTIVE_IF_FILE" 2>/dev/null || true)
  if [ "$CACHED" = "DIRECT" ]; then
    if curl -s --max-time 4 "${API}/getMe" 2>/dev/null | grep -q '"ok":true'; then
      echo ""
      return
    fi
  elif [ -n "$CACHED" ]; then
    if curl -s --interface "$CACHED" --max-time 4 "${API}/getMe" 2>/dev/null | grep -q '"ok":true'; then
      echo "$CACHED"
      return
    fi
  fi

  if curl -s --max-time 5 "${API}/getMe" 2>/dev/null | grep -q '"ok":true'; then
    echo "DIRECT" > "$ACTIVE_IF_FILE"
    echo ""
    return
  fi

  for dev in $(list_vpn_devs); do
    if curl -s --interface "$dev" --max-time 5 "${API}/getMe" 2>/dev/null | grep -q '"ok":true'; then
      echo "$dev" > "$ACTIVE_IF_FILE"
      echo "$dev"
      return
    fi
  done
  echo ""
}

tg_curl() {
  IFACE=$(cat "$ACTIVE_IF_FILE" 2>/dev/null || true)
  if [ -n "$IFACE" ] && [ "$IFACE" != "DIRECT" ]; then
    curl -s --interface "$IFACE" "$@"
  else
    curl -s "$@"
  fi
}

CANCEL_KB='{"keyboard":[["❌ Отмена"]],"resize_keyboard":true}'

main_keyboard() {
  if has_hydra && has_wdtt; then
    echo '{"keyboard":[["📊 Статус","🐉 HydraRoute"],["🌐 VPN","🔀 Политики"],["📱 WireGuard","🛡 qWDTT"],["🏠 Устройства","🚀 Скорость"],["⚡ Wake-on-LAN","📋 Журнал"],["🔄 Перезагрузка"]],"resize_keyboard":true}'
  elif has_hydra; then
    echo '{"keyboard":[["📊 Статус","🐉 HydraRoute"],["🌐 VPN","🔀 Политики"],["📱 WireGuard","🏠 Устройства"],["🚀 Скорость","⚡ Wake-on-LAN"],["📋 Журнал","🔄 Перезагрузка"]],"resize_keyboard":true}'
  elif has_wdtt; then
    echo '{"keyboard":[["📊 Статус","🌐 VPN"],["🔀 Политики","📱 WireGuard"],["🛡 qWDTT","🏠 Устройства"],["🚀 Скорость","⚡ Wake-on-LAN"],["📋 Журнал","🔄 Перезагрузка"]],"resize_keyboard":true}'
  else
    echo '{"keyboard":[["📊 Статус","🌐 VPN"],["🔀 Политики","📱 WireGuard"],["🏠 Устройства","🚀 Скорость"],["⚡ Wake-on-LAN","📋 Журнал"],["🔄 Перезагрузка"]],"resize_keyboard":true}'
  fi
}

send_msg() {
  CHAT_ID="$1"
  TEXT="$2"
  KB="${3:-$(main_keyboard)}"
  tg_curl --max-time 15 -X POST "${API}/sendMessage" \
    --data-urlencode "chat_id=${CHAT_ID}" \
    --data-urlencode "text=${TEXT}" \
    --data-urlencode "parse_mode=HTML" \
    --data-urlencode "reply_markup=${KB}" >/dev/null 2>&1
}

send_doc() {
  CHAT_ID="$1"
  FILEPATH="$2"
  CAPTION="${3:-}"
  tg_curl --max-time 20 -X POST "${API}/sendDocument" \
    -F "chat_id=${CHAT_ID}" \
    -F "document=@${FILEPATH}" \
    -F "caption=${CAPTION}" \
    -F "parse_mode=HTML" >/dev/null 2>&1
}

answer_cb() {
  CB_ID="$1"
  CB_TEXT="${2:-}"
  tg_curl --max-time 10 -X POST "${API}/answerCallbackQuery" \
    --data-urlencode "callback_query_id=${CB_ID}" \
    --data-urlencode "text=${CB_TEXT}" >/dev/null 2>&1
}

is_allowed() {
  UID_CHECK="$1"
  for u in $ALLOWED_USERS; do
    [ "$u" = "$UID_CHECK" ] && return 0
  done
  return 1
}

get_router_model() {
  ndmc -c "show version" 2>/dev/null | awk -F': ' '/description:/ {print $2; exit}'
}

get_iface_desc() {
  ndmc -c "show interface $1" 2>/dev/null | awk -F': ' '/description:/ {print $2; exit}'
}

get_policy_gw() {
  POL_NAME="$1"
  ndmc -c "show ip policy" 2>/dev/null | awk -v p="$POL_NAME" '
    $0 ~ ("name = " p ",") {f=1; next}
    f && /policy, name =/ {exit}
    f && /0\.0\.0\.0\/0/ {g=1; next}
    g && /interface:/ {print $2; exit}
  '
}

get_all_policies() {
  # Output: PolicyName|DisplayName
  ndmc -c "show running-config" 2>/dev/null | awk '
    /^ip policy / {
      if (pol != "") print pol "|" (desc != "" ? desc : pol);
      pol=$3; desc=""; next
    }
    pol != "" && /^    description / {
      sub(/^    description /, ""); gsub(/^"|"$/, ""); desc=$0; next
    }
    pol != "" && /^!/ {
      print pol "|" (desc != "" ? desc : pol); pol=""; desc=""
    }
    END { if (pol != "") print pol "|" (desc != "" ? desc : pol) }
  '
}

get_all_vpn_ifaces() {
  # Output: IfaceID|Description|State|Connected|Address
  ndmc -c "show running-config" 2>/dev/null | awk '/^interface (L2TP|PPTP|SSTP|OpenVPN|Wireguard)[0-9]+/ {print $2}' | while read -r IF; do
    INFO=$(ndmc -c "show interface ${IF}" 2>/dev/null || true)
    [ -z "$INFO" ] && continue
    # Skip WireGuard server interfaces (have listen-port and security-level private)
    if echo "$IF" | grep -q "^Wireguard" && echo "$INFO" | grep -q "security-level: private"; then
      continue
    fi
    DESC=$(echo "$INFO" | awk -F': ' '/^\s*description:/ {print $2; exit}')
    [ -z "$DESC" ] && DESC="$IF"
    STATE=$(echo "$INFO" | awk -F': ' '/^\s*state:/ {print $2; exit}')
    CONN=$(echo "$INFO" | awk -F': ' '/^\s*connected:/ {print $2; exit}')
    ADDR=$(echo "$INFO" | awk -F': ' '/^\s*address:/ {print $2; exit}')
    echo "${IF}|${DESC}|${STATE}|${CONN}|${ADDR}"
  done
}

find_wg_server() {
  ndmc -c "show running-config" 2>/dev/null | awk '/^interface Wireguard[0-9]+/ {print $2}' | while read -r IF; do
    INFO=$(ndmc -c "show interface ${IF}" 2>/dev/null || true)
    if echo "$INFO" | grep -q "security-level: private" && echo "$INFO" | grep -q "listen-port:"; then
      echo "$IF"
      break
    fi
  done
}

cmd_status() {
  MODEL="$(get_router_model)"
  SYS=$(ndmc -c "show system" 2>/dev/null)
  CPU=$(echo "$SYS" | awk '/cpuload:/ {print $2; exit}')
  UPSEC=$(echo "$SYS" | awk '/uptime:/ {print $2; exit}')
  UPH=$(( ${UPSEC:-0} / 3600 ))
  UPM=$(( (${UPSEC:-0} % 3600) / 60 ))
  RAM=$(free -m | awk '/Mem:/ {printf "%d/%d МБ (свободно %d МБ)", $3, $2, $7}')
  DISK=$(df -h /opt | awk 'NR==2 {printf "%s/%s (%s, свободно %s)", $3, $2, $5, $4}')
  printf "📊 <b>%s — Статус</b>\n\n" "${MODEL:-Роутер}"
  printf "• <b>CPU:</b> %s%%\n" "${CPU:-0}"
  printf "• <b>RAM:</b> %s\n" "$RAM"
  printf "• <b>Диск (/opt):</b> %s\n" "$DISK"
  printf "• <b>Аптайм:</b> %dч %dм\n" "$UPH" "$UPM"
  if has_hydra; then
    HRN=$(pidof hrneo >/dev/null 2>&1 && echo "✅ работает" || echo "❌ остановлен")
    HRW=$(pidof hrweb >/dev/null 2>&1 && echo "✅ работает" || echo "❌ остановлен")
    printf "• <b>HydraRoute Neo:</b> %s\n" "$HRN"
    printf "• <b>HRweb (:2000):</b> %s\n" "$HRW"
  fi
  if has_wdtt; then
    WDTT=$(pidof wdtt-server >/dev/null 2>&1 && echo "✅ работает" || echo "❌ остановлен")
    WPORT=$(grep '^WDTT_DTLS_PORT=' /opt/etc/wdtt/wdtt.env 2>/dev/null | cut -d"'" -f2 | cut -d'"' -f2)
    printf "• <b>WDTT-сервер (:%s):</b> %s\n" "${WPORT:-56000}" "$WDTT"
  fi
}

cmd_log() {
  LOGS=$(ndmc -c "show log once" 2>/dev/null | awk '
    /^[A-Z] \[/ {
      if (buf != "") print buf
      buf = $0
      next
    }
    /^[[:space:]]+/ {
      sub(/^[[:space:]]+/, " ")
      if (buf != "") buf = buf $0
      next
    }
    END { if (buf != "") print buf }
  ' | tail -n 10)
  if [ -z "$LOGS" ]; then
    printf "📋 <b>Журнал роутера</b>\n\nНе удалось получить записи журнала."
    return
  fi
  printf "📋 <b>Журнал роутера (последние 10):</b>\n\n"
  echo "$LOGS" | awk '
    {
      lvl = substr($0, 1, 1)
      icon = "•"
      if (lvl == "I") icon = "ℹ️"
      else if (lvl == "N") icon = "📌"
      else if (lvl == "W") icon = "⚠️"
      else if (lvl == "E" || lvl == "C") icon = "❌"
      line = $0
      gsub(/&/, "\\&amp;", line)
      gsub(/</, "\\&lt;", line)
      gsub(/>/, "\\&gt;", line)
      if (length(line) > 220) line = substr(line, 1, 217) "..."
      printf "%d. %s <code>%s</code>\n", NR, icon, line
    }
  '
}

send_vpn_menu() {
  CHAT_ID="$1"
  OUT="🌐 <b>Подключения (Ethernet и VPN)</b>\n\n"
  ISP_INFO=$(ndmc -c "show interface ISP" 2>/dev/null || true)
  ISP_CONN=$(echo "$ISP_INFO" | awk -F': ' '/connected:/ {print $2; exit}')
  ISP_ADDR=$(echo "$ISP_INFO" | awk -F': ' '/^\s*address:/ {print $2; exit}')
  if [ "$ISP_CONN" = "yes" ]; then
    OUT="${OUT}🟢 <b>ISP (Ethernet)</b> — ${ISP_ADDR}\n"
  else
    OUT="${OUT}⚪ ISP (Ethernet) — не подключён\n"
  fi

  VPNS="$(get_all_vpn_ifaces)"
  BTN_LINES=""
  if [ -n "$VPNS" ]; then
    echo "$VPNS" > /tmp/tgbot_vpn_tmp
    while IFS='|' read -r IF DESC STATE CONN ADDR; do
      [ -z "$IF" ] && continue
      if [ "$CONN" = "yes" ]; then
        OUT="${OUT}🟢 <b>${IF} (${DESC})</b> — ${ADDR}\n"
        BTN_LINES="${BTN_LINES}⏹ Выкл ${DESC}|vpntog:${IF}:down|⭐ Главный ${DESC}|vpnmain:${IF}\n"
      elif [ "$STATE" = "up" ]; then
        OUT="${OUT}🟡 <b>${IF} (${DESC})</b> — подключается...\n"
        BTN_LINES="${BTN_LINES}⏹ Выкл ${DESC}|vpntog:${IF}:down|⭐ Главный ${DESC}|vpnmain:${IF}\n"
      else
        OUT="${OUT}⚪ ${IF} (${DESC}) — выключен\n"
        BTN_LINES="${BTN_LINES}▶ Вкл ${DESC}|vpntog:${IF}:up|⭐ Главный ${DESC}|vpnmain:${IF}\n"
      fi
    done < /tmp/tgbot_vpn_tmp
    rm -f /tmp/tgbot_vpn_tmp
  else
    OUT="${OUT}⚪ Клиентских VPN-подключений пока нет\n"
  fi

  POLS_SUMMARY=$(get_all_policies | while IFS='|' read -r pid pdesc; do
    [ -z "$pid" ] && continue
    gw="$(get_policy_gw "$pid")"
    if [ -n "$gw" ]; then
      gdesc="$(get_iface_desc "$gw")"
      [ "$gw" = "ISP" ] && gdesc="Ethernet"
      printf "• <b>%s:</b> <code>%s</code> (%s)\n" "$pdesc" "$gw" "${gdesc:-$gw}"
    else
      printf "• <b>%s:</b> <i>нет активного</i>\n" "$pdesc"
    fi
  done)
  if [ -n "$POLS_SUMMARY" ]; then
    OUT="${OUT}\n🎯 <b>Активные шлюзы политик:</b>\n${POLS_SUMMARY}"
  fi

  KB_JSON=$(printf "%b" "$BTN_LINES" | grep -v '^$' | jq -Rn '
    {inline_keyboard: (
      [[{text: "⭐ Главный Ethernet (ISP)", callback_data: "vpnmain:ISP"}]]
      + [inputs | split("|") | [{text: .[0], callback_data: .[1]}, {text: .[2], callback_data: .[3]}]]
      + [[{text: "➕ L2TP/IPsec", callback_data: "vpn:add:L2TP"}, {text: "➕ PPTP (MPPE)", callback_data: "vpn:add:PPTP"}, {text: "➕ SSTP", callback_data: "vpn:add:SSTP"}]]
    )}
  ' 2>/dev/null || echo '{"inline_keyboard":[[{"text":"⭐ Главный Ethernet (ISP)","callback_data":"vpnmain:ISP"}],[{"text":"➕ L2TP/IPsec","callback_data":"vpn:add:L2TP"},{"text":"➕ PPTP (MPPE)","callback_data":"vpn:add:PPTP"},{"text":"➕ SSTP","callback_data":"vpn:add:SSTP"}]]}')
  send_msg "$CHAT_ID" "$(printf "%b" "$OUT")" "$KB_JSON"
}

make_vpn_primary() {
  TARGET="$1"
  POL="${2:-DEFAULT}"
  ndmc -c "interface ${TARGET} up" >/dev/null 2>&1
  if [ "$POL" = "DEFAULT" ]; then
    ISP_G=$(ndmc -c "show interface ISP" 2>/dev/null | awk -F': ' '/^[[:space:]]*priority:/ {print $2; exit}')
    [ -z "$ISP_G" ] && ISP_G=49325
    if [ "$TARGET" = "ISP" ]; then
      MAX_G=$(ndmc -c "show running-config" 2>/dev/null | awk '/^[[:space:]]*ip global [0-9]+/ {if ($3+0 > m) m=$3+0} END {print (m > 0 ? m : 49325)}')
      if [ "$ISP_G" -le "$MAX_G" ]; then
        NEW_ISP=$((MAX_G + 100))
        [ "$NEW_ISP" -gt 65000 ] && NEW_ISP=65000
        ndmc -c "interface ISP ip global ${NEW_ISP}" >/dev/null 2>&1
      fi
    else
      SECOND_G=$((ISP_G - 10))
      LOWER_G=$((ISP_G - 500))
      [ "$SECOND_G" -lt 1000 ] && SECOND_G=1000
      [ "$LOWER_G" -lt 500 ] && LOWER_G=500
      for IF in $(ndmc -c "show running-config" 2>/dev/null | awk '/^interface (L2TP|PPTP|SSTP|OpenVPN|Wireguard)[0-9]+$/ {print $2}'); do
        [ "$IF" = "$TARGET" ] && continue
        PRIO=$(ndmc -c "show interface ${IF}" 2>/dev/null | awk -F': ' '/^[[:space:]]*priority:/ {print $2; exit}')
        if [ "${PRIO:-0}" -ge "$SECOND_G" ]; then
          ndmc -c "interface ${IF} ip global ${LOWER_G}" >/dev/null 2>&1 || true
        fi
      done
      ndmc -c "interface ${TARGET} ip global ${SECOND_G}" >/dev/null 2>&1
    fi
  else
    ndmc -c "ip policy ${POL} permit global ${TARGET} order 0" >/dev/null 2>&1
  fi
  ndmc -c "system configuration save" >/dev/null 2>&1
}

send_vpn_policy_picker() {
  CHAT_ID="$1"
  TARGET="$2"
  TDESC="$(get_iface_desc "$TARGET")"
  [ "$TARGET" = "ISP" ] && TDESC="Ethernet"
  BTNS=$(get_all_policies | while IFS='|' read -r pid pdesc; do
    [ -z "$pid" ] && continue
    gw="$(get_policy_gw "$pid")"
    gdesc=""
    [ -n "$gw" ] && gdesc="$(get_iface_desc "$gw")"
    [ "$gw" = "ISP" ] && gdesc="Ethernet"
    if [ -n "$gw" ]; then
      printf "🎯 %s (сейчас: %s)|vpnpol:%s:%s\n" "$pdesc" "${gdesc:-$gw}" "$TARGET" "$pid"
    else
      printf "🎯 %s|vpnpol:%s:%s\n" "$pdesc" "$TARGET" "$pid"
    fi
  done)
  if [ "$TARGET" = "ISP" ]; then
    DEF_BTN="🏠 Политика по умолчанию (1-м)"
  else
    DEF_BTN="🏠 По умолчанию (2-м после Ethernet)"
  fi
  BTNS="${BTNS}
${DEF_BTN}|vpnpol:${TARGET}:DEFAULT
⬅️ Назад к VPN|vpn:back"
  KB_JSON=$(printf "%s\n" "$BTNS" | grep -v '^$' | jq -Rn '{inline_keyboard: [inputs | split("|") | [{text: .[0], callback_data: .[1]}]]}' 2>/dev/null || echo '{"inline_keyboard":[]}')
  send_msg "$CHAT_ID" "⭐ Приоритет для <b>${TARGET} (${TDESC:-$TARGET})</b>.\n\nВыберите, для какой <b>политики доступа</b>:" "$KB_JSON"
}

send_policies_devices_menu() {
  CHAT_ID="$1"
  KB_JSON=$(ndmc -c "show ip hotspot" 2>/dev/null | awk '
    /^\s*mac:/ {mac=$2; ip=""; name=""; host=""; pol=""}
    /^\s*ip:/ {ip=$2}
    /^\s*hostname:/ {if ($2 != "") host=$2}
    /^\s*name:/ {sub(/^\s*name:\s*/, ""); if ($0 != "Home" && name == "") name=$0}
    /^\s*policy:/ {pol=$2}
    /^\s*link:/ {
      if (mac != "" && ip != "") {
        lbl=(name != "" ? name : (host != "" ? host : mac));
        sub(/ - Home network.*/, "", lbl);
        tag=(pol != "" ? "🛡 " pol : "🏠 По умолчанию");
        print lbl " [" tag "]|poldev:" mac
      }
      mac=""; host=""; pol=""
    }
  ' | head -n 15 | jq -Rn '
    {inline_keyboard: [
      inputs | split("|") | [{text: .[0], callback_data: .[1]}]
    ]}
  ' 2>/dev/null || echo '{"inline_keyboard":[]}')
  send_msg "$CHAT_ID" "🔀 <b>Политики устройств</b>\nВыберите устройство, чтобы назначить ему политику доступа:" "$KB_JSON"
}

send_policy_picker() {
  CHAT_ID="$1"
  MAC="$2"
  POLS="$(get_all_policies)"
  LINES="🏠 По умолчанию (без политики)|polset:${MAC}:DEFAULT\n"
  echo "$POLS" > /tmp/tgbot_pol_tmp
  while IFS='|' read -r PNAME PDESC; do
    [ -z "$PNAME" ] && continue
    LINES="${LINES}🛡 ${PDESC} (${PNAME})|polset:${MAC}:${PNAME}\n"
  done < /tmp/tgbot_pol_tmp
  rm -f /tmp/tgbot_pol_tmp
  KB_JSON=$(printf "%b" "$LINES" | grep -v '^$' | jq -Rn '
    {inline_keyboard: [
      inputs | split("|") | [{text: .[0], callback_data: .[1]}]
    ]}
  ' 2>/dev/null || echo '{"inline_keyboard":[]}')
  send_msg "$CHAT_ID" "Выберите политику для устройства <code>${MAC}</code>:" "$KB_JSON"
}

send_hydra_menu() {
  CHAT_ID="$1"
  if ! has_hydra; then
    send_msg "$CHAT_ID" "ℹ️ HydraRoute Neo не установлен на этом роутере."
    return
  fi
  HRN=$(pidof hrneo >/dev/null 2>&1 && echo "✅ работает" || echo "❌ остановлен")
  CUSTOM=$(grep -v '^#' /opt/etc/HydraRoute/domain.conf 2>/dev/null | grep -v 'geosite:' | grep -v '^$' | head -n 15 | tr '\n' ', ' | sed 's/, $//')
  LAN_IP=$(ip -o -4 addr show dev br0 2>/dev/null | awk '{print $4}' | cut -d'/' -f1)
  TXT="🐉 <b>HydraRoute Neo</b>\n\n• Статус: <b>${HRN}</b>\n• Панель HRweb: <code>http://${LAN_IP:-192.168.1.1}:2000</code>"
  [ -n "$CUSTOM" ] && TXT="${TXT}\n• Ручные правила: <code>${CUSTOM}</code>"
  KB='{"inline_keyboard":[[{"text":"🔍 Проверить сайт","callback_data":"hr:check"},{"text":"➕ Добавить сайт","callback_data":"hr:add"}],[{"text":"🗑 Удалить сайт","callback_data":"hr:del"},{"text":"🔄 Перезапустить","callback_data":"hr:reload"}]]}'
  send_msg "$CHAT_ID" "$(printf "%b" "$TXT")" "$KB"
}

send_wg_menu() {
  CHAT_ID="$1"
  WG_IF="$(find_wg_server)"
  if [ -z "$WG_IF" ]; then
    send_msg "$CHAT_ID" "📱 <b>WireGuard-сервер</b>\n\nНа роутере не найден настроенный WireGuard-сервер (интерфейс с <code>security-level private</code> и <code>listen-port</code>)."
    return
  fi
  INFO=$(ndmc -c "show interface ${WG_IF}" 2>/dev/null || true)
  STATE=$(echo "$INFO" | awk -F': ' '/^\s*state:/ {print $2; exit}')
  PORT=$(echo "$INFO" | awk -F': ' '/listen-port:/ {print $2; exit}')
  OUT="📱 <b>WireGuard-сервер ${WG_IF} (порт ${PORT})</b>\nСтатус: <b>${STATE:-unknown}</b>\n\n"
  echo "$INFO" | awk '
    /rxbytes:/ {rx=$2}
    /txbytes:/ {tx=$2}
    /last-handshake:/ {hs=$2}
    /remote-endpoint-address:/ {
      i++;
      if (hs+0 < 300) st="🟢 онлайн (" hs "с назад)";
      else if (hs+0 < 86400) st="🟡 был " int(hs/60) "м назад";
      else st="⚪ не подключался";
      printf "• <b>Пир #%d</b> — %s | ↓%.1f МБ ↑%.1f МБ\n", i, st, tx/1048576, rx/1048576
    }
  ' > /tmp/tgbot_wg_tmp
  PEERS=$(cat /tmp/tgbot_wg_tmp)
  rm -f /tmp/tgbot_wg_tmp
  if command -v wg >/dev/null 2>&1; then
    KB='{"inline_keyboard":[[{"text":"➕ Создать новый профиль (.conf)","callback_data":"wg:add"}]]}'
  else
    KB='{"inline_keyboard":[]}'
  fi
  send_msg "$CHAT_ID" "$(printf "%b%s" "$OUT" "${PEERS:-Нет настроенных пиров}")" "$KB"
}

send_wdtt_menu() {
  CHAT_ID="$1"
  if ! has_wdtt; then
    send_msg "$CHAT_ID" "🛡 <b>qWDTT Сервер</b>\n\nНа роутере не обнаружен установленный WDTT-сервер."
    return
  fi
  WPID=$(pidof wdtt-server 2>/dev/null | awk '{print $1}')
  if [ -n "$WPID" ]; then
    RSS=$(awk '/VmRSS:/ {printf "%.1f МБ", $2/1024}' "/proc/$WPID/status" 2>/dev/null || echo "—")
    WSTATE="✅ работает (RAM: ${RSS})"
  else
    WSTATE="❌ остановлен"
  fi
  CUR_VER=$(cat /opt/etc/wdtt/version 2>/dev/null || echo "неизвестна")
  WPORT=$(grep '^WDTT_DTLS_PORT=' /opt/etc/wdtt/wdtt.env 2>/dev/null | cut -d"'" -f2 | cut -d'"' -f2)
  WDNS=$(grep '^WDTT_SERVER_ARGS=' /opt/etc/wdtt/wdtt.env 2>/dev/null | sed -n 's/.*-dns \([^ '\''"]*\).*/\1/p')
  WIF=$(grep '^WDTT_IFACE=' /opt/etc/wdtt/wdtt.env 2>/dev/null | cut -d"'" -f2 | cut -d'"' -f2)
  WIF="${WIF:-wdtt0}"
  [ -S "/var/run/wireguard/${WIF}.sock" ] && [ -d /opt/var/run/wireguard ] && ln -sf "/var/run/wireguard/${WIF}.sock" "/opt/var/run/wireguard/${WIF}.sock" 2>/dev/null || true
  WG_DUMP=$(wg show "$WIF" dump 2>/dev/null | tail -n +2 || true)
  NOW=$(date +%s)
  TOTAL=0
  ACTIVE=0
  LIST=""
  if [ -f /opt/etc/wdtt/passwords.json ]; then
    DEVS=$(jq -r '.devices // {} | to_entries[] | "\(.value.ip // "")|\(.key)"' /opt/etc/wdtt/passwords.json 2>/dev/null || true)
    if [ -n "$DEVS" ]; then
      echo "$DEVS" > /tmp/tgbot_wdtt_devs
      while IFS='|' read -r DIP DID; do
        [ -z "$DIP" ] && continue
        TOTAL=$((TOTAL + 1))
        SHORT_ID=$(echo "$DID" | cut -c1-8)
        if [ -n "$WG_DUMP" ]; then
          LINE=$(echo "$WG_DUMP" | awk -v ip="${DIP}/32" '$4 == ip {print $5 "|" $6 "|" $7; exit}')
          HS=$(echo "$LINE" | cut -d'|' -f1)
          RX=$(echo "$LINE" | cut -d'|' -f2)
          TX=$(echo "$LINE" | cut -d'|' -f3)
          HS="${HS:-0}"; RX="${RX:-0}"; TX="${TX:-0}"
          TRAF=$(awk -v r="$RX" -v t="$TX" 'BEGIN {printf "↓%.1f МБ ↑%.1f МБ", t/1048576, r/1048576}')
          if [ "$HS" -gt 0 ]; then
            DIFF=$((NOW - HS))
            [ "$DIFF" -lt 0 ] && DIFF=0
            if [ "$DIFF" -lt 180 ]; then
              ACTIVE=$((ACTIVE + 1))
              LIST="${LIST}🟢 <code>${DIP}</code> (<code>${SHORT_ID}…</code>) — <b>онлайн</b> (${DIFF}с назад)\n    ${TRAF}\n"
            elif [ "$DIFF" -lt 3600 ]; then
              MINS=$((DIFF / 60))
              LIST="${LIST}🟡 <code>${DIP}</code> (<code>${SHORT_ID}…</code>) — был ${MINS}м назад\n    ${TRAF}\n"
            elif [ "$DIFF" -lt 86400 ]; then
              HRS=$((DIFF / 3600))
              LIST="${LIST}⚪ <code>${DIP}</code> (<code>${SHORT_ID}…</code>) — был ${HRS}ч назад\n    ${TRAF}\n"
            else
              LIST="${LIST}⚪ <code>${DIP}</code> (<code>${SHORT_ID}…</code>) — неактивен\n"
            fi
          else
            LIST="${LIST}⚪ <code>${DIP}</code> (<code>${SHORT_ID}…</code>) — не подключался\n"
          fi
        else
          SESS=$(grep -c "src=${DIP} " /proc/net/nf_conntrack 2>/dev/null || echo 0)
          if [ "${SESS:-0}" -gt 0 ]; then
            ACTIVE=$((ACTIVE + 1))
            LIST="${LIST}🟢 <code>${DIP}</code> (<code>${SHORT_ID}…</code>) — <b>активен</b> (${SESS} соед.)\n"
          else
            LIST="${LIST}⚪ <code>${DIP}</code> (<code>${SHORT_ID}…</code>) — неактивен\n"
          fi
        fi
      done < /tmp/tgbot_wdtt_devs
      rm -f /tmp/tgbot_wdtt_devs
    fi
  fi
  OUT="🛡 <b>qWDTT Сервер (${CUR_VER})</b>\n\n"
  OUT="${OUT}• Статус: <b>${WSTATE}</b>\n"
  OUT="${OUT}• Порт: <code>${WPORT:-56000}/udp</code> | DNS: <code>${WDNS:-1.1.1.1}</code>\n"
  OUT="${OUT}• Пользователи: <b>${ACTIVE} онлайн / ${TOTAL} всего</b>\n\n"
  if [ -n "$LIST" ]; then
    OUT="${OUT}${LIST}"
  else
    OUT="${OUT}<i>Пока нет зарегистрированных устройств.</i>\n"
  fi
  KB='{"inline_keyboard":[[{"text":"🔍 Проверить обновление","callback_data":"wdtt:check"},{"text":"⬆️ Обновить сервер","callback_data":"wdtt:update"}],[{"text":"🔄 Перезапустить WDTT","callback_data":"wdtt:restart"},{"text":"🔄 Обновить список","callback_data":"wdtt:refresh"}]]}'
  send_msg "$CHAT_ID" "$(printf "%b" "$OUT")" "$KB"
}

cmd_wdtt_check() {
  CUR_VER=$(cat /opt/etc/wdtt/version 2>/dev/null || echo "неизвестна")
  REL_JSON=$(gh_curl "https://api.github.com/repos/kkvoru/wdtt-server-entware/releases/latest")
  NEW_VER=$(echo "$REL_JSON" | jq -r '.tag_name // empty' 2>/dev/null || true)
  if [ -z "$NEW_VER" ]; then
    printf "❌ Не удалось связаться с GitHub Releases. Попробуйте позже."
    return
  fi
  if [ "$NEW_VER" = "$CUR_VER" ]; then
    printf "✅ <b>WDTT актуален!</b>\n• Установлена последняя версия: <code>%s</code>" "$CUR_VER"
  else
    PUB_DATE=$(echo "$REL_JSON" | jq -r '.published_at // ""' 2>/dev/null | cut -d'T' -f1)
    printf "🆕 <b>Доступно обновление WDTT!</b>\n• Установлена: <code>%s</code>\n• Новая версия: <code>%s</code> (%s)\n\nНажмите <b>«⬆️ Обновить сервер»</b> в меню <b>🛡 qWDTT</b>." "$CUR_VER" "$NEW_VER" "${PUB_DATE:-—}"
  fi
}

cmd_wdtt_update() {
  BIN_NAME="$(detect_wdtt_bin_name)"
  if [ -z "$BIN_NAME" ]; then
    printf "❌ Не удалось определить архитектуру роутера для обновления WDTT."
    return
  fi
  CUR_VER=$(cat /opt/etc/wdtt/version 2>/dev/null || echo "неизвестна")
  REL_JSON=$(gh_curl "https://api.github.com/repos/kkvoru/wdtt-server-entware/releases/latest")
  NEW_VER=$(echo "$REL_JSON" | jq -r '.tag_name // empty' 2>/dev/null || true)
  if [ -z "$NEW_VER" ]; then
    printf "❌ Не удалось получить данные о релизе с GitHub."
    return
  fi
  if [ "$NEW_VER" = "$CUR_VER" ]; then
    printf "✅ Уже установлена последняя версия <code>%s</code>. Обновление не требуется." "$CUR_VER"
    return
  fi
  BIN_URL="https://github.com/kkvoru/wdtt-server-entware/releases/download/${NEW_VER}/${BIN_NAME}"
  SUM_URL="https://github.com/kkvoru/wdtt-server-entware/releases/download/${NEW_VER}/SHA256SUMS.txt"
  TMPD="/tmp/wdtt_upd"
  rm -rf "$TMPD"
  mkdir -p "$TMPD"
  if ! curl -4 -fL -s --max-time 60 -o "${TMPD}/wdtt-server" "$BIN_URL" 2>/dev/null; then
    if ! tg_curl -4 -fL --max-time 60 -o "${TMPD}/wdtt-server" "$BIN_URL" 2>/dev/null; then
      rm -rf "$TMPD"
      printf "❌ Не удалось скачать <code>%s</code> (%s)." "$BIN_NAME" "$NEW_VER"
      return
    fi
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    if curl -4 -fL -s --max-time 15 -o "${TMPD}/SHA256SUMS.txt" "$SUM_URL" 2>/dev/null || tg_curl -4 -fL --max-time 15 -o "${TMPD}/SHA256SUMS.txt" "$SUM_URL" 2>/dev/null; then
      EXP=$(awk -v b="$BIN_NAME" '$2 == b || $2 == "*" b {print tolower($1); exit}' "${TMPD}/SHA256SUMS.txt")
      ACT=$(sha256sum "${TMPD}/wdtt-server" | awk '{print tolower($1)}')
      if [ -n "$EXP" ] && [ "$EXP" != "$ACT" ]; then
        rm -rf "$TMPD"
        printf "❌ Ошибка проверки SHA256! Обновление отменено ради безопасности."
        return
      fi
    fi
  fi
  chmod 0755 "${TMPD}/wdtt-server"
  WDTT_INIT="/opt/etc/init.d/S99wdtt"
  [ -f /opt/bin/wdtt-server ] && cp /opt/bin/wdtt-server "${TMPD}/wdtt-server.bak"
  [ -x "$WDTT_INIT" ] && "$WDTT_INIT" stop >/dev/null 2>&1 || true
  sleep 1
  cp "${TMPD}/wdtt-server" /opt/bin/wdtt-server
  chmod 0755 /opt/bin/wdtt-server
  [ -x "$WDTT_INIT" ] && "$WDTT_INIT" start >/dev/null 2>&1 || true
  sleep 3
  if [ -x "$WDTT_INIT" ] && "$WDTT_INIT" status >/dev/null 2>&1; then
    mkdir -p /opt/etc/wdtt
    printf "%s" "$NEW_VER" > /opt/etc/wdtt/version
    rm -rf "$TMPD"
    printf "✅ <b>WDTT-сервер обновлён!</b>\n• Было: <code>%s</code> → Стало: <code>%s</code>\n• Конфиг, пароли и устройства сохранены." "$CUR_VER" "$NEW_VER"
  else
    [ -f "${TMPD}/wdtt-server.bak" ] && cp "${TMPD}/wdtt-server.bak" /opt/bin/wdtt-server && chmod 0755 /opt/bin/wdtt-server
    [ -x "$WDTT_INIT" ] && "$WDTT_INIT" start >/dev/null 2>&1 || true
    rm -rf "$TMPD"
    printf "⚠️ Новая версия <code>%s</code> не запустилась — выполнен автоматический откат на <code>%s</code>." "$NEW_VER" "$CUR_VER"
  fi
}

cmd_add_wg() {
  CHAT_ID="$1"
  NAME=$(echo "$2" | tr -cd 'A-Za-z0-9_-')
  if [ -z "$NAME" ]; then
    send_msg "$CHAT_ID" "❌ Укажите имя латиницей (например: <code>Phone</code>)."
    return
  fi
  if ! command -v wg >/dev/null 2>&1; then
    send_msg "$CHAT_ID" "❌ Установите <code>wireguard-tools</code>: <code>opkg install wireguard-tools</code>"
    return
  fi
  WG_IF="$(find_wg_server)"
  if [ -z "$WG_IF" ]; then
    send_msg "$CHAT_ID" "❌ WireGuard-сервер не найден."
    return
  fi
  INFO=$(ndmc -c "show interface ${WG_IF}" 2>/dev/null)
  SRV_PUB=$(echo "$INFO" | awk '/public-key:/ {print $2; exit}')
  PORT=$(echo "$INFO" | awk '/listen-port:/ {print $2; exit}')
  SRV_IP=$(echo "$INFO" | awk '/^\s*address:/ {print $2; exit}')
  PREFIX=$(echo "$SRV_IP" | awk -F'.' '{print $1"."$2"."$3}')
  LAN_IP=$(ip -o -4 addr show dev br0 2>/dev/null | awk '{print $4}' | cut -d'/' -f1)

  # Detect endpoint: KeenDNS/CrazeDNS direct domain or WAN IP
  NDNS=$(ndmc -c "show ndns" 2>/dev/null || true)
  DNAME=$(echo "$NDNS" | awk -F': ' '/^\s*name:/ {print $2; exit}')
  DDOM=$(echo "$NDNS" | awk -F': ' '/^\s*domain:/ {print $2; exit}')
  if [ -n "$DNAME" ] && [ -n "$DDOM" ]; then
    ENDPOINT="${DNAME}.${DDOM}"
  else
    ENDPOINT=$(ip -o -4 addr show dev "$(get_isp_if)" 2>/dev/null | awk '{print $4}' | cut -d'/' -f1)
  fi

  USED_IPS=$(ndmc -c "show running-config" 2>/dev/null | awk -v p="$PREFIX." '$1=="allow-ips" && index($2, p)==1 {print $2}')
  NEXT_OCTET=""
  for n in $(seq 2 250); do
    if ! echo "$USED_IPS" | grep -qx "${PREFIX}.${n}"; then
      NEXT_OCTET="$n"
      break
    fi
  done
  [ -z "$NEXT_OCTET" ] && { send_msg "$CHAT_ID" "❌ Нет свободных IP в ${PREFIX}.0/24."; return; }

  CLIENT_IP="${PREFIX}.${NEXT_OCTET}"
  C_PRIV=$(wg genkey)
  C_PUB=$(echo "$C_PRIV" | wg pubkey)
  C_PSK=$(wg genpsk)

  ndmc -c "interface ${WG_IF} wireguard peer ${C_PUB}" >/dev/null 2>&1
  ndmc -c "interface ${WG_IF} wireguard peer ${C_PUB} preshared-key ${C_PSK}" >/dev/null 2>&1
  ndmc -c "interface ${WG_IF} wireguard peer ${C_PUB} allow-ips ${CLIENT_IP} 255.255.255.255" >/dev/null 2>&1
  ndmc -c "interface ${WG_IF} wireguard peer ${C_PUB} keepalive-interval 25" >/dev/null 2>&1
  ndmc -c "system configuration save" >/dev/null 2>&1

  CONF="/tmp/WG_${NAME}.conf"
  cat <<CONFEOF > "$CONF"
[Interface]
PrivateKey = ${C_PRIV}
Address = ${CLIENT_IP}/32
DNS = ${LAN_IP:-192.168.1.1}
MTU = 1380

[Peer]
PublicKey = ${SRV_PUB}
PresharedKey = ${C_PSK}
Endpoint = ${ENDPOINT}:${PORT}
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
CONFEOF
  chmod 600 "$CONF"
  send_doc "$CHAT_ID" "$CONF" "✅ Профиль WireGuard <b>${NAME}</b> (<code>${CLIENT_IP}</code>)\nСервер: <code>${ENDPOINT}:${PORT}</code>"
  rm -f "$CONF"
}

cmd_devices() {
  LIST=$(ndmc -c "show ip hotspot" 2>/dev/null | awk '
    /^\s*mac:/ {mac=$2; ip=""; name=""; host=""}
    /^\s*ip:/ {ip=$2}
    /^\s*hostname:/ {if ($2 != "") host=$2}
    /^\s*name:/ {sub(/^\s*name:\s*/, ""); if ($0 != "Home" && name == "") name=$0}
    /^\s*link:/ {
      if ($2 == "up" && ip != "") {
        lbl=(name != "" ? name : (host != "" ? host : mac));
        sub(/ - Home network.*/, "", lbl);
        printf "• <b>%s</b> — <code>%s</code>\n", lbl, ip
      }
      host=""
    }
  ' | head -n 25)
  printf "🏠 <b>Устройства онлайн</b>\n\n%s" "${LIST:-Нет активных устройств}"
}

measure_ping() {
  DEV="$1"; HOST="$2"
  P=$(ping -4 -I "$DEV" -c 2 -W 2 "$HOST" 2>/dev/null | awk -F'/' '/round-trip|rtt/ {v=$(NF-1)+0; if(v<10) printf "%.1f", v; else printf "%.0f", v; exit}')
  if [ -z "$P" ]; then
    P=$(ping -I "$DEV" -c 2 -W 2 "$HOST" 2>/dev/null | awk -F'/' '/round-trip|rtt/ {v=$(NF-1)+0; if(v<10) printf "%.1f", v; else printf "%.0f", v; exit}')
  fi
  echo "$P"
}

fmt_speed() {
  RAW="$1"; PING_MS="$2"
  echo "$RAW" | awk -v p="$PING_MS" '{
    spd=($1+0)*8/1000000;
    if (spd <= 0.05) {
      if (p != "") printf "ошибка/таймаут (%s мс)", p;
      else printf "недоступен";
    } else {
      if (p != "") ms=p;
      else if ($2+0 > $3+0) ms=sprintf("%.0f", ($2-$3)*1000);
      else ms="—";
      printf "%.1f Мбит/с (%s мс)", spd, ms;
    }
  }'
}

cmd_speed() {
  G_URL="https://dl.google.com/go/go1.22.0.linux-amd64.tar.gz"
  G_RANGE="0-31457279"
  Y_URL="https://download.cdn.yandex.net/browser/yandex/ru/Yandex.exe"
  Y_RANGE="0-20971519"
  ISPIF="$(get_isp_if)"
  OUT="🚀 <b>Замер скорости (Google + Яндекс CDN)</b>\n<i>Скачивание: 30 МБ с Google CDN и 20 МБ с Яндекс CDN (в 1 поток)</i>\n\n"
  if [ -n "$ISPIF" ]; then
    G_RAW=$(curl -4 -s --interface "$ISPIF" -r "$G_RANGE" -o /dev/null --max-time 15 -w "%{speed_download} %{time_connect} %{time_namelookup}" "$G_URL" 2>/dev/null || echo "0 0 0")
    G_PING=$(measure_ping "$ISPIF" "dl.google.com")
    G_RES=$(fmt_speed "$G_RAW" "$G_PING")
    Y_RAW=$(curl -4 -s --interface "$ISPIF" -L -r "$Y_RANGE" -o /dev/null --max-time 15 -w "%{speed_download} %{time_connect} %{time_namelookup}" "$Y_URL" 2>/dev/null || echo "0 0 0")
    Y_PING=$(measure_ping "$ISPIF" "download.cdn.yandex.net")
    Y_RES=$(fmt_speed "$Y_RAW" "$Y_PING")
    OUT="${OUT}🌐 <b>Прямой ISP (${ISPIF}):</b>\n  • Google: ${G_RES}\n  • Яндекс: ${Y_RES}\n\n"
  fi
  FOUND_VPN=0
  VPNS="$(get_all_vpn_ifaces)"
  if [ -n "$VPNS" ]; then
    echo "$VPNS" > /tmp/tgbot_spd_tmp
    while IFS='|' read -r IF DESC STATE CONN ADDR; do
      [ "$CONN" != "yes" ] && continue
      [ -z "$ADDR" ] && continue
      DEV=$(ip -o -4 addr show 2>/dev/null | awk -v ip="$ADDR" '$4 == ip || index($4, ip "/")==1 {print $2; exit}')
      [ -z "$DEV" ] && continue
      FOUND_VPN=1
      G_RAW=$(curl -4 -s --interface "$DEV" -r "$G_RANGE" -o /dev/null --max-time 15 -w "%{speed_download} %{time_connect} %{time_namelookup}" "$G_URL" 2>/dev/null || echo "0 0 0")
      G_PING=$(measure_ping "$DEV" "dl.google.com")
      G_RES=$(fmt_speed "$G_RAW" "$G_PING")
      Y_RAW=$(curl -4 -s --interface "$DEV" -L -r "$Y_RANGE" -o /dev/null --max-time 15 -w "%{speed_download} %{time_connect} %{time_namelookup}" "$Y_URL" 2>/dev/null || echo "0 0 0")
      Y_PING=$(measure_ping "$DEV" "download.cdn.yandex.net")
      Y_RES=$(fmt_speed "$Y_RAW" "$Y_PING")
      OUT="${OUT}🟢 <b>${IF} (${DESC}):</b>\n  • Google: ${G_RES}\n  • Яндекс: ${Y_RES}\n"
    done < /tmp/tgbot_spd_tmp
    rm -f /tmp/tgbot_spd_tmp
  fi
  [ "$FOUND_VPN" = "0" ] && OUT="${OUT}⚪ Активных VPN-подключений нет\n"
  printf "%b" "$OUT"
}

send_wol_menu() {
  CHAT_ID="$1"
  KB_JSON=$(ndmc -c "show ip hotspot" 2>/dev/null | awk '
    /^\s*mac:/ {mac=$2; ip=""; name=""; host=""}
    /^\s*ip:/ {ip=$2}
    /^\s*hostname:/ {if ($2 != "") host=$2}
    /^\s*name:/ {sub(/^\s*name:\s*/, ""); if ($0 != "Home" && name == "") name=$0}
    /^\s*link:/ {
      if (mac != "") {
        lbl=(name != "" ? name : (host != "" ? host : mac));
        sub(/ - Home network.*/, "", lbl);
        st=($2=="up" ? "🟢 " : "⚪ ");
        print st lbl "|" mac
      }
      mac=""; host=""
    }
  ' | head -n 15 | jq -Rn '
    {inline_keyboard: [
      inputs | split("|") | [{text: ("⚡ " + .[0]), callback_data: ("wol:" + .[1])}]
    ]}
  ' 2>/dev/null || echo '{"inline_keyboard":[]}')
  send_msg "$CHAT_ID" "⚡ <b>Wake-on-LAN</b>\nВыберите устройство:" "$KB_JSON"
}

clean_domain() {
  echo "$1" | tr 'A-Z' 'a-z' | sed 's|^https\?://||; s|/.*||; s|^\.||'
}

get_default_hydra_policy() {
  P=$(get_all_policies | head -n 1 | cut -d'|' -f1)
  echo "${P:-Policy0}"
}

cmd_check_domain() {
  DOM="$(clean_domain "$1")"
  [ -z "$DOM" ] && { printf "Пример: <code>youtube.com</code>"; return; }
  RES=$(hrneo --match "$DOM" 2>&1 || true)
  IP=$(nslookup "$DOM" 127.0.0.1 2>/dev/null | awk '/^Address [0-9]+:/{ip=$3} END{print ip}')
  if echo "$RES" | grep -q "^OK "; then
    printf "🔍 <b>%s</b>\n• Маршрут: 🛡 <code>%s</code>\n• DNS IP: <code>%s</code>" "$DOM" "$RES" "${IP:-—}"
  else
    printf "🔍 <b>%s</b>\n• Маршрут: 🌐 <b>Напрямую (по умолчанию)</b>\n• DNS IP: <code>%s</code>" "$DOM" "${IP:-—}"
  fi
}

cmd_add_domain() {
  DOM="$(clean_domain "$1")"
  POL="${2:-$(get_default_hydra_policy)}"
  if ! echo "$DOM" | grep -Eq '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$'; then
    printf "❌ Некорректный домен: <code>%s</code>" "$DOM"
    return
  fi
  echo "${DOM} /${POL}" >> /opt/etc/HydraRoute/domain.conf
  /opt/etc/init.d/S99hrneo restart >/dev/null 2>&1 || true
  sleep 2
  RES=$(hrneo --match "$DOM" 2>&1 || true)
  printf "✅ Добавлен <code>%s</code> → <b>/%s</b>\nПроверка: <code>%s</code>" "$DOM" "$POL" "$RES"
}

cmd_del_domain() {
  DOM="$(clean_domain "$1")"
  [ -z "$DOM" ] && { printf "Пример: <code>example.com</code>"; return; }
  if ! grep -q "^${DOM} /" /opt/etc/HydraRoute/domain.conf 2>/dev/null; then
    printf "ℹ️ Отдельной строки с <code>%s</code> нет в domain.conf." "$DOM"
    return
  fi
  grep -v "^${DOM} /" /opt/etc/HydraRoute/domain.conf > /opt/etc/HydraRoute/domain.conf.tmp
  mv /opt/etc/HydraRoute/domain.conf.tmp /opt/etc/HydraRoute/domain.conf
  /opt/etc/init.d/S99hrneo restart >/dev/null 2>&1 || true
  sleep 2
  printf "🗑 Удалён <code>%s</code> из domain.conf." "$DOM"
}

cmd_add_vpn() {
  TYPE="$1"; NAME="$2"; SRV="$3"; USER="$4"; PASS="$5"; PSK="${6:-}"
  if [ -z "$TYPE" ] || [ -z "$NAME" ] || [ -z "$SRV" ] || [ -z "$USER" ] || [ -z "$PASS" ]; then
    printf "❌ Недостаточно данных для создания %s." "${TYPE:-VPN}"
    return
  fi
  IDX=""
  for i in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    if ! ndmc -c "show interface ${TYPE}${i}" 2>/dev/null | grep -q "id: ${TYPE}${i}"; then
      IDX="$i"
      break
    fi
  done
  [ -z "$IDX" ] && { printf "❌ Нет свободных слотов %s (0–15)." "$TYPE"; return; }
  IF="${TYPE}${IDX}"
  ndmc -c "interface ${IF}" >/dev/null 2>&1
  ndmc -c "interface ${IF} description ${NAME}" >/dev/null 2>&1
  ndmc -c "interface ${IF} role misc" >/dev/null 2>&1
  ndmc -c "interface ${IF} security-level public" >/dev/null 2>&1
  ndmc -c "interface ${IF} peer ${SRV}" >/dev/null 2>&1
  ndmc -c "interface ${IF} authentication identity ${USER}" >/dev/null 2>&1
  ndmc -c "interface ${IF} authentication password ${PASS}" >/dev/null 2>&1
  if [ "$TYPE" = "L2TP" ] && [ -n "$PSK" ]; then
    ndmc -c "interface ${IF} ipsec preshared-key ${PSK}" >/dev/null 2>&1
  elif [ "$TYPE" = "PPTP" ]; then
    ndmc -c "interface ${IF} encryption mppe" >/dev/null 2>&1
  fi
  ndmc -c "interface ${IF} ip mtu 1400" >/dev/null 2>&1
  ndmc -c "interface ${IF} ip tcp adjust-mss pmtu" >/dev/null 2>&1
  ndmc -c "interface ${IF} ipcp default-route" >/dev/null 2>&1
  ndmc -c "interface ${IF} no ipcp name-servers" >/dev/null 2>&1
  ndmc -c "ip name-server 8.8.8.8 \"\" on ${IF}" >/dev/null 2>&1
  ndmc -c "interface ${IF} ip global 100" >/dev/null 2>&1
  ndmc -c "interface ${IF} connect via ISP" >/dev/null 2>&1
  ndmc -c "interface ${IF} up" >/dev/null 2>&1
  ndmc -c "system configuration save" >/dev/null 2>&1
  sleep 4
  CONN=$(ndmc -c "show interface ${IF}" 2>/dev/null | awk -F': ' '/connected:/ {print $2; exit}')
  ADDR=$(ndmc -c "show interface ${IF}" 2>/dev/null | awk -F': ' '/^\s*address:/ {print $2; exit}')
  EXTRA=""
  [ "$TYPE" = "PPTP" ] && EXTRA="\n• Шифрование: <b>MPPE (40/128 бит)</b>"
  if [ "$CONN" = "yes" ]; then
    printf "✅ Создано и подключено <b>%s (%s)</b>!\n• Сервер: <code>%s</code>\n• IP: <code>%s</code>%b" "$IF" "$NAME" "$SRV" "$ADDR" "$EXTRA"
  else
    printf "✅ Создано <b>%s (%s)</b> (<code>%s</code>)%b. Проверьте статус в <b>🌐 VPN</b>." "$IF" "$NAME" "$SRV" "$EXTRA"
  fi
}

cmd_add_l2tp() {
  cmd_add_vpn "L2TP" "$1" "$2" "$3" "$4" "${5:-}"
}

cmd_add_vpn_from() {
  TYPE="$1"; NAME="$2"; SRV="$3"; SRC_IF="$4"
  if [ -z "$TYPE" ] || [ -z "$NAME" ] || [ -z "$SRV" ] || [ -z "$SRC_IF" ]; then
    printf "❌ Недостаточно данных для создания подключения."
    return
  fi
  CFG=$(ndmc -c "show running-config" 2>/dev/null | awk -v tgt="$SRC_IF" '$0 == "interface " tgt {f=1; next} f && /^!/ {exit} f {print}')
  USER_VAL=$(echo "$CFG" | awk '/authentication identity/ {print $3; exit}')
  PASS_LINE=$(echo "$CFG" | awk '/authentication password/ {sub(/^[[:space:]]+/, ""); print; exit}')
  PSK_LINE=$(echo "$CFG" | awk '/ipsec preshared-key/ {sub(/^[[:space:]]+/, ""); print; exit}')
  if [ -z "$USER_VAL" ] || [ -z "$PASS_LINE" ]; then
    printf "❌ Не удалось прочитать учётные данные из <b>%s</b>." "$SRC_IF"
    return
  fi
  IDX=""
  for i in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    if ! ndmc -c "show interface ${TYPE}${i}" 2>/dev/null | grep -q "id: ${TYPE}${i}"; then
      IDX="$i"
      break
    fi
  done
  [ -z "$IDX" ] && { printf "❌ Нет свободных слотов %s (0–15)." "$TYPE"; return; }
  IF="${TYPE}${IDX}"
  ndmc -c "interface ${IF}" >/dev/null 2>&1
  ndmc -c "interface ${IF} description ${NAME}" >/dev/null 2>&1
  ndmc -c "interface ${IF} role misc" >/dev/null 2>&1
  ndmc -c "interface ${IF} security-level public" >/dev/null 2>&1
  ndmc -c "interface ${IF} peer ${SRV}" >/dev/null 2>&1
  ndmc -c "interface ${IF} authentication identity ${USER_VAL}" >/dev/null 2>&1
  ndmc -c "interface ${IF} ${PASS_LINE}" >/dev/null 2>&1
  if [ "$TYPE" = "L2TP" ] && [ -n "$PSK_LINE" ]; then
    ndmc -c "interface ${IF} ${PSK_LINE}" >/dev/null 2>&1
  elif [ "$TYPE" = "PPTP" ]; then
    ndmc -c "interface ${IF} encryption mppe" >/dev/null 2>&1
  fi
  ndmc -c "interface ${IF} ip mtu 1400" >/dev/null 2>&1
  ndmc -c "interface ${IF} ip tcp adjust-mss pmtu" >/dev/null 2>&1
  ndmc -c "interface ${IF} ipcp default-route" >/dev/null 2>&1
  ndmc -c "interface ${IF} no ipcp name-servers" >/dev/null 2>&1
  ndmc -c "ip name-server 8.8.8.8 \"\" on ${IF}" >/dev/null 2>&1
  ndmc -c "interface ${IF} ip global 100" >/dev/null 2>&1
  ndmc -c "interface ${IF} connect via ISP" >/dev/null 2>&1
  ndmc -c "interface ${IF} up" >/dev/null 2>&1
  ndmc -c "system configuration save" >/dev/null 2>&1
  sleep 4
  CONN=$(ndmc -c "show interface ${IF}" 2>/dev/null | awk -F': ' '/connected:/ {print $2; exit}')
  ADDR=$(ndmc -c "show interface ${IF}" 2>/dev/null | awk -F': ' '/^\s*address:/ {print $2; exit}')
  SRC_DESC=$(get_iface_desc "$SRC_IF")
  EXTRA=""
  [ "$TYPE" = "PPTP" ] && EXTRA="\n• Шифрование: <b>MPPE (40/128 бит)</b>"
  if [ "$CONN" = "yes" ]; then
    printf "✅ Создано и подключено <b>%s (%s)</b>!\n• Сервер: <code>%s</code>\n• IP: <code>%s</code>%b\n• Учётные данные: скопированы из <b>%s</b> (скрыты)" "$IF" "$NAME" "$SRV" "$ADDR" "$EXTRA" "${SRC_DESC:-$SRC_IF}"
  else
    printf "✅ Создано <b>%s (%s)</b> (<code>%s</code>)%b\n• Учётные данные: скопированы из <b>%s</b> (скрыты)\nПроверьте статус в <b>🌐 VPN</b>." "$IF" "$NAME" "$SRV" "$EXTRA" "${SRC_DESC:-$SRC_IF}"
  fi
}

send_vpn_step3() {
  CHAT_ID="$1"; SRV="$2"; VTYPE="$3"
  BTNS=$(ndmc -c "show running-config" 2>/dev/null | awk -v vt="$VTYPE" '
    /^interface (L2TP|PPTP|SSTP)[0-9]+$/ {iface=$2; desc=""; usr=""; pass=""; psk=""; next}
    iface != "" && /^[[:space:]]*description / {sub(/^[[:space:]]*description /, ""); desc=$0; next}
    iface != "" && /^[[:space:]]*authentication identity / {usr=$3; next}
    iface != "" && /^[[:space:]]*authentication password / {pass=$0; next}
    iface != "" && /^[[:space:]]*ipsec preshared-key / {psk=$0; next}
    iface != "" && /^!/ {
      if (usr != "" && pass != "") {
        key = (vt == "L2TP" ? (usr "|" pass "|" psk) : (usr "|" pass))
        if (!(key in seen)) {
          seen[key] = 1
          lbl = (desc != "" ? desc : iface)
          if (vt == "L2TP") tag = (psk != "" ? "L2TP/IPsec" : "L2TP")
          else tag = vt
          print "🔑 Как у " lbl " (" tag ")|vpncopy:" iface
        }
      }
      iface=""
    }
  ' | head -n 6)
  STEPS="4"; [ "$VTYPE" = "L2TP" ] && STEPS="5"
  if [ -n "$BTNS" ]; then
    KB_JSON=$(printf "%s\n" "$BTNS" | jq -Rn '{inline_keyboard: [inputs | split("|") | [{text: .[0], callback_data: .[1]}]]}' 2>/dev/null || echo '{"inline_keyboard":[]}')
    send_msg "$CHAT_ID" "➕ <b>Шаг 3/${STEPS} — Учётные данные (${VTYPE})</b>\nСервер: <code>${SRV}</code>\n\nНажмите кнопку ниже, чтобы <b>взять данные из существующего подключения</b> (в чате они не покажутся),\nили просто напишите новый <b>логин</b> вручную:" "$KB_JSON"
  else
    send_msg "$CHAT_ID" "➕ <b>Шаг 3/${STEPS} — Логин (${VTYPE})</b>\nСервер: <code>${SRV}</code>\n\nВведите <b>логин</b>:" "$CANCEL_KB"
  fi
}

check_vpn_health() {
  NEW_FILE="/tmp/tgbot_vpn_states.new"
  : > "$NEW_FILE"
  VPNS="$(get_all_vpn_ifaces)"
  [ -z "$VPNS" ] && { rm -f "$NEW_FILE"; return; }
  echo "$VPNS" > /tmp/tgbot_vh_tmp
  while IFS='|' read -r IF DESC STATE CONN ADDR; do
    [ -z "$IF" ] && continue
    echo "${IF}|${STATE}|${CONN}" >> "$NEW_FILE"
    if [ -f "$VPN_STATE_FILE" ]; then
      PREV=$(grep "^${IF}|" "$VPN_STATE_FILE" 2>/dev/null | head -n 1 || true)
      if [ -n "$PREV" ]; then
        P_STATE=$(echo "$PREV" | cut -d'|' -f2)
        P_CONN=$(echo "$PREV" | cut -d'|' -f3)
        if [ "$STATE" = "up" ] && [ "$CONN" != "yes" ] && [ "$P_CONN" = "yes" ]; then
          for u in $ALLOWED_USERS; do
            send_msg "$u" "🔴 <b>VPN отвалился!</b>\n• Туннель: <b>${IF} (${DESC})</b>\n• Статус: включён, но нет соединения."
          done
        elif [ "$STATE" = "up" ] && [ "$CONN" = "yes" ] && [ "$P_STATE" = "up" ] && [ "$P_CONN" != "yes" ]; then
          for u in $ALLOWED_USERS; do
            send_msg "$u" "🟢 <b>VPN восстановился!</b>\n• Туннель: <b>${IF} (${DESC})</b>\n• IP: <code>${ADDR}</code>"
          done
        fi
      fi
    fi
  done < /tmp/tgbot_vh_tmp
  rm -f /tmp/tgbot_vh_tmp
  mv "$NEW_FILE" "$VPN_STATE_FILE"
}

check_new_devices() {
  CUR=$(ndmc -c "show ip hotspot" 2>/dev/null | awk '
    /^\s*mac:/ {mac=$2; ip=""; name=""; host=""}
    /^\s*ip:/ {ip=$2}
    /^\s*hostname:/ {if ($2 != "") host=$2}
    /^\s*name:/ {sub(/^\s*name:\s*/, ""); if ($0 != "Home" && name == "") name=$0}
    /^\s*link:/ {
      if ($2 == "up" && mac != "") {
        lbl=(name != "" ? name : (host != "" ? host : mac));
        sub(/ - Home network.*/, "", lbl);
        print mac "|" ip "|" lbl
      }
    }
  ')
  if [ ! -f "$KNOWN_MACS" ]; then
    echo "$CUR" | cut -d'|' -f1 | sort -u > "$KNOWN_MACS"
    return
  fi
  echo "$CUR" | while IFS='|' read -r mac ip lbl; do
    [ -z "$mac" ] && continue
    if ! grep -qi "^${mac}$" "$KNOWN_MACS"; then
      echo "$mac" >> "$KNOWN_MACS"
      for u in $ALLOWED_USERS; do
        send_msg "$u" "🔔 <b>Новое устройство в сети!</b>\n• Имя: <b>${lbl}</b>\n• IP: <code>${ip}</code>\n• MAC: <code>${mac}</code>"
      done
    fi
  done
}

# Initial transport detection & startup
pick_tg_if >/dev/null
check_new_devices
check_vpn_health

LAST_ID=$(cat "$OFFSET_FILE" 2>/dev/null || echo 0)
if [ "$LAST_ID" = "0" ]; then
  INIT=$(tg_curl --max-time 10 "${API}/getUpdates?timeout=1" 2>/dev/null || true)
  MAX=$(echo "$INIT" | jq -r '.result[-1].update_id // empty' 2>/dev/null || true)
  if [ -n "$MAX" ]; then
    LAST_ID=$((MAX + 1))
    echo "$LAST_ID" > "$OFFSET_FILE"
  fi
fi

MODEL="$(get_router_model)"
for u in $ALLOWED_USERS; do
  send_msg "$u" "🤖 <b>Бот запущен на ${MODEL:-роутере}!</b>\nИспользуйте кнопки меню ниже."
done

LAST_BG_CHECK=$(date +%s)

while true; do
  RESP=$(tg_curl --max-time 35 "${API}/getUpdates?timeout=25&offset=${LAST_ID}" 2>/dev/null || true)
  if echo "$RESP" | jq -e '.ok == true' >/dev/null 2>&1; then
    COUNT=$(echo "$RESP" | jq '.result | length')
    if [ "${COUNT:-0}" -gt 0 ]; then
      IDX=0
      while [ "$IDX" -lt "$COUNT" ]; do
        UPD_ID=$(echo "$RESP" | jq -r ".result[$IDX].update_id")
        LAST_ID=$((UPD_ID + 1))
        echo "$LAST_ID" > "$OFFSET_FILE"

        CB_ID=$(echo "$RESP" | jq -r ".result[$IDX].callback_query.id // empty")
        if [ -n "$CB_ID" ]; then
          CB_CHAT=$(echo "$RESP" | jq -r ".result[$IDX].callback_query.message.chat.id // empty")
          CB_DATA=$(echo "$RESP" | jq -r ".result[$IDX].callback_query.data // empty")
          IDX=$((IDX + 1))
          if [ -n "$CB_CHAT" ] && is_allowed "$CB_CHAT"; then
            case "$CB_DATA" in
              hr:check) echo "hr_check" > "$AWAIT_FILE"; answer_cb "$CB_ID" "Введите домен"; send_msg "$CB_CHAT" "🔍 Напишите домен для проверки (например: <code>youtube.com</code>):" ;;
              hr:add)   echo "hr_add" > "$AWAIT_FILE"; answer_cb "$CB_ID" "Введите домен"; send_msg "$CB_CHAT" "➕ Напишите домен (или <code>домен Политика</code>):" ;;
              hr:del)   echo "hr_del" > "$AWAIT_FILE"; answer_cb "$CB_ID" "Введите домен"; send_msg "$CB_CHAT" "🗑 Напишите домен для удаления:" ;;
              hr:reload) answer_cb "$CB_ID" "🔄 Перезапускаю..."; /opt/etc/init.d/S99hrneo restart >/dev/null 2>&1 || true; sleep 3; send_hydra_menu "$CB_CHAT" ;;
              wg:add)   echo "wg_add" > "$AWAIT_FILE"; answer_cb "$CB_ID" "Введите имя"; send_msg "$CB_CHAT" "📱 Напишите имя профиля латиницей (например: <code>Phone</code>):" ;;
              wdtt:refresh) answer_cb "$CB_ID" "Обновлено"; send_wdtt_menu "$CB_CHAT" ;;
              wdtt:check) answer_cb "$CB_ID" "Проверяю GitHub..."; send_msg "$CB_CHAT" "$(cmd_wdtt_check)" ;;
              wdtt:update)
                answer_cb "$CB_ID" "⏳ Обновляю..."
                send_msg "$CB_CHAT" "⏳ Проверяю релиз на GitHub и обновляю WDTT-сервер..."
                send_msg "$CB_CHAT" "$(cmd_wdtt_update)"
                send_wdtt_menu "$CB_CHAT"
                ;;
              wdtt:restart)
                answer_cb "$CB_ID" "🔄 Перезапускаю WDTT..."
                /opt/etc/init.d/S99wdtt restart >/dev/null 2>&1 || true
                sleep 2
                send_wdtt_menu "$CB_CHAT"
                ;;
              vpn:add:*)
                VTYPE="${CB_DATA#vpn:add:}"
                rm -f /tmp/tgbot_vpnwiz_*
                printf "%s" "$VTYPE" > /tmp/tgbot_vpnwiz_type
                echo "vpn_1" > "$AWAIT_FILE"
                STEPS="4"; LBL="$VTYPE"
                [ "$VTYPE" = "L2TP" ] && { STEPS="5"; LBL="L2TP/IPsec"; }
                [ "$VTYPE" = "PPTP" ] && LBL="PPTP (MPPE 40/128)"
                answer_cb "$CB_ID" "Шаг 1/${STEPS}"
                send_msg "$CB_CHAT" "➕ <b>Новое подключение ${LBL} (шаг 1/${STEPS})</b>\n\nВведите <b>название</b> (например: <code>DE-1</code> или <code>NL-1</code>):" "$CANCEL_KB"
                ;;
              vpncopy:*)
                SRC_IF="${CB_DATA#vpncopy:}"
                L_TYPE="$(cat /tmp/tgbot_vpnwiz_type 2>/dev/null || echo L2TP)"
                L_NAME="$(cat /tmp/tgbot_vpnwiz_name 2>/dev/null || true)"
                L_SRV="$(cat /tmp/tgbot_vpnwiz_srv 2>/dev/null || true)"
                rm -f "$AWAIT_FILE" /tmp/tgbot_vpnwiz_*
                if [ -z "$L_NAME" ] || [ -z "$L_SRV" ]; then
                  answer_cb "$CB_ID" "Сессия истекла"
                  send_msg "$CB_CHAT" "⚠️ Сначала выберите тип подключения в меню <b>🌐 VPN</b>."
                else
                  answer_cb "$CB_ID" "⏳ Создаю ${L_NAME}..."
                  send_msg "$CB_CHAT" "⏳ Создаю и подключаю <b>${L_TYPE} (${L_NAME})</b> (данные копируются внутри роутера)..."
                  RES="$(cmd_add_vpn_from "$L_TYPE" "$L_NAME" "$L_SRV" "$SRC_IF")"
                  send_msg "$CB_CHAT" "$RES"
                fi
                ;;
              vpnmain:*)
                IF="${CB_DATA#vpnmain:}"
                answer_cb "$CB_ID" "Выберите политику"
                send_vpn_policy_picker "$CB_CHAT" "$IF"
                ;;
              vpnpol:*)
                REST="${CB_DATA#vpnpol:}"
                IF="${REST%:*}"
                POL="${REST##*:}"
                TDESC="$(get_iface_desc "$IF")"
                [ "$IF" = "ISP" ] && TDESC="Ethernet"
                if [ "$POL" = "DEFAULT" ]; then
                  if [ "$IF" = "ISP" ]; then PLBL="Политика по умолчанию (1-е место)"
                  else PLBL="Политика по умолчанию (2-е место после Ethernet)"; fi
                else
                  PLBL="политика ${POL} (1-е место)"
                fi
                answer_cb "$CB_ID" "⭐ ${TDESC:-$IF} → ${POL}"
                make_vpn_primary "$IF" "$POL"
                sleep 2
                send_msg "$CB_CHAT" "⭐ <b>${IF} (${TDESC:-$IF})</b> установлен: <b>${PLBL}</b>!"
                send_vpn_menu "$CB_CHAT"
                ;;
              vpn:back)
                answer_cb "$CB_ID" ""
                send_vpn_menu "$CB_CHAT"
                ;;
              wol:*)
                MAC="${CB_DATA#wol:}"
                ndmc -c "ip hotspot wake ${MAC}" >/dev/null 2>&1 || true
                answer_cb "$CB_ID" "⚡ WoL отправлен!"
                send_msg "$CB_CHAT" "⚡ Wake-on-LAN отправлен на <code>${MAC}</code>!"
                ;;
              poldev:*)
                MAC="${CB_DATA#poldev:}"
                answer_cb "$CB_ID" "Выберите политику"
                send_policy_picker "$CB_CHAT" "$MAC"
                ;;
              polset:*)
                REST="${CB_DATA#polset:}"
                MAC="${REST%:*}"
                POL="${REST##*:}"
                if [ "$POL" = "DEFAULT" ]; then
                  ndmc -c "no ip hotspot host ${MAC} policy" >/dev/null 2>&1 || true
                  answer_cb "$CB_ID" "🏠 По умолчанию"
                  send_msg "$CB_CHAT" "🏠 Устройство <code>${MAC}</code> переведено в <b>Политику по умолчанию</b>."
                else
                  ndmc -c "ip hotspot host ${MAC} policy ${POL}" >/dev/null 2>&1 || true
                  answer_cb "$CB_ID" "🛡 Назначена ${POL}"
                  send_msg "$CB_CHAT" "🛡 Устройству <code>${MAC}</code> назначена политика <b>${POL}</b>."
                fi
                ndmc -c "system configuration save" >/dev/null 2>&1 || true
                ;;
              vpntog:*)
                REST="${CB_DATA#vpntog:}"
                IF="${REST%:*}"
                ACT="${REST##*:}"
                ndmc -c "interface ${IF} ${ACT}" >/dev/null 2>&1 || true
                ndmc -c "system configuration save" >/dev/null 2>&1 || true
                answer_cb "$CB_ID" "${IF}: ${ACT}"
                sleep 2
                send_vpn_menu "$CB_CHAT"
                ;;
            esac
          fi
          continue
        fi

        CHAT_ID=$(echo "$RESP" | jq -r ".result[$IDX].message.chat.id // empty")
        TEXT=$(echo "$RESP" | jq -r ".result[$IDX].message.text // empty")
        IDX=$((IDX + 1))

        [ -z "$CHAT_ID" ] && continue
        is_allowed "$CHAT_ID" || continue

        if [ -f "$AWAIT_FILE" ]; then
          AWAIT_MODE="$(cat "$AWAIT_FILE")"
          case "$TEXT" in
            "❌ Отмена"|"📊 Статус"|"🐉 HydraRoute"|"🌐 VPN"|"🔀 Политики"|"📱 WireGuard"|"🛡 qWDTT"|"🏠 Устройства"|"🚀 Скорость"|"⚡ Wake-on-LAN"|"📋 Журнал"|"🔄 Перезагрузка"|"/start"|"/menu"|"/help"|"/cancel")
              rm -f "$AWAIT_FILE" /tmp/tgbot_vpnwiz_*
              ;;
            *)
              rm -f "$AWAIT_FILE"
              case "$AWAIT_MODE" in
                hr_check) send_msg "$CHAT_ID" "$(cmd_check_domain "$TEXT")"; continue ;;
                hr_add)   set -- $TEXT; send_msg "$CHAT_ID" "$(cmd_add_domain "${1:-}" "${2:-}")"; continue ;;
                hr_del)   send_msg "$CHAT_ID" "$(cmd_del_domain "$TEXT")"; continue ;;
                wg_add)   cmd_add_wg "$CHAT_ID" "$TEXT"; continue ;;
                vpn_1)
                  L_TYPE="$(cat /tmp/tgbot_vpnwiz_type 2>/dev/null || echo L2TP)"
                  STEPS="4"; [ "$L_TYPE" = "L2TP" ] && STEPS="5"
                  printf "%s" "$TEXT" > /tmp/tgbot_vpnwiz_name
                  echo "vpn_2" > "$AWAIT_FILE"
                  send_msg "$CHAT_ID" "➕ <b>Шаг 2/${STEPS} — Сервер (${L_TYPE})</b>\nНазвание: <code>${TEXT}</code>\n\nВведите <b>адрес сервера</b> (домен или IP):" "$CANCEL_KB"
                  continue
                  ;;
                vpn_2)
                  L_TYPE="$(cat /tmp/tgbot_vpnwiz_type 2>/dev/null || echo L2TP)"
                  printf "%s" "$TEXT" > /tmp/tgbot_vpnwiz_srv
                  echo "vpn_3" > "$AWAIT_FILE"
                  send_vpn_step3 "$CHAT_ID" "$TEXT" "$L_TYPE"
                  continue
                  ;;
                vpn_3)
                  L_TYPE="$(cat /tmp/tgbot_vpnwiz_type 2>/dev/null || echo L2TP)"
                  STEPS="4"; [ "$L_TYPE" = "L2TP" ] && STEPS="5"
                  printf "%s" "$TEXT" > /tmp/tgbot_vpnwiz_user
                  echo "vpn_4" > "$AWAIT_FILE"
                  send_msg "$CHAT_ID" "➕ <b>Шаг 4/${STEPS} — Пароль (${L_TYPE})</b>\n✅ Логин принят.\n\nВведите <b>пароль</b>:" "$CANCEL_KB"
                  continue
                  ;;
                vpn_4)
                  L_TYPE="$(cat /tmp/tgbot_vpnwiz_type 2>/dev/null || echo L2TP)"
                  if [ "$L_TYPE" = "L2TP" ]; then
                    printf "%s" "$TEXT" > /tmp/tgbot_vpnwiz_pass
                    echo "vpn_5" > "$AWAIT_FILE"
                    send_msg "$CHAT_ID" "➕ <b>Шаг 5/5 — IPsec-ключ (PSK)</b>\n✅ Пароль принят.\n\nВведите <b>ключ IPsec</b> (или отправьте <code>-</code> для обычного L2TP без IPsec):" "$CANCEL_KB"
                  else
                    L_NAME="$(cat /tmp/tgbot_vpnwiz_name 2>/dev/null || true)"
                    L_SRV="$(cat /tmp/tgbot_vpnwiz_srv 2>/dev/null || true)"
                    L_USER="$(cat /tmp/tgbot_vpnwiz_user 2>/dev/null || true)"
                    L_PASS="$TEXT"
                    rm -f /tmp/tgbot_vpnwiz_*
                    send_msg "$CHAT_ID" "⏳ Создаю и подключаю <b>${L_TYPE} (${L_NAME})</b>..."
                    RES="$(cmd_add_vpn "$L_TYPE" "$L_NAME" "$L_SRV" "$L_USER" "$L_PASS" "")"
                    send_msg "$CHAT_ID" "$RES"
                  fi
                  continue
                  ;;
                vpn_5)
                  L_TYPE="$(cat /tmp/tgbot_vpnwiz_type 2>/dev/null || echo L2TP)"
                  L_NAME="$(cat /tmp/tgbot_vpnwiz_name 2>/dev/null || true)"
                  L_SRV="$(cat /tmp/tgbot_vpnwiz_srv 2>/dev/null || true)"
                  L_USER="$(cat /tmp/tgbot_vpnwiz_user 2>/dev/null || true)"
                  L_PASS="$(cat /tmp/tgbot_vpnwiz_pass 2>/dev/null || true)"
                  L_PSK="$TEXT"
                  [ "$L_PSK" = "-" ] || [ "$L_PSK" = "нет" ] || [ "$L_PSK" = "без" ] && L_PSK=""
                  rm -f /tmp/tgbot_vpnwiz_*
                  send_msg "$CHAT_ID" "⏳ Создаю и подключаю <b>${L_TYPE} (${L_NAME})</b>..."
                  RES="$(cmd_add_vpn "$L_TYPE" "$L_NAME" "$L_SRV" "$L_USER" "$L_PASS" "$L_PSK")"
                  send_msg "$CHAT_ID" "$RES"
                  continue
                  ;;
              esac
              ;;
          esac
        fi

        case "$TEXT" in
          "/start"|"/menu"|"/help") send_msg "$CHAT_ID" "🤖 <b>Панель управления роутером</b>\nИспользуйте кнопки меню ниже." ;;
          *"Статус"|"/status") send_msg "$CHAT_ID" "$(cmd_status)" ;;
          *"Журнал"|"/log") send_msg "$CHAT_ID" "$(cmd_log)" ;;
          *"HydraRoute"|"/hydra") send_hydra_menu "$CHAT_ID" ;;
          *"VPN"|"/vpn") send_vpn_menu "$CHAT_ID" ;;
          *"Политики"|"/policies") send_policies_devices_menu "$CHAT_ID" ;;
          *"WireGuard"|"/wg") send_wg_menu "$CHAT_ID" ;;
          *"qWDTT"|"/wdtt") send_wdtt_menu "$CHAT_ID" ;;
          *"Устройства"|"/devices") send_msg "$CHAT_ID" "$(cmd_devices)" ;;
          *"Скорость"|"/speed")
            send_msg "$CHAT_ID" "⏳ Замеряю скорость всех активных каналов (Google + Яндекс CDN)..."
            RES="$(cmd_speed)"
            send_msg "$CHAT_ID" "$RES"
            ;;
          *"Wake-on-LAN"|"/wol") send_wol_menu "$CHAT_ID" ;;
          /addl2tp*)
            set -- $TEXT; shift
            if [ -z "${1:-}" ]; then
              rm -f /tmp/tgbot_vpnwiz_*
              printf "L2TP" > /tmp/tgbot_vpnwiz_type
              echo "vpn_1" > "$AWAIT_FILE"
              send_msg "$CHAT_ID" "➕ <b>Новое подключение L2TP/IPsec (шаг 1/5)</b>\n\nВведите <b>название</b>:" "$CANCEL_KB"
            else
              send_msg "$CHAT_ID" "$(cmd_add_l2tp "${1:-}" "${2:-}" "${3:-}" "${4:-}" "${5:-}")"
            fi
            ;;
          *"Перезагрузка"|"/reboot")
            touch "$REBOOT_FLAG"
            send_msg "$CHAT_ID" "⚠️ Точно перезагрузить роутер?" '{"keyboard":[["✅ Да, перезагрузить","❌ Отмена"]],"resize_keyboard":true}'
            ;;
          *"Да, перезагрузить")
            if [ -f "$REBOOT_FLAG" ]; then
              rm -f "$REBOOT_FLAG"
              send_msg "$CHAT_ID" "🔄 Перезагружаю роутер..."
              sleep 1
              ndmc -c "system reboot" >/dev/null 2>&1
            fi
            ;;
          *"Отмена") rm -f "$REBOOT_FLAG" "$AWAIT_FILE" /tmp/tgbot_vpnwiz_*; send_msg "$CHAT_ID" "Отменено." ;;
          *) send_msg "$CHAT_ID" "Используйте кнопки меню ниже." ;;
        esac
      done
    fi
  else
    pick_tg_if >/dev/null
    sleep 5
  fi

  NOW=$(date +%s)
  if [ $((NOW - LAST_BG_CHECK)) -ge "$BG_INTERVAL" ]; then
    check_new_devices
    check_vpn_health
    LAST_BG_CHECK="$NOW"
  fi
done
BOTEOF
chmod +x /opt/etc/tgbot/bot.sh

echo "[4/4] Настройка автозапуска (/opt/etc/init.d/S98tgbot)..."
cat <<'INITEOF' > /opt/etc/init.d/S98tgbot
#!/bin/sh
ENABLED=yes
DESC="Keenetic/Netcraze Telegram Bot"
PATH=/opt/sbin:/opt/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
PIDFILE=/var/run/tgbot.pid

start() {
  if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
    echo "$DESC already running."
    return 0
  fi
  /opt/etc/tgbot/bot.sh >/dev/null 2>&1 &
  echo $! > "$PIDFILE"
  echo "Starting $DESC... done."
}

stop() {
  if [ -f "$PIDFILE" ]; then
    kill "$(cat "$PIDFILE")" 2>/dev/null || true
    rm -f "$PIDFILE"
  fi
  echo "Stopping $DESC... done."
}

case "$1" in
  start) start ;;
  stop) stop ;;
  restart) stop; sleep 1; start ;;
  status)
    if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
      echo "$DESC is running (pid $(cat "$PIDFILE"))."
    else
      echo "$DESC is stopped."
      exit 1
    fi
    ;;
  *) echo "Usage: $0 {start|stop|restart|status}" ;;
esac
INITEOF
chmod +x /opt/etc/init.d/S98tgbot

/opt/etc/init.d/S98tgbot restart
sleep 2
/opt/etc/init.d/S98tgbot status

echo ""
echo "=================================================="
echo "  Готово! Бот запущен и добавлен в автозапуск."
echo "  Управление: /opt/etc/init.d/S98tgbot status|restart|stop"
echo "=================================================="
