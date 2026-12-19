#!/bin/bash
# =============================================================================
#  cleansweep.sh — scan & clean the usual disk-space suspects (macOS)
#
#  Usage:
#    ./cleansweep.sh            interactive menu (scan, then pick what to clean)
#    ./cleansweep.sh --scan     just scan and report sizes
#    ./cleansweep.sh --clean N  clean category N non-interactively
#    ./cleansweep.sh --clean-name NAME
#                               clean the category whose NAME matches exactly
#                               (name-based: safe even when the category list
#                               has shifted since the caller's scan)
#
#  Every delete is logged to:  ~/Library/Logs/diskpeek/cleanup.log
# =============================================================================

set -u
LOG_DIR="$HOME/Library/Logs/diskpeek"
LOG_FILE="$LOG_DIR/cleanup.log"
mkdir -p "$LOG_DIR"

GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; RED='\033[0;31m'; DIM='\033[2m'; OFF='\033[0m'

# Project roots searched for build artifacts (edit to taste)
ROOTS=("$HOME/Documents" "$HOME/Desktop" "$HOME/test5" "$HOME/Projects")

hr()  { printf "${DIM}%s${OFF}\n" "──────────────────────────────────────────────────────"; }

fmt_size() {  # bytes -> human
  awk -v b="$1" 'BEGIN{s="B KiB MiB GiB TiB";split(s,u," ");i=1;
    while(b>=1024&&i<5){b/=1024;i++}
    printf (i==1?"%d %s":"%.1f %s"), b, u[i]}'
}

dir_bytes() { du -sk "$1" 2>/dev/null | awk '{print $1*1024}'; }

log_clean() {  # category, path, bytes
  printf '%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2" "$3" >> "$LOG_FILE"
}

# ---------------------------------------------------------------------------
# Category definitions. Each entry: NAME  ...  (arrays built dynamically)
declare -a CAT_NAMES CAT_PATHS
CAT_COUNT=0

add_cat() {  # name, then list of paths as remaining args
  CAT_NAMES[$CAT_COUNT]="$1"; shift
  local list=""
  for p in "$@"; do [ -e "$p" ] && list+="$p"$'\n'; done
  CAT_PATHS[$CAT_COUNT]="$list"
  CAT_COUNT=$((CAT_COUNT+1))
}

collect_cats() {
  CAT_COUNT=0
  # --- dev caches ---
  add_cat "Gradle caches (~/.gradle/caches)"        "$HOME/.gradle/caches"
  add_cat "Gradle daemon logs (~/.gradle/daemon)"   "$HOME/.gradle/daemon"
  add_cat "Xcode DerivedData"                        "$HOME/Library/Developer/Xcode/DerivedData"
  add_cat "Xcode Archives (old app builds)"          "$HOME/Library/Developer/Xcode/Archives"
  add_cat "iOS Device Support (per-device, regenerates)" \
        $(ls -d "$HOME/Library/Developer/Xcode/iOS DeviceSupport"/* 2>/dev/null)
  add_cat "Simulator runtimes/devices cache"         "$HOME/Library/Developer/CoreSimulator/Caches" \
                                                     "$HOME/Library/Developer/CoreSimulator/Devices"
  add_cat "pip cache"                                "$HOME/Library/Caches/pip"
  add_cat "Cargo registry cache"                     "$HOME/.cargo/registry/cache" "$HOME/.cargo/registry/src"
  add_cat "Go module cache"                          "$HOME/go/pkg/mod"
  add_cat "Playwright browsers (ms-playwright)"      "$HOME/Library/Caches/ms-playwright"
  add_cat "Codex / AI-assistant caches"              "$HOME/Library/Caches/Codex" \
                                                     "$HOME/Library/Caches/github-copilot-sdk" \
                                                     "$HOME/Library/Caches/com.google.antigravity"
  add_cat "npm cache"                                "$HOME/.npm/_cacache"
  add_cat "generic ~/.cache"                         "$HOME/.cache"
  add_cat "Homebrew downloads cache"                 "$(brew --cache 2>/dev/null)"

  # --- project-local build artifacts under ROOTS (maxdepth 4 keeps it fast) ---
  local finds=""
  for root in "${ROOTS[@]}"; do
    [ -d "$root" ] || continue
    finds+="$(find "$root" -maxdepth 4 -type d \( -name node_modules -o -name build -o -name dist \
      -o -name .next -o -name .turbo -o -name .gradle -o -name Pods -o -name target \
      -o -name __pycache__ -o -name .pytest_cache \) 2>/dev/null)"$'\n'
  done
  add_cat "Project build artifacts (node_modules, build/, dist/, .next, target…)" "$finds"
}

# ---------------------------------------------------------------------------
scan() {
  printf "\n${CYAN}CLEANSWEEP — scanning usual suspects${OFF}\n"; hr
  local total=0
  RESULTS=()
  for ((i=0;i<CAT_COUNT;i++)); do
    local sum=0 count=0
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      local b; b=$(dir_bytes "$p"); sum=$((sum+b))
      count=$((count+1))
      if [ "$VERBOSE" = 1 ]; then
        printf "   ${DIM}%10s  %s${OFF}\n" "$(fmt_size $b)" "$p"
      fi
    done <<< "${CAT_PATHS[$i]}"
    RESULTS+=("$sum|$count")
    total=$((total+sum))
    if [ "$count" -gt 0 ]; then
      printf " ${YELLOW}[%2d]${OFF} %-58s ${GREEN}%10s${OFF}  ${DIM}(%d items)${OFF}\n" "$((i+1))" "${CAT_NAMES[$i]}" "$(fmt_size $sum)" "$count"
    fi
  done
  hr
  printf " ${CYAN}TOTAL reclaimable: %s${OFF}\n\n" "$(fmt_size $total)"
}

# ---------------------------------------------------------------------------
clean_cat() {
  local n=$1
  [ "$n" -ge 1 ] && [ "$n" -le "$CAT_COUNT" ] || { echo "No such category"; return 1; }
  local idx=$((n-1))
  local sum=0 cleaned_any=0
  while IFS= read -r p; do
    [ -n "$p" ] && [ -e "$p" ] || continue
    local b; b=$(dir_bytes "$p")
    rm -rf "$p" 2>/dev/null
    if [ $? -eq 0 ]; then
      sum=$((sum+b)); cleaned_any=1
      log_clean "${CAT_NAMES[$idx]}" "$p" "$b"
      printf "   ✔ removed %s  (%s)\n" "$p" "$(fmt_size $b)"
    else
      printf "   ${RED}✖ failed: %s${OFF}\n" "$p"
    fi
  done <<< "${CAT_PATHS[$idx]}"
  if [ $cleaned_any -eq 1 ]; then
    printf "\n ${GREEN}Freed: %s from “%s”${OFF}\n" "$(fmt_size $sum)" "${CAT_NAMES[$idx]}"
  else
    echo " Nothing deleted."
  fi
}

# ---------------------------------------------------------------------------
VERBOSE=0
MODE="${1:-interactive}"

collect_cats

case "$MODE" in
  --scan) VERBOSE=${VERBOSE_SCAN:-0}; scan ;;
  --scanv) VERBOSE=1; scan ;;
  --clean)
    collect_cats >/dev/null 2>&1
    scan >/dev/null 2>&1
    clean_cat "${2:?category number required}"
    ;;
  --clean-name)
    # index-free purge: match by exact category name, never by position —
    # conditional categories (brew, iOS DeviceSupport) shift numbers between
    # the caller's scan and this run
    collect_cats >/dev/null 2>&1
    target="${2:?zone name required}"
    idx=-1
    for ((i=0;i<CAT_COUNT;i++)); do
      [ "${CAT_NAMES[$i]}" = "$target" ] && { idx=$i; break; }
    done
    if [ "$idx" -ge 0 ]; then
      clean_cat $((idx+1))
    else
      echo " No such zone: $target (list may have changed — rescan)"
      exit 1
    fi
    ;;
  *)
    while true; do
      scan
      printf " Pick a category number to CLEAN it, ${DIM}[a]=all, [s]=show item detail, [q]=quit${OFF}: "
      read -r ans
      case "$ans" in
        q|Q|"") break ;;
        a|A) for ((i=1;i<=CAT_COUNT;i++)); do clean_cat "$i"; done; hr; printf " Done. Log: %s\n\n" "$LOG_FILE" ;;
        s|S) VERBOSE=1; echo; printf "${DIM}(detail mode ON — rerun scan)${OFF}\n" ;;
        ''|*[!0-9]*) echo " huh?" ;;
        *) clean_cat "$ans"; hr; printf " running tally — log: %s\n\n" "$LOG_FILE" ;;
      esac
    done
    ;;
esac
