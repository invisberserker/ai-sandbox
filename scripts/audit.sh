#!/usr/bin/env bash
# =============================================================================
# audit.sh — inspect or stream /var/log/ai-gateway/access.log from the Mac
# =============================================================================
# Usage:
#   audit.sh <default_vm> [project] [-f|--follow] [-n N|--tail N]
#            [--denied] [--summary] [--raw] [--vm VM]
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_DIR="$(cd -P "$SCRIPT_DIR/.." && pwd -P)"

usage() {
    cat <<'EOF'
usage:
  box audit [project|.] [options]

options:
  -f, --follow          stream live gateway audit entries (like kubectl logs -f)
  -n, --tail <N|all>    show last N matching entries (default: 50)
      --denied          only show 401/403 or denied entries
      --notify          (with -f) trigger macOS notification on 401/403/denied
      --summary         summarize counts, req/h, p50/p95 latency, and bytes
      --raw             print raw filtered JSON log lines
      --vm <name>       target VM name (default from $VM_NAME / .just.env / ai-box)
  -h, --help            show this help
EOF
}

vm="${1:?usage: audit.sh <default_vm> [args...]}"
shift

follow=0
lines="50"
denied=0
notify=0
summary=0
raw=0
proj=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        -f|--follow)
            follow=1
            shift
            ;;
        -n|--tail)
            [ "$#" -ge 2 ] || { echo "missing value after $1" >&2; exit 1; }
            lines="$2"
            shift 2
            ;;
        --tail=*)
            lines="${1#--tail=}"
            shift
            ;;
        -n*)
            val="${1#-n}"
            [ -n "$val" ] || { echo "missing value after -n" >&2; exit 1; }
            lines="$val"
            shift
            ;;
        --denied)
            denied=1
            shift
            ;;
        --notify)
            notify=1
            shift
            ;;
        --summary)
            summary=1
            shift
            ;;
        --raw)
            raw=1
            shift
            ;;
        --vm)
            [ "$#" -ge 2 ] || { echo "missing value after --vm" >&2; exit 1; }
            vm="$2"
            shift 2
            ;;
        --vm=*)
            vm="${1#--vm=}"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "unknown flag '$1' (try: box audit --help)" >&2
            exit 1
            ;;
        *)
            if [ -n "$proj" ]; then
                echo "unexpected argument '$1' (already filtering project '$proj')" >&2
                exit 1
            fi
            proj="$1"
            shift
            ;;
    esac
done

[[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }

if [ -n "$proj" ]; then
    if [ "$proj" = "." ]; then
        proj="$(bash "$SCRIPT_DIR/resolve-project.sh" --repo-dir "$REPO_DIR")"
    fi
    case "$proj" in
        *-oc)    proj="${proj%-oc}" ;;
        *-dsh)   proj="${proj%-dsh}" ;;
        *-ch)    proj="${proj%-ch}" ;;
        *-pi)    proj="${proj%-pi}" ;;
        *-clean) proj="${proj%-clean}" ;;
    esac
    [[ "$proj" =~ ^[a-z0-9_][a-z0-9_-]*$ ]] || { echo "invalid project name '$proj'" >&2; exit 1; }
fi

case "$lines" in
    all) ;;
    ''|*[!0-9]*|0)
        echo "invalid --tail count '$lines' (want positive integer or 'all')" >&2
        exit 1
        ;;
esac

if [ "$summary" = 1 ] && [ "$follow" = 1 ]; then
    echo "cannot combine --summary with -f/--follow" >&2
    exit 1
fi

if [ "$notify" = 1 ] && [ "$follow" != 1 ]; then
    echo "--notify requires -f/--follow" >&2
    exit 1
fi

if [ "$notify" = 1 ] && [ "$summary" = 1 ]; then
    echo "cannot combine --notify with --summary" >&2
    exit 1
fi

color=0
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    color=1
fi

notify_mac() { # <msg> <sub>
    command -v osascript >/dev/null 2>&1 || return 0
    osascript -e 'on run {msg, sub}' \
      -e 'display notification msg with title "ai-sandbox gateway" subtitle sub' \
      -e 'end run' -- "$1" "$2" >/dev/null 2>&1 || true
}

notify_stream() {
    local line clean st proj_col prov_col meth_col uri_col
    while IFS= read -r line; do
        printf '%s\n' "$line"
        if [ "$raw" = "1" ]; then
            if command -v jq >/dev/null 2>&1; then
                clean="$(printf '%s\n' "$line" | jq -r '
                    ((.resp_headers["Ai-Project"] // .project // .ai_project // "-") | if . == "" then "-" else . end) as $p
                    | ((.resp_headers["Ai-Provider"] // .provider // "-") | if . == "" then "-" else . end) as $v
                    | (.status // 0) as $s
                    | if ($s == 401 or $s == 403 or $p == "denied") then
                        [($s | tostring), $p, $v, (.request.method // "?"), (.request.uri // "?")] | @tsv
                      else empty end
                ' 2>/dev/null || true)"
                if [ -n "$clean" ]; then
                    IFS=$'\t' read -r st proj_col prov_col meth_col uri_col <<< "$clean"
                    notify_mac "$st $meth_col $uri_col" "$proj_col ($prov_col)"
                fi
            fi
        else
            clean="$(printf '%s\n' "$line" | sed $'s/\x1b\\[[0-9;?]*[a-zA-Z]//g')"
            if [[ "$clean" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]+[0-9]{2}:[0-9]{2}:[0-9]{2}Z[[:space:]]+([0-9]+)[[:space:]]+([^[:space:]]+)[[:space:]]+([^[:space:]]+)[[:space:]]+([^[:space:]]+)[[:space:]]+([^[:space:]]+) ]]; then
                st="${BASH_REMATCH[1]}"
                proj_col="${BASH_REMATCH[2]}"
                prov_col="${BASH_REMATCH[3]}"
                meth_col="${BASH_REMATCH[4]}"
                uri_col="${BASH_REMATCH[5]}"
                if [ "$st" = "401" ] || [ "$st" = "403" ] || [ "$proj_col" = "denied" ]; then
                    notify_mac "$st $meth_col $uri_col" "$proj_col ($prov_col)"
                fi
            fi
        fi
    done
}

run_audit() {
limactl shell "$vm" -- sudo bash -lc '
set -euo pipefail
log="/var/log/ai-gateway/access.log"
proj="$1"
follow="$2"
lines="$3"
denied="$4"
summary="$5"
raw="$6"
color="$7"

if [ ! -f "$log" ]; then
    echo "no gateway audit log yet at $log"
    exit 0
fi

# jq filter selecting matching objects and normalizing fields.
jq_select="
  fromjson? // empty
  | . + {
      _proj: ((.resp_headers[\"Ai-Project\"] // .project // .ai_project // \"-\") | if . == \"\" then \"-\" else . end),
      _prov: ((.resp_headers[\"Ai-Provider\"] // .provider // \"-\") | if . == \"\" then \"-\" else . end),
      _status: (.status // 0),
      _method: (.request.method // \"?\"),
      _uri: (.request.uri // \"?\"),
      _dur: (.duration // 0),
      _ts: (.ts // 0)
    }
"

# Wait: Caddy log_append writes custom fields directly into the top-level
# JSON log object (e.g. .project, .provider) or under .user_id / top-level.
# Keep fallback lookups flexible.
jq_filter="
  $jq_select
  | select((\$proj == \"\") or (._proj == \$proj))
  | select((\$denied == \"0\") or (._status == 401 or ._status == 403 or ._proj == \"denied\"))
"

if [ "$summary" = "1" ]; then
    jq -Rnr --arg proj "$proj" --arg denied "$denied" "
      def fmt_bytes(\$b):
        if \$b >= 1073741824 then ((((\$b / 1073741824) * 10 | round) / 10 | tostring) + \"GiB\")
        elif \$b >= 1048576 then ((((\$b / 1048576) * 10 | round) / 10 | tostring) + \"MiB\")
        elif \$b >= 1024 then ((((\$b / 1024) * 10 | round) / 10 | tostring) + \"KiB\")
        else ((\$b | floor | tostring) + \"B\")
        end;
      def fmt_dur(\$d):
        ((((\$d // 0) * 100 | round) / 100 | tostring) + \"s\");
      def pct(\$arr; \$p):
        (\$arr | sort) as \$s
        | if (\$s | length) == 0 then \"0s\"
          else fmt_dur(\$s[(((\$s | length) - 1) * \$p / 100 | ceil)])
          end;
      def req_h(\$rows):
        ([\$rows[] | ._ts | select(. > 0)]) as \$ts
        | if (\$ts | length) < 2 then (\$rows | length | tostring)
          else
            ((\$ts | max) - (\$ts | min)) as \$span
            | if \$span >= 60 then ((((\$rows | length) * 3600 / \$span) * 10 | round) / 10 | tostring)
              else (\$rows | length | tostring)
              end
          end;
      [ inputs | $jq_select
        | select((\$proj == \"\") or (._proj == \$proj))
        | select((\$denied == \"0\") or (._status == 401 or ._status == 403 or ._proj == \"denied\"))
      ] as \$rows
      | if (\$rows | length) == 0 then
          \"(no matching gateway audit entries)\"
        else
          ( [\"PROJECT\", \"PROVIDER\", \"TOTAL\", \"2XX\", \"401\", \"403\", \"OTHER\", \"REQ/H\", \"P50\", \"P95\", \"BYTES\"] | @tsv ),
          ( \$rows
            | group_by([._proj, ._prov])
            | sort_by([(.[0]._proj), (.[0]._prov)])
            | .[]
            | ([.[] | ._dur]) as \$durs
            | ([.[] | (.size // 0)] | add // 0) as \$bytes
            | [
                .[0]._proj,
                .[0]._prov,
                (length | tostring),
                ([.[] | select(._status >= 200 and ._status < 300)] | length | tostring),
                ([.[] | select(._status == 401)] | length | tostring),
                ([.[] | select(._status == 403)] | length | tostring),
                ([.[] | select(._status < 200 or (._status >= 300 and ._status != 401 and ._status != 403))] | length | tostring),
                req_h(.),
                pct(\$durs; 50),
                pct(\$durs; 95),
                fmt_bytes(\$bytes)
              ] | @tsv
          )
        end
    " "$log" | column -t -s $'\''\t'\''
    exit 0
fi

if [ "$raw" = "1" ]; then
    jq_out="tojson"
else
    jq_out="
      (._ts | floor | strftime(\"%Y-%m-%d %H:%M:%SZ\")) as \$t
      | (._dur * 100 | round / 100 | tostring) as \$d
      | [\$t, (._status | tostring), ._proj, ._prov, ._method, ._uri, (\$d + \"s\")] | @tsv
    "
fi

format_stream() {
    if [ "$raw" = "1" ]; then
        cat
        return
    fi
    awk -F "\t" -v color="$color" '\''
    BEGIN {
        if (color == "1") {
            dim = "\033[2m"; rc = "\033[0m"
            gc = "\033[32m"; red = "\033[31m"; yc = "\033[33m"; cc = "\033[36m"
        } else {
            dim = ""; rc = ""; gc = ""; red = ""; yc = ""; cc = ""
        }
    }
    {
        ts = $1; st = $2; proj = $3; prov = $4; meth = $5; uri = $6; dur = $7
        sc = ""
        if (st ~ /^2/) sc = gc
        else if (st == "401" || st == "403" || st ~ /^5/) sc = red
        else if (st ~ /^4/) sc = yc
        printf "%s%-20s%s  %s%-3s%s  %s%-16s%s  %-12s  %-4s %-40s  %s%s%s\n",
            dim, ts, rc, sc, st, rc, cc, proj, rc, prov, meth, uri, dim, dur, rc
        fflush()
    }'\''
}

if [ "$follow" = "1" ]; then
    if [ "$lines" = "all" ]; then
        tail_args=(-n +1 -F)
    else
        tail_args=(-n "$lines" -F)
    fi
    tail "${tail_args[@]}" "$log" 2>/dev/null \
      | jq --unbuffered -Rr --arg proj "$proj" --arg denied "$denied" "$jq_filter | $jq_out" \
      | format_stream
else
    if [ ! -s "$log" ]; then
        echo "(gateway audit log is empty)"
        exit 0
    fi
    if [ "$lines" = "all" ]; then
        jq -Rr --arg proj "$proj" --arg denied "$denied" "$jq_filter | $jq_out" "$log" | format_stream
    else
        jq -Rr --arg proj "$proj" --arg denied "$denied" "$jq_filter | $jq_out" "$log" | tail -n "$lines" | format_stream
    fi
fi
' _ "$proj" "$follow" "$lines" "$denied" "$summary" "$raw" "$color"
}

rc=0
if [ "$notify" = 1 ]; then
    run_audit | notify_stream || rc=$?
else
    run_audit || rc=$?
fi

if [ "$follow" = 1 ] && [ "$rc" -eq 130 ]; then
    exit 0
fi
exit "$rc"
