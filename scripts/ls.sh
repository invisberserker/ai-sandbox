#!/usr/bin/env bash
# =============================================================================
# ls.sh — project tree, live sandbox states, posture badges, and optional stats
# =============================================================================
# Usage:
#   box ls [--stats] [VM]
# =============================================================================
set -euo pipefail

usage() {
    cat <<'EOF'
usage:
  box ls [--stats] [VM]

options:
      --stats       include live CPU/RAM usage, per-flavor volume sizes, and VM disk
      --vm <name>   target VM name (default from $VM_NAME / .just.env / ai-box)
  -h, --help        show this help
EOF
}

default_vm="${1:?usage: ls.sh <default_vm> <webui_port> <repo_dir> [args...]}"
webui_port="${2:?usage: ls.sh <default_vm> <webui_port> <repo_dir> [args...]}"
repo_dir="${3:?usage: ls.sh <default_vm> <webui_port> <repo_dir> [args...]}"
shift 3

vm="$default_vm"
stats=0
vm_set=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --stats)
            stats=1
            shift
            ;;
        --vm)
            [ "$#" -ge 2 ] || { echo "missing value after --vm" >&2; exit 1; }
            vm="$2"
            vm_set=1
            shift 2
            ;;
        --vm=*)
            vm="${1#--vm=}"
            vm_set=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "unknown flag '$1' (try: box ls --help)" >&2
            exit 1
            ;;
        *)
            if [ "$vm_set" = 1 ]; then
                echo "unexpected argument '$1'" >&2
                exit 1
            fi
            vm="$1"
            vm_set=1
            shift
            ;;
    esac
done

[[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }

root="${AI_PROJECTS_DIR:-$HOME/ai-projects}"
cfg_root="${AI_SANDBOX_CFG_ROOT:-$HOME/.config/ai-sandbox-projects}"

dirs=""
if [ -d "$root" ]; then
    dirs="$(find -L "$root" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | LC_ALL=C sort)"
fi

# ANSI color/links only on a TTY, and NO_COLOR always wins.
color=0
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then color=1; fi
if [ "$color" = 1 ]; then
    bold=$'\033[1m'; dc=$'\033[2m'; rc=$'\033[0m'
    gc=$'\033[32m'; yc=$'\033[33m'; cc=$'\033[36m'
else
    bold=""; dc=""; rc=""; gc=""; yc=""; cc=""
fi

cols="${COLUMNS:-}"
if [ -t 1 ]; then
    tc="$(tput cols 2>/dev/null || true)"
    if [ -n "$tc" ]; then cols="$tc"; fi
fi
case "$cols" in ''|*[!0-9]*) cols=80 ;; esac
if [ "$cols" -lt 30 ]; then cols=30; fi

# Display-column grid for the tree: flavor labels start at 7, state glyphs and
# child content at 20, hint/command text at 33. Keep the row formats in sync.
note_row() { # <cbar> <message> <command>
    local cbar="$1" msg="$2" cmd="$3" pad
    pad=$(( 29 - ${#msg} ))
    if [ "$pad" -lt 1 ]; then pad=1; fi
    printf '%s%s%s%s\n' "${dc}${cbar}${rc}" "${dc}${msg}${rc}" "$(printf '%*s' "$pad" '')" "$cmd"
}

env_value() {
    [ -f "$1" ] || return 0
    sed -n "s/^$2=//p" "$1" | tail -1 \
      | sed 's/[[:space:]]*#.*$//; s/^[[:space:]]*//; s/[[:space:]]*$//'
}

flavor_label() { # <suffix-or-name> -> explicit harness name shown in the tree
    case "${1#-}" in
        oc|opencode)      printf 'opencode' ;;
        dsh|deepseek)     printf 'deepseek' ;;
        ch|chamber)       printf 'chamber' ;;
        pi)               printf 'pi' ;;
        clean|whiteboard) printf 'clean' ;;
        *)                printf '%s' "${1#-}" ;;
    esac
}

posture_badges() { # <cfg_file> -> echoes token list if any non-default settings
    local cf="$1"
    local -a b=()
    [ -f "$cf" ] || return 0

    local gp ports pstart pend tag oc ds pgm mask df
    df="$(env_value "$cf" DEFAULT_FLAVOR)"
    if [ -n "${df:-}" ]; then
        b+=("default:$(flavor_label "$df")")
    fi

    gp="$(env_value "$cf" SANDBOX_ALLOW_GIT_PUSH)"
    [ "$gp" = "1" ] && b+=("git-push")

    ports="$(env_value "$cf" SANDBOX_PORTS)"
    if [ "$ports" = "1" ]; then
        pstart="$(env_value "$cf" PORT_BASE)"
        pend="$(env_value "$cf" PORT_BASE_END)"
        if [ -n "${pstart:-}" ] && [ -n "${pend:-}" ]; then
            b+=("ports:${pstart}-${pend}")
        elif [ -n "${pstart:-}" ]; then
            b+=("ports:${pstart}+")
        else
            b+=("ports:on")
        fi
    fi

    tag="$(env_value "$cf" IMAGE_TAG)"
    [ -n "${tag:-}" ] && b+=("tag:${tag}")

    oc="$(env_value "$cf" ALLOW_OPENCODE_GO)"
    [ "${oc:-1}" = "0" ] && b+=("no-opencode-go")

    ds="$(env_value "$cf" ALLOW_DEEPSEEK)"
    [ "${ds:-1}" = "0" ] && b+=("no-deepseek")

    pgm="$(env_value "$cf" SANDBOX_PROTECT_GIT_META)"
    [ "${pgm:-1}" = "0" ] && b+=("hooks-rw")

    mask="$(env_value "$cf" SANDBOX_MASK)"
    if [ "${mask:-}" = "none" ] || [ "${mask:-}" = "0" ]; then
        b+=("unmasked")
    fi

    if [ "${#b[@]}" -gt 0 ]; then
        local IFS=' '
        printf '%s' "${b[*]}"
    fi
    return 0
}

if [ -z "$dirs" ]; then
    echo "~/ai-projects — 0 projects"
    echo
    msg="no projects yet"
    pad=$(( 30 - ${#msg} ))
    if [ "$pad" -lt 1 ]; then pad=1; fi
    printf '  %s%s%s\n' "${dc}${msg}${rc}" "$(printf '%*s' "$pad" '')" "box new my-project"
    exit 0
fi

# One VM roundtrip.
vm_ok=0; vm_out=""
if [ "$stats" = 1 ]; then
    if vm_out="$(limactl shell "$vm" -- bash -lc '
        echo "==ps=="
        docker ps | tail -n +2 | awk "{print \$NF}"
        echo "==vol=="
        docker volume ls -q
        echo "==relay=="
        docker ps --filter label=ai-sandbox.relay --format "{{.Names}} {{.Label \"ai-sandbox.target\"}}"
        echo "==stats=="
        docker stats --no-stream --format "{{.Name}}|{{.CPUPerc}}|{{.MemUsage}}" 2>/dev/null || true
        echo "==vsize=="
        docker system df -v --format "{{json .}}" 2>/dev/null | jq -r ".Volumes[]? | \"\(.Name)|\(.Size)\"" 2>/dev/null || true
        echo "==disk=="
        df -h / | awk "NR==2{print \$3 \" / \" \$2 \" (\" \$5 \")\"}"
      ' 2>/dev/null)"; then vm_ok=1; fi
else
    if vm_out="$(limactl shell "$vm" -- bash -lc '
        echo "==ps=="
        docker ps | tail -n +2 | awk "{print \$NF}"
        echo "==vol=="
        docker volume ls -q
        echo "==relay=="
        docker ps --filter label=ai-sandbox.relay --format "{{.Names}} {{.Label \"ai-sandbox.target\"}}"
      ' 2>/dev/null)"; then vm_ok=1; fi
fi

running=""; volumes=""; relaymap=""; cstats=""; vsizes=""; vmdisk=""
if [ "$vm_ok" = 1 ]; then
    running="$(printf '%s\n' "$vm_out" | sed -n '/^==ps==$/,/^==vol==$/p' | sed '1d;$d')"
    volumes="$(printf '%s\n' "$vm_out" | sed -n '/^==vol==$/,/^==relay==$/p' | sed '1d;$d')"
    if [ "$stats" = 1 ]; then
        relaymap="$(printf '%s\n' "$vm_out" | sed -n '/^==relay==$/,/^==stats==$/p' | sed '1d;$d')"
        cstats="$(printf '%s\n' "$vm_out" | sed -n '/^==stats==$/,/^==vsize==$/p' | sed '1d;$d')"
        vsizes="$(printf '%s\n' "$vm_out" | sed -n '/^==vsize==$/,/^==disk==$/p' | sed '1d;$d')"
        vmdisk="$(printf '%s\n' "$vm_out" | sed -n '/^==disk==$/,$p' | sed '1d' | head -1)"
    else
        relaymap="$(printf '%s\n' "$vm_out" | sed -n '/^==relay==$/,$p' | sed '1d')"
    fi
fi

have() { printf '%s\n' "$1" | grep -qxF -- "$2" 2>/dev/null; }
state_for() { # <flavor-name> — sets state/glyph/scolor/hint/cname
    state="stopped"; glyph="○"; scolor="$dc"; hint="box up $1"; cname=""
    if printf '%s\n' "$running" | grep -qxF -- "$1-agent-1" 2>/dev/null; then
        state="up"; glyph="●"; scolor="$gc"; hint="box attach $1"; cname="$1-agent-1"
    else
        cname="$(printf '%s\n' "$running" | grep -E -- "^$1-agent-run-" | head -1 || true)"
        if [ -n "$cname" ]; then
            state="shell"; glyph="◐"; scolor="$yc"; hint="one-off session"
        fi
    fi
}

flavor_vol_total() { # <fname> -> human total across ${fname}_* volumes
    local fname="$1"
    [ -n "$vsizes" ] || return 0
    printf '%s\n' "$vsizes" | awk -F'|' -v prefix="${fname}_" '
        BEGIN { sum = 0; found = 0 }
        index($1, prefix) == 1 {
            s = $2
            if (match(s, /^[0-9]+(\.[0-9]+)?/)) {
                val = substr(s, RSTART, RLENGTH) + 0
                unit = substr(s, RSTART + RLENGTH)
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", unit)
                mult = 1
                if (unit == "kB" || unit == "KB") mult = 1000
                else if (unit == "KiB") mult = 1024
                else if (unit == "MB") mult = 1000 * 1000
                else if (unit == "MiB") mult = 1024 * 1024
                else if (unit == "GB") mult = 1000 * 1000 * 1000
                else if (unit == "GiB") mult = 1024 * 1024 * 1024
                else if (unit == "TB") mult = 1000 * 1000 * 1000 * 1000
                else if (unit == "TiB") mult = 1024 * 1024 * 1024 * 1024
                sum += val * mult
                found = 1
            }
        }
        END {
            if (!found) exit 0
            if (sum >= 1000000000) printf "%.1fGB", sum / 1000000000
            else if (sum >= 1000000) printf "%.1fMB", sum / 1000000
            else if (sum >= 1000) printf "%.0fkB", sum / 1000
            else printf "%.0fB", sum
        }
    '
}

flavor_stats_line() { # <fname> <cname>
    local fname="$1" cn="$2" cpu="" mem="" vtot=""
    local -a parts=()
    if [ -n "$cn" ] && [ -n "$cstats" ]; then
        local row
        row="$(printf '%s\n' "$cstats" | awk -F'|' -v n="$cn" '$1 == n {print $0; exit}')"
        if [ -n "$row" ]; then
            cpu="$(printf '%s' "$row" | cut -d'|' -f2)"
            mem="$(printf '%s' "$row" | cut -d'|' -f3)"
            [ -n "$cpu" ] && parts+=("cpu ${cpu}")
            [ -n "$mem" ] && parts+=("mem ${mem}")
        fi
    fi
    vtot="$(flavor_vol_total "$fname")"
    [ -n "$vtot" ] && parts+=("vols ${vtot}")
    if [ "${#parts[@]}" -gt 0 ]; then
        printf '%s' "$(printf '%s  ' "${parts[@]}" | sed 's/  $//')"
    fi
    return 0
}

n_up=0; n_shell=0; n_stopped=0
if [ "$vm_ok" = 1 ]; then
    while IFS= read -r d; do
        pname="${d##*/}"
        [ -f "$cfg_root/$pname/.sandbox.env" ] || continue
        for f in "-oc" "-dsh" "-ch" "-pi" "-clean"; do
            fname="${pname}${f}"
            if have "$volumes" "${fname}_inner-docker-data"; then
                state_for "$fname"
                case "$state" in
                    up)    n_up=$(( n_up + 1 )) ;;
                    shell) n_shell=$(( n_shell + 1 )) ;;
                    *)     n_stopped=$(( n_stopped + 1 )) ;;
                esac
            fi
        done
    done < <(printf '%s\n' "$dirs")
fi
summary=""
if [ "$vm_ok" = 1 ] && [ $(( n_up + n_shell + n_stopped )) -gt 0 ]; then
    if [ $(( n_up + n_shell )) -gt 0 ]; then
        summary=" (${gc}${n_up} up${rc}"
        if [ "$n_shell" -gt 0 ]; then summary="${summary}${dc},${rc} ${yc}${n_shell} shell${rc}"; fi
        summary="${summary}${dc})${rc}"
    else
        summary=" ${dc}(${n_stopped} stopped)${rc}"
    fi
fi

n="$(printf '%s\n' "$dirs" | wc -l | tr -d ' ')"
disk_hdr=""
if [ "$stats" = 1 ] && [ -n "$vmdisk" ]; then
    disk_hdr="  ${dc}VM disk ${vmdisk}${rc}"
fi
echo "~/ai-projects — ${n} project$( [ "$n" = 1 ] || echo s )${summary}${disk_hdr}"
if [ "$vm_ok" != 1 ]; then
    vm_hint="box vm-up"
    if [ "$vm" != "$default_vm" ]; then vm_hint="box vm-up $vm"; fi
    printf '%s\n' "${yc}! VM '$vm' is not running — flavors/states hidden (start: ${vm_hint})${rc}"
fi
echo

indent15="$(printf '%*s' 15 '')"
saw_relays=0
saw_shared=0
last="$(printf '%s\n' "$dirs" | tail -1)"
while IFS= read -r d; do
    name="${d##*/}"
    cfg_file="$cfg_root/$name/.sandbox.env"
    if [ "$d" = "$last" ]; then g1="└─"; cbar="   "; else g1="├─"; cbar="│  "; fi
    mark=""
    mark_len=0
    if [ "$d" = "$repo_dir" ]; then
        mark="  ${dc}(this repo)${rc}"
        mark_len=13
    fi
    badge_tokens=""
    if [ -f "$cfg_file" ]; then
        badge_tokens="$(posture_badges "$cfg_file")"
    fi
    # Keep badges inline when they fit; otherwise wrap them under the project.
    badge_text=""
    badge_inline=""
    badge_wrap=0
    if [ -n "$badge_tokens" ]; then
        badge_text="[${badge_tokens}]"
        if [ $(( 3 + ${#name} + mark_len + 2 + ${#badge_text} )) -le "$cols" ]; then
            badge_inline="  ${yc}${badge_text}${rc}"
        else
            badge_wrap=1
        fi
    fi
    printf '%s %s%s%s\n' "${dc}${g1}${rc}" "${bold}${name}${rc}" "$mark" "$badge_inline"
    if [ "$badge_wrap" = 1 ]; then
        bprefix="${dc}${cbar}${rc}${yc}["
        bcont="${dc}${cbar}${rc} ${yc}"
        max=$(( cols - 5 ))
        bline=""
        for tok in $badge_tokens; do
            if [ -z "$bline" ]; then
                bline="$tok"
            elif [ $(( ${#bline} + 1 + ${#tok} )) -le "$max" ]; then
                bline="${bline} ${tok}"
            else
                printf '%s%s%s\n' "$bprefix" "$bline" "$rc"
                bprefix="$bcont"
                bline="$tok"
            fi
        done
        if [ -n "$bline" ]; then
            printf '%s%s]%s\n' "$bprefix" "$bline" "$rc"
        fi
    fi
    if [ ! -f "$cfg_file" ]; then
        if [ -f "$d/.sandbox.env" ]; then
            note_row "$cbar" "legacy config" "box new ${name}"
        else
            note_row "$cbar" "no config" "box new ${name}"
        fi
        continue
    fi
    if [ "$vm_ok" != 1 ]; then continue; fi

    shared_dir="$cfg_root/$name/shared"
    shared_items=""
    if [ -d "$shared_dir" ]; then
        shared_items="$(find "$shared_dir" -mindepth 1 -maxdepth 1 ! -name '.*' 2>/dev/null | LC_ALL=C sort | while IFS= read -r sp; do
            [ -n "$sp" ] || continue
            sb="${sp##*/}"
            if [ -d "$sp" ]; then printf '%s/\n' "$sb"; else printf '%s\n' "$sb"; fi
        done | tr '\n' ' ' | sed 's/ *$//' || true)"
    fi

    used=0
    for f in "-oc" "-dsh" "-ch" "-pi" "-clean"; do
        label="$(flavor_label "$f")"
        fname="${name}${f}"
        if ! have "$volumes" "${fname}_inner-docker-data"; then continue; fi
        used=1

        later=""
        case "$f" in
            "-oc")    for g in -dsh -ch -pi -clean; do if have "$volumes" "${name}${g}_inner-docker-data"; then later=1; fi; done ;;
            "-dsh")   for g in -ch -pi -clean; do if have "$volumes" "${name}${g}_inner-docker-data"; then later=1; fi; done ;;
            "-ch")    for g in -pi -clean; do if have "$volumes" "${name}${g}_inner-docker-data"; then later=1; fi; done ;;
            "-pi")    if have "$volumes" "${name}-clean_inner-docker-data"; then later=1; fi ;;
        esac
        if [ -n "$shared_items" ]; then later=1; fi
        if [ -n "$later" ]; then cg="├─"; vbar="│"; else cg="└─"; vbar=" "; fi

        state_for "$fname"
        state_pad="$(printf '%-7s' "$state")"
        status="${scolor}${glyph} ${state_pad}${rc}"
        printf '%s %-10s   %s    %s\n' "${dc}${cbar}${cg}${rc}" "$label" "$status" "$hint"

        weburl=""
        case "$f" in
            -dsh|-ch)
                weburl="http://${fname}.localhost:${webui_port}"
                ;;
        esac
        relays="$(printf '%s\n' "$relaymap" | awk -v p="${fname}-expose-" '
            index($1, p) == 1 {
                h = $1; sub(".*-expose-", "", h)
                t = $2; sub("^agent:", "", t)
                if (t == "") t = h
                printf "%s:%s\n", h, t
            }' 2>/dev/null | sort -n | tr '\n' ' ' | sed 's/ *$//' || true)"

        sline_stats=""
        if [ "$stats" = 1 ]; then
            sline_stats="$(flavor_stats_line "$fname" "$cname")"
        fi

        if [ -n "$weburl" ] || [ -n "$relays" ] || [ -n "$sline_stats" ]; then
            if [ -n "$weburl" ]; then
                if [ -n "$relays" ] || [ -n "$sline_stats" ]; then wconn="├─"; else wconn="└─"; fi
                if [ "$color" = 1 ]; then
                    if [ "$state" = "up" ]; then
                        osc_open=$'\033]8;;'"${weburl}"$'\033\\'
                        osc_close=$'\033]8;;\033\\'
                        url_style="${cc}${osc_open}${weburl}${osc_close}${rc}"
                    else
                        url_style="${dc}${weburl}${rc}"
                    fi
                else
                    url_style="$weburl"
                fi
                printf '%s  %s %s    %s\n' \
                    "${dc}${cbar}${vbar}${rc}" "${dc}${wconn}${rc}" "${dc}web UI${rc}" "$url_style"
            fi
            if [ -n "$relays" ]; then
                if [ -n "$sline_stats" ]; then rconn="├─"; else rconn="└─"; fi
                rprefix="${dc}${cbar}${vbar}${rc}  ${dc}${rconn}${rc} ${dc}relays${rc}    "
                rcont="${dc}${cbar}${vbar}${rc}${indent15}"
                max=$(( cols - 19 ))
                rline=""
                for tok in $relays; do
                    if [ -z "$rline" ]; then
                        rline="$tok"
                    elif [ $(( ${#rline} + 2 + ${#tok} )) -le "$max" ]; then
                        rline="${rline}  ${tok}"
                    else
                        printf '%s%s\n' "$rprefix" "$rline"
                        rprefix="$rcont"
                        rline="$tok"
                    fi
                done
                if [ -n "$rline" ]; then printf '%s%s\n' "$rprefix" "$rline"; fi
                saw_relays=1
            fi
            if [ -n "$sline_stats" ]; then
                printf '%s  %s %s     %s\n' \
                    "${dc}${cbar}${vbar}${rc}" "${dc}└─${rc}" "${dc}stats${rc}" "${dc}${sline_stats}${rc}"
            fi
        fi
    done
    if [ "$used" = 0 ]; then
        if [ -n "$shared_items" ]; then
            printf '%s %s          %s\n' "${dc}${cbar}├─${rc}" "${dc}no sandboxes yet${rc}" "box up ${name}"
        else
            note_row "$cbar" "no sandboxes yet" "box up ${name}"
        fi
    fi
    if [ -n "$shared_items" ]; then
        sprefix="${dc}${cbar}└─${rc} ${dc}shared${rc}       "
        scont="${dc}${cbar}${rc} ${indent15}"
        max=$(( cols - 19 ))
        sline=""
        for tok in $shared_items; do
            if [ -z "$sline" ]; then
                sline="$tok"
            elif [ $(( ${#sline} + 2 + ${#tok} )) -le "$max" ]; then
                sline="${sline}  ${tok}"
            else
                printf '%s%s\n' "$sprefix" "$sline"
                sprefix="$scont"
                sline="$tok"
            fi
        done
        if [ -n "$sline" ]; then printf '%s%s\n' "$sprefix" "$sline"; fi
        saw_shared=1
    fi
done < <(printf '%s\n' "$dirs")

if [ "$vm_ok" = 1 ]; then
    echo
    printf '%s\n' "${gc}● up${rc}   ${yc}◐ one-off shell${rc}   ${dc}○ stopped (volumes kept)${rc}"
    if [ "$saw_relays" = 1 ]; then
        printf '%s\n' "${dc}relays = Mac → sandbox${rc}"
    fi
    if [ "$saw_shared" = 1 ]; then
        printf '%s\n' "${dc}shared = Mac → /mnt/shared-ro (ro)${rc}"
    fi
fi

stale_cfgs=""
if [ -d "$cfg_root" ]; then
    while IFS= read -r cd_path; do
        cname="${cd_path##*/}"
        [ -d "$root/$cname" ] || stale_cfgs="${stale_cfgs:+${stale_cfgs}, }${cname}"
    done < <(find "$cfg_root" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | LC_ALL=C sort)
fi
if [ -n "$stale_cfgs" ]; then
    echo
    printf '%s\n' "${dc}stale config (no project dir): ${stale_cfgs} — rm -rf ~/.config/ai-sandbox-projects/<name>${rc}"
fi
