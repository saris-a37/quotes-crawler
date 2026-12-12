#!/bin/bash

# TPSO CPI Fetcher
# Fetches monthly CPI from the TPSO Cpig API and keeps one local JSON file per
# TYPE/COMMODITY pair, with CE month-end dates for Portfolio Performance:
#   CPI_<TYPE>_<YEARBASE>_<COMMODITY>.json -> [{"date": "2025-10-31", "value": 100.0}, ...]
#
# Usage: ./tpso_cpi_fetch.sh TYPE COMMODITY [TYPE COMMODITY ...]
# Example: ./tpso_cpi_fetch.sh TG 00000 TG 93000

if [ "$#" -lt 2 ] || [ $(( $# % 2 )) -ne 0 ]; then
    echo "Usage: $0 TYPE COMMODITY [TYPE COMMODITY ...]"
    echo "Example: $0 TG 00000 TG 93000"
    exit 1
fi

# --- Config ---
API_URL="https://index-api.tpso.go.th/OpenApi/Cpig/Month"
YEAR_BASE=2566
FIRST_YEAR_BE=2519                 # first available data: BE 2519, month 1
FIRST_MONTH=1
DATA_DIR="/home/tsaris/Documents/Git/quotes-crawler/TPSO"
LOG_FILE="${DATA_DIR}/TPSO_cpi_crawler.log"
REQUEST_DELAY=0.5                  # seconds between requests

# --- Parse TYPE/COMMODITY pairs ---
args=("$@")
pair_types=()
pair_codes=()
for ((i = 0; i < ${#args[@]}; i += 2)); do
    pair_types+=("$(echo "${args[i]}" | tr '[:lower:]' '[:upper:]')")
    pair_codes+=("${args[i+1]}")
done

# Distinct types, in the order given (one request per type per month covers all its commodities)
unique_types=()
for t in "${pair_types[@]}"; do
    found=0
    for u in "${unique_types[@]}"; do
        if [ "$u" = "$t" ]; then found=1; fi
    done
    if [ "$found" -eq 0 ]; then unique_types+=("$t"); fi
done

mkdir -p "$DATA_DIR"

# --- Log to both terminal and the log file ---
exec > >(tee -a "$LOG_FILE") 2>&1

echo "=== $(date '+%F %T') - Starting TPSO CPI fetch (base $YEAR_BASE): $* ==="

if ! command -v jq &> /dev/null; then
    echo "Error: jq is required but not installed."
    exit 1
fi

file_for() {
    echo "${DATA_DIR}/CPI_${TYPE}_${YEAR_BASE}_$1.json"
}

merge_into_file() {
    local file="$1" entries="$2"
    if [ -f "$file" ]; then
        jq --argjson entries "$entries" '($entries + .) | unique_by(.date)' "$file" \
            > "${file}.tmp" && mv "${file}.tmp" "$file"
    else
        echo "$entries" | jq 'unique_by(.date)' > "$file"
    fi
}

# --- Fetch one month for the current TYPE/COMMODITIES. Returns 0 = saved, 2 = no data, 1 = error ---
fetch_month() {
    local by="$1" bm="$2"

    local commodities_json
    commodities_json=$(printf '%s\n' "${COMMODITIES[@]}" | jq -R . | jq -s .)

    local body
    body=$(jq -n --argjson yb "$YEAR_BASE" --arg y "$by" --arg m "$bm" \
        --arg type "$TYPE" --argjson commodities "$commodities_json" \
        '{yearBase: $yb, TimeOption: true, year: $y, month: $m, type: $type, commodities: $commodities}')

    local response http_code
    response=$(curl -s --max-time 30 -w '\n%{http_code}' -X POST "$API_URL" \
        -H "Content-Type: application/json" \
        -H "Accept: application/json" \
        -d "$body")
    http_code="${response##*$'\n'}"
    response="${response%$'\n'*}"

    if [[ ! "$http_code" =~ ^2 ]]; then
        echo "Error: HTTP $http_code for $TYPE BE $by-$bm"
        echo "$response" | head -c 500
        echo
        return 1
    fi

    if ! echo "$response" | jq empty 2>/dev/null; then
        echo "Error: API did not return valid JSON for $TYPE BE $by-$bm."
        echo "$response" | head -c 500
        echo
        return 1
    fi

    local rows
    rows=$(echo "$response" | jq 'if type == "array" then . elif (.data? | type) == "array" then .data else empty end')
    if [ -z "$rows" ]; then
        echo "Error: unexpected response shape for $TYPE BE $by-$bm:"
        echo "$response" | head -c 500
        echo
        return 1
    fi

    # The API returns [] for months that aren't published yet
    if [ "$(echo "$rows" | jq 'length')" -eq 0 ]; then
        return 2
    fi

    local saved=0 code entries count
    for code in "${COMMODITIES[@]}"; do
        entries=$(echo "$rows" | jq --arg code "$code" --argjson by "$by" --argjson bm "$bm" '
            def month_end($y; $m):
                ($y - 543) as $cy
                | (if $m == 12 then $cy + 1 else $cy end) as $ny
                | (if $m == 12 then 1 else $m + 1 end) as $nm
                | ("\($ny)-\($nm | tostring | if length == 1 then "0" + . else . end)-01T00:00:00Z"
                   | fromdateiso8601 - 86400 | strftime("%Y-%m-%d"));

            [.[] | select((.commodityCode | tostring) == $code and .index != null)
             | {date: month_end(((.year // $by) | tonumber); ((.month // $bm) | tonumber)),
                value: (.index | tonumber)}]
        ')
        count=$(echo "$entries" | jq 'length')
        if [ "$count" -gt 0 ]; then
            merge_into_file "$(file_for "$code")" "$entries"
            saved=$((saved + count))
        else
            echo "  (no entry for series $code in $TYPE BE $by-$bm)"
        fi
    done

    if [ "$saved" -eq 0 ]; then
        return 2
    fi
    echo "$TYPE BE $by-$bm: saved $saved entries."
    return 0
}

# --- Process one type: resume point, then month-by-month walk ---
process_type() {
    TYPE="$1"
    COMMODITIES=()
    local i
    for i in "${!pair_types[@]}"; do
        if [ "${pair_types[i]}" = "$TYPE" ]; then
            COMMODITIES+=("${pair_codes[i]}")
        fi
    done

    echo "--- Type $TYPE, series: ${COMMODITIES[*]} ---"

    # Resume from the earliest last-saved month across this type's series
    local resume=1 min_last="" code file last last_ym
    for code in "${COMMODITIES[@]}"; do
        file=$(file_for "$code")
        last=""
        [ -f "$file" ] && last=$(jq -r '[.[].date] | sort | .[-1] // empty' "$file")
        if [[ "$last" =~ ^[0-9]{4}-[0-9]{2} ]]; then
            last_ym="${last:0:7}"
            if [ -z "$min_last" ] || [[ "$last_ym" < "$min_last" ]]; then
                min_last="$last_ym"
            fi
        else
            resume=0
        fi
    done

    local start_y start_m seen_data
    if [ "$resume" -eq 1 ]; then
        start_y=$(( 10#${min_last:0:4} + 543 ))
        start_m=$(( 10#${min_last:5:2} ))
        seen_data=1
        echo "Resuming from BE $start_y month $start_m (last saved month: $min_last)"
    else
        start_y=$FIRST_YEAR_BE
        start_m=$FIRST_MONTH
        seen_data=0
        echo "At least one series has no local data. Fetching from BE $start_y month $start_m"
    fi

    local end_y end_m y m rc
    end_y=$(( $(date +%Y) + 543 ))
    end_m=$(( 10#$(date +%m) ))

    y=$start_y
    m=$start_m
    while (( y * 12 + m <= end_y * 12 + end_m )); do
        fetch_month "$y" "$m"
        rc=$?

        if [ "$rc" -eq 0 ]; then
            seen_data=1
        elif [ "$rc" -eq 2 ]; then
            if [ "$seen_data" -eq 1 ]; then
                echo "No data for $TYPE BE $y-$m (probably not published yet). Stopping."
                break
            else
                echo "No data for $TYPE BE $y-$m, skipping."
            fi
        else
            return 1
        fi

        m=$((m + 1))
        if (( m > 12 )); then
            m=1
            y=$((y + 1))
        fi
        sleep "$REQUEST_DELAY"
    done

    for code in "${COMMODITIES[@]}"; do
        file=$(file_for "$code")
        if [ -f "$file" ]; then
            echo "$file: $(jq 'length' "$file") entries, latest $(jq -r '[.[].date] | sort | .[-1]' "$file")"
        else
            echo "$file: not created (no data returned - check the type and commodity codes)"
        fi
    done
}

# --- Run every type; keep going if one fails, but report failure at the end ---
status=0
for t in "${unique_types[@]}"; do
    process_type "$t" || status=1
done

echo "=== $(date '+%F %T') - Done ==="
exit $status
