#!/usr/bin/env bash
#
# Control toolkit, part 2: the rarely-used helpers: git update / build /
# build-tree cleanup / script self-update, auth-DB access (accounts, RBAC,
# SRP6), the values-summary merge / apply, .conf editor and the daily-restart
# schedule. Sourced by common.sh; never sourced directly.

# --- git update, build, clean, script self-update -------------------------

# Bring a checkout to the tip of its current branch. Fast-forward if possible;
# otherwise show what is in the way and offer a hard reset (git pull --ff-only
# just fails silently on local changes / diverged history).
git_update() {   # git_update <repo-dir>
    local dir="$1" branch
    [ -d "$dir/.git" ] || { echo "Not a git checkout: $dir"; return 1; }
    branch="$(gitq "$dir" rev-parse --abbrev-ref HEAD 2>/dev/null)"
    [ -n "$branch" ] && [ "$branch" != HEAD ] || { echo "Could not determine branch in $dir"; return 1; }
    # A half-finished merge or rebase from a previous aborted run blocks every
    # git operation below with an unhelpful error.
    gitq "$dir" merge --abort >/dev/null 2>&1 || true
    gitq "$dir" rebase --abort >/dev/null 2>&1 || true
    echo "Fetching origin ($branch) for $dir ..."
    gitq "$dir" fetch --prune origin || { echo "fetch failed."; return 1; }
    local dirty=0
    gitq "$dir" diff --quiet && gitq "$dir" diff --cached --quiet || dirty=1
    if [ "$dirty" -eq 0 ] && gitq "$dir" merge --ff-only "origin/$branch" >/dev/null 2>&1; then
        echo "Updated to origin/$branch (fast-forward)."
        return 0
    fi
    echo ""
    echo "Cannot update cleanly (uncommitted changes and/or diverged history):"
    gitq "$dir" status --short
    echo ""
    read -rp "Discard ALL local changes and hard-reset to origin/$branch? [y/N]: " a
    case "$a" in
        y|Y|j|J)
            gitq "$dir" reset --hard "origin/$branch" && gitq "$dir" clean -fd \
                && echo "Reset to origin/$branch." ;;
        *) echo "Left $dir unchanged." ;;
    esac
}

# Refresh the installed Control scripts from the repo checkout (CONTROL_SOURCE_DIR).
# Pulls first when the checkout is a git repo. Fails loudly with the fix when the
# checkout is not readable by the server user (e.g. cloned into a 700 home).
update_control_scripts() {   # update_control_scripts <menu-basename>
    local src="$CONTROL_SOURCE_DIR"
    if [ "${MENU_RUNNING:-0}" = 1 ]; then submenu_title "⬇️  UPDATE CONTROL SCRIPTS" "$COLOR_CONFIG"; fi
    if [ ! -r "$src/common.sh" ]; then
        echo "Cannot read the repo checkout at:"
        echo "  $src"
        echo "Re-clone it somewhere $USER can read (e.g. under /opt, then"
        echo "'sudo chmod -R a+rX <dir>') and set CONTROL_SOURCE_DIR in"
        echo "  $SCRIPT_DIR/control.conf"
        return 1
    fi
    if gitq "$src" rev-parse --git-dir >/dev/null 2>&1; then
        local branch remote
        branch="$(gitq "$src" rev-parse --abbrev-ref HEAD 2>/dev/null)"
        remote="$(gitq "$src" remote get-url origin 2>/dev/null)"
        echo "Fetching $branch from ${remote:-origin} ..."
        # This checkout is only a distribution point; force it to match the
        # remote so line-ending churn or a stray edit can't block the update.
        if gitq "$src" fetch --prune origin "$branch"; then
            gitq "$src" reset --hard "origin/$branch" \
                && gitq "$src" clean -fd \
                || echo "!! reset failed - installing the files as they are on disk."
        else
            echo "!! git fetch failed - installing the files as they are on disk."
        fi
    else
        echo "!! $src is not a git checkout - installing whatever files are there."
    fi
    # $SCRIPT_DIR is owned by the server user (this menu runs as them), no sudo.
    # Copy every .sh the repo Control dir carries so new helper scripts arrive
    # without a code change here (the other role's menu file is harmless clutter).
    local f n=0
    for f in "$src"/*.sh; do
        [ -f "$f" ] || continue
        if install -m 0755 "$f" "$SCRIPT_DIR/$(basename "$f")"; then n=$((n + 1)); fi
    done
    echo "Control scripts updated from $src ($n files)"
    # Values summaries: 3-way merge against a stored baseline so template changes
    # (new keys, changed defaults, reworded comments) come through, while any key
    # the operator actually tuned keeps its value.
    local tpl dst
    mkdir -p "$SCRIPT_DIR/values"
    for tpl in "$src"/values/*.conf; do
        [ -f "$tpl" ] || continue
        dst="$SCRIPT_DIR/values/$(basename "$tpl")"
        merge_values "$tpl" "$dst" || true
    done
    # Called from inside the menu: the running process still holds the old code,
    # so re-exec straight into the new version. Called as `authmenu update` from
    # a shell: just return.
    [ "${MENU_RUNNING:-0}" = 1 ] || return 0
    echo ""
    echo "Reloading the menu ..."
    exec "$SCRIPT_DIR/$1"
}

# Records / reports the source commit that was last built, so the build menu can
# say whether a rebuild is due. Keyed per repo basename, stored next to the menu.
build_state_file() { echo "$SCRIPT_DIR/.built-commit.$(basename "$1")"; }

build_hint() {   # build_hint <repo-dir>
    local head built
    head="$(gitq "$1" rev-parse HEAD 2>/dev/null || true)"
    [ -n "$head" ] || return 0
    built=""
    if [ -f "$(build_state_file "$1")" ]; then
        built="$(tr -d '[:space:]' < "$(build_state_file "$1")" 2>/dev/null || true)"
    fi
    if [ -z "$built" ]; then
        echo -e "  ${DIM}Source @ ${head:0:9} - no build recorded yet.${RESET}"
    elif [ "$head" = "$built" ]; then
        echo -e "  ${DIM}Source @ ${head:0:9} - matches last build.${RESET}"
    else
        echo -e "  ${YELLOW}Source @ ${head:0:9} - last build was ${built:0:9}, rebuild recommended.${RESET}"
    fi
}

safe_build() {   # safe_build <build-dir> <repo-dir> <apps-build> <scripts>
    local dir="$1" repo="${2:-}" apps="${3:-all}" scripts="${4:-static}"
    require_path "$repo" || return 1
    mkdir -p "$dir" || return 1
    # No configured build tree (fresh box or after 'Clean build directory'):
    # run CMake first, same flags the installer used.
    if [ ! -f "$dir/CMakeCache.txt" ]; then
        echo "No build tree yet - running CMake configure ($apps, scripts=$scripts)..."
        (cd "$dir" && cmake "$repo" \
            -DCMAKE_INSTALL_PREFIX="$repo/env/dist" \
            -DCMAKE_BUILD_TYPE=RelWithDebInfo \
            -DAPPS_BUILD="$apps" \
            -DTOOLS_BUILD=none \
            -DSCRIPTS="$scripts" \
            -DMODULES=static) \
            || { echo "CMake configure failed."; return 1; }
    fi
    (cd "$dir" && make -j "$(nproc)" && make install) || return 1
    gitq "$repo" rev-parse HEAD 2>/dev/null > "$(build_state_file "$repo")" || true
}

# Wipe only <acore-dir>/build, after a typed confirmation. Source and Control
# scripts outside build are untouched.
clean_build() {   # clean_build <acore-dir>
    local acore="${1:-}" build
    case "$acore" in
        ''|/) echo "Invalid AzerothCore path."; return 1 ;;
        /*) ;;
        *) echo "The AzerothCore path must be absolute."; return 1 ;;
    esac
    [ -d "$acore" ] || { echo "AzerothCore directory not found: $acore"; return 1; }
    build="$acore/build"

    if [ ! -d "$build" ]; then
        mkdir -p "$build" && echo "Build directory created: $build"
        return 0
    fi

    echo "Only this directory will be cleaned:"
    echo "  $build"
    echo "Source code and Control scripts outside of build are kept."
    confirm_word CLEAN || return 0

    find "$build" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
    echo "Build directory cleaned successfully."
}

# --- auth-database access (RBAC) ----------------------------------------

# Links RBAC permission 195 to every "Two side ..." permission in the auth DB.
# The AllowTwoSide.Interaction.* flags in worldserver.conf alone do NOT enable
# cross-faction group/guild/chat; the DB permission has to be linked too.
apply_two_side_rbac() {
    mysql_auth -N -s -e "SHOW TABLES LIKE 'rbac_permissions';" 2>/dev/null | grep -q rbac_permissions \
        || { echo "rbac_permissions not found - start the authserver once so it creates the schema."; return 1; }
    mysql_auth -e "INSERT IGNORE INTO rbac_linked_permissions (id, linkedId)
                   SELECT 195, id FROM rbac_permissions WHERE name LIKE 'Two side %';" || return 1
    local n
    n="$(mysql_auth -N -s -e "SELECT COUNT(*) FROM rbac_linked_permissions WHERE id=195;")"
    echo "Cross-faction RBAC applied: permission 195 links ${n} two-side permission(s)."
    echo "Restart the worldserver (or '.reload rbac' in its console) to load it."
}

# Reads LoginDatabaseInfo (host;port;user;pass;db). The auth menu passes
# authserver.conf via $AUTH_CONF; the world menu has no $AUTH_CONF, so fall back
# to worldserver.conf ($WORLD_CONF) which carries the same line pointing at the
# auth DB.
read_login_database() { read_db_info LoginDatabaseInfo "$@"; }

# Any *DatabaseInfo line (Login/World/Character/Playerbots) into DB_HOST..DB_NAME.
# Runs before every mysql_auth query: one grep, the rest in bash (a bash read
# loop over a 4000-line worldserver.conf is far slower than the grep fork).
read_db_info() {   # read_db_info <Key> [conf]
    local key="$1" conf="${2:-}" line
    # No conf given: the first one that exists. common.sh always sets both
    # paths, so on a world-only box AUTH_CONF names a file that isn't there.
    if [ -z "$conf" ]; then
        for conf in "${AUTH_CONF:-}" "${WORLD_CONF:-}"; do [ -f "$conf" ] && break; done
    fi
    [ -f "$conf" ] || return 1
    line="$(grep -E "^[[:space:]]*${key}[[:space:]]*=" "$conf")" || true
    line="${line##*$'\n'}"; line="${line#*=}"; line="${line%%#*}"   # last match, RHS, no comment
    _trim line "$line"; line="${line#\"}"; line="${line%\"}"
    IFS=';' read -r DB_HOST DB_PORT DB_USER DB_PASS DB_NAME <<< "$line"
    [ -n "${DB_HOST:-}" ] && [ -n "${DB_PORT:-}" ] && [ -n "${DB_USER:-}" ] && [ -n "${DB_NAME:-}" ]
}

# Boot race: when the boxes restart together, the auth DB box can still be booting
# while this worldserver starts; AzerothCore tries the login DB once and exits,
# and the oneshot unit stays "active (exited)" with no server. Wait until
# LoginDatabaseInfo's host:port takes TCP, bounded below the unit's
# TimeoutStartSec (180 s). bash /dev/tcp, so no netcat needed.
wait_for_login_db() {   # wait_for_login_db [max_seconds]
    local max="${1:-150}" end waited=0
    read_login_database "${WORLD_CONF:-}" || return 0   # unknown: start as before
    end=$((SECONDS + max))
    until timeout 2 bash -c ">/dev/tcp/$DB_HOST/$DB_PORT" 2>/dev/null; do
        if [ "$waited" = 0 ]; then
            echo -e "${CYAN}⏳  Waiting for the auth DB at $DB_HOST:$DB_PORT (max ${max}s)...${RESET}"
            waited=1
        fi
        if [ "$SECONDS" -ge "$end" ]; then
            echo -e "${YELLOW}⚠️  Auth DB still unreachable after ${max}s - starting anyway.${RESET}"
            return 0
        fi
        sleep 3
    done
    [ "$waited" = 0 ] || echo -e "${GREEN}✅  Auth DB reachable.${RESET}"
}

# mysql as the user of any *DatabaseInfo line; conf as in read_db_info.
# --connect-timeout: the auth menu's realm header queries from the render path;
# an unreachable DB host would otherwise hang it for the full TCP timeout.
mysql_db() {   # mysql_db <Key> <conf-or-empty> [mysql args...]
    read_db_info "$1" "$2" || { echo "Could not read $1."; return 1; }
    MYSQL_PWD="$DB_PASS" mysql --connect-timeout=5 -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" "$DB_NAME" "${@:3}"
}
mysql_auth() { mysql_db LoginDatabaseInfo "" "$@"; }

escape_sql() { local q="'"; printf '%s' "${1//$q/$q$q}"; }   # for '...' SQL literals

# Delete one account and its account_access (GM) rows after a typed DELETE.
# Lives here, not in auth-tools.sh: a world-only box has no auth-tools but its
# menu offers the same action. Without args it asks for a name or ID first.
delete_account() {   # delete_account [<id> <name>]
    local id="${1:-}" name="${2:-}" in where row
    if [ -z "$id" ]; then
        read -rp "🔹  Account name or ID to delete: " in
        _trim in "${in^^}"
        [ -n "$in" ] || { echo -e "${RED}❌ Input must not be empty.${RESET}"; return 1; }
        if [[ "$in" =~ ^[0-9]+$ ]]; then where="id=$in"; else where="username='$(escape_sql "$in")'"; fi
        row="$(mysql_auth -N -s -e "SELECT id, username FROM account WHERE $where LIMIT 1;")" || return 1
        [ -n "$row" ] || { echo -e "${RED}❌ Account not found.${RESET}"; return 1; }
        IFS=$'\t' read -r id name <<< "$row"
    fi
    echo -e "${YELLOW}⚠️  About to delete account ${RED}[$id] $name${RESET}"
    echo -e "${YELLOW}   and every account_access (GM) row it owns.${RESET}"
    confirm_word DELETE || return 0
    if mysql_auth -e "DELETE FROM account WHERE id=$id; DELETE FROM account_access WHERE id=$id;"; then
        echo -e "${GREEN}✅ Account deleted:${RESET} [$id] $name"
    else
        echo -e "${RED}❌ Failed to delete account.${RESET}"
        return 1
    fi
}

# --- autostart unit, restart schedule, values merge / .conf editor ------

# Enable/disable a boot autostart oneshot that drives one role's menu wrapper.
# Shared by auth and world; only the unit name, description and wrapper differ.
autostart_toggle() {   # autostart_toggle <service> <description> <menu-wrapper> [after-units]
    local svc="$1" desc="$2" wrapper="$3" after="${4:-network-online.target mysql.service mysqld.service}" c state
    autostart_state state "$svc"
    submenu_title "🚀  AUTOSTART" "$COLOR_TOOLS"
    echo -e "  Service:  ${CYAN}${svc}${RESET}"
    echo -e "  Status:   ${state}"
    echo ""
    echo -e "  ${COLOR_TOOLS}[1]${RESET}  Enable autostart on boot"
    echo -e "  ${COLOR_TOOLS}[2]${RESET}  Disable autostart"
    echo -e "  ${COLOR_TOOLS}[0]${RESET}  Back"
    echo ""; menu_footer
    read -rp "🔹  Choice [0-2]: " c
    case "$c" in
        1)
            # Probe with a call the installed sudoers grant allows (daemon-reload
            # is idempotent; `systemctl --version` is not granted).
            sudo -n systemctl daemon-reload >/dev/null 2>&1 \
                || { echo "Passwordless sudo for systemctl is not set up - re-run the installer."; return 1; }
            sudo tee "/etc/systemd/system/$svc" >/dev/null <<EOF
[Unit]
Description=$desc
Wants=network-online.target
After=$after

[Service]
Type=oneshot
User=$SERVER_USER
Group=$SERVER_USER
WorkingDirectory=$ACORE_DIR
RemainAfterExit=yes
# process, not the deprecated none: nothing gets killed either way (the oneshot's
# main process has exited), ExecStop stops the server gracefully.
KillMode=process
ExecStartPre=/bin/sleep 10
ExecStart=$wrapper start
ExecStop=$wrapper stop
TimeoutStartSec=180
TimeoutStopSec=240

[Install]
WantedBy=multi-user.target
EOF
            sudo systemctl daemon-reload
            sudo systemctl enable "$svc" >/dev/null 2>&1 \
                && echo "Autostart enabled (the running server was not touched)."
            ;;
        2)
            sudo systemctl disable "$svc" 2>/dev/null || true
            sudo rm -f "/etc/systemd/system/$svc"
            sudo systemctl daemon-reload
            sudo systemctl reset-failed "$svc" 2>/dev/null || true
            echo "Autostart disabled."
            ;;
        *) echo "Nothing changed." ;;
    esac
}

# --- Restart schedule (worldserver) -----------------------------------------
# restart_times.conf : one "HH:MM;LEAD_MINUTES[;DAYS[;ANNOUNCEMENT]]" per line (LEAD =
#                      in-game warning; DAYS: empty = daily, "w:1,4" = ISO weekdays 1 Mon
#                      .. 7 Sun, "m:15" = that day of the month, 1..28; ANNOUNCEMENT: sent
#                      when the warning starts, {min} = LEAD, the rest of the line)
# restart_skip.conf  : "YYYY-MM-DD" (whole day) or "YYYY-MM-DD;HH:MM" (one slot)
# InnControl installed on this box (scripts at /opt/<dir>/, config/ next to
# them): use its schedule files, so this menu, InnControl's menu and the web
# panel all edit one plan. Same format, same scheduler unit name.
if [ -z "${RESTART_TIMES_CONF:-}" ]; then
    for _ic in /opt/*/20_restart_schedule.sh; do
        [ -f "${_ic%/*}/config/world_paths.conf" ] || continue
        RESTART_TIMES_CONF="${_ic%/*}/config/restart_times.conf"
        RESTART_SKIP_CONF="${_ic%/*}/config/restart_skip.conf"
        break
    done
    unset _ic
fi
RESTART_TIMES_CONF="${RESTART_TIMES_CONF:-${SCRIPT_DIR:-.}/restart_times.conf}"
RESTART_SKIP_CONF="${RESTART_SKIP_CONF:-${SCRIPT_DIR:-.}/restart_skip.conf}"
# Epoch of the slot whose `server shutdown` the runner has already sent.
RESTART_ARMED="${SCRIPT_DIR:-.}/.restart-armed"

restart_is_skipped() {   # restart_is_skipped <YYYY-MM-DD> <HH:MM>
    local d="$1" t="$2" ed et
    [ -s "$RESTART_SKIP_CONF" ] || return 1
    while IFS=';' read -r ed et || [ -n "$ed" ]; do
        _trim ed "$ed"; _trim et "$et"
        [ -n "$ed" ] || continue
        [ "${ed#\#}" = "$ed" ] || continue
        [ "$ed" = "$d" ] || continue
        [ -z "$et" ] && return 0
        [ "$et" = "$t" ] && return 0
    done < "$RESTART_SKIP_CONF"
    return 1
}

RESTART_DAYS_RE='^(w:[1-7](,[1-7])*|m:([1-9]|1[0-9]|2[0-8]))?$'

restart_day_ok() {   # restart_day_ok <DAYS> <epoch at noon of the day>
    local wd md
    case "$1" in
        "") return 0 ;;
        w:*) printf -v wd '%(%u)T' "$2"; [[ ",${1#w:}," == *",$wd,"* ]] ;;
        m:*) printf -v md '%(%d)T' "$2"; [ "$((10#$md))" -eq "${1#m:}" ] ;;
        *) return 1 ;;
    esac
}

# Echoes "EPOCH;HH:MM;LEAD;ANNOUNCEMENT" of the soonest non-skipped restart, or nothing.
restart_next() {
    [ -s "$RESTART_TIMES_CONF" ] || return 1
    local now="$EPOCHSECONDS" noon next=0 nt="" nl="" nm="" t l w m day dd ce
    # Calendar days via bash's printf %()T from today's noon: +/-1h of DST
    # shift never crosses midnight from there. Only the slot epoch needs date.
    noon="$(date -d 'today 12:00' +%s)"
    while IFS=';' read -r t l w m || [ -n "$t" ]; do
        _trim t "$t"; _trim l "$l"; _trim w "$w"; _trim m "$m"
        [[ "$t" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || continue
        [[ "$l" =~ ^[0-9]+$ ]] || continue
        [[ "$w" =~ $RESTART_DAYS_RE ]] || continue
        for ((day = 0; day <= 60; day++)); do
            restart_day_ok "$w" $((noon + day * 86400)) || continue
            printf -v dd '%(%Y-%m-%d)T' $((noon + day * 86400))
            ce="$(date -d "$dd $t" +%s 2>/dev/null)" || continue
            [ "$ce" -le "$now" ] && continue
            restart_is_skipped "$dd" "$t" && continue
            if [ "$next" -eq 0 ] || [ "$ce" -lt "$next" ]; then next="$ce"; nt="$t"; nl="$l"; nm="$m"; fi
            break
        done
    done < "$RESTART_TIMES_CONF"
    [ "$next" -eq 0 ] && return 1
    printf '%s;%s;%s;%s\n' "$next" "$nt" "$nl" "$nm"
}

# The RHS of a "key = value" line: everything after the first '=', with a
# trailing " # comment" and surrounding whitespace stripped (space-guarded so a
# '#' inside a quoted value survives).
_val_of() { local _vo="${2#*=}"; _trim "$1" "${_vo%%[[:space:]]#*}"; }   # _val_of <var> <line>

# Strip surrounding whitespace into <var>. No subshell: these run per line.
_trim() {   # _trim <var> <string>
    local _ts="$2"
    _ts="${_ts#"${_ts%%[![:space:]]*}"}"
    _ts="${_ts%"${_ts##*[![:space:]]}"}"
    printf -v "$1" '%s' "$_ts"
}

# key -> "x<value>" for every "key = value" line of <file>, last one wins. The
# "x" marks presence, so a key with an empty value still counts as set.
_load_values() {   # _load_values <assoc-name> <file>
    local -n _lv="$1"
    local line k v
    [ -f "$2" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in ''|\#*) continue ;; esac
        [[ "$line" == *=* ]] || continue
        _trim k "${line%%=*}"; [ -n "$k" ] || continue
        _val_of v "$line"; _lv[$k]="x$v"
    done < "$2"
}

# 3-way merge: <template> is authoritative for layout, comments and defaults;
# <dst> keeps the operator's value for any key they changed away from the
# baseline (<dst>.base, the template as it was at the last merge). New keys
# appear, retired keys vanish, operator-added extras are kept at the end.
merge_values() {   # merge_values <template> <dst>
    local tpl="$1" dst="$2" base="${2}.base" out="" line key tval bval dval kept=0 extra=0
    local -A bv=() dv=() tk=()
    if [ ! -f "$dst" ]; then
        install -m 0644 "$tpl" "$dst"; cp "$tpl" "$base"
        echo "  + $(basename "$dst") (new)"; return 0
    fi
    _load_values bv "$base"
    _load_values dv "$dst"
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            ''|\#*) out+="$line"$'\n'; continue ;;
        esac
        _trim key "${line%%=*}"
        [ -n "$key" ] || { out+="$line"$'\n'; continue; }
        [[ "$line" == *=* ]] && tk[$key]=1
        dval="${dv[$key]:-}"
        if [ -z "$dval" ]; then
            out+="$line"$'\n'                               # brand-new key
            continue
        fi
        _val_of tval "$line"
        dval="${dval#x}"; bval="${bv[$key]:-}"; bval="${bval#x}"
        if [ "$dval" = "$bval" ] || [ "$dval" = "$tval" ]; then
            out+="$line"$'\n'                               # untouched -> take template
        else
            out+="$key = $dval"$'\n'                        # operator-tuned -> keep value
            kept=$((kept + 1))
        fi
    done < "$tpl"
    # Operator-added keys (in neither template nor baseline): keep them at the
    # end. A key the baseline had but the template dropped is retired: gone.
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in ''|\#*) continue ;; esac
        _trim key "${line%%=*}"
        [ -n "$key" ] || continue
        if [ -z "${tk[$key]:-}" ] && [ -z "${bv[$key]:-}" ]; then
            if [ "$extra" -eq 0 ]; then out+=$'\n# --- keys not in the template ---\n'; fi
            out+="$line"$'\n'; extra=$((extra + 1))
        fi
    done < "$dst"
    printf '%s' "$out" > "$dst"
    cp "$tpl" "$base"
    local more=""; [ "$extra" -gt 0 ] && more=", $extra extra"
    echo "  ~ $(basename "$dst") merged (kept $kept operator value(s)$more)"
    return 0
}

# Apply a flat "key = value" summary into a real .conf: every key that already
# exists in the target is replaced in place, unknown keys are reported and
# skipped. A timestamped backup of the target is written first.
# One pass: the target is read once into an array with a key -> line-numbers
# index, patched in memory and written once (was a grep + sed -i per key).
apply_values() {
    local values="$1" target="$2" backup key value alt i l changed=0
    local -a lines
    local -A idx=()
    require_path "$values" || return 1
    require_path "$target" || return 1

    backup="${target}.bak.$(date +%Y%m%d-%H%M%S)"
    cp "$target" "$backup" || { echo "Backup failed."; return 1; }
    echo -e "${DIM}Backup: $backup${RESET}"
    echo ""

    # Lines of the form "Key = ..." starting at column 0 (commented-out or
    # indented lines are not settings the server reads).
    mapfile -t lines < "$target"
    for i in "${!lines[@]}"; do
        l="${lines[i]}"
        [[ "$l" =~ ^([^[:space:]=#]+)[[:space:]]*= ]] && idx[${BASH_REMATCH[1]}]+=" $i"
    done

    # _trim / _val_of also strip a CRLF summary's trailing \r.
    while IFS='=' read -r key value || [ -n "$key" ]; do
        _trim key "$key"
        [[ -z "$key" || "$key" == \#* ]] && continue
        # Value is written verbatim: the summary file is the source of truth for
        # quoting. Only strip a trailing " # comment" (space-guarded so a '#'
        # inside a quoted value or password survives) and surrounding whitespace.
        _val_of value "=$value"
        # Guard against applying an unedited summary: the shipped *DatabaseInfo
        # lines carry a literal "password" placeholder, and writing that over a
        # working config silently breaks every DB connection.
        case "$value" in
            *";password;"*|*";CHANGEME;"*|'"password"'|password|CHANGEME)
                echo -e "  ${YELLOW}– skipped (edit the summary first, still a placeholder):${RESET} $key"
                continue ;;
        esac
        # mod-playerbots renamed AiPlayerbot.* to Playerbots.*. A key missing
        # under the summary's prefix is tried under the other one, so one
        # summary patches both an old and a current module.
        if [ -z "${idx[$key]:-}" ]; then
            case "$key" in
                AiPlayerbot.*) alt="Playerbots.${key#AiPlayerbot.}" ;;
                Playerbots.*)  alt="AiPlayerbot.${key#Playerbots.}" ;;
                *)             alt="" ;;
            esac
            if [ -n "$alt" ] && [ -n "${idx[$alt]:-}" ]; then key="$alt"; fi
        fi
        if [ -n "${idx[$key]:-}" ]; then
            for i in ${idx[$key]}; do lines[i]="$key = $value"; done
            changed=1
            echo -e "  ${GREEN}✓${RESET} $key = $value"
        else
            echo -e "  ${YELLOW}– skipped (not in target):${RESET} $key"
        fi
    done < "$values"
    if [ "$changed" = 1 ]; then printf '%s\n' "${lines[@]}" > "$target"; fi
    echo ""
    echo -e "${GREEN}$target updated.${RESET}"
    echo "Changes apply on the next server restart."
}

# Build submenu, shared by both roles.
build_menu() {   # build_menu <pull-label> <apps-build> <scripts> <pull-command...>
    local label="$1" apps="$2" scripts="$3" choice
    shift 3
    while true; do
        submenu_title "🛠  BUILD TOOLS" "$COLOR_BUILD"
        build_hint "$ACORE_DIR"
        echo ""
        echo -e "  ${COLOR_BUILD}[1]${RESET}  $label"
        echo -e "  ${COLOR_BUILD}[2]${RESET}  Build and install"
        echo -e "  ${COLOR_BUILD}[3]${RESET}  Clean build directory"
        echo -e "  ${COLOR_BUILD}[0]${RESET}  Back"
        echo ""; menu_footer
        read -rp "🔹  Choice [0-3]: " choice
        case "$choice" in
            1) run_step "$@" ;;
            2) run_step safe_build "$ACORE_DIR/build" "$ACORE_DIR" "$apps" "$scripts" ;;
            3) run_step clean_build "$ACORE_DIR" ;;
            0) return ;;
            *) echo "Invalid option."; sleep 1 ;;
        esac
    done
}

# Pick and edit any .conf under the AzerothCore etc tree (worldserver.conf plus
# every module conf), including plugins added later that ship their own conf.
edit_any_conf() {
    local dir="$ACORE_DIR/env/dist/etc" files sel i=1 f
    mapfile -t files < <(find "$dir" -maxdepth 2 -name '*.conf' ! -name '*.conf.dist' 2>/dev/null | sort)
    [ "${#files[@]}" -gt 0 ] || { echo "No .conf files found under $dir"; return 1; }
    for f in "${files[@]}"; do printf '  %2d) %s\n' "$i" "${f#"$dir"/}"; i=$((i + 1)); done
    read -rp "Choice [1-${#files[@]}]: " sel
    [[ "$sel" =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le "${#files[@]}" ] || { echo "Invalid choice."; return 1; }
    "${EDITOR:-nano}" "${files[$((sel - 1))]}"
}
