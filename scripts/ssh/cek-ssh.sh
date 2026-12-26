#!/usr/bin/env bash
# ========================================================
# Project: vpnauto
# Description: SSH live session monitor (WS bandwidth correlation)
# License: Apache License 2.0 (see LICENSE file)
# Repository: https://github.com/vpnauto/scvpn
# ========================================================
. /usr/sbin/vpnauto/lib/account.sh

db_init

WSLOG="/var/log/ssh-ws.log"

# --- 1) ssh-ws.log: the WebSocket traffic of each session, by the port
# ssh-ws connects to Dropbear from ---
declare -A S_PORT S_TOT S_TS
if [[ -f "$WSLOG" ]]; then
  # The session's TX, RX and uptime are not shown.
  while IFS="|" read -r pport _ _ _ tot _ ts; do
    [[ -z "$pport" ]] && continue
    S_PORT[$pport]=1
    S_TOT[$pport]="$tot"; S_TS[$pport]="$ts"
  done < <(
    awk '
      function sid_from_line(   i,t){
        for(i=1;i<=NF;i++){
          t=$i;
          if(t ~ /^\[/ && t !~ /CONNECT/ && t !~ /MONITOR/){ gsub(/[][]/,"",t); return t }
        }
        return "";
      }
      function client_ip(   i){
        for(i=1;i<=NF;i++){ if($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$/) return $i }
        return "";
      }
      {
        line=$0; gsub(/\033\[[0-9;]*m/,"",line); $0=line;
      }
      /\[CONNECT\]/ && /proxy-port:/ {
        s=sid_from_line(); if(s==""){ next }
        pp=$0; sub(/.*proxy-port:/,"",pp); gsub(/[^0-9]/,"",pp);
        ip=client_ip();
        SIDPP[s]=pp; if(ip!="") SIDCIP[s]=ip; SIDTS[s]=$1" "$2;
        next;
      }
      /\[MONITOR\]/ {
        s=sid_from_line(); if(s==""){ next }
        tx=""; rx=""; tot=""; upv="";
        for(i=1;i<=NF;i++){
          if($i ~ /^up:/)    upv=substr($i,4);
          if($i ~ /^TX:/)    tx=substr($i,4)" "$(i+1);
          if($i ~ /^RX:/)    rx=substr($i,4)" "$(i+1);
          if($i ~ /^Total:/) tot=substr($i,7)" "$(i+1);
        }
        if(tx!="")  SIDTX[s]=tx;
        if(rx!="")  SIDRX[s]=rx;
        if(tot!="") SIDTOT[s]=tot;
        if(upv!="") SIDUP[s]=upv;
        ip=client_ip(); if(ip!="") SIDCIP[s]=ip;
        SIDTS[s]=$1" "$2;
        next;
      }
      END {
        for(s in SIDPP){
          pp=SIDPP[s];
          print pp"|"SIDCIP[s]"|"SIDTX[s]"|"SIDRX[s]"|"SIDTOT[s]"|"SIDUP[s]"|"SIDTS[s]
        }
      }
    ' "$WSLOG" 2>/dev/null
  )
fi

# --- 2) the ssh-ws sessions still reporting ---
LIVE_WINDOW=45
now_epoch=$(date +%s)
declare -A ACTIVEPORT
for pport in "${!S_PORT[@]}"; do
  ts="${S_TS[$pport]}"
  [[ -z "$ts" ]] && continue
  e=$(date -d "$ts" +%s 2>/dev/null) || continue
  [[ -z "$e" ]] && continue
  if (( now_epoch - e <= LIVE_WINDOW )); then
    ACTIVEPORT[$pport]=1
  fi
done

pt_locale

# "12.3 MB" (ssh-ws's counters) as bytes.
to_bytes() {
  awk -v v="$1" -v u="$2" 'BEGIN { m = 1
    if (u == "KB") m = 1024; else if (u == "MB") m = 1048576
    else if (u == "GB") m = 1073741824; else if (u == "TB") m = 1099511627776
    if (v !~ /^[0-9.]+$/) v = 0
    printf "%d", v * m }'
}

# --- 3) per customer: sessions, addresses and WebSocket traffic ---
# Every Dropbear and OpenSSH session (OpenSSH, OHP, SSL, SSH-WS, SlowDNS,
# UDP Custom aside), as limit-ip-ssh records it each minute with the
# customer's real address (ACC_SESS_LIST); one whose processes are gone
# since is left out. Only its logged login tells whose a session is: a port
# number alone named whoever used that port last.
declare -A USER_SESS USER_IPS USER_UNK USER_BYTES
total_live=0
if [[ -f "$ACC_SESS_LIST" ]]; then
  while read -r user addr pport pids; do
    valid_username "$user" || continue
    alive=0
    for pid in ${pids//,/ }; do [[ "$pid" =~ ^[0-9]+$ && -e "/proc/${pid}" ]] && { alive=1; break; }; done
    (( alive )) || continue
    USER_SESS[$user]=$(( ${USER_SESS[$user]:-0} + 1 ))
    if [[ "$addr" == "?" ]]; then
      USER_UNK[$user]=1
    elif [[ " ${USER_IPS[$user]:-} " != *" ${addr} "* ]]; then
      USER_IPS[$user]="${USER_IPS[$user]:-} ${addr}"
    fi
    if [[ -n "${ACTIVEPORT[$pport]:-}" ]]; then
      read -r v u <<<"${S_TOT[$pport]:-}"
      USER_BYTES[$user]=$(( ${USER_BYTES[$user]:-0} + $(to_bytes "${v:-0}" "${u:-B}") ))
    fi
    total_live=$((total_live + 1))
  done <"$ACC_SESS_LIST"
fi

# Potato Tunneling's screen: nothing but blank lines when no one is logged
# in. Logins are shown as its Xray screens show them: USAGE is the traffic
# of the WebSocket sessions, TOTAL the addresses, LOG the sessions.
acc_screen
if (( total_live == 0 )); then
  echo ""; echo ""; echo ""
  pt_enter
  exit 0
fi
pt_line
printf '  %s%s\n' "$(pt_esc "$PT_HDR")" "USER          USAGE   TOTAL    LOG"
pt_line
for user in $(printf '%s\n' "${!USER_SESS[@]}" | sort); do
  read -ra ips <<<"${USER_IPS[$user]:-}"
  # Addresses not known (SlowDNS) count as one when there is no other, as
  # Limit IP counts them.
  nip=${#ips[@]}; (( nip == 0 )) && [[ -n "${USER_UNK[$user]:-}" ]] && nip=1
  usage="-"; (( ${USER_BYTES[$user]:-0} > 0 )) && usage=$(acc_size "${USER_BYTES[$user]}")
  printf '  %-14s%-8s%-9s%s\n' "$user" "$usage" "${nip} IP" "${USER_SESS[$user]}"
done
pt_line
echo -e "      ${PT_HDR}Total Account: ${GREEN}${#USER_SESS[@]} ${PT_HDR}users login${NC}"
pt_line
pt_enter
exit 0
